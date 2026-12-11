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

These have new values after the restore, because the new machine made its own:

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
from step 2 (the two lines that start with these names), and `BACKUP`.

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
      image: postgres:17-alpine
      command: ["sleep", "86400"]
      env:
        - {name: PGHOST, value: postgresql}
        - {name: PGUSER, value: postgres}
        - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: postgres-credentials, key: postgres-password}}}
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
pg() { kf exec restore -c pg -- sh -euo pipefail -c "$1"; }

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
    for d in casdoor openfga lakekeeper gitea workspace workspace_api; do ls -l postgres/\$d/*_$BACKUP.sql; done; ls -l gitea; echo complete"
```

It must end with `complete`. If a file is missing or incomplete, take another
night. Never mix files of two nights: people, permissions and tables refer to
each other across the databases.

## 3. Load the databases

Each backup goes into a new, empty database in one transaction. Only when all six
have loaded do they take over the names, together. The new machine's own
databases stay as `<name>_new`; the next step needs them.

Loading a dump into the database that is already there doesn't work. Its tables
exist, so the old rows are refused, and `psql` still reports success.

```bash
pg 'cd /work
for d in casdoor openfga lakekeeper gitea workspace workspace_api; do
  psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "DROP DATABASE IF EXISTS ${d}_restore" -c "CREATE DATABASE ${d}_restore TEMPLATE template0"
  psql -X -q -v ON_ERROR_STOP=1 --single-transaction -d ${d}_restore -o /dev/null -f postgres/$d/*.sql
  echo "== $d: rows per table"
  printf "%s\n" "SELECT format(\$\$SELECT %L, count(*) FROM %I.%I\$\$, tablename, schemaname, tablename) FROM pg_tables
    WHERE schemaname NOT IN (\$\$pg_catalog\$\$, \$\$information_schema\$\$) ORDER BY 1 \gexec" \
    | psql -X -v ON_ERROR_STOP=1 -d ${d}_restore -tA -F " " | grep -v " 0$" || true
done
for d in casdoor openfga lakekeeper gitea workspace workspace_api; do
  echo "ALTER DATABASE $d RENAME TO ${d}_new; ALTER DATABASE ${d}_restore RENAME TO $d;"
done | psql -X -q -v ON_ERROR_STOP=1 --single-transaction -d postgres -f -
echo loaded'
```

It must end with `loaded`. If it stops before that, the databases still have their
old names and nothing is lost: remove the cause and run the block again.

One message means the opposite: `database "casdoor_new" already exists`. Step 3
has **already worked**, and you ran it a second time. Nothing was changed. If it
was the same night, go on with step 4. If you wanted to load another night, use
the block under [If something is wrong](#if-something-is-wrong) first. Otherwise
the databases are from one night and Gitea's files from another, and nothing
reports it. Never drop a `_new` database here: step 4 needs them.

## 4. Make the services' own passwords fit again

The services on the new machine use passwords it generated itself. The restored
databases know the old machine's. This copies the new ones over, for the
services' own accounts only. People and their service accounts aren't touched.

```bash
pg 'q() { psql -X -q -v ON_ERROR_STOP=1 -tA -d "$1"; }
# the applications the services sign in with, and the two admin users
q casdoor_new <<"SQL" > /work/casdoor.sql
SELECT format($$UPDATE application SET client_id=%L, client_secret=%L WHERE owner=%L AND name=%L;$$, client_id, client_secret, owner, name)
  FROM application WHERE name IN ($$web$$, $$lakekeeper$$, $$duckflight$$, $$dlt-worker$$, $$rill-iceberg$$, $$rill$$, $$gitea$$, $$console$$);
SELECT format($$UPDATE provider SET client_id=%L, client_secret=%L WHERE owner=%L AND name=%L;$$, client_id, client_secret, owner, name)
  FROM provider WHERE client_secret <> $$$$;
SELECT format($$UPDATE "user" SET password=%L, password_salt=%L, password_type=%L WHERE owner=%L AND name=%L;$$, password, password_salt, password_type, owner, name)
  FROM "user" WHERE name = $$admin$$;
SQL
psql -X -v ON_ERROR_STOP=1 --single-transaction -d casdoor -f /work/casdoor.sql

# Gitea: its admin, the tokens of the services, and the sign-in through Casdoor
q gitea_new <<"SQL" > /work/gitea.sql
SELECT format($$UPDATE "user" SET passwd=%L, passwd_hash_algo=%L, salt=%L, rands=%L WHERE name=%L;$$, passwd, passwd_hash_algo, salt, rands, name)
  FROM "user" WHERE name = $$fairtier-admin$$;
SELECT format($$UPDATE login_source SET cfg=%L WHERE name=%L;$$, cfg, name) FROM login_source WHERE name = $$casdoor$$;
SELECT format($$DELETE FROM access_token WHERE name=%L AND uid=(SELECT id FROM "user" WHERE name=$f$fairtier-admin$f$);
INSERT INTO access_token (uid, name, token_hash, token_salt, token_last_eight, scope, created_unix, updated_unix)
  SELECT id, %L, %L, %L, %L, %L, %s, %s FROM "user" WHERE name=$f$fairtier-admin$f$;$$,
    t.name, t.name, token_hash, token_salt, token_last_eight, scope, t.created_unix, t.updated_unix)
  FROM access_token t JOIN "user" u ON u.id = t.uid WHERE u.name = $$fairtier-admin$$;
SQL
psql -X -v ON_ERROR_STOP=1 --single-transaction -d gitea -f /work/gitea.sql
rm /work/casdoor.sql /work/gitea.sql
echo "passwords fit"'
```

Every line must say `UPDATE 1`, `DELETE 1` or `INSERT 0 1`, with
`passwords fit` at the end. One `UPDATE 0` is normal: a `provider` that only the
new machine has.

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
pg 'psql -X -v ON_ERROR_STOP=1 --single-transaction -d workspace_api <<"SQL"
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

```bash
for a in $(kf get deployments,statefulsets -o name); do kf scale "$a" --replicas=1; done
for a in $(kf get deployments,statefulsets -o name); do kf rollout status "$a" --timeout=600s; done
for c in $(kf get cronjobs -o name); do kf patch "$c" -p '{"spec":{"suspend":false}}'; done
kubectl -n argocd scale statefulset argo-cd-argocd-application-controller --replicas=1
```

The catalog's access to the bucket is also stored encrypted, with a key of the
old machine, and the old bucket key may be cancelled. So give the catalog the new
one. This uses the values in Secret `fairtier-storage`:

```bash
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
kf exec -i catalog-key -- bash <<'EOF'
set -euo pipefail
token=$(curl -sf http://casdoor:8000/api/login/oauth/access_token -d grant_type=client_credentials -d "client_id=$ID" -d "client_secret=$SECRET" | jq -r .access_token)
api() { curl -sS --fail-with-body -H "Authorization: Bearer $token" -H 'Content-Type: application/json' "$@"; }
warehouses=$(api http://lakekeeper:8181/management/v1/warehouse | jq -ec '.warehouses[]') ||
  { echo "STOP: can't read the list of warehouses, nothing was changed" >&2; exit 1; }
while read -r w; do
  id=$(jq -r '.id // .["warehouse-id"]' <<< "$w")
  # Cloudflare R2 hands out temporary keys through its own API, other storage through STS
  if [[ $s3Endpoint == *.r2.cloudflarestorage.com* ]]; then
    cred=$(jq -n '{type:"s3","credential-type":"cloudflare-r2","access-key-id":env.s3AccessKeyId,"secret-access-key":env.s3SecretAccessKey,"account-id":env.cloudflareAccountId,token:env.cloudflareApiToken}')
  else
    cred=$(jq -n '{type:"s3","credential-type":"access-key","access-key-id":env.s3AccessKeyId,"secret-access-key":env.s3SecretAccessKey}')
  fi
  jq -n --argjson c "$cred" '{"new-storage-credential":$c}' | api "http://lakekeeper:8181/management/v1/warehouse/$id/storage-credential" -d @- > /dev/null
  echo "warehouse $(jq -r .name <<< "$w"): new bucket key accepted"
done <<< "$warehouses"
EOF
kf delete pod catalog-key
```

It must say `new bucket key accepted` for every warehouse. If it says `STOP`
or the line is missing for one, the catalog can't read the bucket yet. Look at
`kf logs deployment/lakekeeper` and run the block again.

Catalogs and DuckFlight keep answers for a while, so restart DuckFlight:

```bash
kf rollout restart deployment duckflight
kf rollout status deployment duckflight --timeout=300s
```

## 8. Check, and enter what is missing

1. Sign in to the console. Open a table and count its rows.
2. For every pipeline and connection on the list of step 5, enter the password
   again and save. For Google sources, connect the account again.
3. Run one pipeline by hand. It continues from the state of the backup.
4. Open a dashboard, and one repository in Gitea.
5. Give people and tools the [new values](#what-comes-back).
6. Make a backup now: `kubectl -n fairtier-system create job --from=cronjob/box-backup backup-after-restore`

### If something is wrong

The backup in the bucket is still there, so you can do it again. Run step 1, put
the new machine's databases back, and go on with step 2. The first command
removes what an unfinished step 3 left behind:

```sh
for d in casdoor openfga lakekeeper gitea workspace workspace_api; do
  kf exec postgresql-0 -c postgresql -- psql -U postgres -c "DROP DATABASE IF EXISTS ${d}_restore"
done
for d in casdoor openfga lakekeeper gitea workspace workspace_api; do
  echo "ALTER DATABASE $d RENAME TO ${d}_restore; ALTER DATABASE ${d}_new RENAME TO $d;"
done | kf exec -i postgresql-0 -c postgresql -- psql -U postgres -v ON_ERROR_STOP=1 --single-transaction -f -
```

Run it once. Changes made after the restore are lost when you go on. If it says
`database "casdoor_new" does not exist`, step 3 never finished: go on with step 2.

### When all is well

Remove the empty databases the machine made for itself:

```sh
for d in casdoor openfga lakekeeper gitea workspace workspace_api; do
  kf exec postgresql-0 -c postgresql -- psql -U postgres -c "DROP DATABASE ${d}_new" -c "DROP DATABASE IF EXISTS ${d}_restore"
done
```
