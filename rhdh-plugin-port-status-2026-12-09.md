# oce-rhdh plugin port to current main: status and blocker

Date: 2026-12-09. Scope: port Lucas's RHDH catalog plugin to the current
OCE main (`9cdcda8c49`), deploy it on a dedicated OpenClaw Agent, and read a
live RHDH catalog.

## Executive summary

The port is complete and everything up to credential delivery works: the
plugin loads in the controller, appears in the plugin catalog, passes
deployment admission, and the Agent's gateway and sandbox run healthy. The
blocker is OCE's own credential-delivery step that hands the **RHDH backend
token** to the plugin's CLI inside the sandbox. That delivery never completes:
a version handshake between OCE's credential store and the OpenShell
credential proxy loops, and the revision times out. RHDH, the token, the
Connection Template and the Source are all accepted as valid; the defect is
in OCE's delivery bookkeeping for this credential class.

## Detail A: the issue

Revision failure: `CONVERGENCE_DEADLINE_EXCEEDED`, caused by a repeating
`CREDENTIAL_ACTIVATION_PENDING` ("The OpenShell Provider is waiting for the
current credential").

With OCC custody (`token_service: occ`) plus the OpenShell credential proxy,
a credential is delivered by pushing a Provider copy into the OpenShell
gateway:

1. `prepareOccTokenServiceProviderCopy`
   (`apps/controller/src/drivers/credential-proxy/openshell/pushed-provider.ts`)
   resolves the credential through the OCC TokenService
   (`readCredential(..., "delivery")` → stored `{credential, version}`),
   pushes the Provider with non-secret config
   `oce_source_version = <version>`, and attaches it to the Sandbox.
2. `verifySourceVersion`
   (`.../credential-proxy/openshell/driver.ts:~684`) re-reads the
   authoritative version (`currentSourceVersion`, same stored `.version`) and
   compares it to the Provider's `sourceVersion`; on mismatch it throws
   `ActivationPendingError` to avoid deleting a Provider a concurrent refresh
   may have won.
3. The reconcile retries, re-creating and re-attaching the Provider every
   pass. Gateway RPC census: ~15 `CreateProvider`, 12
   `AttachSandboxProvider`, ~900 `GetProvider` polls — never converging.

Both sides read the same stored record, so a permanent mismatch means one of:
the push and verify read different storage/versions; the worker's
`sourceVersion` resolver is not the authoritative one bound by
`composition/token-service.ts`; or the stored version changes between push
and verify.

Boundaries established:

- Upstream `fix/openshell-current-credential-copy` is stale (Nov 24,
  pre-refactor) and no PR/issue matches the symptom.
- An untemplated plugin source is impossible: the API refuses it ("The
  Plugin Source requires an associated Connection Template"), so this is
  strictly the templated static delivery path.
- Gateway and sandbox pods are healthy; nothing in the workload is wrong.

## Detail B: why lucas-agent hits it and gabe-agent does not

Both Agents run the identical harness, tenant, runtime, controller, and both
use an OCC-custody static model Source. The difference is one binding:

| | gabe-agent | lucas-agent |
| --- | --- | --- |
| Model credential (static, no Connection Template) | yes | yes |
| Plugin CLI credential (`occ-plugin:rhdh@1.1.0`, account slot) | no | yes |
| Credential Source type | static, untemplated | static, bound to a static Connection Template (mandatory for plugin sources) |
| Delivery code path | staged model credential only | staged model credential plus the managed-CLI plugin credential path (`managedCliCredentialBindings` → `managedPluginCredentials` → push-copy with `verifySourceVersion`) |

gabe-agent exercises model-credential delivery, which passes.
lucas-agent additionally exercises the plugin-credential push-copy and
version verification against a template-bound static Source — a combination
not yet validated on current main. The loop lives in that branch of the
delivery code; the model-credential branch lucas-agent also runs is fine,
which is why its gateway came up and served the revision until activation
was refused.

## Next step

Instrument `pushed-provider.ts` / `verifySourceVersion` to print both version
strings and the resolver identity in a carry build (controller rebuild about
ten minutes plus redeploy), and read the OCC credential inventory record for
`cs_7ca93677` (values live in the credential inventory per PR #8236, not as
plain `{credential,version}` Secrets). That will show whether the push writes
version A while verify reads version B, and why.

## Update 2026-12-11: credential delivery is proven; policy transport remains

State on a fresh cluster with midstream `642c58cadf` (OpenShell 0.1.12,
OpenClaw `779f305ee1`): `lucas-agent` deploys and runs the plugin end to end.
The catalog turn now executes the managed credential wrapper, resolves the
placeholder, and issues a live request. The response still fails inside the
sandbox: a credentialed request gets `curl: (52) Empty reply from server`; an
uncredentialed request gets `curl: (6) Could not resolve host` — the effective
sandbox policy does not carry the RHDH endpoint/DNS entry, and the
credentialed path reaches the local proxy, which closes without a reply.

Upstream changes this batch forced on the port (all carried on
`feat/rhdh-port-1211`):

1. **Operation-map policy**: policies are `{ packageName, deploymentNetworks }`
   only (no `accepts`), and the release schema rejects the old `capabilities`
   block; the credential slot is `{label, delivery}`.
2. **Static sources were dropped from CLI acceptance** (only OAuth2
   refresh-token with manual templates): a carry accepts a static Source bound
   to a static Connection Template when the reviewed requests intersect it.
3. **`commands/<exe>` is the placeholder consumer**: the wrapper resolves the
   reviewed credential env from `OPENCLAW_WORKER_TOOL_DATA` →
   `cliCredentialPlaceholders`, validates the OpenShell resolve placeholder,
   and execs the dispatcher (mirrors the Google connector). The generator now
   emits that wrapper and the skill drives `rhdh catalog|publish`.
4. **Package digests move with both images**: the controller owns the expected
   `releaseSha256`; a package change requires rebuilding controller and
   runtime together, plus `occ agent update` to re-pin the agent selection.
5. **`jq` is required** by the catalog scripts and was missing from the
   runtime image; added.
6. **Short private temp root** (`OPENCLAW_INTERNAL_WORKER_TMPDIR=/sandbox/oce`)
   for OpenClaw harnesses: the managed sandbox `/tmp` is 0777 without the
   sticky bit, so the graceful fallback used a state path whose Unix socket
   exceeds the kernel limit (`listen EINVAL`).

Operational lessons: a failed revision leaves same-named gateway/sandbox
workloads that redeploys reuse; deleting the sandbox destroys the node's saved
device token while the setup code is single-use, so recovery is stop + delete
the named workloads *and* the `workspace-node-*` secret to force a fresh
pairing. The runtime starter failure is invisible to OCC (only
`CONVERGENCE_DEADLINE_EXCEEDED`); the detail is in the container log.

Artifacts: controller `quay.io/gabemontero/oce-controller@sha256:d20c7d51…`,
runtime `quay.io/gabemontero/oce-runtime@sha256:96a1548f…`.

Next: inspect the compiled OpenShell policy for the RHDH host (whether the
subtree request path and `/usr/bin/curl` binary survive compilation, and
whether the endpoint/DNS entry is emitted; HTTPS static injection may need a
TLS knob), then re-run the catalog turn.
