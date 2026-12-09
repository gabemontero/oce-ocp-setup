# OCE dedicated-agent chat fails on the Hummingbird runtime: findings and proposed fix

Date: 2026-12-08. Author: gabemontero (investigation and PoC on a disposable
OCP 4.22 cluster). Status: **PoC works** — dedicated agent deploys and holds a
chat turn on locally carried images.

## Summary

On the 2026-12-08 published images (OCE `ad501a75c`, runtime built from
OpenClaw `67f29364`, Hummingbird base), a dedicated OpenClaw agent deploys and
goes `active`, but every chat turn fails with HTTP 500. Three layered defects
prevent session turns on Red Hat-family runtimes. The first is fixed upstream
but not yet in the pinned OpenClaw. The second and third are platform
integration gaps on the OpenShell managed-sandbox layout.

The PoC carries the upstream fix plus two small OCE-side changes and
demonstrates a working turn.

## Evidence chain

### 1. Node-worker Landlock allowlist lacks `/etc/pki` (upstream #215272)

`node worker failed with exit code 13: /usr/local/bin/node: OpenSSL
configuration error … fopen(/etc/pki/tls/openssl.cnf, rb)` — every turn dies at
OpenSSL init. Upstream openclaw/openclaw#215272 (triggered by `67f29364`),
fixed in openclaw/openclaw#215284 by adding `/etc/pki/tls/openssl.cnf`,
`openssl.d`, `fips_local.cnf`, and the crypto-policies include to
`src/node-host/node-worker-filesystem.ts`.

