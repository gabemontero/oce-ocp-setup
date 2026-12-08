# Prerequisites for install-oce-argocd.sh and occ-env.sh

This documents the directory and tool prerequisites for the ArgoCD-flow
deployment, and how to recreate the one required external checkout
(`oce-rhds-fork`) at the right revision.

## Directory requirements

Only two checkouts are needed:

| Directory | Role | Used for |
| --- | --- | --- |
| `oce-ocp-setup` (this repo) | GitOps layer + our scripts | `scripts/bootstrap-argocd`, offline tests, `install-oce-argocd.sh`, `occ-env.sh` |
| `~/go/src/github.com/openclaw/openclaw-enterprise` | The fork: `red-hat-data-services/openclaw-enterprise` | Everything in `deploy/rhoai/` — resolve-images, prepare-inputs, validate-installation, grant-tenant-access, build-occ, the `occ` binary, all deployment manifests, and the `deploy/helm/openclaw-enterprise` chart for the `oce` release. Its git history is also required: `resolve-images` runs `merge-base --is-ancestor` against the fork's `origin/main` to verify the published image's OCE commit lineage. |

The other peer checkouts from earlier experiments
(`oce-main-checkout`, `oce-release-54bfa7fc`, `oce-release-9c648d98`,
`oce-rh-fork-checkout`, and the `openclaw-enterprise` primary working repo)
are **not referenced** by either script.

Everything else is fetched remotely at run time — no local copies needed:

- The Argo Applications render from
  `https://github.com/rh-oce-team/oce-ocp-setup.git` (branch `main`).
- The five stage overlays fetch their Kustomize bases from
  `https://github.com/red-hat-data-services/openclaw-enterprise` at the
  commit pinned in `manifests/openshift/overlays/stage` (see the pins in
  each `kustomization.yaml`; move them only with `scripts/pin-fork`).
- The published OCE images resolve from `quay.io/aipcc/base-images/agentic`.
- The Envoy and OpenShell charts download (digest-verified) into
  `OCC_INPUT_DIRECTORY`.

## Which fork revision to check out

There are two revision lines, and they are intentionally different:

1. **The Argo stage pin** — the overlays in this repository reference fork
   commit `920dfe92c41562bb0a50f97afa1787a6ed41b22a` (2026-11-11). Argo
   fetches this from GitHub itself; the local fork checkout is not used
   for it. Move it only with `scripts/pin-fork <sha>` and a
   `promote-stage` cycle.
2. **The local fork working tree** — used for the manual runbook steps
   (`deploy/rhoai/...`). Keep it at the fork's `main` (or detached at the
   `OCC_REV` reported by `resolve-images` for strict image alignment);
   the runbook's own rule is to deploy from a checkout matching the image.
   As of 2026-11-30, fork `main`'s `deploy/rhoai` assets were identical to
   the resolved image's commit, so tracking `main` was sufficient.

## Recreating oce-rhds-fork

```bash
cd ~/go/src/github.com/openclaw
git clone https://github.com/red-hat-data-services/openclaw-enterprise.git oce-rhds-fork
cd oce-rhds-fork

# Optional strict alignment: detach at the OCE revision the images resolve
# to (find it after a resolve-images run, in
# $OCC_INPUT_DIRECTORY/published-images.json -> .oceCommit):
#   git fetch --depth 1 origin <sha> && git switch --detach <sha>

# Keep the lineage-check ref current (resolve-images needs origin/main):
git fetch origin main

# Workspace dependencies for validate-installation / build-occ. RE-RUN after
# any fast-forward of the fork: node_modules from an older commit lacks new
# workspace packages (observed 2026-12-04: @openclaw-enterprise/audit missing
# after a 456-commit jump → ERR_MODULE_NOT_FOUND mid-install). If pnpm's
# prepare step refuses to replace an unmanaged git hook, remove the stale
# hook first: rm -f .git/hooks/pre-commit
export NVM_DIR="$HOME/.nvm"; . "$NVM_DIR/nvm.sh"; nvm use 24
command -v pnpm >/dev/null || npm install -g pnpm
pnpm install --frozen-lockfile

# Build the CLI (also done by install-oce-argocd.sh via build-occ):
deploy/rhoai/scripts/build-occ
```

