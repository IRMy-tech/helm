{{/* ============================ Names & labels ============================ */}}

{{- define "irmy.name" -}}
{{- .Chart.Name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "irmy.fullname" -}}
{{- if contains .Chart.Name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}

{{/* <release>-irmy-<component> (just <release>-<component> when the release name
     already contains "irmy"). The release name is what tells releases apart.
     Usage: {{ include "irmy.componentName" (dict "component" "ui" "ctx" .) }} */}}
{{- define "irmy.componentName" -}}
{{- printf "%s-%s" (include "irmy.fullname" .ctx) .component | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "irmy.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: irmy
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- with .Values.global.labels }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/* Immutable — used in matchLabels and Service selectors. */}}
{{- define "irmy.selectorLabels" -}}
app.kubernetes.io/name: {{ include "irmy.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "irmy.componentLabels" -}}
{{ include "irmy.labels" .ctx }}
{{ include "irmy.selectorLabels" .ctx }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{- define "irmy.componentSelectorLabels" -}}
{{ include "irmy.selectorLabels" .ctx }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{- define "irmy.annotations" -}}
{{- with .Values.global.annotations }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/* ============================== Placement ============================== */}}

{{- define "irmy.namespace" -}}
{{- .Values.global.namespace | default .Release.Namespace }}
{{- end }}

{{- define "irmy.serviceAccountName" -}}
{{- .Values.serviceAccount.name | default (include "irmy.fullname" .) }}
{{- end }}

{{- define "irmy.serviceFQDN" -}}
{{- printf "%s.%s.svc.%s" (include "irmy.componentName" .) (include "irmy.namespace" .ctx) .ctx.Values.global.clusterDomain }}
{{- end }}

{{/* ================================ Images ================================
Every image of the chart, as <repository>:<tag> under global.image.registry.
Pinned here, not in values: a chart version is one tested set of images. The
release job sets these tags when it publishes the chart. nginx and Valkey are
mirrored into the same registry, so one registry setting covers everything.
====================================================================== */}}
{{- define "irmy.images" -}}
user-management: usermanagement:1.0.0
application-management: application_management:1.0.0
connection-management: connectionmanager:1.0.0
incident-management: incident_management:1.0.0
plugin-management: plugin_management:1.0.0
alert-listener: alert_listener:1.0.0
analytics: analytics:1.0.0
audit-log: audit_log:1.0.0
scheduler: scheduler:1.0.0
api: api:1.0.0
ui: client-app:1.0.0
db-migrator: migrator:1.0.0
proxy: nginx-unprivileged:1.30.8-alpine
redis: valkey:9.2.1-alpine
{{- end }}

{{/* Usage: {{ include "irmy.image" (dict "component" "ui" "ctx" .) }} */}}
{{- define "irmy.image" -}}
{{- $ref := index (include "irmy.images" .ctx | fromYaml) .component }}
{{- if not $ref }}{{ fail (printf "no image for component %q" .component) }}{{ end }}
{{- printf "%s/%s" (.ctx.Values.global.image.registry | trimSuffix "/") $ref }}
{{- end }}

{{/* ================================ Cache ================================ */}}

{{/* Where the services must be told to find Redis. With the bundled one (Valkey)
     the Service is ours, so we know its name and redis.host/port are ignored. */}}
{{- define "irmy.redisHost" -}}
{{- if .Values.redis.deploy }}
{{- include "irmy.serviceFQDN" (dict "component" "redis" "ctx" .) }}
{{- else }}
{{- .Values.redis.host }}
{{- end }}
{{- end }}

{{- define "irmy.redisPort" -}}
{{- if .Values.redis.deploy }}6379{{ else }}{{ .Values.redis.port }}{{ end }}
{{- end }}

{{/* ============================ Proxy routes =============================
The backends the UI calls on app.host, each under /<name>/. One list for the
proxy's locations, the UI's prefixPath (which api reads too, to know the
backends) and the NetworkPolicies that let the proxy and api reach them.
Usage: {{- range include "irmy.routes" . | fromYamlArray }}
====================================================================== */}}
{{- define "irmy.routes" -}}
- name: user_management
  component: user-management
- name: application_management
  component: application-management
- name: connection_management
  component: connection-management
- name: incident_management
  component: incident-management
- name: plugin_management
  component: plugin-management
- name: analytics
  component: analytics
- name: audit_log
  component: audit-log
{{- end }}

{{/* ======================= What is exposed, and where =====================
For each part of externalAccess besides app:
  on       exposed at all (enabled, and its service is deployed)
  own      on a host of its own: its own Ingress/HTTPRoute, not on app.host
  shared   on app.host, through the proxy
  host     the host it is reached on
  url      its public base URL (what the UI shows, what plugins advertise)
  path     the path its own Ingress/HTTPRoute publishes
  component, port
Paths on app.host: alerts /alert_listener/ (alert-listener's root_path),
plugins /api/interface/ (plugin-management's inbound prefix, served without its
root_path), api /public-api/ (api's root_path), mcp /public-api/mcp.
Usage: {{- $parts := include "irmy.parts" . | fromYaml }}
====================================================================== */}}
{{- define "irmy.pluginInboundPath" -}}/api/interface{{- end }}
{{- define "irmy.apiPrefix" -}}/public-api{{- end }}

{{- define "irmy.parts" -}}
{{- $ea := .Values.externalAccess }}
{{- $proto := $ea.protocol }}
{{- $app := $ea.app.host }}
{{- $apiPrefix := include "irmy.apiPrefix" . }}
{{- $parts := dict
      "alerts"  (dict "on" $ea.alerts.enabled  "component" "alert-listener"    "ownPath" "/"
                      "sharedSuffix" "/alert_listener" "ownSuffix" "")
      "plugins" (dict "on" $ea.plugins.enabled "component" "plugin-management" "ownPath" (include "irmy.pluginInboundPath" .)
                      "sharedSuffix" "" "ownSuffix" "")
      "api"     (dict "on" (and .Values.api.enabled $ea.api.enabled) "component" "api" "ownPath" "/"
                      "sharedSuffix" $apiPrefix "ownSuffix" "")
      "mcp"     (dict "on" (and .Values.api.enabled .Values.api.mcp.enabled $ea.mcp.enabled) "component" "api" "ownPath" "/mcp"
                      "sharedSuffix" (printf "%s/mcp" $apiPrefix) "ownSuffix" "/mcp") }}
{{- range $name, $p := $parts }}
{{- $host := (index $ea $name).host }}
{{- $on := ternary true false (not (not $p.on)) }}
{{- $own := and $on (ne ($host | default "") "") }}
{{ $name }}:
  on: {{ $on }}
  own: {{ $own }}
  shared: {{ and $on (not $own) }}
  host: {{ ternary $host $app $own | quote }}
  url: {{ ternary (printf "%s://%s%s" $proto $host $p.ownSuffix) (printf "%s://%s%s" $proto $app $p.sharedSuffix) $own | quote }}
  path: {{ $p.ownPath | quote }}
  component: {{ $p.component }}
{{- end }}
{{- end }}

{{/* ========================= Component registry =========================
Component name (resource names, labels) -> its values key. hpa/pdb/
networkpolicy/servicemonitor iterate this instead of each keeping a list.
api is left out when it is not deployed.
Usage: {{- $backends := include "irmy.backends" . | fromYaml }}
====================================================================== */}}
{{- define "irmy.backends" -}}
user-management: userManagement
application-management: applicationManagement
connection-management: connectionManagement
incident-management: incidentManagement
plugin-management: pluginManagement
alert-listener: alertListener
analytics: analytics
audit-log: auditLog
scheduler: scheduler
{{- if .Values.api.enabled }}
api: api
{{- end }}
{{- end }}

{{- define "irmy.scalableComponents" -}}
{{ include "irmy.backends" . }}
ui: ui
proxy: proxy
{{- end }}

{{/* =============================== Secrets ===============================
Each credential comes from an existing Secret (secretName) or from an
ExternalSecret the chart creates (externalSecret.enabled); either way the pods
mount a Secret. Names: postgresql, rabbitmq, redis, jwt, hmac, encryption.
====================================================================== */}}

{{/* The values block of one secret source, as YAML.
     Usage: {{ $b := include "irmy.secretValues" (dict "name" "jwt" "ctx" .) | fromYaml }} */}}
{{- define "irmy.secretValues" -}}
{{- $v := .ctx.Values }}
{{- if eq .name "postgresql" }}{{ toYaml $v.postgresql.auth }}
{{- else if eq .name "rabbitmq" }}{{ toYaml $v.rabbitmq.auth }}
{{- else if eq .name "redis" }}{{ toYaml $v.redis.auth }}
{{- else }}{{ toYaml (index $v.secrets .name) }}
{{- end }}
{{- end }}

{{/* The value key holding each source's values block, for error messages. */}}
{{- define "irmy.secretValuesKey" -}}
{{- if has .name (list "postgresql" "rabbitmq" "redis") }}{{ .name }}.auth{{ else }}secrets.{{ .name }}{{ end }}
{{- end }}

{{- define "irmy.secretSourceNames" -}}
- postgresql
- rabbitmq
- redis
- jwt
- hmac
- encryption
{{- end }}

{{/* The Secret the pods mount for one source: secretName, or the one the
     chart's ExternalSecret writes, or "" (none: e.g. Redis without auth). */}}
{{- define "irmy.secretName" -}}
{{- $b := include "irmy.secretValues" . | fromYaml }}
{{- if and $b.externalSecret $b.externalSecret.enabled }}
{{- include "irmy.componentName" (dict "component" .name "ctx" .ctx) }}
{{- else }}
{{- $b.secretName | default "" }}
{{- end }}
{{- end }}

{{/* ======================= Generic backend workload =======================
Every backend is the same shape: one container, the shared config file, its
secrets as files, /health probes — and, for every backend with a database, the
migrator as its init container. Only the name, the values key and the secret
list differ — so they are arguments, not a copy of this YAML per service.

Config is read the way irmy-common Config does: a YAML file at CONFIG_LOCATION
and one file per secret under SECRETS_LOCATION. Those two paths are a contract
with the images, not a customer setting, so they live here.

Usage:
  {{ include "irmy.backendDeployment" (dict
       "component" "user-management" "vals" .Values.userManagement
       "secrets" (list "postgresql" "jwtPublic") "ctx" .) }}
====================================================================== */}}

{{/* backend.port: every backend listens on it (APP_PORT) and everything that
     reaches a backend — Service, proxy, HTTPRoute — uses it. */}}
{{- define "irmy.backendPort" -}}{{ .Values.backend.port }}{{- end }}

{{/* configFile: the file the service reads at CONFIG_LOCATION — the shared
     global_config.yaml for every backend except api, which has its own. */}}
{{- define "irmy.configFile" -}}{{ .configFile | default "global_config.yaml" }}{{- end }}
{{- define "irmy.configLocation" -}}/etc/irmy/{{ include "irmy.configFile" . }}{{- end }}
{{- define "irmy.secretsLocation" -}}/etc/irmy/secrets{{- end }}

{{/* Where api finds the UI's config.yaml, mounted from the UI ConfigMap. */}}
{{- define "irmy.apiUiConfigLocation" -}}/etc/irmy/ui/config.yaml{{- end }}

{{/* Projected sources for the requested secrets. Each maps the customer's key
     onto the file name the services expect, so nobody renames keys in a Secret
     they already have. A source without a Secret is skipped (Redis without
     auth). jwtPublic / jwtPrivate: the two halves of the jwt source. */}}
{{- define "irmy.secretSources" -}}
{{- $ctx := .ctx }}
{{- range $want := .secrets }}
{{- $name := ternary "jwt" $want (has $want (list "jwtPublic" "jwtPrivate")) }}
{{- $secret := include "irmy.secretName" (dict "name" $name "ctx" $ctx) }}
{{- $b := include "irmy.secretValues" (dict "name" $name "ctx" $ctx) | fromYaml }}
{{- if $secret }}
- secret:
    name: {{ $secret }}
    items:
      {{- if eq $want "postgresql" }}
      - key: {{ $b.userKey }}
        path: postgreSQLUser
      - key: {{ $b.passwordKey }}
        path: postgreSQLPassword
      {{- else if eq $want "rabbitmq" }}
      - key: {{ $b.userKey }}
        path: rabbitUser
      - key: {{ $b.passwordKey }}
        path: rabbitPassword
      {{- else if eq $want "redis" }}
      {{- with $b.userKey }}
      - key: {{ . }}
        path: redisUser
      {{- end }}
      - key: {{ $b.passwordKey }}
        path: redisPassword
      {{- else if eq $want "hmac" }}
      - key: {{ $b.key }}
        path: hmacSecret
      {{- else if eq $want "encryption" }}
      - key: {{ $b.key }}
        path: encryptionKey
      {{- else if eq $want "jwtPublic" }}
      - key: {{ $b.publicKeyKey }}
        path: jwtPublicKey
      {{- else if eq $want "jwtPrivate" }}
      - key: {{ $b.privateKeyKey }}
        path: jwtPrivateKey
      {{- end }}
{{- end }}
{{- end }}
{{- end }}

{{- define "irmy.backendPodSpec" -}}
{{- $ctx := .ctx }}
{{- $vals := .vals }}
{{- $sources := include "irmy.secretSources" . | trim }}
{{- with $ctx.Values.global.imagePullSecrets }}
imagePullSecrets:
  {{- toYaml . | nindent 2 }}
{{- end }}
serviceAccountName: {{ include "irmy.serviceAccountName" $ctx }}
{{- with $ctx.Values.global.podSecurityContext }}
securityContext:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- /* The migrator runs before every backend that uses the database: on every
     pod start, so no pod ever runs against a schema older than its release.
     It applies the pending migrations under a PostgreSQL advisory lock (pods
     starting together take turns; the ones that find nothing to do exit at
     once) and exits; a failure keeps the pod in Init and the rollout stops
     there, with the old pods still serving. Same config file and secrets
     volume as the service; it reads only the PostgreSQL ones. */}}
{{- if has "postgresql" .secrets }}
initContainers:
  - name: db-migrator
    image: {{ include "irmy.image" (dict "component" "db-migrator" "ctx" $ctx) }}
    imagePullPolicy: {{ $ctx.Values.global.image.pullPolicy }}
    {{- with $ctx.Values.global.containerSecurityContext }}
    securityContext:
      {{- toYaml . | nindent 6 }}
    {{- end }}
    resources:
      {{- toYaml $ctx.Values.dbMigrator.resources | nindent 6 }}
    env:
      - name: CONFIG_LOCATION
        value: {{ include "irmy.configLocation" (dict) | quote }}
      - name: SECRETS_LOCATION
        value: {{ include "irmy.secretsLocation" . | quote }}
      - name: PLATFORM_VERSION
        value: {{ $ctx.Chart.AppVersion | quote }}
      - name: CHART_VERSION
        value: {{ $ctx.Chart.Version | quote }}
    volumeMounts:
      - name: config
        mountPath: {{ include "irmy.configLocation" (dict) }}
        subPath: {{ include "irmy.configFile" (dict) }}
        readOnly: true
      - name: secrets
        mountPath: {{ include "irmy.secretsLocation" . }}
        readOnly: true
{{- end }}
containers:
  - name: {{ .component }}
    image: {{ include "irmy.image" (dict "component" .component "ctx" $ctx) }}
    imagePullPolicy: {{ $ctx.Values.global.image.pullPolicy }}
    {{- with $ctx.Values.global.containerSecurityContext }}
    securityContext:
      {{- toYaml . | nindent 6 }}
    {{- end }}
    ports:
      - name: http
        containerPort: {{ include "irmy.backendPort" $ctx }}
        protocol: TCP
    {{- /* Every backend exposes GET /health (200/503 by its dependencies). */}}
    readinessProbe:
      httpGet:
        path: /health
        port: http
      initialDelaySeconds: 5
      periodSeconds: 10
      failureThreshold: 3
    livenessProbe:
      httpGet:
        path: /health
        port: http
      initialDelaySeconds: 15
      periodSeconds: 30
      failureThreshold: 3
    resources:
      {{- toYaml $vals.resources | nindent 6 }}
    env:
      - name: APP_PORT
        value: {{ include "irmy.backendPort" $ctx | quote }}
      - name: CONFIG_LOCATION
        value: {{ include "irmy.configLocation" . | quote }}
      - name: SECRETS_LOCATION
        value: {{ include "irmy.secretsLocation" . | quote }}
      - name: LOG_LEVEL
        value: {{ $vals.logLevel | default $ctx.Values.global.logLevel | quote }}
      - name: PLATFORM_VERSION
        value: {{ $ctx.Chart.AppVersion | quote }}
      - name: CHART_VERSION
        value: {{ $ctx.Chart.Version | quote }}
      {{- /* env: the chart's own variables for one service. */}}
      {{- with .env }}
      {{- toYaml . | nindent 6 }}
      {{- end }}
    volumeMounts:
      - name: config
        mountPath: {{ include "irmy.configLocation" . }}
        subPath: {{ include "irmy.configFile" . }}
        readOnly: true
      - name: secrets
        mountPath: {{ include "irmy.secretsLocation" . }}
        readOnly: true
      {{- with .extraVolumeMounts }}
      {{- toYaml . | nindent 6 }}
      {{- end }}
{{/* configComponent: the ConfigMap holding configFile — api mounts its own. */}}
volumes:
  - name: config
    configMap:
      name: {{ include "irmy.componentName" (dict "component" (.configComponent | default "config") "ctx" $ctx) }}
  - name: secrets
  {{- if $sources }}
    projected:
      {{/* 0444, not 0400: projected files are owned by root, while the images run
           as a non-root user of their own choosing, so owner-only would make the
           secrets unreadable to the very process that needs them. The chart cannot
           know each image's UID, and setting a global fsGroup is exactly the kind
           of assumption that breaks on OpenShift. Only this pod's processes can
           see the volume anyway. */}}
      defaultMode: 0444
      sources:
        {{- $sources | nindent 8 }}
  {{- else }}
    emptyDir: {}
  {{- end }}
{{- with .extraVolumes }}
{{- toYaml . | nindent 2 }}
{{- end }}
{{- include "irmy.scheduling" (dict "component" .component "ctx" $ctx) }}
{{- end }}

