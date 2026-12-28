#!/usr/bin/env bash
# Render checks for dbtRun (templates/dbt-run.yaml): run from anywhere with
# helm 3 on PATH. Prints what failed and exits non-zero.
set -uo pipefail
chart=$(cd "$(dirname "$0")/.." && pwd)
failed=0

render() { helm template dlt "$chart" -n fairtier-system "$@" 2>&1; }
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }
# Fixed-string search; a needle may span lines.
has() { [[ "$1" == *"$2"* ]]; }
expect() { if has "$2" "$3"; then ok "$1"; else bad "$1: missing $3"; fi; }
refuse() { if has "$2" "$3"; then bad "$1: found $3"; else ok "$1"; fi; }
fails() { local out; if out=$(helm template dlt "$chart" -n fairtier-system "${@:3}" 2>&1); then bad "$1: rendered"; elif has "$out" "$2"; then ok "$1"; else bad "$1: other error: $out"; fi; }

# The default is a run pod per dbt run (since #43).
expect "default: pod" "$(render)" "DBT_RUN_MODE"

# dbtRun.mode container: the dbt container, without anything of a run pod.
out=$(render --set dbtRun.mode=container)
# The run namespace may appear once: the grant job's OTHER, so that a switch
# back from mode pod hands what dbt-run owned to dlt-dbt (dbt-identity.yaml).
# Nothing may be created there or point a run at it.
expect "container: grant job hands over from the run account" "$out" 'OTHER="system:serviceaccount:fairtier-transform:dbt-run"'
expect "container: grant job for the container account" "$out" 'NAME="system:serviceaccount:fairtier-system:dlt-dbt"'
handover='OTHER="system:serviceaccount:fairtier-transform:dbt-run"'
rest=$(grep -v '^ *#' <<<"${out//"$handover"/}")
refuse "container: no run namespace" "$rest" "fairtier-transform"
refuse "container: no run pod mode" "$out" "DBT_RUN_MODE"
expect "container: dbt container" "$out" 'name: dbt'
expect "container: runner address" "$out" 'DBT_RUNNER_ADDR'

out=$(render --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker:0.22.0)
expect "pod: namespace under restricted" "$out" "pod-security.kubernetes.io/enforce: restricted"
for policy in deny-all egress-dns egress-catalog egress-public-https ingress-worker; do
  expect "pod: NetworkPolicy $policy" "$out" "name: $policy"
done
refuse "pod: no extra egress unless set" "$out" "name: egress-extra"
expect "pod: quota on jobs" "$out" 'count/jobs.batch: "2"'
expect "pod: quota on memory limits" "$out" "limits.memory: 1152Mi"
expect "pod: quota on memory requests" "$out" "requests.memory: 64Mi"
expect "pod: quota on CPU" "$out" 'limits.cpu: "2"'
expect "pod: quota on ephemeral storage" "$out" "limits.ephemeral-storage: 14336Mi"
expect "pod: no volume claims" "$out" 'persistentvolumeclaims: "0"'
expect "pod: storage limit for the run pod" "$out" $'DBT_RUN_STORAGE_LIMIT\n              value: "7168Mi"'
expect "pod: worker token for an hour" "$out" "expirationSeconds: 3600"
refuse "pod: no 3607 token" "$out" "expirationSeconds: 3607"
expect "pod: DuckDB limit derived" "$out" $'DBT_DUCKDB_MEMORY_LIMIT\n              value: "192MB"'
expect "pod: network check on the database" "$out" 'value: "postgresql.fairtier-system.svc.cluster.local:5432"'
expect "pod: worker account" "$out" "serviceAccountName: dlt-worker"
expect "pod: grant job for the run account" "$out" 'NAME="system:serviceaccount:fairtier-transform:dbt-run"'
expect "pod: grant job hands over from the container account" "$out" 'OTHER="system:serviceaccount:fairtier-system:dlt-dbt"'
expect "pod: catalog audience" "$out" 'value: "lakekeeper.fairtier-system.svc"'
expect "pod: warehouse read only" "$out" $'WANT=\'["describe","select"]\''
expect "pod: writes through the role" "$out" "ROLE=transformations"
refuse "pod: no namespace walk" "$out" "ownership_from_earlier"
refuse "pod: no dbt container" "$out" "dlt_worker.dbt_runner"
refuse "pod: no runner address" "$out" "DBT_RUNNER_ADDR"
refuse "pod: worker gets no OIDC client for dbt" "$out" "dbt-catalog-token"
mounts=$(grep -c "mountPath: /var/run/secrets/kubernetes.io/serviceaccount" <<<"$out")
if [ "$mounts" = 1 ]; then ok "pod: API token in one container"; else bad "pod: API token mounted $mounts times"; fi
https=$(helm template dlt "$chart" -n fairtier-system --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker:0.22.0 --show-only templates/dbt-run.yaml | awk '/name: egress-public-https/,/^---/')
expect "pod: 443 only" "$https" "port: 443"
for cidr in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 127.0.0.0/8 fc00::/7 fe80::/10 ::1/128 ::/128 64:ff9b::/96; do
  expect "pod: 443 not to $cidr" "$https" "- $cidr"
