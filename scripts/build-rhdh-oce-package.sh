#!/usr/bin/env bash
# Vendored from JslYoon/openclaw-rhdh-plugin (MIT), parameterized so this
# repository can regenerate the OCE package for a chosen RHDH base URL.
# Keep behavior aligned with the upstream generator; re-vendor on changes.
# Build an OCE managed plugin package from this repository.
#
# The repository is the plugin; this script adapts its scripts and skills into
# the package layout OCE's managed catalog loads (apps/controller/plugins/<name>
# in an openclaw-enterprise checkout that carries the rhdh credential policy).
#
# Usage: build-rhdh-oce-package.sh <plugin-checkout> <output-directory> <rhdh-base-url>
# Example:
#   build-rhdh-oce-package.sh ~/src/openclaw-rhdh-plugin \
#     ~/go/src/github.com/openclaw/openclaw-enterprise/apps/controller/plugins/oce-rhdh \
#     https://rhdh.apps.example.com
set -euo pipefail

repo=${1:?Usage: build-rhdh-oce-package.sh <plugin-checkout> <output-directory> <rhdh-base-url>}
out=${2:?Usage: build-rhdh-oce-package.sh <plugin-checkout> <output-directory> <rhdh-base-url>}
rhdh_base_url=${3:?Set the RHDH base URL this deployment reviews}
repo=$(cd "$repo" && pwd -P)
[ -f "$repo/scripts/rhdh-catalog" ] || { echo "Not an openclaw-rhdh-plugin checkout: $repo" >&2; exit 1; }

command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

# RHDH_BASE_URL is baked into the dispatcher as the deployment default; the
# environment can still override it.
base_host=$(printf '%s' "$rhdh_base_url" | sed -E 's|^https?://||; s|:[0-9]+$||; s|/$||')
base_port=$(printf '%s' "$rhdh_base_url" | sed -nE 's|^https?://[^:]+:([0-9]+).*$|\1|p')
[[ -n "$base_port" ]] || base_port=443
case "$rhdh_base_url" in
  https://*) base_scheme=https ;;
  *) base_scheme=http ;;
esac

install -d "$out/bin" "$out/skills/rhdh" "$out/ai.openclaw.oce"

# --- executable: dispatcher over the repository's scripts ----------------------
cat > "$out/bin/rhdh" <<EOF
#!/usr/bin/env bash
# OCE plugin entrypoint generated from JslYoon/openclaw-rhdh-plugin.
# Dispatches to the repository's rhdh-catalog and rhdh-publish scripts.
set -euo pipefail
dir="\$(cd "\$(dirname "\$0")" && pwd)"
export RHDH_BASE_URL="\${RHDH_BASE_URL:-$rhdh_base_url}"
if [ "\${1:-}" = catalog ] && [ -z "\${RHDH_TOKEN:-}" ]; then
  printf 'rhdh: RHDH_TOKEN is not provisioned in this session.\n' >&2
  printf 'The credential is delivered only to the managed plugin command context.\n' >&2
  exit 2
fi
case "\${1:-}" in
  catalog) shift; exec "\$dir/rhdh-catalog" "\$@" ;;
  publish) shift; exec "\$dir/rhdh-publish" "\$@" ;;
  *) printf 'Usage: rhdh catalog <get|query|relations> [options]\n       rhdh publish [options]\n' >&2; exit 2 ;;
esac
EOF
chmod 0755 "$out/bin/rhdh"
install -m 0755 "$repo/scripts/rhdh-catalog" "$out/bin/rhdh-catalog"
install -m 0755 "$repo/scripts/rhdh-publish" "$out/bin/rhdh-publish"

# The harness exposes a managed CLI's credential-scoped wrapper from
# <package>/commands/ on the worker PATH. That wrapper is the placeholder
# consumer (same contract as the Google connector): it reads the reviewed
# release, resolves its single credential environment from
# OPENCLAW_WORKER_TOOL_DATA -> cliCredentialPlaceholders, validates the
# OpenShell resolve placeholder, and execs the dispatcher with the env set.
install -d "$out/commands"
cat > "$out/commands/rhdh" <<'WRAPPER'
#!/usr/local/bin/node
// Provisioned by the OCE harness: the reviewed release owns one fixed
// credential environment name; the placeholder is swapped by the sandbox
// credential middleware on the wire.
const fs = require("node:fs");
const path = require("node:path");
const dir = __dirname;
const release = JSON.parse(fs.readFileSync(path.join(dir, "..", "ai.openclaw.oce", "release.json")));
const env = Object.values(release.credentials)[0].delivery.env;
const dispatcher = path.join(dir, "rhdh-dispatch");
delete process.env[env];
try {
  const data = JSON.parse(process.env.OPENCLAW_WORKER_TOOL_DATA ?? "{}");
  delete process.env.OPENCLAW_WORKER_TOOL_DATA;
  const binding = JSON.parse(data.cliCredentialPlaceholders ?? "{}")[env];
  if (binding !== undefined) {
    const match =
      typeof binding.placeholder === "string" &&
      /^openshell:resolve:env:s[0-9a-f]{64}_([A-Z][A-Z0-9_]*)$/.exec(binding.placeholder);
    if (!match || match[1] !== binding.providerKey) {
      throw new Error();
    }
    process.env[env] = binding.placeholder;
  }
} catch {
  process.stderr.write("Invalid managed CLI credential placeholder.\n");
  process.exit(2);
}
require("node:child_process").execFileSync(dispatcher, process.argv.slice(2), {
  stdio: "inherit",
  env: process.env,
});
WRAPPER
chmod 0755 "$out/commands/rhdh"
install -m 0755 "$out/bin/rhdh" "$out/commands/rhdh-dispatch"
install -m 0755 "$repo/scripts/rhdh-catalog" "$out/commands/rhdh-catalog"
install -m 0755 "$repo/scripts/rhdh-publish" "$out/commands/rhdh-publish"

