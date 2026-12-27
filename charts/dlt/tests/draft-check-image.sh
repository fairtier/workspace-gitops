#!/usr/bin/env bash
# workspace-api's draft check (scripts/draft-idempotency/run.sh, its CI job
# "Drafts are safe to run twice") builds every recorded transformation draft
# with one dlt-worker image's dbt and proves each safe to run twice. Its
# default image must be the worker values.yaml `image` pins, or the drafts the
# API writes were proved against a dbt that no machine on this tree runs.
#
# Order when the worker moves: change the default in workspace-api first (its
# CI then builds the drafts on the new worker), then the pin here. Until both
# match, this fails, whichever side moved.
#
# Reads run.sh from workspace-api's master over HTTPS (WORKSPACE_API_REF picks
# another branch or tag). Needs the network; run from anywhere. Prints what
# failed and exits non-zero.
set -euo pipefail
values="$(cd "$(dirname "$0")/.." && pwd)/values.yaml"
ref=${WORKSPACE_API_REF:-master}
url="https://raw.githubusercontent.com/fairtier/workspace-api/$ref/scripts/draft-idempotency/run.sh"

[[ -f "$values" ]] || { echo "FAIL no $values"; exit 1; }
image=$(sed -nE "s/^image: *[\"']?([^\"' #]+)[\"']? *\$/\\1/p" "$values")
if [[ -z "$image" ]]; then
  echo "FAIL values.yaml needs a top-level image line with no comment on it"
  exit 1
fi
if ! script=$(curl -fsSL --retry 3 --retry-all-errors --max-time 30 "$url"); then
  echo "FAIL can't fetch $url"
  exit 1
fi
default=$(sed -nE 's/^IMAGE=\$\{DLT_WORKER_IMAGE:-([^}]+)\}$/\1/p' <<<"$script")
if [[ -z "$default" ]]; then
  echo "FAIL $url has no IMAGE=\${DLT_WORKER_IMAGE:-<image>} line; this test reads its default from there"
  exit 1
fi
if [[ "$default" != "$image" ]]; then
  echo "FAIL workspace-api ($ref) checks drafts on $default, but values.yaml pins $image: move scripts/draft-idempotency/run.sh there first, then the pin here"
  exit 1
fi
echo "ok   workspace-api ($ref) checks drafts on the pinned worker $image"
