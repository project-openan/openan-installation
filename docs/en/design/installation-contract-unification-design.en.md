# OpenAN Installation Contract Unification Architecture Change Design

[中文](../../zh/design/installation-contract-unification-design.zh.md) | English

## 1. Background and Problem

OpenAN currently exposes multiple installation methods across different deployment targets and artifact sources:

| Method | Entry point | Target | Artifact source | Configuration input |
|---|---|---|---|---|
| `binary/one-click` | `install.sh` / `uninstall.sh` | Host binary/systemd/nginx/local DB | Online downloads/local builds | Literal `config.env` + flags |
| `binary/offline-install` | `install.sh` / `uninstall.sh` | Host binary/systemd/nginx/local DB | Offline package | Literal `config.env` + flags |
| `containerized/online-install` | `install.sh` + `configure.py` | Kubernetes/Helm | Online images/Chart/source archives | Interactive wizard + `deployment.generated.json` |
| `containerized/offline-install` | `scripts/install.sh` + bundle | Kubernetes/Helm | Offline bundle/local images | `config.env` + bundle |
| `containerized/offline-install-compose` | Compose entry scripts | Single-host Docker Compose | Offline Compose bundle | `config.env` + Compose values |

These entry points evolved independently, resulting in:

- Inconsistent action semantics across install/reconfigure/upgrade/keep/clear/cleanup/uninstall.
- Different parameter names, defaults, precedence and meaning for the same concepts; target-specific fields mixed into generic configuration.
- Entry points coupled to behavior: Bash scripts, Python wizard and Chart/Compose rendering each maintain separate defaults and validation.
- Inconsistent lifecycle behavior for ownership, migration, Pod/container/service rollout, rollback retention, explicit cleanup and default uninstall.
- Lack of reusable cross-entry contract tests and legacy behavior golden baselines, making architecture refactors prone to silent regressions.
- Inconsistent security boundaries for secrets in values/env/logs/temp files/handoffs/child-process environments.

The completed LLM semantics unification validated the pattern of a shared contract core, explicit domain adapters, migration, retirement and explicit cleanup. This design extends that pattern to the whole installation system.

## 2. Goals and Non-Goals

### 2.1 Goals

1. Establish a shared installation contract core across `binary/containerized`, `online/offline`, and `Kubernetes/binary/Compose`.
2. Unify configuration schema, CLI/action semantics, interactive/non-interactive boundaries, validation, output and exit codes.
3. Isolate physical deployment differences in target adapters and artifact acquisition differences in artifact providers.
4. Retain backward-compatible adapters for old entries, with golden baselines, shadow comparison, phased cutover and rollback.
5. Unify resource ownership, migration, rollback retention, deprecated retention, explicit cleanup and uninstall boundaries.
6. Establish a secure, testable, auditable cross-entry contract test matrix.

### 2.2 Non-Goals

- Do not force binary, Kubernetes and Compose to use the same low-level tools or identical resource names/directory layouts.
- Do not change business service protocols, authentication models, image internals or data schemas.
- Do not introduce a centralized control plane or remote installation service; installers remain local/CI executable tools.
- Do not redefine domain rules such as LLM in this architecture; reuse existing shared domain contracts as canonical schema capabilities.
- Do not promise byte-for-byte unchanged output for every legacy behavior after old logic is removed; promise equivalent observable contract semantics during the compatibility window.

## 3. Target Architecture

### 3.1 Layered Architecture

```mermaid
graph TB
    subgraph "Entry wrappers"
        B1[binary/one-click install.sh]
        B2[binary/offline-install install.sh]
        C1[containerized/online-install install.sh / configure.py]
        C2[containerized/offline-install scripts/install.sh]
        C3[containerized/offline-install-compose entry]
    end

    subgraph "Shared installer core"
        CLI[CLI / action state machine / plan-apply]
        CFG[Canonical config load, compatibility adapters, validation, precedence]
        LIFE[Ownership / migration / retirement / cleanup / output / exit codes]
        DOMAIN[Domain contracts: LLM/database/TLS/security]
    end

    subgraph "Artifact providers"
        ON[online provider: remote resolution/download/version/fallback]
        OFF[offline provider: bundle/SHA/architecture/bundled tools]
    end

    subgraph "Target adapters"
        K8S[kubernetes adapter: Helm/Chart/K8s resources]
        BIN[binary adapter: systemd/nginx/local DB/files]
        CMP[compose adapter: Compose project/container/volume]
    end

    B1 & B2 & C1 & C2 & C3 --> CLI
    CLI --> CFG
    CLI --> LIFE
    CLI --> DOMAIN
    CLI --> ON & OFF
    CLI --> K8S & BIN & CMP
```

