# IRMy Helm chart

[IRMy](https://irmy.tech) is an open-source, self-hosted incident response management platform: alert intake and routing, on-call rotations and escalations, incidents and postmortems, analytics, an audit log, and integrations through plugins.

This chart deploys every IRMy service into one Kubernetes namespace. It does **not** install PostgreSQL or RabbitMQ: you bring those, and the chart points the services at them. The cache is the one dependency the chart can also run for you (Valkey). Credentials come from Secrets you create, or from ExternalSecrets the chart creates for you.

The chart makes no assumptions about your cluster: any Ingress controller or Gateway API implementation, any CNI, no particular Pod Security setup. One hostname is enough.

## What gets deployed

| Component | What it does |
|---|---|
| `ui` | The web application |
| `proxy` | Internal nginx: everything on your hostname goes through it — the UI at `/`, every backend API under its own prefix, webhooks, plugin callbacks and the API |
| `user-management` | Users, groups, roles, service accounts; issues JWTs |
| `application-management` | Services, applications, environments, alerts, on-call, escalations, silencing rules |
| `connection-management` | Turns incoming alerts into IRMy alerts through configurable pipelines |
| `incident-management` | Incidents and postmortems |
| `plugin-management` | Hosts plugins: every third-party integration (chat, email, ticketing, …) |
| `analytics` | Read-only dashboards |
| `audit-log` | Audit and security events |
| `scheduler` | Publishes platform events at a scheduled time, one-off or recurring, on request of the other services |
| `alert-listener` | Webhook endpoint where monitoring systems send alerts |
| `api` | Entry point for service accounts (CI, scripts, Terraform), plus an optional MCP server for AI assistants (`api.enabled`) |
| `db-migrator` | Applies database migrations: the init container of every service that uses the database |
| `redis` | Optional single-node cache, Valkey (`redis.deploy`) |

Every image comes from `global.image.registry` (`ghcr.io/irmy-tech`), the nginx and Valkey images included, at the versions this chart version was tested with. To install without access to ghcr.io, mirror them and point the registry at your mirror.

## Prerequisites

- Kubernetes **1.25+**, Helm **3.8+**
- PostgreSQL **16+** with an existing database (the migrator creates the schema and tables)
- RabbitMQ **4+** (quorum queues); the user needs permission to declare exchanges and queues
- A cache: Redis **6.2+** or Valkey, or `redis.deploy: true`
- For Gateway API routes: the Gateway API CRDs (`gateway.networking.k8s.io/v1`) and an existing Gateway
- For `externalSecret`: External Secrets Operator (`external-secrets.io/v1`) and a SecretStore

The full list, with what each requirement is for, is in [`REQUIREMENTS.md`](REQUIREMENTS.md).

## Quick start

### 1. Create the namespace and the Secrets

The chart reads keys from Secrets you name. The key names below are the chart's defaults; with your own key names, set them next to `secretName` (`userKey`, `passwordKey`, `key`, …).

```bash
kubectl create namespace irmy

kubectl -n irmy create secret generic irmy-postgresql \
  --from-literal=username=irmy --from-literal=password='<password>'
kubectl -n irmy create secret generic irmy-rabbitmq \
  --from-literal=username=irmy --from-literal=password='<password>'

# RS256 key pair: user-management signs tokens, every other service verifies them
openssl genrsa -out jwtPrivateKey 2048
openssl rsa -in jwtPrivateKey -pubout -out jwtPublicKey
kubectl -n irmy create secret generic irmy-jwt \
  --from-file=jwtPrivateKey --from-file=jwtPublicKey

# Signs RabbitMQ messages: alphanumeric, 33–63 characters
kubectl -n irmy create secret generic irmy-hmac \
  --from-literal=hmacSecret="$(openssl rand -hex 24)"
# Encrypts data at rest: alphanumeric, 43–63 characters
kubectl -n irmy create secret generic irmy-encryption \
  --from-literal=encryptionKey="$(openssl rand -hex 24)"
```

### 2. Write your values

```yaml
global:
  createNamespace: false      # created above, with the Secrets in it (pods read
                              # Secrets only from their own namespace)

externalAccess:
  app:
    host: irmy.example.com

postgresql:
  host: postgres.example.internal
  database: irmy
  auth:
    secretName: irmy-postgresql
rabbitmq:
  host: rabbitmq.example.internal
  auth:
    secretName: irmy-rabbitmq
redis:
  deploy: true                # or host: <your Redis / Valkey>

secrets:
  jwt:
    secretName: irmy-jwt
  hmac:
    secretName: irmy-hmac
  encryption:
    secretName: irmy-encryption

ingress:
  enabled: true
  className: nginx
```

The chart refuses to render, with a message naming the value, when a required value is missing or two values contradict each other.

### 3. Install

```bash
helm install irmy oci://ghcr.io/irmy-tech/charts/irmy --version 1.0.0 -n irmy -f values.yaml
```

Every service that uses the database runs the migrations first, as its init container, and starts once they are applied. `helm status irmy -n irmy` shows the address of everything you exposed.

**Letting the chart create the namespace** (`global.createNamespace: true`, the default) needs credentials it can create itself: `externalSecret` for each of them — the source can be any store, Secrets kept in another namespace included (External Secrets Operator's Kubernetes provider). Helm keeps its release record in the `-n` namespace, which must exist when the install starts, so install with a `-n` other than `global.namespace` (for example `default`).

## Exposing IRMy

Everything is served on `externalAccess.app.host`, through the proxy, each part under its own path:

| Path | What |
|---|---|
| `/` | The UI, and every backend API it calls under its prefix (`/application_management/`, …) |
| `/alert_listener/` | Webhooks from monitoring systems: `https://<host>/alert_listener/alerts/<connection id>` |
| `/api/interface/` | Plugin callbacks (OAuth redirects, incoming webhooks) |
| `/public-api/` | The API for service accounts |
| `/public-api/mcp` | The MCP server |

So the edge needs one route, `/` → proxy, on any controller: nothing rewrites paths, so no controller-specific annotations are needed.

**A host of its own.** Each part — `alerts`, `plugins`, `api`, `mcp` — can get its own host instead:

```yaml
externalAccess:
  app:
    host: irmy.internal.example.com
  plugins:
    host: plugins.example.com     # third parties call back here
```

A part with a host gets its own Ingress or HTTPRoute, straight to its service, and is no longer served on `app.host`. With its own `className` or `parentRefs` it can sit on another controller or Gateway — for example the plugin callbacks on a public Gateway while the UI stays internal. `enabled: false` exposes a part nowhere.

| Part | Own route publishes | Notes |
|---|---|---|
| `alerts` | `/` | Webhook URL: `https://<host>/alerts/<connection id>` |
| `plugins` | `/api/interface` only | plugin-management's admin API stays behind the proxy |
| `api` | `/` | Needs `api.enabled` |
| `mcp` | `/mcp` only | Needs `api.mcp.enabled`; MCP can be exposed where the API is not |

**Plugin callbacks on `app.host`** answer with whatever the plugin returns, on the UI's origin. The proxy therefore serves them with `Content-Security-Policy: sandbox` and `X-Content-Type-Options: nosniff`: a page a plugin returns cannot run scripts there. A plugin that needs a scripted page needs a host of its own.

**Controllers.** Use Ingress (`ingress.enabled`) **or** Gateway API (`httpRoute.enabled`), not both. With neither, set `proxy.service.type` to `LoadBalancer` or `NodePort`.

- **Ingress**: `ingress.className` and `annotations` for every Ingress; `ingress.<app|alerts|plugins|api|mcp>` for one: its own `className`, extra `annotations`, `tls`.
- **Gateway API**: the chart does not create the Gateway; attach to yours with `httpRoute.parentRefs` (required), or per part with `httpRoute.<part>.parentRefs`. TLS is configured on the Gateway's listener. A Gateway in another namespace must allow routes from this one (`allowedRoutes.namespaces`).

## API and MCP server

`api` lets machines use IRMy with a **service account key** instead of a user session: `Authorization: Bearer <service account key>`. Its URLs are the backend URLs under `/public-api` (for example `https://irmy.example.com/public-api/application_management/api/v1/services/`); on a host of its own, the paths work without the prefix too. `api` exchanges the key for a short-lived token and forwards the request. Swagger UI for every service is at `/public-api/swagger`.

The Terraform provider takes the same base URL as its `endpoint`: `https://irmy.example.com/public-api`, or `https://api.example.com`.

- `api.enabled` — `false` does not deploy it at all.
- `api.forwardedAllowIps` — the addresses (IPs or CIDRs) your proxy, Ingress controller or Gateway connects to `api` from. Without them every client looks like one address, and the limit on failed key attempts applies to all clients together.
- `api.mcp.enabled` — the **MCP server**: read-only tools (unless `api.mcp.writeEnabled`) for AI assistants (Claude, Cursor and other MCP clients), with the same service account keys. **Off by default**: with it, the data the tools return goes to the AI model provider of whoever connects. To expose it where the API is not — typically to the internet for cloud clients while the API stays internal — give `externalAccess.mcp` a host of its own.
- `api.mcp.allowedOrigins` — browser origins allowed to call MCP. MCP clients outside a browser send no `Origin` and need nothing here.
- `api.mcp.writeEnabled` — also tools that **create and change data** (alerts, incidents, notes, action items, postmortem drafts, services, applications, environments and their owners, on-call, silencing rules, connections and connection templates). **Off by default.** The agent acts with the permissions of the service account's role: give it a dedicated service account with only what it should do. Users, ACLs and plugins are never exposed.
- `api.mcp.destructiveEnabled` — also tools that **delete** data or replace a whole set (escalation steps). Needs `api.mcp.writeEnabled`.

## Configuration

### Dependencies

| Values | Notes |
|---|---|
| `postgresql.host`, `port`, `database`, `schema`, `auth` | One database shared by all services |
| `rabbitmq.host`, `port`, `vhost`, `exchangeName`, `auth` | Give each environment its own vhost to share one broker; all services of a release use the same exchange |
| `redis.host`, `port`, `auth` | Your Redis 6.2+ or Valkey; ignored with `redis.deploy: true` |
| `redis.deploy`, `redis.persistence`, `redis.resources` | The bundled cache: one Valkey pod, no authentication, isolated to this release |

The cache supports three ways to connect: no authentication (the default: `redis.auth` without a secret), a password only (a secret with `passwordKey`), or an ACL user and password (also `userKey`).

### Credentials

| Values | Holds | Required |
|---|---|---|
| `postgresql.auth` | user, password | yes |
| `rabbitmq.auth` | user, password | yes |
| `redis.auth` | user (optional), password | no — no secret = no authentication |
| `secrets.jwt` | RS256 private and public key (PEM) | yes |
| `secrets.hmac` | message signing secret | yes |
| `secrets.encryption` | encryption key for data at rest | yes |

Each takes **one** of:

- `secretName` — an existing Secret, and which of its keys holds what;
- `externalSecret` — the chart creates an ExternalSecret (External Secrets Operator) reading your SecretStore; `data` is passed through as is, and its `secretKey`s must be the key names (`userKey`, `passwordKey`, …):

```yaml
postgresql:
  auth:
    externalSecret:
      enabled: true
      secretStoreRef:
        name: vault
        kind: ClusterSecretStore
      data:
        - secretKey: username
          remoteRef:
            key: irmy/postgresql
            property: username
        - secretKey: password
          remoteRef:
            key: irmy/postgresql
            property: password
```

Each service receives only the credentials it needs. The chart cannot see changes to a Secret it does not own: after rotating one, restart the services:

```bash
kubectl rollout restart deployment -n irmy -l app.kubernetes.io/part-of=irmy
```

### Services

Every service has the same values block:

```yaml
applicationManagement:
  replicas: 1         # with autoscaling: its minReplicas
  logLevel: ""        # empty = global.logLevel
  resources:
    requests:
      cpu: 100m
      memory: 128Mi
    limits:
      cpu: 500m
      memory: 512Mi
```

Keys: `userManagement`, `applicationManagement`, `connectionManagement`, `incidentManagement`, `pluginManagement`, `analytics`, `auditLog`, `scheduler`, `alertListener`, `api`, `ui` and `proxy` (no `logLevel`), `dbMigrator` (`resources` of the migrator init container).

| Values | Notes |
|---|---|
| `global.namespace`, `createNamespace` | The namespace (`irmy`), and whether the chart creates it (see Install) |
| `global.image.registry`, `pullPolicy`, `global.imagePullSecrets` | Where every image is pulled from |
| `global.logLevel` | Default for every service |
| `global.labels`, `annotations`, `podLabels`, `podAnnotations` | Added to every resource / pod |
| `global.podSecurityContext`, `containerSecurityContext` | Empty by default, so the chart runs on any Pod Security setup; set what your cluster requires |
| `global.podAntiAffinity` | Spread each component's replicas over nodes: `soft` (default), `hard`, or `""` |
| `global.affinity`, `tolerations`, `nodeSelector` | Scheduling for every pod of the release |
| `backend.port` | The port every backend listens on (8080) |
| `serviceAccount.create`, `name`, `annotations` | For cloud identity bindings (Workload Identity, IRSA, …) |

### Data retention

Off by default: nothing is deleted until `garbageCollection.enabled` is `true`. Then, on
`schedule` (5-field cron, UTC), every service that owns data deletes what is older than its
retention, `batchSize` rows at a time, for at most `maxDurationMinutes` per run.

| `garbageCollection.retentionMonths.` | What is deleted |
|---|---|
| `alerts` | Closed alerts (with their history and notes), by when they were closed |
| `incidents` | Closed incidents with no open action item, by when they were closed |
| `auditLog` | Audit and security events, by when they happened |
| `onCall` | On-call shifts and overrides that ended, and rotations disabled before the cutoff |

A kind left out of `retentionMonths` is never deleted.

### Optional features

| Values | Needs |
|---|---|
| `networkPolicy.enabled` | A CNI that enforces NetworkPolicy. Default-deny ingress, then only the traffic IRMy needs. With `serviceMonitor`, set `networkPolicy.metricsFrom` to where Prometheus runs |
| `podDisruptionBudget.enabled`, `maxUnavailable` | One PDB per component with `replicas > 1`: voluntary evictions (drain, node upgrades) take at most `maxUnavailable` of its pods at a time |
| `autoscaling.enabled` | metrics-server. `minReplicas` is each component's `replicas`; CPU target, and memory with `targetMemoryUtilizationPercentage` |
| `serviceMonitor.enabled` | Prometheus Operator CRDs. One ServiceMonitor per backend, scraping `/metrics` |

## Upgrades

A chart version is one tested set of images: upgrading the chart upgrades the platform. The platform version every service reports on `/status` and in metrics is the chart's `appVersion`.

On `helm upgrade` the first new pod of each service runs the migrations before it starts; they run under a database lock, so pods starting together take turns, and the ones that find nothing to do finish at once. If a migration fails, the new pods stay in `Init` and the rollout stops there, while the old pods keep serving — fix the cause and they continue. Migrations only move forward, and old pods run against the new schema during a rollout, so a release's migrations stay compatible with the previous release's code.

The chart has no Helm hooks, so ArgoCD needs no special handling.

## Uninstalling

```bash
helm uninstall irmy -n irmy
```

The database, RabbitMQ and your Secrets are untouched. With `redis.deploy` and persistence on, the cache's PersistentVolumeClaim stays too (StatefulSets never delete theirs); delete it yourself if you no longer need it. With `global.createNamespace: true` the namespace was created by the release and is deleted with it — everything in it included.