done
role=$(helm template dlt "$chart" -n fairtier-system --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker:0.22.0 --show-only templates/dbt-run.yaml | awk '/kind: Role$/,/^---/')
expect "pod: worker's Role in the run namespace" "$role" "namespace: fairtier-transform"
refuse "pod: worker's Role has no secrets" "$role" "secrets"
refuse "pod: worker's Role has no pod create" "$role" $'resources: ["pods"]\n    verbs: ["create'

out=$(render --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker:0.22.0 --set dbtRun.requireNetworkPolicy=false)
expect "pod: check off only when asked" "$out" $'DBT_RUN_NETWORK_CHECK\n              value: "off"'
out=$(render --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker:0.22.0 --set dbtRun.memoryLimit=2Gi)
expect "pod: 2Gi gives DuckDB 1664MB" "$out" 'value: "1664MB"'
out=$(render --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker:0.22.0 --set-json 'dbtRun.extraEgress=[{"to":[{"ipBlock":{"cidr":"10.1.2.3/32"}}],"ports":[{"port":9000}]}]')
expect "pod: extra egress" "$out" "cidr: 10.1.2.3/32"

fails "pod: limit below 448Mi" "at least 448Mi" --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker:0.22.0 --set dbtRun.memoryLimit=400Mi
fails "pod: limit in another unit" "write it in Mi or Gi" --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker:0.22.0 --set dbtRun.memoryLimit=600M
fails "pod: no run timeout" "transformationRun.timeoutSeconds > 0" --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker:0.22.0 --set transformationRun.timeoutSeconds=0
fails "pod: worker older than 0.22.0" "needs dlt-worker 0.22.0 or newer" --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker:0.21.0
fails "pod: pre-release of 0.22.0" "needs dlt-worker 0.22.0 or newer" --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker:0.22.0-rc.1
fails "pod: worker by digest only" "needs dlt-worker 0.22.0 or newer" --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker@sha256:0000
out=$(render --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker:0.22.1@sha256:0000)
expect "pod: tag with digest" "$out" "DBT_RUN_MODE"
fails "unknown mode" "pod or container" --set dbtRun.mode=job
fails "namespaces value is gone" "catalogIdentity.namespaces is gone" --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker:0.22.0 --set-json 'dbtContainer.catalogIdentity.namespaces=["marts"]'
fails "pod: audience of the API server" "the Kubernetes API accepts" --set dbtRun.mode=pod --set image=ghcr.io/fairtier/dlt-worker:0.22.0 --set dbtContainer.catalogIdentity.audience=https://kubernetes.default.svc