### 3.2 Responsibility Boundaries

| Layer | Responsibilities | Forbidden |
|---|---|---|
| Entry wrappers | Minimal bootstrap, entry-specific argument parsing, call core | No defaults/validation rules/domain semantics; no direct lifecycle implementation |
| Contract core | Canonical config, action state machine, plan/apply, state/output, compatibility adapters, domain rules | No target-specific resource implementation |
| Artifact providers | Resolve logical artifacts to source/version/integrity/plan | Do not alter config/action/lifecycle semantics; do not branch target behavior on online/offline |
| Target adapters | Capability declaration, physical resource mapping, render/preflight/apply/verify/status/rollback/uninstall/cleanup | Do not reinterpret config/defaults; do not execute undeclared capabilities; do not bypass core gates |
| Domain modules | Unified semantics for a domain (e.g., LLM Secret/revision/values) | Do not duplicate rules per entry point |

### 3.3 Key Principles

1. **Unified contract, adapted implementation**: unify actions, parameters, lifecycle, security and output; targets define physical resources.
2. **Orthogonal artifacts**: online/offline only differ in acquisition, not in configuration, resource update, rollback or cleanup semantics.
3. **Plan/apply separation**: all validation, rendering and ownership preflight happen in plan phase; apply only executes an accepted plan.
4. **Explicit compatibility and deprecation**: old entries/configs pass through compatibility adapters; unmappable values fail closed.
5. **Non-regression first**: data, non-LLM credentials, ports/TLS/auth semantics and old deployment availability are cutover blockers.

## 4. Canonical Configuration Model

### 4.1 Configuration Domains

A versioned schema contains stable domains:

| Domain | Content |
|---|---|
| `target` | Target selection (binary/kubernetes/compose) and target-specific fields (namespace/release, install_dir/systemd, Compose project/ports, etc.) |
| `components` | Component selection (registry/orchestration/frontend), versions/tags/digests, image sources, build/artifact options |
| `database` | Bundled/external database type, connection, credential Secret refs, storage/PV, bundled DB size |
| `llm` | chat/embed/rerank/A2AT, model/URL, dedicated Secret refs/revision, migration/cleanup policy |
| `network/tls` | Public entry, bind addresses/ports, HTTP/HTTPS, certificate/CA refs, proxy/ingress/nginx |
| `storage` | Runtime/persistent storage, volumes/PVCs/directories, storage classes, retention |
| `auth/signing` | Admin bootstrap credential refs, auth mode, signing/trust refs, integration tokens |
| `lifecycle` | Default retention, upgrade/migration policy, explicit cleanup/purge, state/ownership record |

Target-specific fields stay in their target domain. Unsupported capabilities/fields fail closed before side effects.

### 4.2 Precedence and Validation

- Unified precedence: `explicit CLI > config file > schema defaults`.
- Pre-effects validation: types, ranges, enums, conditionally required fields, mutual exclusion, target capability matrix, artifact availability, render and ownership preflight.
- Errors identify field path, reason and remediation. Unknown/unsupported fields are rejected, never silently ignored.

### 4.3 Input vs Resolved Result

- User input (legacy `config.env`, `deployment.generated.json`, Helm values, Compose env) is parsed by entry/compatibility adapters.
- Core produces canonical config and a deterministic, comparable, dry-run-capable resolved plan.
- Generated values/plan/status summaries contain only non-secret fields or Secret references; plaintext secrets are never persisted.
- Legacy keys/flags are converted through explicit compatibility maps with deprecation warnings; unmappable semantics fail closed.

### 4.4 Secret Model

- Schema distinguishes Secret references from secret input; secrets use protected input or dedicated Secret mechanisms.
- Files containing secrets must satisfy permission checks; processing never prints secret values.
- Generated values, plans, handoffs, logs and error summaries contain no plaintext secrets.
- All targets share the same secret handling contract; adapters cannot weaken it.

## 5. CLI and Action Contract

### 5.1 Action Model

All entries uniformly support:

| Action | Semantics |
|---|---|
| `install` | Fresh install or idempotent rerun; applies plan and preserves data/credentials required by contract |
| `reconfigure` | Update installed target from new config; shares plan/apply semantics with install |
| `upgrade` | Version/artifact upgrade; retains rollback resources and keeps old version available on failure |
| `migrate` | One-time legacy layout/config/ownership migration; supports dry-run/handoff/validation/rollback |
| `status` | Non-secret summary of target state, versions, ownership and retained resources |
| `verify` | Verify real health, version/config consistency, ownership and persisted refs; non-zero on mismatch |
| `uninstall` | Remove application by default while retaining data/credentials per contract and listing retained items |
| `cleanup` | Explicit cleanup of deprecated owned resources; supports dry-run and states rollback boundary |

