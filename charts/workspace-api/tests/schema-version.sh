#!/usr/bin/env bash
# values.yaml `schemaVersion` must be the newest migration of the workspace-api
# release `image` names: it is what a release plane (and a self-hoster) reads
# to tell whether a move to this commit goes below a database's schema, and a
# value that lags the image would let a rollback across a migration through.
#
# Reads the source repository of the image (ghcr.io/<owner>/<name>:<tag> ->
# github.com/<owner>/<name>, tag v<tag>) over git, file names only. Needs the
# network; run from anywhere. Prints what failed and exits non-zero.
set -euo pipefail
values="$(cd "$(dirname "$0")/.." && pwd)/values.yaml"

image=$(sed -nE 's/^image: *"?([^" ]+)"?$/\1/p' "$values")
want=$(sed -nE 's/^schemaVersion: *([0-9]+) *$/\1/p' "$values")
if [[ -z "$image" || -z "$want" ]]; then
  echo "FAIL values.yaml needs a top-level image and schemaVersion as a bare integer, unquoted, with no comment on its line (image=${image:-none}, schemaVersion=${want:-none})"
  exit 1
fi
if [[ ! "$image" =~ ^ghcr\.io/([^/]+)/([^/:@]+):([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
  echo "FAIL image $image is not ghcr.io/<owner>/<name>:<x.y.z>; can't find its migrations"
  exit 1
fi
repo="https://github.com/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}.git" tag="v${BASH_REMATCH[3]}"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git -C "$work" init -q
export GIT_TERMINAL_PROMPT=0
if ! git -C "$work" fetch -q --depth 1 --filter=blob:none "$repo" "refs/tags/$tag" 2>"$work/err"; then
  echo "FAIL can't fetch $tag of $repo: $(head -c 300 "$work/err")"
  exit 1
fi
newest=$(git -C "$work" ls-tree --name-only FETCH_HEAD postgres/migrations/ \
  | sed -nE 's#^postgres/migrations/0*([0-9]+)_.*\.up\.sql$#\1#p' | sort -n | tail -1)
if [[ -z "$newest" ]]; then
  echo "FAIL $tag of $repo has no postgres/migrations/*.up.sql"
  exit 1
fi
if [[ "$newest" != "$want" ]]; then
  echo "FAIL schemaVersion is $want, but $tag's newest migration is $newest: set schemaVersion: $newest"
  exit 1
fi
echo "ok   schemaVersion $want is the newest migration of $tag"
