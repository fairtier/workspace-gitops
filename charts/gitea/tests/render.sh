#!/usr/bin/env bash
# Render checks for Gitea's database role (templates/db-role.yaml): run from
# anywhere with helm 3 on PATH. Prints what failed and exits non-zero.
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
expect "role: seed account may read its Secret" "$out" '"gitea-secrets", "gitea-db"'

out=$(render --set database.user=postgres)
refuse "rollback: no role hook" "$out" "name: gitea-db-role"
expect "rollback: superuser again" "$out" $'GITEA__database__USER\n              value: "postgres"'
expect "rollback: superuser password" "$out" "key: postgres-password"

# Webhooks to the API's in-cluster address are admitted, public ones still.
expect "webhooks: workspace-api admitted" "$(helm template gitea "$chart" --show-only templates/statefulset.yaml)" $'GITEA__security__ALLOWED_HOST_LIST\n              value: "external,workspace-api"'

fails "plain role name only" "plain lower-case Postgres role name" --set 'database.user=a;b'

exit $failed
