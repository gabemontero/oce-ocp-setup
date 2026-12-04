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