# The worker's own egress (templates/worker-egress.yaml).
out=$(render)
for policy in dlt-worker-egress-cluster dlt-worker-egress-api-server dlt-worker-egress-public; do
  expect "worker egress: NetworkPolicy $policy" "$out" "name: $policy"
done
expect "worker egress: pod opts out of the namespace policy" "$out" "fairtier.com/egress: own"
expect "worker egress: run pod reachable in pod mode" "$out" $'app: dbt-run\n      ports:\n        - {port: 8090'
expect "worker egress: node ports left out" "$out" "- {port: 2381, endPort: 10248, protocol: TCP}"
expect "worker egress: no metadata address" "$out" "- 169.254.0.0/16"
refuse "worker egress: no extra unless set" "$out" "name: dlt-worker-egress-extra"
out=$(render --set dbtRun.mode=container)
refuse "worker egress: no run pod in container mode" "$out" $'app: dbt-run\n      ports:'
out=$(render --set workspaceDb.enabled=false)
refuse "worker egress: no database without one" "$out" $'app: postgresql\n      ports:'
out=$(render --set workerEgress.enabled=false)
refuse "worker egress off: no policy" "$out" "dlt-worker-egress"
refuse "worker egress off: no opt-out label" "$out" "fairtier.com/egress"
out=$(render --set-json 'workerEgress.extra=[{"to":[{"ipBlock":{"cidr":"10.20.0.0/16"}}],"ports":[{"port":5432,"protocol":"TCP"}]}]')
expect "worker egress: extra" "$out" "name: dlt-worker-egress-extra"
expect "worker egress: extra rule" "$out" "cidr: 10.20.0.0/16"

# The worker's database role (templates/worker-db.yaml).
out=$(render)
expect "db role: worker connects as its role" "$out" 'postgres://dlt_worker:$(PGPASSWORD)@'
expect "db role: password from its own Secret" "$out" $'name: dlt-worker-db\n                  key: password'
expect "db role: hook before the StatefulSet" "$out" $'name: dlt-worker-db-role\n  labels:\n    app: dlt-worker-db\n  annotations:\n    argocd.argoproj.io/hook: Sync\n    argocd.argoproj.io/hook-delete-policy: BeforeHookCreation\n    argocd.argoproj.io/sync-wave: "-1"'
expect "db role: grants ConfigMap before the hook" "$out" $'name: dlt-worker-db-grants\n  labels:\n    app: dlt-worker-db\n  annotations:\n    argocd.argoproj.io/sync-wave: "-2"'
expect "db role: Job on its own account" "$(helm template t "$chart" -n fairtier-system --show-only templates/worker-db.yaml 2>&1)" "serviceAccountName: dlt-worker-db"
wdb_rbac=$(helm template t "$chart" -n fairtier-system --show-only templates/worker-db-rbac.yaml 2>&1 | grep -v '^ *#')
expect "db role: its account reads only its Secret" "$wdb_rbac" $'resourceNames: ["dlt-worker-db"]\n    verbs: ["get"]'
expect "db role: its account is bound" "$wdb_rbac" $'  kind: Role\n  name: dlt-worker-db\nsubjects:\n  - kind: ServiceAccount\n    name: dlt-worker-db'
refuse "db role: its account can't read the Gitea admin's login" "$wdb_rbac" "gitea-secrets"
refuse "db role: seed account no longer reads its Secret" "$(helm template t "$chart" -n fairtier-system --show-only templates/seed-rbac.yaml 2>&1 | grep -v '^ *#')" "dlt-worker-db"
# The seed Jobs read no OIDC client: the deposits that needed dlt-oidc are
# retired, and the seed account holds the Gitea admin's login.
seed_rbac=$(helm template t "$chart" -n fairtier-system --show-only templates/seed-rbac.yaml 2>&1 | grep -v '^ *#')
expect "seed account: its reads render" "$seed_rbac" 'resourceNames: ["gitea-secrets", "dlt-git", "transformations-git", "pipelines-git", "dlt-age"]'
refuse "seed account: no read on the worker's client" "$seed_rbac" "dlt-oidc"
expect "db role: run tables only" "$out" "GRANT SELECT, INSERT, UPDATE ON public.%I TO dlt_worker"
expect "db role: grants in the API database" "$out" "db=workspace_api"
fails "db role: needs the local plane" "needs workspacePlaneLocal" --set workspacePlaneLocal=false
out=$(render --set workspacePlaneLocal=false --set workspaceDb.user=postgres)
expect "db role: standalone store on the superuser" "$out" 'postgres://postgres:$(PGPASSWORD)@postgresql.fairtier-system.svc.cluster.local:5432/workspace?'
out=$(helm template t "$chart/../workspace-api" -n fairtier-system 2>&1)
expect "db role: API re-grants after its migration" "$out" "argocd.argoproj.io/hook: PostSync"
expect "db role: API grant hook needs no ConfigMap" "$out" "optional: true"
out=$(render --set workspaceDb.user=postgres)
expect "db role rollback: superuser again" "$out" 'postgres://postgres:$(PGPASSWORD)@'
expect "db role rollback: superuser password" "$out" "key: postgres-password"
refuse "db role rollback: no role hook" "$out" "name: dlt-worker-db-role"
refuse "db role rollback: no account for it" "$out" "serviceAccountName: dlt-worker-db"
refuse "db role rollback: no RBAC for it" "$out" $'kind: Role\nmetadata:\n  name: dlt-worker-db'
out=$(render --set workspaceDb.enabled=false)
refuse "db role: none without the database" "$out" "name: dlt-worker-db-role"
fails "db role: plain name only" "plain lower-case Postgres role name" --set 'workspaceDb.user=a;b'