### 5.2 Unified Entry Parameters

Common semantic flags: `--config <file>`, `--target <kubernetes|binary|compose>`, `--mode <interactive|noninteractive>`, `--dry-run`, `--keep-data|--purge`, `--cleanup-legacy`, `--values`/target values input, `--yes`/confirmation semantics, `--help`. Legacy flags are mapped by compatibility adapters; entries must not retain conflicting semantics.

### 5.3 Interactive vs Non-Interactive

- Interactive only collects input/confirmations; validation, planning, execution and exit codes share the same path.
- Non-interactive never waits for terminal input; missing required fields or invalid values fail immediately with zero side effects.
- `--dry-run` and real execution share the same plan validation path and accurately report actions/resource changes.

### 5.4 Output and Exit Codes

- Unified steps/status, plan/change summary, retained/cleanup list, next commands and remediation.
- Stable exit code categories: success, parameter/config validation failure, runtime/target failure, user cancellation/precondition not met.
- Logs/summaries/errors are sanitized and contain no secrets.

## 6. Target Adapter Contract

Every adapter declares target name, supported capability matrix, target-specific fields/limits, validate/config-mapping/render/preflight/apply/status/verify/rollback/uninstall/cleanup behavior, ownership/state mechanism, explicit unsupported errors, and integration with shared domain modules.

### 6.1 Kubernetes / Helm Adapter

- Maps canonical config to Chart/values; Chart is the declarative source of truth for K8s resources.
- Pre-apply gates: real `helm lint/template`, Helm ownership, installer Secret ownership, ConfigMap conflict checks.
- Namespace/release/installer ownership scopes; refuses foreign resources.
- Lifecycle via Helm install/upgrade/wait, verify, helm rollback, explicit cleanup/uninstall; old resources retained deprecated until explicit cleanup.
- Database/storage/network/TLS/LLM combinations validated fail-closed; replica/resource constraints explicit.
- `status/verify` checks release, Pod readiness, key health, config/schema/version/ownership without exposing secrets.

### 6.2 Binary Adapter

- Maps canonical config to host directories, service units (systemd or supported non-systemd mode), nginx, venv, local DB files/packages.
- Preflight checks OS/arch, root/sudo, tools, ports, directory/file conflicts, service/ownership conflicts; zero side effects, never kills unrelated processes.
- Idempotent rerun preserves data/credentials; generated config and secrets separated with secure permissions; state/ownership record auditable.
- `status/verify` checks service status, ports/health, config/version/ownership; default `uninstall` retains data/config/PKI, explicit `purge` removes only owned data/packages/repo config and states rollback boundary.

### 6.3 Compose Adapter

- Maps canonical config to explicit Compose project name, compose file, env/secret files, containers/networks/volumes/ports.
- Preflight validates schema/Compose rendering, image/artifact availability, port/path/volume conflicts; secrets not written into ordinary Compose files/logs.
- Lifecycle uses project isolation and idempotent up/recreate/status/verify/uninstall; upgrades retain data volumes; failures keep old version available; cleanup scoped to this project.
- `status/verify` checks containers/health/ports/config/version/ownership and never touches other Compose projects on the host.

## 7. Artifact Source

### 7.1 Unified Artifact Plan

Logical artifacts include component, version/tag, optional digest and target platform. Providers return source type (online/offline), actual version, location, integrity/architecture validation and required tools/images. Target adapters consume only resolved artifact plans.

### 7.2 Online Provider

- Fetches component/image/Chart/manifests from declared sources with configurable timeout/retry and explicit version fallback (recorded/reported).
- Failure during acquisition fails before target side effects; no silent version/source changes.

### 7.3 Offline Provider

- Uses only local bundle/images/tools; preflight validates bundle checksum, required files, target architecture and tool availability.
- Missing/corrupt/architecture mismatch fails closed with no silent network fallback.
- Prefers bundle-provided tools (kubectl/helm/crane/images/shared Python modules) using resolved paths passed to shared modules/child processes.

## 8. Lifecycle, Ownership, Migration, Rollback and Cleanup

### 8.1 Unified Ownership

