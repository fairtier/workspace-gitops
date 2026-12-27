#!/usr/bin/env bash
# Render checks for box-release's identity: the agent signs in with the client
# of the application box-release (Secret box-release-oidc) and may read no
# other client, the worker's dlt-oidc least of all
# (ARCHITECTURE.md#box-applications-on-centrals-internal-api).
# Run from anywhere with helm 3 on PATH. Prints what failed and exits non-zero.
set -uo pipefail
chart=$(cd "$(dirname "$0")/.." && pwd)
failed=0

render() { helm template box-release "$chart" -n fairtier-system --set slug=t "$@" 2>&1; }
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }
has() { [[ "$1" == *"$2"* ]]; }
expect() { if has "$2" "$3"; then ok "$1"; else bad "$1: missing $3"; fi; }
refuse() { if has "$2" "$3"; then bad "$1: found $3"; else ok "$1"; fi; }

out=$(render)
cm=$(render --show-only templates/configmap.yaml)
rbac=$(render --show-only templates/rbac.yaml)
expect "identity: the script signs in with its own client" "$cm" 'OIDC_SECRET_NAME="box-release-oidc"'
expect "identity: the account may read its own client" "$rbac" $'resourceNames: ["box-release-oidc"]\n    verbs: ["get"]'
refuse "identity: nothing names the worker's client" "$out" "dlt-oidc"
refuse "identity: nothing mounts a client as env" "$out" "secretKeyRef"
refuse "identity: nothing mounts a client as a volume" "$out" "secretName"

# The rollback lever still renders (central has to accept the worker then).
expect "rollback: oidcSecret is honoured" "$(render --set oidcSecret=dlt-oidc --show-only templates/rbac.yaml)" 'resourceNames: ["dlt-oidc"]'

exit $failed
