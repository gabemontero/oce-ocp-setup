# Review note: oce-rhdh plugin — controller-side port to current main

To: Lucas. From: gabemontero (+ Claude Code agent). Date: 2026-12-08.

Context: dedicated OpenClaw agents now deploy and hold chat turns on the
current 2026-12-08 runtime (midstream `ad501a75c2`, with two local carries for
the OpenSSL allowlist and the sandbox temp root). We re-reviewed the RHDH
plugin work against that baseline to see what a port would need.

## What looks good

- `JslYoon/openclaw-rhdh-plugin` is current and well documented. The 12-07
  verification record is exactly what a reviewer needs: the full chain,
  the observed model turn with live catalog data, and the contract fixes the
  rebase required.
- The design is right: the package is content, the controller registers it,
  the credential policy gates delivery, and the runtime image installs the
  wrapper. The separation makes the port mechanical.

## Findings against current main

Your controller reference branches are far behind the current tree:

- `rhdh-plugin` (`be4a9efb`, 2026-11-21): 3 commits ahead, 1,332 behind main.
- `rhdh-plugin-deploy` (`c7e5eecc`, 2026-11-21): 4 ahead, 1,593 behind.
- Neither branch contains the 12-07 contract fixes your verification record
  describes, so the working state from that run is not in any public branch.

Specific drift we can see:

1. **Credential policy contract.** Current main calls
   `accepts(install, slot, source, template)` (four arguments) and uses the
   renamed `static` template mode. The policy on `rhdh-plugin` implements the
   three-argument form, so it would not compile against main as-is.
2. **Attachment generalization.** `rhdh-plugin-deploy` carries "generalize
   managed CLI credential attachments beyond Google"
   (`openshell-credential-attachments.ts`). That file does not exist on main;
   we need to know whether the generalization is still required or whether
   main's current attachment path covers your policy.
3. **Dockerfile placement.** Your wrapper block (`COPY` of skills,
   `release.json`, `bin/rhdh.mjs`; digest verification; `node --check`) needs
   re-placement in the current `deploy/runtime/Dockerfile`, which has grown
   (Konflux port, ten bridge patches including the new OpenSSL allowlist).
4. **Baked catalog.** Current OCE bakes `apps/controller/plugins/` into the
   controller image; the marketplace lists only `oce-google-workspace` and
   `oce-slack`. The package and its `marketplace.json` entry must be built in,
   so the port is a controller-image change by design.
5. **Install-time prerequisites we would add to our deploy script** to test
   the port on a live cluster: the `occ-plugin` driver registered in the
   Installation, the plugin's requests inside `sandboxNetworkPolicyCeiling`
   (`/usr/bin/curl` to the RHDH host), the tenant SCC UID pinning, and the
   `18791` status-proxy ingress rule.

## What we are asking

1. **Point us at the exact branch/SHA you verified on 12-07** — the version
   with the four-argument policy and the static-template fix. If that state
   only exists locally, a push of it is the single most useful deliverable.
2. **Or open the branch for pushes** so my agent and I can port it to current
   main, adapt the policy contract, and run the live catalog-turn test on our
   cluster. We will keep the changes in your branch style and hand back a diff
   you can review.
3. Confirm whether the attachment generalization from
   `rhdh-plugin-deploy` is still needed, or whether current main's attachment
   path is sufficient for a static bearer token.

We are not touching your branches until you say so. If you prefer to do the
port yourself, the four items above are the checklist; we can test your
refreshed branch immediately.
