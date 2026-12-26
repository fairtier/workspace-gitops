#!/usr/bin/env bash
# Checks for the superuser Job (superuser-job.yaml, superuser-configmap.yaml,
# superuser-rbac.yaml): the render, and the script itself against a stub
# kubectl in each state a machine can be in. Run from anywhere with kubectl
# (kustomize), python3 and PyYAML on PATH.
set -uo pipefail
chart=$(cd "$(dirname "$0")/.." && pwd)
failed=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }
has() { [[ "$1" == *"$2"* ]]; }
expect() { if has "$2" "$3"; then ok "$1"; else bad "$1: missing $3"; fi; }

out=$(kubectl kustomize "$chart")
job=$(python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"] == "Job" and d["metadata"]["name"] == "postgres-superuser":
        a = d["metadata"]["annotations"]; t = d["spec"]["template"]["spec"]
        print(a["argocd.argoproj.io/hook"], a["argocd.argoproj.io/sync-wave"], t["serviceAccountName"], t["volumes"][0]["configMap"]["name"])' <<<"$out")
if [[ "$job" == "Sync -1 postgres-superuser postgres-superuser" ]]; then ok "render: Sync hook at wave -1, own account, script from the diffed ConfigMap"; else bad "render: job $job"; fi
waves=$(python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["metadata"]["name"] == "postgres-superuser" and d["kind"] != "Job":
        print(d["kind"], d["metadata"]["annotations"]["argocd.argoproj.io/sync-wave"])' <<<"$out" | sort | tr '\n' ' ')
if [[ "$waves" == "ConfigMap -2 Role -2 RoleBinding -2 ServiceAccount -2 " ]]; then ok "render: its RBAC and script at wave -2"; else bad "render: waves $waves"; fi
sts=$(python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"] == "StatefulSet":
        print((d["metadata"].get("annotations") or {}).get("argocd.argoproj.io/sync-wave", "0"))' <<<"$out")
[[ "$sts" == 0 ]] && ok "render: StatefulSet after it (wave 0)" || bad "render: StatefulSet wave $sts"

# Every resource it touches, from the Role, against what the script calls.
rules=$(python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"] == "Role" and d["metadata"]["name"] == "postgres-superuser":
        for r in d["rules"]:
            print(r["resources"][0], ",".join(r["verbs"]), ",".join(r.get("resourceNames", ["*"])))' <<<"$out")
want=$'secrets get postgres-credentials\nsecrets create *\nsecrets delete casdoor-conf,openfga-postgres,lakekeeper-postgres\npersistentvolumeclaims get data-postgresql-0'
if [[ "$rules" == "$want" ]]; then ok "rbac: exactly what the script needs"; else bad "rbac: $rules"; fi

script=$(python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "postgres-superuser":
        print(d["data"]["superuser.sh"])' <<<"$out")

# A stub kubectl: SECRET and PVC are "yes", "no" or "forbidden"; it logs
# every call.
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat > "$tmp/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$LOG"
state() { case $1 in yes) exit 0 ;; no) echo "Error from server (NotFound): $2 not found" >&2; exit 1 ;; *) echo "Error from server (Forbidden): $2" >&2; exit 1 ;; esac; }
case "$1 $2" in
  "get secret") state "$SECRET" "secrets \"$3\"" ;;
  "get pvc") state "$PVC" "persistentvolumeclaims \"$3\"" ;;
  "create secret") f=${5#--from-file=postgres-password=}; wc -c < "$f" | tr -d ' ' > "$tmp_len"; exit 0 ;;
  "delete secret") exit 0 ;;
esac
echo "unexpected kubectl $*" >&2; exit 1
STUB
chmod +x "$tmp/bin/kubectl"
run() { # <secret> <pvc>
  : > "$tmp/log"; rm -f "$tmp/len"
  (cd "$tmp" && PATH="$tmp/bin:$PATH" LOG="$tmp/log" tmp_len="$tmp/len" SECRET=$1 PVC=$2 TMPDIR="$tmp" \
    bash -c "$(sed 's|/tmp/password|'"$tmp"'/password|g' <<<"$script")" >/dev/null 2>&1)
}

run yes no; rc=$?
log=$(cat "$tmp/log")
if [[ $rc == 0 ]] && ! has "$log" "create"; then ok "existing Secret: kept"; else bad "existing Secret: rc $rc, $log"; fi
expect "existing Secret: old DSNs deleted" "$log" $'delete secret casdoor-conf --ignore-not-found\ndelete secret openfga-postgres --ignore-not-found\ndelete secret lakekeeper-postgres --ignore-not-found'

run no no; rc=$?
if [[ $rc == 0 ]] && [[ "$(cat "$tmp/len" 2>/dev/null)" == 40 ]]; then ok "new machine: a 40-character password made"; else bad "new machine: rc $rc, len $(cat "$tmp/len" 2>/dev/null)"; fi
[ ! -e "$tmp/password" ] && ok "new machine: no password file left" || bad "new machine: password file left"

run no yes; rc=$?
if [[ $rc != 0 ]] && ! has "$(cat "$tmp/log")" "create"; then ok "data volume without Secret: stops, makes nothing"; else bad "data volume without Secret: rc $rc"; fi

run forbidden no; rc=$?
if [[ $rc != 0 ]] && ! has "$(cat "$tmp/log")" "create"; then ok "Forbidden is not absent"; else bad "Forbidden: rc $rc"; fi

run no forbidden; rc=$?
if [[ $rc != 0 ]] && ! has "$(cat "$tmp/log")" "create"; then ok "Forbidden volume read is not absent"; else bad "Forbidden volume: rc $rc"; fi

exit $failed
