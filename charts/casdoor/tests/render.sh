#!/usr/bin/env bash
# Render checks for Casdoor's database role (templates/db-role.yaml), the
# seed's client rotation levers (templates/seed-job.yaml step 9) and the
# box-secrets application: run from anywhere with helm 3, yq (mikefarah, v4)
# and jq on PATH. Prints what failed and exits non-zero.
set -uo pipefail
chart=$(cd "$(dirname "$0")/.." && pwd)
failed=0

render() { helm template casdoor "$chart" -n fairtier-system --set slug=t "$@" 2>&1; }
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }
has() { [[ "$1" == *"$2"* ]]; }
expect() { if has "$2" "$3"; then ok "$1"; else bad "$1: missing $3"; fi; }
refuse() { if has "$2" "$3"; then bad "$1: found $3"; else ok "$1"; fi; }
fails() { local out; if out=$(helm template casdoor "$chart" -n fairtier-system --set slug=t "${@:3}" 2>&1); then bad "$1: rendered"; elif has "$out" "$2"; then ok "$1"; else bad "$1: other error: $out"; fi; }

out=$(render)
deploy=$(render --show-only templates/deployment.yaml)
guard=$(render --show-only templates/record-guard-job.yaml)
expect "role: hook" "$out" "name: casdoor-db-role"
expect "role: Casdoor signs in as it" "$deploy" 'value: "user=casdoor password=$(CASDOOR_DB_PASSWORD) host=postgresql.fairtier-system.svc.cluster.local port=5432 sslmode=disable dbname=casdoor"'
expect "role: its password" "$deploy" $'name: casdoor-db\n                  key: password'
refuse "role: no superuser DSN for Casdoor" "$deploy" $'name: casdoor-conf\n'
expect "role: record guard signs in as the role" "$guard" $'- --username=casdoor'
expect "role: with the role's password" "$guard" $'name: casdoor-db\n                  key: password'
refuse "role: not the superuser" "$guard" "postgres-credentials"
expect "role: owner of its database" "$out" "ALTER DATABASE %I OWNER TO casdoor"
expect "role: nobody else connects" "$out" "REVOKE ALL ON DATABASE casdoor FROM PUBLIC"
expect "role: hook runs as its own account" "$(render --show-only templates/db-role.yaml)" "serviceAccountName: casdoor-db-role"
expect "role: hook changes reach the box" "$(render --show-only templates/seed-revision-configmap.yaml)" "dbRoleSha:"

out=$(render --set database.user=postgres)
refuse "rollback: no role hook" "$out" "name: casdoor-db-role"
rdeploy=$(render --set database.user=postgres --show-only templates/deployment.yaml)
expect "rollback: the superuser signs in" "$rdeploy" 'value: "user=postgres password=$(CASDOOR_DB_PASSWORD) host='
expect "rollback: with the box's superuser password" "$rdeploy" $'name: postgres-credentials\n                  key: postgres-password'
refuse "rollback: not the old cloud-init DSN" "$rdeploy" $'name: casdoor-conf\n'
expect "rollback: record guard as the superuser" "$(render --set database.user=postgres --show-only templates/record-guard-job.yaml)" "- --username=postgres"

# Client rotation levers (seed step 9): each reaches the Job, the seed may
# restart each Secret's holders, and an empty lever rotates nothing.
seed=$(render --show-only templates/seed-job.yaml)
rbac=$(render --show-only templates/seed-rbac.yaml)
expect "rotation: dlt-oidc lever reaches the seed" "$(render --set dltOidcRotation=2027-01-01 --show-only templates/seed-job.yaml)" $'name: DLT_OIDC_ROTATION\n              value: "2027-01-01"'
expect "rotation: duckflight lever off by default" "$seed" $'name: DUCKFLIGHT_ICEBERG_ROTATION\n              value: ""'
expect "rotation: duckflight lever reaches the seed" "$(render --set duckflightIcebergRotation=2027-01-02 --show-only templates/seed-job.yaml)" $'name: DUCKFLIGHT_ICEBERG_ROTATION\n              value: "2027-01-02"'
expect "rotation: duckflight's client" "$seed" 'rotate_when_asked duckflight-iceberg-secrets duckflight "$DUCKFLIGHT_ICEBERG_ROTATION"'
expect "rotation: DuckFlight restarted" "$seed" 'deployment/duckflight || rot_failed=1'
expect "rotation: seed may restart DuckFlight" "$rbac" 'resourceNames: ["workspace-api", "duckflight"]'
expect "rotation: seed may write DuckFlight's Secret" "$rbac" '- duckflight-iceberg-secrets'
refuse "rotation: minimal update body" "$seed" '{owner, name, organization, clientId, clientSecret: $s}'
[ "$(render --show-only templates/seed-revision-configmap.yaml | grep seedSha)" != "$(render --set duckflightIcebergRotation=x --show-only templates/seed-revision-configmap.yaml | grep seedSha)" ] &&
  ok "rotation: the lever changes the seed revision" || bad "rotation: the lever does not change the seed revision"

