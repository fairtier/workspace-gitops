#!/usr/bin/env bash
# Render checks for the Rill sidecars' Gitea user (templates/seed-job.yaml
# step 3b, ARCHITECTURE.md#service-gitea-users): run from anywhere with helm 3
# on PATH. Prints what failed and exits non-zero.
set -uo pipefail
chart=$(cd "$(dirname "$0")/.." && pwd)
failed=0

render() { helm template rill "$chart" -n fairtier-system --set slug=test --set baseDomain=example.com "$@" 2>&1; }
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }
has() { [[ "$1" == *"$2"* ]]; }
expect() { if has "$2" "$3"; then ok "$1"; else bad "$1: missing $3"; fi; }
refuse() { if has "$2" "$3"; then bad "$1: found $3"; else ok "$1"; fi; }

out=$(render)
expect "gitea user: its name" "$out" 'BOT="fairtier-rill"'
expect "gitea user: restricted" "$out" 'restricted: true, visibility: "private"'
expect "gitea user: write on rill" "$out" '"$GITEA/api/v1/repos/$GITEA_USER/rill/collaborators/$BOT"'
expect "gitea user: token minted for it" "$out" '"$GITEA/api/v1/users/$BOT/tokens" | jq -j'
refuse "gitea user: no token minted for the admin" "$out" '"$GITEA/api/v1/users/$GITEA_USER/tokens" | jq'
refuse "platform-git left to workspace-api" "$(render --show-only templates/seed-job.yaml)" "secret generic platform-git"
for sts in statefulset statefulset-viewer; do
  expect "gitea user: $sts restarts onto it" "$(render --show-only templates/$sts.yaml)" 'fairtier.com/gitea-user: "fairtier-rill"'
done
expect "gitea user: admin's token revoked after" "$out" '"$GITEA/api/v1/users/$GITEA_USER/tokens/rill-sidecar"'
expect "gitea user: seed may replace both Secrets" "$out" $'resourceNames: ["rill-git", "rill-viewer-git"]\n    verbs: ["patch"]'
expect "gitea user: the editor's token writes" "$out" 'ensure_token rill-git rill-sidecar write:repository rill-0'
expect "gitea user: the viewer's token only reads" "$out" 'ensure_token rill-viewer-git rill-viewer read:repository rill-viewer-0'
expect "gitea user: the viewer reads its own Secret" "$(render --show-only templates/statefulset-viewer.yaml)" $'name: rill-viewer-git\n                  key: token'
refuse "gitea user: the viewer has no write token" "$(render --show-only templates/statefulset-viewer.yaml)" 'name: rill-git'
expect "gitea user: never the admin" "$out" '[ "$BOT" != "$GITEA_USER" ]'
expect "gitea user: revoked only when both moved" "$out" 'for secret in rill-git rill-viewer-git; do'
expect "gitea user: hooks diffed" "$(render --show-only templates/seed-revision-configmap.yaml)" 'adminTokensSha:'
expect "gitea user: seed may restart the two pods" "$out" 'resourceNames: ["rill-0", "rill-viewer-0"]'

if out=$(render --set 'gitUser.username=a/b'); then bad "plain user name only: rendered"
elif has "$out" "plain Gitea user name"; then ok "plain user name only"; else bad "plain user name only: other error: $out"; fi

if out=$(render --set 'gitUser.username=fairtier-dlt-worker'); then bad "not another service's user: rendered"
elif has "$out" "another service's Gitea user"; then ok "not another service's user"; else bad "not another service's user: other error: $out"; fi

exit $failed