## Tool prerequisites

- `oc` / `kubectl` on PATH, logged into the target cluster
- `helm` (pulls the pinned Envoy/OpenShell charts)
- `jq` — **must be 1.7+**. A hand-installed jq 1.6 in `/usr/local/bin`
  shadows the system jq and breaks `$label` variables in
  `resolve-images` and the workspace-routing patches. The scripts export
  `PATH="/usr/bin:$PATH"` where it matters, but check `jq --version`
  first.
- Node 24 (nvm) and pnpm for validate-installation / build-occ
- `yq`, `curl`, `openssl`, `python3`

## Environment variables

| Variable | Default | Notes |
| --- | --- | --- |
| `OCC_INPUT_DIRECTORY` | `~/.local/state/openclaw-enterprise/rhoai` | Private inputs: kubeconfig, passwords, rendered values, secrets. Created mode 700 |
| `OCE_SETUP_CHECKOUT` | script's directory | This repository |
| `FORK_CHECKOUT` | `~/go/src/github.com/openclaw/openclaw-enterprise` | The fork clone |
| `OCE_CHECKOUT` | `$FORK_CHECKOUT` | Checkout for chart/CLI/lineage checks |
| `OCC_ADMIN_EMAIL` | `gmontero@redhat.com` | Console bootstrap admin |

