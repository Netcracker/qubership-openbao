[[_TOC_]]

## General information

You can deploy OpenBao in one of the following topologies (the mode is derived
from the switches described in [architecture.md](/docs/architecture.md#deployment-modes)):

- **Dev mode** (`server.dev_mode.enabled: true`, the shipped default) – a
  persistent development server. It uses single-node integrated Raft storage
  on the data PVC (`server.dataStorage`), so data survives restarts, and is
  auto-initialized and auto-unsealed. Development/testing only.
- **Standalone mode** (`server.standalone.enabled: "-"`) – a single-replica
  server running a one-node integrated storage (Raft consensus) cluster on a
  PVC. Supports online Raft snapshots and can be grown in place into HA Raft.
  Not highly available.
- **HA mode with integrated Raft** (`server.ha.enabled: true` +
  `server.ha.raft.enabled: true`) – a multi-replica cluster that stores data in
  integrated Raft storage. Recommended for production.
- **HA mode with Consul** (`server.ha.enabled: true`) – a multi-replica cluster
  that uses an external Consul cluster as the storage backend.
- **External mode** (`global.externalBaoAddr` set) – no server is deployed;
  auxiliary resources target an external OpenBao address.

For component details, see the [architecture documentation](/docs/architecture.md).

## Deployment Structure

OpenBao is delivered as a single Helm chart:
- Main app: `openbao`

Depending on the selected mode, the chart deploys some of the following:
- `openbao` server StatefulSet and its config ConfigMap.
- Client, headless (`-internal`), and — in HA — active/standby Services.
- Optional UI Service, Ingress / OpenShift Route / Gateway API routes.
- Optional TLS resources (cert-manager `Certificate`/`Issuer` or a TLS secret).
- Optional observability (ServiceMonitor, PrometheusRule, Grafana dashboard).
- Optional snapshot agent CronJob for periodic Raft backups (HA Raft and
  standalone).

## Prerequisites

- **Kubernetes** >= `1.30.0` (see `charts/openbao/Chart.yaml`).
- **Helm** >= `3.x`.
- **StorageClass** – required for the integrated Raft storage used by
  standalone, dev and HA Raft. `server.dataStorage` defaults to `10Gi`,
  `ReadWriteOnce`, mounted at `/openbao/data`. Prefer SSD-backed storage: Raft
  calls `fsync` on every write.
- **cert-manager** – required only when TLS is enabled with
  `server.tls.source: certManager`.
- **Gateway API CRDs** – `TLSRoute` (`gateway.networking.k8s.io/v1alpha3`),
  `HTTPRoute` (`v1`) and `BackendTLSPolicy` (`v1`) must be installed for those
  resources to render.
- **Prometheus Operator** – its CRDs must exist before enabling
  `serverTelemetry.serviceMonitor` / `serverTelemetry.prometheusRules`.
- **Consul** – an external Consul cluster is required for HA mode without Raft.
- **OpenShift** – set `global.openshift: true` and expose the server with
  `server.route` instead of an Ingress; see `charts/openbao/values.openshift.yaml`.

## Installation

Install the chart into a namespace (examples assume the chart is available
locally under `charts/openbao`):

```bash
# Dev mode (shipped default) – experimentation only
helm install openbao ./charts/openbao -n openbao --create-namespace
```

```bash
# Standalone (single-node integrated Raft, single replica)
helm install openbao ./charts/openbao -n openbao --create-namespace \
  --set server.dev_mode.enabled=false \
  --set server.standalone.enabled=true
```

> **Upgrading from a chart version whose standalone used the `file` backend:**
> the server refuses to start on a volume with `file` data
> (`server.standalone.legacyFileDataCheck`). Migrate once with
> `bao operator migrate`, see
> [09-deployment-modes.md §8.5](/docs/chart/09-deployment-modes.md#85-migrating-a-file-backed-standalone-to-raft).

```bash
# HA with integrated Raft (recommended for production)
helm install openbao ./charts/openbao -n openbao --create-namespace \
  --set server.dev_mode.enabled=false \
  --set server.ha.enabled=true \
  --set server.ha.raft.enabled=true \
  --set server.ha.replicas=3
```

```bash
# HA with external Consul
helm install openbao ./charts/openbao -n openbao --create-namespace \
  --set server.dev_mode.enabled=false \
  --set server.ha.enabled=true \
  --set server.ha.replicas=3
```

```bash
# External OpenBao (no server deployed)
helm install openbao ./charts/openbao -n openbao --create-namespace \
  --set global.externalBaoAddr=https://openbao.example.com:8200
```

Ready-made value files for the common topologies are provided under
[`examples/`](/examples).

## Initialization and unseal

- **Dev mode** requires no manual action. The server uses single-node Raft
  storage on the data PVC and therefore starts sealed, but a `postStart`
  bootstrap
  automatically initializes it on first boot and auto-unseals it on every
  (re)start. The generated unseal key and root token are persisted on the data
  volume (`<mountPath>/bootstrap-keys.json`). Because data is on a PVC, secrets
  survive pod restarts.
- **Standalone / HA** servers start **sealed** and must be initialized and
  unsealed after install, for example:

  ```bash
  kubectl exec -n openbao openbao-0 -- bao operator init
  kubectl exec -n openbao openbao-0 -- bao operator unseal <key-share>
  # In HA, join and unseal the remaining replicas as needed.
  ```

  In standalone the unsealed server is the leader of a one-node Raft cluster:

  ```bash
  kubectl exec -n openbao openbao-0 -- bao operator raft list-peers
  kubectl exec -n openbao openbao-0 -- bao operator raft snapshot save /tmp/bao.snap
  ```
### Very important save this seal tokens and root tocket to security space!

- **Auto-unseal** can be configured by adding a `seal` stanza to
  `server.standalone.config` / `server.ha.config` (a commented GCP Cloud KMS
  example is included in `values.yaml`) or via `server.extraEnvironmentVars`.

## Kubernetes authentication

Kubernetes auth delegation is enabled by default via
`server.authDelegator.enabled: true` (binds `system:auth-delegator`) together
with `server.serviceAccount.serviceDiscovery`. This lets OpenBao validate
Kubernetes service-account tokens for the Kubernetes auth method.

## TLS Configuration

By default the chart deploys OpenBao with TLS disabled
(`global.tlsDisable: true`). Set `global.tlsDisable: false` to enable end-to-end
TLS. The server certificate is provisioned through one of three sources selected
by `server.tls.source`: `certManager`, `rawCerts` or `existingSecret`.

For the full reference (issuers, inline certs, existing secrets, SANs, TLS
version/ciphers, rotation and rollout), see
[docs/configuration.md](/docs/configuration.md).

#### Re-encrypt mode (cert-manager)

```yaml
global:
  tlsDisable: false
server:
  tls:
    source: certManager
    certManager:
      generateIssuer: true      # chart bootstraps a self-signed Issuer
  gateway:
    tlsPolicy:
      enabled: true             # BackendTLSPolicy => gateway re-encrypts to the pod
```

- cert-manager creates the certificate; the chart can bootstrap its own
  self-signed `Issuer` (`generateIssuer: true`) or use a `ClusterIssuer`
  (`certManager.clusterIssuerName`).
- The gateway terminates client TLS and opens a new TLS connection to the pod.
- Traffic flow: `Client ---HTTPS---> Gateway API ---HTTPS---> Pod`

#### Passthrough mode (rawCerts / existingSecret)

```yaml
global:
  tlsDisable: false
server:
  tls:
    source: rawCerts
    certs:
      crt: ""
      key: ""
  gateway:
    tlsRoute:
      enabled: true             # TLSRoute => gateway forwards, pod terminates TLS
```

or

```yaml
global:
  tlsDisable: false
server:
  tls:
    source: existingSecret
    secretName: my-openbao-tls
  gateway:
    tlsRoute:
      enabled: true
```

- No re-encryption; the gateway only forwards and the pod handles all TLS.
- Traffic flow: `Client ---HTTPS---> Pod`

The Gateway API resources (`TLSRoute` / `BackendTLSPolicy`) are only rendered
when the corresponding CRD is installed in the cluster.

## Web UI

The OpenBao UI is disabled by default. Enable it with `ui.enabled: true`; the
service type is controlled by `ui.serviceType` (`ClusterIP`, `NodePort` or
`LoadBalancer`) and listens on `ui.externalPort` (default `8200`).

## Monitoring

The default server configs expose Prometheus metrics on `/v1/sys/metrics`
without a token (`serverTelemetry.metrics`, enabled by default). Scraping is
disabled by default. When `serverTelemetry.serviceMonitor.enabled: true`, the
chart creates a `ServiceMonitor` (and, optionally, `PrometheusRule` alerts and
a Grafana dashboard) for the Prometheus Operator. A custom `server.*.config`
must contain the `telemetry {}` blocks itself; see
`docs/chart/10-observability.md`.

## PodDisruptionBudget Configuration

In HA mode a PodDisruptionBudget keeps a quorum available during voluntary
disruptions such as node drains or cluster upgrades. It is controlled by
`server.ha.disruptionBudget.enabled` (default `true`) and
`server.ha.disruptionBudget.maxUnavailable`.

**Warning:** a PodDisruptionBudget is only meaningful in HA mode; it is not
applicable to dev or standalone (single-replica) deployments.

## OpenBao resource profiles

The profiles below are general recommendations only. Resources should be sized
and validated for each project.

### Small (dev / testing)

| Component | Replica | CPU  | RAM   | Storage |
|-----------|---------|------|-------|---------|
| openbao (dev/standalone) | 1 | 250m | 256Mi | 10Gi |
| **Total (Rounded)** | **1** | **250m** | **256Mi** | **10Gi** |

### Medium (HA)

| Component | Replica | CPU  | RAM   | Storage |
|-----------|---------|------|-------|---------|
| openbao (ha + raft) | 3 | 500m | 512Mi | 10Gi each |
| **Total (Rounded)** | **3** | **1.5** | **1.5Gi** | **30Gi** |

### Large (HA, high load)

| Component | Replica | CPU | RAM  | Storage |
|-----------|---------|-----|------|---------|
| openbao (ha + raft) | 3 | 1 | 1Gi | 20Gi each |
| **Total (Rounded)** | **3** | **3** | **3Gi** | **60Gi** |

Resource requests/limits are set via `server.resources`; storage size via
`server.dataStorage.size`. Replica count is `server.ha.replicas`.

## Storage

- **Data** – `server.dataStorage` creates the PVC used by integrated Raft
  storage (standalone, dev and HA Raft). Defaults: `10Gi`, `ReadWriteOnce`,
  mounted at `/openbao/data`. Set `server.dataStorage.storageClass` to pin a
  StorageClass.
- **Audit** – `server.auditStorage` (disabled by default) creates a PVC mounted
  at `/openbao/audit` for audit logs; OpenBao must be configured to write audit
  logs there after initialization.
- **Retention** – `server.persistentVolumeClaimRetentionPolicy` controls PVC
  retention on delete/scale.