- Each target defines own-resource identification understood by core (K8s labels/annotations/Helm metadata; binary install manifest/state; Compose project labels/state).
- Foreign resource conflicts reject overwrite; legacy layouts/labels are converted only through explicit migration.
- New resources write only current ownership metadata; legacy compatibility exists only in migration adapters.

### 8.2 Migration and Retirement

- Migration supports dry-run, handoff/state, failure rollback and idempotent rerun.
- Old resources are marked deprecated and retained after successful upgrade, not deleted by default; failures preserve old version.
- Unmappable legacy semantics fail closed with actionable migration guidance.

### 8.3 Rollback and Explicit Cleanup

- Default upgrade/reconfigure never deletes resources needed for rollback. Explicit cleanup deletes only deprecated owned resources in target/namespace/release/installer/project scope, supports dry-run.
- After cleanup, rollback to revisions referencing deleted resources is unsupported and must be stated in output/docs.
- Default uninstall retains data/credentials/PKI; explicit purge/cleanup requires confirmation and reports deleted/retained items.

## 9. Security Design

1. Secrets flow only in memory and controlled channels (e.g., kubectl stdin, protected input, permission-checked files), never argv/logs/errors/values/handoffs/unnecessary temp files.
2. Secret-bearing config files require secure permissions checked before load; errors are sanitized.
3. Child environments strip passwords/tokens/secrets/API keys; tool invocations use resolved paths and controlled environments.
4. Generated artifacts contain only non-secret config/refs; handoffs/state files use atomic writes, secure permissions and reject symlinks/non-regular files where supported.
5. Cleanup/migration/uninstall verify ownership and never delete external/other release/project resources; failures warn or roll back without masking primary errors.
6. Cluster/RBAC/container permissions remain governed by target environments; installer does not escalate privileges or bypass authn/authz.

## 10. Verification and Release Guarantees

### 10.1 Golden Baseline

- Capture normalized golden/characterization behavior for all 5 entries: help/flags, exit codes, config parsing/defaults, artifact plans, rendered resources/files/services/ports, lifecycle/cleanup lists and key output.
- Compare semantics ignoring timestamps/UIDs/order; avoid brittle string-only assertions.
- Every legacy behavior difference must be explained and added to a reviewed allowlist.

### 10.2 Shadow and Compatibility Cutover

- Internal `legacy` / `shadow` / `core` modes: shadow generates old/new plans/render results from same input without changing target, differences block cutover; legacy remains available for rollback.
- Legacy flags/config pass through compatibility adapters; unmappable values fail closed. Old/new entries must not maintain independent defaults/validation.
- Cut over per target/entry, retaining legacy path and rollback until compatibility window ends.

### 10.3 Contract and Fault-Injection Tests

- Cross-entry conformance matrix covers actions, parameter precedence, interactive/non-interactive equivalence, unknown/unsupported fields, failure zero side effects, idempotency, rollback/cleanup/uninstall, secret redaction and exit codes.
- Use real Helm/Compose/system services/cluster fixtures; prepare old-version installation fixtures to validate upgrade/migration/data/non-LLM credential retention/rollback.
- Fault injection covers render failure, missing/corrupt artifacts, permission/RBAC denial, network timeout, port/file/resource conflicts, service/container start failures and disk/path errors.
- Every target has exit criteria; failure blocks changing default path or deleting old entry logic.

### 10.4 P0 Non-Regression Checklist

- Existing installations upgrade/rerun/rollback; DB/PVC/volume/directories are preserved.
- Non-LLM credentials are never unexpectedly modified/reset; ports/TLS/auth semantics unchanged.
- Render/preflight/permission failures have zero side effects; foreign resources are not overwritten/deleted.
- Secrets never leak to logs/values/handoffs/temp/argv/unrelated child processes.
- Cleanup/uninstall scope and rollback boundaries are predictable and auditable.

## 11. Phased Rollout and Rollback

1. **Inventory and baseline**: inventory 5 entries, collect golden baselines and target capability matrix, add contract tests mapping current behavior.
2. **Core and compatibility adapters**: implement canonical schema, config compatibility, action state machine, plan/apply/status/verify, legacy/shadow/core mechanism and core tests; keep current entry behavior unchanged.
3. **Containerized Kubernetes convergence**: online/offline share Kubernetes adapter + artifact provider, retain old flags/config compatibility; real Helm/cluster upgrade/rollback/migration acceptance.
4. **Binary convergence**: `binary/one-click` and `binary/offline-install` share binary adapter; validate legacy config.env, systemd/nginx/DB, uninstall/purge, data retention and distro compatibility.
5. **Compose convergence**: `offline-install-compose` uses Compose adapter; validate legacy config adapter, project isolation, volume lifecycle, failure retention and cleanup boundaries.
6. **Deprecation cleanup**: remove duplicate entry logic, remove deprecated flags/adapters by version window, update unified guides/capability matrix/architecture docs and run full contract matrix.

