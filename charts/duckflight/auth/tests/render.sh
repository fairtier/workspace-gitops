#!/usr/bin/env bash
# Checks for charts/duckflight/auth: the render, and the script itself against
# a stub kubectl that keeps the Secret in a file, in each state a machine can
# be in. Run from anywhere with helm, jq, python3 and PyYAML on PATH.
set -uo pipefail
chart=$(cd "$(dirname "$0")/.." && pwd)
failed=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }

out=$(helm template duckflight-auth "$chart" --set authRotation=2026-12-27) || { echo "FAIL helm template"; exit 1; }
q() { python3 -c "
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
$1" <<<"$out"; }

got=$(q '
s = [d for d in docs if d["kind"] == "Secret"]
assert len(s) == 1, s
s = s[0]; a = s["metadata"]["annotations"]
print(s["metadata"]["name"], s.get("type"), "data" in s or "stringData" in s, a["argocd.argoproj.io/sync-options"], a["fairtier.com/rotation-requested"], a["argocd.argoproj.io/sync-wave"])')
[[ "$got" == "duckflight-auth-secrets Opaque False Prune=false,Delete=false 2026-12-27 -2" ]] &&
  ok "render: the Secret, without data, never pruned, carrying the lever" || bad "render: secret $got"

got=$(q '
j = [d for d in docs if d["kind"] == "Job"][0]
a = j["metadata"]["annotations"]; t = j["spec"]["template"]["spec"]
env = {e["name"]: e["value"] for e in t["containers"][0]["env"]}
print(a["argocd.argoproj.io/hook"], a["argocd.argoproj.io/sync-wave"], t["serviceAccountName"], env["SECRET"], env["ROTATION"], t["volumes"][0]["configMap"]["name"], t["volumes"][1]["emptyDir"]["medium"])')
[[ "$got" == "Sync -1 duckflight-auth duckflight-auth-secrets 2026-12-27 duckflight-auth Memory" ]] &&
  ok "render: Sync hook at wave -1, script from the diffed ConfigMap, values in memory" || bad "render: job $got"

got=$(q '
for d in docs:
    if d["kind"] == "Role":
        for r in d["rules"]:
            print(r["resources"][0], ",".join(r["verbs"]), ",".join(r.get("resourceNames", ["*"])))')
want=$'secrets get,patch duckflight-auth-secrets\ndeployments get,patch duckflight,workspace-api'
[[ "$got" == "$want" ]] && ok "rbac: that Secret and the two Deployments, nothing else" || bad "rbac: $got"

script=$(q '
print([d for d in docs if d["kind"] == "ConfigMap"][0]["data"]["auth.sh"])')

# --- the script against a stub kubectl ------------------------------------
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/work"
printf '%s\n' "$script" > "$tmp/auth.sh"
cat > "$tmp/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# Secret in $STATE (JSON). DEPLOY=yes|no|forbidden; FAIL_RESTART=1 fails a restart.
echo "$*" >> "$LOG"
case "$1 $2" in
  "get secret") cat "$STATE"; exit 0 ;;
  "patch secret")
    python3 - "$STATE" "$7" <<'PY' || exit 1
import base64, json, sys
state, patch = sys.argv[1], json.load(open(sys.argv[2]))
s = json.load(open(state))
md = patch.get("metadata", {})
if "resourceVersion" in md and md["resourceVersion"] != s["metadata"]["resourceVersion"]:
    print("Error from server (Conflict)", file=sys.stderr); sys.exit(1)
ann = s["metadata"].setdefault("annotations", {})
for k, v in md.get("annotations", {}).items():
    if v is None: ann.pop(k, None)
    else: ann[k] = v
for k, v in patch.get("stringData", {}).items():
    s.setdefault("data", {})[k] = base64.b64encode(v.encode()).decode()
s["metadata"]["resourceVersion"] = str(int(s["metadata"]["resourceVersion"]) + 1)
json.dump(s, open(state, "w"))
PY
    exit 0 ;;
  "get deployment")
    case $DEPLOY in yes) echo "deployment.apps/$3"; exit 0 ;; no) echo "Error from server (NotFound): deployments.apps \"$3\" not found" >&2; exit 1 ;; *) echo "Error from server (Forbidden): $3" >&2; exit 1 ;; esac ;;
  "rollout restart") [ "${FAIL_RESTART:-}" = 1 ] && exit 1; exit 0 ;;
