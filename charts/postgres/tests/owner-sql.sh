#!/usr/bin/env bash
# The services' database roles (ARCHITECTURE.md#service-database-roles) each
# carry a copy of the same role.sql, password.sql and owner.sql. This checks
# that the five copies agree once the role and database names are taken out
# (comments and blank lines aside).
# Run from anywhere with helm 3 and kubectl on PATH.
set -uo pipefail
charts=$(cd "$(dirname "$0")/../.." && pwd)
failed=0
sqlof() { # <rendered yaml> <configmap> <role> <db>
  python3 -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
cm = [d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"] == sys.argv[1]][0]
out = "".join(cm["data"][k] for k in ("role.sql", "password.sql", "owner.sql"))
out = "\n".join(l for l in out.splitlines() if l.strip() and not l.strip().startswith("--"))
print(out.replace(sys.argv[2], "ROLE").replace(sys.argv[3], "DB"))' "$2" "$3" "$4" <<< "$1"
}
ref=$(sqlof "$(helm template gitea "$charts/gitea" -n fairtier-system)" gitea-db-role gitea gitea)
for c in "casdoor:casdoor:$(helm template casdoor "$charts/casdoor" -n fairtier-system --set slug=t)" \
         "openfga:openfga:$(kubectl kustomize "$charts/openfga")" \
         "lakekeeper:lakekeeper:$(helm template x "$charts/lakekeeper/db-role" -n fairtier-system)" \
         "workspace-api:workspace_api:$(helm template x "$charts/workspace-api" -n fairtier-system)"; do
  app=${c%%:*}; rest=${c#*:}; role=${rest%%:*}; yaml=${rest#*:}
  if diff <(echo "$ref") <(sqlof "$yaml" "$app-db-role" "$role" "$role") > /dev/null; then
    echo "ok   $app: same SQL as gitea"
  else
    echo "FAIL $app: SQL differs from gitea's:"; diff <(echo "$ref") <(sqlof "$yaml" "$app-db-role" "$role" "$role"); failed=1
  fi
done
exit $failed