Rollback strategy: retain legacy path/compatible config each phase; core can switch back to legacy; state/ownership records keep old resources identifiable; failure at any phase does not break previous working install/uninstall behavior.

## 12. Risks and Mitigations

| Risk | Mitigation |
|---|---|
| Core coupling causes broad regressions | Phased per-target/domain rollout, small stable core interface, reuse shared domain modules |
| Compatibility layer accumulates forever | Explicit deprecation window/removal, migration tests lock mappings, keep out of core |
| Capability matrix diverges from real Chart/scripts | Spec/contract tests drive capabilities, unsupported fail closed, update matrix with Chart/script changes |
| Golden baseline brittle or misses semantic diffs | Normalized comparison + reviewed allowlist + real env/legacy fixtures + shadow dual-run |
| Migration/cleanup deletes data or foreign resources | Ownership/scope preflight, dry-run, retain deprecated by default, explicit cleanup confirmation and rollback boundary docs |
| Python core unavailable on minimal host/bundle | Minimal entry bootstrap (detect/install/bundle runtime and modules), offline bundle self-contained and verified |

## 13. Detailed Architecture Design

### 13.1 Target Module Layout and Dependency Direction

Implementation may adjust filenames/packaging to match the language and bundle layout, but module responsibilities and dependency direction remain:

```text
installer/
  core/
    cli.py            # unified CLI, action dispatch, exit codes
    schema.py         # canonical schema/version/compatibility/validation
    pipeline.py       # config -> artifact -> target preflight -> plan/apply/verify
    state.py          # action state machine, state/ownership abstraction
    output.py         # text/JSON output, redaction, diagnostics
    compatibility.py  # legacy entry/config adapter registry
  artifacts/
    base.py           # ArtifactProvider/ArtifactPlan interfaces
    online.py
    offline.py
  targets/
    kubernetes/       # Helm/Chart/K8s resource adapter
    binary/           # systemd/nginx/local DB/file adapter
    compose/          # Compose project/container/volume adapter
  domains/
    llm.py            # reuse/wrap existing shared LLM contract
    database.py
    tls.py
    security.py
```

Dependency direction is fixed:

```text
entry wrapper -> core.cli/core.pipeline -> artifacts/targets/domains -> external tools
```

- Target adapters do not import entry scripts or call other targets.
- Artifact providers do not import target resource implementations and do not change configuration semantics based on online/offline.
- Domain modules contain no target-specific paths/resources; target adapters consume domain plans.
- Existing `containerized/common/llm_contract.py` is the first shared LLM contract; `domains/llm` reuses/converges it without duplicating rules.

### 13.2 Core Data Structures

Core uses deterministic JSON-compatible models (implementable with Python stdlib, no third-party parser dependency):

| Structure | Main content | Contains secrets |
|---|---|---|
| `CanonicalConfig` | schema version, target, components, database, llm, network/tls, storage, auth/signing, lifecycle | No; Secret refs only |
| `ResolvedConfig` | default-resolved/compatibility-normalized config and config digest | No |
| `SecretInputs` | in-memory-only secret input/resolved values | Yes; never serialized/logged |
| `ArtifactPlan` | component, target version, digest/arch, source type, locator, integrity result | No |
| `TargetCapabilities` | target name, supported capabilities/fields, constraints, unsupported reasons | No |
| `ExecutionPlan` | action, target, resources/changes, preconditions, retained, cleanup, output summary | No |
| `ApplyResult` | created/updated resources, failures, state record, retirement candidates | No |
| `VerifyReport` | checks, expected/actual, status, exit recommendation | No |
| `OwnershipRecord` | target scope, resource IDs, owner, lifecycle, revision, schema version | No |

Example canonical config:

```json
{
  "schemaVersion": "1",
  "target": {
    "type": "kubernetes",
    "kubernetes": {"namespace": "openan", "release": "openan"}
  },
  "components": {
    "registry": {"enabled": true, "version": "v1.2.0"},
    "orchestration": {"enabled": true, "version": "v1.2.0"},
    "frontend": {"enabled": true, "type": "workflow-designer", "version": "v1.2.0"}
  },
  "database": {
    "mode": "bundled", "type": "postgresql",
    "credentials": {"existingSecret": "openan-pg", "key": "postgres-password"}
  },
  "llm": {
    "registry": {
      "chat": {
        "model": "model-a",
        "url": "https://llm.example/v1/chat/completions",
        "credentials": {"existingSecret": "openan-rc-llm-keys-rev-abc", "key": "registry-llm-chat-api-key"}
      }
    }
  },
  "lifecycle": {"retainDeprecated": true, "cleanupPolicy": "explicit"}
}
```

