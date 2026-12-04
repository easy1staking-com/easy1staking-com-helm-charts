{{/*
Expand the name of the chart.
*/}}
{{- define "ogmios.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "ogmios.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "ogmios.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "ogmios.labels" -}}
helm.sh/chart: {{ include "ogmios.chart" . }}
{{ include "ogmios.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "ogmios.selectorLabels" -}}
app.kubernetes.io/name: {{ include "ogmios.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Create the name of the service account to use
*/}}
{{- define "ogmios.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "ogmios.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Refuse values the chart cannot honour. Included once, from deployment.yaml.
*/}}
{{- define "ogmios.validate" -}}
{{- if not (has (toString .Values.network) (list "mainnet" "preprod" "preview")) }}
{{- fail (printf "network must be mainnet, preprod or preview, got %q" (toString .Values.network)) }}
{{- end }}
{{- if not (has (toString .Values.service.type) (list "ClusterIP" "NodePort" "LoadBalancer")) }}
{{- fail (printf "service.type must be ClusterIP, NodePort or LoadBalancer, got %q" (toString .Values.service.type)) }}
{{- end }}
{{- if and .Values.service.nodePort (eq .Values.service.type "ClusterIP") }}
{{- fail "service.nodePort is set but service.type is ClusterIP, and a ClusterIP Service has no node port: set service.type to NodePort or LoadBalancer, or unset service.nodePort" }}
{{- end }}
{{- range $p := list "startupProbe" "livenessProbe" "readinessProbe" }}
{{- $v := get $.Values $p | default dict }}
{{- range $h := list "httpGet" "exec" "tcpSocket" "grpc" }}
{{- if and (kindIs "map" $v) (hasKey $v $h) }}
{{- fail (printf "%s.%s is set, but the chart sets the %s handler: only enabled and the timings are values" $p $h $p) }}
{{- end }}
{{- end }}
{{- end }}
{{- if not (regexMatch "^[1-9][0-9]*$" (toString .Values.livenessProbe.maxTipAgeSeconds)) }}
{{- fail (printf "livenessProbe.maxTipAgeSeconds must be a positive integer, got %q" (toString .Values.livenessProbe.maxTipAgeSeconds)) }}
{{- end }}
{{- end }}

{{/*
The timing keys of a probe's values; enabled, maxTipAgeSeconds and anything else stay out.
*/}}
{{- define "ogmios.probeTimings" -}}
{{- with pick . "initialDelaySeconds" "periodSeconds" "timeoutSeconds" "failureThreshold" "successThreshold" "terminationGracePeriodSeconds" }}
{{- toYaml . }}
{{- end }}
{{- end }}

{{/*
Prometheus selector scoping the ogmios series to this release's Service and namespace.
*/}}
{{- define "ogmios.metricSelector" -}}
{service="{{ include "ogmios.fullname" . }}",namespace="{{ .Release.Namespace }}"}
{{- end }}

{{/*
Seconds the tip lags wall-clock time: time() - (slot - numByronSlots + shelleyFirstSlotTimestamp).
Per-network numbers; a non-empty monitoring.alerting.tipDrift value wins, and only "" or null
counts as unset (0 is a value).
*/}}
{{- define "ogmios.tipDrift" -}}
{{- $byDefault := dict "mainnet" (list "4492800" "1596059091") "preprod" (list "86400" "1655769600") "preview" (list "0" "1666656000") }}
{{- $d := get $byDefault (toString .Values.network) }}
{{- $o := .Values.monitoring.alerting.tipDrift | default dict }}
{{- $out := list }}
{{- range $i, $k := list "numByronSlots" "shelleyFirstSlotTimestamp" }}
{{- $v := get $o $k }}
{{- if or (kindIs "invalid" $v) (eq (toString $v) "") }}
{{- $out = append $out (index $d $i) }}
{{- else if kindIs "float64" $v }}
{{- $out = append $out (toString (int64 $v)) }}
{{- else }}
{{- $out = append $out (toString $v) }}
{{- end }}
{{- end }}
{{- printf "time() - (ogmios_tip_slot%s - %s + %s)" (include "ogmios.metricSelector" .) (index $out 0) (index $out 1) }}
{{- end }}