esac
echo "unexpected kubectl $*" >&2; exit 1
STUB
chmod +x "$tmp/bin/kubectl"

secret() { # secret <json object of data, plain> [annotations json]
  python3 -c '
import base64, json, sys
d = {k: base64.b64encode(v.encode()).decode() for k, v in json.loads(sys.argv[1]).items()}
print(json.dumps({"metadata": {"name": "duckflight-auth-secrets", "resourceVersion": "1",
  "annotations": json.loads(sys.argv[2])}, "data": d}))' "$1" "${2:-{\}}" > "$tmp/state.json"
}
run() { # run <rotation> [deploy]
  : > "$tmp/log"
  PATH="$tmp/bin:$PATH" LOG="$tmp/log" STATE="$tmp/state.json" DEPLOY="${2:-yes}" WORK="$tmp/work" \
    SECRET=duckflight-auth-secrets BASIC_USERNAME=duckflight_user ROTATION="$1" \
    bash "$tmp/auth.sh" > "$tmp/out" 2>&1
}
val() { jq -r --arg k "$1" '.data[$k] // "" | @base64d' "$tmp/state.json"; }
ann() { jq -r --arg k "$1" '.metadata.annotations[$k] // ""' "$tmp/state.json"; }
restarts() { grep -c '^rollout restart' "$tmp/log"; }
leaks() { # no value in the output or in any kubectl argument, no file left
  local v; for v in "$@"; do [ -n "$v" ] && grep -qF -- "$v" "$tmp/out" "$tmp/log" && return 0; done
  [ -n "$(ls -A "$tmp/work")" ]
}

full='{"auth-tokens":"TOKENold","auth-users":"duckflight_user:PASSold","basic-username":"duckflight_user","basic-password":"PASSold"}'

# 1. Adoption: cloud-init's complete Secret, no lever.
secret "$full"; run ""; rc=$?
if [[ $rc == 0 && $(val auth-tokens) == TOKENold && $(val basic-password) == PASSold && $(val auth-users) == duckflight_user:PASSold && $(restarts) == 0 ]] && ! grep -q '^patch' "$tmp/log"; then
  ok "adoption: a complete Secret is not written, nothing restarts"; else bad "adoption: rc $rc $(cat "$tmp/out")"; fi

# 2. New machine: empty Secret, no lever, no Deployments yet.
secret '{}'; run "" no; rc=$?
tok=$(val auth-tokens) pw=$(val basic-password)
if [[ $rc == 0 && $tok =~ ^[0-9a-f]{64}$ && $pw =~ ^[A-Za-z0-9]{32}$ && $(val basic-username) == duckflight_user && $(val auth-users) == "duckflight_user:$pw" && -z $(ann fairtier.com/rotation) ]]; then
  ok "new machine: token, user and password made, in the shape DuckFlight reads"; else bad "new machine: rc $rc $(cat "$tmp/out")"; fi
leaks "$tok" "$pw" && bad "new machine: a value printed or a file left" || ok "new machine: no value printed, no file left"
run "" no; [[ $(val auth-tokens) == "$tok" && $(val basic-password) == "$pw" ]] && ok "new machine: the second run keeps them" || bad "new machine: second run changed values"

# 3. New machine with the lever set: counts as rotated.
secret '{}'; run 2026-12-27 no; rc=$?
[[ $rc == 0 && -n $(val auth-tokens) && $(ann fairtier.com/rotation) == 2026-12-27 && -z $(ann fairtier.com/rotation-pending) ]] &&
  ok "new machine with a lever: made and marked rotated" || bad "new machine with a lever: rc $rc $(cat "$tmp/out")"

# 4. Only the token missing: only the token is made.
secret '{"auth-users":"duckflight_user:PASSold","basic-username":"duckflight_user","basic-password":"PASSold"}'; run ""; rc=$?
[[ $rc == 0 && -n $(val auth-tokens) && $(val basic-password) == PASSold && $(restarts) == 2 ]] &&
  ok "missing token: made, Basic login untouched, both restarted" || bad "missing token: rc $rc $(cat "$tmp/out")"

# 5. An incomplete Basic login is reported and left.
secret '{"auth-tokens":"TOKENold","basic-username":"duckflight_user"}'; run ""; rc=$?
[[ $rc == 0 && -z $(val basic-password) && $(val auth-tokens) == TOKENold ]] && grep -q WARNING "$tmp/out" &&
  ok "incomplete Basic login: left as it is, with a WARNING" || bad "incomplete Basic login: rc $rc $(cat "$tmp/out")"

