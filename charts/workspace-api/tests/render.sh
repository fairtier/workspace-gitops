#!/usr/bin/env bash
# Render checks for workspace-api's database role (templates/db-role.yaml):
# run from anywhere with helm 3 on PATH. Prints what failed and exits non-zero.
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

exit $failed
