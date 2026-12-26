#!/usr/bin/env bash
# Render checks for OpenFGA's database role (db-role.yaml): run from anywhere
# with kubectl on PATH. Prints what failed and exits non-zero.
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
expect "role: seed account may read its Secret" "$out" $'  - openfga-auth\n  - openfga-db'
refuse "role: no superuser URI" "$out" "openfga-postgres"
n=$(grep -c 'name: OPENFGA_DATASTORE_USERNAME' <<< "$out")
if [ "$n" = 2 ]; then ok "role: migration and server sign in as it"; else bad "role: OPENFGA_DATASTORE_USERNAME $n times, want 2"; fi
n=$(grep -c 'value: openfga$' <<< "$out")
if [ "$n" -ge 2 ]; then ok "role: user openfga"; else bad "role: user openfga only $n times"; fi

exit $failed
