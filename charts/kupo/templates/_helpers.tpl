{{/*
Expand the name of the chart.
*/}}
{{- define "kupo.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "kupo.fullname" -}}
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
{{- define "kupo.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "kupo.labels" -}}
helm.sh/chart: {{ include "kupo.chart" . }}
{{ include "kupo.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "kupo.selectorLabels" -}}
app.kubernetes.io/name: {{ include "kupo.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Refuse values the templates cannot render safely. Included once, from statefulset.yaml.
*/}}
{{- define "kupo.validate" -}}
{{- if not (has (toString .Values.network) (list "mainnet" "preprod" "preview")) }}
{{- fail (printf "network must be mainnet, preprod or preview, got %q" (toString .Values.network)) }}
{{- end }}
{{- if not (has (toString .Values.service.type) (list "ClusterIP" "NodePort" "LoadBalancer")) }}
{{- fail (printf "service.type must be ClusterIP, NodePort or LoadBalancer, got %q" (toString .Values.service.type)) }}
{{- end }}
{{- /* Unlike ogmios, which drops a pin outside NodePort silently, kupo refuses it with ClusterIP and honours it for LoadBalancer. */}}
{{- if and .Values.service.nodePort (eq .Values.service.type "ClusterIP") }}
{{- fail "service.nodePort is set but service.type is ClusterIP, and a ClusterIP Service has no node port: set service.type to NodePort or LoadBalancer, or unset service.nodePort" }}
{{- end }}
{{- range $p := list "startupProbe" "livenessProbe" "readinessProbe" }}
{{- $v := index $.Values $p | default dict }}
{{- range $h := list "httpGet" "exec" "tcpSocket" "grpc" }}
{{- if hasKey $v $h }}
{{- fail (printf "%s.%s is set, but the chart sets the %s handler itself: only %s.enabled and its timings are values" $p $h $p $p) }}
{{- end }}
{{- end }}
{{- end }}
{{- $max := include "kupo.maxSecondsSinceLastBlock" . }}
{{- if not (regexMatch "^[1-9][0-9]*$" $max) }}
{{- fail (printf "livenessProbe.maxSecondsSinceLastBlock must be a positive integer, got %q" $max) }}
{{- end }}
{{- end }}

{{/*
livenessProbe.maxSecondsSinceLastBlock as the string the probe script gets; kupo.validate refuses
anything but a positive integer. Helm reads a values-file number as float64 and a --set number as
int64: toString gives "600" for both, but "1e+06" for a float64 of 1000000, so an integral float64
is printed with %d. A fractional one (1.5) keeps toString and is refused.
*/}}
{{- define "kupo.maxSecondsSinceLastBlock" -}}
{{- $v := (.Values.livenessProbe | default dict).maxSecondsSinceLastBlock }}
{{- if and (kindIs "float64" $v) (eq $v (float64 (int64 $v))) }}
{{- printf "%d" (int64 $v) }}
{{- else }}
{{- toString $v }}
{{- end }}
{{- end }}

{{/*
The timing keys of one probe's values; the handler is the template's. Pass the probe's values map.
*/}}
{{- define "kupo.probeTimings" -}}
{{- $p := . }}
{{- range $k := list "initialDelaySeconds" "periodSeconds" "timeoutSeconds" "successThreshold" "failureThreshold" }}
{{- if hasKey $p $k }}
{{ $k }}: {{ index $p $k }}
{{- end }}
{{- end }}
{{- end }}

{{/*
The slot-to-time pair for the tip-drift alert, as JSON {"numByronSlots", "shelleyFirstSlotTimestamp"}.
Derived from network; a non-empty monitoring.alerting.tipDrift.* overrides it. Only "" and null
count as unset, so an explicit 0 is honoured (`with` would drop it).
*/}}
{{- define "kupo.tipDrift" -}}
{{- $derived := dict
  "mainnet" (dict "numByronSlots" "4492800" "shelleyFirstSlotTimestamp" "1596059091")
  "preprod" (dict "numByronSlots" "86400" "shelleyFirstSlotTimestamp" "1655769600")
  "preview" (dict "numByronSlots" "0" "shelleyFirstSlotTimestamp" "1666656000") }}
{{- $out := deepCopy (index $derived (toString .Values.network) | default dict) }}
{{- $over := ((.Values.monitoring | default dict).alerting | default dict).tipDrift | default dict }}
{{- range $k := list "numByronSlots" "shelleyFirstSlotTimestamp" }}
{{- $v := index $over $k }}
{{- if not (or (kindIs "invalid" $v) (eq (toString $v) "")) }}
{{- if kindIs "float64" $v }}
{{- $_ := set $out $k (printf "%d" (int64 $v)) }}
{{- else }}
{{- $_ := set $out $k (toString $v) }}
{{- end }}
{{- end }}
{{- end }}
{{- toJson $out }}
{{- end }}

{{/*
Create the name of the service account to use
*/}}
{{- define "kupo.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "kupo.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}
