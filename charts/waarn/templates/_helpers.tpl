{{- define "waarn.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "waarn.fullname" -}}
{{- $name := include "waarn.name" . -}}
{{- $releaseName := ternary .Release.Name (printf "%s-%s" .Release.Name $name) (contains $name .Release.Name) -}}
{{- default $releaseName .Values.fullnameOverride | trunc 55 | trimSuffix "-" -}}
{{- end -}}

{{- define "waarn.selectorLabels" -}}
app.kubernetes.io/name: {{ include "waarn.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: gateway
{{- end -}}

{{- define "waarn.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "waarn.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "waarn.runtimeSecret" -}}
{{- default (printf "%s-secrets" .Release.Name) .Values.existingSecret -}}
{{- end -}}

{{- define "waarn.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "waarn.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{- define "waarn.postgresqlName" -}}
{{- $name := include "cluster.fullname" .Subcharts.postgresql -}}
{{- if gt (len $name) 50 -}}
{{- fail "Set postgresql.fullnameOverride to a name at most 50 characters long" -}}
{{- end -}}
{{- $name -}}
{{- end -}}

{{- define "waarn.databaseSecret" -}}
{{- if .Values.database.existingSecret -}}
{{- .Values.database.existingSecret -}}
{{- else if .Values.postgresql.enabled -}}
{{- if .Values.postgresql.cluster.initdb.secret -}}
{{- fail "Set database.existingSecret when overriding the CloudNativePG bootstrap Secret" -}}
{{- end -}}
{{- printf "%s-app" (include "waarn.postgresqlName" .) -}}
{{- else -}}
{{- fail "Set database.existingSecret when postgresql.enabled is false" -}}
{{- end -}}
{{- end -}}

{{- define "waarn.databaseCASecret" -}}
{{- if .Values.database.ssl -}}
{{- if .Values.database.caSecret -}}
{{- .Values.database.caSecret -}}
{{- else if .Values.postgresql.enabled -}}
{{- default (printf "%s-ca" (include "waarn.postgresqlName" .)) .Values.postgresql.cluster.certificates.serverCASecret -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "waarn.valkeyURL" -}}
{{- $ctx := .Subcharts.valkey -}}
{{- $values := $ctx.Values -}}
{{- $scheme := ternary "rediss" "redis" $values.tls.enabled -}}
{{- if $values.haproxy.enabled -}}
{{- printf "%s://%s:%v" $scheme (include "valkey.fullnameWithSuffix" (list $ctx "haproxy")) $values.haproxy.service.port -}}
{{- else if $values.sentinel.enabled -}}
{{- fail "Set valkey.haproxy.enabled or cache.existingSecret to provide a writable Valkey endpoint with Sentinel" -}}
{{- else -}}
{{- printf "%s://%s:%v" $scheme (include "valkey.fullname" $ctx) $values.service.port -}}
{{- end -}}
{{- end -}}
