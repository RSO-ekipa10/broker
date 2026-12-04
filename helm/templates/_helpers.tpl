{{/* Name of the NATS objects; the schema pins it to "nats". */}}
{{- define "broker.natsName" -}}
{{- .Values.nats.fullnameOverride | default "nats" -}}
{{- end -}}

{{/* Labels for the objects of this chart itself (the smoke test). */}}
{{- define "broker.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}