### 13.3 Configuration Pipeline

```text
1. Parse entry arguments/interactive input or config source (env/JSON/values)
2. Compatibility adapter converts legacy keys/flags to canonical raw + deprecations
3. Schema validation + defaults + type/range/conditional/mutual-exclusion checks
4. Validate target capability matrix and target-specific fields
5. ArtifactProvider resolves/verifies ArtifactPlan
6. TargetAdapter validate/render/preflight (including ownership)
7. Build immutable ExecutionPlan + digest; dry-run returns here
8. User confirmation/non-interactive apply
9. TargetAdapter apply + state/ownership record
10. Verify; mark superseded resources deprecated on success
11. Emit non-secret summary; cleanup/uninstall only on explicit action
```

Any Issue from steps 2-6 returns `severity/path/code/message/remediation`; blocking issues prevent step 8. `SecretInputs` exists only in controlled steps 1-9 context and never enters `ResolvedConfig`, `ExecutionPlan`, state files or output.

### 13.4 CLI Grammar, State Machine and Exit Codes

Conceptual core CLI syntax (legacy `install.sh` remains a thin wrapper mapped to the same semantics):

```bash
openan-install <install|reconfigure|upgrade|migrate|status|verify|uninstall|cleanup> \
  [--config FILE] [--target kubernetes|binary|compose] \
  [--mode interactive|noninteractive] [--dry-run] [--output text|json] \
  [--keep-data|--purge] [--cleanup-legacy] [--yes] [--help]
```

State machine:

```mermaid
stateDiagram-v2
    [*] --> LoadConfig
    LoadConfig --> Validate
    Validate --> FailedValidation: issue(blocking)
    Validate --> ResolveArtifacts
    ResolveArtifacts --> TargetPreflight
    TargetPreflight --> PlanReady
    TargetPreflight --> FailedPrecondition: conflict/unsupported
    PlanReady --> [*]: dry-run
    PlanReady --> Apply
    Apply --> Verify: success
    Apply --> FailedApply: error
    Verify --> Completed: pass
    Verify --> FailedVerify: mismatch
    Completed --> [*]
```

Documented exit-code contract:

| Exit code | Category |
|---|---|
| 0 | Success (or successful dry-run/status/verify) |
| 2 | Argument/config/schema validation failure |
| 3 | Precondition failure (unsupported capability, ownership conflict, environment, cleanup refused) |
| 4 | Artifact/target apply runtime failure (download/deploy/start failure) |
| 5 | Post-apply verify failure |
| 6 | User cancellation or interaction required in non-interactive mode |

`--output json` returns a unified structure with action/status/exitCode/target/schemaVersion/changed/retained/cleanup/warnings/verification; all fields are secret-redacted.

### 13.5 Target Adapter Interface and Sequence

```python
class TargetAdapter(Protocol):
    name: str
    def capabilities(self) -> TargetCapabilities: ...
    def validate(self, config: ResolvedConfig, artifacts: ArtifactPlan) -> list[Issue]: ...
    def render(self, config: ResolvedConfig, artifacts: ArtifactPlan) -> RenderedArtifacts: ...
    def preflight(self, config: ResolvedConfig, rendered: RenderedArtifacts) -> list[Issue]: ...
    def plan(self, action: str, config: ResolvedConfig, rendered: RenderedArtifacts) -> TargetPlan: ...
    def apply(self, plan: TargetPlan, state: OwnershipRecord | None) -> ApplyResult: ...
    def status(self, scope: TargetScope) -> StatusReport: ...
    def verify(self, scope: TargetScope, expected: TargetPlan) -> VerifyReport: ...
    def rollback(self, scope: TargetScope, revision: str) -> ApplyResult: ...
    def uninstall(self, scope: TargetScope, options: UninstallOptions) -> ApplyResult: ...
    def cleanup(self, scope: TargetScope, options: CleanupOptions, dry_run: bool) -> CleanupResult: ...
```