# The worker's Gitea tokens belong to the bot user (seed-job.yaml step 0).
out=$(render)
expect "gitea bot: worker restarts onto it" "$out" 'fairtier.com/gitea-user: "fairtier-dlt-worker"'
expect "gitea bot: admin tokens revoked after the roll" "$(helm template dlt "$chart" --show-only templates/gitea-admin-tokens-job.yaml)" "argocd.argoproj.io/hook: PostSync"
seed=$(helm template dlt "$chart" --show-only templates/seed-job.yaml)
refuse "gitea bot: no token minted for the admin" "$seed" 'users/$GITEA_USER/tokens'
expect "gitea bot: tokens minted for the bot" "$seed" 'users/$BOT/tokens'
expect "gitea bot: restricted" "$seed" 'restricted: true'
expect "gitea bot: seed may replace a token" "$out" $'resourceNames: ["dlt-git", "transformations-git", "pipelines-git"]
    verbs: ["patch"]'

# Least privilege (ARCHITECTURE.md#hook-service-accounts): each account's
# exact rules, what is bound to which, and who runs as which. A rule added,
# widened or moved to another account fails here.
all=$(render)
rules() { printf '%s\n' "$1" | yq -o=json -I=0 "select(.kind == \"Role\" and .metadata.name == \"$2\") | .rules" | grep -v '^\[\]$'; }
binding() { printf '%s\n' "$1" | yq -o=json -I=0 "select(.kind == \"RoleBinding\" and .metadata.name == \"$2\") | [.roleRef.name, .subjects]" | grep -v '^\[\]$'; }
accounts() { printf '%s\n' "$1" | yq -N 'select(.kind == "Job" or .kind == "CronJob" or .kind == "Deployment" or .kind == "StatefulSet" or .kind == "DaemonSet") | .metadata.name + "=" + ((.spec.template.spec.serviceAccountName // .spec.jobTemplate.spec.template.spec.serviceAccountName) // "default")' | LC_ALL=C sort | paste -sd' '; }
same() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: $2"; fi; }
# Every Role, as JSON lines: a parse failure must not pass the checks below
# by printing nothing. A rule touches Secrets if it names them or "*", and
# empty resourceNames means every name.
allroles() { printf '%s\n' "$1" | yq -o=json -I=0 'select(.kind == "Role" or .kind == "ClusterRole")' | grep -v '^\[\]$'; }
touches='((.resources | contains(["secrets"])) or (.resources | contains(["*"])))'
wide() { printf '%s\n' "$1" | yq -p=json -o=json -I=0 ".rules[] | select($touches and ((.resourceNames // []) | length == 0) and ((.verbs - [\"create\"]) | length > 0))"; }
creators() { printf '%s\n' "$1" | yq -p=json -N "select(.rules | any_c($touches and ((.verbs | contains([\"create\"])) or (.verbs | contains([\"*\"]))))) | .metadata.name" | LC_ALL=C sort -u | paste -sd' '; }
wildcards() { printf '%s\n' "$1" | yq -p=json -o=json -I=0 '.rules[] | select((.verbs | contains(["*"])) or (.resources | contains(["*"])) or (.apiGroups | contains(["*"])))'; }
same "rbac: seed rules" "$(rules "$all" dlt-seed)" \
  '[{"apiGroups":[""],"resources":["secrets"],"resourceNames":["gitea-secrets","dlt-git","transformations-git","pipelines-git","dlt-age"],"verbs":["get"]},{"apiGroups":[""],"resources":["secrets"],"resourceNames":["dlt-git","transformations-git","pipelines-git"],"verbs":["patch"]},{"apiGroups":[""],"resources":["pods"],"resourceNames":["dlt-worker-0"],"verbs":["delete"]},{"apiGroups":[""],"resources":["secrets"],"verbs":["create"]}]'
