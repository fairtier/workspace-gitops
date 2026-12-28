#!/usr/bin/env bash
# Render checks for workspace-api's database role (templates/db-role.yaml)
# and its accounts: run from anywhere with helm 3 and yq (v4) on PATH. Prints what failed and exits non-zero.
set -uo pipefail
chart=$(cd "$(dirname "$0")/.." && pwd)
failed=0

render() { helm template workspace-api "$chart" -n fairtier-system "$@" 2>&1; }
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }
has() { [[ "$1" == *"$2"* ]]; }
expect() { if has "$2" "$3"; then ok "$1"; else bad "$1: missing $3"; fi; }
refuse() { if has "$2" "$3"; then bad "$1: found $3"; else ok "$1"; fi; }
fails() { local out; if out=$(helm template workspace-api "$chart" -n fairtier-system "${@:3}" 2>&1); then bad "$1: rendered"; elif has "$out" "$2"; then ok "$1"; else bad "$1: other error: $out"; fi; }

out=$(render)
expect "role: hook" "$out" "name: workspace-api-db-role"
expect "role: the API signs in as it" "$out" 'postgres://workspace_api:$(PGPASSWORD)@postgresql.fairtier-system.svc.cluster.local:5432/workspace_api?'
expect "role: its password" "$out" $'name: workspace-api-db\n                  key: password'
refuse "role: no superuser password for the API" "$(helm template workspace-api "$chart" --show-only templates/deployment.yaml)" "postgres-password"
expect "role: owner of its database" "$out" "ALTER DATABASE %I OWNER TO workspace_api"
expect "role: nobody else connects" "$out" "REVOKE ALL ON DATABASE workspace_api FROM PUBLIC"
expect "role: worker grants stay the superuser's" "$(helm template workspace-api "$chart" --show-only templates/worker-db-grants-job.yaml)" "psql -U postgres -d workspace_api"

out=$(render --set postgres.user=postgres)
refuse "rollback: no role hook" "$out" "name: workspace-api-db-role"
expect "rollback: superuser again" "$out" 'postgres://postgres:$(PGPASSWORD)@'
expect "rollback: superuser password" "$out" "key: postgres-password"

fails "plain role name only" "plain lower-case Postgres role name" --set 'postgres.user=a;b'

# The push webhooks' address (giteaWebhookURL): on by default, off when empty.
dep() { helm template workspace-api "$chart" -n fairtier-system --show-only templates/deployment.yaml "$@" 2>&1; }
expect "webhooks: address set" "$(dep)" $'WORKSPACE_GITEA_WEBHOOK_URL\n              value: "http://workspace-api:8080/webhooks/gitea/push"'
refuse "webhooks: empty turns them off" "$(dep --set giteaWebhookURL=)" "WORKSPACE_GITEA_WEBHOOK_URL"

