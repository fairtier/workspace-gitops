{{/*
Git env shared by the git-restore init container and the snapshot sidecar
(statefulset.yaml). Secret dlt-git (username + token) is minted on the box
by the dlt seed Job — see seed-job.yaml. Same shape as rill.gitEnv.
*/}}
{{- define "dlt.gitEnv" -}}
- name: SNAPSHOT_BACKEND
  value: git
- name: SNAPSHOT_PROJECT_DIR
  value: /dlt-state
- name: GIT_REMOTE_URL
  value: {{ .Values.git.remoteURL | quote }}
- name: GIT_BRANCH
  value: {{ .Values.git.branch | quote }}
- name: GIT_AUTHOR_NAME
  value: dlt Autosave
- name: GIT_AUTHOR_EMAIL
  value: dlt@customer-{{ .Values.slug }}.{{ .Values.baseDomain }}
- name: GIT_USERNAME
  valueFrom:
    secretKeyRef:
      name: dlt-git
      key: username
- name: GIT_TOKEN
  valueFrom:
    secretKeyRef:
      name: dlt-git
      key: token
{{- end }}

{{/*
Git env for the pipelines checkout (pipelines-restore init container +
pipelines-sync sidecar, statefulset.yaml). Pull-only: the repo is written
exclusively by the Console mirror (deposited platform-editor token); the
box reads with the read-only token in Secret pipelines-git, minted by the
dlt seed Job step 3. Author fields are unused by a pull-only sidecar but
keep the env contract uniform with dlt.gitEnv.
*/}}
{{- define "dlt.pipelinesGitEnv" -}}
- name: SNAPSHOT_BACKEND
  value: git
- name: SNAPSHOT_PROJECT_DIR
  value: /pipelines
- name: GIT_REMOTE_URL
  value: {{ .Values.pipelinesGit.remoteURL | quote }}
- name: GIT_BRANCH
  value: {{ .Values.pipelinesGit.branch | quote }}
- name: GIT_AUTHOR_NAME
  value: dlt Pipelines Sync
- name: GIT_AUTHOR_EMAIL
  value: dlt@customer-{{ .Values.slug }}.{{ .Values.baseDomain }}
- name: GIT_USERNAME
  valueFrom:
    secretKeyRef:
      name: pipelines-git
      key: username
- name: GIT_TOKEN
  valueFrom:
    secretKeyRef:
      name: pipelines-git
      key: token
{{- end }}

{{/*
The pod that grants dbt's ServiceAccount the warehouse, for the Sync hook and the
CronJob. Only an administrator of the catalog can grant, and Secret
lakekeeper-oidc is the one there is. It is mounted here and nowhere near dbt.
*/}}
{{- define "dlt.dbtCatalogAccessPod" -}}
restartPolicy: Never
serviceAccountName: dbt-catalog-access
securityContext:
  runAsNonRoot: true
  runAsUser: 65532
  runAsGroup: 65532
  fsGroup: 65532
  seccompProfile:
    type: RuntimeDefault
containers:
  - name: grant
    image: {{ .root.Values.seedImage }}
    command: ["/bin/bash", "-c", {{ .command | quote }}]
    securityContext:
      allowPrivilegeEscalation: false
      capabilities:
        drop: ["ALL"]
    volumeMounts:
      - name: config
        mountPath: /config
        readOnly: true
      - name: admin
        mountPath: /admin
        readOnly: true
    resources:
      requests:
        cpu: 10m
        memory: 32Mi
      limits:
        memory: 128Mi
volumes:
  - name: config
    configMap:
      name: dbt-catalog-access
  - name: admin
    secret:
      secretName: lakekeeper-oidc
      # Casdoor's seed Job creates it. A pod that waits for it would hold the sync.
      optional: true
      defaultMode: 0440
{{- end }}
