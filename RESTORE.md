# Bring a lost workspace back

For a workspace whose machine is gone while its bucket is still there. You build
a new machine on the same bucket and load the last nightly backup into it. These
steps replace everything on the new machine, so use it only while it is empty.

What a backup holds, when it is made and how long it stays:
[ARCHITECTURE.md § Backups](./ARCHITECTURE.md#backups).

## What comes back

| Comes back | Doesn't come back |
|---|---|
| Tables, as they were at the time of the backup | Changes to tables after the backup |
| People, their passwords and permissions, service accounts | Pipeline runs and edits after the backup |
| Pipeline and transformation definitions, schedules, run history | **Passwords and keys of your data sources**, unless you kept the old machine's key ([step 5](#5-the-encryption-key)) |
| All Gitea repositories with their history: dbt, Rill, pipelines, dlt state | Metrics and logs of the old machine |
| Other databases in the workspace's PostgreSQL, such as a source database of your own ([step 3](#3-load-the-databases)) | PostgreSQL roles you made yourself, and their passwords. A database that one of them owns loads only once the role exists again |

These have new values after the restore, because the new machine made its own:

- the client ID of the `console` application. Step 4 copies it in, and the
  console refuses every session from before the restore, so **everyone signs
  in again**;
- the DuckFlight token and password, for BI tools and scripts;
- the client ID and secret of the `lakekeeper` application in Casdoor, for
  programs that open the catalog directly;
- the password of the Casdoor user `admin`, in Secret `casdoor-admin-credentials`.

Service accounts that people made in the console keep their secrets.

## Before you start

- The new machine has the **same workspace name, the same domain and the same
  bucket** as the old one, and runs the same release of this repository or a
  newer one. An older release can't read the database of a newer one.
- `kubectl -n argocd get applications` shows everything `Synced` and `Healthy`.
  Only `dlt` may say `Progressing`. It waits for the workspace's first pipeline.
  The steps need what the new machine made on its first start.
- The old machine is off and stays off. Two machines must never write to one
  bucket.
- You run the commands as `root` on the new machine, in one `bash` session, from
  top to bottom, one block at a time. Don't go on after an error. The steps build
  on each other, and a later one would hide it.
- The machine has no `jq`. The blocks here don't use it on the machine itself;
  the one that needs it runs it inside a pod. Keep it that way if you add a
  command of your own.

```bash
set -uo pipefail
kf() { kubectl -n fairtier-system "$@"; }

echo "This machine: $(hostname)"
root() { kubectl -n argocd get application box-root -o jsonpath="{.spec.source.helm.parameters[?(@.name=='$1')].value}"; }
echo "Its workspace: https://console.customer-$(root slug).$(root baseDomain)"
```

**Compare both lines with the machine and the workspace you want to restore.**
From here on you stop services and replace data. Don't go on if one of them is
wrong or missing.

To give up before step 3, when no data has changed yet, run
`kf delete pod restore --ignore-not-found` and then the first block of step 7.

In a new shell, set these again: the first two lines above, `bucket` and `pg`
from step 2 (the line that starts with `bucket`, and the two that start
`pg()`), and `BACKUP`.

## 1. Stop everything except PostgreSQL

Argo CD goes first. It would start the others again. The scheduled jobs are
suspended, so that no backup or table maintenance runs in between.

```bash
kubectl -n argocd scale statefulset argo-cd-argocd-application-controller --replicas=0
kubectl -n argocd wait --for=delete pod/argo-cd-argocd-application-controller-0 --timeout=120s

for c in $(kf get cronjobs -o name); do kf patch "$c" -p '{"spec":{"suspend":true}}'; done
for a in $(kf get deployments,statefulsets -o name | grep -v '^statefulset.apps/postgresql$'); do
  kf scale "$a" --replicas=0
done
while kf get pods --no-headers | grep -vE '^postgresql-0 |Completed|Error'; do sleep 5; done
echo stopped
```

It lists the pods that are still stopping and ends with `stopped`. If it doesn't
end within five minutes, look at the pod it names. A service that still runs
keeps its database open, and step 3 refuses.

## 2. Choose the backup

This starts a pod with access to the bucket, to PostgreSQL and to Gitea's files.

```bash
kf apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: restore
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, fsGroup: 1000}
  containers:
    - name: bucket
      image: ghcr.io/rclone/rclone:1.75.1
      command: ["sleep", "86400"]
      env:
        - {name: RCLONE_CONFIG_SRC_TYPE, value: s3}
        - {name: RCLONE_CONFIG_SRC_PROVIDER, value: Cloudflare} # as in charts/backup/values.yaml
        - {name: RCLONE_CONFIG, value: /work/rclone.conf}
        - {name: RCLONE_CONFIG_SRC_ENDPOINT, valueFrom: {secretKeyRef: {name: fairtier-storage, key: s3Endpoint}}}
        - {name: RCLONE_CONFIG_SRC_REGION, valueFrom: {secretKeyRef: {name: fairtier-storage, key: s3Region}}}
        - {name: RCLONE_CONFIG_SRC_ACCESS_KEY_ID, valueFrom: {secretKeyRef: {name: fairtier-storage, key: s3AccessKeyId}}}
        - {name: RCLONE_CONFIG_SRC_SECRET_ACCESS_KEY, valueFrom: {secretKeyRef: {name: fairtier-storage, key: s3SecretAccessKey}}}
        - {name: S3_BUCKET, valueFrom: {secretKeyRef: {name: fairtier-storage, key: s3Bucket}}}
      volumeMounts: [{name: work, mountPath: /work}]
    - name: pg
      image: postgres:17.12-alpine # the server's tag (charts/postgres/statefulset.yaml)
      command: ["sleep", "86400"]
      env:
        - {name: PGHOST, value: postgresql}
        - {name: PGUSER, value: postgres}
        - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: postgres-credentials, key: postgres-password}}}
        # The services' own roles (ARCHITECTURE.md#service-database-roles): steps 3 to 5
        # sign in as them. Optional: a service on its rollback lever has none.
        - {name: PW_casdoor, valueFrom: {secretKeyRef: {name: casdoor-db, key: password, optional: true}}}
        - {name: PW_openfga, valueFrom: {secretKeyRef: {name: openfga-db, key: password, optional: true}}}
        - {name: PW_lakekeeper, valueFrom: {secretKeyRef: {name: lakekeeper-db, key: password, optional: true}}}
        - {name: PW_gitea, valueFrom: {secretKeyRef: {name: gitea-db, key: password, optional: true}}}
        - {name: PW_workspace_api, valueFrom: {secretKeyRef: {name: workspace-api-db, key: password, optional: true}}}
      volumeMounts:
        - {name: work, mountPath: /work}
        - {name: gitea-data, mountPath: /var/lib/gitea}
        - {name: gitea-config, mountPath: /etc/gitea}
  volumes:
    - {name: work, emptyDir: {}}
    - {name: gitea-data, persistentVolumeClaim: {claimName: data-gitea-0}}
    - {name: gitea-config, persistentVolumeClaim: {claimName: config-gitea-0}}
EOF
kf wait --for=condition=Ready pod/restore --timeout=180s
bucket() { kf exec restore -c bucket -- sh -euc "$1"; }
# `as <role> <psql arguments>` in a pg block: psql signed in as that role, with its
# password from the pod's environment (never an argument); `as postgres` is the superuser.
pg() { kf exec restore -c pg -- sh -euo pipefail -c 'as() { r=$1; shift; if [ "$r" = postgres ]; then psql "$@"; else PGUSER=$r PGPASSWORD=$(printenv "PW_$r") psql "$@"; fi; }
'"$1"; }

echo "This machine's PostgreSQL was created (UTC):"
pg 'psql -d postgres -tAc "SELECT to_timestamp(system_identifier >> 32) AT TIME ZONE '\''UTC'\'' FROM pg_control_system()"'
bucket 'rclone lsf --format "tsp" --separator "  " "src:$S3_BUCKET/backups" -R --files-only --include "/postgres/*/*.sql.gz" --include "/gitea/*.tar.gz"' | sort -k4
```

All files of one night end with the same time, `YYYYMMDD_HHMMSS`. Take the
**newest night from before this machine's PostgreSQL was created**. The new
machine makes its own backups in the same folders, so the newest file of all can
be the backup of an empty machine.

Don't take an older night without a reason. Table maintenance deletes data files
that tables no longer use, and an old catalog can still point at them.

```bash
BACKUP=20260131_024105        # <- the time you chose
```

```bash
bucket "rm -rf /work/postgres /work/gitea; cd /work && rclone copy --include '/postgres/*/*_$BACKUP.sql.gz' --include '/gitea/*_$BACKUP.tar.gz' \"src:\$S3_BUCKET/backups\" ."
pg "cd /work && for f in postgres/*/*.sql.gz; do gunzip -c \$f > \${f%.gz}; tail -n 5 \${f%.gz} | grep -q 'PostgreSQL database dump complete' || { echo \"\$f is incomplete\"; exit 1; }; done
    for f in data config; do tar -tzf gitea/gitea_\${f}_$BACKUP.tar.gz > /dev/null; done
    for d in casdoor openfga lakekeeper gitea workspace workspace_api; do ls -l postgres/\$d/*_$BACKUP.sql; done; ls -l gitea
    echo databases in this backup: \$(ls postgres); echo complete"
```

It must end with `complete`. The line before it names every database in the
backup. Besides the six above, that can include databases of your own; step 3
loads those too. Names that end in `_new` or `_restore` are left over from an
earlier restore and are skipped. If a file is missing or incomplete, take another
night. Never mix files of two nights: people, permissions and tables refer to
each other across the databases.

## 3. Load the databases

Each backup goes into a new, empty database in one transaction. Only when all six
of the workspace have loaded do they take over the names, together. The new
machine's own databases stay as `<name>_new`; the next step needs them, and
step 8 removes them.

Loading a dump into the database that is already there doesn't work. Its tables
exist, so the old rows are refused, and `psql` still reports success.

Each database is loaded by the role that owns it on the new machine, signed in
as that role, not by the superuser: Casdoor, OpenFGA, Lakekeeper, Gitea and
workspace-api each have one ([ARCHITECTURE.md](./ARCHITECTURE.md#service-database-roles)).
A function, default or check that a service put into its database on the old
machine then runs with that service's rights while it loads, and a `SET ROLE`
in it is refused. (A superuser session that only switched to the role with
`SET ROLE` or `-c role=` would not do: the function could switch it back.)
The dump's `ALTER ... OWNER TO` lines are left out, so everything the load makes
belongs to the role, also from a backup taken before the roles existed. This
file does that; put it in place first:

```bash
kf exec -i restore -c pg -- sh -c 'cat > /work/as-owner.awk' <<'AWK'
# The dump without its ALTER ... OWNER TO lines; the data of a COPY stays as it is.
/^COPY .* FROM stdin;$/ { copy = 1 }
copy { print; if ($0 == "\\.") copy = 0; next }
/^ALTER [A-Z ]+ .* OWNER TO [^ ]+;$/ { next }
{ print }
AWK
```

```bash
pg 'cd /work
for d in casdoor openfga lakekeeper gitea workspace workspace_api; do
  owner=$(psql -X -d postgres -tAc "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = \$\$$d\$\$")
  [ -n "$owner" ] || { echo "this machine has no database $d"; exit 1; }
  psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "DROP DATABASE IF EXISTS ${d}_restore" -c "CREATE DATABASE ${d}_restore OWNER $owner TEMPLATE template0"
  if [ "$owner" = postgres ]; then
    psql -X -q -v ON_ERROR_STOP=1 --single-transaction -d ${d}_restore -o /dev/null -f postgres/$d/*.sql
  else
    psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "REVOKE ALL ON DATABASE ${d}_restore FROM PUBLIC"
    awk -f as-owner.awk postgres/$d/*.sql \
      | as $owner -X -q -v ON_ERROR_STOP=1 --single-transaction -d ${d}_restore -o /dev/null -f -
  fi
  echo "== $d: rows per table"
  printf "%s\n" "SET search_path = pg_catalog, pg_temp;" "SELECT format(\$\$SELECT %L, count(*) FROM %I.%I\$\$, tablename, schemaname, tablename) FROM pg_tables
    WHERE schemaname NOT IN (\$\$pg_catalog\$\$, \$\$information_schema\$\$) ORDER BY 1 \gexec" \
    | as $owner -X -q -v ON_ERROR_STOP=1 -d ${d}_restore -tA -F " " | grep -v " 0$" || true
done
for d in casdoor openfga lakekeeper gitea workspace workspace_api; do
  echo "ALTER DATABASE $d RENAME TO ${d}_new; ALTER DATABASE ${d}_restore RENAME TO $d;"
done | psql -X -q -v ON_ERROR_STOP=1 --single-transaction -d postgres -f -
echo loaded'
```

It must end with `loaded`. If it stops before that, the databases still have their
old names and nothing is lost: remove the cause and run the block again.

A `permission denied` with a `PL/pgSQL function` or `CONTEXT` line under it, or
`permission denied to set role`, means that the backup tried something its
role may not do, such as changing another role or becoming the superuser.
The services' own databases contain nothing like that, so the backup may have
been tampered with. Don't load that database as the
superuser to get past it; find out what the function is first.

One message means the opposite: `database "casdoor_new" already exists`. Step 3
has **already worked**, and you ran it a second time. Nothing was changed. If it
was the same night, go on with step 4. If you wanted to load another night, use
the block under [If something is wrong](#if-something-is-wrong) first. Otherwise
the databases are from one night and Gitea's files from another, and nothing
reports it. Never drop a `_new` database here: step 4 needs them.

**Other databases.** The backup holds every database of the old machine's
PostgreSQL, not only the six, for example a source database that a pipeline
reads. The new machine doesn't have them, so each loads on its own, under its own
name. One that fails is left out and the others still load:

```bash
pg 'cd /work
for f in postgres/*/*.sql; do
  d=${f#postgres/}; d=${d%%/*}
  case $d in casdoor|openfga|lakekeeper|gitea|workspace|workspace_api|*_new|*_restore) continue ;; esac
  if [ -n "$(psql -X -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = \$\$$d\$\$")" ]; then
    echo "== $d: already here, left alone"; continue
  fi
  psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "DROP DATABASE IF EXISTS \"${d}_restore\"" -c "CREATE DATABASE \"${d}_restore\" TEMPLATE template0"
  if psql -X -q -v ON_ERROR_STOP=1 --single-transaction -d "${d}_restore" -o /dev/null -f "$f" &&
     psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "ALTER DATABASE \"${d}_restore\" RENAME TO \"$d\""; then
    echo "== $d: loaded"
  else
    psql -X -q -d postgres -c "DROP DATABASE IF EXISTS \"${d}_restore\""
    echo "== $d: NOT LOADED, see the error above"
  fi
done
echo others done'
```

Every database it names must say `loaded`. With no other databases in the
backup it only prints `others done`.

The backup holds the databases but not PostgreSQL's roles. A database that
belongs to a role you made yourself stops at `role "…" does not exist`. Make the
role again, with a new password, and run the block again. It leaves alone what
has already loaded:

```bash
pg 'psql -X -v ON_ERROR_STOP=1 -d postgres -c "CREATE ROLE \"<role>\" LOGIN PASSWORD \$\$<new password>\$\$"'
```

Whatever signs in as that role needs the new password.

**The worker's role.** The pipeline worker connects as its own role, which the
new machine made on its first sync, with grants on a few tables of
`workspace_api`. A backup from before that role existed carries no grants to it,
and nothing syncs the worker's app again in step 7, so give them back now. The
grants are already on the machine; running them again changes nothing when the
backup had them:

```bash
kf get configmap dlt-worker-db-grants -o jsonpath='{.data.grants\.sql}' \
  | kf exec -i restore -c pg -- psql -X -v ON_ERROR_STOP=1 -d workspace_api -f -
```

`configmaps "dlt-worker-db-grants" not found` means the worker uses the
superuser on this machine, and there is nothing to do. The other way round, a
backup that has the grants on a machine without the role stops step 3 at
`role "dlt_worker" does not exist`: make it with the block above, then run
step 3 again.

**The services' roles.** Casdoor, OpenFGA, Lakekeeper, Gitea and workspace-api
connect as roles of their own, which the new machine made on its first sync, and
each owns its database. The load above made everything as that role already.
This checks it and does the rest of what each role's hook does on a sync:

```bash
for d in casdoor:casdoor-db-role openfga:openfga-db-role lakekeeper:lakekeeper-db-role gitea:gitea-db-role workspace_api:workspace-api-db-role; do
  kf get configmap "${d#*:}" -o jsonpath='{.data.owner\.sql}' \
    | kf exec -i restore -c pg -- psql -X -q -v ON_ERROR_STOP=1 -d "${d%%:*}" -f -
done
```

Each ends with `left_with_superuser` and `0`. `configmaps "…" not found` means
that service uses the superuser on this machine, and there is nothing to do for
it.

## 4. Make the services' own passwords fit again

The services on the new machine use passwords it generated itself. The restored
databases know the old machine's. This copies the new ones over, for the
services' own accounts only. People and their service accounts aren't touched.

```bash
pg 'q() { as "$2" -X -q -v ON_ERROR_STOP=1 -tA -d "$1"; }   # q <database> <its role>
# the applications the services sign in with, and the two admin users. Signed in
# as the role that owns each database, so nothing put there runs as the superuser.
q casdoor_new casdoor <<"SQL" > /work/casdoor.sql
SELECT format($$UPDATE application SET client_id=%L, client_secret=%L WHERE owner=%L AND name=%L;$$, client_id, client_secret, owner, name)
  FROM application WHERE name IN ($$web$$, $$lakekeeper$$, $$duckflight$$, $$dlt-worker$$, $$rill-iceberg$$, $$rill$$, $$gitea$$, $$console$$);
SELECT format($$UPDATE provider SET client_id=%L, client_secret=%L WHERE owner=%L AND name=%L;$$, client_id, client_secret, owner, name)
  FROM provider WHERE client_secret <> $$$$;
SELECT format($$UPDATE "user" SET password=%L, password_salt=%L, password_type=%L WHERE owner=%L AND name=%L;$$, password, password_salt, password_type, owner, name)
  FROM "user" WHERE name = $$admin$$;
SQL
as casdoor -X -v ON_ERROR_STOP=1 --single-transaction -d casdoor -f /work/casdoor.sql

# Gitea: the admin password, the service tokens (of the admin and of the
# users of the pipeline worker, the Rill sidecars and workspace-api), and the
# sign-in through Casdoor. As the gitea role, like the part above. No
# apostrophes in this block: it is one single-quoted shell argument.
q gitea_new gitea <<"SQL" > /work/gitea.sql
SELECT format($$UPDATE "user" SET passwd=%L, passwd_hash_algo=%L, salt=%L, rands=%L WHERE name=%L;$$, passwd, passwd_hash_algo, salt, rands, name)
  FROM "user" WHERE name = $$fairtier-admin$$;
SELECT format($$UPDATE login_source SET cfg=%L WHERE name=%L;$$, cfg, name) FROM login_source WHERE name = $$casdoor$$;
SELECT format($$DELETE FROM access_token WHERE name=%L AND uid=(SELECT id FROM "user" WHERE name=%L);
INSERT INTO access_token (uid, name, token_hash, token_salt, token_last_eight, scope, created_unix, updated_unix)
  SELECT id, %L, %L, %L, %L, %L, %s, %s FROM "user" WHERE name=%L;$$,
    t.name, u.name, t.name, token_hash, token_salt, token_last_eight, scope, t.created_unix, t.updated_unix, u.name)
  FROM access_token t JOIN "user" u ON u.id = t.uid WHERE u.name IN ($$fairtier-admin$$, $$fairtier-dlt-worker$$, $$fairtier-rill$$, $$fairtier-workspace-api$$);
SQL
as gitea -X -v ON_ERROR_STOP=1 --single-transaction -d gitea -f /work/gitea.sql
rm /work/casdoor.sql /work/gitea.sql
echo "passwords fit"'
```

On a machine where Casdoor or Gitea runs on its rollback lever (its database
belongs to `postgres`, step 3 said so by loading it as the superuser), write
`postgres` instead of its role in the `q` and `as` lines.

Every line must say `UPDATE 1`, `DELETE 1` or `INSERT 0 1`, with
`passwords fit` at the end. One `UPDATE 0` is normal: a `provider` that only the
new machine has. So is `DELETE 0`: a token the old machine didn't have.

Three `INSERT 0 0` mean that the backup is from before the pipeline worker had
a Gitea user of its own (`fairtier-dlt-worker`, `gitBot.username` in
`charts/dlt/values.yaml`; use yours in the block above if you changed it), so its tokens have no user to
belong to. Go on; step 7 makes the user and its tokens again. Likewise
`INSERT 0 0` for `rill-sidecar`, `rill-viewer` and `platform-editor`: the backup is
from before the Rill sidecars (`fairtier-rill`, `gitUser.username` in
`charts/rill/values.yaml`) and workspace-api (`fairtier-workspace-api`,
`gitUser.username` in `charts/workspace-api/values.yaml`) had users of their
own; step 7 makes those again too.

## 5. The encryption key

Passwords of data sources are stored encrypted. The key is in Secret
`workspace-api-crypto`, only on the machine, and never in a backup.

**If you kept the old machine's key**, give it to the new one as well. Everything
then works without entering passwords again. Put the **decoded** value of `key`
from the old Secret into the file `old-key`: 44 characters that end with `=`.
Check it first. This must print `32`:

```sh
base64 -d < old-key | wc -c
```

Any other number means that the value is still encoded or incomplete. Don't go on
with it. With `32`:

```sh
kf patch secret workspace-api-crypto --type merge \
  -p "{\"data\":{\"previous\":\"$(tr -d '\n' < old-key | base64 -w0)\"}}" && shred -u old-key
```

**If you didn't**, the stored passwords are lost. Remove them. A pipeline with a
password nobody can read can't be opened, changed or deleted.

```bash
pg 'as workspace_api -X -v ON_ERROR_STOP=1 --single-transaction -d workspace_api <<"SQL"
\echo Enter the password again for these:
SELECT $$pipeline$$ AS what, name FROM pipelines WHERE source_credentials LIKE $$enc:%$$
UNION ALL SELECT $$transformation$$, name FROM transformations WHERE git_credentials LIKE $$enc:%$$
UNION ALL SELECT $$connection$$, name FROM connections WHERE credentials LIKE $$enc:%$$
UNION ALL SELECT $$Google sign-in$$, customer_slug FROM customer_oauth_clients WHERE client_secret LIKE $$enc:%$$;
UPDATE pipelines SET source_credentials = $${}$$ WHERE source_credentials LIKE $$enc:%$$;
UPDATE transformations SET git_credentials = $$$$ WHERE git_credentials LIKE $$enc:%$$;
UPDATE connections SET credentials = $${}$$ WHERE credentials LIKE $$enc:%$$;
DELETE FROM customer_oauth_clients WHERE client_secret LIKE $$enc:%$$;
DELETE FROM google_oauth_grants WHERE refresh_token LIKE $$enc:%$$;
DELETE FROM source_tests;
SQL'
```

Keep the list. You need it in step 8.

## 6. Gitea's files

The files and Gitea's database must be from the same night. Gitea also has a key
of its own, in its configuration file, for two-factor sign-in and mirrors.

```bash
pg "for f in data config; do tar -tzf /work/gitea/gitea_\${f}_$BACKUP.tar.gz > /dev/null; done
    find /var/lib/gitea /etc/gitea -mindepth 1 -delete
    tar -C /var/lib/gitea -xzf /work/gitea/gitea_data_$BACKUP.tar.gz
    tar -C /etc/gitea -xzf /work/gitea/gitea_config_$BACKUP.tar.gz
    ls /var/lib/gitea/git/repositories/fairtier-admin" &&
KEY=$(pg "sed -n 's/^SECRET_KEY *= *//p' /etc/gitea/app.ini" | tr -d '\r\n' | base64 -w0) &&
[ -n "$KEY" ] && kf patch secret gitea-secrets --type merge -p "{\"data\":{\"secret-key\":\"$KEY\"}}"; unset KEY
```

It must list `dlt.git`, `pipelines.git`, `rill.git` and `transformations.git`, and
end with `patched`. If no night is chosen or a backup file is missing, it stops
before it changes anything.

Rill and the pipeline worker keep copies of these repositories on disks of their
own. The new machine's copies have another history, so they are removed. Both
services clone again when they start.

```bash
kf delete pod restore --wait
kf get pvc -o name | grep -v -e gitea -e postgresql | xargs -r kubectl -n fairtier-system delete
```

## 7. Start again

Casdoor and Gitea come first, and the others only once they answer. Started all
at once, workspace-api asks Casdoor for its keys before Casdoor answers, and Rill
and the pipeline worker try to clone from Gitea before Gitea answers. Rill can
then start with an empty project (step 8 checks for it). PostgreSQL has been
running throughout.

```bash
kf scale deployment casdoor --replicas=1
kf scale statefulset gitea --replicas=1
for a in statefulset/postgresql deployment/casdoor statefulset/gitea; do kf rollout status "$a" --timeout=600s; done
```

Each of the three must report that it has rolled out. Then the rest:

```bash
for a in $(kf get deployments,statefulsets -o name); do kf scale "$a" --replicas=1; done
for a in $(kf get deployments,statefulsets -o name); do kf rollout status "$a" --timeout=600s; done
for c in $(kf get cronjobs -o name); do kf patch "$c" -p '{"spec":{"suspend":false}}'; done
kubectl -n argocd scale statefulset argo-cd-argocd-application-controller --replicas=1
```

The catalog's access to the bucket is also stored encrypted, with a key of the
old machine, and the old bucket key may be cancelled. So give the catalog the new
one: the key pair in Secret `fairtier-storage`.

A warehouse whose temporary keys come from the
[R2 signer beside the catalog](./ARCHITECTURE.md#r2-signer) (its `sts-endpoint`
is `http://127.0.0.1:8085/r2-sts`) takes that pair too, and the block gives it.
But the new machine starts without the signer: its `box-root` is the
provisioning-day copy, without `r2SignerEnabled`. Turn it on first, with the
command in that section, and wait until the `lakekeeper` pod has restarted with
its `r2-sts` container; until then the catalog hands out no keys for that
warehouse.

That is all a warehouse needs, except one that hands out temporary keys on
Cloudflare R2 through Cloudflare's API. Cloudflare makes those only with an API token for the whole
Cloudflare account. A machine that FairTier set up since 18 December 2026 doesn't
have that token, and the block leaves such a warehouse alone and says so: its key
then comes from whoever holds the token (see below). On an older machine that
wasn't switched over, the token is still in `fairtier-storage`, and the block
uses it.

The block changes only warehouses on the workspace's own bucket. A warehouse
somebody added on other storage needs that storage's key, which this machine
doesn't have: enter it again where the warehouse was created.

```bash
cf_token='' cf_token_id=''   # stay empty, unless you run R2 yourself (see below)
kf apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: catalog-key
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  containers:
    - name: curl
      image: alpine/k8s:1.36.4
      command: ["sleep", "3600"]
      envFrom: [{secretRef: {name: fairtier-storage}}]
      env:
        - {name: ID, valueFrom: {secretKeyRef: {name: lakekeeper-oidc, key: client-id}}}
        - {name: SECRET, valueFrom: {secretKeyRef: {name: lakekeeper-oidc, key: client-secret}}}
EOF
kf wait --for=condition=Ready pod/catalog-key --timeout=180s
# A token goes in on the pod's input, ahead of the script: never into a Secret or onto a command line.
{ [[ -z $cf_token ]] || printf 'export cloudflareApiToken=%q r2KeyId=%q\n' "$cf_token" "$cf_token_id"; cat; } <<'EOF' | kf exec -i catalog-key -- bash
set -euo pipefail
token=$(curl -sf http://casdoor:8000/api/login/oauth/access_token -d grant_type=client_credentials -d "client_id=$ID" -d "client_secret=$SECRET" | jq -r .access_token)
api() { curl -sS --fail-with-body -H "Authorization: Bearer $token" -H 'Content-Type: application/json' "$@"; }
# An endpoint as the catalog keeps it: lower case, without the / it may add at the end.
norm() { local e=${1,,}; printf '%s' "${e%/}"; }
ours=$(norm "${s3Endpoint:-}")
host=${s3Endpoint:-} host=${host#*://} host=${host%%[/:]*} host=${host,,}   # its host name
keyId=${s3AccessKeyId:-} keySecret=${s3SecretAccessKey:-}
[[ -z ${r2KeyId+set} || $r2KeyId =~ ^[0-9a-f]{32}$ ]] || { echo "STOP: that is not a token ID, nothing was changed" >&2; exit 1; }
warehouses=$(api http://lakekeeper:8181/management/v1/warehouse | jq -ec '.warehouses[]') ||
  { echo "STOP: can't read the list of warehouses, nothing was changed" >&2; exit 1; }
while read -r w; do
  id=$(jq -r '.id // .["warehouse-id"]' <<< "$w") name=$(jq -r .name <<< "$w")
  if [[ $(jq -r '.["storage-profile"].bucket // ""' <<< "$w") != "$s3Bucket" ||
        $(norm "$(jq -r '.["storage-profile"].endpoint // ""' <<< "$w")") != "$ours" ]]; then
    echo "warehouse $name: on other storage, enter its key again where it was created"
    continue
  fi
  # Temporary keys on R2 come from Cloudflare's API and an account token, or from the
  # signer beside the catalog, which takes the key pair alone; everything else, STS
  # included, takes the key pair alone too (as workspace-api's rotation does).
  signer=$(jq -r '.["storage-profile"]["sts-endpoint"] // "" | ascii_downcase | rtrimstr("/")' <<< "$w")
  if [[ $signer == http://127.0.0.1:8085/r2-sts ]]; then
    cred=$(jq -n '{type:"s3","credential-type":"access-key","access-key-id":env.s3AccessKeyId,"secret-access-key":env.s3SecretAccessKey}')
  elif [[ $(jq -r '.["storage-profile"]["sts-enabled"] // false' <<< "$w") == true && $host == *.r2.cloudflarestorage.com ]]; then
    if [[ -z ${cloudflareApiToken:-} ]]; then
      echo "warehouse $name: hands out temporary keys, no Cloudflare API token here, key left to its holder"
      continue
    fi
    export cloudflareAccountId=${cloudflareAccountId:-${host%%.*}}   # the endpoint starts with the account ID
    # A token given here goes with its own key pair: its ID, and the SHA-256 of the token
    if [[ -n ${r2KeyId:-} ]]; then
      export s3AccessKeyId=$r2KeyId s3SecretAccessKey
      s3SecretAccessKey=$(printf '%s' "$cloudflareApiToken" | sha256sum | cut -d' ' -f1)
    fi
    cred=$(jq -n '{type:"s3","credential-type":"cloudflare-r2","access-key-id":env.s3AccessKeyId,"secret-access-key":env.s3SecretAccessKey,"account-id":env.cloudflareAccountId,token:env.cloudflareApiToken}')
  else
    cred=$(jq -n '{type:"s3","credential-type":"access-key","access-key-id":env.s3AccessKeyId,"secret-access-key":env.s3SecretAccessKey}')
  fi
  if out=$(jq -n --argjson c "$cred" '{"new-storage-credential":$c}' |
       api "http://lakekeeper:8181/management/v1/warehouse/$id/storage-credential" -d @- 2>&1); then
    echo "warehouse $name: new bucket key accepted"
  else
    echo "warehouse $name: REFUSED: $out" >&2
  fi
  s3AccessKeyId=$keyId s3SecretAccessKey=$keySecret   # the Secret's pair again
done <<< "$warehouses"
EOF
kf delete pod catalog-key; unset cf_token cf_token_id
```

It must say `new bucket key accepted` or `key left to its holder` for every
warehouse on the workspace's bucket. If it says `STOP` or `REFUSED`, or the line
is missing for one, the catalog can't read the bucket yet. Look at the reason,
and at `kf logs deployment/lakekeeper`, and run the block again.

**`key left to its holder`:** until that warehouse has its key, the catalog can't
read its tables, and the pipelines and dashboards that use them fail, scheduled
ones included.

- On a workspace FairTier runs, this is the warehouse `default`, and FairTier
  sets its key at its next update of the workspace. Save any setting of the
  workspace in the management console, or ask support; otherwise it happens
  within a day. Then do the restart at the end of this step, and open a table in
  the console. If it still doesn't open, the key hasn't arrived yet: wait, and
  restart DuckFlight again, since it keeps the failed answer.
- If you run R2 yourself, run the block again with an API token that may hand
  out temporary keys for your account. The catalog then gets that token and its
  own key pair (the token's ID, and the SHA-256 of the token), not the pair in
  `fairtier-storage`. Instead of the block's first line, so that the token
  doesn't land in the shell's history:

  ```bash
  read -rsp 'Cloudflare API token: ' cf_token; echo
  read -rp 'Its token ID: ' cf_token_id
  ```

  The token ID is the Access Key ID that Cloudflare shows with the token, 32
  characters of 0-9 and a-f.

**Only after three `INSERT 0 0` in step 4:** make the pipeline worker's Gitea
user and tokens again, by running the `dlt` app's sync once. Its seed restarts
the worker onto them:

```bash
kf delete job dlt-seed --ignore-not-found
kubectl -n argocd patch application dlt --type merge -p '{"operation":{"initiatedBy":{"username":"restore"},"sync":{}}}'
until kf get job dlt-seed > /dev/null 2>&1; do sleep 5; done
kf wait --for=condition=complete job/dlt-seed --timeout=900s
kf rollout status statefulset dlt-worker --timeout=600s
```

The seed's log says `new token of fairtier-dlt-worker` for `dlt-git`,
`transformations-git` and `pipelines-git`.

**Only after `INSERT 0 0` for `rill-sidecar`, `rill-viewer` or `platform-editor` in step 4:**
the same for the `rill` app, then the `workspace-api` app (its user is a
collaborator on the repos the other two make). Each restarts its pods onto the
new token:

```bash
for app in rill:rill-seed workspace-api:workspace-api-gitea-user; do
  a=${app%%:*} j=${app#*:}
  kf delete job "$j" --ignore-not-found
  kubectl -n argocd patch application "$a" --type merge -p '{"operation":{"initiatedBy":{"username":"restore"},"sync":{}}}'
  until kf get job "$j" > /dev/null 2>&1; do sleep 5; done
  kf wait --for=condition=complete "job/$j" --timeout=900s
done
kf rollout status statefulset rill --timeout=600s
kf rollout status statefulset rill-viewer --timeout=600s
kf rollout status deployment workspace-api --timeout=300s
```

The logs say `rill-git: new token of fairtier-rill` (and the same for
`rill-viewer-git`) and
`platform-git: new token of fairtier-workspace-api`.

Catalogs and DuckFlight keep answers for a while, failed ones too, so restart
DuckFlight once the catalog has its key.
Restart workspace-api with it, so that it reads Casdoor's keys again:

```bash
kf rollout restart deployment duckflight workspace-api
for a in duckflight workspace-api; do kf rollout status deployment "$a" --timeout=300s; done
```

## 8. Check, and enter what is missing

First check that Rill and the pipeline worker cloned their repositories. If one
of them started while Gitea didn't answer, its project can stay empty without
any error, and it still reports itself as in step with Gitea:

```bash
for p in rill-0:git-restore rill-viewer-0:git-restore dlt-worker-0:git-restore dlt-worker-0:pipelines-restore; do
  kf get pod "${p%%:*}" > /dev/null 2>&1 || { echo "$p: no pod"; continue; }
  if kf logs "${p%%:*}" -c "${p#*:}" | grep 'adopted existing directory' > /dev/null; then
    echo "$p: cloned"
  else
    echo "$p: NOT CLONED"
  fi
done
```

Every line must say `cloned`. `no pod` for `dlt-worker-0` is fine while the
workspace has no pipeline. For a line that says `NOT CLONED`, remove that pod's
disk and the pod. The disk only holds a copy of a repository in Gitea, and this
copy is empty. The pod clones again when it starts:

```bash
pod=rill-0 disk=project-rill-0   # rill-viewer-0 project-rill-viewer-0, or dlt-worker-0 state-dlt-worker-0
kf delete pvc "$disk" --wait=false
kf delete pod "$pod" --wait
kf wait --for=condition=Ready "pod/$pod" --timeout=600s
```

If the pod stays `Pending` because its disk is still being deleted, delete the
pod once more. When only `pipelines-restore` says `NOT CLONED`, deleting the pod
is enough: that copy isn't on a disk. Then run the check again.

Then:

1. Sign in to the console. Everyone has to sign in again. Open a table and
   count its rows.
2. For every pipeline and connection on the list of step 5, enter the password
   again and save. For Google sources, connect the account again.
3. Run one pipeline by hand. It continues from the state of the backup.
4. Open a dashboard, and one repository in Gitea.
5. Give people and tools the [new values](#what-comes-back).

When all of that works, remove the empty databases the machine made for itself.
Left in place, every backup would carry them:

```sh
for d in casdoor openfga lakekeeper gitea workspace workspace_api; do
  kf exec postgresql-0 -c postgresql -- psql -U postgres -c "DROP DATABASE IF EXISTS ${d}_new" -c "DROP DATABASE IF EXISTS ${d}_restore"
done
```

Then make a backup now:
`kubectl -n fairtier-system create job --from=cronjob/box-backup backup-after-restore`

### If something is wrong

The backup in the bucket is still there, so you can do it again. Run step 1, put
the new machine's databases back, and go on with step 2. The first command
removes the other databases that step 3 loaded, and the second what an
unfinished step 3 left behind:

```sh
others=$(kf exec postgresql-0 -c postgresql -- psql -U postgres -tA -c "SELECT datname FROM pg_database
  WHERE NOT datistemplate AND datname NOT IN ('postgres', 'casdoor', 'openfga', 'lakekeeper', 'gitea', 'workspace', 'workspace_api')
  AND datname !~ '_(new|restore)\$'")
for d in $others; do kf exec postgresql-0 -c postgresql -- psql -U postgres -c "DROP DATABASE \"$d\""; done
for d in casdoor openfga lakekeeper gitea workspace workspace_api; do
  kf exec postgresql-0 -c postgresql -- psql -U postgres -c "DROP DATABASE IF EXISTS ${d}_restore"
done
for d in casdoor openfga lakekeeper gitea workspace workspace_api; do
  echo "ALTER DATABASE $d RENAME TO ${d}_restore; ALTER DATABASE ${d}_new RENAME TO $d;"
done | kf exec -i postgresql-0 -c postgresql -- psql -U postgres -v ON_ERROR_STOP=1 --single-transaction -f -
```

Run it once. Changes made after the restore are lost when you go on. If it says
`database "casdoor_new" does not exist`, step 3 never finished, or step 8 has
already removed the `_new` databases: go on with step 2 either way. Since step 4,
the loaded databases hold the new machine's own passwords, and step 4 copies
them from there.
