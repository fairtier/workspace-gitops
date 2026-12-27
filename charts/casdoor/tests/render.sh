#!/usr/bin/env bash
# Render checks for Casdoor's database role (templates/db-role.yaml) and the
# seed's client rotation levers (templates/seed-job.yaml step 9): run from
# anywhere with helm 3 on PATH. Prints what failed and exits non-zero.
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
expect "role: seed account may read its Secret" "$(render --show-only templates/seed-rbac.yaml)" 'resourceNames: ["casdoor-db"]'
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
expect "rotation: dlt-oidc lever reaches the seed" "$seed" $'name: DLT_OIDC_ROTATION\n              value: "2026-12-25"'
expect "rotation: duckflight lever off by default" "$seed" $'name: DUCKFLIGHT_ICEBERG_ROTATION\n              value: ""'
expect "rotation: duckflight lever reaches the seed" "$(render --set duckflightIcebergRotation=2027-01-02 --show-only templates/seed-job.yaml)" $'name: DUCKFLIGHT_ICEBERG_ROTATION\n              value: "2027-01-02"'
expect "rotation: duckflight's client" "$seed" 'rotate_when_asked duckflight-iceberg-secrets duckflight "$DUCKFLIGHT_ICEBERG_ROTATION"'
expect "rotation: DuckFlight restarted" "$seed" 'deployment/duckflight || rot_failed=1'
expect "rotation: seed may restart DuckFlight" "$rbac" 'resourceNames: ["workspace-api", "duckflight"]'
expect "rotation: seed may write DuckFlight's Secret" "$rbac" '- duckflight-iceberg-secrets'
refuse "rotation: minimal update body" "$seed" '{owner, name, organization, clientId, clientSecret: $s}'
expect "rotation: a lever change re-runs the seed" "$(render --set duckflightIcebergRotation=x --show-only templates/seed-revision-configmap.yaml)" "seedSha:"
[ "$(render --show-only templates/seed-revision-configmap.yaml | grep seedSha)" != "$(render --set duckflightIcebergRotation=x --show-only templates/seed-revision-configmap.yaml | grep seedSha)" ] &&
  ok "rotation: the lever changes the seed revision" || bad "rotation: the lever does not change the seed revision"

fails "plain role name only" "plain lower-case Postgres role name" --set 'database.user=a;b'

exit $failed
