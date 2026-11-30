# Requirements

What must exist in your cluster before installing the IRMy chart. The chart
deploys the IRMy services only — it does not install PostgreSQL or RabbitMQ.
The cache you can bring (Redis or Valkey), or let the chart run one
(`redis.deploy: true`, Valkey).

## Kubernetes

| | Version | Why |
|---|---|---|
| Kubernetes | **1.25+** | `policy/v1` PodDisruptionBudget, `autoscaling/v2` HPA |
| Helm | **3.8+** | |

## Compute resources

What the chart asks for with its default values: one replica of each service.
Every value is a per-service setting (`<service>.resources`), so adjust them to
your load.

| Component | Pods | CPU request | Memory request | CPU limit | Memory limit |
|---|---|---|---|---|---|
| Backends: user-management, application-management, connection-management, incident-management, plugin-management, analytics, audit-log, scheduler, alert-listener, api | 10 | 100m each | 128Mi each | 500m each | 512Mi each |
| ui | 1 | 100m | 128Mi | 500m | 256Mi |
| proxy | 1 | 50m | 64Mi | 200m | 128Mi |
| **Total** | **12** | **1.15 CPU** | **1472Mi (~1.5 GiB)** | **5.7 CPU** | **5504Mi (~5.4 GiB)** |
| redis — Valkey (only with `redis.deploy`) | 1 | 50m | 128Mi | 500m | 512Mi |
| **Total with the bundled cache** | **13** | **1.2 CPU** | **1600Mi (~1.6 GiB)** | **6.2 CPU** | **6016Mi (~5.9 GiB)** |

- **The requests are the minimum** the cluster must have free to schedule IRMy.
- **Headroom for installs and upgrades.** The `db-migrator` init container
  (50m / 64Mi request) runs before each service that uses the database; it
  asks for less than the services, so it adds nothing to a pod's request. Updates are rolling with one
  extra pod at a time per service, so an upgrade briefly needs one more pod of
  each service being replaced.
- **Measured idle usage.** In our test environments with no load, each backend
  uses a few millicores of CPU and 64–130Mi of memory, about 1 GiB for the
  whole release. Real usage grows with the number of alerts, users and plugins.
  The defaults have not been sized by load testing.
- **Suggested starting point:** 2 vCPU and 4 GiB of memory available to the
  release, on top of whatever PostgreSQL and RabbitMQ need if they run in the
  same cluster.
- **Scaling out.** More replicas multiply a service's numbers. With
  `autoscaling.enabled`, budget for `autoscaling.maxReplicas` (5 by default) of
  every service that may scale.

### Storage

The services keep no data on disk: everything is in PostgreSQL. The only volume
is the bundled cache's, with `redis.deploy` and `redis.persistence.enabled`: a
PersistentVolumeClaim of `redis.persistence.size` (10Gi by default) from
`redis.persistence.storageClass` (the cluster's default StorageClass when
empty). With persistence off, it uses an `emptyDir`.

## External dependencies

You bring these. Point the chart at them with `postgresql.host`, `rabbitmq.host`
and either `redis.host` or `redis.deploy: true`; the chart refuses to render
without them.

| | Version | Notes |
|---|---|---|
| PostgreSQL | **16+** | One database shared by all services, schema configurable via `postgresql.schema`. The `db-migrator` init container creates and migrates the schema — the database itself must already exist. |
| RabbitMQ | **4+** | Quorum queues. The services declare their own exchange (`rabbitmq.exchangeName`, `irmy` by default, plus `<name>_dlx`) and queues; the user you give the chart needs permission to do so. Several environments can share one broker with a vhost each (`rabbitmq.vhost`). |
| Redis or Valkey | Redis **6.2+**, or any Valkey | The services use streams with `XTRIM MINID` (Redis 6.2). No authentication (the default), a password only, or an ACL user and password (`redis.auth`). Not needed with `redis.deploy: true`. |

Size PostgreSQL and RabbitMQ by their own documentation; the numbers above are
for the IRMy services only.

## Credentials

Each credential comes from **one** of: an existing Secret you name
(`secretName`), or an ExternalSecret the chart creates from your SecretStore
(`externalSecret`; needs External Secrets Operator, `external-secrets.io/v1`).
All of these are required except the cache's:

| values key | Holds | Notes |
|---|---|---|
| `postgresql.auth` | user + password | |
| `rabbitmq.auth` | user + password | |
| `redis.auth` | password, optionally an ACL user | No secret = no authentication; must stay empty with `redis.deploy: true` (the bundled cache has no auth) |
| `secrets.jwt` | RS256 private + public key | PEM. user-management signs tokens with the private key, every other service verifies with the public one — both must be in the same Secret. |
| `secrets.hmac` | shared secret | Signs RabbitMQ messages. Alphanumeric, 33–63 chars. |
| `secrets.encryption` | encryption key | Encrypts data at rest in PostgreSQL. Alphanumeric, 43–63 chars. |

Key names inside your Secret are yours to choose — tell the chart which key holds
what (`userKey`, `passwordKey`, `key`, `privateKeyKey`, `publicKeyKey`).

The chart cannot see edits to a Secret it does not own, so rotating one needs a
manual restart:

```bash
kubectl rollout restart deployment -n <ns> -l app.kubernetes.io/part-of=irmy
```

## Ingress or Gateway API — pick at most one

Everything is served on one host through the internal proxy, and nothing
rewrites paths, so the edge needs a single plain `/` route with no
controller-specific annotations. Parts given a host of their own (webhooks,
plugin callbacks, API, MCP) get a plain route each — see the chart's README.

| Option | Needs |
|---|---|
| `ingress.enabled` | Any Ingress controller (ingress-nginx, Traefik, ...) |
| `httpRoute.enabled` | Gateway API CRDs **v1.0+** (`gateway.networking.k8s.io/v1`) and an existing Gateway to attach to. The chart does not create the Gateway; a cross-namespace attach also needs that Gateway's listener to accept routes from your namespace (`allowedRoutes.namespaces`). |
| `proxy.service.type: LoadBalancer` / `NodePort` | Nothing — for clusters with neither of the above. Reaches everything on the app host; parts with a host of their own need routes of their own. |

TLS is the edge's business: an Ingress `tls` block, or the Gateway's listener.

## Optional

| Feature | Needs |
|---|---|
| `autoscaling.enabled` | metrics-server |
| `networkPolicy.enabled` | A CNI that enforces NetworkPolicy (Calico, Cilium, ...). Policies are silently ignored otherwise. |
| `podDisruptionBudget.enabled` | Nothing; created only for components with `replicas > 1` |
| `serviceMonitor.enabled` | Prometheus Operator CRDs (`monitoring.coreos.com/v1`) |
| `redis.deploy` with persistence | A StorageClass (the default one, or `redis.persistence.storageClass`) |
| `serviceMonitor` with `networkPolicy` | `networkPolicy.metricsFrom`: where Prometheus scrapes from |
| A mirror of the images | `global.image.registry` (all images, nginx and Valkey included), `global.imagePullSecrets` |