`occ-env.sh` additionally uses `OCC_URL` (resolved from the live Console
Route), `OCC_SERVICE_KEY_FILE`, `SSL_CERT_FILE` (the cluster's self-signed
router CA, auto-captured), and `OCC_BIN` (the fork's `deploy/rhoai/bin/occ`).

## Resuming an interrupted run

`install-oce-argocd.sh` is idempotent; resume past completed phases with
its skip flags:

```bash
# Argo CD + root Application already installed:
./install-oce-argocd.sh --skip-bootstrap ...

# The five stage Applications are already Synced/Healthy (resume from the
# Envoy controller step onward):
./install-oce-argocd.sh --skip-bootstrap --skip-stages ...
```

Steps 0–1 (private kubeconfig staging, node labels) always re-run
harmlessly. Everything from the Envoy controller step onward re-applies
or generates-once-then-keeps (passwords, bootstrap credentials), so a
mid-run restart on the same cluster is safe.

## Resetting the OCC layer: --clean

`./install-oce-argocd.sh --clean` resets only the OCC's own state and
exits; rerun the install afterwards. Scope (validated manually
2026-12-01):

- `helm uninstall oce`, plus the chart-created
  `oce-installation-secrets-*` namespace and the initialization Job
  (helm hooks survive uninstall)
- Tenant namespaces (bootstrap recreates them)
- The `PostgresCluster` — the Argo database stage recreates it fresh;
  `--clean` waits for the new primary to be Ready so the following
  install does not race a half-ready database

It deliberately preserves the GitOps layer (Argo, stages, operators),
the Envoy controller, the OpenShell gateway, and the private input
directory (passwords and bootstrap credentials stay consistent across
resets). There is no in-cluster image cache in this flow — images
resolve from quay — so nothing else needs preserving.

## Known issues

**Fresh-cluster OLM bundle-unpack timeout (seen 2026-12-01).** On a cold
cluster the Crunchy operator's bundle unpack Job can exceed its deadline
(`DeadlineExceeded`), leaving the `crunchy-postgres-operator` Subscription
stuck at "Waiting for the Subscription install plan" — no install plan is
ever created, the PostgresCluster CRD never registers, and the
`oce-database` Application stays OutOfSync with `PostgresCluster ...
Missing`. The stage watcher in the install script eventually fails with
"Stages did not reach Synced/Healthy." Remedy:

```bash
# 1. Delete the failed unpack job in openshift-marketplace (identify it by
#    its DeadlineExceeded condition):
oc -n openshift-marketplace get jobs -o json | \
  jq -r '.items[] | select(.status.conditions[]? | .reason=="DeadlineExceeded") | .metadata.name' | \
  xargs -r -n1 oc -n openshift-marketplace delete job

# 2. Delete the subscription; Argo's selfHeal recreates it immediately and
#    OLM retries the unpack:
oc -n openclaw-postgres delete subscription crunchy-postgres-operator
```

Watch for the fresh unpack Job to Complete, the
`postgresoperator.v5.8.9` CSV to reach `Succeeded`, and the database
stage to sync. This is a registry-warmth race, not a manifest problem —
clusters that have already pulled operator bundles do not hit it. It can
take **more than one retry**: each failed pull still caches image layers
on the node, so repeated job+subscription deletion cycles progressively
warm the cache until an attempt completes (observed: third attempt
succeeded, with the executor image reported "already present on
machine"). `install-oce-argocd.sh` step 1b now pre-warms the executor
image on every node (derived from catalog-operator's `--opmImage`) via a
throwaway DaemonSet, which prevents the timeout on fresh clusters.

## Input directory foot-gun

The retired recipe flow used `~/.local/state/openclaw-enterprise/openshift-test`;
this flow uses `~/.local/state/openclaw-enterprise/rhoai`. Both may exist on
the same workstation. Console passwords, service keys, and connection files
are **cluster-install-specific** — copying from the old directory (easy to
do from shell history or an old `cat`) fails login with no obvious error.
The console password is best copied with
`wl-copy < ~/.local/state/openclaw-enterprise/rhoai/initial-admin-password`;
terminal click-select of the hex string is unreliable. Consider removing the
old `openshift-test` directory once the recipe flow is retired.

## Known state (2026-12-02)

> Superseded by [2026-12-07: dedicated Agents work end to end](#2026-12-07-dedicated-agents-work-end-to-end-410ad07cc). Kept as history.

- The install is proven end to end with **zero interventions** on a fresh
  cluster (2026-12-02), and now includes **stage 11: private Agent
  routing** — the installation completes dedicated-Agent-ready (validated
  live on two clusters).
- Agents are created from the **Console**; no agent script is needed.
- Both dedicated-Agent harness paths are blocked by upstream OCE defects
  on the published images (OCE `95e32e24`, unchanged since 2026-11-30).
  Retry when newer published images land; the install script is
  unaffected.

## The two Console agent attempts (2026-12-02)

### "standard openclaw" — Dedicated OpenClaw harness

Five install-time fixes were needed before admission passed (each an
Installation edit + validate + Secret patch + restart of BOTH the API and
worker):

1. `drivers.sandbox.configuration.kubernetes.userNamespaces: false`
2. Dedicated execution selected in the wizard's Runtime details
3. The saved setup's model entry enriched with metadata
   (`contextWindow: 128000`, `maxTokens: 8192`, `reasoning: true`, zero
   costs — values from the Console's own template,
   `apps/controller/src/console/agents/create.mts`)
4. Private routing enablement (now install-script stage 11)
5. A `sandboxNetworkPolicyCeiling` entry for the OpenClaw harness binary:
   `{id: openclaw-model-egress, binary: /usr/local/bin/node,
   host: api.openai.com, ports: [{from: 443, to: 443}]}`

**Fails early — before sandbox creation.** The worker cycles
`REVISION_INCOMPLETE` waiting for "worker availability"; the OpenShell
gateway sees only `GetSandbox` polls, never a `CreateSandbox`. The native
OpenClaw worker must be running to satisfy the precondition, but it runs
inside the sandbox that never gets created — a deadlock consistent with
the Console's own warning that released runtimes may lack native
worker-inference support. No pods ever appear.

### "Standard codex" — Dedicated Codex harness

Agent created with **zero modifications** (the Codex template's defaults
are complete). Deploy issued; the gateway pod then stalled on
**SCC Forbidden** — the Console does not apply the runbook's "Admit the
Agent Gateway" step. Fixed manually:

```bash
TENANT=<tenant-namespace>; GATEWAY_SA=gateway-<sa>
oc -n "$TENANT" create role oce-fixed-uid-1000-agent-gateway \
  --verb=use --resource=securitycontextconstraints.security.openshift.io \
  --resource-name=oce-fixed-uid-1000 \
  --dry-run=client -o yaml | oc apply -f -
oc -n "$TENANT" create rolebinding "oce-fixed-uid-1000-$GATEWAY_SA" \
  --role=oce-fixed-uid-1000-agent-gateway \
  --serviceaccount="$TENANT:$GATEWAY_SA" \
  --dry-run=client -o yaml | oc apply -f -
oc -n "$TENANT" rollout restart deployment/gateway-<sa>   # clear backoff
```

With the grant, the full topology came up — gateway, sandbox, supervisor
all Running — then the **identical Service-exposure failure as every
prior Codex attempt**: the gateway's app-server WebSocket gets
`ECONNREFUSED` on the agent Service port 18790 because the Service
selector (`agent-<sa>-inactive`) never matches the sandbox label
(`agent-<sa>-rev-<hash>`), leaving its endpoints empty. The worker loops
`DEPENDENCY_UNAVAILABLE` until the attempt budget expires. The gateway
egress and sandbox ingress policies also block port 18790.

### Contrast

- **OpenClaw** fails *early* — before sandbox creation, on a missing
  runtime capability (native worker-inference), which no configuration
  can supply
- **Codex** fails *late* — after everything is Running, on the
  controller's Service selector/policy bug in the harness-endpoint
  rework

Both deterministic, both on the same published runtime; the Codex fix
needs a controller-code change, the OpenClaw fix needs the runtime
capability included in the image.

## 2026-12-03 update: f0fbcba55 runtime

- New images landed (OCE `f0fbcba55`, +290 commits including heavy
  strands-box work). Both agent blockers **persist unchanged** on the new
  runtime (retested live): dedicated OpenClaw still deadlocks before
  sandbox creation; dedicated Codex still fails at the Service exposure
  after full topology + the manual SCC grant.
- New runtime behavior: the **namespace convergence budget tightened to
  ~28 seconds**. Work items permanent-fail ~28s after creation, so
  tenant grants applied after the `helm --wait` duration lose the race
  (observed: grants landing one second late, twice). The install script
  now launches its grant loop **before** the `oce` helm install so grants
  land within seconds of the namespace appearing. Any flow that grants
  tenants after install — including the fork runbook's manual
  `grant-tenant-access` step — races this clock.
- The dedicated-OpenClaw Installation prerequisites
  (`userNamespaces: false`, the `openclaw-model-egress` ceiling entry)
  are now baked into the install script after the fragment merge.

## Related work: the RHDH agent plugin (Lucas)

[JslYoon/openclaw-rhdh-plugin](https://github.com/JslYoon/openclaw-rhdh-plugin)
(standalone pilot) and the
[rhdh-plugin branch](https://github.com/openclaw/openclaw-enterprise/compare/main...JslYoon:openclaw-enterprise:rhdh-plugin)
(3 commits) add an `oce-rhdh` managed plugin: Backstage catalog reads and
TechDocs publishing for agents, built on the managed-plugin architecture.

What it comprises:

- A Node CLI (`bin/rhdh.mjs`) and agent-facing skill, with
  digest-pinned release metadata (`release.json`) and declared REST
  operations (`operations.json`)
- A **credential policy driver**
  (`apps/controller/src/drivers/plugin/rhdh/credential-policy.ts`)
  registered in `managed-catalog.ts` alongside google-workspace — the
  controller learns to bind an RHDH bearer-token source to the plugin,
  with env-var conflict detection
- Runtime Dockerfile packaging with build-time digest verification of
  the skill and executable

Relation to this effort: the plugin's placement pins
`harnessId: "openclaw", mode: "dedicated"` — exactly the path blocked by
the missing native-worker support above. Layering it onto a deployed
agent waits on the same upstream fix. Architecturally it is the mature
pattern for what this repo's agent experiments did by hand: where we
edited the `sandboxNetworkPolicyCeiling` and fought admission errors
manually, the credential policy declares those semantics once and the
admission machinery derives the grants.

## When a new image lands: refresh the fork first

`resolve-images` verifies the published image's OCE commit is on the
fork's `origin/main` (`git merge-base --is-ancestor`). When quay
publishes a new `latest`, the local `origin/main` ref predates it and
the install fails with:

```
OCE revision <sha> (from the controller image's
io.openshell.harness.version label) is not on origin/main in
<fork-checkout>; run git fetch origin main, or build the images instead.
```

This is the first-run signal that new images landed (observed
2026-12-03, `f0fbcba55`). Refresh before resuming:

```bash
cd ~/go/src/github.com/openclaw/openclaw-enterprise && git fetch origin main
cd - && ./install-oce-argocd.sh --skip-bootstrap --skip-stages ...
```

## 2026-12-04 update: managed workspace mode

The fork switched to **managed workspace mode** (475679ed5) with the
`6f57fdb89` images — OpenShell creates and owns workspace namespaces.
Install-script adaptations: chart pin `199442b7` (+new checksum), the
workspace-chart render/merge **deleted** (the fragment carries
`integrationMode: service` with an empty gateway config), stale
operator-mode keys deleted from a retained `installation.yaml` before
the fragment merge (yq deep-merge keeps old keys an empty `{}`
override cannot delete), and `pnpm install` re-run after the fork
fast-forward (a 456-commit jump leaves node_modules stale; also remove
a stale `.git/hooks/pre-commit` if pnpm's prepare refuses).

### Agent status on managed mode

- **Dedicated OpenClaw**: same pre-sandbox deadlock — the blocker is in
  OCE's own prerequisite chain (native worker), not the OpenShell mode.
- **Dedicated Codex**: transformed. The sandbox provisions in an
  OpenShell-managed namespace (`openshell-<gateway>-<tenant>`), the
  workload pod runs, and with the additive supervisor policy below the
  supervisor reaches healthy — all firsts. But a **new structural
  defect** blocks the last step: the controller still computes
  `APP_SERVER_URL` as the k8s agent Service in the **tenant**
  namespace (`ws://agent-<sa>.<tenant>.svc:18790`), while the sandbox
  lives in the **managed** namespace — a Service cannot select pods
  across namespaces, so its endpoints are permanently empty and the
  app-server WebSocket gets ECONNREFUSED. The fix belongs in the
  controller: use the gateway-mediated URL (the
  `openshell.localhost` service routing already works for status
  checks) in service-integration mode.

### The additive supervisor policy (remove after pin bump)

Managed supervisors run in `openshell.ai/sandbox-workspace` namespaces
and must fetch startup configuration from the gateway on 8080. The
Argo-owned `openshell-gateway-ingress` policy (rendered from the
pinned, pre-managed fork base) does not admit them, and Argo's
selfHeal reverts manual patches to it. The install script therefore
applies a separate **additive** policy
(`openshell-gateway-managed-supervisor-ingress`, stage 6) that Argo
does not own. The fork's main already fixed the base policy — when
the GitHub pin moves past the managed-mode transition (check
`manifests/openshift/overlays/stage/*/kustomization.yaml` refs vs
`920dfe92`), remove the additive policy from the script.

## 2026-12-07: dedicated Agents work end to end (410ad07cc)

Summary: install, agent creation, deployment, and a real chat turn all
completed on the managed runtime, without the Console at any step. This
section is the current procedure; earlier sections stay as history.

### Refresh the fork when quay publishes a new image

New midstream image (`410ad07cc`, RH fork merge #81 — not an upstream
commit). Refresh chain, in order:

1. `git fetch upstream && git fetch midstream` in the primary clone, then
   `git merge --ff-only midstream/main` on `main` (201 commits).
2. `corepack pnpm install --frozen-lockfile` (a fast-forward leaves stale
   node_modules that fail mid-run).
3. Push `main` to origin. The repository-managed pre-push hook requires bun
   at `.bun-version` (1.4.4): `curl -fsSL https://bun.sh/install | bash -s
   bun-v1.4.4`, then put `~/.bun/bin` on PATH.
4. Resume with `--skip-bootstrap`.

### Install fixes that this image batch forced (all in the script)

1. **Chart values rename**: `gatewayRouting.apiKeySecretName` and
   `gatewayRouting.hostname` → `gatewayRouting.private.*` (`enabled` and
   `gatewayClassName` stay top-level). Dry-render with `helm template`
   before resuming if the chart moves again.
2. **Installation schema**: with routing enabled, the pre-upgrade
   `installation-check` hook refuses BOTH
   `drivers.compute.configuration.gatewayRouting` (CHART_LISTENER_MISMATCH
   — "Configure gatewayRouting in Helm") AND `network.gatewayClients` (the
   Envoy client peer is derived). The routing stage deletes both and
   patches the Installation Secret BEFORE the helm upgrade; the hook
   validates the Secret on the cluster.
3. **Validator gap**: `validate-installation` composes without the chart's
   `OCC_CHART_GATEWAY_ROUTING` env, so in the routing-enabled state it
   wrongly demands `gatewayClients`. The routing stage relies on the
   pre-upgrade hook instead.
4. **Hook Job vs dry-run**: `helm template` renders the
   `oce-initialization` hook Job, and the OCC stage's server-side dry-run
   `oc apply` PATCHES any Job left by a previous run — Kubernetes rejects
   the immutable Job template. The Job is deleted unconditionally before
   the dry-run (helm's before-hook-creation recreates it), with a second
   guard before the routing upgrade. Recovery from a mid-routing failure:
   delete the Job, fix the Installation, patch the Secret, re-run
   `--skip-bootstrap` — `--clean` is not needed.
5. **codeload flake**: the OpenShell chart tarball curl now retries
   (`--retry 5 --retry-all-errors`).

### Agent prerequisites (the flow the scripts automate)

1. **Credential Source** for the model key. The Console lists none until
   one exists ("no matching credential sources are readable").
   `occ credential-source create --file <json>` with
   `{name, type: "static", config: {provider_preset: "openai"}, secret}`.
2. **Harness auth must be `credential_source`**, not `api_key` — the
   OpenShell sandbox refuses Secret-backed env
   (`SANDBOX_SECRET_ENVIRONMENT_UNSUPPORTED`), so an API-key binding fails
   at deployment.
3. **`drivers.credential_proxy` is required**:
   `{id: <sandbox id>, implementation: openshell}`. Without it every
   deployment fails with "The selected Sandbox and Credential Proxy have no
   qualified staged credential enforcement". Restart BOTH API and worker
   after the Installation change.
4. **Gateway SCC grant**: the Console does not apply the runbook's
   "Admit the Agent Gateway" step, and the grant must target the
   deployment's real ServiceAccount `gateway-<hash>`, not `gateway`.
5. **Rotated model key** appears as model probe `AUTHENTICATION_FAILED` /
   `401 invalid_api_key`; fix with `occ credential-source update <id>
   --file <json with {secret}>` (no redeploy needed beyond a new deploy).
6. **Managed `/sandbox` trusted ancestor** (fork fix, see below): without
   it the agent deploys and goes active but every chat turn fails with
   "State directory /sandbox is group-writable without sticky protection".

Transient `AGENT_GATEWAY_UNAVAILABLE` during gateway ReplicaSet swaps is
retryable; `REVISION_ALREADY_ACTIVE` means the revision went live. The
Console requires Stop before redeploying an active Agent bound to a managed
Source; `install-oce-agent-argocd.sh` does this automatically.

### The managed `/sandbox` fix (fork image)

Managed mode mounts the workspace claim at `/sandbox`; the kubelet makes
that volume root fsGroup-writable (2775 root:fsGroup). The OpenClaw node
refuses to host sessions when the node state directory has a group-writable
ancestor without sticky protection, and the sandbox user cannot chmod the
platform-owned root. Fork fix `fix/managed-sandbox-trusted-ancestors`
(`071012f229`) passes
`OPENCLAW_NODE_TRUSTED_WRITABLE_ANCESTORS=["/sandbox"]` for
`ManagedOpenShellSandbox`.

Prebuilt image:
`quay.io/gabemontero/oce-controller@sha256:4efca9656be004dc1a22f56e59f5077480a04b6672b10c177c1d05c143a4db83`.
Rebuild from the fork checkout:

```bash
podman build -f Dockerfile --target runtime \
  --build-arg NODE_BASE_IMAGE=docker.io/library/node:24-bookworm \
  -t quay.io/gabemontero/oce-controller:<tag> .
podman push quay.io/gabemontero/oce-controller:<tag>
skopeo inspect docker://quay.io/gabemontero/oce-controller:<tag> | jq -r .Digest
```

Use the skopeo REMOTE digest (podman's local digest differs). Deploy it with
`CONTROLLER_IMAGE_OVERRIDE=quay.io/...@sha256:...` on a fresh install, or by
setting `images.controller` in the input values and running `helm upgrade`
(delete a stale `oce-initialization` Job first). A locally built image has
no `io.openshell.harness.version` label, which is why the published digests
stay the default.

### Scripts

**`install-oce-argocd.sh`** (existing flow plus this batch):
- selects `drivers.credential_proxy` after the Installation fragment merge
- `CONTROLLER_IMAGE_OVERRIDE` (immutable `@sha256:` digest) replaces the
  resolved controller image before `prepare-inputs`
- retry on the chart tarball fetch

**`grant-gateway-scc.sh [tenant-ns]`** — applies the Console-missed
`oce-fixed-uid-1000` Role/RoleBinding to the deployment's real
`gateway-<hash>` ServiceAccount. `RESTART_GATEWAY=1` also restarts a
gateway stuck in FailedCreate backoff.

**`chat-with-agent.sh`** — wraps the Agent HTTP chat API
(`POST /agents/:agentId/chat`); no browser chat needed, service key kept off
the command line:

```bash
./chat-with-agent.sh -m "Reply with a short greeting."        # one turn
./chat-with-agent.sh -a gabe-agent                            # interactive; one conversation
printf 'one\ntwo\n' | ./chat-with-agent.sh                   # piped turns, same label
./chat-with-agent.sh -s -m "Count to five."                    # SSE stream
./chat-with-agent.sh -r -m "hi"                                # raw completion JSON
```

`-a` accepts the Agent ID or exact name; `-u LABEL` continues a specific
conversation. Without `-a`, `$OCC_AGENT` is used, else the first active
Agent in the default namespace.

**`install-oce-agent-argocd.sh`** — replaces the Console agent flow:

```bash
./install-oce-agent-argocd.sh [-a agent-name] [-k key-file] [agent-name] [key-file]
```

The model credential file is chosen by `-k PATH`, `CREDENTIAL_SECRET_FILE`,
or the second positional argument (in that precedence); default
`~/oce-secure/model-api-key`. Steps: ensure Credential Source; ensure the
embedded proven Configuration; create/find the Agent
(`executionMode: dedicated`, `harnessAuth.credential_source`); stop an
active Agent; deploy while `grant-gateway-scc.sh` races the gateway
Deployment so the SCC grant lands before the first FailedCreate; poll
`occ agent deployment-status`; wait for the sandbox; smoke-test one chat
turn (`SKIP_SMOKE_CHAT=1` to skip). IDs persist in
`agent-argocd-state.env` in the input directory.

**`inspect-sandbox.sh`** — diagnostic: process tree, node entrypoint wait
state, setup env, node state dir, readiness port, supervisor relay errors.

Verification status: install, Console flow, HTTP chat, and the SCC helper
are proven live. `install-oce-agent-argocd.sh` is a first draft — syntax
checked and its CLI shapes verified against the `occ` source, but not yet
run end to end; validate it on the next fresh cluster.

### Known limits and next steps

- The midstream GitHub pin is still `920dfe92`, so the additive
  `openshell-gateway-managed-supervisor-ingress` policy stays in the
  script; remove it when the pin moves past managed mode.
- The Console still misses the gateway SCC grant and the
  `drivers.credential_proxy` selection; report both to the RH team.
- The `/sandbox` trusted-ancestor fix should go upstream (needs an
  integration test and a reference note).
- Build a fresh-cluster zero-intervention run using both scripts.

## 2026-12-08: daily bump (openshell 0.1.11 / agent-sandbox v1.0.3)

New published images from midstream `ad501a75c2` (merge #85). Script pins
now: OpenShell chart 0.1.11 (`c1f9051ee4cd026dde789db72a2da843db7f58f9`,
sha256 `92374b0a…`) and **agent-sandbox v1.0.3** — the fork README requires
v1.0.3 for managed mode ("do not pair the managed workspace mode with an
older controller"). The `/sandbox` trusted-ancestor fix is part of this
midstream batch, so the fork controller image is no longer required for
chat; `drivers.credential_proxy` now ships in the fork's Installation
fragment. Overlay pin unchanged (`920dfe92`).

## 2026-12-08 (agent script + upstream chat blocker)

Install hardening proven on a fresh cluster: zero interventions with
OpenShell 0.1.11 and agent-sandbox v1.0.3. `install-oce-agent-argocd.sh`
first run: credential source and Configuration created (the Agent body must
carry BOTH `harnessAuth` and `credentialSources: [{sourceId}]` — fixed),
deployment succeeded on the first try, and the SCC race worked.

The smoke chat fails with `OpenSSL configuration error … fopen(/etc/pki/tls/
openssl.cnf)` / node exit 13. This is openclaw/openclaw#215272: the runtime's
pinned OpenClaw (`67f29364`) omits `/etc/pki` from the node-worker Landlock
allowlist; upstream fixed it in #215284 (allowlist gains
`/etc/pki/tls/openssl.cnf`, `openssl.d`, `fips_local.cnf`, and the
crypto-policies include), already on OpenClaw `main`. The midstream carry
(PR #86, openssl.cnf relocated to `/usr/local/lib` + `OPENSSL_CONF`) does not
reach worker children — the worker env is capture-derived — and was never
validated on a live turn. **Chat stays blocked until the midstream OpenClaw
pin bumps and the runtime image rebuilds.** Then re-resolve images
(`--skip-bootstrap`) and rerun the smoke chat.

Script fix from this run: the stop-wait keys on `desiredRuntimeState`, not
`.status` (a fresh Agent reports lifecycle `active` with no revision).

## 2026-12-08 (PoC): carried runtime and controller make chat work

The new runtime (built from OpenClaw `67f29364` on the Hummingbird base)
cannot run session turns out of the box. Three defects, fixed as carries on
branch `carry/trust-sandbox-tmp`:

1. **Node-worker Landlock allowlist** (openclaw/openclaw#215272, fixed
   upstream in #215284): `/etc/pki` is absent, so worker startup dies at
   OpenSSL init. The 12-07 midstream carry (PR #86, relocate config +
   `OPENSSL_CONF`) does not reach worker children. Minimal carry: fourth
   bridge patch `openclaw-landlock-openssl-paths.patch` (exact upstream
   allowlist lines), wired into `deploy/runtime/Dockerfile` and the
   provenance list. Runtime image
   `quay.io/gabemontero/oce-runtime@sha256:8a2e7782cf13…` (pin unchanged).
2. **Temp-root ancestor guard ignores the trust list**: the managed sandbox
   `/tmp` is 0777 root-owned without sticky, so workspace transfer fails
   ("No safe OpenClaw temp root"). Fix: node env sets
   `OPENCLAW_INTERNAL_WORKER_TMPDIR=/opt/oce/managed/private/tmp` (0700,
   created at launch); the dedicated gateway role also carries the trust
   list. Controller image
   `quay.io/gabemontero/oce-controller@sha256:e62cce32ea65…`.
3. **Agent script**: create body needs `credentialSources: [{sourceId}]`;
   stop-wait keys on `desiredRuntimeState`; deploy retries the 409
   stop-settling conflict; refusals surface instead of blind polling.

Deploying the pair in place is an **Installation** change: set
`.drivers.compute.configuration.images.{gateway,agent}` to the runtime
digest, patch `occ-installation-startup`, restart API and worker; set
`images.controller` in values and `helm upgrade` for the controller. On a
fresh cluster: `CONTROLLER_IMAGE_OVERRIDE=… RUNTIME_IMAGE_OVERRIDE=…
./install-oce-argocd.sh`.

Verification: agent deploys, gateway and sandbox 1/1, chat returns "Hi
there!" and "I'm running as openai/gpt-6-luna".