```mermaid
sequenceDiagram
    participant W as Entry wrapper
    participant C as Contract core
    participant A as ArtifactProvider
    participant T as TargetAdapter

    W->>C: parse entry/load canonical config
    C->>C: schema + target capability validation
    C->>A: resolve/verify artifacts
    A-->>C: ArtifactPlan
    C->>T: validate + render + preflight
    T-->>C: TargetPlan / Issue[]
    alt dry-run
        C-->>W: ExecutionPlan (no target side effects)
    else apply
        C->>T: apply(plan, state)
        T-->>C: ApplyResult
        C->>T: verify(scope, expected)
        T-->>C: VerifyReport
        C-->>W: ExecutionResult + non-secret summary
    end
```

- `render` is side-effect free; `preflight` only inspects environment/ownership; `apply` is the first write phase.
- Target preflight checks physical environment conflicts, permissions, ports, versions and resource ownership; core blocks any Issue before `apply`.
- Domain modules are invoked by adapter through explicit interfaces at validate/render/apply/verify/cleanup, e.g., LLM domain supplies Secret/model/value plans, database domain supplies connection/init/probe plans.

### 13.6 Target State Records and Ownership

| Target | State/ownership record | Key constraints |
|---|---|---|
| Kubernetes | Helm release history + resource labels/annotations + installer Secret/ConfigMap ownership | namespace/release scope, fixed Chart name conflict preflight, retained dependencies |
| Binary | Versioned state manifest in install dir (extended `.openan-install-state`) + file/service/package ownership | Paths/services/local DB packages/nginx/repo configs tracked; shared software kept |
| Compose | Compose project name/labels + managed state manifest | Only own project containers/networks/volumes; other host projects isolated |

`OwnershipRecord` includes `schemaVersion`, `target`, `scope` (namespace/release, install dir, project), `resources` (kind/name/owner/lifecycle/retention/checksum), `engineVersion`. Upgrade/cleanup cross-checks record against actual target ownership; incomplete records warn and refuse destructive operations.

### 13.7 Migration, Failure Rollback and Explicit Cleanup Algorithms

**Migration (legacy -> canonical)**:

1. `--dry-run` scans legacy labels/config/resources and builds migration plan/conflicts without writes.
2. Prevalidate canonical mapping, resolvable real resources and target/state/handoff path writability; unmappable/missing semantics fail closed.
3. Snapshot metadata/state to be changed; prevalidate new resource name/ownership conflicts.
4. Create immutable/new-revision resources, convert ownership, mark old resources deprecated, atomically write handoff/state.
5. Any failure deletes resources created this run, restores patched metadata from snapshot, keeps old resources usable, returns sanitized rollback failure summary.
6. Success applies target changes/verifies; old resources stay deprecated for rollback, not physically deleted until explicit cleanup.

**Cleanup algorithm**:

1. Enumerate candidates by target scope + installer/project + ownership.
2. Filter `lifecycle=deprecated` excluding active revisions; unknown/active/foreign resources skipped with warnings.
3. `--dry-run` prints full list and exits; before real delete re-check owner/lifecycle/UID or state checksum per resource.
4. Delete sequentially, collect failures; failures do not roll back current successful install, emit sanitized warning/manual list.
5. Explicitly report which old revisions/rollback paths are no longer available.

**Failure recovery**: pre-apply failures have zero side effects; apply failure rolls back incomplete changes per target or preserves old version runnable; verify failure is reported as failure with diagnostics/rollback path, never announced as success.

### 13.8 Detailed Secret Data Flow

```text
Online interactive input / offline 0600 config / pre-created Secret refs
  -> process-memory SecretInputs (never written to normal config/values/logs)
  -> target adapter submits via controlled channel
       Kubernetes: kubectl stdin JSON/base64
       Binary: 0600 secret file or protected env
       Compose: dedicated 0600 env/secret file/external Secret
  -> generated artifacts store only Secret refs/non-secret config
  -> status/verify/cleanup inspect metadata/refs without echoing secret values
```

- Config permission checks happen before load; errors contain paths/fields, not values.
- Subprocess environments strip `*_PASSWORD`, `*_TOKEN`, `*_SECRET`, `*_API_KEY`/`*APIKEY`; only minimal variables pass to required helpers.
- Handoff/state files use `0600`, atomic replace and symlink rejection where supported; platforms without exact mode checks still enforce equivalent access control.
- Outputs, exceptions, logs, templates and rendered plans pass through unified redaction/no-secret-serialization rules.

### 13.9 Legacy Entry Compatibility Adapter Design

Compatibility adapters use declarative mappings rather than scattered `if legacy` in core:

```text
LegacyMapping(entry, source_type, source_key/flag, canonical_path, adapter_fn,
              transform, conflict_policy, deprecated_in, remove_in)
```

