#!/usr/bin/env bash
# The DuckFlight Application as charts/root renders it, with mcpEnabled on and
# off, and the DuckFlight chart (the OCI chart at duckflightChartVersion,
# pulled from ghcr.io) rendered with the value files that Application names.
# The read-only engine, its catalog client, its bucket allowlist and the
# memory share are on every machine, so the Basic login is read-only either
# way; mcpEnabled adds only the agents' token. Run from anywhere with helm,
# python3 and PyYAML on PATH, and network to ghcr.io.
set -uo pipefail
repo=$(cd "$(dirname "$0")/../../.." && pwd)
failed=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
version=$(python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["duckflightChartVersion"])' "$repo/charts/root/values.yaml")
helm pull oci://ghcr.io/fairtier/charts/duckflight --version "$version" --untar -d "$tmp" >/dev/null 2>&1 ||
  { echo "FAIL helm pull duckflight $version"; exit 1; }

for mcp in false true; do
  app=$(helm template root "$repo/charts/root" --show-only templates/duckflight.yaml \
    --set slug=t --set targetRevision=0000000000000000000000000000000000000000 --set mcpEnabled=$mcp 2>&1) ||
    { bad "mcpEnabled=$mcp: root render: $app"; continue; }
  # value files of the DuckFlight source, and the paths of the other sources
  mapfile -t files < <(python3 -c '
import sys, yaml
a = yaml.safe_load(sys.stdin)
src = a["spec"]["sources"]
for f in src[0]["helm"]["valueFiles"]:
    print(f)
for s in src[1:]:
    if "path" in s:
        print("path:" + s["path"])' <<<"$app")
  vf=() paths=()
  for f in "${files[@]}"; do
    case $f in path:*) paths+=("${f#path:}") ;; *) vf+=(-f "$repo/${f#\$values/}") ;; esac
  done
  if [[ $mcp == true ]]; then
    want_files="charts/duckflight/values.yaml charts/duckflight/values-agent-sql.yaml"
  else
    want_files="charts/duckflight/values.yaml"
  fi
  got_files=$(printf '%s\n' "${files[@]}" | grep -v '^path:' | sed 's|^\$values/||' | tr '\n' ' ' | sed 's/ $//')
  [[ $got_files == "$want_files" ]] && ok "mcpEnabled=$mcp: value files $got_files" || bad "mcpEnabled=$mcp: value files $got_files"
  has_token_chart=false
  for p in "${paths[@]}"; do [[ $p == charts/duckflight/agent-token ]] && has_token_chart=true; done
  [[ $has_token_chart == "$mcp" ]] && ok "mcpEnabled=$mcp: agent-token source present: $has_token_chart" || bad "mcpEnabled=$mcp: agent-token source $has_token_chart"

  out=$(helm template duckflight "$tmp/duckflight" -n fairtier-system "${vf[@]}" --set tenant=t --set otel.serviceName=duckflight-t 2>&1) ||
    { bad "mcpEnabled=$mcp: duckflight render: $out"; continue; }
  got=$(python3 -c '
import sys, yaml
d = [x for x in yaml.safe_load_all(sys.stdin) if x and x["kind"] == "Deployment"][0]
pod = d["spec"]["template"]["spec"]
c = [c for c in pod["containers"] if c["name"] == "duckflight"][0] if any(c["name"] == "duckflight" for c in pod["containers"]) else pod["containers"][0]
env = {e["name"]: e for e in c["env"]}
val = lambda k: env[k].get("value", "") if k in env else "-"
ref = lambda k: "%s/%s" % (env[k]["valueFrom"]["secretKeyRef"]["name"], env[k]["valueFrom"]["secretKeyRef"]["key"]) if k in env else "-"
vols = {v["name"]: v for v in pod.get("volumes", [])}
ro = vols.get("readonly-iceberg-credentials", {}).get("secret", {}).get("secretName", "-")
tok = vols.get("readonly-token", {}).get("secret", {}).get("secretName", "-")
for line in [
    "users " + val("AUTH_READONLY_USERS"),
    "catalog " + val("READ_ONLY_ICEBERG_CLIENT_ID_FILE") + " " + ro,
    "bucket " + ref("READ_ONLY_WAREHOUSE_BUCKET") + " " + val("READ_ONLY_ALLOWED_DIRECTORIES"),
    "main-bucket " + ref("WAREHOUSE_BUCKET"),
    "memory " + val("MEMORY_LIMIT") + " pool " + val("READ_ONLY_POOL_SIZE"),
    "token " + val("AUTH_READONLY_TOKENS_FILE") + " " + tok,
]:
    print(line)' <<<"$out" 2>&1)
  line() { grep "^$1 " <<<"$got" | cut -d' ' -f2-; }
  [[ $(line users) == duckflight_user ]] && ok "mcpEnabled=$mcp: the Basic login is read-only" || bad "mcpEnabled=$mcp: users $(line users) ($got)"
  [[ $(line catalog) == "/etc/duckflight/secrets/readonly-iceberg/client-id duckflight-readonly-iceberg-secrets" ]] &&
    ok "mcpEnabled=$mcp: the read-only engine has its own catalog client" || bad "mcpEnabled=$mcp: catalog $(line catalog)"
  [[ $(line bucket) == 'fairtier-storage/s3Bucket s3://$(READ_ONLY_WAREHOUSE_BUCKET)/' ]] &&
    ok "mcpEnabled=$mcp: the read-only engine reaches this machine's bucket only" || bad "mcpEnabled=$mcp: bucket $(line bucket)"
  [[ $(line main-bucket) == fairtier-storage/s3Bucket ]] && ok "mcpEnabled=$mcp: main engine allowlist kept" || bad "mcpEnabled=$mcp: main bucket $(line main-bucket)"
  [[ $(line memory) == "55% pool 2" ]] && ok "mcpEnabled=$mcp: 55% share, pool 2" || bad "mcpEnabled=$mcp: memory $(line memory)"
  if [[ $mcp == true ]]; then
    want='/etc/duckflight/secrets/readonly/token duckflight-agent-token'
  else
    # the chart's default: a key duckflight-auth-secrets does not have, read as unset
    want='/etc/duckflight/secrets/auth/auth-readonly-tokens -'
  fi
  [[ $(line token) == "$want" ]] && ok "mcpEnabled=$mcp: agents' token: $want" || bad "mcpEnabled=$mcp: token $(line token)"
done

# Nothing but the agents' token is agent-specific.
keys=$(python3 -c 'import sys, yaml; v = yaml.safe_load(open(sys.argv[1])); print(" ".join(sorted(v)), " ".join(sorted(v["auth"])))' "$repo/charts/duckflight/values-agent-sql.yaml")
[[ $keys == "auth readOnlyTokensSecret" ]] && ok "values-agent-sql.yaml holds only the agents' token" || bad "values-agent-sql.yaml keys: $keys"

exit $failed