# box-secrets' own client: made by the seed like the other token-only clients,
# and rotated by a lever of its own that restarts nothing.
tpl=$(render --show-only templates/seed-template-configmap.yaml)
expect "box-secrets: in the work list" "$tpl" "box-secrets box-secrets-oidc true"
app=$(echo "$tpl" | yq '.data."init_data.json.tpl"' | jq -c '.applications[] | select(.name == "box-secrets")
  | {grantTypes, tags, redirectUris, enablePassword, enableSignUp}' 2>&1)
[ "$app" = '{"grantTypes":["client_credentials"],"tags":["dcr"],"redirectUris":[],"enablePassword":false,"enableSignUp":false}' ] &&
  ok "box-secrets: token-only, dcr, no sign-in address" || bad "box-secrets: application is $app"
expect "box-secrets: seed may write its Secret" "$rbac" '- box-secrets-oidc'
expect "rotation: box-secrets lever off by default" "$seed" $'name: BOX_SECRETS_OIDC_ROTATION\n              value: ""'
expect "rotation: box-secrets lever reaches the seed" "$(render --set boxSecretsOidcRotation=2027-01-03 --show-only templates/seed-job.yaml)" $'name: BOX_SECRETS_OIDC_ROTATION\n              value: "2027-01-03"'
expect "rotation: box-secrets' client, no holder to restart" "$seed" 'rotate_when_asked box-secrets-oidc box-secrets "$BOX_SECRETS_OIDC_ROTATION" || rot_failed=1'
expect "rotation: a new box-secrets client counts as rotated" "$seed" 'box-secrets-oidc) lever=$BOX_SECRETS_OIDC_ROTATION ;;'

# The other clients of central's internal API, one application each, made and
# rotated like box-secrets'; nothing that calls central signs in as dlt-oidc
# (ARCHITECTURE.md#box-applications-on-centrals-internal-api).
for entry in "federation-deposit federation-deposit-oidc FEDERATION_DEPOSIT_OIDC_ROTATION federationDepositOidcRotation" \
             "box-release box-release-oidc BOX_RELEASE_OIDC_ROTATION boxReleaseOidcRotation" \
             "fairtier-relay fairtier-relay-oidc FAIRTIER_RELAY_OIDC_ROTATION fairtierRelayOidcRotation"; do
  read -r name secret env lever <<<"$entry"
  expect "$name: in the work list" "$tpl" "$name $secret true"
  app=$(echo "$tpl" | yq '.data."init_data.json.tpl"' | jq -c --arg n "$name" '.applications[] | select(.name == $n)
    | {grantTypes, tags, redirectUris, enablePassword, enableSignUp}' 2>&1)
  [ "$app" = '{"grantTypes":["client_credentials"],"tags":["dcr"],"redirectUris":[],"enablePassword":false,"enableSignUp":false}' ] &&
    ok "$name: token-only, dcr, no sign-in address" || bad "$name: application is $app"
  expect "$name: seed may write its Secret" "$rbac" "- $secret"
  expect "$name: lever off by default" "$seed" $'name: '"$env"$'\n              value: ""'
  expect "$name: lever reaches the seed" "$(render --set "$lever=2027-01-04" --show-only templates/seed-job.yaml)" $'name: '"$env"$'\n              value: "2027-01-04"'
  expect "$name: a new client counts as rotated" "$seed" "$secret) lever=\$$env ;;"
done
expect "federation-deposit: rotated, no holder to restart" "$seed" 'rotate_when_asked federation-deposit-oidc federation-deposit "$FEDERATION_DEPOSIT_OIDC_ROTATION" || rot_failed=1'
expect "box-release: rotated, no holder to restart" "$seed" 'rotate_when_asked box-release-oidc box-release "$BOX_RELEASE_OIDC_ROTATION" || rot_failed=1'
expect "fairtier-relay: rotation restarts workspace-api" "$seed" $'rotate_when_asked fairtier-relay-oidc fairtier-relay "$FAIRTIER_RELAY_OIDC_ROTATION" \\\n                deployment/workspace-api || rot_failed=1'
expect "fairtier-relay: a new Secret restarts workspace-api once" "$seed" 'kubectl annotate --overwrite secret fairtier-relay-oidc "fairtier.com/holders-restarted=true"'
expect "deposit: signs in with its own client" "$seed" "OIDC_ID=\$(kubectl get secret federation-deposit-oidc -o jsonpath='{.data.client-id}' | base64 -d)"
expect "deposit: warns while its client is absent" "$seed" "WARNING: federation-deposit-oidc absent"
refuse "deposit: not with the worker's client" "$seed" "kubectl get secret dlt-oidc -o jsonpath"

# Least privilege (ARCHITECTURE.md#casdoor-service-accounts): each account's
# exact rules, and what is bound to which. A rule added, widened or moved to
# another account fails here.
rules() { render --show-only "$1" | yq -o=json -I=0 "select(.kind == \"Role\" and .metadata.name == \"$2\") | .rules"; }
binding() { render --show-only "$1" | yq -o=json -I=0 "select(.kind == \"RoleBinding\" and .metadata.name == \"$2\") | [.roleRef.name, .subjects]" | grep -v "^\[\]$"; }
same() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: $2"; fi; }
same "rbac: audience-sync rules" "$(rules templates/audience-sync-rbac.yaml casdoor-audience-sync)" \
  '[{"apiGroups":[""],"resources":["secrets"],"resourceNames":["web-oidc"],"verbs":["get"]},{"apiGroups":[""],"resources":["secrets"],"resourceNames":["lakekeeper-audiences"],"verbs":["get","patch"]},{"apiGroups":["apps"],"resources":["deployments"],"resourceNames":["lakekeeper"],"verbs":["get","patch"]}]'
same "rbac: audience-sync bound to its account" "$(binding templates/audience-sync-rbac.yaml casdoor-audience-sync)" '["casdoor-audience-sync",[{"kind":"ServiceAccount","name":"casdoor-audience-sync"}]]'
same "rbac: db-role rules" "$(rules templates/db-role-rbac.yaml casdoor-db-role)" \
  '[{"apiGroups":[""],"resources":["secrets"],"resourceNames":["casdoor-db"],"verbs":["get"]},{"apiGroups":[""],"resources":["secrets"],"verbs":["create"]}]'
same "rbac: db-role bound to its account" "$(binding templates/db-role-rbac.yaml casdoor-db-role)" '["casdoor-db-role",[{"kind":"ServiceAccount","name":"casdoor-db-role"}]]'
cron=$(render --show-only templates/audience-sync-cronjob.yaml)
expect "rbac: audience-sync runs as its own account" "$cron" "serviceAccountName: casdoor-audience-sync"
refuse "rbac: audience-sync not as the seed" "$cron" "serviceAccountName: casdoor-seed"
refuse "rbac: audience-sync mounts no Secret" "$cron" "secretName:"
refuse "rbac: audience-sync has no Secret in its environment" "$cron" "secretKeyRef:"
expect "rbac: audience-sync skips while its Secret is absent" "$cron" "lakekeeper-audiences absent"
refuse "rbac: db-role hook not as the seed" "$(render --show-only templates/db-role.yaml)" "serviceAccountName: casdoor-seed"
# Only the seed itself runs as casdoor-seed, and its Role no longer names
# casdoor-db. Every pod spec in the chart is listed here.
same "rbac: who runs as which account" "$(render | yq -N 'select(.kind == "Job" or .kind == "CronJob" or .kind == "Deployment") | .metadata.name + "=" + ((.spec.template.spec.serviceAccountName // .spec.jobTemplate.spec.template.spec.serviceAccountName) // "default")' | LC_ALL=C sort | paste -sd' ')" \
  "casdoor-audience-sync=casdoor-audience-sync casdoor-db-role=casdoor-db-role casdoor-record-guard=default casdoor-seed=casdoor-seed casdoor=default"
srules=$(rules templates/seed-rbac.yaml casdoor-seed)
if [ -z "$srules" ]; then bad "rbac: no seed Role rendered"
elif echo "$srules" | jq -e 'map(.resourceNames // []) | flatten | index("casdoor-db")' >/dev/null; then bad "rbac: seed still names casdoor-db"
else ok "rbac: seed does not name casdoor-db"; fi
# Every Role of the chart, as JSON lines: a parse failure must not pass the
# checks below by printing nothing.
roles=$(helm template casdoor "$chart" -n fairtier-system --set slug=t 2>/dev/null | yq -o=json -I=0 'select(.kind == "Role")')
[ "$(printf '%s\n' "$roles" | grep -c .)" -eq 3 ] && ok "rbac: three Roles" || bad "rbac: Roles are $roles"
# A rule touches Secrets if it names them or "*" (any API group's "*" too),
# and holds a verb if it names it or "*". Empty resourceNames means every name.
touches='((.resources | contains(["secrets"])) or (.resources | contains(["*"])))'
# No account in the chart may get, list, watch, patch, update or delete
# Secrets without names.
wide=$(printf '%s\n' "$roles" | yq -p=json -o=json -I=0 ".rules[] | select($touches and ((.resourceNames // []) | length == 0) and ((.verbs - [\"create\"]) | length > 0))")
same "rbac: no unnamed Secret read or write" "$wide" ""
# create (which cannot be named) only for the seed and the database role Job.
same "rbac: who may create Secrets" "$(printf '%s\n' "$roles" | yq -p=json -N "select(.rules | any_c($touches and ((.verbs | contains([\"create\"])) or (.verbs | contains([\"*\"]))))) | .metadata.name" | LC_ALL=C sort -u | paste -sd' ')" \
  "casdoor-db-role casdoor-seed"
# No wildcard verb or resource in any Role.
same "rbac: no wildcards" "$(printf '%s\n' "$roles" | yq -p=json -o=json -I=0 '.rules[] | select((.verbs | contains(["*"])) or (.resources | contains(["*"])) or (.apiGroups | contains(["*"])))')" ""

fails "plain role name only" "plain lower-case Postgres role name" --set 'database.user=a;b'

exit $failed