# The API's own Gitea user (templates/gitea-user-job.yaml,
# ARCHITECTURE.md#service-gitea-users).
out=$(render)
expect "gitea user: hook" "$out" "name: workspace-api-gitea-user"
expect "gitea user: restricted" "$out" 'restricted: true, visibility: "private"'
expect "gitea user: admin on its repos" "$out" "for repo in rill transformations pipelines; do"
expect "gitea user: token minted for it" "$out" '"$GITEA/api/v1/users/$BOT/tokens" | jq -j'
expect "gitea user: never the admin" "$out" '[ "$BOT" != "$GITEA_USER" ]'
expect "gitea user: hooks diffed" "$(helm template workspace-api "$chart" --show-only templates/seed-revision-configmap.yaml)" 'giteaUserSha:'
expect "gitea user: revoke hook diffed" "$(helm template workspace-api "$chart" --show-only templates/seed-revision-configmap.yaml)" 'adminTokensSha:'
refuse "gitea user: no token minted for the admin" "$out" '"$GITEA/api/v1/users/$GITEA_USER/tokens" | jq'
expect "gitea user: the API restarts onto it" "$(helm template workspace-api "$chart" --show-only templates/deployment.yaml)" 'fairtier.com/gitea-user: "fairtier-workspace-api"'
expect "gitea user: admin's token revoked after" "$out" '"$GITEA/api/v1/users/$GITEA_USER/tokens/platform-editor"'
# The Gitea hooks run as their own account; the seed (workspace-api-seed) and
# the database role Job (workspace-api-db-role) can't read the Gitea admin's
# login or the API's token.
gitea_rbac=$(helm template workspace-api "$chart" --show-only templates/gitea-user-rbac.yaml)
seed_rbac=$(helm template workspace-api "$chart" --show-only templates/seed-rbac.yaml | grep -v "^ *#")
expect "gitea user: hook runs as its own account" "$(helm template workspace-api "$chart" --show-only templates/gitea-user-job.yaml)" "serviceAccountName: workspace-api-gitea"
expect "gitea user: revoke hook runs as its own account" "$(helm template workspace-api "$chart" --show-only templates/gitea-admin-tokens-job.yaml)" "serviceAccountName: workspace-api-gitea-admin-tokens"
revoke_role=$(helm template workspace-api "$chart" --show-only templates/gitea-user-rbac.yaml | python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"] == "Role" and d["metadata"]["name"] == "workspace-api-gitea-admin-tokens":
        print(yaml.safe_dump(d["rules"]))')
if [[ "$revoke_role" == $'- apiGroups:\n  - \'\'\n  resourceNames:\n  - gitea-secrets\n  - platform-git\n  resources:\n  - secrets\n  verbs:\n  - get' ]]; then ok "gitea user: revoke hook may only read two Secrets"; else bad "gitea user: revoke hook rules: $revoke_role"; fi
expect "db role: hook runs as its own account" "$(helm template workspace-api "$chart" --show-only templates/db-role.yaml)" "serviceAccountName: workspace-api-db-role"
expect "gitea user: its account reads the admin's login and platform-git" "$gitea_rbac" $'resourceNames: ["gitea-secrets", "platform-git"]\n    verbs: ["get"]'
expect "gitea user: its account may replace platform-git" "$gitea_rbac" $'resourceNames: ["platform-git"]\n    verbs: ["patch"]'
expect "gitea user: its account may create platform-git" "$gitea_rbac" $'resources: ["secrets"]\n    verbs: ["create"]'
expect "gitea user: its account is bound" "$gitea_rbac" $'  kind: Role\n  name: workspace-api-gitea\nsubjects:\n  - kind: ServiceAccount\n    name: workspace-api-gitea'
expect "gitea user: its account may restart the API" "$gitea_rbac" $'resourceNames: ["workspace-api"]\n    verbs: ["get", "patch"]'
refuse "gitea user: seed account can't read gitea-secrets" "$seed_rbac" "gitea-secrets"
refuse "gitea user: seed account can't read platform-git" "$seed_rbac" "platform-git"
refuse "gitea user: seed account can't touch Deployments" "$seed_rbac" "deployments"
if [[ $(grep -c 'serviceAccountName: workspace-api-seed' <<<"$out") == 1 ]]; then ok "gitea user: only the seed on the seed account"; else bad "gitea user: workspace-api-seed used $(grep -c 'serviceAccountName: workspace-api-seed' <<<"$out") times, want 1"; fi
fails "gitea user: not another service's user" "another service's Gitea user" --set 'gitUser.username=fairtier-rill'
fails "gitea user: plain repo names only" "plain repo names only" --set 'gitUser.repos={rill,a;b}'

# The API's own service account: read-only grants for the machine status
# (templates/rbac.yaml).
out=$(helm template workspace-api "$chart" -n fairtier-system --show-only templates/rbac.yaml)
expect "machine status: the API runs as its own account" "$(helm template workspace-api "$chart" --show-only templates/deployment.yaml)" "serviceAccountName: workspace-api"
expect "machine status: two CronJobs by name" "$out" $'resources: ["cronjobs"]\n    resourceNames: ["box-backup", "iceberg-maintenance"]\n    verbs: ["get"]'
expect "machine status: Applications read in argocd" "$out" $'resources: ["applications"]\n    verbs: ["get", "list"]'
expect "machine status: argocd grant bound to the API" "$out" $'  namespace: argocd\n  labels:\n    app: workspace-api\n  annotations:\n    argocd.argoproj.io/sync-wave: "-2"\nroleRef:'
verbs=$(grep -E '^\s+verbs:' <<<"$out" | LC_ALL=C sort -u | tr -d ' ')
if [[ "$verbs" == $'verbs:["get","list"]\nverbs:["get"]' ]]; then ok "machine status: read verbs only"; else bad "machine status: verbs $verbs"; fi
refuse "machine status: no pods, jobs or secrets" "$out" 'resources: ["pods'
refuse "machine status: no secrets" "$out" 'resources: ["secrets"]'

# Access tokens are their own switch (workspace-api 0.89.0), on by default,
# with MCP on or off.
expect "tokens: on by default" "$(render --show-only templates/deployment.yaml)" $'name: ACCESS_TOKENS_ENABLED\n              value: "true"'
refuse "tokens: on without MCP, no MCP env" "$(render --set mcp.enabled=false --show-only templates/deployment.yaml)" "name: MCP_ENABLED"
expect "tokens: on without MCP" "$(render --set mcp.enabled=false --show-only templates/deployment.yaml)" "name: ACCESS_TOKENS_ENABLED"
refuse "tokens: the lever turns them off" "$(render --set accessTokens.enabled=false --show-only templates/deployment.yaml)" "name: ACCESS_TOKENS_ENABLED"
refuse "tokens: a helm parameter false stays off" "$(render --set-string accessTokens.enabled=false --show-only templates/deployment.yaml)" "name: ACCESS_TOKENS_ENABLED"
expect "tokens: with MCP too" "$(render --set mcp.enabled=true --show-only templates/deployment.yaml)" "name: ACCESS_TOKENS_ENABLED"

# The agent's statement limit (mcp.queryTimeout), only with MCP on.
expect "mcp: agent statement limit" "$(render --set mcp.enabled=true --show-only templates/deployment.yaml)" $'name: MCP_QUERY_TIMEOUT\n              value: "30s"'
expect "mcp: agent statement limit is a value" "$(render --set mcp.enabled=true --set mcp.queryTimeout=20s --show-only templates/deployment.yaml)" $'name: MCP_QUERY_TIMEOUT\n              value: "20s"'
refuse "mcp: no agent limit without MCP" "$(render --show-only templates/deployment.yaml)" "MCP_QUERY_TIMEOUT"

# The pod's shutdown grace: the API's shutdown takes up to 34s, past the
# default 30s (templates/deployment.yaml).
expect "shutdown: 45s grace" "$(render --show-only templates/deployment.yaml)" $'      terminationGracePeriodSeconds: 45\n'
expect "shutdown: grace is a value" "$(render --set terminationGracePeriodSeconds=60 --show-only templates/deployment.yaml)" "terminationGracePeriodSeconds: 60"
fails "shutdown: grace below the API's budget" "terminationGracePeriodSeconds must be at least 44" --set terminationGracePeriodSeconds=43
expect "shutdown: 44s is enough" "$(render --set terminationGracePeriodSeconds=44 --show-only templates/deployment.yaml)" "terminationGracePeriodSeconds: 44"

# The relays' identity: the client of the application fairtier-relay, not the
# worker's dlt-oidc (ARCHITECTURE.md#box-applications-on-centrals-internal-api).
deploy=$(render --show-only templates/deployment.yaml)
expect "relay: client id from its own Secret" "$deploy" $'name: FAIRTIER_RELAY_OIDC_CLIENT_ID\n              valueFrom:\n                secretKeyRef:\n                  name: "fairtier-relay-oidc"\n                  key: client-id\n                  optional: true'
expect "relay: client secret from its own Secret" "$deploy" $'name: FAIRTIER_RELAY_OIDC_CLIENT_SECRET\n              valueFrom:\n                secretKeyRef:\n                  name: "fairtier-relay-oidc"\n                  key: client-secret\n                  optional: true'
refuse "relay: nothing names the worker's client" "$deploy" "dlt-oidc"
expect "relay: the rollback lever is honoured" "$(render --set relayOidcSecret=dlt-oidc --show-only templates/deployment.yaml)" $'name: "dlt-oidc"\n                  key: client-secret'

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
all=$(render --set mcp.enabled=true)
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
same "rbac: seed rules" "$(rules "$all" workspace-api-seed)" \
  '[{"apiGroups":[""],"resources":["secrets"],"resourceNames":["workspace-api-crypto","workspace-api-oauth-state","console-oidc"],"verbs":["get"]},{"apiGroups":[""],"resources":["secrets"],"verbs":["create"]}]'
same "rbac: seed bound to its account" "$(binding "$all" workspace-api-seed)" '["workspace-api-seed",[{"kind":"ServiceAccount","name":"workspace-api-seed"}]]'
same "rbac: db-role rules" "$(rules "$all" workspace-api-db-role)" \
  '[{"apiGroups":[""],"resources":["secrets"],"resourceNames":["workspace-api-db"],"verbs":["get"]},{"apiGroups":[""],"resources":["secrets"],"verbs":["create"]}]'
same "rbac: db-role bound to its account" "$(binding "$all" workspace-api-db-role)" '["workspace-api-db-role",[{"kind":"ServiceAccount","name":"workspace-api-db-role"}]]'
# Every pod spec in the chart is listed here (the token wait only with MCP on).
same "rbac: who runs as which account" "$(accounts "$all")" \
  "workspace-api-agent-token-wait=default workspace-api-db-role=workspace-api-db-role workspace-api-gitea-admin-tokens=workspace-api-gitea-admin-tokens workspace-api-gitea-user=workspace-api-gitea workspace-api-seed=workspace-api-seed workspace-api-worker-db-grants=default workspace-api=workspace-api"
roles=$(allroles "$all")
[ "$(printf '%s\n' "$roles" | grep -c .)" -eq 6 ] && ok "rbac: six Roles" || bad "rbac: Roles are $roles"
same "rbac: no unnamed Secret read or write" "$(wide "$roles")" ""
same "rbac: who may create Secrets" "$(creators "$roles")" "workspace-api-db-role workspace-api-gitea workspace-api-seed"
same "rbac: no wildcards" "$(wildcards "$roles")" ""
# Every account, Role and binding at wave -2, before the hooks (wave -1) and
# the workloads that run as them.
same "rbac: accounts before the hooks" "$(printf '%s\n' "$all" | yq -N 'select(.kind == "ServiceAccount" or .kind == "Role" or .kind == "RoleBinding") | select(.metadata.annotations."argocd.argoproj.io/sync-wave" != "-2") | .kind + "/" + .metadata.name')" ""
all=$(render --set postgres.user=postgres)
same "rollback: seed rules unchanged" "$(rules "$all" workspace-api-seed)" \
  '[{"apiGroups":[""],"resources":["secrets"],"resourceNames":["workspace-api-crypto","workspace-api-oauth-state","console-oidc"],"verbs":["get"]},{"apiGroups":[""],"resources":["secrets"],"verbs":["create"]}]'
same "rollback: no db-role account" "$(rules "$all" workspace-api-db-role)" ""

exit $failed
