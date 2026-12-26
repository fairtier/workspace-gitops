#!/usr/bin/env bash
# Runs the PVC health script from templates/helmchartconfig.yaml against the
# claim states it has to tell apart. Needs helm 3, yq (mikefarah, v4) and a
# Lua 5.1 interpreter (lua5.1 or luajit; ArgoCD runs gopher-lua, which is 5.1).
# Prints what failed and exits non-zero.
set -uo pipefail
chart=$(cd "$(dirname "$0")/.." && pwd)
lua=$(command -v lua5.1 || command -v luajit || true)
[[ -n "$lua" ]] || { echo "FAIL no lua5.1 or luajit on PATH"; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

helm template argocd "$chart" --set argocdChartVersion=0.0.0 --show-only templates/helmchartconfig.yaml |
  yq '.spec.valuesContent' | yq '.configs.cm."resource.customizations.health.PersistentVolumeClaim"' >"$tmp/health.lua"
[[ -s "$tmp/health.lua" && "$(head -c 4 "$tmp/health.lua")" != "null" ]] || { echo "FAIL PVC health script not rendered"; exit 1; }

cat >"$tmp/run.lua" <<'LUA'
local script = assert(loadfile(arg[1]))
local optin = { ["fairtier.com/healthy-until-first-consumer"] = "true" }
local optin_scheduled = { ["fairtier.com/healthy-until-first-consumer"] = "true", ["volume.kubernetes.io/selected-node"] = "box" }
local cases = {
  { "bound", { metadata = {}, status = { phase = "Bound" } }, "Healthy" },
  { "lost", { metadata = {}, status = { phase = "Lost" } }, "Degraded" },
  { "pending, not opted in", { metadata = {}, status = { phase = "Pending" } }, "Progressing" },
  { "pending, other annotations", { metadata = { annotations = { foo = "true" } }, status = { phase = "Pending" } }, "Progressing" },
  { "pending, opted in, no pod yet", { metadata = { annotations = optin }, status = { phase = "Pending" } }, "Healthy" },
  { "pending, opted in, pod scheduled", { metadata = { annotations = optin_scheduled }, status = { phase = "Pending" } }, "Progressing" },
  { "pending, opted in, provisioning started (Immediate class)", { metadata = { annotations = { ["fairtier.com/healthy-until-first-consumer"] = "true", ["volume.kubernetes.io/storage-provisioner"] = "x" } }, status = { phase = "Pending" } }, "Progressing" },
  { "pending, opted in, provisioning started (beta key)", { metadata = { annotations = { ["fairtier.com/healthy-until-first-consumer"] = "true", ["volume.beta.kubernetes.io/storage-provisioner"] = "x" } }, status = { phase = "Pending" } }, "Progressing" },
  { "pending, opt-in not \"true\"", { metadata = { annotations = { ["fairtier.com/healthy-until-first-consumer"] = "yes" } }, status = { phase = "Pending" } }, "Progressing" },
  { "opted in, bound", { metadata = { annotations = optin_scheduled }, status = { phase = "Bound" } }, "Healthy" },
  { "no status yet", { metadata = {} }, "Unknown" },
}
local failed = 0
for _, c in ipairs(cases) do
  obj = c[2]
  local hs = script()
  if hs.status == c[3] then
    print("ok   " .. c[1] .. ": " .. hs.status)
  else
    print("FAIL " .. c[1] .. ": got " .. tostring(hs.status) .. ", want " .. c[3])
    failed = 1
  end
end
os.exit(failed)
LUA
"$lua" "$tmp/run.lua" "$tmp/health.lua"
