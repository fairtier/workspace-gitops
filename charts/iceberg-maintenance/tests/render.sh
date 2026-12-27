#!/usr/bin/env bash
# Render checks for the iceberg-maintenance chart: run from anywhere with helm 3
# on PATH. Prints what failed and exits non-zero.
set -uo pipefail
chart=$(cd "$(dirname "$0")/.." && pwd)
failed=0

render() { helm template iceberg-maintenance "$chart" -n fairtier-system --set slug=test "$@" 2>&1; }
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }
has() { [[ "$1" == *"$2"* ]]; }
expect() { if has "$2" "$3"; then ok "$1"; else bad "$1: missing $3"; fi; }
refuse() { if has "$2" "$3"; then bad "$1: found $3"; else ok "$1"; fi; }

# appVersion names the image the chart ships; it drifted once (0.13.2 against
# a 0.14.0 image), so it is checked rather than remembered.
app=$(helm show chart "$chart" | sed -n 's/^appVersion: *"\{0,1\}\([^"]*\)"\{0,1\}.*/\1/p')
image=$(helm show values "$chart" | sed -n 's/^image: *//p')
if [[ -n "$app" && "${image%%@*}" == "ghcr.io/fairtier/iceberg-maintenance:$app" ]]; then
  ok "appVersion $app is the image tag"
else
  bad "appVersion '$app' is not the tag of image '$image'"
fi

out=$(render)
expect "cronjob uses the values image" "$out" "image: $image"
expect "delete-file threshold reaches the job" "$out" $'name: MIN_DELETE_FILES\n                  value: "8"'
pvc=$(render --show-only templates/state-pvc.yaml)
expect "outbox claim" "$pvc" "name: iceberg-maintenance-state"
expect "outbox claim healthy until its first run" "$pvc" 'fairtier.com/healthy-until-first-consumer: "true"'
refuse "no outbox without the report" "$(render --set report.enabled=false)" "iceberg-maintenance-state"

exit $failed
