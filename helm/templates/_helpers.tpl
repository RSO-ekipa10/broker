{{/* Labels on this chart's own objects (NetworkPolicy, smoke test). */}}
{{- define "broker.labels" -}}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/version: {{ quote .Chart.AppVersion }}
{{- end -}}

{{/* Name shared by the NATS objects; the values schema fixes it to "nats", "nats" is also the fallback. */}}
{{- define "broker.natsName" -}}
{{- default "nats" .Values.nats.fullnameOverride -}}
{{- end -}}

{{/* Labels the NATS chart puts on the server Pods; the NetworkPolicy selects on exactly these. */}}
{{- define "broker.natsSelectorLabels" -}}
app.kubernetes.io/component: nats
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/name: nats
{{- end -}}
