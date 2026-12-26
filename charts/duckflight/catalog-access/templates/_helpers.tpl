{{/* The grant pod, for the Sync hook and the CronJob. */}}
{{- define "catalogAccess.pod" -}}
restartPolicy: Never
serviceAccountName: duckflight-catalog-access
automountServiceAccountToken: false
securityContext:
  runAsNonRoot: true
  runAsUser: 65532
  runAsGroup: 65532
  fsGroup: 65532
  seccompProfile:
    type: RuntimeDefault
containers:
  - name: grant
    image: {{ .root.Values.image }}
    command: ["/bin/bash", "-c", {{ .command | quote }}]
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities:
        drop: ["ALL"]
    volumeMounts:
      - name: tmp
        mountPath: /tmp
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
  - name: tmp
    emptyDir:
      medium: Memory
      sizeLimit: 16Mi
  - name: config
    configMap:
      name: duckflight-catalog-access
  - name: admin
    secret:
      secretName: lakekeeper-oidc
      # Casdoor's seed Job creates it. A pod that waits for it would hold the sync.
      optional: true
      defaultMode: 0440
{{- end }}