# 6. Rotation of an adopted Secret, another user in auth-users kept.
secret '{"auth-tokens":"TOKENold","auth-users":"bi:other,duckflight_user:PASSold","basic-username":"duckflight_user","basic-password":"PASSold"}'
run 2026-12-27; rc=$?
tok=$(val auth-tokens) pw=$(val basic-password)
if [[ $rc == 0 && $tok =~ ^[0-9a-f]{64}$ && $pw =~ ^[A-Za-z0-9]{32}$ && $(val auth-users) == "bi:other,duckflight_user:$pw" && $(restarts) == 2 && $(ann fairtier.com/rotation) == 2026-12-27 && -z $(ann fairtier.com/rotation-pending) ]]; then
  ok "rotation: new token and password, other users kept, both restarted, marked"; else bad "rotation: rc $rc $(cat "$tmp/out")"; fi
leaks "$tok" "$pw" TOKENold PASSold && bad "rotation: a value printed or a file left" || ok "rotation: no value printed, no file left"
run 2026-12-27; [[ $(val auth-tokens) == "$tok" && $(restarts) == 0 ]] && ok "rotation: the next sync changes nothing" || bad "rotation: repeated"

# 7. A rotation that stops before the restarts finishes without new values.
secret "$full"
: > "$tmp/log"
PATH="$tmp/bin:$PATH" LOG="$tmp/log" STATE="$tmp/state.json" DEPLOY=yes FAIL_RESTART=1 WORK="$tmp/work" \
  SECRET=duckflight-auth-secrets BASIC_USERNAME=duckflight_user ROTATION=2026-12-27 bash "$tmp/auth.sh" > "$tmp/out" 2>&1; rc=$?
tok=$(val auth-tokens)
[[ $rc != 0 && $tok != TOKENold && $(ann fairtier.com/rotation-pending) == 2026-12-27 && -z $(ann fairtier.com/rotation) ]] &&
  ok "interrupted rotation: fails, values kept as pending" || bad "interrupted rotation: rc $rc $(cat "$tmp/out")"
run 2026-12-27; rc=$?
[[ $rc == 0 && $(val auth-tokens) == "$tok" && $(restarts) == 2 && $(ann fairtier.com/rotation) == 2026-12-27 && -z $(ann fairtier.com/rotation-pending) ]] &&
  ok "interrupted rotation: the rerun restarts and marks, same values" || bad "interrupted rotation rerun: rc $rc $(cat "$tmp/out")"

# 7b. The lever moved away while a rotation was pending: restart, clear.
secret "$full" '{"fairtier.com/rotation-pending":"2026-12-27"}'; run ""; rc=$?
[[ $rc == 0 && $(restarts) == 2 && -z $(ann fairtier.com/rotation-pending) && $(val auth-tokens) == TOKENold ]] &&
  ok "stale pending rotation: restarts, clears, writes nothing" || bad "stale pending: rc $rc $(cat "$tmp/out")"

# 7c. auth-users without the read-only user is reported.
secret '{"auth-tokens":"T","auth-users":"other:x","basic-username":"other","basic-password":"x"}'; run ""; rc=$?
[[ $rc == 0 ]] && grep -q "no user duckflight_user" "$tmp/out" && ok "auth-users without the read-only user: WARNING" || bad "missing ro user: rc $rc $(cat "$tmp/out")"

# 8. A Forbidden Deployment lookup fails the run instead of skipping it.
secret "$full"; run 2026-12-27 forbidden; rc=$?
[[ $rc != 0 && -z $(ann fairtier.com/rotation) ]] && ok "Forbidden is not absent" || bad "Forbidden: rc $rc"

# 9. A change between read and write fails instead of overwriting.
secret '{}'
cat > "$tmp/bin/kubectl.real" < "$tmp/bin/kubectl"
cat > "$tmp/bin/kubectl" <<STUB
#!/usr/bin/env bash
if [ "\$1 \$2" = "patch secret" ]; then
  python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); s["metadata"]["resourceVersion"]="9"; json.dump(s, open(sys.argv[1],"w"))' "\$STATE"
fi
exec bash "$tmp/bin/kubectl.real" "\$@"
STUB
run "" no; rc=$?
[[ $rc != 0 && -z $(val auth-tokens) ]] && ok "concurrent change: write refused, nothing overwritten" || bad "concurrent change: rc $rc"

exit $failed
