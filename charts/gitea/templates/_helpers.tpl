{{/*
Shared GITEA__* env block — used by both the StatefulSet and the init Job
(the gitea CLI reads the same config/DB as the server). The rootless image's
entrypoint (environment-to-ini) merges these into /etc/gitea/app.ini.
*/}}
{{- define "gitea.env" -}}
- name: GITEA__database__DB_TYPE
  value: postgres
- name: GITEA__database__HOST
  value: "{{ .Values.database.host }}:{{ .Values.database.port }}"
- name: GITEA__database__NAME
  value: {{ .Values.database.name | quote }}
- name: GITEA__database__USER
  value: {{ .Values.database.user | quote }}
# environment-to-ini writes this into app.ini on the config volume, which the
# nightly backup archives: one more reason for it to be Gitea's own password
# rather than the superuser's.
- name: GITEA__database__PASSWD
  valueFrom:
    secretKeyRef:
      {{- if eq .Values.database.user "postgres" }}
      # Made on the box by charts/postgres (the rollback lever, see values.yaml database).
      name: postgres-credentials
      key: postgres-password
      {{- else }}
      # Created on the machine by the gitea-db-role Job (db-role.yaml).
      name: gitea-db
      key: password
      {{- end }}
- name: GITEA__database__SSL_MODE
  value: disable
- name: GITEA__server__DOMAIN
  value: "git.customer-{{ .Values.slug }}.{{ .Values.baseDomain }}"
- name: GITEA__server__ROOT_URL
  value: "https://git.customer-{{ .Values.slug }}.{{ .Values.baseDomain }}/"
- name: GITEA__server__HTTP_PORT
  value: "3000"
# HTTPS-only MVP: git over the Ingress with tokens; no SSH surface.
- name: GITEA__server__DISABLE_SSH
  value: "true"
- name: GITEA__security__INSTALL_LOCK
  value: "true"
- name: GITEA__security__SECRET_KEY
  valueFrom:
    secretKeyRef:
      name: gitea-secrets
      key: secret-key
# OIDC-only signup: DISABLE_REGISTRATION must stay false for
# ALLOW_ONLY_EXTERNAL_REGISTRATION to let Casdoor logins auto-provision;
# the local signup form is disabled by the latter.
- name: GITEA__service__DISABLE_REGISTRATION
  value: "false"
- name: GITEA__service__ALLOW_ONLY_EXTERNAL_REGISTRATION
  value: "true"
- name: GITEA__service__REQUIRE_SIGNIN_VIEW
  value: "true"
- name: GITEA__oauth2_client__ENABLE_AUTO_REGISTRATION
  value: "true"
- name: GITEA__oauth2_client__USERNAME
  value: nickname
# Never attach a Casdoor login to an existing Gitea account. `auto` linked
# by matching username or email, and the seeded site admin's name and email
# are predictable (fairtier-admin@customer-<slug>…), so a member whose
# Casdoor nickname or email matched it signed in AS the site admin. A login
# that would collide with an existing account now fails with an error;
# accounts Casdoor already created (and linked) sign in as before.
- name: GITEA__oauth2_client__ACCOUNT_LINKING
  value: disabled
# Legacy OpenID 2.0 UI — off (Casdoor OIDC is the only external method).
- name: GITEA__openid__ENABLE_OPENID_SIGNIN
  value: "false"
- name: GITEA__openid__ENABLE_OPENID_SIGNUP
  value: "false"
# Where webhooks may go (values.yaml webhookAllowedHosts).
- name: GITEA__security__ALLOWED_HOST_LIST
  value: {{ .Values.webhookAllowedHosts | quote }}
# No CI runners on the box; keep the Actions surface off until needed.
- name: GITEA__actions__ENABLED
  value: "false"
- name: GITEA__log__MODE
  value: console
{{- end }}

{{/*
The password env for psql in gitea-init, which reads the gitea database as
Gitea's own role.
*/}}
{{- define "gitea.pgEnv" -}}
- name: PGUSER
  value: {{ .Values.database.user | quote }}
- name: PGPASSWORD
  valueFrom:
    secretKeyRef:
      {{- if eq .Values.database.user "postgres" }}
      name: postgres-credentials
      key: postgres-password
      {{- else }}
      name: gitea-db
      key: password
      {{- end }}
{{- end }}
