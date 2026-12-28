#!/usr/bin/env bash
# Render checks for Gitea's database role (templates/db-role.yaml) and its
# accounts: run from anywhere with helm 3 and yq (v4) on PATH. Prints what failed and exits non-zero.
set -uo pipefail
chart=$(cd "$(dirname "$0")/.." && pwd)
failed=0

render() { helm template gitea "$chart" -n fairtier-system "$@" 2>&1; }
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }
has() { [[ "$1" == *"$2"* ]]; }
expect() { if has "$2" "$3"; then ok "$1"; else bad "$1: missing $3"; fi; }
refuse() { if has "$2" "$3"; then bad "$1: found $3"; else ok "$1"; fi; }
fails() { local out; if out=$(helm template gitea "$chart" -n fairtier-system "${@:3}" 2>&1); then bad "$1: rendered"; elif has "$out" "$2"; then ok "$1"; else bad "$1: other error: $out"; fi; }

out=$(render)
expect "role: hook" "$out" "name: gitea-db-role"
expect "role: Gitea signs in as it" "$out" $'GITEA__database__USER\n              value: "gitea"'
expect "role: its password" "$out" $'name: gitea-db\n                  key: password'
refuse "role: no superuser password for Gitea" "$(helm template gitea "$chart" --show-only templates/statefulset.yaml)" "postgres-password"
refuse "role: gitea-init reads as the role" "$(helm template gitea "$chart" --show-only templates/init-job.yaml)" "postgres-password"
expect "role: owner of its database" "$out" "ALTER DATABASE %I OWNER TO gitea"
expect "role: nobody else connects" "$out" "REVOKE ALL ON DATABASE gitea FROM PUBLIC"
expect "role: hook runs as its own account" "$(render --show-only templates/db-role.yaml)" "serviceAccountName: gitea-db-role"

out=$(render --set database.user=postgres)
refuse "rollback: no role hook" "$out" "name: gitea-db-role"
expect "rollback: superuser again" "$out" $'GITEA__database__USER\n              value: "postgres"'
expect "rollback: superuser password" "$out" "key: postgres-password"

# Webhooks to the API's in-cluster address are admitted, public ones still.
expect "webhooks: workspace-api admitted" "$(helm template gitea "$chart" --show-only templates/statefulset.yaml)" $'GITEA__security__ALLOWED_HOST_LIST\n              value: "external,workspace-api"'

fails "plain role name only" "plain lower-case Postgres role name" --set 'database.user=a;b'

# The seed creates applications with the `web` pair and needs nothing else
# from Casdoor's init data, which holds every box application's secret and
# the organization admin's password: it mounts web-oidc's two keys only.
seed_job=$(render --show-only templates/seed-job.yaml)
refuse "web pair: casdoor-init-data not mounted" "$seed_job" "secretName: casdoor-init-data"
refuse "web pair: init_data.json not read" "$seed_job" "init_data.json"
expect "web pair: web-oidc's two keys mounted" "$seed_job" $'secretName: web-oidc\n            items:\n              - key: client-id\n                path: client-id\n              - key: client-secret\n                path: client-secret'
expect "web pair: mounted where it is read" "$seed_job" $'- name: casdoor-web\n              mountPath: /casdoor-web'
expect "web pair: id read from the mount" "$seed_job" 'API_ID=$(cat /casdoor-web/client-id)'
expect "web pair: secret read from the mount" "$seed_job" 'API_SECRET=$(cat /casdoor-web/client-secret)'

# Least privilege (ARCHITECTURE.md#hook-service-accounts): each account's
# exact rules, what is bound to which, and who runs as which. A rule added,
# widened or moved to another account fails here.
all=$(render)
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
same "rbac: seed rules" "$(rules "$all" gitea-seed)" \
  '[{"apiGroups":[""],"resources":["secrets"],"resourceNames":["gitea-secrets"],"verbs":["get"]},{"apiGroups":[""],"resources":["secrets"],"verbs":["create"]}]'
same "rbac: seed bound to its account" "$(binding "$all" gitea-seed)" '["gitea-seed",[{"kind":"ServiceAccount","name":"gitea-seed"}]]'
same "rbac: db-role rules" "$(rules "$all" gitea-db-role)" \
  '[{"apiGroups":[""],"resources":["secrets"],"resourceNames":["gitea-db"],"verbs":["get"]},{"apiGroups":[""],"resources":["secrets"],"verbs":["create"]}]'
same "rbac: db-role bound to its account" "$(binding "$all" gitea-db-role)" '["gitea-db-role",[{"kind":"ServiceAccount","name":"gitea-db-role"}]]'
# Every pod spec in the chart is listed here.
same "rbac: who runs as which account" "$(accounts "$all")" \
  "gitea-db-role=gitea-db-role gitea-init=default gitea-repo-access-sync=default gitea-seed=gitea-seed gitea=default"
roles=$(allroles "$all")
[ "$(printf '%s\n' "$roles" | grep -c .)" -eq 2 ] && ok "rbac: two Roles" || bad "rbac: Roles are $roles"
same "rbac: no unnamed Secret read or write" "$(wide "$roles")" ""
same "rbac: who may create Secrets" "$(creators "$roles")" "gitea-db-role gitea-seed"
same "rbac: no wildcards" "$(wildcards "$roles")" ""
# Every account, Role and binding at wave -2, before the hooks (wave -1) and
# the workloads that run as them.
same "rbac: accounts before the hooks" "$(printf '%s\n' "$all" | yq -N 'select(.kind == "ServiceAccount" or .kind == "Role" or .kind == "RoleBinding") | select(.metadata.annotations."argocd.argoproj.io/sync-wave" != "-2") | .kind + "/" + .metadata.name')" ""
# Rolled back to the superuser, the seed keeps its rules and nothing else is made.
all=$(render --set database.user=postgres)
same "rollback: seed rules unchanged" "$(rules "$all" gitea-seed)" \
  '[{"apiGroups":[""],"resources":["secrets"],"resourceNames":["gitea-secrets"],"verbs":["get"]},{"apiGroups":[""],"resources":["secrets"],"verbs":["create"]}]'
same "rollback: one Role" "$(allroles "$all" | grep -c .)" "1"

exit $failed