The 2026-12-07 midstream carry (`1cd0634b0f`, PR #86) relocates the config
under `/usr/local/lib` and sets `OPENSSL_CONF`. That does **not** work: worker
children receive a capture-derived environment, so `OPENSSL_CONF` never
reaches them. Validated live: with the carry present, turns still die on
`/etc/pki`.

### 2. Temp-root ancestor guard rejects the managed sandbox roots

With the OpenSSL fix in place, the next failure is
`NodeWorkerWorkspaceTransferError … No safe OpenClaw temp root is available.
Default root: … "/tmp" is group/world writable without sticky protection …
State fallback "/sandbox/…/state": … "/sandbox" is group/world writable …`.

- The managed sandbox exposes `/tmp` as `0777 root:root` (no sticky bit) and
  `/sandbox` as `2775 root:fsGroup` (no sticky bit).
- `assertSafeTempAncestors` rejects group/world-writable ancestors without
  sticky protection and **does not consult `OPENCLAW_NODE_TRUSTED_WRITABLE_ANCESTORS`**
  (only the separate temp-workspace admission uses that list), so trusting
  `/tmp` or `/sandbox` has no effect on this path.

### 3. The Gateway performs its own transfer verification

The dedicated Gateway process resolves the same temp root for the node-worker
workspace transfer. It needs the same environment as the node host; without
it, the same error appears on the Gateway side.

## Proposed solution

Recommended combination (validated in the PoC):

1. **Bump the OpenClaw pin** to a commit containing openclaw/openclaw#215284
   (`94979f05` or later) and rebase the bridge patches in
   `deploy/runtime/`. The pin bump also lets us drop the 12-07
   `OPENSSL_CONF` relocation carry, which does not work for workers.
   *Interim:* carry the upstream allowlist lines as a fourth bridge patch
   (`deploy/runtime/openclaw-landlock-openssl-paths.patch`) while the pin
   stays at `67f29364`.
2. **Give the managed node host and Gateway a private temp root.** Set
   `OPENCLAW_INTERNAL_WORKER_TMPDIR` to a `0700` directory under OCE's
   private runtime root (`/opt/oce/managed/private/tmp`) for the managed
   OpenShell topology. This needs no sandbox root changes. A stricter
   alternative is to create `/tmp` with the sticky bit in the sandbox
   (OpenShell ownership) or to make `assertSafeTempAncestors` consult the
   trusted-ancestors list (upstream change, larger review surface).
3. Keep the trust list on both node host and Gateway for consistency
   (`["/sandbox","/tmp"]`); it is required for other node paths even though
   it does not affect the temp-root guard.

## PoC artifacts

- Branch `carry/trust-sandbox-tmp` in gabemontero/openclaw-enterprise (based
  on `ad501a75c2`): runtime bridge patch + provenance wiring; controller
  temp-root and Gateway trust changes.
- Runtime image:
  `quay.io/gabemontero/oce-runtime@sha256:8a2e7782cf1369059c6b6e3046dba9e246c4430630cdbce1068cce1fe81a9d04`
- Controller image:
  `quay.io/gabemontero/oce-controller@sha256:e62cce32ea652d514f6623080b9c2e15093fde363fde0f9d1fd31cc1169c1bf2`
- Verified: agent deploys, gateway and sandbox `1/1`, `POST /agents/<id>/chat`
  returns `Hi there!` and `I'm running as openai/gpt-6-luna`.

## Notes and limits

- The bridge patch is a carry, not a fork of OpenClaw: it applies the exact
  upstream diff and is recorded in the runtime provenance.
- `/tmp` in the sandbox is world-writable; the private temp root avoids
  relying on it. If OpenShell later creates `/tmp` with the sticky bit, the
  workaround can be removed.
- A pin bump requires rebasing all seven existing bridge patches; the PoC
  keeps `67f29364` to limit scope.

## Update 2026-12-09: the team has the same findings; the fix is queued

`red-hat-data-services/openclaw-enterprise#91` (merged) independently confirms
the central finding: "the live deployment proved the relocation does not reach
the Landlock-confined workers it targeted… The real fix is the upstream
Landlock allowlist change (openclaw/openclaw#215284), which the next
`openclaw-source.json` bump will carry." It also fixes the short-hostname
`WORKSPACE_NODE_PENDING` failure this investigation hit (prepare-inputs now
writes the full private Gateway hostname) and documents the still-open
suspended-Sandbox resume defect (openclaw-enterprise#8497).

The pin bump is `openclaw/openclaw-enterprise#8427` ("build(runtime): bump
openclaw to 94979f0583"), **still open**. It deletes three bridge patches now
subsumed upstream and regenerates the six remaining patches against the new
source — the rebase problem this PoC avoided by carrying only the allowlist
diff. When #8427 merges, syncs to midstream, and rebuilds the images, the
OpenSSL bridge patch here can be dropped; the private-temp-root change should
be re-evaluated against the new runtime before removal.

## Carried images vs published images (as of 2026-12-09)

Two different deltas matter; they moved differently.

| Axis | Carried controller | Carried runtime |
| --- | --- | --- |
| OCE/OpenClaw source | `9cdcda8c49` + 5-file carry (+51/−1) | OpenClaw `67f29364` + allowlist patch |
| Base image | Debian `node:24.22.1-bookworm` | Debian `node:24.22.1-bookworm` |

- **Source delta is unchanged from the first PoC** and small: the controller
  carry is the same five files it was against `ad501a75c2`; it simply tracks
  the new published base (`9cdcda8c49`). The carried runtime was not rebuilt
  because its OpenClaw pin already matches the published runtime.
- **Base-image delta is the larger one and persisted all along**: the
  published images are Konflux/Hummingbird (nodejs 24.23) builds; the carried
  images are built from the repository's source Dockerfiles on Debian. This
  is also why the PoC works: the OpenSSL `/etc/pki` failure is
  Hummingbird-specific, so the allowlist patch is belt-and-braces on the
  Debian build, while the private temp root is the load-bearing fix.
- **What did shrink is the distance to the upstream fix**, not the images:
  PR #91 confirms the analysis, and PR #8427 deletes three of the ten bridge
  patches and regenerates the other six. After #8427 merges and the midstream
  images rebuild, the runtime delta drops to zero and the controller carry
  should reduce to the temp-root change, pending re-evaluation.
- One script-level delta also disappeared: PR #91's `prepare-inputs` now
  derives the full private Gateway hostname, so the install script's manual
  derivation is redundant (its value matches).

## Verified state (2026-12-09): fresh cluster on the carried pair

A complete fresh-cluster run now works with the carried images:

- Install on midstream `9cdcda8c49` (PR #91 merged) with
  `RUNTIME_IMAGE_OVERRIDE` set: clean completion.
- Two bumps from the day, captured here so the next run avoids them:
  the batch retired the legacy OpenShell integration (#7824) and a retained
  `installation.yaml` carrying `integrationMode` fails validation
  (`UNKNOWN_FIELD`); the deploy script now deletes that key with the other
  retired operator-mode keys. And `CONTROLLER_IMAGE_OVERRIDE` must be passed
  explicitly — the first run used the published controller and the carry was
  applied post-install with a Helm values update.
- Agent `gabe-agent` deployed, active, and holding chat turns
  ("Hi! How can I help?", "I'm running openai/gpt-6-luna").
- Verified image lineage: tenant gateway on the carried runtime
  `sha256:8a2e7782…`; API and worker on the carried controller
  `sha256:13fe4082…` (midstream `9cdcda8c49` plus the temp-root and
  trust-list carries).

This is the first end-to-end fresh-cluster validation of the PoC pair. The
carries remain required until openclaw/openclaw-enterprise#8427 merges,
syncs to midstream, and rebuilds the images.
