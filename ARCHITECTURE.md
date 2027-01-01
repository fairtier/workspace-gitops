# The workspace machine, component by component

The complete on-box stack for the **dedicated Hetzner VM per customer**
substrate. Every box runs single-node k3s (Traefik + servicelb enabled) with
its own ArgoCD, which syncs this repository — one `Application` per directory
under `charts/`, all of them reached from `charts/root`, and nothing outside
`charts/` is deployed. One git tree serves the whole fleet, but boxes do
**not** track `master` — or any branch. Each box pins an immutable commit and
moves when its operator moves it; see [Fleet rollout](#fleet-rollout) below.

**This tree is published**, because every box's ArgoCD must be able to pull it
without a credential — read [PUBLIC.md](./PUBLIC.md) first for what that means
for the comments here: they carry the reasoning behind the values, but they
name no internal file and no box.

## Fleet rollout

**A box declares the version it wants. This repository never pushes one.**
Every box's root `Application` (`box-root`) pins an **immutable commit**, and
nothing that happens in this tree — a merge, a tag, a branch — moves any box.
Publishing a version and deploying a version are separate acts with separate
operators.

That is a deliberate inversion of the earlier design, which had boxes follow a
moving "ring" branch here. A branch is a pointer inside the artifact, so
whoever can push to the artifact can move every follower; a box tracking it is
operated by this repository rather than by its owner. Pinning a commit removes
that entirely — and it removes the branch's real cause, too: `user_data` is
immutable after provisioning, so the ref baked at create time can never change,
and a moving branch was the only way such a pin could ever move at all.

**The interface is `box-root`, and it is the same one for everybody:**

| Field | Purpose |
|---|---|
| `spec.source.targetRevision` (+ the matching helm parameter) | which commit this box runs — upgrade *and* rollback |
| `spec.source.repoURL` (+ the matching helm parameter) | which tree it runs from — point it at a fork |

Both halves must move together: the root app is *self-managed* (it renders its
own definition from its own helm parameters), so editing only `spec.source.*`
lets the next render write the old value back. Edit both and the change is a
fixed point that reproduces itself, and the bootstrap-retire sentinels keep a
reboot from reverting it.

Per-box ArgoCD polls this repo (default ~3 min), so a pin change rolls a box
**without touching Terraform**.

### Two operators, one mechanism

**Self-hosted.** You are the operator. Pick a release, set the two fields, done
— and if you fork this tree, set `repoURL` too and carry your own patches.
Releases are tagged here with notes; a tag is a human index into history, not
something a box has to trust. Nothing about this path requires FairTier to
exist, be reachable, or agree.

**Managed.** FairTier's control plane keeps a desired commit per box and
answers when the box **asks** for it — the box authenticates outbound with its
own identity; nothing reaches inward. A small on-box agent compares that answer
to `box-root` and patches it. Staging is a set of boxes on a channel rather
than a branch topology: move the canary channel, verify, then move stable.
If the control plane is unreachable, the box keeps its pin and keeps running.

The property that matters for anyone leaving: **the managed path is one
component you can delete** — see [Turning off managed
updates](#turning-off-managed-updates). Remove the agent and no write path
exists, because none ever pointed inward. The box keeps running at its pin
indefinitely, and what remains is the self-hosted path above — the same fields,
the same object, nothing new to learn.

> **Status:** live. The agent ([box-release/](./charts/box-release/)) is on by
> default (`releaseAgentEnabled` in [charts/root/values.yaml](./charts/root/values.yaml))
> and the control plane on the other end of it answers. With it off, a box is
> exactly a self-hosted one: the pin moves by hand, by whoever operates the box.

**Rollback is the same write with an earlier commit** — nothing is destroyed,
git is the history. The caveat is not git but the payload: workspace-api
migrates its database up when it starts and refuses to start on a database
migrated past its own newest migration, so past a migration boundary the
honest lever is the down migrations or a restore from backup, not a pin move.
A second caveat is a box with the [R2 signer](#r2-signer) on: a commit from
before that switch drops it, and the box's catalog then hands out no keys.

**Where the boundary is, in every commit.** `schemaVersion` in
[charts/workspace-api/values.yaml](./charts/workspace-api/values.yaml), beside
the `image` it describes, is the number of that image's newest migration (CI,
`charts/workspace-api/tests/schema-version.sh`, checks the two agree). Your
database's side is workspace-api's own `HealthService/Check`
`schema_version`. A commit whose `schemaVersion` is lower than that is a
rollback you can't take by moving the pin alone. Commits from before the field
carry none.

The managed path uses the same two numbers: the agent reads the box's
`schema_version` and reports it when it asks (a report, never a question; the
answer does not depend on it), and the control plane refuses to move a box to
a commit below it unless an operator overrides it with a restore plan.

### Turning off managed updates

```bash
kubectl -n argocd delete application box-release
```

That is the whole operation, and it lasts: through self-heal, later syncs, an
ArgoCD restart, a reboot, and upgrades you make yourself — by moving the pin or
by pointing `repoURL` at a fork. Give it two minutes, then check:

```bash
kubectl -n argocd get application box-release        # NotFound
kubectl -n argocd get application box-root \
  -o jsonpath='{.spec.source.targetRevision}{"\n"}{.spec.source.helm.parameters}{"\n"}'
                                                     # lists releaseAgentEnabled, "false"
```

**How it lasts.** `box-root` renders `box-release` and self-heals, so a bare
deletion would be undone in seconds. The agent's chart therefore carries a
[PostDelete hook](./charts/box-release/templates/on-delete.yaml) that records
the decision on `box-root` as the helm parameter `releaseAgentEnabled=false`,
and the self-managed root app reproduces that parameter from then on, the way it
does the pin. The agent can reappear for some seconds before that has settled
(ArgoCD releases before 3.4.18 may let go of the deletion early); the hook keeps
running regardless, and `box-root` then removes the agent itself.

What can undo it:

- **Moving the pin to a commit older than this feature.** Its `box-root` does
  not know the parameter and drops it, and the agent returns. Delete it again
  after moving forward. The same goes for a box still *running* such a commit:
  there, deleting the Application does not last.
- **Stripping the finalizers off `box-release`** to force a stuck deletion: that
  skips the hook. Fix what blocks the hook instead —
  `kubectl -n fairtier-system describe job box-release-on-delete`.
- **A reboot before [bootstrap-retire](#cloud-init-drift) has run**, which
  restores all of `box-root` to its provisioning-day copy, pin included. It runs
  on the first sync; check for `fairtier-root-app.yaml.skip`.

**Credential delivery is a separate switch**, because it is a separate decision:
a box in transition may want to stop taking our deploys and keep the credentials
coming. [box-secrets/](./charts/box-secrets/) delivers the monitoring tokens the
control plane holds for the box, and deleting its Application does *not* last.
Turn it off with the parameter:

```bash
kubectl -n argocd patch application box-root --type json -p \
  '[{"op":"add","path":"/spec/source/helm/parameters/-",
     "value":{"name":"boxSecretSyncEnabled","value":"false"}}]'
```

`box-secrets` disappears on the next sync; if it is still there after five
minutes a sync was in flight, so run the command again. Secrets already
delivered stay, and nothing rotates them any more.

**Turning either back on** is the reverse: `kubectl -n argocd edit application
box-root` and set the parameter to `"true"`. The entry then disappears by
itself — only an opt-out is stored, so a box that never made one carries neither
parameter and follows the chart default.

**Stuck sync runbook** (hit live 2026-07-09): a crashlooping Sync-hook Job
pins its sync operation to the operation's original revision — retries
(`BeforeHookCreation`) recreate the hook from that OLD revision, so pushing
a fix does NOT reach the box while the operation runs, and the app can even
report `Synced` (hooks are excluded from the diff). Restarting the
application controller does not help (it resumes in-flight operations), and
`kubectl delete job` hangs on the `argocd.argoproj.io/hook-finalizer`
(deadlock: the controller waits on the job, the delete waits on the
controller). Recovery over ops SSH:

```bash
kubectl -n argocd patch application <app> --type json -p '[{"op":"remove","path":"/operation"}]'
kubectl -n fairtier-system patch job <hook-job> --type json -p '[{"op":"remove","path":"/metadata/finalizers"}]'
# wait for operationState.phase=Failed, then request a fresh sync at HEAD:
kubectl -n argocd patch application <app> --type merge -p '{"operation":{"initiatedBy":{"username":"ops-break-glass"},"sync":{"prune":true}}}'
```

**Why the pin has to be moved on the box, not in Terraform.** The ref reaches a
new box through cloud-init `user_data`, which is immutable after provisioning
(`ignore_changes`, because rewriting it would replace the server and the
customer's local state with it). So the provisioning-time value is
**create-only for the life of the box**, and every day-2 change — by an owner
or by the managed agent — is a write to `box-root`. That immutability is the
whole reason a moving branch existed; the fix is a day-2 write path, not a
mutable artifact.

Health feedback: each box's Alloy ships
`argocd_app_info` (sync/health per app, labeled `customer=<slug>`) to the
central Prometheus — see [Fleet telemetry](#fleet-telemetry-alloy--central).
"Did the rollout land everywhere" is a central Grafana query
(`argocd_app_info{fleet="box", sync_status!="Synced"}`), and the
`BoxArgoAppOutOfSync`/`BoxArgoAppUnhealthy` alerts
fire if a rollout leaves an app stuck for 30+ minutes.

## Bootstrap chain

cloud-init (authored in the provisioning Terraform, shared by all VM
substrates — **not** in this directory)
writes into `/var/lib/rancher/k3s/server/manifests/`:

1. a `HelmChart` CR installing **Argo CD** via the k3s built-in
   helm-controller — version pinned by cloud-init, matching the shared
   cluster (whose tracking pin carries its own caveat: read it before
   changing this one). **Bootstrap
   install only**: after the first sync the [argocd/](./charts/argocd/) app adopts
   this CR, so day-2 upgrades come from the `argocdChartVersion` pin in
   [charts/root/values.yaml](./charts/root/values.yaml);
2. a repo `Secret` (a **read-only deploy token** for this repository — which
   a public tree no longer needs);
3. the root app-of-apps `Application` — the canonical copy is
   [root-app.yaml](./root-app.yaml); cloud-init templates `repoURL`,
   `targetRevision` and the per-customer helm parameters (`slug`,
   `baseDomain`, `acmeEmail`). After the first sync the root app is
   **self-managed** ([charts/root/templates/root-app.yaml](./charts/root/templates/root-app.yaml)),
   so day-2 spec changes converge too;
4. the per-customer `Secret`s/`ConfigMap`s in namespace `fairtier-system`
   (contract below) — deliberately **minimal**: only credentials the
   platform must know centrally. Everything else is generated on the box
   (see [Day-2 changes](#day-2-changes-what-converges-and-what-is-frozen)).

ArgoCD owns the charts *and* (via seed Jobs) the box-local secrets;
cloud-init owns only bootstrap identity and the centrally-known credentials.

**These files are bootstrap-only, and are retired once they have done their
job.** k3s applies `/var/lib/rancher/k3s/server/manifests` at *every* k3s
start, not just the first, so each of them would otherwise re-assert its
provisioning-day content over the GitOps twin at every reboot — a second
writer, running last, on a file no one can edit
([cloud-init drift](#cloud-init-drift)). [bootstrap-retire/](./charts/bootstrap-retire/)
writes a k3s `.skip` sentinel beside each file once its twin is in place,
which stops k3s applying it and leaves everything it already created alone.

## App-of-apps layout

[root-app.yaml](./root-app.yaml) points at [apps/](./charts/root/), a small Helm
chart that templates one ArgoCD `Application` per component. Per-customer
values flow **root app helm parameters → app-of-apps chart → child
Application helm parameters** — that is the only supported, explicit
injection path; nothing reads config from the cluster at render time.

The table names images and charts but not their versions: a version lives
only where it is pinned — the image in each chart's `values.yaml` (or its kustomization or
vendored manifests), an upstream chart's version in [charts/root/values.yaml](./charts/root/values.yaml), a library inside an image in that image's own repo — so
this page cannot fall behind a release. Version numbers below are history (what
changed in which release), not the current pin.

| App (sync wave)           | Source(s)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         | Namespace         |
|---------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|-------------------|
| `metadata-block` (-1)     | [metadata-block/](./charts/metadata-block/) (mini chart, `alpine/k8s` DaemonSet, privileged with the node's PID namespace) — keeps every pod off the metadata address from its first packet with a rule at the node and a systemd unit that puts it there at boot before k3s ([at the node](#metadata-block)); `metadataBlock` in [root/values.yaml](./charts/root/values.yaml) | `kube-system`     |
| `argocd` (0)              | [argocd/](./charts/argocd/) (mini chart adopting the bootstrap `HelmChart` CR — day-2 ArgoCD upgrades; chart `argocdChartVersion` in [root/values.yaml](./charts/root/values.yaml), with the image tag moved past the chart's in the `HelmChartConfig`; the release's **values** live in a [`HelmChartConfig`](./charts/argocd/templates/helmchartconfig.yaml) so they outrank the frozen cloud-init copy, see [cloud-init drift](#cloud-init-drift))                                                                                                                                                                                                                                                                                                                                                                                                                                   | `kube-system`     |
| `box-root` (0)            | [charts/root/templates/root-app.yaml](./charts/root/templates/root-app.yaml) (self-managed root app, `Prune=false`)                                                                                                                                                                                                                                                                                                                                                                                                                             | `argocd`          |
| `cert-manager` (0)        | chart `jetstack/cert-manager` (`certManagerChartVersion` in [root/values.yaml](./charts/root/values.yaml)) + [cert-manager/values.yaml](./charts/cert-manager/values.yaml) + [cert-manager/issuers/](./charts/cert-manager/issuers/) (mini chart: `letsencrypt-prod` ClusterIssuer)                                                                                                                                                                                                                                                                                                                              | `cert-manager`    |
| `postgres` (0)            | [postgres/](./charts/postgres/) (kustomize, `postgres` StatefulSet + `postgres_exporter` metrics sidecar on `:9187`, see [PostgreSQL metrics](#postgresql-metrics))                                                                                                                                                                                                                                                                                                                                                                                                                                                            | `fairtier-system` |
| `casdoor` (1)             | [casdoor/](./charts/casdoor/) (mini chart, image `casbin/casdoor`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                | `fairtier-system` |
| `workspace-db` (1)        | [workspace-db/](./charts/workspace-db/) (plain manifests, `migrate/migrate` Sync-hook Job) — schema of the box-local `workspace` database (created by the postgres ensure-databases Job): local-first run history for the dlt-worker on a box that has **not** been cut over, the box half of the control-plane/workspace-plane state inversion; migrations are additive-only and column-compatible with the central run tables. **Dead once `workspacePlaneLocal` is on** (Phase 3D): the worker then records runs straight into `workspace_api`, where the Console reads them, so this database stops being written and is kept only as the rollback target                                        | `fairtier-system` |
| `openfga` (1)             | [openfga/](./charts/openfga/) (kustomize, image `openfga/openfga`)                                                                                                                                                                                                                                                                                                                                                                                                                                                               | `fairtier-system` |
| `lakekeeper` (2)          | chart `lakekeeper` (`lakekeeperChartVersion` in [root/values.yaml](./charts/root/values.yaml); image tag in its values) + [lakekeeper/values.yaml](./charts/lakekeeper/values.yaml) + [lakekeeper/ingress/](./charts/lakekeeper/ingress/)                                                                                                                                                                                                                                                                                                                                                                               | `fairtier-system` |
| `duckflight` (2)          | OCI chart `ghcr.io/fairtier/charts/duckflight` (`duckflightChartVersion` in [root/values.yaml](./charts/root/values.yaml), image tag in [duckflight/values.yaml](./charts/duckflight/values.yaml); the two move together, and DuckDB (its version pinned in the duckflight repo's `go.mod` as `duckdb-go-bindings`, whose v0.XYYZZ.0 encodes DuckDB X.YY.ZZ) is linked without the tpch/tpcds extensions. Chart history: 0.0.26, 0.0.25 and 0.0.24 have the templates of 0.0.23 (image 0.6.7 counts a view whose body no longer binds as a view, so its own bind error reaches the caller; image 0.6.6, in a read-only session, allows a name ending in a file type, such as `data.csv`, only when it binds to a real table or view; 0.6.5, which refused them all, was never deployed); 0.0.23 defaults `image.tag` to its `appVersion` (pinned here anyway) and is published only once that image exists (image 0.6.4 drops an allowlist entry Kubernetes left as `$(VAR)`, with a WARN); 0.0.22 has the templates of 0.0.20 and is the first chart published as committed, its `appVersion` the image version (image 0.6.3: an unset allowlist means nothing but the catalog, here set through `warehouseBucketSecret`; no persistent secrets); 0.0.21 has the templates of 0.0.20 (image 0.6.2 retries a read-only engine that cannot boot instead of stopping); 0.0.20 adds `readOnly.icebergSecret`, the read-only engine's own catalog client ([access to the catalog](#duckflights-access-to-the-catalog)); 0.0.19 (image 0.6.0) locks the main engine down like the read-only one, takes credentials as files, and adds `engine.*`; chart and image move together, since 0.0.8 defaults the tag to `latest`, except for an image-only release such as 0.5.9, which keeps chart 0.0.18; 0.0.18 and 0.0.17 have the templates of 0.0.16 (they ship with images 0.5.8 and 0.5.7, which add startup warnings for weak secrets); 0.0.16 adds `rateLimit.authFailureRps`, `authFailureBurst` and `trustedProxies`, with 0 meaning off; 0.0.15 adds `auth.disabled` and refuses conflicting auth values at render (image 0.5.5 fails closed); 0.0.14 has no template change; 0.0.13, 0.0.12, 0.0.11 and 0.0.10 have the templates of 0.0.9; 0.0.9 adds `tempDir.maxMiB`, probes that survive a stalled machine, and optional Secret references for the read-only token and the warehouse bucket (the token only with `mcpEnabled`; the bucket on every machine since the read-only engine is); 0.0.8 = tag `helm/v0.0.8`, which adds the optional read-only session values — `readOnly.*` and the `auth-readonly-tokens` Secret key — `readOnly.*` on every machine since 2026-12-27 (the Basic login's engine), the agents' token only with `mcpEnabled`, see [values-agent-sql.yaml](./charts/duckflight/values-agent-sql.yaml); 0.0.7, where `extensions.image` means EXTRAS — a union over the set baked into the server image, unset = no initContainer; 0.0.6 added the reconcileSql mount + tempDir; 0.0.5 brought restricted-PSA securityContexts + no SA token by default) + [duckflight/values.yaml](./charts/duckflight/values.yaml) + [duckflight/ingress/](./charts/duckflight/ingress/) + [duckflight/catalog-access/](./charts/duckflight/catalog-access/) (what the SQL editor may write in the catalog, [details](#duckflights-access-to-the-catalog)) + [duckflight/auth/](./charts/duckflight/auth/) (its static token and Basic login, [rotation](#rotating-duckflights-logins))                                                                                                                                                                                                                                                                                                                                                     | `fairtier-system` |
| `gitea` (2)               | [gitea/](./charts/gitea/) (mini chart, image `docker.gitea.com/gitea` rootless) — hosted git for transformation repos                                                                                                                                                                                                                                                                                                                                                                                                             | `fairtier-system` |
| `rill` (2)                | [rill/](./charts/rill/) (mini chart, image `rilldata/rill` + oauth2-proxy + snapshot-sidecar in git mode + `rill-deploy-shim`, enabled — it fronts Rill and turns the Deploy button into a `TriggerSnapshot`) — the box BI tool; **two instances of the same project**: the editor (`rill.`) and a read-only `--preview` viewer (`dashboards.`), each with its own PVC + oauth2-proxy; project content synced with the on-box Gitea repo (see [Rill project git sync](#rill-project-git-sync))                                             | `fairtier-system` |
| `dlt` (2)                 | [dlt/](./charts/dlt/) (mini chart, image `ghcr.io/fairtier/dlt-worker` + snapshot-sidecar in git mode) — ingestion worker; schedules from the box `pipelines` checkout and decrypts `*.credentials.age` from it with the box age identity, writes Iceberg via the on-box Lakekeeper, state synced with the on-box Gitea repo (see [dlt state git sync](#dlt-state-git-sync)). dbt runs in a Job of its own per run, in the namespace `fairtier-transform` (`dbtRun.mode: pod`, [dbt run pods](#dbt-run-pods)), because a dbt project is foreign code: no file and no secret of the worker's, a catalog token that ends with the pod, and a network of its own. `python -m dlt_worker.probes dbt-isolation` in the worker container checks that from inside a build. With `dbtRun.mode: container` it runs in a second container of the worker pod (`dbt`), with its own user, a read-only root file system, no volume but an empty `/tmp`, and the token of `dlt-dbt` ([dbt's access to the catalog](#dbts-access-to-the-catalog)); with `dbtContainer.catalogIdentity` off as well, it gets the worker's own OAuth client `dlt-oidc` instead, and a project can read that client and act as the worker: in the catalog (where it may change and drop the pipelines' tables), toward the box's own workspace-api (whose poll hands out `file_upload` storage credentials), and, until 2026-12, toward the FairTier control plane, where box-secrets, box-release, the casdoor seed's deposit and workspace-api's relays used it (each has [a client of its own](#box-applications-on-centrals-internal-api) now, and central takes none of those procedures from `dlt-oidc` once its rollout switches are off). Before pod mode every machine ran that way, or with dbt inside the worker container itself, so `dlt-oidc` has to be rotated once after the switch ([how](#dlt-oidc-rotation), in a change of its own). The container shares the pod's network, so it reaches what the worker reaches ([what that does not stop](#what-the-dbt-container-does-not-stop)). Since the Phase 3C cutover `FAIRTIER_API_URL` points at the box's own `workspace-api:8081` — there is no phone-home, and since split Phase 4 nowhere else it could point. That poll is a **trigger feed**, not a config feed: Phase 2.5 shrank `GetPipelineConfigs` to Run-now triggers, `file_upload` storage credentials and the last-run watermark, and worker 0.9.0 requires the checkout (`PIPELINES_DIR`) | `fairtier-system` |
| `iceberg-maintenance` (2) | [iceberg-maintenance/](./charts/iceberg-maintenance/) (mini chart, image `ghcr.io/fairtier/iceberg-maintenance`, which bakes pyiceberg, pinned in that repo's `pyproject.toml`) — nightly CronJob: small-file compaction, snapshot expiry (7-day time-travel window) and an orphan-file sweep (Lakekeeper's maintenance task queues are enterprise-only, so the sweep is ours). The sweep runs in `dry-run` on every box whose `orphanSweepMaxDeletes` is 0 — a per-box helm parameter on that box's own `box-root` Application, and [charts/root/values.yaml](./charts/root/values.yaml) records why it is deliberately not a slug-keyed value in this repo — so arming is **per box** and needs that box's own live-set proof first, which the `iceberg_maintenance.verify` module produces; auths as its own client `iceberg-maintenance` (Secret `iceberg-maintenance-oidc`, [its identity](#iceberg-maintenance-identity)); since image 0.14.0 it ends every run by sending its run report to the box's own `workspace-api:8081` (`report` in its values), which the machine status shows, and keeps an undelivered one on the small PVC `iceberg-maintenance-state` for the next run. local-path binds that claim only when the first run's pod is scheduled (`WaitForFirstConsumer`), so on a new box it is Pending for up to a day; it opts in (annotation `fairtier.com/healthy-until-first-consumer`) to the box ArgoCD's PVC health check in [helmchartconfig.yaml](./charts/argocd/templates/helmchartconfig.yaml), which counts that wait as Healthy, so the Application and the machine status do not show it as in progress. Every other claim keeps ArgoCD's built-in rule, and so does this one once a node is picked or provisioning starts                                                                                                       | `fairtier-system` |
| `box-secrets` (2)         | [box-secrets/](./charts/box-secrets/) (mini chart, `alpine/k8s` Sync-hook Job + 15-minute CronJob) — the central→box credential channel: mints a box Casdoor token, calls `BoxCredentialService.FetchBoxSecrets`, and reconciles the answer into Kubernetes Secrets (into other namespaces too, where the consumer lives — the mapping in [box-secrets/values.yaml](./charts/box-secrets/values.yaml) names one). **Wave 2 is a floor, not a preference**: it authenticates with its own `box-secrets-oidc` client ([its identity](#box-applications-on-centrals-internal-api)), which casdoor seeds at wave 1, so nothing earlier can work and no consumer before wave 3 can read a box secret. A failed or 501 fetch leaves existing Secrets untouched — a central rollback must never blank a live credential. Off with `boxSecretSyncEnabled`, separately from deploys ([how](#turning-off-managed-updates)) | `fairtier-system` |
| `box-release` (2)         | [box-release/](./charts/box-release/) (mini chart, `alpine/k8s` Sync-hook Job + CronJob) — **the deploy agent, and the whole of it**: mints a token of its own box Casdoor application `box-release` ([its identity](#box-applications-on-centrals-internal-api)), asks the control plane `release.v1.ReleaseService/GetBoxRevision`, and patches `box-root`'s `targetRevision` and its mirroring helm parameter when the answer differs. RBAC is `get`+`patch` on **one Application by name**, nothing else, and there is no `list`. A non-commit answer is refused rather than applied, and so is a commit that `master` (`releaseBranch`) of the root app's own repository has not reached — a fork's commit or an unmerged pull request's head, which GitHub serves under this repository's name by SHA; an older `master` commit passes, so rollback is unaffected. The check fetches over `https` without credentials, so an ssh or private `repoURL`, or a `releaseBranch` that does not exist, is refused on every run (the Job fails visibly) rather than retried. An unreachable or silent control plane, or a git host the check cannot reach, leaves the pin untouched. On by default (`releaseAgentEnabled`). Deleting this Application removes every path by which anyone but the box's own operator can deploy to it, and [the deletion lasts](#turning-off-managed-updates) — nothing else depends on it | `fairtier-system` |
| `workspace-api` (3)       | [workspace-api/](./charts/workspace-api/) (mini chart, image `ghcr.io/fairtier/workspace-api` — the public [workspace plane](https://github.com/fairtier/workspace-api) the central FairTier API also imports as a Go module) — the product RPCs served **from the box**: box Postgres (`workspace_api` database, migrated by the binary) + box Gitea as source of truth, box Casdoor as the only trusted issuer, adopt + stuck-run sweeps in-process (the stuck-run sweep waits out the dlt-worker's own run limits — every attempt plus backoff plus 1h — which both Applications take from one place, `pipelineRun` in [charts/root/values.yaml](./charts/root/values.yaml); never override them per chart; since 0.47.0 a transformation stuck-run sweep does the same for dbt runs, waiting out the worker's dbt-run limit plus 1h, from `transformationRun` in the same file). The database starts empty and the adopt sweep **hydrates it from the box repos** (0.4.0+, `importFromRepo` lever): untracked `pipelines/*.yaml` / `transformations/*.yaml` are imported as rows keeping the ids the files carry, read-only toward the repos. Public mux published at `api.customer-<slug>.<baseDomain>`; the internal `:8081` (worker poll) is Service-only and [admits only](#ingress-policies) the worker pod, box-secrets and the iceberg-maintenance job. **0.6.0 (Phase 3C)** is what lets a browser reach it: `GET /.well-known/fairtier-workspace` (unauthenticated — the Console cannot present a token before it learns which Casdoor to ask) advertises the box's issuer, org and `console` client id, and the seed Job mints that Casdoor app + Secret `console-oidc`; the same client id (`WORKSPACE_CONSOLE_CLIENT_ID`) binds sessions to that app, so tokens minted for `rill`/`duckflight`/`dlt-worker` cannot reach the product RPCs — unconditionally since 0.40.0, which also accepts only Casdoor access tokens of this box's issuer and organization (no lever). Ships **shadow** until the per-customer cutover marker is set (split Phase 3C/3D); fleet lever `workspaceApiEnabled` in [charts/root/values.yaml](./charts/root/values.yaml). **Access tokens** (`access_token.v1`, and `workspace:manage` tokens on the API for scripts, CI and the Terraform provider) are their own chart value since workspace-api 0.89.0, `accessTokens.enabled` → `ACCESS_TOKENS_ENABLED`, **on** for the whole fleet, so a workspace without MCP has them; `mcp.enabled` turns them on as well. The **MCP endpoint** (`/mcp`, a person's own agent operating the workspace with a workspace access token, created on the Console's `/agents` page) is **on** since 2026-12, for the operator's own testing on the demo workspace, then the whole fleet: fleet value `mcpEnabled` in the same file → chart value `mcp.enabled` → `MCP_ENABLED`; 0.39.0 is the first image that reads it, agent SQL would run only on DuckFlight's read-only engine, and its threat model is in workspace-api's `docs/mcp.md`. The same value turns on [OAuth sign-in to `/mcp`](#oauth-sign-in-to-mcp) for claude.ai, which needs an image of at least `mcp.oauthMinImage` (workspace-api#90; the chart refuses to render an older one while `mcp.enabled`). 0.39.0 also brings workflows (migrations 000006–000008; rolling back below it needs their down migrations first); 0.40.0 adds the mass-deletion hold (migration 000009: roll back only with no hold open); 0.41.0 adds the schemas a transformation writes to (migration 000010, additive; rolling back drops the record of which schemas belong to transformations, see [dbt's access to the catalog](#dbts-access-to-the-catalog)); 0.44.0 to 0.55.0 add migrations 000011–000018, and below 0.53.0 the down migrations are not all harmless (000016 revokes every workspace-owned token, 000017 deletes every archived pipeline with its run history): read the image's note in [workspace-api/values.yaml](./charts/workspace-api/values.yaml) before any rollback. Runs as its own ServiceAccount `workspace-api` ([rbac.yaml](./charts/workspace-api/templates/rbac.yaml)), read only, for the machine status (`MachineService`, MCP `machine_status`): `get` on the CronJobs `box-backup` and `iceberg-maintenance` by name, `get`+`list` on Applications in `argocd`. No write, no pods, logs or exec: those cannot be granted by name, so running a backup, restarting or reading logs stays the operator's | `fairtier-system` |
| `backup` (3)              | [backup/](./charts/backup/) (mini chart, `postgres` + `ghcr.io/rclone/rclone`) — nightly CronJob: pg_dump of every box database + tar of the Gitea PVCs → the customer's own bucket under `backups/`, 7-day retention (see [Backups](#backups))                                                                                                                                                                                                                                                                         | `fairtier-system` |
| `observability` (3)       | chart `grafana/alloy` (`alloyChartVersion` in [root/values.yaml](./charts/root/values.yaml)) + [observability/values.yaml](./charts/observability/values.yaml) + [observability/config/](./charts/observability/config/) (mini chart: per-box River config + kubelet-metrics RBAC) — ships pod logs → central Loki (tenant = slug) and node/ArgoCD/cert-manager/cadvisor metrics → central Prometheus, outbound-only through `ingest.<baseDomain>` (see [Fleet telemetry](#fleet-telemetry-alloy--central)); local OTLP `:4317` receiver keeps DuckFlight's exporter target resolvable (traces dropped, v1). Behind `betterstack.enabled` (on since 2026-08-15) the same three signals also go **direct** to this box's own Better Stack source — a second remote_write endpoint, an `otelcol.receiver.loki` bridge for logs, and a real destination for traces instead of the blackhole; credentials arrive through `box-secrets`, never cloud-init. Additive only: the central push is untouched either way | `observability`   |
| `system-upgrade` (3)      | [system-upgrade/](./charts/system-upgrade/) (vendored rancher/system-upgrade-controller manifests + the `k3s-server` Plan) — k3s day-2 upgrades: the Plan pins the fleet to `k3sVersion` in [charts/root/values.yaml](./charts/root/values.yaml); bumping the pin upgrades k3s through the normal GitOps rollout (cordon-only on the single node, no drain)                                                                                                                                                                                  | `system-upgrade`  |
| `bootstrap-retire` (3)    | [bootstrap-retire/](./charts/bootstrap-retire/) (mini chart, `alpine/k8s` Sync-hook Job + daily CronJob) — writes a k3s `.skip` sentinel beside each cloud-init manifest whose GitOps twin exists, retiring the second writer that k3s's every-start re-apply creates ([cloud-init drift](#cloud-init-drift)); the only workload in the tree with a read-write hostPath (`metadata-block` writes to the node too, through the node's mount namespace)                                                                                                                                                              | `kube-system`     |
| `console` (4)             | [console/](./charts/console/) (mini chart, image `ghcr.io/fairtier/console` — the public [workspace Console](https://github.com/fairtier/console), split out of the hosted Console) — the browser UI over `workspace-api`, served at `console.customer-<slug>.<baseDomain>`: a Bun static server + `/config.json` from `FT_*` env (all per-box values at runtime, the image ships neutral), PKCE against the box Casdoor `console` app (client id from Secret `console-oidc`; the redirect URI was pre-registered by the workspace-api seed Job). Wave 4: needs that Secret (wave 3) and is useless without workspace-api anyway. Fleet lever `consoleEnabled` in [charts/root/values.yaml](./charts/root/values.yaml)                                                                                            | `fairtier-system` |

All apps sync `automated` + `prune` + `selfHeal` with **unbounded** retries
(`limit: -1`, backoff capped at 5m). A bounded budget is a trap: ArgoCD never
auto-retries a revision whose sync failed, so a box that stays overloaded
longer than the budget (a whole-stack release once livelocked a 4GB box for
about an hour, killing repo-server so every sync failed on `connection
refused`) is left half-deployed on that revision until a *new* one is
released — the agent keeps reporting "already at" and nothing moves. Sync waves
order Application *creation*; real readiness ordering is handled inside the
components (wait-for-postgres init containers, migration jobs, ArgoCD
retries) — ArgoCD 3.x does not health-gate `Application` resources by
default.

The [openfga-seed Job](./charts/openfga/seed-job.yaml) (wave 1) depends on that: it
waits for Lakekeeper (wave 2), so whoever adds such a health check has to change
the Job first, or every first upgrade to the key stops there.

That stays deliberate, even though gating would be the direct cure for a
whole-stack release rolling every component at once. Turning it on (a Lua
`resource.customizations.health.argoproj.io_Application` check) collides with
three things in this tree, checked against the v3.4 sync engine:

- a **Degraded** resource does not let the wave proceed — it *fails* the root
  sync (`getOperationPhase`/the running-task loop in gitops-engine's
  `sync_context.go`), so one degraded component would hold back every later
  wave on every release until it healed;
- under the unbounded retries above, a child whose own sync keeps failing stays
  in phase `Running` indefinitely, so a gate on "its operation finished" never
  opens either;
- a fresh box has no later-wave apps yet, so any early-wave pod that only goes
  Ready once something in a later wave exists deadlocks the root sync on first
  boot — not provable without provisioning a box.

What is done instead is to bound the *work* rather than order it: the box's
ArgoCD runs with concurrency caps sized for a two-core box
([argocd/templates/helmchartconfig.yaml](./charts/argocd/templates/helmchartconfig.yaml)),
so a big release queues inside ArgoCD rather than rendering and applying
everything in parallel.

A release also moves the pin that every child Application tracks, so without
help ArgoCD renders all of them again even when one changed (50 renders per
release on a box in December 2026, about 30 s of repo-server time). The
`argocd.argoproj.io/manifest-generate-paths` annotation names the directory an
app is built from, and ArgoCD skips the render when nothing under it changed.
This works for a pinned commit, not only for webhooks: when `targetRevision`
moves, the controller asks the repo-server (`UpdateRevisionForPaths`) for the
files changed between the last compared and the new commit, and if none is under
the path it moves the cached manifests to the new commit, so the render that
follows is a cache hit. The cache key of a git source leaves out
`targetRevision` but keeps the rest of the source, so a change to the
Application itself (its Helm parameters) still renders, as does every app when
the cluster's API versions change (a k3s upgrade, a CRD added or removed); a
hard refresh, a Redis restart or an expired cache entry (24 h) also fall back
to a render. Every annotated app is a chart, a kustomization or a plain
directory that reads nothing outside its own directory and takes no
`valueFiles`. **A chart that starts using files outside its own
directory must list those paths too**, or a change there will not reach the
box until something under its own path changes. **Moving a file out of an
annotated directory is not seen as a change there** (git reports a rename only
under its new path), so the old app keeps serving the moved resource: in that
release, also change a file in the old directory or hard-refresh that app. **Do not put it on an app that
also has an external Helm chart as a source** (cert-manager, duckflight,
lakekeeper, observability, betterstack-collector). ArgoCD 3.4 then tries to
resolve the chart version as a git revision, and a release that changes that
version fails with "failed to compare revisions … unable to resolve git
revision". box-root has none either: it passes `targetRevision` to its own
chart as a parameter, so its source changes on every release and it renders
anyway. To see it work, the repo-server logs `manifest cache miss: …Path:charts/<app>…`
once or twice per app it renders; after a release that changes one chart, only
that chart, `charts/root`, the multi-source apps and any app whose parameters
from charts/root changed should appear.

Version pins and their sources are recorded in
[charts/root/values.yaml](./charts/root/values.yaml) (chart versions) and the component
values files (image tags). **Pin everything; no `:latest`.** Images from
outside FairTier are pinned by tag *and* digest (`image:tag@sha256:…`, the
multi-arch index's digest from `docker buildx imagetools inspect`), so a
re-pushed tag cannot change what a box runs; a bump changes both. Not yet:
Argo CD's images (its chart derives a label from the tag, and it is the
bootstrap's own install), Traefik (k3s owns it; it moves with `k3sVersion`), the
Better Stack collector (off), and `ghcr.io/fairtier/*`, which are tagged by
this project's own release workflows.

### Namespaces

A deliberate minimal set: the whole FairTier stack lives in
**`fairtier-system`** — the box is single-tenant, and this lets every
workload reference the cloud-init-written Secrets directly (`existingSecret`
never crosses namespaces). `argocd` (cloud-init), `cert-manager`, and
`observability` are separate. With `dbtRun.mode: pod`, **`fairtier-transform`**
holds the dbt run pods and nothing else ([dbt run pods](#dbt-run-pods)).

<a id="egress-policy"></a>
### Egress policy

Pods don't need link-local addresses, so `fairtier-system` can't reach
`169.254.0.0/16` and `fe80::/10`
([egress-policy.yaml](./charts/root/templates/egress-policy.yaml)). Everything
else is open: DNS, services, the API server, the node and the public internet on
every port. Not for a pod labelled `fairtier.com/egress: own`, which brings a
narrower policy of its own (since policies add up, this one would undo it): the
dlt worker ([What the worker pod reaches](#worker-egress)). k3s enforces it with its built-in NetworkPolicy controller, so
`--disable-network-policy` would switch it off. Not covered: other namespaces,
`hostNetwork` pods, the host, and the first moment of a new pod, before k3s has
added its rules. For the metadata address the rule [at the node](#metadata-block)
covers the first moment and every namespace; this policy is the second layer.

The policy names what is allowed. If you narrow it, test DNS, the API server and
the public hostnames from a pod first: with a wrong one the whole stack is cut
off, the deploy agent included, and a rollback from the control plane won't
arrive. Argo CD runs in its own namespace and keeps working.

To roll back:

1. Normal case: pin the previous commit, or publish `blockLinkLocalEgress: false`.
   Argo CD removes the policy.
2. Stack cut off: on the machine, put the previous commit into `box-root`, in
   `spec.source.targetRevision` and in the parameter of the same name. Argo CD
   then removes the policy. On a managed machine also move the channel back, or the
   deploy agent returns to the newer commit as soon as it can reach out again.

Deleting the policy by hand helps only until Argo CD restores it.

<a id="metadata-block"></a>
#### The metadata address, at the node

A NetworkPolicy is no guarantee for a pod's first packets. k3s's controller
(kube-router) sends a pod's traffic to that pod's rules by its IP address, and it
adds them only after the pod has an address and has been seen to start: until then
the packets fall through to flannel's rule, which accepts everything from the pod
network. Measured on k3s v1.36.4+k3s1 in a container with a stand-in metadata
server, a pod whose very first act is to connect (busybox `nc`, bash `/dev/tcp`)
got through in 12 of 12 pods started one at a time, 16 of 16 started together,
and 9 of 12 run pods in
`fairtier-transform` under the run pods' own policies; half a second later, never.
A Python program is slow enough to start that it mostly misses the window.

So [metadata-block/](./charts/metadata-block/) drops **forwarded TCP and UDP to the
metadata addresses** at the node, on every port but 53: an iptables chain
`FAIRTIER-MD-<n>` in the `mangle` table (and in `ip6tables` for an IPv6 address),
jumped to from `FORWARD`. On a node, `FORWARD` carries what pods send; the node's
own traffic and `hostNetwork` pods' go through `OUTPUT`. So it needs no pod CIDR,
doesn't depend on when or whether a NetworkPolicy is applied, and covers every
namespace; `mangle` comes before `filter`, where the NetworkPolicy rules and their
`ACCEPT` are. Port 53 stays open because on some clouds (GCP, Oracle) the node's
resolver is the metadata address and CoreDNS, a pod, forwards to it; a metadata
service's HTTP isn't on 53. Values in
[metadata-block/values.yaml](./charts/metadata-block/values.yaml):

| Value | Default | |
|---|---|---|
| `destinations` | `169.254.0.0/16`, `100.100.100.200/32`, `fd00:ec2::254/128` | link-local holds every cloud's `169.254.169.254` (Hetzner among them); Alibaba's and AWS's IPv6 address. The chart refuses anything outside these three: a wider range would cut every pod off, Argo CD included, and then nothing could be fixed from git |
| `mode` | `enforce` | `remove` takes the rules, the unit and the script off every node |

How the rule gets there and stays:

- A DaemonSet in `kube-system`, privileged, with the node's network and PID
  namespace, writes `/usr/local/sbin/fairtier-pod-metadata-block`, its
  configuration `/etc/fairtier/pod-metadata-block.conf` and the systemd unit
  `fairtier-pod-metadata-block.service`, enables the unit, and then runs the
  script every 10 seconds (`intervalSeconds`) in the node's mount namespace with
  the node's own iptables (or k3s's bundled one). Whatever flushes the rules (a
  firewall reload, `k3s-killall.sh`) is undone within that. Ready once the rules
  are in place.
- At boot the unit runs the script **before `k3s.service`** (and after
  `nftables.service`, `netfilter-persistent`, `ufw` and `firewalld`, which load
  whole rulesets), so the rules are there before k3s starts any pod. It is
  `PartOf=nftables.service`, so `systemctl restart nftables` runs it again. Tested in a
  systemd container: the unit came up enabled, and after a restart a stand-in
  `k3s.service` found the rules in place when it started.
- A changed configuration fills a new chain before the old one goes, so there is
  no moment without one.

What it doesn't cover:

- **The node itself and `hostNetwork` pods** keep reaching the address (their
  traffic goes through `OUTPUT`, not `FORWARD`): cloud-init needs it. Measured: a
  `hostNetwork` pod reaches the stand-in, a pod in any namespace doesn't.
- **An address the node holds itself** (e.g. a node-local DNS cache on a
  link-local address): that traffic is delivered to the node, not forwarded. The
  NetworkPolicy above still refuses it for `fairtier-system`.
- **A brand-new machine before its first sync.** k3s's own pods (CoreDNS, Traefik,
  local-path) and Argo CD start before the tree is there. Argo CD doesn't wait
  for a child Application's health, so wave -1 orders the Application, not
  its pods. Nobody's code runs on a new machine before a member adds a pipeline
  or a transformation, and from then on every reboot has the unit.
- **A node without systemd** has no unit; after a reboot pods are kept off only once
  the DaemonSet runs, and it logs a warning saying so. A node whose `/usr` can't
  be written (Flatcar, Talos) gets no script: the DaemonSet's pod fails and says so.
- **After a whole ruleset is flushed** other than by an nftables restart
  (`systemctl reload nftables`, `nft -f` of a file starting with `flush ruleset`,
  a firewalld reload), for up to
  `intervalSeconds` pods reach the address with neither layer: the flush takes
  the NetworkPolicy rules too.
- **Everything else the node forwards is covered too**: on a self-hosted machine
  that also runs Docker, LXD or VMs, or routes for others, those lose the metadata
  service as well (but DNS on 53). On a node with IPv6 off in the kernel only the
  IPv4 rules are put in place.
- **A rule placed before the jump** that accepts in `mangle FORWARD` would skip it
  (nothing on a box adds one); the script checks that the jump is there, not
  where.

A connection to a dropped address hangs until the client gives up, where the
NetworkPolicy refused it at once: `mangle` can only drop (`REJECT` exists only in
`filter`, behind the NetworkPolicy's `ACCEPT`). Nothing in the tree is configured
to ask the address; a client that does (an SDK's credential chain without static
credentials, say) now waits for its own timeout instead of failing at once.

Check it from the worker (pod mode), N new pods one after another, each connecting
to `169.254.169.254:80` first; the answer is the pod's exit code, nothing else:

```bash
kubectl -n fairtier-system exec dlt-worker-0 -c dlt-worker -- python -m dlt_worker.probes metadata-address --pods 24
```

`RESULT: not reachable` (exit 0) with the rule. Without it the result depends on
timing: on local k3s 9 of 12 pods got through (`RESULT: REACHABLE: k of N`, exit 1).
`no answer` is what the node's drop looks like, `refused` the NetworkPolicy's; on a
machine with no metadata service `no answer` proves nothing. From dlt-worker 0.39.0;
the run namespace's quota leaves the probe the slot meant for a terminating run
pod, so run it when no transformation is due. On the node: `iptables -t mangle -S | grep FAIRTIER-MD` and
`systemctl status fairtier-pod-metadata-block`.

Rolling back: commit `metadataBlock: remove` in [root/values.yaml](./charts/root/values.yaml)
and release it; that takes everything off the nodes of every machine that pins it.
A later `off` removes the Application. It is fleet-wide on purpose, like
`blockLinkLocalEgress`: `box-root` doesn't carry it as a per-machine parameter. `off` alone, or pinning a commit from before
this chart, deletes the DaemonSet but leaves the rules and the unit on the node.
By hand, as root on the node:

```bash
systemctl disable --now fairtier-pod-metadata-block
fairtier-pod-metadata-block remove
rm /etc/systemd/system/fairtier-pod-metadata-block.service /usr/local/sbin/fairtier-pod-metadata-block
rm -r /etc/fairtier && systemctl daemon-reload
```

<a id="worker-egress"></a>
#### What the worker pod reaches

The worker runs what a pipeline's author wrote: SQL in the `duckdb` source, a
REST source's requests, a connection string. It does so next to the worker's
secrets, so its pod gets its own egress
([worker-egress.yaml](./charts/dlt/templates/worker-egress.yaml)), for every
container in it (the worker, the dbt container, the git sidecars). Policies that
add up:

| Policy | Allows |
|---|---|
| `dlt-worker-egress-cluster` | CoreDNS; Lakekeeper 8181; workspace-api 8081; Gitea 3000; Postgres 5432 (with `workspaceDb.enabled`); Traefik 8000/8443 and servicelb 80/443, which is where the box's own hostnames (the token URL on `auth.…`) land from a pod; the dbt run pod 8090 (pod mode) |
| `dlt-worker-egress-api-server` | TCP 6443 anywhere: the worker starts the run Jobs, and `kubernetes.default` is rewritten to the node's address, private or public, before the rule is checked. Without a token the API server answers nothing |
| `dlt-worker-egress-public` | public addresses (the same exceptions as the run pod's), every TCP port but 22, 2379-2380 and 10249-10260: a source can listen on any port, but the node's own address is public and those are its SSH, etcd and kubelet ports; and UDP 1434, SQL Server Browser for a named instance |
| `dlt-worker-egress-extra` | `workerEgress.extra`, raw egress rules: the lake's storage when it is not public, a source on a private network or a left-out port (SFTP, git over SSH) |

**The lake's own storage must be public or in `extra`.** The worker writes the
tables to `AWS_ENDPOINT_URL` (Secret `fairtier-storage`). R2 and S3 on the internet
are public addresses; MinIO in the cluster or S3 on a private network is not, and
every load fails with a connection error until `workerEgress.extra` allows it.

So no Casdoor, Argo CD, OpenFGA, DuckFlight or Rill directly, no kubelet, no
metadata address, no other namespace. Not closed: a `hostNetwork` listener on the
node on some other port (the Better Stack collector when it is on, anything the
host itself runs) is reachable through the node's public address; and the
workspace database is reachable to a pipeline's code, as the
[worker's own role](#worker-database-role): the run tables, nothing else.
Measured on k3s v1.36.4 with the node on a
public address: the matrix above holds for the worker, and a pod without the
label still reaches everything (including the node's 10250); without the
Traefik rules the box's own hostname on 443 is refused. What stays open is the
public internet, so a pipeline can still send what it reads anywhere; and the
first moment of a new pod, before k3s has added its rules (for the metadata
address, the rule [at the node](#metadata-block) holds then too).

`workerEgress.enabled: false` drops the policies and the label, and the pod is
back under the namespace's. Rolling back is pinning the previous commit. If the
worker can't reach something it needs, runs fail with a connection error
while everything else on the box keeps working, the deploy agent included.

<a id="worker-database-role"></a>
#### The worker's database role

The worker records runs in the box's Postgres, and a pipeline's code runs in
the same pod, so whatever the worker's credential may do, a pipeline may too.
It connects as `dlt_worker` (`workspaceDb.user` in
[dlt/values.yaml](./charts/dlt/values.yaml)), not as the superuser:

| Database | Table | Privileges | Why |
|---|---|---|---|
| `workspace_api` | `pipeline_runs`, `transformation_runs` | `SELECT`, `INSERT`, `UPDATE` | the run upserts, the stale-run sweep, the startup claim (`UPDATE ... RETURNING`) |
| `workspace_api` | `workflow_runs`, `workflow_step_runs` | `SELECT` | the startup check for orphaned workflow runs |

Plus `CONNECT` on it and `USAGE` on `public`. Only the local plane
(`workspacePlaneLocal: true`, the only working setting) is covered; the chart
refuses to render the role with the standalone `workspace` store, which keeps
the superuser. No `DELETE`, no
`TRUNCATE`, no other table (`pipelines`, the source credentials, the access
tokens), no DDL, no other database's tables, no superuser functions. A foreign
key is checked as the table's owner, so the reference to `pipelines` needs no
grant. Not closed: like any role, it can still connect to the box's other
databases except `gitea` and `workspace_api`
([below](#service-database-roles)), because Postgres grants `CONNECT`, `TEMP`
and `EXECUTE` on ordinary functions to `PUBLIC` by default: it can see their
catalogs and make temporary tables there, but it has no privilege on their
tables.

Who makes it ([dlt/templates/worker-db.yaml](./charts/dlt/templates/worker-db.yaml)):
a Sync hook in the dlt app, before the StatefulSet, creates Secret
`dlt-worker-db` with a random password if absent (generated on the machine,
never in git), creates the role if absent, sets the password only when signing
in with it fails, and grants the tables above when `workspace_api` exists.
The tables of `workspace_api` are created by workspace-api, a later
app, so its own PostSync hook
([worker-db-grants-job.yaml](./charts/workspace-api/templates/worker-db-grants-job.yaml))
runs the same grants after it has migrated; a table that doesn't exist yet is
skipped. Everything is idempotent and re-runs on every sync.

Switching a box over loses no write: the hook finishes before the StatefulSet
rolls, so the new pod starts with a role that already has its grants. Rolling
back is `workspaceDb.user: postgres` (or pinning an earlier commit): the
worker uses the superuser again; the role and its Secret stay and are reused
on the way forward. A table the worker starts using needs a line in the
`grants.sql` there in the same change as the worker release that uses it;
until then its writes fail with `permission denied` in the worker's log,
and run history is what goes missing, not the runs.

Only a dlt sync re-makes the role and its grants. The role lives in
PostgreSQL's globals, which the nightly dump doesn't hold, but a restore
([RESTORE.md](./RESTORE.md)) runs on a new machine whose first sync has
already made it; RESTORE.md step 3 grants again after the load, for a backup
taken before the role existed. Anything else that empties
PostgreSQL in place, or a deleted Secret `dlt-worker-db`, needs a sync of the
dlt app and then a restart of the worker (it reads the password when it
starts).

<a id="service-database-roles"></a>
#### The services' database roles

Casdoor, OpenFGA, Lakekeeper, Gitea and workspace-api connect to the box's
Postgres as roles of their own, not as the superuser. Each owns its database
and every object in it, and nothing else:

| Role | Owns | Secret | Made by | Lever |
|---|---|---|---|---|
| `casdoor` | database `casdoor` | `casdoor-db` | [casdoor/templates/db-role.yaml](./charts/casdoor/templates/db-role.yaml) | `database.user` in [casdoor/values.yaml](./charts/casdoor/values.yaml) |
| `openfga` | database `openfga` | `openfga-db` | [openfga/db-role.yaml](./charts/openfga/db-role.yaml) | none: the app is kustomize, and a commit from before the role no longer runs ([why](#superuser-password)) |
| `lakekeeper` | database `lakekeeper` | `lakekeeper-db` | [lakekeeper/db-role](./charts/lakekeeper/db-role/templates/db-role.yaml), a third source of the `lakekeeper` app | `externalDatabase` in [lakekeeper/values.yaml](./charts/lakekeeper/values.yaml) |
| `gitea` | database `gitea` | `gitea-db` | [gitea/templates/db-role.yaml](./charts/gitea/templates/db-role.yaml) | `database.user` in [gitea/values.yaml](./charts/gitea/values.yaml) |
| `workspace_api` | database `workspace_api` | `workspace-api-db` | [workspace-api/templates/db-role.yaml](./charts/workspace-api/templates/db-role.yaml) | `postgres.user` in [workspace-api/values.yaml](./charts/workspace-api/values.yaml) |

Owning the schema is all each needs: each makes and migrates its own tables
(Casdoor's xorm sync at startup, `openfga migrate` and Lakekeeper's migration
Job as Sync hooks, `gitea migrate` in gitea-init, the API binary before it
serves). Lakekeeper's migrations create five extensions (`uuid-ossp`,
`pgcrypto`, `pg_trgm`, `btree_gin`, `btree_gist`); all are trusted ones, which
the owner of a database may create, so a new machine needs the superuser for
none of it. On an upgraded machine they stay the superuser's, which changes
nothing. Casdoor's record guard (below the contract table) installs its
triggers as `casdoor` too. All five are plain login roles: no `SUPERUSER`,
`CREATEDB`, `CREATEROLE`, `REPLICATION` or `BYPASSRLS`. `CONNECT` and `TEMP`
on their databases are revoked from `PUBLIC`, so no other role can connect to
them; the worker's role keeps its explicit `CONNECT` on `workspace_api`
([above](#worker-database-role)), and the superuser needs none.

How each gets its password: Gitea, the API and Lakekeeper read the Secret's
`password` as such; OpenFGA as `OPENFGA_DATASTORE_PASSWORD` next to a URI
without credentials; Casdoor, which takes one DSN, as `CASDOOR_DB_PASSWORD`,
which Kubernetes puts into `dataSourceName` (the password is 40 letters and
digits, so it needs no quoting there).

Who makes them: a Sync hook in each app, before the workload that connects,
does what the worker's hook does. It creates the Secret with a random
password if absent (generated on the machine, never in git), creates the role
if absent and makes it a plain login role whatever it was, sets the password
only when signing in with it fails, and then, in the role's own database,
runs `owner.sql` from the app's `*-db-role` ConfigMap. That hands the
database, and every schema, table, view, sequence, type and function in it
that the superuser owns, to the role. Indexes and the sequences that belong
to a table move with the table; extension objects stay. On a converged
database it finds nothing to do. Everything re-runs on every sync. The
database itself is still made by the postgres app (ensure-databases); on a
new machine the hook retries until it exists.

**Upgrading a machine in place** loses nothing and needs no step by hand.
The hook runs while the service still connects as the superuser, which
may use a table whoever owns it, so it keeps working while ownership moves;
each `ALTER ... OWNER` is its own statement, with a 5 s `lock_timeout`, so a
running query waits at most for one table. Then the workloads start as the new
roles: gitea-init and Gitea, the API, Casdoor (then its record guard, wave 1),
OpenFGA's migration and Deployment, and Lakekeeper's migration Job and catalog,
which follow the hook in their own apps' waves. Measured on a copy of a box's database (Gitea 1.27.3
with its 116 tables, workspace-api's 22): 6 to 7 s per hook, pod start
included, Gitea answering throughout the ownership move. Casdoor, OpenFGA and
Lakekeeper were tested the same way on a copy of a box's state, with their
pinned images (Casdoor 4.29.0, OpenFGA v1.23.0, Lakekeeper v0.12.4): about
1.5 s per hook, after which each migrated, started, served sign-ins and writes
(Casdoor's record guard masking them) as its role, and a new machine where the
roles exist before any table did the same. What the workspace sees is what any
release that changes these does: each restarts once. Two hook pods of 32Mi request,
one after the other, are the memory it costs. The superuser's grants to the
worker's role on `workspace_api` survive the owner change: Postgres rewrites
them as the new owner's.

**Rolling back** is the lever in the table: the app connects as the
superuser again, with the password in Secret `postgres-credentials`
([made on the box](#superuser-password)), which still reads, writes and
migrates every table whoever owns it. In the Gitea, API and Casdoor charts the
hook is then not rendered; Lakekeeper's keeps running, which is harmless for
the same reason. OpenFGA has no lever. Pinning a commit from before the roles
is no way back: those read the superuser DSNs cloud-init once wrote, which
the postgres app deletes. The
role and its Secret stay and are reused on the way forward; a table a
migration made as the superuser in the meantime is handed over by the next
sync with the role.

**The superuser in a role's database.** Each role owns its schema `public`
and may create functions, operators, triggers and checks there. Two ways
that turns the role into the superuser, and the rule against each:

- A superuser session with the default `search_path` picks up one of the
  role's functions or operators for an unqualified call. So every superuser
  session in these databases pins `search_path = pg_catalog, pg_temp`:
  `owner.sql` and the worker's `grants.sql` set it first, and the hooks set
  it for all their sessions (`PGOPTIONS`), the postgres app's
  ensure-databases hook too (it reindexes in `lakekeeper`; `REINDEX` runs
  index expressions as the table's owner, in a restricted context).
- Anything that runs the role's code (a write to its tables, which fires
  its triggers and checks, an `ALTER TABLE` that rewrites one, a load) runs
  it with the session's rights. A superuser session that switched to the
  role with `SET ROLE` or `-c role=` is no boundary: `session_user` stays
  the superuser, so that code can `SET ROLE postgres` back (tested). So such
  work signs in as the role itself, with its own password: Casdoor's record
  guard (`ALTER TABLE record ... USING`) does, and so do
  [RESTORE.md](./RESTORE.md) steps 3 to 5 (the restore pod gets the five
  passwords).

What still runs as the superuser in these databases runs none of the role's
code: it reads the catalog or changes owners and grants (`owner.sql`,
`grants.sql`), reindexes (restricted, as above), or dumps (the nightly
`pg_dump` reads with `COPY TO`, which fires no trigger). Anything new has to fit one of the two.

Still the superuser: the hooks that make roles and databases, the nightly
backup (it dumps every database, a customer's own ones included),
[RESTORE.md](./RESTORE.md) (it creates the databases; the loads sign in as
their owners), the postgres exporter (over localhost, in the Postgres pod, where
Postgres trusts it without the password), and the standalone `workspace`
database (charts/workspace-db), which a box on the local plane doesn't use.
No service that runs all the time signs in as the superuser.

The roles live in PostgreSQL's globals, which the nightly dump doesn't hold,
but a restore runs on a new machine whose first sync made them.
[RESTORE.md](./RESTORE.md) step 3 makes each restored database owned by the
role and loads the dump signed in as that role, without the dump's `OWNER TO` lines, so
a backup from before the roles existed loads the same way, and runs
`owner.sql` afterwards as a check.
Anything else that empties PostgreSQL in place, or a deleted Secret, needs a
sync of the app and a restart of its workload (each reads the password when
it starts; a sync that changes nothing else doesn't restart it).

<a id="superuser-password"></a>
**The superuser's password is made on the box.** A Sync hook of the postgres
app ([superuser-job.yaml](./charts/postgres/superuser-job.yaml), script in
[superuser-configmap.yaml](./charts/postgres/superuser-configmap.yaml)) makes
Secret `postgres-credentials` when it is absent, before the StatefulSet that
initialises Postgres with it, and keeps the password nowhere else: not in
cloud-init, the machine's `user_data` or the platform's Terraform state. On a
machine created before cloud-init stopped writing that Secret, the hook finds
it and keeps it. The platform's cloud-init depends on this hook: a commit
without it can't start Postgres on a machine created since, so no channel may
point at one. When the Secret is missing but the data volume
`data-postgresql-0` exists, the hook stops instead, because that Postgres was
initialised with a password a new one wouldn't match. Put the Secret back, or
make one with a new 40-character password first and then set that password
over the local socket, which needs none (step 3 below, from a shell in
`postgresql-0`; the pod can't restart without the Secret). The same hook deletes the three
superuser DSNs cloud-init wrote on machines created before this
(`casdoor-conf`, `openfga-postgres`, `lakekeeper-postgres`): every service
has its own role, and the rollback levers that remain (Casdoor's, Gitea's,
workspace-api's, Lakekeeper's, the worker's) read `postgres-credentials`. A
commit from before the service roles (workspace-gitops#109) no longer runs on
a machine that has synced this.

<a id="superuser-rotation"></a>
**Rotating the superuser's password.** A machine whose `postgres-credentials`
came from cloud-init (created before cloud-init stopped writing it, above)
has the password in the machine's `user_data`
(kept by the cloud provider for the machine's life) and in older versions
of the platform's Terraform state (the current one drops it), and Gitea's `app.ini` held it until Gitea had a role of its
own, so the nightly `gitea_config` archives of up to 90 days before that carry
it too. None of those can be taken back; a new password makes them worthless.
Do it once on each such machine whose services all run on their own roles (the
five above and the [worker's](#worker-database-role)), as `root` on the
machine; a machine whose Secret the hook made needs none. Paste the whole block: it runs in
a shell of its own and stops at the first thing that is not right.

```bash
bash -euo pipefail <<'ROTATE'
kf() { kubectl -n fairtier-system "$@"; }
# 0. The machine has synced the postgres app's superuser hook, which deletes the
#    old DSN Secrets this no longer updates.
! kf get secret casdoor-conf >/dev/null 2>&1 || { echo "STOP: casdoor-conf exists: sync the postgres app first"; exit 1; }
m=/var/lib/rancher/k3s/server/manifests/fairtier-bootstrap.yaml
# 1. k3s re-applies cloud-init's manifest, with the old password, at every start
#    until charts/bootstrap-retire has retired it; a reboot would undo the rotation.
[ ! -e "$m" ] || [ -e "$m.skip" ] || { echo "STOP: $m is not retired yet"; exit 1; }
# 2. Nothing that runs all the time may still sign in as the superuser over the
#    network (Postgres trusts localhost, so the exporter needs no password). A
#    hook or backup Job that happens to run shows here too: wait and run again.
c=$(kf exec postgresql-0 -c postgresql -- psql -U postgres -tAc "SELECT application_name || ' ' || client_addr
  FROM pg_stat_activity WHERE usename = 'postgres' AND backend_type = 'client backend'
  AND client_addr IS NOT NULL AND client_addr NOT IN ('127.0.0.1', '::1')")
[ -z "$c" ] || { echo "STOP: still signed in as the superuser: $c"; exit 1; }
# 3. The new password, made here and never printed or passed as an argument. It
#    reaches the server as SQL text, which Postgres logs only if the statement
#    fails (the box ships its logs off the machine), as the role hooks' does.
pw=$(dd if=/dev/urandom bs=1024 count=1 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 40)
[ ${#pw} -eq 40 ]
printf '%s\n' "$pw" | kf exec -i postgresql-0 -c postgresql -- sh -c 'read -r pw; export pw
  printf "%s\n" "\\getenv pw pw" "ALTER ROLE postgres PASSWORD :'"'"'pw'"'"';" | psql -X -q -U postgres -v ON_ERROR_STOP=1 -f -'
# 4. The Secret that holds it, which the hooks and the backup read (the three
#    DSNs cloud-init also wrote are deleted by the postgres app's hook, above).
#    The value has no quote or backslash, so printf, a shell builtin, writes the JSON.
put() { v=$(cat); printf '{"stringData":{"%s":"%s"}}' "$2" "$v" | kf patch secret "$1" --type merge --patch-file /dev/stdin; }
printf '%s' "$pw" | put postgres-credentials postgres-password
# 5. Check: a backup signs in over the network with the Secret and dumps everything.
kf delete job backup-after-rotation --ignore-not-found
kf create job --from=cronjob/box-backup backup-after-rotation
kf wait --for=condition=complete job/backup-after-rotation --timeout=900s
kf delete job backup-after-rotation
echo rotated
ROTATE
```

It must end with `rotated`. If it stops anywhere, run it again from the top:
step 3 signs in over the local socket, which needs no password, so a run that
stopped after the `ALTER ROLE` makes a new password and writes it to the Secret.
Until then the hooks and the backup can't sign in. The password the cloud
provider and old Terraform state versions still hold is the old one, so they
no longer open the box's
Postgres; nothing central signs in with it. A later restore needs nothing: the
new machine has its own.

<a id="worker-gitea-user"></a>
#### The worker's Gitea user

The repos in the box's Gitea belong to its site admin, `fairtier-admin`. The
worker's pod runs pipeline code, so the three tokens it holds don't belong to
the admin but to `fairtier-dlt-worker` (`gitBot.username` in
[dlt/values.yaml](./charts/dlt/values.yaml)): a local user, restricted, so it
sees only the repos it is a collaborator on, and never a site admin.

| Secret | Token | Scope | Used by | Bot's access |
|---|---|---|---|---|
| `dlt-git` | `dlt-sidecar` | `write:repository` | the state sidecar: pull and push | write on `dlt` |
| `transformations-git` | `transformations-worker` | `read:repository` | the worker's clone of the dbt project | read on `transformations` |
| `pipelines-git` | `pipelines-worker` | `read:repository` | `pipelines-restore`, `pipelines-sync` | read on `pipelines` |

A token's scope covers every repo its user may see, so each of the three may
read all three repos, and only the first may write, and only `dlt`. None of
them reaches `rill`, the admin API or a repo added later. Before, they were
the admin's: read (or write, for `dlt-git`) on every repo, the pipeline
definitions and the dbt project included.

Who makes it: the [dlt seed Job](./charts/dlt/templates/seed-job.yaml). It
creates the user if absent, with a random password kept nowhere (the admin
mints its tokens; nobody signs in as it), and stops if a user of that name
signs in through Casdoor, which would be someone's account. It makes it
restricted and not an admin again if someone changed that, and sets its
three collaborations on every sync. For each Secret, it keeps a token that
belongs to the bot and that Gitea accepts. It mints a new one when there is
no Secret, when the Secret holds someone else's token, or when Gitea answers
401, 403 or 404 for it (after a restore), or answers as if it were the
admin's (Gitea ignores the user name a token comes with, so the check reads
`permissions.admin` in the answer); any other answer fails the Job rather
than swap a token the worker uses. The repo-access CronJob
([gitea/templates/repo-access-cronjob.yaml](./charts/gitea/templates/repo-access-cronjob.yaml))
only touches users who sign in through Casdoor, so it leaves the bot alone.

**Upgrading a machine in place:** the seed moves the three Secrets to the
bot's tokens before the StatefulSet is applied, and the StatefulSet's
`fairtier.com/gitea-user` annotation is new, so the worker restarts onto them
in the same sync (a run in progress gets its 300 s grace period). The admin's
three tokens keep working until then. The PostSync hook
[gitea-admin-tokens-job.yaml](./charts/dlt/templates/gitea-admin-tokens-job.yaml)
revokes them once the app is Healthy, and only for a Secret that already
holds the bot's token. A dlt app that never turns Healthy keeps them until it
does. What is left shows in Gitea's own database:

```bash
kubectl -n fairtier-system exec postgresql-0 -c postgresql -- psql -U postgres -d gitea -c \
  "SELECT u.name, t.name, t.scope FROM access_token t JOIN \"user\" u ON u.id = t.uid ORDER BY 1, 2"
```

After the move it lists `fairtier-dlt-worker` with the three tokens. Once
the Rill sidecars and workspace-api have moved too
([below](#service-gitea-users)), `fairtier-rill` has `rill-sidecar` and `rill-viewer`,
`fairtier-workspace-api` has `platform-editor`, and `fairtier-admin` has none.

**Rolling back** (an earlier commit): the earlier seed keeps whatever token
a Secret holds, so the worker stays on the bot's tokens, which keep working.
Nothing needs the admin's back. When the seed has to replace a bot token
(Gitea refuses it after a restore or with its database emptied in place, or
its Secret was deleted), it deletes the worker's pod so that it starts with
the new one.

<a id="service-gitea-users"></a>
#### The Rill sidecars' and workspace-api's Gitea users

The other two Gitea tokens on the box follow the worker's
([above](#worker-gitea-user)): each belongs to a restricted local user of its
own, a collaborator on exactly the repos its consumer uses, never a site admin.

| User | Secret | Token | Scope | Used by | Access | Made by |
|---|---|---|---|---|---|---|
| `fairtier-rill` (`gitUser.username` in [rill/values.yaml](./charts/rill/values.yaml)) | `rill-git` | `rill-sidecar` | `write:repository` | the editor's snapshot sidecar: pull and push | write on `rill` | [rill seed](./charts/rill/templates/seed-job.yaml), step 3b |
| `fairtier-rill` | `rill-viewer-git` | `rill-viewer` | `read:repository` | the viewer's snapshot sidecar: pull only | (same user) | same |
| `fairtier-workspace-api` (`gitUser` in [workspace-api/values.yaml](./charts/workspace-api/values.yaml)) | `platform-git` | `platform-editor` | `write:repository` | workspace-api (`BOX_GIT_TOKEN`): the Console's repo editor, the pipeline definitions it renders, push mirrors, push webhooks | admin on `rill`, `transformations`, `pipelines` | [gitea-user-job.yaml](./charts/workspace-api/templates/gitea-user-job.yaml) |

workspace-api reads and writes files through Gitea's contents, trees and
commits API on `rill` and `transformations` (the editor) and `pipelines` (the
definitions it renders), and sets, lists, deletes and syncs push mirrors on
the same three. It also keeps a push webhook on each (workspace-api 0.101.0,
its README § "The audit trail"): Gitea delivers every push to
`giteaWebhookURL`, signed with a secret the API generates and keeps only in
its own database, and the API records which Gitea account pushed each commit
it adopts. Gitea delivers to in-cluster hosts only when its
`[security] ALLOWED_HOST_LIST` names them (`webhookAllowedHosts` in
[gitea/values.yaml](./charts/gitea/values.yaml)). Gitea serves push mirrors to repo admins only (a write
collaborator gets 403), so the user is an admin collaborator. That lets it
change those three repos' settings, collaborators, webhooks and deploy keys,
but not delete or transfer them, and it sees neither `dlt` nor any other
repo. Before, both Rill sidecars and the API held the site admin's
`write:repository` tokens: write on every repo, a repo added later included.
A repo the API starts to use needs a line in `gitUser.repos` in the same
change, or its calls fail with 404. The viewer is pull-only, so its token
can only read.

How a Job tells whose token a Secret holds differs from the worker's: Gitea
ignores the user name a token comes with, and `fairtier-workspace-api` is an
admin of its repos, so `permissions.admin` in an answer can't tell it from
the site admin. Both Jobs instead ask Gitea for the user's own tokens, as the
admin, and keep the Secret's token when one of the right name ends in the
same eight characters (`token_last_eight`). Otherwise they mint a new one: no
Secret yet, the admin's token the Secret held before, or one Gitea no longer
has (after a restore, or a Gitea database emptied in place). The rest is the
worker's pattern: create the user if absent with a random password kept
nowhere, stop if a user of that name signs in through Casdoor, make it
restricted and not an admin again if someone changed that, set its
collaborations on every sync, and refuse a user name that is the Gitea
admin's or another service's. The repos are made by the rill and dlt seeds,
whose apps Argo CD creates before workspace-api's but without waiting for
their health; a repo that isn't there yet fails the Job, which retries.
Renaming a user (`gitUser.username`) makes a new one and moves the tokens;
the old user, its collaborations and its tokens stay valid until it is
deleted by hand in Gitea.

workspace-api's two Gitea hooks run as accounts of their own
([gitea-user-rbac.yaml](./charts/workspace-api/templates/gitea-user-rbac.yaml)),
the only ones in the app that may read `gitea-secrets` (the Gitea admin's
login) and `platform-git`: `workspace-api-gitea` for the user Job, which also
writes `platform-git` and restarts the API, and
`workspace-api-gitea-admin-tokens` for the PostSync revoke, which only reads
those two. The seed's `workspace-api-seed` reads neither, and the database
role Job ([above](#service-database-roles)) has an account of its own. Likewise
the worker's database role Job runs as `dlt-worker-db`
([worker-db-rbac.yaml](./charts/dlt/templates/worker-db-rbac.yaml)), which
reads only its own Secret, not as `dlt-seed`, which holds the Gitea admin's
login and the worker's Gitea tokens, and the dlt and rill revoke hooks run as
read-only accounts of their own ([who runs as which](#hook-service-accounts)).

**Upgrading a machine in place:** each Job moves its Secret to the user's
token before the workload is applied, and the pod templates'
`fairtier.com/gitea-user` annotation is new (and the viewer reads the new
`rill-viewer-git`), so `rill`, `rill-viewer` and `workspace-api` restart onto
them in the same sync. The admin's old tokens keep
working until then; a PostSync hook in each app
([rill](./charts/rill/templates/gitea-admin-tokens-job.yaml),
[workspace-api](./charts/workspace-api/templates/gitea-admin-tokens-job.yaml))
revokes the admin's `rill-sidecar` and `platform-editor` once the app is
Healthy, and only when the Secrets already hold the user's tokens. When a Job
has to replace a user token the workload already holds (Gitea refused it, or
its Secret was deleted), it deletes the pod that reads it (`rill-0` or
`rill-viewer-0`) or restarts the `workspace-api` Deployment, right after that
Secret changes, so a later failure in the Job and its retry can't leave a
pod on the dead token. Check with the query in
[the worker's section](#worker-gitea-user). A restore carries both users'
tokens over like the worker's ([RESTORE.md](./RESTORE.md) step 4); a backup
from before the users existed gets them back from a sync of `rill` and then
`workspace-api`, after which the PostSync hooks revoke the admin's old tokens
the backup brought back.

**Rolling back** (an earlier commit): the earlier rill seed keeps whatever
token `rill-git` and `platform-git` hold, so the sidecars (both on `rill-git`
again) and the API stay on the users' tokens, which keep working; nothing
needs the admin's back. `rill-viewer-git` and its Gitea token `rill-viewer`
stay valid and unused; the next upgrade picks them up again. The
users and their collaborations stay. An earlier seed that finds `platform-git`
deleted mints the admin's token again, as it did before.

<a id="who-may-call-openfga"></a>
#### Who may call OpenFGA

Only Lakekeeper: the catalog and its migration Job, on the gRPC port
([network-policy.yaml](./charts/openfga/network-policy.yaml)). The kubelet's
probes still work, because a NetworkPolicy lets the node through. Permissions are
read and changed through Lakekeeper's API, never in OpenFGA directly.

The policy finds Lakekeeper by the labels its chart sets from the release name,
so a renamed release has to be renamed here too. If Lakekeeper is refused, the
catalog restarts in a loop with `OpenFGA client error` in its log, and whatever
uses tables stops with it. Casdoor doesn't use OpenFGA, so sign-in and the deploy
agent don't depend on this policy and a rollback arrives.

Every call also needs a key. The [openfga-seed Job](./charts/openfga/seed-job.yaml)
generates it on the machine into Secret `openfga-auth`, and only Lakekeeper and
OpenFGA read it. OpenFGA's health endpoint is exempt.

To roll back, pin the previous commit. Argo CD removes the policy and OpenFGA
stops asking for the key; the Secret stays for the next upgrade. Deleted by hand,
the policy comes back with the next sync. As with the egress policy, the first
moment of a new pod isn't covered by it; the key is.

**First upgrade to the key.** The catalog goes first: an OpenFGA without a key
ignores the one it is sent. The seed Job waits for that, then OpenFGA changes. If
the catalog can't start, OpenFGA stays as it was and the Job keeps waiting, which
holds the `openfga` app at that commit. It finishes by itself once the catalog
runs with the key. After a rollback in that state `openfga` shows `OutOfSync`
until the next release; the workspace works.

**New key:** delete Secret `openfga-auth`, sync `openfga`, then restart the
`openfga` and `lakekeeper` Deployments. The catalog fails between the two
restarts. Don't delete the Secret without restarting both: whichever restarts
first would no longer match the other.

**Replacing the OpenFGA pod.** Lakekeeper reconnects the moment its connection
closes and has no connect timeout. If that attempt reaches a pod that is already
gone, the catalog hangs until the kernel gives up, up to 136 s in a test. So the
old pod keeps serving for 15 s (`preStop`) until the next one has taken over.

<a id="ingress-policies"></a>
#### Who may connect to what

OpenFGA is not the only pod with an ingress NetworkPolicy. Each of these names
its callers; anything else is refused at once. The kubelet's probes come from
the node and are let through (k3s's policy controller admits the node's own
addresses), and so are `kubectl port-forward` and `kubectl exec`, which enter
the pod rather than connect to it. A `kubectl run` debug pod is refused: to
look at one of these ports by hand, port-forward to it.

| Pod | Port | Admitted | Policy |
|---|---|---|---|
| `dlt-worker` | all | nobody: its sidecars' only caller is the worker over localhost | [worker-ingress.yaml](./charts/dlt/templates/worker-ingress.yaml), `workerIngress.enabled` |
| `rill` (editor) | 9009 runtime API | `rill-oauth2-proxy`, `rill-deploy-shim`, `workspace-api` (dashboard status check) | [network-policy.yaml](./charts/rill/templates/network-policy.yaml), `networkPolicy.enabled` |
| `rill` (editor) | 8484 snapshot sidecar | `workspace-api` (Console Save), `rill-deploy-shim` (Deploy button), Traefik (the `rill-snapshot.customer-*` route) | same |
| `rill-deploy-shim` | 9009 | `rill-oauth2-proxy` only: the shim passes requests to Rill without checking sign-in | same |
| `rill-viewer` | 9009 | `rill-viewer-oauth2-proxy`; nothing on its sidecar's 8484 | same |
| `workspace-api` | 8080 public mux | everyone: it is published at `api.customer-*` and authenticates itself | [network-policy.yaml](./charts/workspace-api/templates/network-policy.yaml), `networkPolicy.enabled` |
| `workspace-api` | 8081 internal mux | the `dlt-worker` pod (`FAIRTIER_API_URL`), `box-secrets` (a local `FetchBoxSecrets` this binary no longer serves: 404), the `iceberg-maintenance` job (its run report, `WORKSPACE_API_URL`) | same |
| `alloy` (ns `observability`) | 4317 OTLP | DuckFlight's exporter; nothing on 12345, which only its reloader and self-scrape use, over localhost | [network-policy.yaml](./charts/observability/config/templates/network-policy.yaml), `networkPolicy.enabled` |

A new caller of one of these ports has to be added to its policy in the same
change, or its connections are refused. To roll one back, set its lever to
false or pin the previous commit; Argo CD removes the policy.

### Resource requests: sizing rule

**A request on a box is a QoS decision, not a capacity plan.** The box is one
small node (3.7Gi / 2 vCPU on the cx-class boxes measured here), so a request
is a standing claim on headroom nothing else can use — while the thing it actually buys is the
container's `oom_score_adj`. No request at all means BestEffort, which the
kubelet stamps `1000`: the kernel's *first* pick under node-wide memory
pressure.

That default bit us. Until 2026-08-01 the box's largest memory consumer
(`argocd-application-controller`, ~221Mi measured) and its **ingress**
(Traefik) both requested nothing and ran BestEffort, while apps using a tenth
of their reservation — openfga 26Mi of 256Mi, casdoor 27Mi of 256Mi, rill
58Mi of 320Mi, duckflight 127Mi of 512Mi — sat protected in Burstable. So
under pressure the kernel reliably killed GitOps and the ingress and spared
the idle workloads, which is how "OOM cascade freezes GitOps sync" happens.
Restart counters told the story: 112 on argocd-repo-server, 110 on
argocd-server.

Three rules keep this from regressing:

1. **Size requests from measured usage over time**, not round numbers and not
   a single sample. Round numbers are how 256Mi ends up reserved for a 26Mi
   process. The one direction this cuts both ways: a request *below* measured
   usage is not a saving either (Alloy was at 195Mi against a 128Mi request —
   an eviction candidate that would take the box's telemetry with it).

   Use the **central** Prometheus, not `kubectl top`. The box ships
   `container_memory_working_set_bytes` (it is on the Alloy keep-list), so
   there is a seven-day history per container:

   ```promql
   quantile_over_time(0.95, container_memory_working_set_bytes{fleet="box",customer="<slug>",container!=""}[7d])
   max_over_time(container_memory_working_set_bytes{fleet="box",customer="<slug>",container!=""}[7d])
   ```

   `kubectl top` returns whatever the container happens to hold at that
   second, and on a box most containers are idle most of the time. Every
   request on this box was originally set from one such sample, and the
   2026-08-13 re-derivation ([below](#the-2026-08-13-re-derivation)) found
   them wrong in *both* directions — repo-server reserved 64Mi against a
   112Mi p95, duckflight reserved 128Mi against an 80Mi weekly maximum.
   Do not read the cgroup's `memory.peak` either: it counts reclaimable page
   cache, so it overstates a quiet container by 3-4× (rill-0 showed a 290Mi
   peak against a 79Mi p95 working set).
2. **Keep changes net-neutral or better.** Total requests must leave room for
   the nightly `iceberg-maintenance` CronJob (256Mi / 100m) *plus* the other
   Jobs, or table maintenance silently stops scheduling — a failure that
   surfaces as slow queries weeks later, not as an error. Before the
   rebalance there was 601Mi/190m spare, i.e. less than one CronJob on CPU;
   after it, 1001Mi/405m.
3. **Fit *allocatable*, not capacity.** Since 2026-08-10 the kubelet reserves
   memory for k3s and the OS and evicts before the node thrashes
   ([node memory floor](#node-memory-floor)), so a 3.7Gi box offers ~2.8Gi to
   pods, not 3.7Gi. Requests above that don't fail loudly — pods stay
   Running and only the *next* restart lands in `Pending`. Check with
   `kubectl describe node` (Allocatable vs the Allocated-resources total),
   not with `free`.

<a id="the-2026-08-13-re-derivation"></a>
#### The 2026-08-13 re-derivation, and the wall it hit

Every request above was re-derived from seven days of working set. The
headline was supposed to be "trim the over-reservers and free ~330Mi". That
premise was wrong, and the measurement is the finding.

There is no 330Mi of fat. Total harvestable slack — every container whose
request exceeded its *weekly maximum* — is **98Mi**:

| container | was | 7d p95 | 7d max | now |
|---|---|---|---|---|
| duckflight | 128Mi | 80Mi | 80Mi | 96Mi |
| alloy `config-reloader` | 50Mi (chart default) | 12Mi | 18Mi | 24Mi |
| argocd `redis` | 32Mi | 9Mi | 10Mi | 16Mi |
| rill `snapshot` ×2 | 32Mi | 16 / 19Mi | 18 / 20Mi | 24Mi |
| `postgres-exporter` | 32Mi | 16Mi | 20Mi | 24Mi |

Meanwhile five containers sit *below* their own request — the eviction-
candidate condition — and correcting all five costs **192Mi**, more than the
slack pays for. Two were funded here, chosen by blast radius:

| container | was | 7d p95 | 7d max | now |
|---|---|---|---|---|
| `postgresql` | 192Mi | 222Mi | 235Mi | **240Mi** |
| argocd `repo-server` | 64Mi | 112Mi | 175Mi | **128Mi** |

Three could not be, and are the standing debt: argocd
`application-controller` (256Mi vs 272Mi p95, +32Mi wanted), `alloy` (192Mi vs
202Mi, +32Mi), rill-viewer `rill` (96Mi vs 100Mi, +16Mi) — and the big one,
`iceberg-maintenance` at 256Mi against a **447Mi p95** across three nightlies,
which wants +256Mi.

Net effect of this pass: −98Mi trimmed, +112Mi paid, so requests move
2414Mi → **2428Mi** (85% of the 2852Mi allocatable), and 2684Mi (94%) while
the nightly runs. That leaves **168Mi** spare during the nightly against
**336Mi** of remaining honest demand.

So the box is ~170Mi short of being able to tell the truth in every request,
and no further trimming closes it — the slack is spent. The two real options
are to grow the node, or to shed a component; the largest discretionary claim
is the read-only `rill-viewer` StatefulSet at 144Mi of request (`rill` 96 +
`snapshot` 24 + `oauth2-proxy` 24) plus its own 1Gi limit. Both are decisions,
not fixes, and neither is taken here.

<a id="node-memory-floor"></a>
#### The node memory floor

k3s ships the kubelet with **no memory eviction signal** — its `evictionHard`
is `{imagefs.available: 5%, nodefs.available: 5%}`, disk only, replacing the
upstream `memory.available<100Mi` default — and reserves nothing for itself
or the OS. Read together with the rule above: allocatable equalled capacity,
so requests could promise memory k3s (1.3Gi of a 3.7Gi box, unbounded in
`system.slice`) was already using, and when the box ran out the kubelet
evicted *nothing*. It went to reclaim thrash instead, which is what killed
CoreDNS on 2026-08-10 — by liveness-probe timeout under CPU starvation
(exit 0), not by the OOM killer, so neither a priority class nor a memory
limit would have saved it.

The floor lives in `/etc/rancher/k3s/config.yaml`, written by
cloud-init on new boxes and applied out of band on existing ones
([migration](#legacy-box-migration-node-memory-floor)): `system-reserved`
128Mi, `kube-reserved` 640Mi, `eviction-hard` at `memory.available<200Mi`
(with k3s's disk thresholds restated, because that flag *replaces* the map
rather than merging into it). `kube-reserved` is deliberately below k3s's
measured footprint: it is a floor for the control plane, not an accounting of
it.

Limits follow the opposite logic and mostly stayed put: they bound a
runaway's blast radius and cost nothing while unused. The exception is
anything on the critical path for surviving pressure — ArgoCD and Traefik are
deliberately **requests-only**, because a limit there converts node pressure
into a memcg kill of the component that has to survive it.

Where they live: [argocd](./charts/argocd/templates/helmchartconfig.yaml) (a
`HelmChartConfig`, so the frozen cloud-init copy of the `HelmChart` cannot
revert them — [cloud-init drift](#cloud-init-drift)),
[traefik](./charts/traefik/) (also a `HelmChartConfig`,
since k3s owns that release), and each app's own `values.yaml` /
`deployment.yaml`. Note [lakekeeper](./charts/lakekeeper/values.yaml): its block
must sit under `catalog:`, because that chart nests the catalog Deployment's
settings there and silently ignores a top-level `resources:` — it sat
top-level from the first commit, so the file claimed 256Mi while the
container ran with none.

#### Every container with no memory limit, and why (2026-08-13)

"No limit" reads the same in a manifest whether it was chosen or forgotten,
and this list was carried for two days as *"14 containers carry no memory
limit — deliberate for ArgoCD/Traefik, unreviewed for the rest, and the two
currently look identical"*. Reviewing it: the count is **12**, and after this
pass exactly one needed changing. Kept here so the next audit starts from the
reasons rather than the count.

| container(s) | reason it has no limit |
|---|---|
| `argocd` × 5 (application-controller, repo-server, server, applicationset, redis) | **Deliberate.** A limit on the component that must survive node pressure converts a node-wide kill into a memcg kill — the same outage with a different label. Also the one set that *cannot* have `system-node-critical` (the Priority admission plugin restricts it to `kube-system`, and ArgoCD is in `argocd`), so requests are its only lever. |
| `traefik` | **Deliberate**, same argument — it is the ingress. Since 2026-08-12 it also carries `system-node-critical`, so it sits at `oom_score_adj` -997 and the limit question is close to moot. |
| `svclb-traefik` × 2, `local-path-provisioner` | **Not ours, and not at risk.** Built by k3s controllers with empty `resources` and no ownerRefs. Both run `system-node-critical` ⇒ -997, i.e. the two best-protected containers on the box. Tracked for weeks as unfixable gaps; they were never gaps. |
| `metrics-server` | k3s packaged, also `system-node-critical` ⇒ -997. Bounding it needs the `.skip` + owned-copy route, for a container that is last in line anyway. |
| `system-upgrade-controller` | **Deliberate** (2026-08-12, chart 0.2.0). Requests-only on purpose: its 82MB peak lands mid-k3s-upgrade, and a memcg kill *there* is worse than 82MB briefly unbounded. |
| `alloy` config-reloader | **Was the only genuine oversight. Bounded 2026-08-13** at 64Mi (3.5× its 18Mi weekly max). The ArgoCD/Traefik argument does not transfer: killing the config reloader costs nothing — Alloy keeps running on the config it already loaded and the sidecar restarts — so here a limit is pure upside. |

The general shape: **"unbounded" is only a defect when a memcg kill would be
cheaper than the node-wide kill it prevents.** For everything on the
survive-the-pressure path it is the opposite, and for a node-critical pod it
barely matters either way.

On the total: measured at the end of this pass the box is at **9578Mi of
limits against 2852Mi allocatable — 335%**, not the 347% carried in earlier
notes. The figure moves with whatever is scheduled at the time (the nightly
maintenance Job alone is 1Gi), so quote it with a date or not at all.

Either way it is not itself alarming: limits bound blast radius, cost nothing
unused, and the node cannot hand out more than it has. It does mean the box
relies on nothing reaching its limit at once — and what bounds *that* is the
request total ([the re-derivation](#the-2026-08-13-re-derivation)), not the
limit total.

## Hostnames & TLS

Scheme: `<service>.customer-<slug>.<baseDomain>` (matches the shared
substrate, so `ActualConfig` URLs are shape-identical). DNS is a wildcard A
record `*.customer-<slug>.<baseDomain>` → VM IPv4, managed by Terraform
(Phase 2).

- `auth.customer-<slug>.<baseDomain>` → Casdoor (Ingress, class `traefik`)
- `lakekeeper.customer-<slug>.<baseDomain>` → Lakekeeper `:8181` (Ingress)
- `duckflight.customer-<slug>.<baseDomain>` → DuckFlight `:31337`
  (Traefik `IngressRoute`, `scheme: h2c` — gRPC behind TLS termination)
- `git.customer-<slug>.<baseDomain>` → Gitea `:3000` (Ingress; HTTPS-only,
  SSH disabled — git over HTTPS with tokens)
- `rill.customer-<slug>.<baseDomain>` → oauth2-proxy `:4180` → Rill `:9009`
  (Ingress; Rill's local mode has no auth of its own, so the Ingress backend
  is always the oauth2-proxy — Casdoor OIDC, the Traefik-world replacement
  for the shared path's Envoy SecurityPolicy). Both proxies' cookies carry
  the `__Host-` prefix (`__Host-_rill_oauth2`, `__Host-_rill_view_oauth2`), so
  no other host under the same site can set or overwrite them. And because
  every workspace's hostnames are one site to a browser, a session cookie
  alone does not show that a request came from Rill's own page: Traefik
  answers 403 to any request but GET/HEAD/OPTIONS to `rill.` or `dashboards.`
  whose `Sec-Fetch-Site` is `cross-site`/`same-site`, or whose `Origin` is
  another one, and the same to a request of any method to oauth2-proxy's own
  `/oauth2/*` except `/oauth2/start` and `/oauth2/callback`, the two legs of
  the Casdoor round trip: `/oauth2/sign_out` ends the session on a GET, and
  oauth2-proxy answers it before anything behind it could look
  ([ingressroute-cross-site.yaml](./charts/rill/templates/ingressroute-cross-site.yaml),
  `crossSiteGuard.enabled`). Behind it, on the editor, rill-deploy-shim
  (0.0.9+) refuses the rest of what another origin's page can send: any GET
  that is not a top-level page navigation (images, frames, fetches,
  EventSource, WebSocket handshakes), and a navigation to one of Rill's API
  routes, some of which change state on a GET, or to its Rill Cloud deploy
  pages, which act on load (its README, "Cross-origin requests"). The viewer
  gets the same check from the same image in guard-only mode (`DEPLOY=off`),
  a loopback sidecar of its oauth2-proxy (`deployShim.viewerGuard`): a
  `--preview` Rill serves the editor's routes, the AI agent's GET included.
  Both proxies set
  `--cookie-samesite=lax`: unset, Firefox and Safari send the cookie on
  cross-site requests too; Strict would make a sign-in started by a link on
  another site fail at the callback (the CSRF cookie inherits it). Interim,
  until the workspaces get a registrable domain of their own
- `dashboards.customer-<slug>.<baseDomain>` → viewer oauth2-proxy `:4180` →
  its guard sidecar `127.0.0.1:9010` → Rill viewer `:9009` (Ingress; the read-only `rill start --preview`
  instance — same Casdoor `rill` client, second redirect URI registered by
  the seed Job)
- `console.customer-<slug>.<baseDomain>` → workspace Console `:3000`
  (Ingress; static SPA + `/config.json`, no auth of its own — the login it
  starts is the box Casdoor's)
- `api.customer-<slug>.<baseDomain>` → workspace API `:8080` (Ingress;
  the box's own product API — Connect over HTTP/1.1, box Casdoor JWT. Its
  internal `:8081` mux, which serves the worker poll and its source
  credentials, is **deliberately not published**)
- `rill-snapshot.customer-<slug>.<baseDomain>` → editor snapshot sidecar
  `:8484` (Traefik `IngressRoute`, `scheme: h2c`; bearer-gated by the
  sidecar's `AUTH_TOKEN` — minted by the seed Job and presented by the
  box's own workspace-api when the Console Save button triggers an
  on-demand publish; central held a deposited copy until split Phase 3E)

TLS: cert-manager, **HTTP-01 via Traefik**, ClusterIssuer
[`letsencrypt-prod`](./charts/cert-manager/issuers/templates/clusterissuer-letsencrypt-prod.yaml),
one certificate per hostname (ingress-shim annotation for the two Ingresses,
an explicit `Certificate` for the IngressRoute). Deliberately **no wildcard
DNS-01** — a wildcard would need a DNS-provider API token on every box, and
the point of HTTP-01 here is that no such token exists to leak.

Every HTTPS response carries `Strict-Transport-Security: max-age=31536000`,
`X-Content-Type-Options: nosniff` and `X-Frame-Options: SAMEORIGIN`, from one
Traefik `Middleware` on the `websecure` entrypoint
([security-headers.yaml](./charts/traefik/templates/security-headers.yaml)),
so no Ingress or IngressRoute can leave them out; plain HTTP is redirected
before routing, as before. Traefik sets them over whatever the app sent. No
`Content-Security-Policy`: one policy for Console, Casdoor, Gitea, Rill and the
APIs would have to be proven against each, and a wrong one breaks sign-in.
HSTS is per hostname (no `includeSubDomains`, no preload), so turning it off
means a year in which browsers that saw it still refuse `http://`. If the
`Middleware` is missing while Traefik refers to it, every route on 443 fails;
the traefik Application does not prune, so a rollback leaves it in place.

## cloud-init secret/config contract (`fairtier-system`)

No secret is ever committed to git. The manifests reference these by fixed
name; cloud-init must create them **before** the root app syncs. The set is
deliberately minimal — **only credentials the platform must know centrally**
(worker automation / Console display):

> **This table is closed to new entries.** Everything here is bootstrap
> identity — needed before anything on the box can run, therefore before
> anything can fetch. A credential that does not meet that bar goes through
> [box-secrets/](./charts/box-secrets/) instead, because a value delivered here is
> frozen for the life of the machine: `user_data` is create-only on hcloud, so
> the provisioning Terraform pins it with `ignore_changes` to stop a template
> edit destroying a customer's box.

| Object                                                                                                                                                                   | Keys                                                                                                                                                                                                                                                 | Consumed by                                                                                    |
|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------|
| Secret `lakekeeper-secrets`                                                                                                                                              | `encryption-key`                                                                                                                                                                                                                                     | [lakekeeper/values.yaml](./charts/lakekeeper/values.yaml)                                             |
| Secret `lakekeeper-oidc`                                                                                                                                                 | `client-id`, `client-secret` — **the** centrally-known Casdoor client: the worker authenticates to Lakekeeper with it, the Console shows it to the customer, and the [dbt grant job](#dbts-access-to-the-catalog) uses it when that is on                                                                                          | [casdoor seed Job](./charts/casdoor/templates/seed-job.yaml) (seeds the matching Casdoor application) |
| ConfigMap `box-config`                                                                                                                                                   | `slug`, `baseDomain` (informational — the authoritative injection is the root-app parameters)                                                                                                                                                        | humans / future agent                                                                          |
| ConfigMap `fairtier-customer`                                                                                                                                            | `customerSlug`, `customerName`, `customerDomain`, `baseDomain` (informational, non-secret)                                                                                                                                                           | humans / future agent                                                                          |
| Secret `fairtier-storage`                                                                                                                                                | `s3*` (bucket-scoped, **consumed on the box** — see [R2 credentials](#r2-credentials) below), `cloudflareAccountId`, `cloudflareApiToken` (**no on-box consumer**)                                                                                    | dlt-worker, iceberg-maintenance, backup                                                        |
| Secret `alloy-ingest-auth` (**ns `observability`** — the one contract object outside `fairtier-system`: Alloy runs there and Secrets can't be mounted across namespaces) | `username` (= slug), `password` — fleet telemetry ingest credential (sent as basic auth); the matching API-key entry is aggregated centrally on every worker apply | [observability/values.yaml](./charts/observability/values.yaml) (mounted at `/etc/alloy-ingest`)      |

Key names mirror the frozen shared-cluster path, so the worker-side
lifecycle code keeps one mental model.

**Contract amendment, 2026-07-17:** `alloy-ingest-auth` was added for the
Phase-5 fleet telemetry. It passes the "centrally needed" test (the central
gateway must know the same credential), so it belongs in the Terraform seed
rather than an on-box seed Job — but since cloud-init never re-runs, boxes
provisioned before the amendment must receive it once by hand
([Legacy-box migration](#legacy-box-migration-alloy-ingest-auth)).

Everything else in `fairtier-system` is **generated on the box** by seed
Jobs and never passes through Terraform:

- [postgres superuser](./charts/postgres/superuser-job.yaml) —
  `postgres-credentials`, the box superuser's password
  ([above](#superuser-password))
- [casdoor seed](./charts/casdoor/templates/seed-job.yaml) — `casdoor-init-data`,
  `casdoor-admin-credentials`, `casdoor-builtin-admin` (the password of
  Casdoor's own `built-in/admin` account: created before Casdoor first starts
  and handed to it as `initAdminPassword`, so 4.x never waits for a visitor to
  set one, and used to rotate 3.x's well-known `123` default), `web-oidc`,
  `duckflight-iceberg-secrets`, `duckflight-readonly-iceberg-secrets`,
  `rill-iceberg-secrets`, `dlt-oidc`,
  `mcp-introspection-oidc`, `iceberg-maintenance-oidc`, `box-secrets-oidc`,
  `federation-deposit-oidc`, `box-release-oidc`, `fairtier-relay-oidc`,
  `lakekeeper-audiences`, `fairtier-central-oidc` (the federation client it
  deposits)
- [openfga seed](./charts/openfga/seed-job.yaml) — `openfga-auth` (the key
  Lakekeeper presents to OpenFGA)
- [gitea seed](./charts/gitea/templates/seed-job.yaml) — `gitea-secrets`
- [rill seed](./charts/rill/templates/seed-job.yaml) — `rill-oidc`, `rill-git`
  and `rill-viewer-git` (tokens of the snapshot sidecars' own Gitea user,
  `fairtier-rill`),
  `rill-snapshot-auth`
- [workspace-api gitea-user](./charts/workspace-api/templates/gitea-user-job.yaml) —
  `platform-git` (a token of the API's own Gitea user,
  `fairtier-workspace-api`)
- [dlt seed](./charts/dlt/templates/seed-job.yaml) — `dlt-git`, `dlt-age` (the box
  age identity for pipeline credential files — neither half leaves the box
  since split Phase 3E retired the public-key deposit), `pipelines-git`,
  `transformations-git`
- [workspace-api seed](./charts/workspace-api/templates/seed-job.yaml) —
  `workspace-api-crypto` (the box-only at-rest key; **no central copy
  exists**), `console-oidc`
- [duckflight auth](./charts/duckflight/auth/templates/configmap.yaml) —
  `duckflight-auth-secrets` (`auth-tokens`, the static token workspace-api
  uses, and the Basic login `basic-username`, `basic-password`, `auth-users`).
  On a machine created since cloud-init stopped writing it (2026-12-27) the
  hook alone makes it, and no copy exists anywhere else: the platform keeps
  none. A machine created before has a cloud-init copy, with values the platform
  knew on provisioning day; the hook adopts them unchanged and `authRotation`
  replaces them. The platform's cloud-init depends on this hook: a commit
  without it can't start DuckFlight or workspace-api on a machine created
  since. [Rotating](#rotating-duckflights-logins)
- [duckflight agent-token](./charts/duckflight/agent-token/templates/job.yaml) —
  `duckflight-agent-token`, only while `mcpEnabled` is true: the credential of
  agent SQL on the read-only engine. ArgoCD renders the Secret empty and
  the Job fills it once, so the Job's role covers that one Secret. Turning
  `mcpEnabled` off deletes it

Boxes
provisioned before this scheme got some of those from cloud-init; the seeds
adopt them (extract → materialize per-app Secrets), so old and new boxes
converge to the identical state.

<a id="casdoor-service-accounts"></a>
**Who in the casdoor app may touch its Secrets.** The seed's Role reads and patches
every Secret it makes, `casdoor-init-data` (every application's client secret
and the organization admin's password) and the admin credentials included, so
it is the seed's alone. The other two workloads of the app run as accounts of
their own, each with exactly the names it uses
([render checks](./charts/casdoor/tests/render.sh) pin the rules):

| Account | Runs | May |
|---|---|---|
| `casdoor-seed` ([seed-rbac.yaml](./charts/casdoor/templates/seed-rbac.yaml)) | the seed Job (Sync hook) | `get`/`patch` its Secrets by name, `create` Secrets, restart `casdoor`, `lakekeeper`, `workspace-api`, `duckflight`, `dlt-worker` |
| `casdoor-audience-sync` ([audience-sync-rbac.yaml](./charts/casdoor/templates/audience-sync-rbac.yaml)) | the audience-sync CronJob, every 5 min | `get` `web-oidc`; `get`/`patch` `lakekeeper-audiences`; restart `lakekeeper`. No `create`: the seed makes `lakekeeper-audiences` (step 4) and the CronJob skips a tick while it is absent |
| `casdoor-db-role` ([db-role-rbac.yaml](./charts/casdoor/templates/db-role-rbac.yaml)) | the [database role](#service-database-roles) Job (Sync hook) | `get` `casdoor-db`; `create` Secrets, once, for `casdoor-db` on a new machine. Kubernetes can't scope `create` to a name; the account reads no other Secret |

All three accounts and their Roles are wave -2, before the hooks (wave -1)
and the CronJob (wave 0), so an upgraded machine has them before anything
runs as them. Casdoor and its record guard run as `default`, which this
app binds to nothing.

<a id="hook-service-accounts"></a>
**The other apps' hooks follow the same rule:** a Job whose needs are
narrower than its app's seed runs as an account of its own, with only the
names it uses, rather than borrowing the seed's. Each database role Job reads
its one password Secret and may `create` Secrets, which Kubernetes can't scope
to a name, for that Secret on a new machine; it reads nothing else, so what it
could create it could not read back. Each PostSync revoke of the Gitea admin's
old tokens only reads.

| Account | Runs | May | Instead of |
|---|---|---|---|
| `gitea-db-role` ([db-role-rbac.yaml](./charts/gitea/templates/db-role-rbac.yaml)) | gitea's database role Job | `get` `gitea-db`; `create` Secrets | `gitea-seed`, which reads `gitea-secrets` (the Gitea admin's login) |
| `workspace-api-db-role` ([db-role-rbac.yaml](./charts/workspace-api/templates/db-role-rbac.yaml)) | workspace-api's database role Job | `get` `workspace-api-db`; `create` Secrets | `workspace-api-seed`, which reads `workspace-api-crypto` (the at-rest key), `workspace-api-oauth-state` and `console-oidc` |
| `openfga-db-role` ([db-role-rbac.yaml](./charts/openfga/db-role-rbac.yaml)) | OpenFGA's database role Job | `get` `openfga-db`; `create` Secrets | `openfga-seed`, which reads `openfga-auth` (the key every OpenFGA call carries) |
| `lakekeeper-db-role`, `dlt-worker-db` | the Lakekeeper and worker database role Jobs | `get` their own Secret; `create` Secrets | (always their own) |
| `dlt-gitea-admin-tokens` ([gitea-admin-tokens-rbac.yaml](./charts/dlt/templates/gitea-admin-tokens-rbac.yaml)) | dlt's PostSync revoke | `get` `gitea-secrets`, `dlt-git`, `transformations-git`, `pipelines-git` | `dlt-seed`, which also patches those, creates Secrets and deletes `dlt-worker-0` |
| `rill-gitea-admin-tokens` ([gitea-admin-tokens-rbac.yaml](./charts/rill/templates/gitea-admin-tokens-rbac.yaml)) | rill's PostSync revoke | `get` `gitea-secrets`, `rill-git`, `rill-viewer-git` | `rill-seed`, which also reads `rill-oidc` and `rill-snapshot-auth`, patches, creates Secrets and deletes the Rill pods |

Each seed's Role then lost the name only the database role Job read
(`gitea-db`, `workspace-api-db`, `openfga-db`); the revoke hooks used nothing
of their seeds' that the seeds don't use themselves, so those Roles are
unchanged. The render checks in each app's `tests/render.sh` pin every Role's
rules, its binding, the account every pod spec runs as, who may `create`
Secrets, and that every account is wave -2. All are wave -2 like the seeds',
before the hooks of wave -1 and the PostSync ones, so an upgraded machine has
an account before its Job is recreated to run as it. Rolling back to an
earlier commit puts the name back into the seed's Role in the same wave -2 as
the earlier Job's account, and prunes the new accounts.

Accounts still shared, on purpose: the initial-sync hook and the CronJob of
box-release, box-secrets, dbt-catalog-access and duckflight-catalog-access
are the same task run twice. Every other hook and CronJob in the fleet charts
already runs as an account of its own (the postgres superuser hook, the
DuckFlight auth and agent-token hooks, bootstrap-retire, box-release's
on-delete hook, casdoor's above) or as `default`, which no app binds to
anything, and gets its Secrets from the kubelet (`secretKeyRef`, volumes),
not the API: `gitea-init`, the repo-access CronJob, OpenFGA's migration, the
postgres ensure-databases hook, the standalone workspace-db migration, the
API's worker grants, the backup and the maintenance CronJob. Of the services,
workspace-api ([its account](./charts/workspace-api/templates/rbac.yaml)) and
the dlt worker (`dlt-worker`, or `dlt-dbt`) have accounts with grants; Gitea,
OpenFGA, Casdoor, the Console, Rill and its proxies, Postgres and the
metadata block run as `default`.

<a id="r2-credentials"></a>
**R2 credentials** (Secret `fairtier-storage`): warehouse creation
(including pushing R2 credentials into Lakekeeper) is done by the
FairTier API's worker over the public Lakekeeper URL, same as on the shared
path. On the box the Secret has three direct consumers — the
[dlt-worker](./charts/dlt/templates/statefulset.yaml), whose dlt filesystem
destination writes Iceberg data files straight to the bucket, the
[iceberg-maintenance CronJob](./charts/iceberg-maintenance/templates/cronjob.yaml)
(direct data-file IO during compaction), and the
[backup CronJob](./charts/backup/templates/cronjob.yaml) (uploads nightly dumps to
`backups/` — the static bucket-scoped credentials are the only ones that
can write outside the warehouse prefix).

<a id="r2-signer"></a>
With `r2SignerEnabled` on, there is a fourth: a
[sidecar in Lakekeeper's pod](./charts/lakekeeper/values-r2-signer.yaml),
`/bin/r2_sts` from the workspace-api image, that signs the catalog's temporary
keys from this pair, on localhost, so a warehouse on R2 needs no Cloudflare API
token ([how it works](https://github.com/fairtier/workspace-api/blob/master/docs/r2-temporary-keys.md)).
Off by default, per box, and only for R2. It is a parameter of the box's own
`box-root`, like `orphanSweepMaxDeletes`:

```bash
kubectl -n argocd patch application box-root --type json -p \
  '[{"op":"add","path":"/spec/source/helm/parameters/-",
     "value":{"name":"r2SignerEnabled","value":"true"}}]'
```

Lakekeeper restarts once; the old pod serves until the new one is ready, and a
signer that cannot start leaves it serving. Nothing else changes until the
warehouse's storage profile has `sts-endpoint: http://127.0.0.1:8085/r2-sts` and
its credential is this same pair. From then on the sidecar must stay. Four
things remove it, and each stops every client that reads through the catalog:
removing the parameter; moving the pin to a commit of this tree from before the
switch, whose `box-root` drops a parameter it does not know; and a reboot before
[bootstrap-retire](#cloud-init-drift) has run, which restores `box-root` to its
provisioning-day copy; and a [restore](./RESTORE.md) onto a new machine, which
starts from that copy too (RESTORE.md says to turn it on again). Move the
warehouse off the signer before any of the first three.
After a change of this Secret, change the warehouse's credential too and restart
Lakekeeper: the sidecar reads the pair when it starts. A new Lakekeeper version is
tested against the signer before it moves
([charts/lakekeeper/tests/r2-signer.sh](./charts/lakekeeper/tests/r2-signer.sh)
fails until it is).

The `cloudflareApiToken` key is different and worth calling out: **nothing on
the box reads it** (repo-wide it appears only in the cloud-init template), and
it carries an **account-scoped** R2 policy on top of the bucket-scoped one,
because R2's
temp-access-credentials endpoint that Lakekeeper's vending calls cannot be
confined to one bucket. Deleting the key here would not remove the exposure on
its own — with `credential_delegation_mode = vended` the same token is stored
inside the box Lakekeeper's warehouse storage profile — so the two move
together, after a decision on whether boxes vend at all.

Databases `casdoor`, `openfga`, `lakekeeper`, `gitea` are converged on
every sync by the idempotent
[postgres/ensure-databases-job.yaml](./charts/postgres/ensure-databases-job.yaml)
(day-2 safe — adding a database reaches existing boxes on their next pin
move). The services have roles of their own
([The worker's database role](#worker-database-role),
[the services'](#service-database-roles)), made on the box by their own charts;
the superuser's password is only for the hooks, the backup and the rollback
levers. The same hook
reindexes the `gist_trgm_ops` GiST indexes in the `lakekeeper` database on
every sync, as PostgreSQL 17.12 asks (`reindex-trgm.sql` in
[postgres/databases-configmap.yaml](./charts/postgres/databases-configmap.yaml)),
so that 17.12 step needs no manual work on a box.

17.12's other REINDEX advice, btree indexes on `bpchar` (btree de-duplication
disabled for it), applies only to columns declared `bpchar` **without**
a length; `char(n)` is not affected. No database on a box has such a column,
checked on 2026-12-18 in the sources at the pinned versions (Casdoor 4.29.0,
Gitea 1.27.3, OpenFGA v1.23.0, Lakekeeper v0.12.4, workspace-api 0.41.0, the
workspace-db migrations) and in the catalog of a running box. Gitea is the
only one with `char` columns, and every one of them has a length
(`character(16)` to `character(128)`), so nothing is reindexed for it. A new
component, or a version that adds a column or index expression of type
`bpchar` without a length, reopens the question (a plain `char` is
`char(1)` and not at risk).

Casdoor keeps an audit record of every request that changes something, request
body included. Triggers in its database mask passwords, client secrets and tokens
before such a record is written, whatever the Casdoor version masks itself, and
records from before the triggers are masked once:
[casdoor/templates/record-guard-configmap.yaml](./charts/casdoor/templates/record-guard-configmap.yaml),
applied on every sync. After restoring the `casdoor` database, sync the `casdoor`
app again: an older dump brings unmasked records back.

## Day-2 changes (what converges, and what is frozen)

A box's cloud-init runs **exactly once** (`user_data` is immutable,
`ignore_changes`), so anything delivered only by cloud-init is fixed at
provision time. **A new feature must never require re-provisioning a box**
— and after the seed-Job rework, nothing feature-shaped is left in
cloud-init.

Since 2026-08-15 that holds for **centrally-minted secrets** too, which were
the last category with no day-2 path: [box-secrets/](./charts/box-secrets/) fetches
them from central on a schedule. If you are about to add a key to the
[cloud-init contract](#cloud-init-secretconfig-contract-fairtier-system),
you almost certainly want that chart instead — the contract is for bootstrap
identity, and a value that lands there can never be corrected or rotated
without replacing the customer's machine.

Worse than fixed, until [bootstrap-retire/](./charts/bootstrap-retire/): what
cloud-init writes into the k3s auto-deploy directory was re-asserted at
every k3s start, so a day-2 change to one of those objects reverted at the
next reboot rather than merely being absent from new boxes. Read
[cloud-init drift](#cloud-init-drift) before assuming any row below survives
a reboot on a box provisioned before 2026-08-11.

The full audit of every create-time-baked aspect:

| Aspect                                                                                     | Day-2 path                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
|--------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| App manifests, config, image/chart pins                                                    | pin-move rollout (GitOps) — the normal path                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| New **databases**                                                                          | [postgres/ensure-databases-job.yaml](./charts/postgres/ensure-databases-job.yaml), converges every sync                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| New **box-local credentials**                                                              | idempotent seed Job: create-Secret-if-absent (+ Casdoor app via management API where needed). Pattern: [gitea/templates/seed-job.yaml](./charts/gitea/templates/seed-job.yaml) + [seed-rbac.yaml](./charts/gitea/templates/seed-rbac.yaml) (negative sync waves: RBAC → seed → consumers)                                                                                                                                                                                                                                                                                   |
| **Casdoor identity seed** (org, applications, admin user, JWT cert)                        | rendered on the box by [casdoor/templates/seed-job.yaml](./charts/casdoor/templates/seed-job.yaml) from [casdoor/values.yaml](./charts/casdoor/values.yaml) `initDataApplications`; `initDataNewOnly = true` makes Casdoor apply it create-if-absent, and the JWT signing key is generated by Casdoor itself (never in Terraform state). Editing the seeded shape = fleet rollout                                                                                                                                                                                           |
| **ArgoCD version**                                                                         | [argocd/](./charts/argocd/) adopts the bootstrap `HelmChart` CR; bump `argocdChartVersion` in [charts/root/values.yaml](./charts/root/values.yaml). Reverted at every k3s start until the box's cloud-init manifest is retired ([bootstrap-retire/](./charts/bootstrap-retire/)) — `version` is the one thing the `HelmChartConfig` cannot outrank                                                                                                                                                                                                                                        |
| **ArgoCD values** (QoS requests, probes, params)                                           | [argocd/templates/helmchartconfig.yaml](./charts/argocd/templates/helmchartconfig.yaml) — merged over the frozen cloud-init `HelmChart`, so this one converges on legacy boxes without waiting for retirement                                                                                                                                                                                                                                                                                                                                                        |
| **Root app spec** (syncPolicy, new fleet-wide parameters)                                  | self-managed [charts/root/templates/root-app.yaml](./charts/root/templates/root-app.yaml)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| **Ring branch** of a box, **repo deploy token**, values of the **contract Secrets**        | edit in-cluster (ops break-glass) — sticks only once [bootstrap-retire/](./charts/bootstrap-retire/) has written the sentinel for that box, otherwise the next reboot restores the provisioning-day value                                                                                                                                                                                                                                                                                                                                                            |
| **k3s version**                                                                            | [system-upgrade/](./charts/system-upgrade/): bump `k3sVersion` in [charts/root/values.yaml](./charts/root/values.yaml) (the cloud-init `var.k3s_version` install pin only matters at first boot — keep the two moving together)                                                                                                                                                                                                                                                                                                                                                    |
| **OVH host firewall / ops IP allowlist**                                                   | 📋 planned: GitOps-managed nftables; the bootstrap ruleset is a safe default-drop. Hetzner uses the mutable `hcloud_firewall` (already day-2)                                                                                                                                                                                                                                                                                                                                                                                                      |
| Credentials the **platform must know centrally** (incl. rotation of existing values)       | **[box-secrets/](./charts/box-secrets/)** — the generic central→box channel, built 2026-08-15. Add the value to the central `box_secrets` output and a mapping entry in [box-secrets/values.yaml](./charts/box-secrets/values.yaml); the reconciler stores it (`publishBoxSecrets`) and the box fetches it with a token of its `box-secrets` application (`BoxCredentialService.FetchBoxSecrets`, [its identity](#box-applications-on-centrals-internal-api)) every 15 min and on every sync. **Never a new cloud-init secret** — the previous amendment (`alloy-ingest-auth`, 2026-07-17) cost a [one-time migration](#legacy-box-migration-alloy-ingest-auth) for the legacy box, which is exactly what this row now avoids. The deposit direction (box→central) still exists but is down to **one** RPC since split Phase 3E: `DepositFederationClient`. The git token, snapshot bearer and age public key are no longer deposited — a box writes its own repos, so central holding a copy bought nothing. Deposit is still the right shape for anything the box mints that *central* genuinely needs |
| **Sign-in addresses** after a `baseDomain` change | converge on the next sync. The seed Jobs of [casdoor](./charts/casdoor/templates/seed-job.yaml) (`web`, `lakekeeper`), [gitea](./charts/gitea/templates/seed-job.yaml), [rill](./charts/rill/templates/seed-job.yaml) and [workspace-api](./charts/workspace-api/templates/seed-job.yaml) **add** the new callback to the live Casdoor application and drop none — the old domain's and any the owner registered stay, so going back works. Gitea's login source holds a single URL, so [gitea-init](./charts/gitea/templates/init-job.yaml) moves it, but only when it still points at this box's own Casdoor (`https://auth.customer-<slug>.…`); one pointed at another identity provider is left alone. The seeds call the **new** auth hostname, so its DNS record has to resolve before the parameter changes |
| **Bootstrap identity**: slug/domain, the create-time revision pin, repo deploy token, cloud-init itself | frozen by design; changing them is ops break-glass over SSH, and now *stays* changed once the manifest is retired (row above). SSH key changes replace the server — the one accepted recreate                                                                                                                                                                                                                                                                                                                                                                                          |

### Casdoor 3.153.0 → 4.29.0

The workspace's own Casdoor moves with the pin like any other image; there is
no separate step on the machine. **Exactly 4.29.0**: from 4.30.0 the image also
contains code under the Casdoor Enterprise License (`ee/`).

**Order.** If the workspace signs people in through another Casdoor (FairTier's,
for a managed workspace), upgrade **that one first**. A 3.153.0 workspace signs
in through a 4.29.0 central Casdoor, and so does a 4.29.0 one; a 4.29.0
workspace in front of a 3.153.0 central one was not tried.

**What the commit changes, and why:**

| | |
|---|---|
| `built-in/admin` on a **new** workspace | 4.x creates it with no password and lets the first visitor of the public sign-in page set one (`/api/init-admin-password`, anonymous, first request wins). The seed now creates Secret `casdoor-builtin-admin` before Casdoor first starts, and the Deployment passes it as `initAdminPassword`, so the account starts with that random password and the welcome page refuses everybody. Same end state as an upgraded workspace: a random password that lives only in the Secret |
| `built-in/admin` on an **upgraded** workspace | unchanged: it already has the rotated password, and `initAdminPassword` is ignored for an existing account. A 3.x workspace that was never rotated is still rotated from `123` by the same sync, before the image changes |
| Applications that only fetch tokens | From 4.x an application's client pair, and every client-credentials token it gets, administers the **users of its own organization** (update-user, set-password, providers); 3.153.0 gave the same pair the whole Casdoor. `duckflight`, `dlt-worker` and `rill-iceberg` now carry the `dcr` tag, which confines both to the token endpoints: new workspaces through `init_data`, existing ones through seed step 7b. Tokens keep their `sub` and `aud`, so Lakekeeper grants and the FairTier API's trust in the workspace are unaffected |
| `web` and `lakekeeper` | stay untagged, so their pairs still administer the organization's users. `web` is the credential the rill, gitea and workspace-api seeds and the audience-sync CronJob create and list applications with; tagging it breaks all four (tried). `lakekeeper` is the one central credential: the FairTier API creates the federation provider and the members' accounts with it. Both secrets are in `casdoor-init-data`, which only Casdoor mounts; the three seed Jobs mount `web-oidc`'s two keys and nothing else, and `lakekeeper-oidc` is also in workspace-api's environment |
| `console` redirect URIs | anchored regular expressions for the callback and the bare origin instead of the callback URL, on both versions. A URL entry also lets any subdomain of its host and any query string through; one list serves sign-in and sign-out, and without the origin sign-out ends on Casdoor's error page. The seed replaces the plain callback of the current domain; entries of an earlier domain stay. Casdoor's CORS allow-list is built from redirect URIs it can read as URLs, so the Console's origin leaves it: the Console fetches only the token endpoint, which Casdoor always allows, and its sign-out posts with `Origin: null`. See the comment in [workspace-api's seed](./charts/workspace-api/templates/seed-job.yaml) |

**What 4.x changes that needs nothing here:** token contents and the signing
key's `kid` are the same (4.x drops the password, salt, hash, second-factor and
`managedAccounts` claims, which nothing reads); every call the seeds, the
FairTier API and workspace-api make stays inside the workspace's organization,
which an application credential may still administer; the visitor's address
behind Traefik is right without `trustedProxies`, because 4.x trusts private
proxy addresses by default; the record guard is already written for 4.29.0.

**A 4.x Casdoor refuses to call a private address** (RFC 1918, loopback,
link-local, CGNAT) from the server side, with no setting to allow it.
Federation to an identity provider on a private network, or a webhook to one,
fails with `only Internet addresses can be requested`. FairTier's central
Casdoor is public, so the managed sign-in is not affected.

**The way back** is the pin of the commit before, with nothing to restore:
3.153.0 starts on a database 4.29.0 has upgraded, and sign-in, service
accounts and federation work again. What stays from the upgrade is harmless on
3.153.0: the `dcr` tags (3.153.0 knows the tag), the regular-expression
redirect URIs (matched the same way) and `initAdminPassword`, which it
ignores. On 3.153.0 a client-credentials token administers the whole Casdoor
again, tagged or not.

**Checks after the pin moved** (log of the `casdoor-seed` Job of the last
sync): `built-in/admin already hardened`, `adding tags ["dcr"]: ok` on the
first sync and `tags in place` after, no `WARNING:` other than a failed
federation deposit. Then a sign-in to the Console, Rill and Gitea, and a
service account's token at Lakekeeper.

Tried on k3s 1.36.4 in Docker with Argo CD and the real charts (2026-12-12):
a new workspace straight on 4.29.0, an upgrade of a 3.153.0 workspace with a
password user, a service account and a federated member, and the way back to
3.153.0 on that database. Sign-in through the browser for the Console
(federated, with sign-out), Rill, the dashboards viewer and Gitea; service
account tokens at Lakekeeper; DuckFlight attaching the catalog with its tagged
client. Not covered: Let's Encrypt, a real machine's network, real data, and
runs of the dlt-worker and iceberg-maintenance.

## OAuth sign-in to /mcp

claude.ai's connectors (claude.ai, Claude Desktop, mobile) take no pasted
token: the person adds the workspace's `/mcp` URL, signs in, consents, and
claude.ai receives a token for `/mcp`. **Nothing to enter besides the URL.**
The authorization server is the workspace's own Casdoor, so no FairTier
service is involved and a self-hosted workspace works the same way. What the
client does and what `/mcp` checks: workspace-api's `docs/mcp.md`, "OAuth
sign-in".

**Registration on the workspace's Casdoor stays closed**, and the workspace
registers the one client it trusts. Open registration (`dcrPolicy: open`) would
let anyone create a client whose code goes to an address of their own. With
Casdoor's sign-in page completing a sign-in on its own for a person who already
has a session (`prompt=none`, `silentSignin`), and the upstream FairTier
Casdoor doing the same for a managed workspace's member, a link was enough to
mint a write token for that person: no click, no screen.

All of it follows `mcpEnabled` in [charts/root/values.yaml](./charts/root/values.yaml)
(workspace-api's `mcp.enabled`), except the introspection client, which every
workspace gets:

| | |
|---|---|
| Registration | the organization's `dcrPolicy` is `disabled`, written by [init_data](./charts/casdoor/templates/seed-template-configmap.yaml) for a new workspace; Casdoor 4.29 reads an existing organization's empty value as disabled too. No seed opens it. Opening it would hand out clients again, but `/mcp` would still refuse their tokens (below) |
| Discovery | `/mcp`'s protected-resource metadata names the Casdoor issuer; the issuer's RFC 8414 document, `auth.customer-<slug>.<baseDomain>/.well-known/oauth-authorization-server`, is **workspace-api's**, routed by [ingress-auth-metadata.yaml](./charts/workspace-api/templates/ingress-auth-metadata.yaml) (that one exact path; the rest of the host, `openid-configuration` included, stays Casdoor's). Same `issuer` and endpoints as Casdoor, plus `client_id_metadata_document_supported`, the `none` auth method and PKCE `S256`, no registration endpoint, scopes `workspace:read workspace:write`. Casdoor's own document advertises metadata documents only while registration is open; with this one claude.ai identifies itself by its metadata document URL by itself |
| The claude.ai client | application `claude-ai`, owned by the seed: created, converged and, with `mcpEnabled` off, deleted by [workspace-api's seed](./charts/workspace-api/templates/seed-job.yaml). Its client ID is claude.ai's client ID metadata document URL, `https://claude.ai/oauth/mcp-oauth-client-metadata`, which Casdoor uses as a plain client ID (no fetch, no registration) because the application does not carry the `cimd` tag; any other metadata document URL is refused while registration is closed. One redirect, `^https://claude\.ai/api/mcp/auth_callback$`. Access tokens last an hour, refresh tokens 14 days. Providers and the password switch are copied from `console` on every sync, so a managed workspace's member signs in through the federation provider; the one the control plane attaches after a workspace's first sync arrives at the next. Every field the seed writes is compared and reverted on drift, among them the sign-in methods, stored explicitly (Password when the console has it, and Face ID) so that one added in Casdoor's UI, such as "Device login", shows and goes, and the fields that would widen who signs in or where codes, tokens and page content go, pinned off or empty: guest sign-in, sharing, organization choice, token attributes and fields, forced redirect origin, SAML reply URL, sign-in, sign-up and forgot-password URLs, custom script, header HTML, IP restriction, code and WebAuthn sign-in. Change them in the chart, not in Casdoor |
| Consent | custom scopes `workspace:read` and `workspace:write`: Casdoor asks the person once, before the first code for a request that names them, on every sign-in path, silent ones included. Casdoor reads the request's `scope` on spaces only, so another spelling (`workspace:read,workspace:write`, `+`, a regular expression) gets a code **without** consent; its token carries that spelling verbatim, and `/mcp` refuses it (or grants nothing). That is why the application has **no `scopes` list**, pinned empty by the seed: with one, Casdoor expands a regular expression such as `workspace:.*` into clean workspace scopes after the consent check, a token `/mcp` cannot tell from a consented one (tried on 4.29.0) |
| The `dcr` tag | load-bearing. Casdoor lets any application ask for a token for any `resource` (4.29 cannot restrict it per application), and the tag confines what a `claude-ai` token reaches on Casdoor itself to `/api/userinfo`, `/api/user`, `/api/mcp`, `/api/login/oauth` and `/api/server/`; untagged it would administer the organization's users. Type `MCP` keeps it out of Lakekeeper's audiences ([audience-sync](./charts/casdoor/templates/audience-sync-cronjob.yaml)) |
| What `/mcp` accepts | tokens for `/mcp` (`aud`) whose `azp` is in `MCP_OAUTH_ALLOWED_CLIENTS`, set by the [deployment](./charts/workspace-api/templates/deployment.yaml) to that client ID alone: a client registered any other way, or any other application on the Casdoor (the Console's can mint a `/mcp` token too), gets nothing from `/mcp` |
| Token introspection | application `mcp-introspection` (tag `dcr`, signed with `cert-<slug>` like every seeded application), Secret `mcp-introspection-oidc`, read by workspace-api as `MCP_OAUTH_INTROSPECTION_*` |
| Image | at least `mcp.oauthMinImage` in [workspace-api's values](./charts/workspace-api/values.yaml), the first release with workspace-api#90 (allow-list, metadata, strict scope parsing). With `mcp.enabled`, the chart **fails to render** with an older image or one without a version tag: an image with OAuth sign-in (#88) but not #90 would accept a `/mcp` token issued to any application on the Casdoor |

Turning `mcpEnabled` off removes workspace-api's OAuth settings, the metadata
route and `/mcp`, and the seed deletes `claude-ai`. Consents people gave stay
on their Casdoor accounts and count again if it is turned back on.

Left open: Casdoor asks for consent once per person, then issues codes
silently again, to claude.ai's callback only (it honours neither
`prompt=consent` nor, behind an upstream provider that signs people in
automatically, `prompt=login`). Whether claude.ai binds a connection's
`state` to the browser that started it, so that someone else's link cannot
connect their connector to this person, is undocumented and untested.
Claude Code identifies itself with its own metadata document and loopback
redirects; it is not registered, so with this metadata it gets Casdoor's
refusal and keeps using a workspace access token.

## Rill project git sync

The customer-authored Rill content (dashboards, models) lives in the on-box
Gitea repo **`fairtier-admin/rill`** (private; created by the
[rill seed](./charts/rill/templates/seed-job.yaml), which also keeps a token of
the sidecars' own Gitea user in Secret `rill-git`, see
[Service Gitea users](#service-gitea-users)). The rill pod runs
[snapshot-sidecar](https://github.com/fairtier/snapshot-sidecar) in **git
mode** — the same binary the frozen shared path runs in S3 mode:

- **restore** (init container, before the ConfigMap overlay): open the clone
  on the PVC, or adopt it on first boot — local files are never overwritten.
- **save** (`AUTOSAVE_INTERVAL`, TriggerSnapshot on `rill-snapshot:8484`,
  SIGTERM): commit the dirty tree + plain push.
- **sync** (`SYNC_INTERVAL`): fast-forward pull, only when the tree is clean
  with nothing unpushed; Rill's file watcher hot-reloads pulled files.

Platform-managed files (`rill.yaml`, `duckdb.yaml`, `.env`) are gitignored in
the repo and keep coming from the ConfigMap overlay — editing them in Gitea
has no effect (and connector changes still roll the pod via the checksum
annotation).

**The viewer instance** (`rill-viewer`, serving `dashboards.customer-<slug>`)
is a second StatefulSet over the same repo running `rill start --preview` —
Rill's mode is fixed at startup and two processes can't share one project dir
(embedded DuckDB), so it has its own PVC. Its sidecar is pull-only: same
restore + sync (ff-pull → hot-reload) on a short 15s interval, autosave
disabled (`--preview` authors nothing non-ignored — the editor instance is
the sole writer).

**Publishing.** Two channels move editor state to `dashboards.`:

- *Background*: editor autosave (≤5 min) → Gitea → viewer sync (≤15 s).
- *On demand — the Console Save button*: Console → the box's workspace-api
  `SnapshotService.TriggerSnapshot` → the sidecar in-cluster at
  `rill-snapshot:8484` (`rillSnapshotURL`; bearer read locally from the
  `rill-snapshot-auth` Secret) → sidecar commits + pushes immediately →
  viewer sync (≤15 s). End-to-end a Save is live on `dashboards.` in
  ~15–20 s (plus model re-run time if the change touches sources/models).

**Known limitation — Rill Developer's native cloud UI.** The editor is Rill
*Developer* (`rill start`, local mode, no auth of its own — auth is entirely
the oauth2-proxy in front). Its built-in **Deploy** button and account
**logout** both target Rill's own localhost runtime
(`http://localhost:9009/auth?redirect=…`), assuming a Rill Cloud handshake
that does not exist in our hosted, self-hosted-viewer architecture — so from
a browser they dead-end. They are **not** our publish/logout paths:

- *Deploy* → use the **Console Save** button (Apps → Rill), which drives the
  snapshot sidecar → Gitea → `dashboards.` (the Publishing flow above). Rill's
  own Deploy is a no-op here.
- *Logout* → the real session gate is the oauth2-proxy cookie; hit
  `https://rill.customer-<slug>.<baseDomain>/oauth2/sign_out` (and the same on
  `dashboards.`) to clear it, typed into the address bar or opened from a
  page on that same host: a link to it from the Console or any other host is
  refused with a 403 by the cross-site guard (logout CSRF). Rill's own logout
  button can't reach `localhost:9009` from the browser.

Rill Developer exposes no flag to hide this cloud chrome, so the buttons
remain visible but inert; a UI-level suppression (proxy-injected CSS/redirect)
is a possible later workaround. Contrast Gitea, whose analogous broken
logout redirect **is** fixed at the ingress
([casdoor/templates/middleware-gitea-logout.yaml](./charts/casdoor/templates/middleware-gitea-logout.yaml)).

**Conflicts — replay disjoint edits, keep both sides of a real one**
(snapshot-sidecar ≥ 0.5.0). When the remote moved while the editor has local
edits, the sidecar commits the local edits and replays them onto the remote if
the two sides touched different paths, then pushes. Only the same path changed
on both sides is a conflict: the local commit is pushed to
`conflict/<branch>/<short12>` first, the remote version wins in the working
tree, and the conflict shows in `GET rill-snapshot:8484/debug/sync-status`
(`lastConflict`, `lastSyncResult`; from a shell, through `kubectl port-forward`,
since [only its callers](#ingress-policies) reach the port), in Save's `conflict` status (the Deploy
button names the branch) and in the `snapshot.git.conflicts` counter. A box
left `diverged` by an older sidecar recovers by itself at the next restore or
sync. No shell is needed; to bring the editor's version back, merge the
conflict branch in Gitea. Details: the snapshot-sidecar README, "Git backend".

## dlt state git sync

dlt's execution state lives in the on-box Gitea repo **`fairtier-admin/dlt`**
(private; created by the [dlt seed](./charts/dlt/templates/seed-job.yaml), which
also keeps the sidecar's scoped access token in Secret `dlt-git`, a token of
[the worker's own Gitea user](#worker-gitea-user)). Same
mechanism as the [Rill sync](#rill-project-git-sync) — the dlt pod runs
[snapshot-sidecar](https://github.com/fairtier/snapshot-sidecar) in **git
mode** — but the content is different in kind: the repo holds **machine-owned
state**, not customer-authored files. Committed: per-pipeline `state.json`
(incremental cursors) and `schemas/` (inferred table schemas) — settled
after every run, but only *changed* when data actually moves, so a
no-new-data run produces no commit.
Gitignored (seeded `.gitignore`): `trace.pickle`, `load/`, `normalize/`,
`tmp/` — the run artifacts that stage extracted data on the PVC — plus
`scheduler.json`, the worker-owned files-mode `last_run_at` map. It is
PVC-only on purpose: it gets a timestamp bump on **every** successful run,
so committing it produced a valueless per-run snapshot commit (a bare
timestamp diff). Losing it on a fresh-box/disk-loss restore is benign — at
most one extra run per pipeline, deduped by the committed cursors. Reset a
cursor break-glass via `state.json` (still committed), not `scheduler.json`.

Pipeline *definitions* are not in this repo — they live in the separate
**`fairtier-admin/pipelines`** repo. The Console
edits them in central Postgres and mirrors every save into that repo; the
dlt pod keeps a **pull-only** checkout of it (emptyDir, `pipelines-restore`
init container + `pipelines-sync` sidecar with autosave disabled — nothing
on the box ever commits there) and the worker schedules from the files
(`PIPELINES_DIR`, dlt-worker ≥0.1.0).

Source credentials are files in that repo too (Phase 3, dlt-worker ≥0.2.0):
central renders `pipelines/<name>.credentials.age` — **armored age
ciphertext**, encrypted to the box's public key — beside each definition,
and the worker decrypts them with the box age identity (Secret `dlt-age`,
mounted read-only at `/age`, `AGE_KEY_FILE`). The keypair is generated on
the box by [dlt-seed](./charts/dlt/templates/seed-job.yaml) step 4 (agekey init
container running the worker image); neither half leaves the box — the box's
own workspace-api reads the public half from the same Secret and does the
rendering. Central held a deposited copy of the public key until split Phase
3E retired `BoxCredentialService/DepositAgePublicKey`.
File-decrypted credentials win over the poll, so a pipeline with a
credential file runs through a central outage even from a fresh pod.

The worker still polls
`https://worker-api.<baseDomain>/pipeline.v1.PipelineService/…` every tick —
now only for Run-now triggers, plus source credentials as a fallback for
pipelines without a credential file — with a client-credentials token from
the on-box Casdoor (Secret `dlt-oidc`, seeded by
[casdoor-seed](./charts/casdoor/templates/seed-job.yaml)). The FairTier API trusts
the box's issuer (`auth.customer-<slug>.<baseDomain>`) and binds the tenant
from the issuer host.
Rollback lever in [dlt/values.yaml](./charts/dlt/values.yaml):
`ageCredentials.enabled=false` drops `AGE_KEY_FILE` (worker ignores
credential files, 0.1.0 behavior). The `pipelinesGit.enabled=false`
lever beside it is **gone** — the Phase 2.5 cleanup retired the
poll-is-truth mode it fell back to, and worker 0.9.0 requires
`PIPELINES_DIR`.

Save is driven by the worker: it POSTs TriggerSnapshot after every
successful pipeline run; `AUTOSAVE_INTERVAL` and the SIGTERM save are the
backstop. The sync loop exists for **break-glass state surgery** — edit
`state.json` in the Gitea UI (e.g. reset an incremental cursor to re-load a
window) and the box pulls it within `syncInterval` (5m), clean-tree only.
Conflict policy and recovery are identical to Rill's
([runbook](#rill-project-git-sync)); use `claimName: state-dlt-worker-0` and
mount path `/dlt-state` in the git-fix pod, and check
`dlt-snapshot:8484/debug/sync-status` through `kubectl -n fairtier-system
port-forward pod/dlt-worker-0 8484` (no other pod [reaches the worker](#ingress-policies)).

## DuckFlight's access to the catalog

DuckFlight's two engines sign in to Lakekeeper as two users, each with a Casdoor
client the casdoor seed makes on the machine:

| Engine | Client (Secret) | Lakekeeper user | May |
|---|---|---|---|
| main, behind the Console SQL editor | `duckflight` (`duckflight-iceberg-secrets`) | `oidc~admin/duckflight` | read and write the whole warehouse |
| read-only, for the Basic login (BI tools) and, while `mcpEnabled`, agent SQL | `duckflight-readonly` (`duckflight-readonly-iceberg-secrets`) | `oidc~admin/duckflight-readonly` | `describe` and `select` on the warehouse |

Read-only SQL (the Basic login's, and agent SQL) is therefore read-only three times over as far as the catalog goes:
DuckFlight's parser allowlist, the lake attached `READ_ONLY`, and a catalog
principal that may not write. (Storage is another matter only where DuckFlight
holds an S3 key of its own; a box uses the catalog's vended credentials.) The read-only engine's own client needs DuckFlight 0.6.1 (chart 0.0.20,
`readOnly.icebergSecret` in [values.yaml](./charts/duckflight/values.yaml));
before it both engines used the main client. The read-only engine runs on every
machine since 2026-12-27; before, it came with `mcpEnabled`, and with that off
the Basic login wrote through the main engine.

**What the main engine may do.** Read every table, and write: it is the only member of the
Lakekeeper role `sql-editor`, which holds `create` and `modify` on the warehouse.
That is what the editor needs to `CREATE SCHEMA`, `CREATE TABLE … AS`, `INSERT`,
`UPDATE`, `DELETE` and `DROP` anywhere in the lake, the tables of pipelines and
transformations included. The editor is the workspace's trusted surface for its
members, who may already delete a pipeline and edit every repository; a member
cleaning up after a pipeline, or fixing rows in one of its tables, needs exactly
this. The worker's client (`dlt-worker`) and Rill's (`rill-iceberg`) hold the
same two on the warehouse, as users. The warehouse-level powers that come with
`modify` (delete, deactivate, rename and protect the warehouse, change its storage,
storage credential and soft deletion, control its tasks: `warehouse.fga` in
Lakekeeper 0.12.4) are in the catalog's management API, which DuckDB does not
call, and since DuckFlight 0.6.0 no client statement can read the credential.
The narrower alternative, `create` on the warehouse and `modify` on each
namespace, needs a reconcile of namespaces and leaves a new pipeline's tables
unwritable until it runs.

Before this chart, the client could only read (`describe` and `select`, given by
the control plane), so every write from the editor answered 403
(`can_create_table` / `can_create_namespace` forbidden). It had never been
granted; DuckFlight's own tests write against a catalog without authorization.

**Why a role.** The FairTier control plane, where there is one, registers the
same user with `describe` and `select` and takes any `create` or `modify` off
the user on every reconcile. A role is a principal of its own that it leaves
alone, and a self-hosted machine needs no control plane for it: `modify` implies
`select` and `describe`, so the role alone lets DuckFlight read too.

**The grant.** [catalog-access/](./charts/duckflight/catalog-access/) registers both
users, makes the read-only one's grants on the warehouse exactly `describe` and
`select` at warehouse level (taking `create` and `modify` away; ownership and
grant rights are left alone, and it never creates anything to own), and only then finds or creates the role,
makes its grants on the warehouse exactly `create` and `modify`, and makes the
main engine's user its only member: a run that cannot set up the reader stops
before the editor's writes. The control plane doesn't know the read-only client;
the machine grants it alone. It compares first and
writes only what differs. A Sync hook in the DuckFlight Application runs it
before the pod is replaced and gives up after about a minute (on a new machine the
warehouse comes later); a CronJob runs it hourly. Until it has, the editor's
writes answer 403 and read-only SQL (the Basic login's, and agent SQL) answers `UNAVAILABLE`
("read-only engine is not available yet"): since DuckFlight 0.6.2 a read-only
engine that cannot boot leaves the editor serving and is retried in the
background (5 s doubling to 5 min), so it comes up by itself once the reader
grant exists, without a restart. (0.6.1 did not start at all without the
reader grant, which is why the job once ran every 5 minutes.) Like dbt's grant job it
holds `lakekeeper-oidc`, the catalog's administrator, mounted in its pod only.

**The maintenance job's grant.** The same script, after DuckFlight's grants, registers
`oidc~admin/iceberg-maintenance` (application `iceberg-maintenance`, Secret
`iceberg-maintenance-oidc`, made by the casdoor seed) and makes its grants on the
warehouse exactly `describe`, `select` and `modify`: compaction commits a rewrite of an
existing table and expiry removes its old snapshots, both `modify`; it creates nothing,
so no `create`. The orphan sweep reads and deletes files in the bucket with the
storage key, not through the catalog. It is not the narrowest grant: `modify` on the
warehouse also carries the warehouse's own administration (delete, deactivate, rename,
storage, storage credential, soft deletion, protection; `warehouse.fga` in Lakekeeper
0.12.4) and, on every table, drop and rename, so a leaked token of this client could
deactivate the warehouse. The job holds the bucket key anyway, and the `dlt-oidc` it
replaces holds all of that and `create` too. The narrower form, `describe` on the
warehouse and `modify` on each namespace, needs a reconcile of namespaces here (a new
one waits for the next hourly run) and is not built. It is a user, not a role member: the control
plane doesn't know this principal and leaves it alone. Before this grant the job used
`dlt-oidc`, the worker's client, which also holds `create` and reaches the worker RPCs
on workspace-api's internal port; there the job's own application may send its run
report and nothing else (`INTERNAL_MAINTENANCE_APP`, workspace-api 0.73.0).
[Moving a machine over](#iceberg-maintenance-identity) has an order.

**Checks after a rollout** (any pin move that includes this chart, and after a
restored catalog):

```bash
kubectl -n fairtier-system logs job/duckflight-catalog-access-initial
# "unchanged: oidc~admin/duckflight writes in warehouse default through role
# sql-editor; oidc~admin/duckflight-readonly reads; oidc~admin/iceberg-maintenance
# maintains", or the lines it changed. "warehouse default doesn't exist yet" on a new machine:
# the CronJob grants once it does.
```

Then in the Console SQL editor, against a scratch schema:

```sql
create schema lake.rollout_check;
create table lake.rollout_check.t as select 1 as a;
drop table lake.rollout_check.t;
drop schema lake.rollout_check;
```

The read-only engine must read and be refused by the catalog too. With the
Basic login (`basic-username`, `basic-password` of `duckflight-auth-secrets`)
in a BI tool or any Flight SQL client, or with agent access on through the MCP
server (`run_query`): `select count(*) from <namespace>.<table>` answers, and
`create schema lake.rollout_check` is refused. A write never reaches the
catalog from there (the parser refuses it first), so check the catalog's side in
Lakekeeper's log after the first read-only query:

```bash
kubectl -n fairtier-system logs deploy/lakekeeper --since=10m \
  | grep -o '"principal":"oidc~admin/duckflight[^"]*"' | sort | uniq -c
# both oidc~admin/duckflight (editor) and oidc~admin/duckflight-readonly (read-only engine)
kubectl -n fairtier-system get secret duckflight-readonly-iceberg-secrets  # exists
```

If the Basic login or agent SQL answers `UNAVAILABLE`, DuckFlight's log says why its read-only engine
did not boot (`read-only engine failed to boot`, one WARN line per attempt) and
`read-only engine booted` once it has; the metric `duckflight_read_only_available`
is 0 meanwhile. The pod stays ready throughout: its probes ask about the main
engine only.

A 403 naming `can_create_namespace` from the editor means the grant is missing; run it now with
`kubectl -n fairtier-system create job --from=cronjob/duckflight-catalog-access
grant-now` and read its log. A failing run doesn't fail the sync; look for it
with `kubectl -n fairtier-system get jobs -l app=duckflight-catalog-access`.

**Rolling back.** DuckFlight image 0.6.0 / chart 0.0.19 do not know
`readOnly.icebergSecret` and run the agents' engine on the main client, which
now writes. So move the DuckFlight pin back only together with this chart, and
a rollback to a tree without this chart has to take the writes away by hand, or
agent SQL is left with the catalog as no layer at all. Argo CD prunes the
CronJob, ConfigMap and ServiceAccount (the finished hook Job stays), not what
they wrote. As the catalog's administrator, delete the role
(`DELETE /management/v1/role/<id>` of `sql-editor`) **and** the user
(`DELETE /management/v1/user/oidc~admin%2Fduckflight`): schemas and tables made
through the editor stay owned by that user, ownership lets it write and drop
them, and under 0.6.0 it is the agents' principal too. The control plane, or
DuckFlight's next request, registers it again without either. This PR's own
intermediate commits (editor writes, without the read-only client) are not
valid rollback targets; it is merged squashed for that reason.
With this chart still in place, its next run makes it the role's member again.
The client `duckflight-readonly` and its read grants can stay; nothing older
uses them.

<a id="box-applications-on-centrals-internal-api"></a>
<a id="box-secrets-identity"></a>
## Box applications on central's internal API

Four components of the machine call central's internal API (`worker-api.<baseDomain>`).
Each signs in with a client-credentials token of a box Casdoor application of its own,
made by the casdoor seed ([casdoor/values.yaml](./charts/casdoor/values.yaml)), and
central takes each procedure from that one application:

| Component | Application (Secret) | Central procedure | How it reads the Secret |
|---|---|---|---|
| [box-secrets](./charts/box-secrets/) CronJob and Sync hook | `box-secrets` (`box-secrets-oidc`) | `boxcredential.v1.BoxCredentialService/FetchBoxSecrets` | `kubectl get` at each start, its own Role |
| casdoor seed, step 8 | `federation-deposit` (`federation-deposit-oidc`) | `boxcredential.v1.BoxCredentialService/DepositFederationClient` | `kubectl get` at each run, the seed's Role |
| [box-release](./charts/box-release/) CronJob and Sync hook | `box-release` (`box-release-oidc`) | `release.v1.ReleaseService/GetBoxRevision` | `kubectl get` at each start, its own Role |
| [workspace-api](./charts/workspace-api/)'s assist and alert relays | `fairtier-relay` (`fairtier-relay-oidc`) | `assistrelay.v1.AssistRelayService/Complete`, `alertrelay.v1.AlertRelayService/ReportPipelineFailure` | env (`FAIRTIER_RELAY_OIDC_*`) at startup |

**None of them signs in as `dlt-oidc` any more**, the client of the worker's application
`dlt-worker`. The dlt-worker holds that client and runs pipeline code, and dbt could read
it until it ran in pods of its own, so until 2026-12 that code could, in the machine's
name, fetch everything the control plane holds for the machine, replace the machine's
federation client (which breaks the workspace's sign-in until the seed deposits again),
read its deploy pin and call the relays directly. A control plane that runs the
application table refuses `dlt-worker` on all five procedures once its rollout switches are
off, and refuses any procedure that has no application in its table.

| Where | What these clients may do | Who decides |
|---|---|---|
| central's internal API | each its own procedures above, nothing else | the control plane (its application table and the rollout switches `BOX_SECRETS_ACCEPT_WORKER`, `BOX_ACCEPT_WORKER_LEGACY`) |
| Kubernetes | nothing; no namespaced Role names their Secrets but the component's own and the casdoor seed's, and no pod mounts them but the component's (cluster-wide readers such as Argo CD's controller and system-upgrade's still can). The same client pairs, and the organization admin's password, are also in `casdoor-init-data`, which only Casdoor mounts; the gitea, rill and workspace-api seed Jobs mount `web-oidc` alone, the one pair they create applications with | each chart's RBAC |
| Lakekeeper | sign in (their client ids are in the audience list like every seeded client's), as `oidc~admin/<application>` with no grant | — |
| workspace-api's internal port | nothing: no internal RPC | — |

**What the application name protects against, and what not.** It is a boundary against
foreign code on the machine: a pipeline or dbt project that can read `dlt-oidc` (or
nothing at all) can't read these Secrets, so it can't call central as these components.
It can still reach one of them **through the worker's own channel**: the worker reports its
runs to workspace-api's internal port with `dlt-oidc`, and a failed run makes workspace-api
send `ReportPipelineFailure` as `fairtier-relay`, with the error text the report carried.
So pipeline code can still make central send the owner failure emails with text of its
choosing; the controls there are central's per-workspace alert limits and how it renders
the message. `Complete` is not reachable that way (workspace-api's public port refuses
the worker's tokens).
It is no boundary against the machine's owner, who controls the box's Casdoor and can
mint a token under any application name. Against the owner, central's controls are the
tenant binding (a token of this issuer acts for this workspace only), what each handler
answers for it, and the relays' own per-workspace limits.

The applications are token-only (`dcr`, no redirect URI), like the other clients in
[casdoor/values.yaml](./charts/casdoor/values.yaml). Each has a rotation lever there,
using the same function as [dlt-oidc](#dlt-oidc-rotation): `boxSecretsOidcRotation`,
`federationDepositOidcRotation` and `boxReleaseOidcRotation` restart nothing (their
readers read at each start); `fairtierRelayOidcRotation` restarts workspace-api. A machine
whose client the seed creates counts as rotated. workspace-api's reference to
`fairtier-relay-oidc` is optional, so a pod that started before the Secret existed runs
without relays: the seed restarts workspace-api once after it made the Secret (step 10),
and marks the Secret `fairtier.com/holders-restarted=true` only after the restart.

**Moving a machine over** needs central first, because a component that signs in with its
own application gets `403` from a central that takes only the worker:

1. Central accepts both applications on the procedures that move
   (`BOX_SECRETS_ACCEPT_WORKER=true` for box-secrets, `BOX_ACCEPT_WORKER_LEGACY=true` for
   the other three).
2. The commit with this tree: the casdoor seed creates the applications and their
   Secrets (create-if-absent), restarts Casdoor and, because the audience list grew,
   Lakekeeper, and for the relay client workspace-api; each component signs in with its
   own client from its next run. Until a Secret exists, box-secrets, box-release and the
   seed's deposit warn (`<secret> absent`) and change nothing, and the relays stay off; a
   refused call leaves everything as it was. Check on the machine:

   ```bash
   kubectl -n fairtier-system get secret box-secrets-oidc federation-deposit-oidc box-release-oidc fairtier-relay-oidc
   kubectl -n fairtier-system create job --from=cronjob/box-secrets-sync bs-now
   kubectl -n fairtier-system logs job/bs-now                       # "OK ..." or "SKIP ...", no 403
   kubectl -n fairtier-system create job --from=cronjob/box-release-sync br-now
   kubectl -n fairtier-system logs job/br-now                       # no 403
   kubectl -n fairtier-system logs job/casdoor-seed | grep federation   # "federation client deposited to central"
   ```

   Central logs `box internal API caller procedure=<procedure> slug=<slug> app=<application>`
   for each call.
3. Once no machine calls central as `app=dlt-worker` any more, central takes only the
   applications. From then on a `dlt-oidc` token gets `PERMISSION_DENIED` on all five
   procedures.

**Rollback.** Step 2 back is an earlier commit, or per component `oidcSecret: dlt-oidc` in
[box-secrets/values.yaml](./charts/box-secrets/values.yaml) or
[box-release/values.yaml](./charts/box-release/values.yaml), `relayOidcSecret: dlt-oidc`
in [workspace-api/values.yaml](./charts/workspace-api/values.yaml); each works only while
central is at step 1. After step 3 such a machine gets `403`: it keeps its delivered
Secrets and its pin, and gets no new values, no new pin, no deposit and no relays.
**box-release is the exception to "a new commit fixes it":** a new commit reaches a machine
only through box-release itself, so a machine whose box-release can't sign in (its client
refused by Casdoor, or `403` from central) can't receive the lever either. It needs the
break-glass path: patch `box-root` by hand. After step 3 that holds for every machine
still on `dlt-oidc`, so step 3 waits until `release status` shows every machine on or past
this commit. Step 2's check is that the latest box-release job logs neither `could not
mint a box token` nor a `403`. The
applications and their Secrets stay (harmless while nothing uses them). A machine that has
stopped taking deploys but keeps credential delivery
([turning off managed updates](#turning-off-managed-updates)) stays on `dlt-oidc` until it
moves; step 3 cuts it off.

Tested 2026-12-27 on local k3s with Casdoor 4.29.0, box-secrets alone (the casdoor and
box-secrets charts, the dlt chart's RBAC), against a stand-in for central serving
`FetchBoxSecrets` behind the control plane's real application check, both switch
positions: the seed made the application and Secret on a new machine and on one that had
neither, box-secrets delivered as `box-secrets` in both positions and as `dlt-oidc` only
with the switch on (off: `403`, the delivered Secret kept), a `dlt-oidc` token was refused,
`kubectl auth can-i` showed `dlt-worker` and `dlt-dbt` may not read `box-secrets-oidc`, and
`boxSecretsOidcRotation` rotated the client (the old secret `invalid_client`, the next
CronJob run delivered; a rerun with the same value left it in place).
Tested 2026-12-27 for the other three on the same setup (Casdoor 4.29.0 with
`database.user: postgres`; box-release; box-secrets; a pod carrying workspace-api's
rendered `FAIRTIER_RELAY_*` env that called both relays at start), against a stand-in
serving all five procedures behind the control plane's gate and its real token checks:
from the previous commit with both switches on, everything called as `dlt-worker`; after
the casdoor seed of this commit (one run: the three applications and Secrets created,
Casdoor restarted, the deposit made as `federation-deposit`, workspace-api restarted and
the Secret marked), each called as its own application, and with both switches off
everything still worked while a `dlt-oidc` token from a pod got `PERMISSION_DENIED` on
all five. `kubectl auth can-i` showed `dlt-worker`, `dlt-dbt` and `dbt-run` may not get,
list or watch any of the four Secrets. The three levers rotated their clients (the old
secrets refused, workspace-api restarted for the relay client, the relays, box-release
and the next deposit worked on the new ones; a rerun said `in place`). Step 10 marked the
Secret without a restart where workspace-api did not exist, and restarted it once where
the mark was missing.
Not covered locally: central's issuer trust over HTTPS (the stand-in pinned the local
issuer) and a machine.

<a id="iceberg-maintenance-identity"></a>
## The maintenance job's identity

The nightly [iceberg-maintenance](./charts/iceberg-maintenance/) job signs in with a
Casdoor client of its own, application `iceberg-maintenance` (Secret
`iceberg-maintenance-oidc`), not with the worker's `dlt-oidc`:

| Where | What it may do | Who grants it |
|---|---|---|
| Lakekeeper, `oidc~admin/iceberg-maintenance` | `describe`, `select`, `modify` on the warehouse | [catalog-access](./charts/duckflight/catalog-access/), on the machine, hourly |
| workspace-api's internal port | `machine.v1.MaintenanceReportService/ReportMaintenanceRun`, nothing else; since workspace-api 0.89.0 that procedure is its alone (the worker's `dlt-oidc` is refused it) | workspace-api >= 0.73.0 (`INTERNAL_MAINTENANCE_APP`, default `iceberg-maintenance`) |

`dlt-oidc` reaches the worker RPCs, which hand out pipeline and git credentials, and
holds `create` in the catalog; a job that rewrites existing tables needs neither.

**Moving a machine over** is two pins, in this order, each safe on a running machine:

1. A commit that makes the client and grants it, and runs workspace-api 0.73.0 (which
   takes the report from either client): the casdoor seed creates the application and
   the Secret (create-if-absent), restarts Casdoor and, because the audience list
   grew, Lakekeeper; catalog-access registers the principal and grants it, at the
   DuckFlight sync and hourly. The job still runs as `dlt-oidc`. Before the next step,
   check on the machine:

   ```bash
   kubectl -n fairtier-system get secret iceberg-maintenance-oidc        # exists
   kubectl -n fairtier-system logs job/duckflight-catalog-access-initial  # or the last hourly run:
   # "warehouse default, oidc~admin/iceberg-maintenance: +describe ..., +select ..., +modify ..."
   # or "unchanged: ... oidc~admin/iceberg-maintenance maintains"
   kubectl -n fairtier-system get deploy workspace-api -o jsonpath='{.spec.template.spec.containers[0].image}'  # 0.73.0 or later
   ```

   A grant that hasn't run yet (the Sync hook gives up after a minute, for example
   while Lakekeeper restarts) comes with the next hourly run, or at once with
   `kubectl -n fairtier-system create job --from=cronjob/duckflight-catalog-access grant-now`.
2. The commit that points the CronJob at `iceberg-maintenance-oidc`
   (`oidcSecret` in [iceberg-maintenance/values.yaml](./charts/iceberg-maintenance/values.yaml)).
   Check after the next run, or one started with
   `kubectl -n fairtier-system create job --from=cronjob/iceberg-maintenance maint-now`:
   it compacts or reports `nothing to compact` per table as before, with no 403, and the
   machine status shows the run's report.

**Rollback.** Step 2 back is `oidcSecret: dlt-oidc`, which keeps the catalog work
going; with workspace-api 0.89.0 or later the job's run report is then refused
(`PERMISSION_DENIED`) and waits in its outbox, so take it back only together with
workspace-api 0.88.x or below, or accept reports missing from the machine status.
Step 1 back leaves the application, the Secret and the grant in place (harmless while
nothing uses them); workspace-api below 0.73.0 refuses the job's own client on its
report, which the job keeps in its outbox, so take step 2 back first.

## dbt's access to the catalog

`dbtContainer.catalogIdentity.enabled` in [dlt/values.yaml](./charts/dlt/values.yaml)
gives dbt an identity of its own, the ServiceAccount `dlt-dbt`. It has no rights in
Kubernetes. The kubelet writes its token into the `dbt` container only, for the
audience `lakekeeper.<namespace>.svc`, which Lakekeeper is given and the Kubernetes API
doesn't accept. The worker keeps its own client.

**What dbt may do in the catalog.** `describe` and `select` on the warehouse, so it
reads every table, and membership of the Lakekeeper role `transformations`, which is
all it writes with. workspace-api keeps that role's grants: it creates the schemas the
transformations list (their **Schemas** setting), marks them as made for
transformations, and gives the role `create` and `modify` on each and on nothing else.
A transformation can't list a pipeline's dataset or a namespace that exists without
that mark, and a pipeline can't load into a listed schema; the rules, the reconcile and
the one-off import of the namespaces dbt made before are in workspace-api's
`docs/transformation-schemas.md`. A model that writes anywhere else fails with a 403,
and the run's reason names the schema and the setting.

Not `create` on the warehouse, which earlier versions of this chart gave: with it dbt
could make any namespace, one a pipeline loads into later included, and then own the
pipeline's data. Not `modify` on the warehouse either: in Lakekeeper's model
(`authz/openfga/v4.4/components/warehouse.fga` in 0.12.4) `modify` deletes the
warehouse, changes its storage and storage credential, deactivates, renames and
protects it, controls its tasks, and passes down to every namespace and table in it.
The job takes both away where it finds them.

**The grant.** Lakekeeper knows the account by its UID, which is new on every rebuilt
machine or when the account is made again, while the catalog's database may come from
a backup. So a script in [dbt-identity.yaml](./charts/dlt/templates/dbt-identity.yaml)
looks the UID up, registers it under the account's name, deletes earlier users of
that name and the account of the other `dbtRun.mode` (which takes all their grants
with them), makes its grants on the warehouse exactly `describe` and `select`, and
finds or creates the role `transformations` and makes this account its only member
(`assignee`; the role's owner is left alone). An account from before
the role (one with `create` or `modify` on the warehouse) is deleted and
registered again once first: it owned every namespace and table it had made,
and that ownership would otherwise outlive the narrowing. Tables they made stay; the
role's `modify` on a schema covers them. It compares first and writes only what
differs. A Sync hook runs it before the pod is replaced, a CronJob once a day.
The hook gives up after about a minute and lets the sync go on.

Granting needs an administrator of the catalog, and `lakekeeper-oidc` is the only one
on the machine. Only the job's pod mounts it; its image is pinned by digest and its
root file system is read-only. The job's own ServiceAccount can't take the
administrator's place: in Lakekeeper 0.12.4 registering another user, listing users and
deleting them need the server's `admin` or `operator` (`server.fga`), and the
`manage_grants` that a warehouse grant could give would itself have to be given by an
administrator again whenever that account's UID changes. `manage_grants` also lets its
holder give itself `modify`, so it would protect little.

**When it goes wrong**, dbt runs fail with a message; nothing falls back to the OAuth
client. `kubectl -n fairtier-system logs job/<last dbt-catalog-access job>` says what
Lakekeeper answered.

**Switching it on.** It is on in this tree since 2026-12-25; with `dbtRun.mode: pod`
it changes nothing, and it matters for a switch back to `container`. It needs dlt-worker
0.21.0 or newer; an older image fails every dbt run. Switch it on, or `dbtRun.mode` to `pod`, only once a workspace-api of 0.41.0
or newer has run on the machine: the job runs in the dlt Application's wave, before
workspace-api's, and without its schemas and grants every dbt run fails.

For a tree that has it off (an older commit or a fork):

1. Work in a tree you control: a fork of this repository. `box-root` has to point at it,
   `repoURL` and `targetRevision`, each in `spec.source` and in the matching helm
   parameter ([Fleet rollout](#fleet-rollout)).
2. In [dlt/values.yaml](./charts/dlt/values.yaml) set `image` to such a worker and
   `dbtContainer.catalogIdentity.enabled: true`. Commit, and move the pin there. The
   schemas dbt writes to are each transformation's Schemas setting, in the Console;
   workspace-api 0.41.0 or newer fills it in once from what dbt built before.
3. Lakekeeper has to accept Kubernetes tokens. This tree does that already
   (`auth.k8s` in [lakekeeper/values.yaml](./charts/lakekeeper/values.yaml), the audience
   set in [root/templates/lakekeeper.yaml](./charts/root/templates/lakekeeper.yaml)). With
   a Lakekeeper of your own, set `LAKEKEEPER__ENABLE_KUBERNETES_AUTHENTICATION=true` and
   `LAKEKEEPER__KUBERNETES_AUTHENTICATION_AUDIENCE` to the chart's audience, and give
   its service account the cluster role `system:auth-delegator`.
4. The grant happens by itself if Secret `lakekeeper-oidc` holds an administrator of the
   catalog and the warehouse in `warehouse` exists. To run it now and see the result:

   ```bash
   kubectl -n fairtier-system create job --from=cronjob/dbt-catalog-access grant-now
   kubectl -n fairtier-system wait --for=condition=complete job/grant-now --timeout=10m
   kubectl -n fairtier-system logs job/grant-now    # what changed, or "unchanged: ..."
   kubectl -n fairtier-system delete job grant-now
   ```

5. Check that dbt uses it: run any transformation, then

   ```bash
   kubectl -n fairtier-system logs dlt-worker-0 -c dlt-worker | grep 'access to the catalog until'
   ```

A run can take `transformationRun.timeoutSeconds` (set in [charts/root/values.yaml](./charts/root/values.yaml)), 2 hours. The token always lasts longer;
rendering fails if the two values stop fitting.

**Switching it off or rolling back** restores the OAuth client. Before going back to an
older worker image, switch it off. Switching off replaces the pod, and the tokens die
with it: Kubernetes binds each to its pod, and Lakekeeper stops accepting it within
about 20 seconds of the pod's deletion (measured on k3s). The ServiceAccount `dlt-dbt`
and its grants stay behind, on purpose: Kubernetes keeps naming the account in the pod
after a manifest stops doing so, and without the account the worker pod couldn't be
created. No pod gets a token of it, and switching on again uses the same account and
grants. The finished Job `dbt-catalog-access-initial` stays as well and does nothing more.

**Revoking.** In an incident, delete the pod (`kubectl -n fairtier-system delete pod
dlt-worker-0`): every token a run could have taken stops working, and the new pod gets
new ones. To revoke the account for good, switch off with a version that has this
section, wait until the pod runs as `default`, and then:

```bash
uid=$(kubectl -n fairtier-system get serviceaccount dlt-dbt -o jsonpath='{.metadata.uid}')
kubectl -n fairtier-system delete serviceaccount dlt-dbt
```

No token of the account works after that. Its grants in the catalog are left to an
account that can't come back, and a later switch on deletes it. To remove them now,
delete the user `kubernetes~$uid` as an administrator of the catalog
(`DELETE /management/v1/user/kubernetes~$uid`). Switching off gives dbt the worker's client again, which a project can
read, so rotate `dlt-oidc` after every switch off ([how](#dlt-oidc-rotation)).

### What the dbt container does not stop

A model can read its token and use it from anywhere that reaches the catalog, including
Lakekeeper's public address, until the token expires (12 hours) or the pod is deleted.
With the token it has the rights above, no more. A model also reaches the network: the
`dbt` container shares the pod's network namespace with the worker, and a
NetworkPolicy selects pods, not containers, so none can limit dbt without limiting the
worker. dbt therefore reaches what the worker reaches: the catalog, every service in
the cluster that admits the worker pod (not OpenFGA, which admits only Lakekeeper),
the node, and the internet on every port. Link-local addresses are the only ones
closed to it ([Egress policy](#egress-policy)). In the catalog it writes only to the
transformations' schemas; but every transformation's model runs as the same account,
so one transformation's project can write to another one's schemas.

Inside the container, a run's processes can't outlive it, read the runner's memory,
or leave a request for the next run, and DuckDB's community extensions are off
before a project's own hooks run (dlt-worker's README, "Keeping dbt away from the
secrets"). A core DuckDB extension can still be installed, as it could before.

`dbtRun.mode: pod` closes the network part and shortens the token's life to the run:
[dbt run pods](#dbt-run-pods).

<a id="dbt-run-pods"></a>
### dbt run pods

`dbtRun.mode` in [dlt/values.yaml](./charts/dlt/values.yaml) is `container` (the
above) or `pod`. With `pod` the worker creates a Kubernetes Job for every dbt run in
the namespace `fairtier-transform` ([dbt-run.yaml](./charts/dlt/templates/dbt-run.yaml);
how a run goes: dlt-worker's README, "A pod per run"). It needs dlt-worker 0.22.0 or newer.

**The namespace** holds no Secret and no ServiceAccount with rights. Pod Security
`restricted` is enforced: a pod there runs as non-root, without privileges or host
access, and mounts only `emptyDir`, projected and similar volumes. A ResourceQuota allows
two Jobs, two pods, twice the run's memory limit, two CPUs, twice the run's ephemeral
storage (`/tmp` plus 1Gi) and no volume claims. The run pods' account `dbt-run` has
no Kubernetes rights; the grant job gives it its rights in the catalog, the same as
`dlt-dbt` gets in container mode (and the ownership `dlt-dbt` had moves to it, and back
on a switch to `container`).

**The worker** gets the ServiceAccount `dlt-worker`, whose API token is mounted in the
`dlt-worker` container only (the pod keeps `automountServiceAccountToken: false`). Its
Role, in `fairtier-transform` only: `jobs` create, get, list, watch, delete; `pods` get,
list, watch. It has no rights in `fairtier-system`. A compromised worker can start pods
in the empty namespace, under `restricted` and the quota, with any image and command,
and with the run account's token, which has fewer rights than `dlt-oidc`, which it holds
already. A ValidatingAdmissionPolicy could pin the image and command; not built. Pod
mode refuses to render with a worker image older than 0.22.0: such a worker ignores
the mode and would run dbt in its own container, next to its secrets.

**What a run pod reaches**, by five NetworkPolicies that add up:

| Policy | Allows |
|---|---|
| `deny-all` | nothing in or out (the base) |
| `egress-dns` | CoreDNS in `kube-system`, UDP and TCP 53 |
| `egress-catalog` | Lakekeeper in `fairtier-system`, TCP 8181 |
| `egress-public-https` | TCP 443 to public addresses only: not `10/8`, `172.16/12`, `192.168/16`, `100.64/10`, `169.254/16`, `127/8`, `fc00::/7`, `fe80::/10`, `::1`, `::`, `64:ff9b::/96` |
| `ingress-worker` | the worker pod to TCP 8090 |

So no Postgres, Gitea, Casdoor, workspace-api, Argo CD, the worker's loopback sidecars,
the node's ports or the metadata address. Not "everything but private ranges": a
Hetzner machine's own address is public, and that rule would open the API server
(6443), the kubelet (10250), SSH and the exporters on the node. On 443 the node has only
Traefik, which the internet reaches anyway.

S3 that isn't on a public address on 443, such as MinIO in the cluster:
`dbtRun.extraEgress`, raw NetworkPolicy egress rules, rendered as `egress-extra`. The
cluster's pod and service ranges have to lie in the excluded ones (k3s: `10.42/16`,
`10.43/16`); a cluster on public ranges would open its pods' port 443 to run pods.

**Not closed: data going out while a run goes on.** A model or package can read
whatever `select` gives it and send it out over 443, e.g. with
`read_csv('https://…?' || data)`. With R2, an address list can't tell the storage from
anything else on Cloudflare. Closing it needs an egress proxy with a hostname list;
it would replace `egress-public-https` (DuckDB and dbt deps honour `HTTPS_PROXY`). Not
built.

**The first moment of a pod.** k3s adds a new pod's rules shortly after it starts: in a
test of 50 pods, 3 got their very first connection (10 to 20 ms) through. So the runner
connects to the workspace database (`workspaceDb.host`) and to the kubelet on its own
node (port 10250, always up while the pod runs) until both are refused, and only then
listens; if it still answers after 30 seconds, the run fails with "the network rules
are not in force". It then accepts one connection, the one that sends the value the
worker put into the Job, and serves one run. A cluster without NetworkPolicy fails every
run that way (unless its kubelet doesn't listen on the node's address, or a host
firewall drops pods' connections to it: then check by hand). `dbtRun.requireNetworkPolicy: false` turns the check off; dbt then reaches
everything a pod in the cluster reaches.

**The token** is a projected token of `dbt-run` for the catalog's audience, lasting the
run timeout plus 15 minutes. The catalog accepts it while the pod exists, also after it
finished, and refuses it about 10 seconds after the pod is deleted (measured on k3s). So
the worker deletes the Job when the run ends in any way, and before every run and when it
starts deletes Jobs that are left over.

So a model can still read its token and send it out over 443, and the token then works
from anywhere that reaches the catalog, Lakekeeper's public address included, until the
pod is gone: during the run and about 10 seconds after the worker deletes it (if the
worker is gone, until the Job's deadline or TTL below). It gives exactly the run's own
rights (`describe` and `select` on the warehouse, the role `transformations`), which the
model already uses from inside, and it can send out what it reads anyway (below).
The window limits the token, not its effects: what it changes in that time (tables of the
transformation schemas, say) stays changed, as it would from inside. What
the per-run pod closes is the rest: in container mode the same token worked for up to
12 hours, from a pod that stays. For a worker that is gone, the Job has a deadline
of the run timeout plus 5 minutes and `ttlSecondsAfterFinished: 30`: 30 seconds, not 0, so
that the worker can still read why a pod ended (with 0 the TTL controller removed a pod
that failed its network check before the worker saw it, on k3s). The pod's other variables are the
catalog's address, the warehouse and the DuckDB settings.

**Memory.** `dbtRun.memoryLimit` (576Mi) is the pod's limit; DuckDB gets that less
384Mi, derived at render time (192MB at 576Mi; rendering fails below 448Mi). The request
is 32Mi on purpose: the pod is the first the kubelet evicts under pressure. Runs are one
after another, so the budget is the dbt container's. A run that ends out of memory,
evicted or at its deadline says so, from the pod's status.

**Switching it on.** Set `dbtRun.mode: pod` (and the image to dlt-worker 0.22.0 or newer)
and move the pin. Then check: the grant job's log names `fairtier-transform:dbt-run`; a
transformation run logs `dbt runs in pod of Job fairtier-transform/dbt-run-…`; and from a
run pod, nothing but the catalog, DNS and public 443 answers.

**Checking that a build can't read the worker's secrets** (dlt-worker 0.30.0 or newer),
when no transformation is about to start:

```bash
kubectl -n fairtier-system exec dlt-worker-0 -c dlt-worker -- python -m dlt_worker.probes dbt-isolation
```

It builds a project of its own where transformations build and prints one status per
check, never content: `READABLE (expected)` for the three controls, `not readable` for
the age key, the pipeline files, the dlt state, the worker's Kubernetes token, `dlt-oidc`
(in dbt's environment or as the catalog client in its profile), the runner's environment
and the worker's storage key, git token and database password, and last `RESULT:
isolated` with exit 0. Exit 1 names what was read; exit 2 is no answer (a transformation
that starts meanwhile deletes the probe's Job: run it again). dlt-worker's README, "Checking
that dbt can't read the worker's secrets". **Switching it off:**
`mode: container`. With `catalogIdentity.enabled: false` the dbt container gets
`dlt-oidc` again, so rotate it afterwards. The namespace goes with its run pods; the
catalog keeps the user of `dbt-run` and its grants (no token exists for it any more)
until the grant job runs in `pod` mode or with the identity on again.

**Self-hosting** needs Kubernetes 1.25 or newer (Pod Security Admission), a CNI that
enforces NetworkPolicy (k3s does), Lakekeeper with Kubernetes authentication (above), and
permission to create the second namespace. Packages only over HTTPS: `git@` packages
don't work.

<a id="dlt-oidc-rotation"></a>
### Rotating dlt-oidc

`dlt-oidc` is the client of the box Casdoor's application `dlt-worker`, and only the
worker uses it: as the catalog's writer `oidc~admin/dlt-worker` and toward the box's own
workspace-api, whose internal port accepts no other application but the maintenance
job's, for its run report alone ([its identity](#iceberg-maintenance-identity)). Central's
internal API takes none of its procedures from it once the control plane's rollout
switches are off: box-secrets, box-release, the casdoor seed's deposit and workspace-api's
relays sign in with clients of their own
([box applications](#box-applications-on-centrals-internal-api)), and until 2026-12 they
all used `dlt-oidc`. Whoever could read it (dbt in container mode with `catalogIdentity`
off, and before that dbt inside the worker container) could act as the worker, and until
then as all of these.

`dltOidcRotation` in [casdoor/values.yaml](./charts/casdoor/values.yaml) rotates it: on
the first sync of a commit where the value differs from the Secret's annotation
`fairtier.com/rotation`, the casdoor seed (step 9 of
[seed-job.yaml](./charts/casdoor/templates/seed-job.yaml)) gives the application a new
client secret, writes it into the Secret, restarts `statefulset/dlt-worker` and
`deployment/workspace-api` (which needs it only where its relays are back on `dlt-oidc`,
`relayOidcSecret`) and sets the annotation. The new value is kept in the Secret (`next`) before Casdoor gets it, so a seed
that stops in between finishes when it runs again; everything goes on with the old value
until Casdoor has the new one. Once Casdoor may have the new value, any failure fails the
Job, so that it and Argo CD's sync retry run again (a sync that succeeded would not come
back until the casdoor chart changes). A rotation that can't start (Casdoor not serving,
no admin session, no application `dlt-worker`, a Secret Casdoor already refuses with no
new value pending) only
warns, so that it doesn't hold back the chart's later waves, Casdoor's own Deployment
among them; it waits for the next sync of the casdoor Application: start one in Argo CD,
or it comes with the next change to the chart. Nothing is printed but statuses. A machine whose client
the seed creates counts as rotated. To rotate again, set a new value (a date) and move
the pin; empty never rotates.

- **The gap:** a pipeline or transformation running at that moment ends with the worker's
  restart (up to 5 minutes' grace). The other clients rotate the same way with their own
  levers; for box-secrets and box-release a job started in the seconds between Casdoor's
  change and the Secret's fails once and runs again later.
- **Tokens issued with the old secret stay valid until they expire,** 7 days at most
  (`expireInHours`): Casdoor checks the secret only when it issues one, and Lakekeeper,
  workspace-api and central check tokens against the signing key. Count the rotation as
  complete a week later, or replace the box's signing certificate as well.
- **The next casdoor sync restarts Casdoor once,** because `casdoor-init-data` holds the
  client secret and is rendered before step 9.
- **Check:** the seed's log (`kubectl -n fairtier-system logs job/casdoor-seed`) says
  `dlt-oidc rotated (<value>): the new secret works, the old one is refused`, later syncs
  `dlt-oidc: rotation <value> in place` (with a `WARNING:` if Casdoor refuses the
  Secret's value then); afterwards a pipeline runs. A rotation that didn't start leaves `WARNING: ... not started`; one that stopped
  halfway leaves `FATAL:` and a failed seed Job, which retries.

Tested on a local Casdoor 4.29.0: rotation, the old secret refused, a stop before and after
Casdoor's change (the second fails the Job, and the rerun finishes), a second rotation, and
a Secret that no longer works being reported. Not tested on a machine.

<a id="duckflight-client-rotation"></a>
### Rotating DuckFlight's catalog client

`duckflight-iceberg-secrets` is the client of the application `duckflight`: DuckFlight's
main engine (the Console SQL editor) gets its catalog tokens with it, as principal
`oidc~admin/duckflight` (read and write the whole warehouse). Before DuckFlight 0.6.0 any
member could read it through the SQL editor, so a machine that ran an older DuckFlight
while someone was a member who has since left needs it replaced once, after the move to
0.6.0 (platform `docs/runbooks/member-removal.md`, step 2). Nothing else reads it: Rill
has `rill-iceberg-secrets`, DuckFlight's read-only engine `duckflight-readonly-iceberg-secrets`.

`duckflightIcebergRotation` in [casdoor/values.yaml](./charts/casdoor/values.yaml) is the
same lever as `dltOidcRotation` above, run by the same function in step 9 of the seed: a
value that differs from the Secret's annotation `fairtier.com/rotation` gives the
application a new client secret, writes it into the Secret and restarts
`deployment/duckflight`, which reads its client from files at startup only (the chart
mounts the Secret; a mounted file that changes is not read again). Everything said above
holds for it too: the `next` key, a run that stops halfway failing the Job, one that
cannot start only warning, the Casdoor restart on the next sync, tokens of the old secret
valid up to 7 days. Empty, the default, never rotates; each lever runs on its own, and
either one stopping halfway fails the Job once both have run.

- **The gap:** DuckFlight's restart ends the queries running then (the editor shows an
  error; run it again).
- **Check:** the seed's log says `duckflight-iceberg-secrets rotated (<value>): the new
  secret works, the old one is refused` and `deployment/duckflight restarted for the new
  duckflight-iceberg-secrets`, later syncs `duckflight-iceberg-secrets: rotation <value>
  in place`; the new DuckFlight pod is ready and the SQL editor runs a query on a lake
  table.

Both levers post only the application's key and the new secret to Casdoor
(`{owner, name, organization, clientSecret}`, `columns=clientSecret`) and require Casdoor's
`Affected`: Casdoor 4.29 writes every non-empty field of the body, so a fuller one would
write back what another writer changed in the meantime.

Tested 2026-12-27 on local k3s with Casdoor 4.29.0, this chart, DuckFlight chart 0.0.23 /
image 0.6.4 with `charts/duckflight/values.yaml`, Lakekeeper 0.12.4 and MinIO: the rotation
(new secret issues a token, the old one gets 401 `invalid_client`, DuckFlight restarted
and read and wrote a lake table afterwards), a rerun with the same value (in place, no
restart), a stop before Casdoor's change and one after it (both finished by the next
run), and a `dlt-oidc` rotation through the shared function; the applications kept their
cert, redirect URIs, tags, grant types and token lifetime. Not covered locally: Lakekeeper
checking the tokens (it ran without authentication there; the rotation does not change
the signing key it checks against), and a machine.

<a id="rotating-duckflights-logins"></a>
### Rotating DuckFlight's logins

`duckflight-auth-secrets` holds DuckFlight's static token (`auth-tokens`, the one
workspace-api uses for the Console's SQL, read as `WORKSPACE_DUCKFLIGHT_AUTH_TOKEN`) and its
Basic login (`basic-username`, `basic-password`, and the same pair as `user:password` in
`auth-users`), the one a person gives Excel, Power BI or another BI tool. DuckFlight mounts
the Secret as files (`auth.existingSecret`). The Basic user is read-only on every
machine ([values.yaml](./charts/duckflight/values.yaml) `readOnly.users`): its queries
run on the read-only engine, SELECT only, with a catalog client that may only read.
The static token keeps the main engine, which writes. Until 2026-12-27 this came with
`mcpEnabled`, and with that off the Basic login wrote. DuckFlight therefore refuses to start
on every machine, not only with `mcpEnabled` on, if `auth-users` has no `duckflight_user`
(an adopted Secret whose Basic login has another name or is incomplete): the hook's
`WARNING:` about it means the pod will crash-loop until the Secret is fixed.
The engine's buffers come out of DuckFlight's `resources.memoryLimit` (55%, a quarter of it
for this engine), so on every machine the editor's engine has 633MiB of the 1536Mi limit,
where a machine without agent access used to give it 921MiB. Tested 2026-12-27 on local k3s
with DuckFlight chart 0.0.23 / image 0.6.4 and these values, `mcpEnabled` off and on, against
Lakekeeper 0.12.4 and MinIO: the read-only engine boots
(`duckflight_read_only_available` 1) and signs in as `duckflight-readonly`; the Basic login
reads a lake table at 211MiB and is refused `INSERT`, `CREATE`, `DROP`, `COPY` and file
reads; the static token writes at 633MiB; with `mcpEnabled` on the agent token reads and is
refused as well. Not covered locally: Casdoor (a stub issued the tokens) and Lakekeeper's
authorization (it allowed everything there, so the reader grant of catalog-access was not
exercised).

[auth/](./charts/duckflight/auth/) owns the Secret. Argo CD renders it without data, never
prunes or deletes it (`Prune=false,Delete=false`), and a wave -1 Sync hook fills what is
empty: a 64-character hex token, and the Basic login all at once (user `duckflight_user`,
32 random characters). That is how every machine created since cloud-init stopped writing
the Secret (2026-12-27) gets it. It never overwrites a value, so an older machine, whose
Secret cloud-init wrote, keeps it as it is; an incomplete Basic login is left alone with a
`WARNING:`. That adoption holds because this Application applies on the client side: Argo CD removes only
keys an earlier apply of its own set, and it never set these.

`authRotation` in [duckflight/values.yaml](./charts/duckflight/values.yaml) rotates them: on
the first sync of a commit where the value differs from the Secret's annotation
`fairtier.com/rotation`, the hook writes a new token and Basic password (the user keeps its
name, and any other entry in `auth-users` stays), restarts `deployment/duckflight` and
`deployment/workspace-api`, which read them at startup, and sets the annotation. The new
values are written with `fairtier.com/rotation-pending`, so a hook that stops before the
restarts finishes on the next run without making other values. The lever is also the
rendered Secret's annotation `fairtier.com/rotation-requested`, which is what makes a commit
that only moves it OutOfSync: a change inside a hook alone starts no sync. A machine whose
values the hook creates counts as rotated. To rotate again, set a new value (a date) and
move the pin; empty never rotates.

- **Keep the lever set while a machine still holds provisioning-day values:** only a
  machine created before cloud-init stopped writing it (2026-12-27) has such a Secret, and it counts as not
  rotated only while `authRotation` is non-empty. Setting the lever back to empty before
  every such machine has synced a rotation leaves it on the values the platform once
  knew. A machine created since needs no rotation, lever or not: the hook made its
  values, and they were never anywhere else.
- **On an older machine, a k3s restart undoes it while cloud-init's manifest is live:**
  k3s re-applies `fairtier-bootstrap.yaml` at every start until
  [bootstrap-retire](#cloud-init-drift) has written its `.skip`, and on a machine created
  before then that manifest still carries the provisioning-day values, which would
  go back under an annotation that says rotated. Before moving such a machine's channel
  to a rotation, check
  `ls /var/lib/rancher/k3s/server/manifests/fairtier-bootstrap.yaml.skip` on it. A
  machine created since has no copy in that manifest, so a restart leaves the Secret
  alone. To tell which kind a machine is (one created on 2026-12-27 can be either),
  `grep -c duckflight-auth-secrets /var/lib/rancher/k3s/server/manifests/fairtier-bootstrap.yaml`
  on it: 0 means no cloud-init copy.
- **The gap:** between the two restarts the Console's SQL fails (workspace-api still holds
  the old token, or DuckFlight does), a minute or two. A running query ends with the
  DuckFlight pod.
- **Everyone with the Basic login is logged out for good:** the new password is only in
  the Secret. Give it to them:
  `kubectl -n fairtier-system get secret duckflight-auth-secrets -o jsonpath='{.data.basic-password}' | base64 -d`.
- **Check:** the hook's log (`kubectl -n fairtier-system logs job/duckflight-auth`) says
  `rotation <value> done`, later syncs `rotation <value> in place`; both Deployments have
  rolled out, the Console's SQL editor runs a query, and the old token is refused.
- **Rotation keeps one token:** `auth-tokens` gets a single new one; extra tokens a
  self-hosted install added there are dropped (other users in `auth-users` stay).
- **Rollback:** no value of `authRotation` brings old values back: any other non-empty
  value rotates again, and empty only stops rotating. To return to an earlier token, write
  it into the Secret by hand and restart both Deployments.

## Fleet telemetry (Alloy → central)

The fleet-ops observability floor:
Grafana Alloy ([observability/](./charts/observability/), chart `grafana/alloy`
1.12.1) pushes **outbound-only** to
`https://ingest.<baseDomain>`
(the box sends basic auth, which the gateway matches as an Envoy
`apiKeyAuth` exact-value key):

- **Logs**: every pod on the box → central Loki, tenant (`X-Scope-OrgID`)
  = the customer slug — same tenant convention as the shared substrate, so
  the customer-erasure procedure applies unchanged.
- **Metrics** → central Prometheus `remote_write`, external labels
  `customer=<slug>, fleet=box`: node metrics (embedded node_exporter),
  **`argocd_app_info`** (per-app sync/health — the fleet-rollout feedback,
  Fable review #6), cert-manager expiry, kubelet cadvisor, and
  **PostgreSQL** (see below). A keep-list in
  the [River config](./charts/observability/config/templates/configmap.yaml)
  bounds it to ~O(100) series per box; it must stay a superset of what the
  `fleet-box` alert rules query
  (`BoxGoneSilent`, `BoxArgoAppOutOfSync`/`Unhealthy`, `BoxDiskLow`,
  `BoxCertExpiringSoon`, `BoxBackupStale`, `BoxPostgres*` — evaluated on the
  receiving side, which is not part of this tree). The keep-list also carries
  `box_backup_last_success_timestamp_seconds` (the nightly-backup heartbeat,
  see [Backups](#backups)), scraped by node_exporter's textfile collector.
- **Traces**: dropped (v1) on this path — there is no central trace route.
  The local OTLP `:4317` receiver exists only so DuckFlight's exporter
  endpoint (`alloy.observability.svc:4317`) resolves. They had a
  destination while the Better Stack flag below was on.

Credential chain: cloud-init stages Secret `alloy-ingest-auth`
(ns `observability`, username = slug); the same credential is aggregated —
as the exact `Basic <base64(slug:password)>` header value, keyed by slug —
into the central `alloy-ingest-keys` Secret on every worker apply. Rotation is create-time-frozen (pull-agent
territory, like the other centrally-known credentials). Tenant binding:
the gateway stamps the authenticated slug over `X-Scope-OrgID`
(`forwardClientIDHeader`), so a compromised box cannot push LOGS into
another tenant (`platform` is additionally dead-ended at the route).
Metrics are bound one step further in, because their `customer` label rides
inside the remote-write payload, which the gateway does not parse: the
receiving side checks the same credential on each push, then overwrites the
`customer` and `fleet` labels of every series with the box's own
(`customer=<slug>`, `fleet=box`) whatever the payload said, and counts the
series it had to correct. A misconfigured box is corrected rather than
refused, so it keeps reporting; a correction raises an alert. So a box cannot
push metrics as another customer. The rest of a series (its name and other
labels) stays the box's to choose, so to keep a box from passing its series
off as the operator's own cluster, the receiving side's rules about boxes
select `fleet="box"`, its rules about its own cluster select series with no
`fleet` label, and the monitoring stack's stock rules group by `fleet`. What
remains is in those stock rules that test one series at a time or a series'
absence: a forged look-alike can fire the first kind (labelled with the box's
own `customer`) or satisfy the second. The external labels stay in the Alloy
config all the same: a self-hosted receiver without that step still gets the
right ones from an honest box. Each box also has its own push-rate budget
there, so one box catching up cannot starve the others.

What Alloy may do on the box is as narrow as the config allows: through the
API server it lists pods and nodes only (no Secrets, no ConfigMaps, no
`nodes/proxy`; the cadvisor scrape goes to the kubelet directly, as
`nodes/metrics`), its container runs as root with no capabilities (the pod
logs are root's files), the host mounts are read-only, and only DuckFlight
may connect to it ([who may connect](#ingress-policies)). A config change
that adds a `remote.kubernetes.*`, `loki.source.kubernetes` or similar
component also adds its rule to `rbac` in
[observability/values.yaml](./charts/observability/values.yaml).

### Better Stack, in parallel (evaluation, 2026-08-15 to 2026-12-11, now off)

**Off since 2026-12-11.** `betterstack.enabled` is `false` and the central
side mints no source for a box any more: a box's logs and metrics go to the
central Loki and Prometheus only, both in the EU. Two things ended it. The
vendor stopped offering an EU data region for new sources on our account, so
every new box failed while its source was being created, and the account was
over its plan's quota and dropping data anyway. A box provisioned earlier may
still hold an old `betterstack-telemetry` Secret in `observability`;
box-secrets never deletes a Secret, and with the flag off nothing reads it, so
it is inert. Deleting it by hand is safe.

What follows is the evaluation as it was built, kept for the reasoning.

Behind `betterstack.enabled` in
[observability/config/values.yaml](./charts/observability/config/values.yaml), the
same three signals also go **direct** to a Better Stack Telemetry source that
belongs to this box alone — logs through an `otelcol.receiver.loki` bridge,
metrics as a second `remote_write` endpoint carrying the identical keep-list,
and traces to a real destination instead of the blackhole. Nothing above
changes: the central push is untouched whether the flag is on or off, which is
the point of running the two side by side before deciding anything.

Alloy's own log goes to the central Loki only. Sent to Better Stack too, every
refused export caused another one: with the quota used up, that made 180 log
lines a second and used Alloy's whole CPU limit.

Two properties are worth the duplication. **Direct** means the one path that
still reports when central is down — today every box signal dies with
`ingest.<baseDomain>`, which is precisely the moment we want to see the fleet.
**Per-box** means a source per customer: separable for erasure, and a token
whose disclosure by one box cannot touch another's data. A shared fleet token
on a machine the customer controls would be the opposite.

The credentials (source token + per-source ingesting host) arrive through
[box-secrets/](./charts/box-secrets/) as Secret `betterstack-telemetry` in
`observability` — **not** cloud-init, because a source token has to be
rotatable. That ordering is the rollout: the Secret ships unconditionally and
lands first, and only once it is confirmed on the canary is the flag flipped.
Until then the Alloy volume is `optional: true` and simply empty.

**This was the day-2 channel's first real use, and it worked end to end
without anyone touching the box.** CI had already bumped `MODULE_REVISION_VM`;
the worker enqueued a drift intent on boot; the apply minted
`logtail_source.box`; the worker published the pair into `box_secrets`; the
box-secrets Job fetched them and wrote the Secret. No reprovision, no
cloud-init edit, no SSH — which is exactly what the cloud-init channel could
not do.

Verified on the canary box against that box's own Better Stack source, read
over the Query API: metrics and logs flowing within a minute of the config
reload, and 38 spans from a `telemetrygen` push at the box Alloy's `:4317` —
the traces path specifically, because that is the one the 2026-07-17 regression
left unwired while logs and metrics looked fine.

One rollout gotcha: two ArgoCD apps on the box did not notice the new
commit on their own and needed
`kubectl -n argocd annotate application <name> argocd.argoproj.io/refresh=hard
--overwrite`. A push is not a deploy until the app's `status.sync.revision`
says so.

### PostgreSQL metrics

The box's single PostgreSQL backs Casdoor, OpenFGA, Lakekeeper's catalog,
Gitea (the box's source of truth) and pipeline run state — so `pg_up` is the
closest thing the fleet has to a box-is-usable signal.
[prometheus-community/postgres_exporter](https://github.com/prometheus-community/postgres_exporter)
**v0.20.1** runs as a sidecar in the postgres pod
([postgres/statefulset.yaml](./charts/postgres/statefulset.yaml), public image on
quay.io — boxes have no pull secret), same shape as the shared cluster:
it connects over `localhost`, so the superuser credential stays in the pod
that already mounts it, and `pg_up 0` can only mean the database — not the
network.

There is no prometheus-operator on a box, so Alloy scrapes the **pod IP**
(`:9187`) via pod discovery scoped to `stackNamespace`, relabelling
`namespace`/`pod` so the series match what the cluster's ServiceMonitor
produces and one Grafana dashboard renders both.

Nine hand-picked `pg_*` metrics are on the keep-list, each costing ~9 series
(one per database), with `template0`/`template1` dropped by a second relabel.
Two families are pointedly **excluded**: `pg_settings_*` is 270 static config
series, and `pg_stat_activity_*` carries `application_name`/`usename`/
`wait_event` labels that are unbounded by construction. `pg_settings_max_connections`
is named individually because `BoxPostgresConnectionsHigh` needs the
denominator. Alerts: `BoxPostgresDown`, `BoxPostgresConnectionsHigh`,
`BoxPostgresDeadlocks`.

### Legacy-box migration: alloy-ingest-auth

Boxes provisioned before 2026-07-17 never ran the amended cloud-init, so
the Alloy pod sits in `ContainerCreating` (missing Secret) until this
one-time step. Do it **after** the sync lands the real observability app
(hit live on the canary box: the pre-2026-07-17 observability *stub* app owned the
`observability` Namespace object, so the first sync of the real app pruned
the namespace — deleting a pre-staged Secret with it). The password
already exists in that box's own per-customer Terraform state after its first
post-amendment reconcile (the `random_password` is created even though
cloud-init won't deliver it):

Step 1 is to read that box's `alloy_ingest` password out of its own
per-customer Terraform state — an operator-side step against private
infrastructure, not something this repo describes.
Step 2 puts it on the box:

```bash
# ns observability exists once the sync lands — create it first if
# racing ahead of the sync:
kubectl create namespace observability --dry-run=client -o yaml | kubectl apply -f -
kubectl -n observability create secret generic alloy-ingest-auth \
  --from-literal=username=<slug> --from-literal=password='<value>'
```

Canary verification: alloy DaemonSet pod Ready; DuckFlight logs
stop showing OTLP export errors; on the receiving Grafana, Loki tenant
`<slug>` shows box pod logs and Prometheus has
`up{customer="<slug>",fleet="box"}` + `argocd_app_info` per app; the
`fleet-box` alert group is present and green; unauthenticated
`curl -s -o /dev/null -w '%{http_code}' https://ingest.fairtier.com/api/v1/write`
→ 401. ✅ Ran end-to-end on the canary box 2026-07-19 (all checks green).

### Legacy-box migration: node-exporter textfile dir

Boxes provisioned before the backup-heartbeat landed (2026-07-19) never ran
the amended cloud-init, so `/var/lib/node-exporter/textfile` does not exist
(or is root-owned) and the non-root backup pod can't write its heartbeat →
`BoxBackupStale` would never clear. One-time step over ops SSH (the same
world-writable perms cloud-init now applies on new boxes):

```bash
ssh root@<box> 'install -d -m 1777 /var/lib/node-exporter/textfile'
```

The next nightly (or a manual `kubectl -n fairtier-system create job
--from=cronjob/box-backup box-backup-now`) then writes the `.prom` file and
the metric appears in central Prometheus within a scrape cycle. Done on the
canary box 2026-07-19.

<a id="legacy-box-migration-node-memory-floor"></a>
### Legacy-box migration: node memory floor

Boxes provisioned before 2026-08-10 have no
`/etc/rancher/k3s/config.yaml`, so they run with allocatable == capacity and
no memory eviction signal (see [the floor](#node-memory-floor)).

**Order matters: roll the request rebalance first.** The floor cuts
allocatable from 3819Mi to ~2851Mi, and a box whose requests still total
3070Mi will keep every running pod but put the next one to restart into
`Pending`. Verify the sync has landed the trims — `kubectl describe node`,
Allocated resources ≈ 2.4Gi / ~1.0 CPU — *then*:

```bash
ssh root@<box>
install -d -m 0755 /etc/rancher/k3s
cat > /etc/rancher/k3s/config.yaml <<'EOF'
kubelet-arg:
  - "system-reserved=cpu=100m,memory=128Mi"
  - "kube-reserved=cpu=250m,memory=640Mi"
  - "eviction-hard=memory.available<200Mi,nodefs.available<5%,imagefs.available<5%"
  - "eviction-minimum-reclaim=memory.available=100Mi,nodefs.available=10%,imagefs.available=10%"
EOF
chmod 0600 /etc/rancher/k3s/config.yaml
systemctl restart k3s          # control-plane blip; workloads keep running
```

Verification — allocatable is now below capacity, and the kubelet has a
memory signal to act on:

```bash
kubectl get node -o jsonpath='{.items[0].status.allocatable.memory}{"\n"}'   # 2920340Ki (2852Mi), was == capacity
kubectl get --raw "/api/v1/nodes/$(kubectl get node -o name | cut -d/ -f2)/proxy/configz" |
  jq '.kubeletconfig | {evictionHard, kubeReserved, systemReserved}'
kubectl describe node | sed -n '/Allocated resources/,/^Events/p'   # requests < allocatable
```

Rollback is `rm /etc/rancher/k3s/config.yaml && systemctl restart k3s`.

**Done on the canary box 2026-08-10**: allocatable 3819Mi → 2852Mi (`2920340Ki`) and
2 → 1650m CPU, `evictionHard` now
`{memory.available: 200Mi, imagefs.available: 5%, nodefs.available: 5%}`.
Requests 2382Mi of 2852Mi at rest (2446Mi while the quarter-hourly sync
CronJobs run), no pod Pending, no eviction. Restarting k3s surfaced the
cloud-init drift below — read it before restarting k3s on any other legacy
box.

<a id="cloud-init-drift"></a>
<a id="legacy-box-migration-argocd-qos"></a>
### cloud-init drift: every bootstrap manifest is a second writer

**k3s applies `/var/lib/rancher/k3s/server/manifests` at every k3s start,
not just the first** ([k3s docs](https://docs.k3s.io/installation/packaged-components):
applied "both on startup and when the file is changed on disk"). Read that
together with `user_data` being immutable — `ignore_changes`, because
changing it would replace the server — and every object cloud-init delivers
has two writers: a frozen one that fires at each boot, including the nightly
unattended-upgrades reboot, and the GitOps one that owns it day-2. The frozen
one runs last.

Seen on the canary box 2026-08-10 (provisioned 33 days before `439cf88`): one
`systemctl restart k3s` re-applied the provisioning-day
`fairtier-argocd.yaml` over the ArgoCD-owned `HelmChart` CR, the
helm-controller re-rendered from the old values, and all five ArgoCD pods
came back **BestEffort** — `oom_score_adj=1000`, the exact condition
`439cf88` fixed. **The flap does not self-correct** — that part was
observed: ArgoCD self-healed the CR and the pods stayed BestEffort anyway.
The mechanism is inferred, not proven: the helm-controller appears to decide
whether to re-render by comparing the install Job's spec rather than cluster
state, so a revert-then-selfHeal round trip returns the CR to the value the
existing Job was already built from, it sees no change, and the intermediate
render stays live. Recovery is to force the install Job to re-run:

```bash
kubectl -n kube-system delete job helm-install-argo-cd   # controller recreates it
kubectl -n argocd get pods -o custom-columns=N:.metadata.name,QOS:.status.qosClass
```

ArgoCD's QoS was only the instance that surfaced. The same mechanism sat
under the repo deploy token (rotate it and the next reboot restores the old
one — the problem publishing this tree dissolves outright),
the pinned ref (move a box and the reboot moves it back) and the nine
contract Secrets (rotation reverts). **Two fixes ship for it, and they are
structural, not per-box:**

1. **The ArgoCD values moved to a
   [`HelmChartConfig`](./charts/argocd/templates/helmchartconfig.yaml).** The k3s
   helm-controller passes it to helm as an *additional* value file, so it is
   merged over whatever the frozen `HelmChart` carries — and nothing in
   cloud-init writes a `HelmChartConfig`, so it has exactly one writer. This
   arrives on every box through the GitOps sync, needs no SSH, and retires
   the "keep both in step" mirror rule for values. It does **not** cover
   `version` (a spec field, not values), and per-key merging means *removing*
   a key here does not remove it from the frozen copy — override it with the
   chart default instead.
2. **[bootstrap-retire/](./charts/bootstrap-retire/)** writes a k3s `.skip` sentinel
   beside each cloud-init manifest once that file's GitOps twin exists,
   which retires the second writer permanently. `.skip` is non-destructive
   by design — per the k3s docs, creating one after an addon is deployed
   "will not remove or otherwise modify it or the resources it created", and
   only the file's existence matters. A Sync-hook Job runs it at every sync
   of that app (so one rollout retires the fleet) and a daily CronJob at
   02:07 covers a box whose guards were not yet satisfied then, ahead of the
   03:30 reboot window.

Order matters and is enforced structurally, not by hand: the sentinel for
`fairtier-argocd.yaml` is only written once the `HelmChartConfig` exists, so
a box can never be left skipping the file while its values are whatever the
last render produced.

What retirement costs, deliberately: those objects stop being re-created
from cloud-init. Deleting the `box-root` Application or the `fairtier-repo`
Secret becomes recoverable only over SSH — and that is the trade that makes
rotation, pin moves and values fixes survive a reboot. Undo on a box is
`rm /var/lib/rancher/k3s/server/manifests/<file>.skip`.

**The canary box, 2026-08-10** (before either fix): the on-disk manifest was brought
into step with the chart by hand (backup at
`/root/fairtier-argocd.yaml.bak-20260810`) and the pods came back Burstable.
That was one box, by hand, over SSH, per change — the reason both fixes
above exist. The manual edit stays harmless afterwards: the sentinel simply
stops the file being applied again.

**The general rule:** a "MIRRORS … keep both in step" comment keeps *new*
boxes correct and does nothing for boxes already running. Any object
delivered by cloud-init needs either a day-2 owner that outranks it (fix 1)
or the file retired (fix 2) — otherwise a change to it survives only until
the box next reboots.

## Backups

Nightly CronJob `box-backup` ([backup/](./charts/backup/), 02:41 UTC — after
iceberg-maintenance at 01:17, before the 03:30 reboot window) writes
everything stateful on the box into **the customer's own bucket** (Secret
`fairtier-storage` — per-customer R2 by default, BYOS otherwise), so the backup doubles as the portability
story:

```
s3://<bucket>/backups/
├── postgres/<db>/postgres_<db>_<ts>.sql.gz   # every non-template database
└── gitea/gitea_data_<ts>.tar.gz              # /var/lib/gitea: repos (dbt,
    gitea/gitea_config_<ts>.tar.gz            #   Rill, dlt state) + LFS
                                              # /etc/gitea: app.ini incl.
                                              #   autogenerated secrets
```

The dump covers every database, so `workspace_api` rides along — but its
credential columns are encrypted with the box-only key in Secret
`workspace-api-crypto` ([workspace-api seed
Job](./charts/workspace-api/templates/seed-job.yaml)). A restore onto a *fresh*
box therefore needs that Secret carried over too, or the pipeline source
credentials and dbt git credentials in the dump are unreadable
([RESTORE.md, step 5](./RESTORE.md#5-the-encryption-key)). There is no central
copy — that is the point.

Retention 7 days ([values.yaml](./charts/backup/values.yaml)), matching the
platform postgres-backup and the Iceberg time-travel window. The clean-up
deletes only files with exactly the names above and leaves everything else in
`backups/` alone. That matters because dlt writes each dataset to
`s3://<bucket>/<dataset>/<table>/`: a dataset called `backups` shares this
folder, and an Iceberg table loses data as soon as its older files are deleted.
A `retentionDays` that is not a whole number from 1 up fails the job after the
upload, with nothing deleted.

**A machine rebuilt on an existing bucket doesn't delete the backups of the one
before it.** They may be the only copy of what you want to restore. They stay
for 90 days (`earlierMachineDays`), counted from the day the new machine's
Postgres was created. Then the next nightly run deletes them.

- A backup belongs to an earlier machine if the file is older than this
  machine's Postgres. Postgres records when it was created. A stack
  upgrade, a reboot or loading a dump doesn't change that, so there is no marker
  to lose and nothing is moved. An empty Postgres volume on the same machine, as
  after a major Postgres upgrade by dump and load, counts as a new machine, so
  the backups from before are kept too.
- If the job can't read that date, it uploads the new backup, deletes nothing
  and fails.
- Each rebuild starts the 90 days again for everything older than it.
- The date of a file is the older of its modification time and the time in its
  name, so a backup you copied into the bucket yourself doesn't count as new.
- If the machine's clock was wrong when Postgres was created, the line between
  the two machines is wrong as well. Check it in the job's first log.
- A new Gitea volume beside a Postgres that stayed doesn't count as a new
  machine, so the old Gitea files go after 7 days. Copy them away first.
- Moving the pin to a commit without this rule brings back 7 days for everything.

The kept files hold personal data, like every backup. The job's log names the
day until which they stay. Once you have restored and checked the data, you can
delete them earlier, by name. They are in `backups/` with the others, so
whoever deletes the bucket deletes them too.

Iceberg data
is deliberately **not** copied — it already lives in the bucket; snapshot
expiry (7 days) is its oops-window, and bucket-level disaster recovery
remains the documented RPO gap.

**Failure visibility** — a nightly that fails is no longer silent (the
2026-07-19 incident went unnoticed ~15h). On a fully successful upload the
job writes a freshness heartbeat
`box_backup_last_success_timestamp_seconds` (epoch) to the host
node_exporter textfile dir `/var/lib/node-exporter/textfile`, which the box
Alloy scrapes (via its `/host/root` mount) and remote-writes to central
Prometheus; the central `BoxBackupStale` alert fires when the newest
success is >26h old. The dir is created world-writable (`1777`) by
cloud-init so the non-root (uid 1000) backup pod can write it — existing
boxes need the [one-time mkdir](#legacy-box-migration-node-exporter-textfile-dir).
That mode is a deliberate accepted cost, not an oversight: anything running
on the box can therefore write a `.prom` file and forge this box's own
freshness metric. The box is single-tenant and everything on it already runs
for one customer, so the only thing forgeable is that customer's view of
their own backup — narrow the mode to the uid instead if a box ever runs
workloads that are not ours.

Coverage map — why this set is complete: box Postgres holds Casdoor,
OpenFGA, Lakekeeper (all warehouse/table metadata) and Gitea's DB; the
Gitea data PVC holds the hosted repos, which are the durable home of the
dbt project, the Rill project, and dlt execution state (the Rill/dlt PVCs
are restorable clones of those repos); the Gitea config PVC holds
`app.ini`, whose autogenerated `INTERNAL_TOKEN`/JWT secrets must match the
DB dump for existing tokens to survive a restore. Every other database in
the box Postgres (a customer's own source database, say) is dumped too and
restored with the rest; PostgreSQL roles are not, so a database owned by a
role of the customer's needs that role made again first. Dumps are per-database
transaction-consistent; the Gitea tar is taken live (nightly, refs update
atomically — an in-flight push at 02:41 is the accepted worst case).

**Restore**: [RESTORE.md](./RESTORE.md) has every step for a machine that is
gone, from choosing the night to entering the passwords again. Don't load a dump
with a plain `gunzip | psql` into a database that a service has already used. The
tables exist, the rows are refused, and `psql` still exits with 0.

## Hand-validation checklist

Known assumptions to verify before productizing. There is **no throwaway VM**
(Hetzner server shortage — the one
live box is all we have, and it must never be recreated), so validation
happens **in place**: move the live box's pin forward and check each
item there. A few behaviors only exercise on a first boot; those are parked
under "at next provision" and checked whenever the next box is created for
a real reason.

### In place, on the live box (canary rollout)

Status legend (against the live canary box): **✅ provably done** — recorded
in-place canary validation (dated) or de-facto by the box operating; **🟡
partially done** — mechanism proven, residual noted in-line; **unmarked** =
still needs an explicit check.

- ✅ **`bootstrap-retire` writes its three sentinels, and they hold across a
  k3s restart** — the check the 2026-08-10 incident failed
  ([cloud-init drift](#cloud-init-drift)). **Canary roll 2026-08-10 23:31Z
  (`4ebafc0a`), restart test 23:39:57Z:**
  - The **`HelmChartConfig` takes over cleanly, with no churn.** The CR's own
    `valuesContent` is now empty and Secret `chart-values-argo-cd` carries
    ours under `HelmChartConfigValuesContent`; the rendered specs are
    unchanged (controller `50m/256Mi`, repo-server `livenessProbe`
    `timeoutSeconds: 5`), all five pods still **Burstable**, `0` restarts,
    same pod ages as before the roll. So the merge does apply to a chart k3s
    did not package — the open question at authoring time.
  - The **guard held the ordering by itself.** The hook Job ran at 23:31:38,
    before the `argocd` app had re-polled the branch, and logged
    `fairtier-argocd.yaml: waiting — no HelmChartConfig/argo-cd yet` while
    retiring the other two. The third sentinel followed once the config
    landed (run early, `--from=cronjob/bootstrap-retire`, rather than
    waiting for the 02:07 tick).
  - **The restart is a non-event, which is the whole point.** With all three
    sentinels in place, `systemctl restart k3s` (back Ready in 19s) left the
    ArgoCD pods *untouched* — five Burstable, `0` restarts, still their
    pre-restart start times — the CR's `valuesContent` still empty and
    `version` still `9.5.21`. The proof that k3s skipped the files rather
    than re-applying them: the three `Addon` resources
    (`kubectl -n kube-system get addons.k3s.cattle.io`) came back with
    **byte-identical `resourceVersion`s**, as did ConfigMap `box-config`.
    Nothing the files carry was re-asserted, and nothing they had created
    was removed — the k3s docs' claim about a post-deployment `.skip`,
    confirmed on a real box. Compare with the same restart on
    2026-08-10, which cost five BestEffort pods and a manual
    `delete job helm-install-argo-cd`.
  - Unrelated churn in the same window, for whoever reads the timestamps:
    `01b380be` (box image roll) landed at 23:38 and re-rolled
    rill/dlt-worker/duckflight/workspace-api. Those syncs, not the restart,
    recreated those pods; all 19 apps were Synced+Healthy afterwards.
- ✅ Casdoor honors the `dataSourceName` **environment variable** over the
  empty value in `app.conf` (env-first config lookup).
- ✅ Lakekeeper `migrate` creates/uses OpenFGA store `lakekeeper` when the
  store does not pre-exist (shared path pre-creates it via Terraform).
- ✅ The lakekeeper chart's `service.port: 8080` + backend port `8181`
  combination (copied verbatim from the shared path) exposes the catalog on
  service `lakekeeper:8181`.
- ✅ DuckFlight tolerates the unreachable otel endpoint until Phase-5 Alloy
  lands (traces dropped, queries unaffected).
- ✅ `auth.k8s` bootstrap semantics on the box (worker bootstraps over the
  public URL; the in-cluster audience is box-local).
- ✅ Traefik `IngressRoute` + `scheme: h2c` round-trips FlightSQL gRPC.
- ✅ **The casdoor-seed Job's legacy adoption** — the critical in-place check,
  do it first and watch closely: it must extract the client pairs/admin
  password from the cloud-init `casdoor-init-data`, materialize
  `lakekeeper-oidc`/`web-oidc`/`duckflight-iceberg-secrets`/
  `casdoor-admin-credentials`, and re-render init_data **without changing
  Casdoor's DB objects** (`initDataNewOnly = true` skips existing ones —
  verify against our pinned image). Compare the extracted `lakekeeper-oidc`
  values with the worker's ActualConfig; confirm the casdoor restart (the
  rendered JSON will differ from the legacy bytes, so one restart is
  expected) comes back healthy and logins still work.
- ✅ The gitea-seed Job's assumptions: Casdoor's management API accepts
  `clientId:clientSecret` Basic auth from a seeded org application (the
  `web` app) for `get-application`/`add-application` — if org-scoped apps
  can't create applications, fall back to an org-admin `/api/login`
  session using the credentials in `casdoor-init-data`.
- ✅ The gitea-init Job's assumptions: `gitea migrate` + `gitea admin` CLI work
  DB-direct from a fresh pod (ephemeral emptyDir config), and
  `admin auth add-oauth` reaches the on-box Casdoor discovery URL over the
  public hostname (hairpin through servicelb/Traefik).
- ✅ Casdoor OIDC login to Gitea auto-provisions the user
  (`ALLOW_ONLY_EXTERNAL_REGISTRATION` + `oauth2_client` auto-registration).
  Config verified in place on the box (2026-07-17): app.ini has
  `ALLOW_ONLY_EXTERNAL_REGISTRATION = true`, `ENABLE_AUTO_REGISTRATION = true`,
  `ACCOUNT_LINKING = auto` (since 2026-12-19 `disabled`: `auto` linked a
  login whose nickname or email matched an existing account, the seeded site
  admin included), `USERNAME = nickname`, and the `casdoor` OAuth2
  login source (type 6) is active. Browser round-trip done 2026-07-17: a
  "Sign in with casdoor" login auto-provisioned a real Gitea user
  (`gitea admin user list` now shows `admin` (id 2, non-admin, external)
  alongside the seeded `fairtier-admin`). Note the provisioned account is a
  plain user with no access to `fairtier-admin`'s private repos — so the box
  repos are invisible to a customer's personal Gitea login **by design**
  (repos are platform-managed; customers edit through the Console, not Gitea).
- ⚠️ **Rill's vended-credentials read path** — verified on `v0.87.2`
  (DuckDB 1.5.2); the pin is now `v0.92.2` (DuckDB 1.5.5) and this check
  is **owed on the canary**, because it is the one assertion here that is
  about the image rather than the config. It is the one deliberate delta
  from the (hand-validated) shared-path Rill config: the box ATTACH omits
  `ACCESS_DELEGATION_MODE 'none'` + the static S3 secret and relies on
  Lakekeeper vending temporary R2 credentials, same as box DuckFlight —
  but through the DuckDB/iceberg-extension build *bundled in the Rill
  image*, which is DuckDB 1.5.5 while DuckFlight is on 2.0.1 (DuckFlight
  0.5.0 keeps writing Iceberg format v2, which 1.5.5 should read; not yet
  checked from Rill). The
  0.87 → 0.91 line change DOES move that build, so this is the first time
  the re-check is about new extension code rather than a repackaging.
  Check:
  `SELECT * FROM lk.<ns>.<tbl>` from the Rill UI returns rows. Fallback if
  it can't do vending: re-add the S3 secret to `conn_init_sql` with
  `ACCESS_DELEGATION_MODE 'none'`, sourcing the cloud-init R2 credentials
  already present in `fairtier-system`.
- ✅ oauth2-proxy against Casdoor: OIDC discovery over the public
  `auth.customer-<slug>` hostname (hairpin — gitea-init precedent), issuer
  match (Casdoor `origin` == `--oidc-issuer-url`), login round-trip sets
  the session cookie, and Casdoor's ID token carries the `email` claim
  oauth2-proxy requires. Verified 2026-07-17: Casdoor discovery reports
  `issuer: https://auth.customer-<slug>.fairtier.com` (exactly
  `--oidc-issuer-url`) with `email` in both `scopes_supported` and
  `claims_supported`, and oauth2-proxy is configured
  `--scope=openid profile email`. **Browser round-trip completed 2026-07-17**:
  login lands in the app at `rill.`, `dashboards.`, and `git.`
  customer-`<slug>`. Three seed-side fixes were needed to unblock the callback
  (all now in the casdoor-seed IaC, none by hand): org `languages: ["en"]`
  (a null `languages` crashed the Casdoor login SPA → `/login/oauth/undefined`),
  and the org-admin user gaining `email` + `emailVerified: true` (oauth2-proxy
  rejects a missing/unverified email claim with a callback 500).
- Rill's SSE stream (`/v1/instances/*/sse`) survives oauth2-proxy
  (~1s flush interval) + Traefik — no mid-stream severing (the shared path
  needed an explicit `0s` request timeout on Envoy; Traefik defaults to no
  response timeout).
- 🟡 The rill StatefulSet's PVC + copy-project overlay: a pod restart keeps
  customer-authored dashboards, a ConfigMap change rolls the pod (checksum
  annotation) and the git-managed files win. Mechanism verified 2026-07-17:
  the pod template carries `checksum/rill-project` (a config change flips the
  hash → StatefulSet rolls the pod); the project lives on a `volumeClaimTemplate`
  PVC `project-rill-0` (Bound, survives pod replacement by construction) with
  a `git-restore` init that adopts it; the git tree tracks only `.gitignore` +
  `README.md` while the platform files (`rill.yaml`, `duckdb.yaml`, `.env`) are
  correctly gitignored (copy-project overlay wins), and the git log shows real
  sidecar+remote sync commits (adoption already drilled 2026-07-12). Residual:
  no customer dashboard has been authored yet, so "restart keeps *dashboards*"
  can only be positively shown once one exists (browser).
- ✅ **dbt transformations — hosted repo seed** (validated 2026-07-10):
  the dlt-seed Job created `fairtier-admin/transformations` with the
  starter project intact (Helm-escaped Jinja files byte-identical) and
  Secret `transformations-git` holds a working read-only token (clone
  succeeds, push denied 403). Caught+fixed live: the Secret's name was
  missing from the seed Role's `resourceNames`, so re-syncs mistook
  forbidden-get for absent and rotated the Gitea token out from under
  the Secret — the seed now treats only NotFound as absent.
- ✅ **dbt transformations — run path** (validated 2026-07-10, worker
  0.0.4 + a FairTier API deploy): triggered runs clone at `main`, generate
  profiles.yml, and `dbt build` the starter models into
  `lake.staging`/`lake.marts` **via vended credentials** (no S3 secret in
  the profile). Run report: commit SHA, 2 models + 2 tests, success and
  failure notifications; a deliberately broken model produced a
  credential-free per-model error. Caught+fixed live: dbt needs a
  writable cwd (worker 0.0.4) and an Iceberg-safe table materialization
  (seeded macro — duckdb-iceberg can't RENAME a just-written table nor
  CREATE one dropped in the same transaction).
- 🟡 **Iceberg maintenance CronJob**: trigger a manual run
  (`kubectl create job --from=cronjob/iceberg-maintenance ...`). Check the
  log: a many-small-files dlt table reports `compacted N files`, a
  DuckFlight-mutated table (run an `UPDATE` via the Console SQL editor
  first) reports the merge-on-read skip, and the per-table Casdoor
  client-credentials → Lakekeeper catalog auth works (`dlt-oidc` reuse —
  pyiceberg sends its default oauth2 scope; if Casdoor rejects it, set an
  explicit `scope` in the catalog properties). Confirm post-compaction
  `SELECT`s from DuckFlight/Rill still return the same rows. Every table
  also logs a `snapshot expiry:` outcome (`expired N of M snapshots` or
  `nothing to expire`); after an expiry pass, a time-travel query within
  the 7-day window still works and one older than the window fails.
  (Lakekeeper's own maintenance task queues are enterprise-only — nothing
  to validate on the warehouse.)
- 🟡 **Orphan sweep, on a new box**: the same run ends with
  `N orphan file(s) / X MiB unreachable (0 deleted, mode=dry-run)` — dry-run
  is the correct state for a box that has not been armed, and
  `iceberg_maintenance_orphan_sweep_refused` must be **0** (a refused table
  reports zero orphans, so a non-zero count means that number is blind, not
  clean). Arming the box is a separate, deliberate procedure with its own
  proof — never a side effect of provisioning it.
- ✅ **rill-seed log** shows repo `fairtier-admin/rill` created +
  README/.gitignore seeded + Secret `rill-git` minted (a seed failure before
  `rill-git` leaves the pod
  in `CreateContainerConfigError` — check the seed log first). First boot:
  the `git-restore` init adopts the PVC (`adopted existing directory` in its
  log) with a clean tree — inspect
  `rill-snapshot:8484/debug/sync-status` (`state: in-sync`; today through
  `kubectl port-forward`, see [ingress policies](#ingress-policies)) *before* the
  first autosave and check `git status`-visible strays; anything non-ignored
  left on the PVC gets committed by the first save. Repo existence confirmed
  live 2026-07-17: the box Gitea holds all three platform repos —
  `fairtier-admin/rill`, `fairtier-admin/dlt`, `fairtier-admin/transformations`
  (all private, non-empty, on disk at `/var/lib/gitea/git/repositories/`), and
  `dlt.git` was last written the same day (dlt has run and pushed state).
- 🟡 Rill UI edit → autosave (≤5 min) → commit visible in Gitea; edit a file in
  the Gitea UI → box pulls within `syncInterval` (10s) and Rill hot-reloads
  it.
- 🟡 **Rill viewer (`dashboards.`)** — day-2 on the live box: the re-run seed
  Job logs `rill redirect URIs registered` (Casdoor `rill` app updated in
  place — verify the *editor* login still works after, since the update
  re-stamps the client secret from `rill-oidc`); `rill-viewer-0` Running,
  Certificate `rill-viewer-tls` Ready. Login at `dashboards.customer-<slug>`
  verified 2026-07-17 (viewer oauth2-proxy round-trip completes, same Casdoor
  `rill` client, second redirect URI) and the editor login still works after.
  Residual: no customer dashboard authored yet, so "shows dashboards with **no
  code editor/file tree**" and "an editor-side change lands within autosave
  (≤5 min) + sync (≤15 s)" can only be shown positively once one exists.
  `kubectl top pods`: the second Rill + DuckDB fits the box's memory headroom.
- ✅ **Console Save → immediate publish** — seed Job creates `platform-git`
  and `rill-snapshot-auth` (it logged `… deposited to central` too, until
  split Phase 3E); Certificate `rill-snapshot-tls` Ready. An unauthenticated
  `POST https://rill-snapshot.customer-<slug>…/snapshot.v1.SnapshotService/TriggerSnapshot`
  returns **401**; the Console Save button (Apps view, Rill card) returns
  `created`/`unchanged` and the commit appears in Gitea immediately, on
  `dashboards.` within ~15 s. Requires central to run the migration-0026
  build and the sidecar image `0.2.0` to exist on GHCR (tag `v0.2.0`).
- ✅ Conflict drill on the live box: local UI edit + Gitea edit →
  `/debug/sync-status` reports `dirty`/`diverged`, save returns
  `remote_changed`, and the [runbook](#rill-project-git-sync) recovers.
- ✅ **casdoor-seed day-2 app addition (dlt-worker)** — the first time an
  `initDataApplications` entry is *added* on a live box: the seed mints
  `dlt-oidc`, re-renders init_data (create-only, `initDataNewOnly`),
  restarts casdoor (must come back healthy, **logins still work**), and the
  new audience-change branch restarts lakekeeper. Then verify lakekeeper
  accepts a `dlt-oidc` client-credentials token (audience reload — ranked
  failure #2).
- ✅ **Box-issuer trust end-to-end** (do before the rollout — the FairTier API
  deploys via its own CI): from a laptop, mint a client-credentials token
  from the box Casdoor and POST
  `worker-api.fairtier.com/pipeline.v1.PipelineService/GetPipelineConfigs`
  → 200 for the matching `customerSlug`, `permission_denied` for a foreign
  slug, `unauthenticated` for a garbage token. Non-PipelineService paths on
  that hostname must 404 (health/reflection stay cluster-only).
- ✅ dlt-seed log shows repo `fairtier-admin/dlt` created + README/.gitignore
  seeded + Secret `dlt-git` minted (failure before `dlt-git`/`dlt-oidc`
  leaves the pod in `CreateContainerConfigError` — check the seed logs
  first). `git-restore` adopts the empty PVC; `dlt-snapshot:8484/debug/sync-status`
  reports `in-sync` (today read through `kubectl port-forward`).
- ✅ **dlt writer-grant window** (ranked failure #1): until the platform
  worker's next reconcile registers `oidc~admin/dlt-worker` as warehouse
  writer, pipeline runs 403 on the catalog and report `failed` in the
  Console — trigger a reconcile promptly after the rollout and confirm
  self-heal.
- ✅ dlt E2E: create/trigger a pipeline in the Console → the box worker picks
  it up within `POLL_INTERVAL_SECONDS` (60s) → run `success`, rows counted →
  commit in Gitea `fairtier-admin/dlt` containing **only** `state.json` +
  `schemas/` (no `trace.pickle`, `load/`, `normalize/`). Pod restart keeps
  state (PVC); cursor-reset drill: edit `state.json` in Gitea → box pulls
  within 5m → next run re-loads from the edited cursor. State-sync half
  provably done 2026-07-17: the `/dlt-state` git tree holds exactly
  `.gitignore`, `README.md`, `My File/{state.json,schemas/…}` and
  `jsonplaceholder-posts/{state.json,schemas/…}` — **no** `trace.pickle`,
  `load/`, or `normalize/`; the sidecar is healthy
  (`saved key=main@302975… backend=git`). **Run now proven 2026-07-17**: a
  Console "Run now" on `jsonplaceholder-posts` (`TriggerPipeline`) was picked
  up by the worker in **~20 s** (well under the 60 s poll), ran `success` with
  **110 rows loaded** (100 posts + 10 users — exact), and `ReportPipelineRun`
  advanced the central `lastRunAt` to 21:09 (the count the Console shows). The
  sidecar logged `snapshot unchanged` and correctly committed nothing —
  `append` with no incremental cursor means state is stable run-to-run, so
  `_last_extracted_at` (2026-07-09) does **not** advance; the tracked-set
  discipline is shown instead by the earlier `My File` commit `302975d`
  (stat: only `My File/state.json` + `My File/schemas/my_file.schema.json`).
  **Pull channel proven on the dlt repo 2026-07-17**: editing
  `My File/state.json` in Gitea (a sentinel `_last_extracted_at`) and committing
  to `main` was fast-forward-pulled onto the box in **~170 s** (< the 5 m
  `syncInterval`, clean-tree only) — the box's on-disk state flipped to the
  sentinel and its dlt repo HEAD advanced to the edit commit; reverted after.
  This is the break-glass *pull* direction end-to-end on dlt state (previously
  only inferred from the shared Rill sidecar code). Residual: the cursor-reset
  *reload effect* (edited cursor → different rows load) needs a genuinely
  **incremental** pipeline — **none of the three current pipelines qualify**:
  `jsonplaceholder-posts`/`test` are `rest_api` `append` with no incremental
  hint, and `My File` is `dlt.destinations.filesystem` `append` whose
  `state.json` has **no `sources` block at all** (it re-reads `export.csv`
  every run by design — there is no file cursor to reset). Closing it means
  first creating an incremental pipeline (e.g. jsonplaceholder `/posts`
  incremental on `id`). **Worker incremental bug found + fixed 2026-07-17**:
  an `incremental-posts` pipeline (top-level `incremental.cursor_path: id`)
  loaded all 100 rows and persisted **no `sources` cursor** — the dlt-worker's
  `_build_rest_api_source` only read `incremental` **per-resource**, while
  the FairTier API validates and the Console emits it **top-level**, so it was
  silently dropped and the run was a plain non-incremental append. Fixed in
  `dlt-worker` **0.0.11** (source-level `incremental` applied to every resource,
  per-resource still overrides). Two-step fix worth noting: 0.0.10 first placed
  the incremental at the **resource** level as a `dlt.sources.incremental`
  object, which dlt's rest_api rejects (`EndpointResource received unexpected
  fields {incremental}`) — the 0.0.10 unit tests mocked `rest_api_source` so dlt
  never validated the shape; 0.0.11 puts it as an `IncrementalConfig` **dict
  under `endpoint`** (dlt's actual shape) and adds **unmocked** construction
  tests that would have caught it. **Cursor-reset drill closed 2026-07-18** on
  0.0.11: run 1 → **100 rows**, state.json now carries a real cursor
  (`sources.rest_api.resources.posts.incremental.id.last_value = 100`); run 2 →
  **0 rows** (dlt gates `id > 100`); then editing `last_value` `100 → 50`
  (unique_hashes cleared) in Gitea was fast-forward-pulled onto the box in
  ~220 s and the next run loaded **51 rows** (ids 50–100 — the boundary row is
  included because dlt's incremental start is *closed* (`>=`) and the dedup
  hashes were cleared), re-advancing the cursor to 100. The 0.0.10→0.0.11 box
  roll also proved **pod restart keeps state** (the cursor survived the pod
  replacement on the volumeClaimTemplate PVC). All halves of this item —
  Run-now/row-count, commit discipline, break-glass pull, and the incremental
  cursor-reset differential — are now validated live.
- ✅ **pipelines-as-files Phase 3 — age-credential fresh-pod outage drill**
  (validated 2026-07-19,
  rollout step 4). The
  strong acceptance invariant *fresh process + central down + `.age` present
  ⇒ run fires with file-decrypted credentials* was exercised live on the canary box.
  Setup: `basic-auth-test` (the box's one credentialed pipeline —
  `pipelines/basic-auth-test.credentials.age`, armored age) was given a
  `*/5 * * * *` schedule via the Console (mirrored to the box `pipelines`
  repo, sidecar-pulled in ~30 s). Drill: paused central
  `argocd-application-controller` (sts→0) **and** `platform-api` (deploy→0),
  then deleted `dlt-worker-0` to force a fresh pod with an **empty in-memory
  credential cache**. The fresh pod (13:58:28Z) never once reached
  `worker-api` — every `GetPipelineConfigs`/`ReportPipelineRun` returned
  `503` — so the poll cache stayed empty, leaving the `.age` file as the
  **only** possible credential source. At **14:00:46Z** the local `*/5` cron
  fired from file truth: `Running pipeline: Basic Auth test` →
  `completed: 1 rows loaded` (httpbin `/basic-auth` 200 ⇒ the credential
  decrypted correctly), while `ReportPipelineRun` failed `503` as a clean
  logged error that never touched the run or the loop. Restore: scaled
  `platform-api`→2 and the app-controller→1; the worker flipped back to
  `ready:true` and the next run (**14:20:26Z**, 1 row) reported to central
  with **zero** report failures — history caught up. Confirms the Phase-2
  readiness note holds (a central-outage poll failure keeps the pod
  `NotReady` while files-mode scheduling and age-decryption keep working).
  `POLL_SOURCE_CREDENTIALS=off` shipped on the strength of this drill the same
  day; the drill-only `*/5` schedule on `basic-auth-test` was reverted with it.
- ✅ **Casdoor's `built-in` bootstrap admin is rotated at seed** (2026-07-17).
  Casdoor creates that account itself at first startup, so it pre-exists our
  init_data and `initDataNewOnly` cannot touch it — it needs an explicit
  rotation rather than a seeded value.
  [casdoor-seed](./charts/casdoor/templates/seed-job.yaml) step 5 replaces the
  bootstrap credential with a strong random password persisted in Secret
  `casdoor-builtin-admin` (break-glass only): idempotent (skips once the stored
  password logs in), waits for casdoor to serve (covers a step-3 restart), and
  defers on first boot until casdoor is up. Canary-verified — the seed logged
  `built-in/admin password rotated`, the bootstrap credential no longer
  authenticates, and box apps stayed Healthy. **Check the seed log after any
  casdoor roll:** a deferred or failed rotation logs a `WARNING:` line and the
  Job still exits 0, so it is not visible as a failed sync. **From Casdoor
  4.29.0** a new workspace needs no rotation: Casdoor creates the account
  with the Secret's password (`initAdminPassword`, see
  [Casdoor 3.153.0 → 4.29.0](#casdoor-31530--4290)), and the seed logs
  `already hardened`.
- 🟡 ArgoCD adopting the bootstrap `HelmChart` CR ([argocd/](./charts/argocd/)): the
  k3s deploy controller must not stomp the GitOps-updated CR on k3s
  restart (the manifest file's checksum is unchanged, so it should skip;
  if it does stomp, selfHeal converges back — watch for churn). Then bump
  the pin and watch the helm-controller upgrade ArgoCD in-place.
- ✅ The self-managed root app ([charts/root/templates/root-app.yaml](./charts/root/templates/root-app.yaml)):
  ArgoCD adopts the cloud-init-written `box-root` without a self-prune
  loop, and a chart-side spec change (e.g. a retry tweak) converges.
- ✅ The ensure-databases Job creates the `gitea` database on the live box
  (the other three already exist from initdb).
- ✅ **Backup CronJob** ([backup/](./charts/backup/)) — manual run validated on the
  canary box 2026-07-19: the dump init logged one `dumping <db>` per database +
  `archiving gitea`; the upload's `rclone lsl` listed `postgres/<db>/…sql.gz`
  for every database plus both gitea tars; the second-pod-mounts-the-RWO-Gitea-PVCs
  assumption held on local-path (pod scheduled, no volume-attach wedge);
  `RCLONE_CONFIG_DEST_PROVIDER=Cloudflare` + `no_check_bucket` uploaded with
  the scoped `fairtier-storage` token. The **freshness heartbeat** also
  works: the job wrote `box_backup_last_success_timestamp_seconds` (as uid
  1000 into the `1777` textfile dir) and it reached central Prometheus, where
  `BoxBackupStale` is loaded and `health=ok` (see [Backups](#backups)). The
  read-only restore drill (download a dump + `gunzip -t`, `tar -tzf` both
  gitea tars) was covered by the 2026-07-19 restorability drill.
  **Residual:** after 8+ nights, confirm retention pruned night 1
  (by the older of the file's time and the time in its name).

### At next provision (first-boot-only behavior — no box gets created for this)

- First-sync ordering: cert-manager CRDs vs. `ClusterIssuer`/`Certificate`
  (mitigated by `SkipDryRunOnMissingResource` + retries).
- First-sync wave choreography of the seeds on an empty cluster
  (RBAC −2 → seed −1 → consumers 0, casdoor app before gitea app).
- The casdoor-seed Job from the slim contract: `lakekeeper-oidc` comes from
  cloud-init, everything else is generated, and Casdoor **generates the JWT
  cert** when the init_data cert entry carries no `certificate`/`privateKey`
  (`populateContent()` → `generateRsaKeys`, verified in source v1.99x).

## Related

- [PUBLIC.md](./PUBLIC.md) — what publishing this tree means, and where the
  images come from
- [charts/root/values.yaml](./charts/root/values.yaml) — the fleet-wide version pins and
  feature gates every chart here reads