same "rbac: seed bound to its account" "$(binding "$all" dlt-seed)" '["dlt-seed",[{"kind":"ServiceAccount","name":"dlt-seed"}]]'
# The PostSync revoke only reads: the admin's login and the three git Secrets.
same "rbac: revoke rules" "$(rules "$all" dlt-gitea-admin-tokens)" \
  '[{"apiGroups":[""],"resources":["secrets"],"resourceNames":["gitea-secrets","dlt-git","transformations-git","pipelines-git"],"verbs":["get"]}]'
same "rbac: revoke bound to its account" "$(binding "$all" dlt-gitea-admin-tokens)" '["dlt-gitea-admin-tokens",[{"kind":"ServiceAccount","name":"dlt-gitea-admin-tokens"}]]'
same "rbac: db-role rules" "$(rules "$all" dlt-worker-db)" \
  '[{"apiGroups":[""],"resources":["secrets"],"resourceNames":["dlt-worker-db"],"verbs":["get"]},{"apiGroups":[""],"resources":["secrets"],"verbs":["create"]}]'
# Every pod spec in the default render is listed here.
same "rbac: who runs as which account" "$(accounts "$all")" \
  "dbt-catalog-access-initial=dbt-catalog-access dbt-catalog-access=dbt-catalog-access dlt-gitea-admin-tokens=dlt-gitea-admin-tokens dlt-seed=dlt-seed dlt-worker-db-role=dlt-worker-db dlt-worker=dlt-worker"
roles=$(allroles "$all")
[ "$(printf '%s\n' "$roles" | grep -c .)" -eq 6 ] && ok "rbac: six Roles" || bad "rbac: Roles are $roles"
same "rbac: no unnamed Secret read or write" "$(wide "$roles")" ""
same "rbac: who may create Secrets" "$(creators "$roles")" "dlt-seed dlt-worker-db"
same "rbac: no wildcards" "$(wildcards "$roles")" ""
# Every account, Role and binding at wave -2, before the hooks (wave -1) and
# the workloads that run as them.
same "rbac: accounts before the hooks" "$(printf '%s\n' "$all" | yq -N 'select(.kind == "ServiceAccount" or .kind == "Role" or .kind == "RoleBinding") | select(.metadata.annotations."argocd.argoproj.io/sync-wave" != "-2") | .kind + "/" + .metadata.name')" ""

exit $failed
