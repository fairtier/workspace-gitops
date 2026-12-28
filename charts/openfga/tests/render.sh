#!/usr/bin/env bash
# Render checks for OpenFGA's database role (db-role.yaml) and its accounts:
# run from anywhere with kubectl and yq (v4) on PATH. Prints what failed and exits non-zero.
set -uo pipefail
dir=$(cd "$(dirname "$0")/.." && pwd)
failed=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }
has() { [[ "$1" == *"$2"* ]]; }
expect() { if has "$2" "$3"; then ok "$1"; else bad "$1: missing $3"; fi; }
refuse() { if has "$2" "$3"; then bad "$1: found $3"; else ok "$1"; fi; }

out=$(kubectl kustomize "$dir" 2>&1)
expect "role: hook" "$out" "name: openfga-db-role"
expect "role: owner of its database" "$out" "ALTER DATABASE %I OWNER TO openfga"
expect "role: nobody else connects" "$out" "REVOKE ALL ON DATABASE openfga FROM PUBLIC"
expect "role: hook runs as its own account" "$out" "serviceAccountName: openfga-db-role"
refuse "role: no superuser URI" "$out" "openfga-postgres"
n=$(grep -c 'name: OPENFGA_DATASTORE_USERNAME' <<< "$out")
if [ "$n" = 2 ]; then ok "role: migration and server sign in as it"; else bad "role: OPENFGA_DATASTORE_USERNAME $n times, want 2"; fi
n=$(grep -c 'value: openfga$' <<< "$out")
if [ "$n" -ge 2 ]; then ok "role: user openfga"; else bad "role: user openfga only $n times"; fi

# Least privilege (ARCHITECTURE.md#hook-service-accounts): each account's
# exact rules, what is bound to which, and who runs as which. A rule added,
# widened or moved to another account fails here.
all=$out
rules() { printf '%s\n' "$1" | yq -o=json -I=0 "select(.kind == \"Role\" and .metadata.name == \"$2\") | .rules" | grep -v '^\[\]$'; }
binding() { printf '%s\n' "$1" | yq -o=json -I=0 "select(.kind == \"RoleBinding\" and .metadata.name == \"$2\") | [.roleRef.name, .subjects]" | grep -v '^\[\]$'; }
accounts() { printf '%s\n' "$1" | yq -N 'select(.kind == "Job" or .kind == "CronJob" or .kind == "Deployment" or .kind == "StatefulSet" or .kind == "DaemonSet") | .metadata.name + "=" + ((.spec.template.spec.serviceAccountName // .spec.jobTemplate.spec.template.spec.serviceAccountName) // "default")' | LC_ALL=C sort | paste -sd' '; }
same() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: $2"; fi; }
# Every Role, as JSON lines: a parse failure must not pass the checks below
# by printing nothing. A rule touches Secrets if it names them or "*", and
# empty resourceNames means every name.
allroles() { printf '%s\n' "$1" | yq -o=json -I=0 'select(.kind == "Role" or .kind == "ClusterRole")' | grep -v '^\[\]$'; }
touches='((.resources | contains(["secrets"])) or (.resources | contains(["*"])))'
wide() { printf '%s\n' "$1" | yq -p=json -o=json -I=0 ".rules[] | select($touches and ((.resourceNames // []) | length == 0) and ((.verbs - [\"create\"]) | length > 0))"; }
creators() { printf '%s\n' "$1" | yq -p=json -N "select(.rules | any_c($touches and ((.verbs | contains([\"create\"])) or (.verbs | contains([\"*\"]))))) | .metadata.name" | LC_ALL=C sort -u | paste -sd' '; }
wildcards() { printf '%s\n' "$1" | yq -p=json -o=json -I=0 '.rules[] | select((.verbs | contains(["*"])) or (.resources | contains(["*"])) or (.apiGroups | contains(["*"])))'; }
same "rbac: seed rules" "$(rules "$all" openfga-seed)" \
  '[{"apiGroups":[""],"resourceNames":["openfga-auth"],"resources":["secrets"],"verbs":["get"]},{"apiGroups":[""],"resources":["secrets"],"verbs":["create"]},{"apiGroups":["apps"],"resourceNames":["openfga","lakekeeper"],"resources":["deployments"],"verbs":["get"]}]'
same "rbac: seed bound to its account" "$(binding "$all" openfga-seed)" '["openfga-seed",[{"kind":"ServiceAccount","name":"openfga-seed","namespace":"fairtier-system"}]]'
same "rbac: db-role rules" "$(rules "$all" openfga-db-role)" \
  '[{"apiGroups":[""],"resourceNames":["openfga-db"],"resources":["secrets"],"verbs":["get"]},{"apiGroups":[""],"resources":["secrets"],"verbs":["create"]}]'
same "rbac: db-role bound to its account" "$(binding "$all" openfga-db-role)" '["openfga-db-role",[{"kind":"ServiceAccount","name":"openfga-db-role","namespace":"fairtier-system"}]]'
# Every pod spec in the app is listed here.
same "rbac: who runs as which account" "$(accounts "$all")" \
  "openfga-db-role=openfga-db-role openfga-migrate=default openfga-seed=openfga-seed openfga=default"
roles=$(allroles "$all")
[ "$(printf '%s\n' "$roles" | grep -c .)" -eq 2 ] && ok "rbac: two Roles" || bad "rbac: Roles are $roles"
same "rbac: no unnamed Secret read or write" "$(wide "$roles")" ""
same "rbac: who may create Secrets" "$(creators "$roles")" "openfga-db-role openfga-seed"
same "rbac: no wildcards" "$(wildcards "$roles")" ""
# Every account, Role and binding at wave -2, before the hooks (wave -1) and
# the workloads that run as them.
same "rbac: accounts before the hooks" "$(printf '%s\n' "$all" | yq -N 'select(.kind == "ServiceAccount" or .kind == "Role" or .kind == "RoleBinding") | select(.metadata.annotations."argocd.argoproj.io/sync-wave" != "-2") | .kind + "/" + .metadata.name')" ""

exit $failed