{{/* replicas, unless an HPA owns them: a Deployment that sets replicas resets
     the HPA's count on every upgrade. */}}
{{- define "irmy.replicas" -}}
{{- if not .ctx.Values.autoscaling.enabled -}}
replicas: {{ .vals.replicas }}
{{- end }}
{{- end }}

{{- define "irmy.backendDeployment" -}}
{{- $ctx := .ctx }}
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ include "irmy.componentName" (dict "component" .component "ctx" $ctx) }}
  namespace: {{ include "irmy.namespace" $ctx }}
  labels:
    {{- include "irmy.componentLabels" (dict "component" .component "ctx" $ctx) | nindent 4 }}
  {{- with (include "irmy.annotations" $ctx) }}
  annotations:
    {{- . | nindent 4 }}
  {{- end }}
spec:
  {{- with (include "irmy.replicas" .) }}
  {{- . | nindent 2 }}
  {{- end }}
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxUnavailable: 0
      maxSurge: 1
  selector:
    matchLabels:
      {{- include "irmy.componentSelectorLabels" (dict "component" .component "ctx" $ctx) | nindent 6 }}
  template:
    metadata:
      labels:
        {{- include "irmy.componentSelectorLabels" (dict "component" .component "ctx" $ctx) | nindent 8 }}
        {{- with $ctx.Values.global.podLabels }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
      annotations:
        {{- /* configTemplates: the ConfigMaps the pod reads, so it rolls when one changes. */}}
        {{- $configs := list }}
        {{- range (.configTemplates | default (list "shared/configmap.yaml")) }}
        {{- $configs = append $configs (include (print $ctx.Template.BasePath "/" .) $ctx) }}
        {{- end }}
        checksum/config: {{ join "\n" $configs | sha256sum }}
        {{- with $ctx.Values.global.podAnnotations }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
    spec:
      {{- include "irmy.backendPodSpec" . | nindent 6 }}
{{- end }}

{{- define "irmy.backendService" -}}
apiVersion: v1
kind: Service
metadata:
  name: {{ include "irmy.componentName" (dict "component" .component "ctx" .ctx) }}
  namespace: {{ include "irmy.namespace" .ctx }}
  labels:
    {{- include "irmy.componentLabels" (dict "component" .component "ctx" .ctx) | nindent 4 }}
  {{- with (include "irmy.annotations" .ctx) }}
  annotations:
    {{- . | nindent 4 }}
  {{- end }}
spec:
  type: ClusterIP
  selector:
    {{- include "irmy.componentSelectorLabels" (dict "component" .component "ctx" .ctx) | nindent 4 }}
  ports:
    - name: http
      {{- /* port: only the UI passes its own; the backends all use backend.port. */}}
      port: {{ .port | default (include "irmy.backendPort" .ctx) }}
      targetPort: http
      protocol: TCP
{{- end }}

{{/* ============================= Scheduling =============================
global.affinity / tolerations / nodeSelector, the same for every pod of the
release, plus global.podAntiAffinity spreading one component's pods over nodes
(unless global.affinity sets podAntiAffinity itself, or no component is given).
Usage: {{ include "irmy.scheduling" (dict "component" "ui" "ctx" .) }}
====================================================================== */}}
{{- define "irmy.scheduling" -}}
{{- $ctx := .ctx }}
{{- $g := $ctx.Values.global }}
{{- $affinity := deepCopy ($g.affinity | default dict) }}
{{- if and .component (not (hasKey $affinity "podAntiAffinity")) (ne ($g.podAntiAffinity | default "") "") }}
{{- $term := dict
      "labelSelector" (dict "matchLabels" (include "irmy.componentSelectorLabels" (dict "component" .component "ctx" $ctx) | fromYaml))
      "topologyKey" "kubernetes.io/hostname" }}
{{- if eq $g.podAntiAffinity "hard" }}
{{- $_ := set $affinity "podAntiAffinity" (dict "requiredDuringSchedulingIgnoredDuringExecution" (list $term)) }}
{{- else }}
{{- $_ := set $affinity "podAntiAffinity" (dict "preferredDuringSchedulingIgnoredDuringExecution" (list (dict "weight" 100 "podAffinityTerm" $term))) }}
{{- end }}
{{- end }}
{{- with $affinity }}
affinity:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $g.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $g.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}