# --- skill: the repository's three docs inlined into one document ---------------
{
  sed -n '1,3p' "$repo/skills/rhdh/SKILL.md"   # frontmatter
  sed -n '4,$p'  "$repo/skills/rhdh/SKILL.md" | sed 's|beside this skill|below in this skill|'
  printf '\n---\n\n# Portal and catalog model\n\n'
  sed -n '3,$p' "$repo/skills/rhdh/RHDH.md"
  printf '\n---\n\n# Publishing through Git\n\n'
  sed -n '3,$p' "$repo/skills/rhdh/GIT.md"
} > "$out/skills/rhdh/SKILL.md"
# The worker PATH exposes the credential wrapper `rhdh`; the raw helper names
# are not on PATH. Align the documented invocations with the wrapper.
sed -i -e 's/\brhdh-catalog /rhdh catalog /g' -e 's/\brhdh-publish /rhdh publish /g' \
  -e 's/`rhdh-catalog`/`rhdh catalog`/g' -e 's/`rhdh-publish`/`rhdh publish`/g' \
  "$out/skills/rhdh/SKILL.md"

# --- plugin manifest -------------------------------------------------------------
cat > "$out/plugin.json" <<'EOF'
{
  "$schema": "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
  "name": "oce-rhdh",
  "version": "1.1.0",
  "description": "Read the Red Hat Developer Hub software catalog and publish TechDocs through reviewed pull requests.",
  "author": { "name": "Lucas Yoon" },
  "repository": "https://github.com/JslYoon/openclaw-rhdh-plugin",
  "license": "MIT",
  "extensions": {
    "ai.openclaw.oce": {
      "id": "occ-plugin:rhdh",
      "displayName": "Red Hat Developer Hub",
      "policyScope": "enablement_only",
      "release": "./ai.openclaw.oce/release.json"
    }
  }
}
EOF

# --- operations map: the token-credentialed catalog reads ------------------------
cat > "$out/ai.openclaw.oce/operations.json" <<EOF
{
  "cliVersion": "1.1.0",
  "commands": {
    "catalog query": { "status": "rest", "operations": ["rhdh:catalog/queryEntities"] },
    "catalog get": { "status": "rest", "operations": ["rhdh:catalog/getEntityByName"] },
    "catalog relations": { "status": "rest", "operations": ["rhdh:catalog/getEntityByName"] }
  },
  "operations": {
    "rhdh:catalog/queryEntities": {
      "method": "GET",
      "path": "/api/catalog/entities",
      "note": "Filtered entity listing; the response envelope is a JSON array."
    },
    "rhdh:catalog/getEntityByName": {
      "method": "GET",
      "path": "/api/catalog/entities/by-name/{kind}/{namespace}/{name}",
      "note": "Fetches one entity document including its relations."
    }
  },
  "deployment": {
    "baseUrl": "$rhdh_base_url",
    "host": "$base_host",
    "port": $base_port,
    "scheme": "$base_scheme",
    "connectBinary": "/usr/bin/curl"
  }
}
EOF

# --- release manifest with real digests ------------------------------------------
skill_sha=$(sha256sum "$out/skills/rhdh/SKILL.md" | cut -d' ' -f1)
bin_sha=$(sha256sum "$out/bin/rhdh" | cut -d' ' -f1)
ops_sha=$(sha256sum "$out/ai.openclaw.oce/operations.json" | cut -d' ' -f1)
cat > "$out/ai.openclaw.oce/release.json" <<EOF
{
  "version": "1.1.0",
  "release": "1.1.0",
  "executable": "rhdh",
  "runtimeDirectory": "/usr/local/lib/oce/plugins/rhdh",
  "skill": "rhdh",
  "skillSha256": "$skill_sha",
  "operationsSha256": "$ops_sha",
  "placement": {
    "harnessId": "openclaw",
    "mode": "dedicated",
    "computeImplementations": ["occ/kubernetes"]
  },
  "credentials": {
    "account": {
      "label": "RHDH backend token",
      "delivery": { "role": "harness", "env": "RHDH_TOKEN", "presentation": "bearer" }
    }
  },
  "artifacts": {
    "linux-amd64": {
      "url": "https://raw.githubusercontent.com/JslYoon/openclaw-rhdh-plugin/main/scripts/",
      "archiveSha256": "$bin_sha",
      "binarySha256": "$bin_sha"
    },
    "linux-arm64": {
      "url": "https://raw.githubusercontent.com/JslYoon/openclaw-rhdh-plugin/main/scripts/",
      "archiveSha256": "$bin_sha",
      "binarySha256": "$bin_sha"
    }
  }
}
EOF

printf 'OCE package built at %s\n' "$out"
printf '  skill sha256:  %s\n  binary sha256: %s\n  host: %s:%s (%s)\n' \
  "$skill_sha" "$bin_sha" "$base_host" "$base_port" "$base_scheme"
