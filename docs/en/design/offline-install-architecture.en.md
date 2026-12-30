# Offline Kubernetes Installation Architecture Design

English | [中文](../../zh/design/offline-install-architecture.zh.md)

## 1. Overview

The `containerized/offline-install/` deliverable deploys the OpenAN platform
onto an **existing, air-gapped Kubernetes cluster** from a self-contained
bundle transferred to the target site. It consists of three cooperating
parts:

| Part | Artifact | Role |
|------|----------|------|
| Helm chart | `chart/` | Declarative resource definitions for the OpenAN workloads |
| Installer | `scripts/install.sh` (+ `check-env.sh`, `push-images.sh`, `lib/common.sh`) | Orchestrates configuration, the in-cluster registry, infra add-ons and `helm upgrade --install` |
| Bundle | produced by `build/build-offline.sh` | Per-arch image tars, pinned binaries (helm/kubectl/crane), pinned infra manifests, chart, scripts, `SHA256SUMS` |

The installer **never uses the internet and never edits the OS or the
container runtime configuration** (`scripts/install.sh:9`). Image delivery
runs through an in-cluster `registry:2` populated with the bundled
[crane](https://github.com/google/go-containerregistry) over plain HTTP.

### Scope

- Target: a running kubeadm-style cluster (v1.33+ per `chart/Chart.yaml`
  `kubeVersion`), reachable with `kubectl` from the install node, with
  `ctr` access to the node containerd.
- Installs MetalLB and ingress-nginx from **pinned manifests inside the
  bundle** when they are absent.
- Interactive first run (prompts, masked secrets) or fully config-driven
  re-runs via `config.env`; a re-run against an existing release upgrades it
  in place (`helm upgrade --install`, revision history kept for
  `helm rollback`).

### Non-goals

- Cluster creation (see `docs/KUBEADM_CLUSTER.md` for a reference-only
  offline kubeadm build).
- Containerd trust configuration for the plain-HTTP registry — a manual
  per-node prerequisite (`docs/DEPENDENCIES.md` §2.2); the installer only
  **detects** it for the local node.
- Zero-downtime rolling semantics: the chart's Deployments use `Recreate`;
  an upgrade briefly interrupts service (see the deployment contract).
- The online/interactive line and the Compose line (see
  `online-install-architecture.en.md` and `offline-install-compose-architecture.en.md`).

---

## 2. Architecture

### 2.1 Deployment topology

```mermaid
graph TB
    subgraph "Air-gapped site"
        OP[Operator / Browser]

        subgraph "Kubernetes cluster (pre-existing)"
            subgraph "namespace: ingress-nginx"
                IG[ingress-nginx controller<br/>pinned manifest, images from REG_HOST]
            end
            subgraph "namespace: metallb-system"
                ML[MetalLB speaker + controller<br/>IPAddressPool openan-pool]
            end
            subgraph "namespace: openan (chart-managed)"
                ING_FE[Ingress: openan-frontend-ingress /]
                ING_ORC[Ingress: openan-orchestration-ingress /api/orchestrate/*]
                ING_RC[Ingress: openan-registry-ingress /registry/*, /api/registry/*]
                FE[openan-frontend x2<br/>portal 8080 / designer 80]
                RC[registry-center x2<br/>port 5000]
                OC[orchestration-center x2<br/>port 5001, sessionAffinity]
                DB[(openan-mysql / openan-postgres<br/>StatefulSet, 1 replica)]
                PVCs[hostPath / local PVs<br/>node-pinned]
            end
            subgraph "namespace: openan (installer-managed)"
                REG[Deployment openan-registry<br/>registry:2, hostPath /data/openan-registry]
                REGSVC[Service NodePort 30500]
            end
        end
    end

    OP -->|"http(s)://LB IP or NodePort"| IG
    IG --> ING_FE & ING_ORC & ING_RC
    ING_FE --> FE
    ING_ORC --> OC
    ING_RC --> RC
    RC & OC --> DB
    DB --- PVCs
    REG --- REGSVC
    Kubelet[node kubelets] -->|insecure-registry pull| REGSVC
```

Two ownership domains coexist in the `openan` namespace: the chart-managed
workloads and the **installer-managed private registry** (Deployment +
NodePort Service written directly by `install.sh:248-309`, outside the Helm
chart; removed by `uninstall.sh:95-99`). An architecture view must not
assume everything in the namespace belongs to the release.

### 2.2 Component inventory

| Resource | Kind | Name | Notes |
|----------|------|------|-------|
| Private registry | Deployment | `openan-registry` | Installer-owned; `imagePullPolicy: Never`, node-pinned, hostPath `/data/openan-registry` |
| Private registry | Service | `openan-registry` | NodePort `30500` (`REGISTRY_NODEPORT`) |
| Registry Center | Deployment | `registry-center` | 2 replicas (installer-forced), preferred antiAffinity |
| Orchestration Center | Deployment | `orchestration-center` | 2 replicas; `seed-etc` init container; Service `sessionAffinity: ClientIP` (43200s) |
| Frontend | Deployment | `openan-frontend` | portal (8080, env-driven) or workflow-designer (80, chart-managed nginx via render init container) |
| Frontend | Service | `openan-frontend` | NodePort 30191 |
| Database | StatefulSet | `openan-mysql` / `openan-postgres` | Hardcoded 1 replica; init ConfigMap creates both app databases/users |
| Database PV | PV | `openan-mysql-pv` / `openan-postgres-pv` | Optional, node-pinned, Retain |
| Ingresses | Ingress | `openan-{frontend,orchestration,registry}-ingress` | Same path contract as the online chart |
| MetalLB config | CR | `openan-pool` / `openan-l2` | From `METALLB_POOL`; applied by the installer |

### 2.3 External dependencies

| Dependency | Source | Notes |
|------------|--------|-------|
| helm / kubectl / crane | `deps/bin/` in the bundle | Pinned (helm v3.19.5, kubectl v1.34.12, crane v0.19.2); bundle binaries win over PATH (`install.sh:87-98`) |
| ingress-nginx / MetalLB | `deps/manifests/` | Pinned (controller-v1.15.1, v0.16.1); image refs sed-rewritten to `REG_HOST`, digests stripped (`install.sh:346-348, 387-389`) |
| Containerd trust | Manual per node | `certs.d/<ip>:30500/hosts.toml` + restart; check-env warns for the local node only |
| Storage | Cluster or installer | Default StorageClass, or node-pinned hostPath PVs (see §3.4) |
| LLM | Internal endpoint | Probed only when `LLM_VALIDATE=true` (off by default offline) |

---

## 3. Component Design

### 3.1 Installer flow (seven phases)

```mermaid
flowchart LR
    P1[1/7 Configuration<br/>prompts or config.env]
    P2[2/7 check-env.sh<br/>read-only detection]
    P3[3/7 Summary + confirm<br/>save_config 600]
    P4[4/7 Private registry<br/>ctr import + deploy]
    P5[5/7 Push images + add-ons<br/>crane, MetalLB, ingress-nginx]
    P6[6/7 helm upgrade --install<br/>config.values.yaml 600]
    P7[7/7 Verify<br/>pods, catalog, smoke, agents]
    P1-->P2-->P3-->P4-->P5-->P6-->P7
```

- **Configuration** (`install.sh:105-141`): interactive prompts only when no
  `--config` file and not `--yes`; secrets are read masked from `/dev/tty`
  (`common.sh:88-112`). `OC_ADMIN_PASSWORD` is a hard gate — OC refuses to
  start over HTTP without a credential (`install.sh:143-147`).
- **check-env** (`check-env.sh`, 287 lines): read-only detector — bundle
  checksum, tooling, cluster, mixed-arch nodes, storage mode, ingress,
  MetalLB pool, containerd trust, per-arch image tars, NTP/disk; optional
  LLM probe. `--soft` never exits non-zero.
- **Confirm + persist**: the effective configuration round-trips to
  `config.env` (all 57 keys, chmod 600) so re-runs are non-interactive.
- **Private registry**: the only image imported directly into containerd
  (`ctr -n k8s.io images import`, `install.sh:235-243`); the registry itself
  runs from that local image with `imagePullPolicy: Never`.
- **Push images**: `push-images.sh` uses crane — single-arch tars are pushed
  straight to the final tag; multi-arch tars are pushed to `<tag>-<arch>`
  side tags and stitched into a manifest list with
  `crane index append --insecure` (`push-images.sh:93-107`). Crane speaks
  plain HTTP and needs no Docker daemon.
- **Helm upgrade --install**: `config.values.yaml` is generated (chmod 600);
  an existing release is upgraded in place — infrastructure and Secrets are
  reused, revision history is kept, `helm rollback` can undo it. Rendered
  manifests and deployed values are retrievable any time with
  `helm get manifest` / `helm get values`.
- **Verify**: all pods Running (60×5s), registry catalog, optional agent
  examples server (`START_AGENTS_SERVER` → `kubectl exec` nohup
  `samples/start_agents_server.py`, best-effort), HTTP smoke tests on the
  three public paths.

### 3.2 Registry Center / Orchestration Center (Deployments)

Key differences from the online chart:

- **Replicas 2 + preferred podAntiAffinity** (installer sets
  `replicas: 2` for RC/OC/frontend), not the online line's single-replica
  enforcement. OC sessions remain process-local, so the Service sets
  `sessionAffinity: ClientIP` with a 12h timeout — cross-replica requests
  would otherwise 401 (`orchestration-center/service.yaml:15-23`).
- **OC `seed-etc` init container** copies the read-only image `etc/` into an
  emptyDir and renders `db_config.json` from its template — the image etc/
  is not writable at runtime (`orchestration-center/deployment.yaml:33-53`).
- **OC probes are tcpSocket :5001** — no unauthenticated HTTP endpoint
  exists (all routes 401 without a session). RC probes are httpGet on the
  agent-cards path, scheme following `https.enabled`.
- **Frontend**: portal renders its own nginx config from env
  (`BACKEND_URL`/`REGISTRY_URL`); workflow-designer uses a
  `render-nginx-config` init container (envsubst/sed into an emptyDir) so a
  read-only ConfigMap mount cannot crash the entrypoint.

### 3.3 Private registry (installer-managed)

`registry:2` pinned in the bundle, NodePort `30500`, hostPath
`/data/openan-registry` (`DirectoryOrCreate`), pinned to `REGISTRY_NODE`.
All workload image references are rewritten at install time to
`${REG_HOST}/<repo>:<tag>` (`install.sh:470-506`) — config.env carries
registry-relative refs only. `INSTALL_REGISTRY=false` assumes an external
registry at the same host and skips both deploy and push.

### 3.4 Databases and storage

The database contract is **open by design** (issue #36): neither the chart
nor the installers enumerate database types as an architectural limit. Any
backend the services support is usable — as an external SQL database with
zero chart changes, or as a bundled in-cluster backend via a documented
data-only extension path. What ships in `database.backends` today is
inventory, not a constraint:

- **Extension path A — bundled backends are data.** The chart's
  `database.backends` descriptor table (values.yaml) carries per backend:
  image, port, password env/key, static env, args, probes, data volume,
  init mount, PV/hostPath defaults, resources. A single generic pair of
  templates (`database/statefulset.yaml` + `database/storage.yaml`)
  renders whichever entry `database.type` selects; only the init ConfigMap
  (`database/init/<type>.yaml`) is per-backend, because the bootstrap SQL
  dialect differs. Adding a bundled backend = one descriptor entry + one
  init file — never a new workload/storage template, and never a change to
  validation or helpers. Workload names, labels, selectors and PV names
  are stable across such additions, so releases stay upgrade-compatible.
- **Extension path B — external backends need nothing.** Any non-empty
  lowercase type without a `database.backends` entry is external SQL: no
  database workload or storage renders; the type reaches the services
  verbatim (`PERSISTENCE_MODE` passthrough) with the generic
  `DB_HOST/DB_PORT/DB_NAME/DB_USERNAME` env, and the credential is read
  from `database.existingSecret` via `database.passwordKey`. The installer
  requires `DB_HOST` + `DB_PORT` for external types (`config.env`).
- **Current inventory (data).** Bundled: `mysql` (the line default,
  `DB_TYPE=mysql`, `mysql:8.4.3`) and `postgresql` (`postgres:15-alpine`).
  The chart's own default stays `postgresql`; the installer always emits
  `database.type` (+ the in-cluster-registry image override for bundled
  types, + host/port for external types). Both bundled backends are
  single-replica StatefulSets with utf8mb4 (mysql args) and an init script
  creating `registry_center`/`registry` and
  `orchestration_center`/`opena2a_t`. The *service-side* support matrix —
  a service constraint the installers pass through, not one they impose —
  is: registry-center accepts file, sqlite, postgresql, gauss, mysql;
  orchestration-center currently accepts file, postgresql, mysql.
- **Storage modes** (`STORAGE_MODE`): `auto` (default StorageClass when
  present, else hostPath fallback), `sc` (explicit `STORAGE_CLASS`),
  `hostpath`. The fallback creates the `openan-local` StorageClass
  (`no-provisioner`, WaitForFirstConsumer) plus a **node-pinned** PV
  (`database/storage.yaml`, PV names from the backend descriptors) so a
  multi-node cluster never schedules the database away from its data.
- MySQL mode keeps its own default hostPath (`/data/openan-mysql`, from the
  descriptor; the installer preserves the historical HOSTPATH swap).

### 3.5 Validation

The chart validates through `_helpers.tpl` `fail()`s (external types without
host/port, missing backend descriptor fields) plus a `database/validate.yaml`
that takes the bundled whitelist from the `database.backends` keys — a typo
like `postgers` dies at render time listing the valid bundled names, not as
a runtime CrashLoop. check-env/install add the shell-side gates (external
types require `DB_HOST`/`DB_PORT`; bundled types need their image tars).

---

## 4. Data Flow

### 4.1 Request flow

Identical path contract to the online line: `/` → frontend,
`/api/orchestrate(/|$)(.*)` → OC (rewrite `/$2`), `/registry` +
`/api/registry` → RC. `backend-protocol: HTTPS` annotations follow
`https.enabled` (default on), with backend certificate verification
(`proxy-ssl-verify` + per-service SNI) when `ingress.backendVerifyServer`
is set; the ingress TLS block requires `ingress.tls.enabled` and a DNS
host.

### 4.2 Configuration flow

```mermaid
flowchart LR
    A[config.env 600<br/>or interactive prompts] --> B[install.sh effective config]
    B --> C[save_config<br/>config.env 600]
    B --> D[config.values.yaml 600<br/>generated values]
    B --> L[llm_install.py + shared llm_contract<br/>revisioned LLM Secrets<br/>rc/oc-llm-keys-rev-hex]
    L --> H[kubectl create -f - stdin]
    H --> E
    T[tool/gen_certs.py openssl<br/>CA + RC/OC/ingress certs] --> S[installer-owned Secrets<br/>rc/oc tls, ingress-client,<br/>public tls, db/admin]
    S --> D
    D --> E[Helm chart]
    E --> F[Chart-rendered models ConfigMaps<br/>registry-center-models /<br/>orchestration-center-models]
    E --> G[signing auto mode<br/>genCA genSignedCert, lookup reuse]
```

LLM API keys are read from `config.env` or masked prompts only by
`llm_install.py` and submitted over `kubectl stdin` into revisioned
installer-owned Secrets; they are never inlined into values or Chart
`stringData`. The Chart renders the model ConfigMaps from canonical values.
`config.env` and generated values files remain chmod 600 and gitignored.

### 4.3 Image flow

```mermaid
flowchart TD
    B[Bundle images/*-arch.tar] -->|ctr import| R0[registry:2 local image]
    R0 --> REG[openan-registry Deployment]
    B -->|crane push --insecure<br/>+ index append| REG
    REG -->|kubelet insecure-registry pull| PODS[openan workloads]
    M[deps/manifests/*.yaml] -->|sed: refs → REG_HOST,<br/>strip digests| K8S[MetalLB / ingress-nginx]
```

---

## 5. Configuration Contract

### 5.1 config.env (57 keys; `save_config` also persists `PUBLIC_TLS_SECRET` when set)

Grouped summary (authoritative list: `config.env.example`):

| Group | Keys |
|-------|------|
| Target | `K8S_NAMESPACE` |
| Private registry | `INSTALL_REGISTRY`, `REGISTRY_NODE`, `REGISTRY_NODE_IP`, `REGISTRY_NODEPORT` |
| Infra add-ons | `INSTALL_METALLB`, `METALLB_POOL`, `INGRESS_HOST` |
| Frontend | `FRONTEND_TYPE` (`portal` default) |
| Access control | `OC_ADMIN_PASSWORD` (required) |
| Transport security | `HTTPS_ENABLED` (default true), `HTTPS_VERIFY_CLIENT`, `RC_TLS_SECRET`, `OC_TLS_SECRET`, `INGRESS_CLIENT_SECRET`, `REGISTRY_CLIENT_SECRET` (optional OC→RC), `PUBLIC_TLS_SECRET` |
| Storage | `STORAGE_MODE`, `STORAGE_CLASS`, `STORAGE_SIZE`, `HOSTPATH`, `STORAGE_NODE` |
| Database | `DB_TYPE`, `DB_PASSWORD` (required, 8+); `DB_HOST`/`DB_PORT` for external types |
| Images | `REGISTRY_CENTER_IMAGE`, `ORCHESTRATION_CENTER_IMAGE`, `WORKFLOW_DESIGNER_IMAGE`, `PORTAL_IMAGE`, `POSTGRES_IMAGE`, `MYSQL_IMAGE` (registry-relative) |
| LLM | `LLM_MODE` (`configure`/`keep`/`clear`), `LLM_HANDOFF_FILE`, `REGISTRY_{CHAT,EMBED,RERANK}_{MODEL,URL,APIKEY}`, `ORCH_{CHAT,EMBED,RERANK}_{MODEL,URL,APIKEY}`, `ORCH_A2AT_{MODEL,BASE_URL,APIKEY}`, `LLM_VALIDATE` |
| Misc | `REGISTRY_SIGNATURE_VALIDATION_ENABLED` (false — plain-HTTP topology, unsigned cards), `START_AGENTS_SERVER` |

### 5.2 Parameter resolution and override order

Parameters resolve in **two independent layers**; neither interacts with the
other.

**Layer 1 — the installer** (`install.sh`, highest priority last):

```mermaid
flowchart TD
    D1[1. Built-in defaults<br/>install.sh defaults block] -->|overwritten by| C1
    C1[2. config.env via --config<br/>load_config sources the file] -->|overwritten by| P1
    P1["3. Interactive prompts [1/7]<br/>only without --config and without --yes"] --> V1
    V1[4. Validation gates<br/>required passwords, namespace/pool/host formats] --> DER
    DER[5. Derived values, only when empty<br/>REGISTRY_NODE, REGISTRY_NODE_IP,<br/>STORAGE_NODE, REG_HOST, TLS secret names] --> SAVE
    SAVE[6. save_config<br/>effective config persisted to config.env]
```

- Interactive answers beat `config.env`, which beats the built-in defaults.
- Mode switches: `--config <file>` makes the file the sole source (prompts
  are skipped); `--yes` skips prompts and auto-confirms every question;
  neither flag given runs the interactive wizard.
- Environment variables do **not** participate: the defaults block assigns
  every key, overwriting anything exported in the shell. Secrets enter via
  `config.env` or the masked interactive prompts only.
- The effective values are exported to `check-env.sh` (which itself prefers
  exported env over its own defaults, then re-reads `--config` if given).

**Layer 2 — inside the service containers** (upstream contract, highest
priority last):

```text
server.conf  ->  server.properties  ->  REGISTRY_* / ORCH_* environment
```

Duplicate keys warn; the later-loaded source wins. In this deployment the
environment comes from the chart ConfigMaps (rendered from the generated
values) plus Secrets consumed via `secretKeyRef`/`envFrom`, so the chain
effectively is: **installer config → generated values → ConfigMap env →
overrides the image's built-in `server.conf`/`server.properties` defaults**.
The standalone `.env` file is not mounted in containers (and environment
variables take precedence over it upstream anyway).

### 5.3 Secret reference model

The installer-generated values reference Secrets exclusively
(`openan-db-credentials`, `openan-admin`, revisioned LLM key Secrets
`<release>-rc-llm-keys-rev-<16 hex>` / `<release>-oc-llm-keys-rev-<16 hex>`,
and the TLS set of §5.4) — no secret is ever inlined. The Chart renders the
fixed `registry-center-models` / `orchestration-center-models` ConfigMaps from
canonical values (or mounts an external `modelsConfigMap`) covering
chat/embed/rerank; A2AT negotiation settings are rendered from
`orchestration.a2atLlm` with its key stored in the OC revisioned Secret.
models.yaml references env names only (`api_key_env`) — keys are never
inlined. The chart itself retains the direct-helm escape hatches for every
credential
(`database.existingSecret` + `database.passwordKey`, `*.llm.*.existingSecret` +
`existingSecretKey`, `orchestration.a2atLlm.existingSecret` +
`existingSecretKey`, `orchestration.admin.existingSecret`,
`registry.tls/signing.existingSecret`, `orchestration.tls.existingSecret`).
Installer-created Secrets/ConfigMaps use unified ownership metadata
(`app.kubernetes.io/managed-by=openan-installer` plus
`openan.kubernetes.io/installer`), not legacy installer labels. Legacy shared
`openan-llm-keys` (with `registry-chat`/`orch-chat` keys), legacy labels and
old model ConfigMaps are migration-only inputs consumed once by
`migrate-legacy`; superseded revisioned LLM Secrets and adopted legacy model
ConfigMaps are marked deprecated after a successful upgrade and retained for
`helm rollback` until explicit release-scoped `cleanup`/`cleanup-legacy`
(which disables rollback to cleaned revisions).

### 5.4 PKI

No certificates ship in the bundle. **HTTPS is the default** (`HTTPS_ENABLED`
defaults to `true`): the installer generates a self-signed CA plus
per-service certificates with `tool/gen_certs.py` (openssl CLI — the online
line's tool vendors registry-center code and needs the cryptography library,
which an air-gapped host has neither of; this port keeps the same output
contract) and stores them as installer-labeled Secrets:

| Secret | Contents | Used by |
|--------|----------|---------|
| `openan-rc-tls` | `server.cer`, `server_key.pem`, `trust.cer`, `cert_pwd` | RC `tls-certs` volume (`mode=secret`) |
| `openan-oc-tls` | same | OC `tls-certs` volume (`mode=secret`) |
| `openan-ingress-client` | `tls.crt`, `tls.key`, `ca.crt` | ingress `proxy-ssl-verify` (+ mTLS client material) |
| `openan-registry-client` | `trust.cer`, `client.cer`, `client_key.pem` | OC→RC outbound verification (`clientVerifyServer`) |
| `openan-public-tls` (when `INGRESS_HOST` set) | `tls.crt`, `tls.key` | public ingress TLS termination |

The ingress **always verifies backend server certificates** against the
shared CA (`proxy-ssl-verify: on` + `proxy-ssl-secret`, SNI pinned per
service), and OC verifies the registry's server certificate on its outbound
connection (`orchestration.clientVerifyServer` + `registryClientSecret`).
Operator-provided certificates are supported by pre-creating the
Secrets and setting `RC_TLS_SECRET` / `OC_TLS_SECRET` /
`INGRESS_CLIENT_SECRET` together (`REGISTRY_CLIENT_SECRET` optional). JWS
signing material stays on the chart's
`auto` mode (Helm `genCA`/`genSignedCert`, 3650 days, `lookup` reuse). One
interface contract: `REGISTRY_JWK_PRIVATE_KEY_PASSWORD` is set to `""` in
auto mode because an empty `cert_pwd` *file* reads as `b''` and crashes the
signer. `HTTPS_VERIFY_CLIENT` (registry mTLS) remains opt-in — kubelet
httpGet probes present no client certificate.

---

## 6. Security

| Control | Implementation |
|---------|----------------|
| Secret input | Masked char-by-char read from `/dev/tty` (interactive) |
| Secret at rest | `config.env` (umask 077 at creation); generated values file contains **references only**; installer-created Secrets/ConfigMaps use unified ownership metadata (`app.kubernetes.io/managed-by=openan-installer`, `openan.kubernetes.io/installer`) for ownership checks and release-scoped cleanup; legacy labels are migration-only |
| Required credentials | `OC_ADMIN_PASSWORD` and `DB_PASSWORD` (8+ chars, no defaults) are hard gates; validated input includes namespace (DNS label), MetalLB pool format and INGRESS_HOST (DNS names only) |
| Shell hardening | `set -euo pipefail`; every best-effort probe is `|| true`-guarded so failures surface instead of being swallowed |
| Registry transport | Plain HTTP by necessity (air-gapped); trust is a documented per-node containerd prerequisite |
| In-cluster service TLS | Default on: `tool/gen_certs.py` (openssl) → installer-labeled Secrets; ingress verifies backends (`proxy-ssl-verify`); operator Secrets supported |
| Admin bootstrap | `OC_ADMIN_PASSWORD` required at the gate; seeds OC `admin` |
| Token identity | RC default `token` mode with `static_bearer` credentials |
| Bundle integrity | `SHA256SUMS` over every bundle file; check-env refuses on mismatch (detects corruption, not authenticity) |
| Uninstall safety | Every delete bounded by `--timeout`; PVs matched by `claimRef.namespace`, not names; hostPath data never touched (manual `rm -rf /data/openan-*` printed) |

**Honest caveat**: `load_config` **sources config.env as a shell file**
(`common.sh:144-145`). This line has no no-shell-eval guarantee — a
malicious config.env executes as the installer user. Mitigations: the file
is operator-owned, chmod 600, and never transferred with the bundle. (The
Compose line parses the same file name as literal data; see its
architecture doc.)

---

## 7. Extensibility

- **New chart values**: follow `chart/README.md` (full parameter tables and
  the canonical ASCII diagram); the installer's generated
  `config.values.yaml` is the wiring point for new config.env keys.
- **New bundled images**: extend `deps/infra-images.list` in
  `build/build-offline.sh` and the loops in check-env/push-images/install.
- **A dedicated ingress controller**: clusters that already run one can
  apply `docs/ingress-nginx-openan.yaml` (IngressClass `openan-nginx`) by
  hand — a documented manual alternative, not part of the automated flow.
- **Testing**: this line currently has no dedicated pytest module (the
  online chart and the Compose line carry the automated contracts);
  `check-env.sh --soft` plus a dry `helm template` over the generated values
  is the practical pre-flight.
