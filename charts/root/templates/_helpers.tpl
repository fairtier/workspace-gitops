{{/*
Per-box switch, as "true" or "" — for `if`.

A switch arrives here in three shapes: the boolean in values.yaml, the boolean
`--set name=false` makes of an ArgoCD helm parameter, and the STRING "false"
when that parameter carries forceString. A plain `if` reads the third as true,
and `default true` reads the first two as unset — both would quietly turn back
on what someone turned off. So compare the text, and treat only "true" as on.
*/}}
{{- define "root.switchOn" -}}
{{- if eq (toString . | lower) "true" }}true{{ end }}
{{- end }}