- Entry wrapper collects legacy args/files and invokes the legacy adapter to canonical raw; core sees only canonical.
- If multiple legacy sources produce conflicting canonical values, fail closed and require explicit disambiguation; entries never pick winners independently.
- Unmappable or target-mismatched legacy semantics fail with migration guidance, never silently dropped.
- Compatibility metadata stores key names/mappings only, no secret values; deprecation output uses a uniform format visible in help/status.
- Shadow comparison: compatibility layer provides legacy plan entry; core provides canonical plan; normalized comparator diffs them.

### 13.10 Golden, Shadow and Test Harness Architecture

**Golden baseline** per entry/target/action:

```text
golden/<entry>/<target>/<action>/
  cli.json              # help/flags/exit codes/key output structure
  config.json           # defaults/resolved values/sources (redacted)
  artifacts.json        # artifact version/source (redacted)
  rendered/             # Helm manifest / Compose config / binary file tree/unit list
  lifecycle.json        # plan/retain/cleanup/rollback list
```

Comparator normalizes snapshots: sort maps/resources, strip timestamps/UIDs/temp paths/random revisions, replace secret values with refs. Differences are `blocking/allowed`; allowlist entries record path/reason/owner/expiry and must be re-reviewed when expired.

**Shadow runner**: internal `legacy`/`shadow`/`core` mode (public flag/env only if exposed in spec). Shadow runs old and new plan/render from same input without real apply; comparator reports normalized differences; unapproved differences return non-zero so equivalence is proven before switching to core.

**Fixture and real-environment matrix**:

| Layer | Environment | Coverage |
|---|---|---|
| Unit | local/CI | schema, adapter interfaces, state machine, compatibility, redaction |
| Helm/K8s | real Helm lint/template + kind/test cluster | Chart contract, upgrade/rollback/migration/ownership/cleanup |
| Binary | supported distro VMs (systemd and non-systemd) | files/services/nginx/local DB/uninstall/purge/port conflicts |
| Compose | Docker host | Compose render, project isolation, volume/data retention, cleanup |
| Offline | no-network bundle host | checksum/arch/toolchain/module integrity/no-network install |

**Fault-injection matrix**: config/render failure, missing/corrupt/mismatched artifacts, permission/RBAC denial, port/file/volume conflicts, service/container start failure, network timeout/interruption, state/handoff write failure, mid-cleanup failure. Each asserts zero side effects or old-version preservation and retry/rollback semantics.

### 13.11 Phased Release Gates and Rollback Actions

| Phase | Entry condition | Exit gate | Rollback action |
|---|---|---|---|
| 0 Baseline | Current-state inventory done | Reproducible golden, contract test harness runnable | No code cutover; baseline only |
| 1 Core/Config | Baseline frozen | Schema/compat/core/adapter unit tests pass; shadow framework works; no target side effects | Keep entries on legacy path |
| 2 Kubernetes | Core/Config passes | online/offline shadow diffs zero (or approved); real Helm/K8s fresh/rerun/upgrade/migrate/rollback/cleanup/fault tests pass | Switch entry/engine back to legacy; keep old release/resources |
| 3 Binary | Phase 2 passes | Representative distro VM install/upgrade/uninstall/purge, legacy config.env, data/service/port/repo tests pass; faults pass | Switch back legacy binary entry; keep old state/data |
| 4 Compose | Phase 3 passes | Compose render/project isolation/volume/upgrade/cleanup/legacy config/fault tests pass | Switch back legacy Compose entry; keep volumes |
| 5 Deprecation cleanup | Previous phases stable | Remove deprecated legacy args by deprecation window; full conformance/docs/help parity; no Critical/Important issues | Retain previous compatibility adapter/entry for rollback by version |

Each gate requires: zero unapproved golden diffs, zero unapproved shadow diffs, contract and real-environment tests pass, secret-leak checks pass, docs match actual CLI/behavior. New paths remain default-off until canary observation; cleanup/destructive migration never runs automatically in the cutover window.

## 14. Relationship to Current Implementation and Domain Contracts

- This document is the project collaboration reference and system-level architecture baseline; implementation, review and future evolution use its contract and boundaries as the reference. Changes affecting observable behavior must update this design, corresponding target docs, migration/acceptance notes and contract tests.
- The delivered LLM configuration semantics unification (revisioned Secrets, Chart models, migration/retirement/cleanup, secret-safe output) is the first domain slice; the core reuses that shared-module pattern and does not introduce a second LLM rule set.
- After migration, existing online/offline/binary/Compose architecture docs should describe target-specific adaptation under this unified contract rather than defining conflicting entry/config semantics.
