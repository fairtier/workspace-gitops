#!/usr/bin/env bash
# Render checks for the Rill sidecars' Gitea user (templates/seed-job.yaml
# step 3b, ARCHITECTURE.md#service-gitea-users) and the cross-site guard
# (templates/ingressroute-cross-site.yaml): run from anywhere with helm 3 and
# python3 (PyYAML) on PATH. Prints what failed and exits non-zero.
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

# The cross-site guard: per host, one route for Rill's state-changing methods
# and one for oauth2-proxy's own paths, whatever the method, but the two legs
# of the Casdoor round trip.
guard=$(render --show-only templates/ingressroute-cross-site.yaml)
routes=$(python3 -c '
import sys, yaml
for d in yaml.safe_load_all(sys.stdin):
    if d and d["kind"] == "IngressRoute":
        for r in d["spec"]["routes"]:
            print(d["metadata"]["name"], "|", " ".join(r["match"].split()), "|", r["middlewares"][0]["name"], "|", r["priority"])
' <<<"$guard")
for host in rill dashboards; do
  name=$([ "$host" = rill ] && echo rill || echo rill-viewer)
  fqdn="$host.customer-test.example.com"
  cross="(HeaderRegexp(\`Sec-Fetch-Site\`, \`(?i)^(cross-site|same-site)\$\`) || (HeaderRegexp(\`Origin\`, \`.\`) && !Header(\`Origin\`, \`https://$fqdn\`)))"
  methods="$name-cross-site | Host(\`$fqdn\`) && !Method(\`GET\`) && !Method(\`HEAD\`) && !Method(\`OPTIONS\`) && $cross | rill-refuse | 10000"
  oauth="$name-cross-site | Host(\`$fqdn\`) && PathPrefix(\`/oauth2/\`) && !Path(\`/oauth2/start\`) && !Path(\`/oauth2/callback\`) && $cross | rill-refuse | 10000"
  expect "cross-site: $host refuses another origin's writes" "$routes" "$methods"
  expect "cross-site: $host refuses another origin's /oauth2/ but start and callback" "$routes" "$oauth"
done
if [ "$(wc -l <<<"$routes")" -eq 4 ]; then ok "cross-site: four routes"; else bad "cross-site: routes: $routes"; fi
refuse "cross-site: no method spared on /oauth2/" "$(grep -F 'PathPrefix(`/oauth2/`)' <<<"$routes")" 'Method('
refuse "cross-site: off drops it" "$(render --set crossSiteGuard.enabled=false)" "name: rill-refuse"
# The seed Jobs read no worker client: the deposits that needed dlt-oidc are
# retired, and the seed account holds the Gitea admin's login.
seed_rbac=$(render --show-only templates/seed-rbac.yaml | grep -v '^ *#')
expect "seed account: its reads render" "$seed_rbac" 'resourceNames: ["rill-oidc", "gitea-secrets", "rill-git", "rill-viewer-git", "rill-snapshot-auth"]'
refuse "seed account: no read on the worker's client" "$seed_rbac" "dlt-oidc"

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

exit $failed
