#!/usr/bin/env bash
# Render checks for Lakekeeper's database role (charts/lakekeeper/db-role) and
# the catalog values that use it: run from anywhere with helm 3 on PATH and
# network access to the upstream chart repository. Prints what failed and
# exits non-zero.
set -uo pipefail
chart=$(cd "$(dirname "$0")/.." && pwd)
values=$chart/../values.yaml
failed=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }
has() { [[ "$1" == *"$2"* ]]; }
expect() { if has "$2" "$3"; then ok "$1"; else bad "$1: missing $3"; fi; }
refuse() { if has "$2" "$3"; then bad "$1: found $3"; else ok "$1"; fi; }

out=$(helm template lakekeeper-db-role "$chart" -n fairtier-system 2>&1)
expect "role: hook" "$out" "name: lakekeeper-db-role"
expect "role: Sync hook before the migration (wave 0)" "$out" $'argocd.argoproj.io/hook: Sync\n    argocd.argoproj.io/hook-delete-policy: BeforeHookCreation\n    argocd.argoproj.io/sync-wave: "-1"'
expect "role: owner of its database" "$out" "ALTER DATABASE %I OWNER TO lakekeeper"
expect "role: nobody else connects" "$out" "REVOKE ALL ON DATABASE lakekeeper FROM PUBLIC"
expect "role: its account reads only its Secret" "$out" 'resourceNames: ["lakekeeper-db"]'
refuse "rollback value: nothing rendered" "$(helm template x "$chart" --set database.user=postgres 2>&1)" "kind:"

# The catalog, rendered from the upstream chart at the pinned version.
version=$(sed -n 's/^lakekeeperChartVersion: "\([^"]*\)".*/\1/p' "$chart/../../root/values.yaml")
cat=$(helm template lakekeeper lakekeeper --repo https://lakekeeper.github.io/lakekeeper-charts/ \
  --version "$version" -n fairtier-system -f "$values" --set auth.oauth2.providerUri=https://auth.example 2>&1)
role=$(sed -n 's/^  user: \(.*\)$/\1/p' "$chart/values.yaml" | head -1)
expect "catalog: signs in as the role" "$cat" "LAKEKEEPER__PG_USER: \"$(printf %s "$role" | base64)\""
expect "catalog: with its password" "$cat" $'name: lakekeeper-db\n                  key: password'
refuse "catalog: no superuser" "$cat" "lakekeeper-postgres"

exit $failed
