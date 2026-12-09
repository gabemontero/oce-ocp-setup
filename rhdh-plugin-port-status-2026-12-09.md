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
