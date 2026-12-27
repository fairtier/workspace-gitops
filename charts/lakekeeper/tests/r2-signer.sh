#!/usr/bin/env bash
# Render checks for the R2 signer beside the catalog
# (charts/lakekeeper/values-r2-signer.yaml, switched by charts/root's
# r2SignerEnabled). Needs helm 3, yq (mikefarah, v4) and network access to the
# upstream chart repository. Prints what failed and exits non-zero.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
root=$here/../root
values=$here/values.yaml
signer=$here/values-r2-signer.yaml
failed=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }
same() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1"; diff <(echo "$2") <(echo "$3") | head -20; fi; }

# --- The switch in charts/root ------------------------------------------------
rootrender() { helm template box "$root" --set targetRevision=0123456789abcdef0123456789abcdef01234567 "$@" 2>&1; }
files() { yq 'select(.kind == "Application" and .metadata.name == "lakekeeper") | .spec.sources[0].helm.valueFiles[]' <<<"$1"; }
param() { yq 'select(.kind == "Application" and .metadata.name == "box-root") | .spec.source.helm.parameters[] | select(.name == "r2SignerEnabled") | .value' <<<"$1"; }

off=$(rootrender)
same "off by default: values.yaml alone" "$(files "$off")" '$values/charts/lakekeeper/values.yaml'
same "off by default: box-root carries no parameter" "$(param "$off")" ""
for v in false False; do
  out=$(rootrender --set-string r2SignerEnabled=$v)
  same "off as the string \"$v\"" "$(files "$out")" '$values/charts/lakekeeper/values.yaml'
done
on=$(rootrender --set r2SignerEnabled=true)
same "on: the overlay after values.yaml" "$(files "$on")" $'$values/charts/lakekeeper/values.yaml\n$values/charts/lakekeeper/values-r2-signer.yaml'
same "on: box-root keeps the parameter" "$(param "$on")" "true"
same "on as a string parameter, the way ArgoCD passes it" "$(files "$(rootrender --set-string r2SignerEnabled=true)")" $'$values/charts/lakekeeper/values.yaml\n$values/charts/lakekeeper/values-r2-signer.yaml'
# Nothing else in the tree moves when it is switched on.
strip() { yq 'del(select(.metadata.name == "lakekeeper").spec.sources[0].helm.valueFiles) | del(select(.metadata.name == "box-root").spec.source.helm.parameters[] | select(.name == "r2SignerEnabled")) | ... comments=""' <<<"$1"; }
same "on: no other change in the tree" "$(strip "$on")" "$(strip "$off")"

# --- The catalog, rendered from the upstream chart at the pinned version -------
version=$(sed -n 's/^lakekeeperChartVersion: "\([^"]*\)".*/\1/p' "$root/values.yaml")
catalog() { helm template lakekeeper lakekeeper --repo https://lakekeeper.github.io/lakekeeper-charts/ \
  --version "$version" -n fairtier-system -f "$values" "$@" --set auth.oauth2.providerUri=https://auth.example 2>&1; }
base=$(catalog)
with=$(catalog -f "$signer")
inits() { yq 'select(.kind == "Deployment") | .spec.template.spec.initContainers[].name' <<<"$1"; }
init() { yq "select(.kind == \"Deployment\") | .spec.template.spec.initContainers[] | select(.name == \"$2\")" <<<"$1"; }

[[ $(inits "$base") != *r2-sts* ]] && ok "catalog without the overlay: no signer" || bad "catalog without the overlay: has a signer"
same "catalog with the overlay: stage-tools first, then the signer" \
  "$(inits "$with" | grep -E '^(stage-tools|r2-sts)$')" $'stage-tools\nr2-sts'
same "the overlay's stage-tools is values.yaml's, unchanged" "$(init "$with" stage-tools)" "$(init "$base" stage-tools)"
# Exactly one container added: the rest of every object, the migration Job included, is the same.
same "the overlay adds the signer and nothing else" \
  "$(yq 'del(select(.kind == "Deployment").spec.template.spec.initContainers[] | select(.name == "r2-sts")) | ... comments=""' <<<"$with")" \
  "$(yq '... comments=""' <<<"$base")"

sts=$(init "$with" r2-sts)
same "signer: a sidecar (restartPolicy Always)" "$(yq '.restartPolicy' <<<"$sts")" "Always"
same "signer: Lakekeeper waits for its startup probe" "$(yq -o=json -I=0 '.startupProbe.exec.command' <<<"$sts")" '["/bin/r2_sts","check"]'
same "signer: single keys of fairtier-storage, nothing else" \
  "$(yq '.env[] | .name + "=" + .valueFrom.secretKeyRef.name + "/" + .valueFrom.secretKeyRef.key' <<<"$sts")" \
  $'R2_STS_S3_ENDPOINT=fairtier-storage/s3Endpoint\nR2_STS_S3_BUCKET=fairtier-storage/s3Bucket\nR2_STS_S3_ACCESS_KEY_ID=fairtier-storage/s3AccessKeyId\nR2_STS_S3_SECRET_ACCESS_KEY=fairtier-storage/s3SecretAccessKey'
same "signer: no envFrom" "$(yq '.envFrom' <<<"$sts")" "null"
same "signer: non-root, read-only, no privileges" \
  "$(yq -o=json -I=0 '.securityContext | [.runAsNonRoot, .readOnlyRootFilesystem, .allowPrivilegeEscalation, .capabilities.drop]' <<<"$sts")" '[true,true,false,["ALL"]]'
[[ $(yq '.image' <<<"$sts") =~ ^ghcr\.io/fairtier/workspace-api:[0-9]+\.[0-9]+\.[0-9]+$ ]] && ok "signer: a released workspace-api image" || bad "signer: image $(yq '.image' <<<"$sts")"

# --- A Lakekeeper upgrade is tested against the signer first --------------------
running=$(sed -n 's/^    tag: \(v[0-9.]*\)@.*/\1/p' "$values")
known=$(sed -n 's/^# r2-signer-knows-lakekeeper: \(v[0-9.]*\)$/\1/p' "$signer")
if [[ -n $running && $running == "$known" ]]; then ok "the signer knows Lakekeeper $running"
else bad "catalog.image.tag is ${running:-?}, the signer is tested with ${known:-?}: test the new version against it first (values-r2-signer.yaml says how), then move that line"; fi

exit $failed
