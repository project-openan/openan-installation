# OpenAN Offline Deployment Guide

This directory provides the **offline installation scripts** for OpenAN, designed for offline or network-restricted environments. Unlike the [one-click installer](../one-click/QUICKSTART.md) which downloads everything at install time, the offline workflow pre-downloads all dependencies (Python wheels, npm cache, source code, the openan-portal release and the database media) on an **online machine** using [`pack.sh`](../build/QUICKSTART.md) (located in `binary/build/`), producing self-contained tarballs that can be transferred to an **offline machine** and installed without any internet access.

---

## Table of Contents

- [How It Works](#how-it-works)
- [Prerequisites](#prerequisites)
- [Phase 1: Build Offline Packages (Online Machine)](#phase-1-build-offline-packages-online-machine)
- [Phase 2: Install on Offline Machine](#phase-2-install-on-offline-machine)
- [Script Reference](#script-reference)
- [Interactive Prompts](#interactive-prompts)
- [Service Ports and URLs](#service-ports-and-urls)
- [Web Entry: Portal and Fallback](#web-entry-portal-and-fallback)
- [Versions and Integrity](#versions-and-integrity)
- [Demonstration and Production](#demonstration-and-production)
- [Replacing the Self-Signed Certificate with a CA-Signed Certificate](#replacing-the-self-signed-certificate-with-a-ca-signed-certificate)
- [Configuration Changes Are Not Hot-Reloaded](#configuration-changes-are-not-hot-reloaded)
- [Signing Key Rotation](#signing-key-rotation)
- [Log File Locations](#log-file-locations)
- [Stopping Services](#stopping-services)
- [Single Instance, No HA](#single-instance-no-ha)
- [Reinstalling over Kept Data](#reinstalling-over-kept-data)
- [Migration and Backup Notes](#migration-and-backup-notes)
- [Uninstalling OpenAN](#uninstalling-openan)
- [LLM Configuration](#llm-configuration)

---

## How It Works

```
 ┌───────────────────────┐          ┌───────────────────────┐
 │   Online Machine      │          │  Offline Machine      │
 │                       │          │                       │
 │  1. ./pack.sh         │  transfer│  2. ./install.sh      │
 │     ↓                 │ ───────> │     ↓                 │
 │  dist/*.tar.gz        │  USB/SCP │  Verify checksums,    │
 │  (*.sha256,           │          │  extract + venv +     │
 │   SHA256SUMS)         │          │  install wheels +    │
 │                       │          │  web entry + nginx    │
 └───────────────────────┘          └───────────────────────┘
```

> Phase 1 runs `pack.sh` from [`binary/build/`](../build/QUICKSTART.md); Phase 2 runs `install.sh` from this directory (`binary/offline-install/`, or wherever you transferred the scripts).

Each component is packed into an independent tarball:

- registry-center and orchestration-center: full project source code, pre-downloaded Python wheels for **both x86_64 and aarch64**, and (orchestration-center only) the npm cache for the offline workflow-designer build
- openan-portal: the verified web entry release (`index.html` + `assets/` + `plugins/`), architecture-independent
- PostgreSQL 15 and MySQL 8.4: the bundled database media, dual-architecture

The install script auto-detects the target machine's architecture, verifies every consumed artifact against its SHA256 and installs the appropriate wheels — no internet connection is needed at install time, and nothing is ever downloaded.

---

## Prerequisites

### Packing Machine (Online)

See [build/QUICKSTART.md](../build/QUICKSTART.md). In short: Linux with Python 3.12+, Node.js 20.19+ + npm (for `--orc`), curl, tar, and internet access (GitHub, PyPI, npm and the database sources).

### Installing Machine (Offline)

| Component | Minimum Version | Notes |
|-----------|----------------|-------|
| OS | Linux (x86_64 / aarch64) | Supports Debian/Ubuntu, CentOS/RHEL/Rocky/Alma/openEuler |
| Python | 3.12+ | **Must be pre-installed** (no auto-install in offline mode) |
| Node.js | 20.19+ + npm | **Must be pre-installed** (required for `--orc`) |
| nginx | Any | **Must be pre-installed** (required for `--orc`) |
| ss / lsof / fuser | At least one | Required for fail-closed listener and service-port checks |
| sha256sum, tar | Any | Required to verify and unpack the media |
| openssl | Any | For the public entry certificate and certificate SAN checks |
| ldd | Any | For the database shared-library and glibc prechecks |
| xz | Any | Required for the MySQL media (`.tar.xz`) |
| glibc | **2.17 or newer** for the bundled MySQL; at or above the floor recorded in `.openan-glibc-baseline` for the bundled PostgreSQL | The installer compares the host glibc with the media baseline and refuses an older host (see [Offline media and host baseline](#offline-media-and-host-baseline)) |
| Internet | **Not required** | Fully offline |

> **Key difference from one-click:** The offline installer does **not** attempt to install Python, Node.js, or nginx — these must be pre-installed on the target machine. This is because the auto-install feature relies on internet access (package managers, prebuilt binary downloads).

---

## Phase 1: Build Offline Packages (Online Machine)

Run `pack.sh` (located in [`binary/build/`](../build/QUICKSTART.md)) on a machine with internet access to build self-contained tarballs.

```bash
git clone https://github.com/project-openan/openan-installation.git
cd openan-installation/binary/build
chmod +x pack.sh

./pack.sh              # Pack RC, OC, portal and both database flavors (default pins)
./pack.sh --reg        # Pack only registry-center
./pack.sh --orc        # Pack orchestration-center and the portal
./pack.sh --portal    # Pack only the portal dist
```

The artifacts are produced in `dist/` (i.e., `binary/build/dist/`). A default run emits the two service tarballs, the portal dist, both DB media artifacts, per-artifact checksum sidecars and `SHA256SUMS`:

```
dist/
├── registry-center-1.0.2-linux.tar.gz
├── orchestration-center-1.0.2-linux.tar.gz
├── openan-portal-dist-1.0.0.tar.gz
├── openan-db-postgresql15-15.20-linux.tar.gz
├── openan-db-mysql8.4-8.4.0-linux-minimal.tar.xz
├── <each-artifact>.sha256
└── SHA256SUMS
```

Each service tarball is self-contained for that service. The portal dist is packed whenever orchestration-center is packed; it is optional media for an installation that sets `FRONTEND_TYPE=portal`, and the default web entry is the workflow-designer frontend, which needs no portal media. Internal-database installation additionally requires the selected DB artifact; no component downloads a substitute during installation.

> For prerequisites, the full list of flags, and details on what the script does, see [build/QUICKSTART.md](../build/QUICKSTART.md).

---

## Phase 2: Install on Offline Machine

Transfer the tarballs and scripts to the offline machine, then install.

#### 1. Transfer files

Copy the following to the offline machine (USB, SCP, etc.):

```
<transfer-directory>/
├── dist/
│   ├── openan-db-postgresql15-15.20-linux.tar.gz      # optional internal PG media
│   ├── openan-db-mysql8.4-8.4.0-linux-minimal.tar.xz  # optional internal MySQL media
│   ├── registry-center-1.0.2-linux.tar.gz             # from binary/build/dist/
│   ├── orchestration-center-1.0.2-linux.tar.gz        # from binary/build/dist/
│   ├── openan-portal-dist-1.0.0.tar.gz                # web entry (packed with --orc)
│   ├── <each transferred artifact>.sha256
│   └── SHA256SUMS (or a deliberately filtered subset manifest)
├── config.env.example                            # optional manual configuration
├── templates/                                    # aligned env/model/credential examples
├── install.sh                                    # from binary/offline-install/
├── uninstall.sh                                  # from binary/offline-install/
└── configure_llm.sh                              # from binary/offline-install/
```

> All files must be in the **same directory**. The install script searches for tarballs in `dist/` first, then in the script directory. **Every artifact that is consumed is verified against its SHA256 before anything is unpacked**: the digest comes from the artifact's `<artifact>.sha256` sidecar or from an entry in a `SHA256SUMS` file beside the artifact or in the script directory. A mismatch names the file and refuses the installation; a missing digest is incomplete media and is an error as well, not a warning. `SHA256SUMS` covers the complete retained build `dist/`: transfer every listed artifact before running an unfiltered `sha256sum -c SHA256SUMS`, or transfer the sidecars of your subset.

#### 2. Grant execute permission (if needed)

```bash
chmod +x install.sh uninstall.sh configure_llm.sh
```

#### 3. Run the installer

```bash
./install.sh              # Auto-detect and install available package(s)
```

Or specify installation targets:

| Flag | Description |
|------|-------------|
| `--reg` | Install only registry-center |
| `--orc` | Install only orchestration-center |
| (neither specified) | Auto-detect: search for tarballs and install what's found |
| `--config <path>` | Read literal deployment configuration (default: `./config.env`) |
| `--sample` | Start the bundled sample agents (off by default; see the note below on what `--sample` needs) |
| `--reg-version <tag>` | Refuse registry-center media of another version (comparison only, never a download) |
| `--orc-version <tag>` | Refuse orchestration-center media of another version (comparison only) |
| `-h` / `--help` | Show help and exit |

```bash
# Examples
./install.sh                    # Auto-detect and install available package(s)
./install.sh --reg              # Install only registry-center
./install.sh --orc              # Install only orchestration-center
./install.sh --reg --orc        # Install both
./install.sh --reg --orc --sample  # Install everything and start sample agents
./install.sh --reg-version v1.0.2 --orc-version v1.0.2   # Assert the media versions
./install.sh --help             # Show help
```

> In `--orc` mode (without `--reg`), set `AGENT_REGISTRY_URL` in `config.env` for noninteractive external-RC input. The complete URL is used verbatim for OC runtime configuration, `server.conf`, nginx, and the readiness probe; no `https→http` conversion is applied. A blank key keeps the TTY prompt and the `https://127.0.0.1:5000` non-TTY fallback.

**Component/config interaction:** the keys in `config.env` apply to whichever service is installed.

- **Both:** RC and OC, two business databases, one nginx entry. OC is paired with the locally installed RC; the portal is available.
- **`--reg` only:** no OC keys, no OC database, no nginx and no web entry. RC token identity still needs one enabled credential: supply `REGISTRY_CREDENTIAL_FILE`, or the installer generates one for `REGISTRY_ACCESS_TOKEN` (bundled database only). An explicitly configured `FRONTEND_TYPE=portal` is rejected (no `/api/orchestrate/` backend); otherwise the frontend is forced to `workflow-designer`.
- **`--orc` only:** `AGENT_REGISTRY_URL` must point at a reachable external RC; with `REGISTRY_AUTH_MODE=static_bearer` its `INTEGRATION_TOKEN_HMAC_KEY` and credential file must be supplied in `config.env`. That RC's database is never touched.
- **One at a time:** `--reg` then `--orc` (or the reverse) share one bundled database; only the selected service's database and user are ensured.

Distinct database-name/internal-username checks apply only when both services are selected.

#### Literal configuration and databases

For manual configuration, copy the aligned examples and keep operational files private:

```bash
cp config.env.example config.env
cp templates/registry.env.example registry.env
cp templates/orchestration.env.example orchestration.env
chmod 600 config.env registry.env orchestration.env
./install.sh --config ./config.env
```

Configuration is literal `KEY=VALUE` data and is never sourced or evaluated. Unknown/duplicate deployment keys, malformed lines, and private-env collisions with managed keys are fatal; private runtime files otherwise accept non-managed keys subject to safe-value validation. The literal parser accepts quoted whitespace or `#`, but inline comments after values are unsupported. Every value propagated to `openan-runtime.env` must additionally exclude whitespace, `#`, `%`, quotes, and backslashes—quoting does not bypass runtime validation. `$`, backticks, and command substitution are not expanded. Relative paths resolve against the config file's directory. Precedence is **flag > config.env > built-in default**. For duplicate secret sources, `config.env` wins over the private runtime env file, which wins over generated values; differing values produce a warning. Accepted private-env values are persisted to the same stable `config.env` snapshot (0600). Missing internal-mode secrets use deterministic character quotas; on a TTY, hidden input accepts Enter as the generated random default.

**Difference from the Compose `config.env`:** key names, defaults of the Compose renderer and validation are aligned so that a Compose file can be read, with two deliberate differences. (1) The Compose parser accepts inline comments after unquoted values (`configure.py:47-50`); this parser does not — put every comment on its own line and quote any value that contains whitespace or `#`. (2) The binary defaults are demonstration defaults: `PUBLIC_PORT=443`, `PUBLIC_ENABLE_HTTPS=true`, `DATABASE_INTERNAL=true`, `DATABASE_TYPE=postgresql` and a locally generated signing bundle. Port 443/self-signed HTTPS, internal SQL and the local signing bundle each require explicit production replacement.

**The binary defaults are demo defaults, not production recommendations.** All keys of `config.env.example` are wired: listener and web entry, database, backend TLS/mTLS and peer verification, signing, model files, token identity and the OC account. The four files under `templates/` match the Compose references, including the private `RETRIEVAL_*` keys.

Select one of four database combinations with `DATABASE_TYPE=postgresql|mysql` and `DATABASE_INTERNAL=true|false`:

- **Internal:** pack the matching dual-architecture DB artifact and its `.sha256` sidecar in advance. Installation extracts under `.openan/db/`, verifies checksum/glibc/shared-library requirements, initializes `.openan/db/data/<flavor>/`, and starts PostgreSQL 15 or MySQL 8.4 without root. It never downloads a substitute. Existing data is reused: root/cluster initialization is fresh-only, while each selected service's missing database/user is ensured idempotently on every run. Sequential `--reg` then `--orc` (or the reverse) therefore provisions both services without rotating existing passwords.
- **External:** the DBA must pre-create separate databases/users and supply business credentials. `DB_HOST=127.0.0.1` is valid because these are native processes. No root-level connectivity probe or external database creation is performed.

#### Offline media and host baseline

The database media is official or self-built binary material that runs against the host's C library and shared libraries. The installer checks both before initializing anything and refuses an inadequate host instead of "installing anyway":

| Media | Minimum glibc | Required shared libraries | Check |
|---|---|---|---|
| MySQL 8.4 minimal (`openan-db-mysql8.4-*-linux-minimal.tar.xz`) | **2.17** (the official glibc2.17 variant, the widest compatibility) | `libaio.so.1` and `libnuma.so.1` for `mysqld`; `libncurses.so.5` and `libtinfo.so.5` for the `mysql` client | `ldd` over `mysqld`/`mysql`/`mysqladmin`; glibc parsed from `ldd --version`; `xz` must be present to unpack |
| PostgreSQL 15 (`openan-db-postgresql15-*-linux.tar.gz`) | the **per-architecture floor recorded in `.openan-glibc-baseline`** inside the package (the highest GLIBC symbol the build references; `pack.sh` prints it) | readline, zlib and OpenSSL runtime libraries | `ldd` over `postgres`/`initdb`/`pg_ctl`/`psql`; the baseline file must be present and the host glibc at or above it |

Provision anything missing from the OS installation media. The official MySQL 8.4.0 binaries link ncurses 5: a host that has only ncurses 6 is refused with `libncurses.so.5 => not found` and `libtinfo.so.5 => not found`. Debian 12 is such a host until `libncurses5` and `libtinfo5` are installed. A checksum mismatch, missing checksum file, unsupported architecture, inadequate glibc, or missing required shared library means the media is incomplete or unusable for this host — never a reason to download a substitute.

Each selected service probes its own database with its venv and business credentials before startup. Registry `/health` and independent RC schema acceptance are awaited before OC starts; OC then performs its own post-start schema acceptance. Each probe reads only `information_schema` in the effective PostgreSQL schema or MySQL database and checks the pinned migration sentinels, retrying until the startup timeout. Missing objects fail installation. These checks do not claim full business readiness, and the probes perform no DDL/DML or seeding. Service ports fail closed when occupied (including when no listener-discovery tool is available); only positively identified residual OpenAN sample processes may be cleaned, and database processes are never port-killed.

On dnf-family systems with SELinux Enforcing, installation persistently enables `httpd_can_network_connect`; if root/sudo is unavailable it stops with remediation instead of suggesting permissive mode.

---

## Script Reference

### pack.sh

Located in `binary/build/`. Run on the **online machine** to build offline packages.

See [build/QUICKSTART.md](../build/QUICKSTART.md) for prerequisites, usage, and details on what the script does.

**Output:** `dist/<component>-<version>-linux.tar.gz`, `dist/openan-portal-dist-<version>.tar.gz`, the two `dist/openan-db-*` artifacts, their `.sha256` sidecars and `dist/SHA256SUMS`.

### install.sh

Run on the **offline machine** to install from tarballs.

**What it does:**

1. Finds the tarballs (auto-detect or order-independent `--reg`/`--orc`), verifies the SHA256 of every consumed artifact and compares explicit version flags/config keys with the media
2. Loads and validates literal `config.env` and private env files
3. Extracts the packages without ever removing an existing directory that still holds runtime state (ADR-019 single-top-level-directory rule is kept)
4. Detects the system architecture (x86_64 / aarch64) and verifies wheels exist for it
5. Checks the pre-installed prerequisites (Python, Node.js/npm and nginx for `--orc`)
6. Resolves the selected database: external, or the bundled media with checksum, glibc and shared-library prechecks, initialization and start under `.openan/`
7. Installs registry-center: existing venv kept, dependencies from local wheels, TLS material, model file, signing bundle, credentials, direct configuration rendering, bounded `--non-interactive` validation and the independent signer/authentication checks
8. Installs orchestration-center the same way, then deploys the web entry: the workflow-designer build from the npm cache, or the verified portal dist when `FRONTEND_TYPE=portal` is configured
9. Renders the OC registry URL, the private `openan-runtime.env` (0600) and the managed database/TLS/account keys
10. Configures nginx (public listener, backend routes with the proxy_ssl matrix, static web entry)
11. Starts RC, waits for `/health`, the published JWKS and independent RC schema acceptance, then starts OC and requires OC schema acceptance before reporting success

The non-interactive registry-center check is not a database/migration, actual signer, complete integration/JWK/Milvus, or business-readiness test. It may create or chmod `log/audit` or generate `etc/conf/cipher.key`; it is not an absolutely read-only precheck. The separate post-start probes validate only the pinned schema sentinels and do not replace business API, authentication, TLS, or seed-data acceptance. Offline npm dependency installation uses hard `--offline` mode with the bundled cache. No network access is added to the offline installation path.

### uninstall.sh

Removes the OpenAN installation at one of two levels; system software (Python, Node.js, npm, nginx, openssl) is never removed.

```bash
./uninstall.sh                  # interactive confirmation; data is kept
./uninstall.sh --force          # no first confirmation; data is kept
./uninstall.sh --purge          # also remove data; requires typing "purge"
./uninstall.sh --force --purge  # only the "purge" confirmation remains
```

See [Uninstalling OpenAN](#uninstalling-openan).

### configure_llm.sh

Standalone LLM configuration script. Writes the chat model into the service's `etc/config/models.yaml` and the API key into `LLM_CHAT_API_KEY` of the private `etc/conf/openan-runtime.env`. Can be run at any time after installation.

```bash
# Interactive mode (configure both projects separately, with reuse option):
./configure_llm.sh --reg --orc

# Non-interactive (same config for both projects):
./configure_llm.sh --model <model-name> --url <model-url> --api-key <your-api-key>

# API key via env var (avoids key in shell history):
LLM_API_KEY=<your-api-key> ./configure_llm.sh --model <model-name> --url <model-url>

# Show full help:
./configure_llm.sh --help
```

---

## Interactive Prompts

During `install.sh` execution, the following interactive prompts may appear. Missing internal-mode secrets also prompt with hidden input; Enter accepts and persists a generated random default. Other prompts concern sudo authentication or LLM configuration.

### 1. sudo Password Prompt (may appear multiple times)

```
[sudo] password for <username>:
```

**When**: When the script needs to modify `/etc/nginx/`, deploy static assets to `/var/www/openan/`, or generate SSL certificates.

### 2. Refresh Release Files

```
Directory already exists: /opt/openan/registry-center-1.0.2-linux
Refresh the release files from the tarball (existing etc/, data/ and log/ are kept)? [y/N]:
```

**When**: A service directory of the same version already exists and still contains its release files.

**Default**: `N` — the existing directory is used as it is.

**What to do**: Press Enter to reuse it. Answer `y` to lay the release files from the tarball over it; existing files in `etc/`, `data/` and `log/` are never replaced. The former "Overwrite? (y/n)" prompt removed the whole directory including data and logs; that answer no longer exists. Non-interactive runs always use the existing directory. A directory that holds only the retained runtime directories of a default uninstall gets the release restored around them without a prompt.

### 3. Skip LLM Configuration

```
Skip LLM configuration and configure manually? [y/N]:
```

**Default**: `N` (do not skip, enter interactive configuration). Type `y` to skip and configure later via `configure_llm.sh`.

### 4. LLM Model Name / API URL / API Key

If not skipped, `configure_llm.sh` handles the interactive configuration:

- Prompts for model name, API URL, and API key (masked input)
- Validates the LLM connection by sending a test request
- On validation failure, offers retry or skip
- In `--reg --orc` mode: configures registry first, then offers to reuse the same config for orchestration

See [LLM Configuration](#llm-configuration) for details.

### 5. Registry Center URL (--orc mode only, without --reg)

```
Enter registry center URL [configured AGENT_REGISTRY_URL, or https://127.0.0.1:5000]:
```

**Default**: `AGENT_REGISTRY_URL` when configured, otherwise `https://127.0.0.1:5000`. On a TTY, the configured value is the prompt default. The URL is used verbatim; ensure it matches the external registry-center's actual HTTP or HTTPS mode.

### 6. Start Sample Agents Server

```
Start sample agents server? [y/N]:
```

**Default**: `N`. Only prompted if `--sample` flag was not passed. Sample agents provide demo agents for testing (demonstration only; see the note below).

> **What `--sample` needs.** The examples server starts one service per bundled sample agent and registers their cards in registry-center with the integration token. It needs three things, and `install.sh` reports the examples as running only once their services listen (otherwise it prints the last lines of `orchestration-center-*/log/agents-server.log`):
>
> - **A chat model.** The sample agents take their model settings from the `.env` file of the orchestration-center directory (`A2AT_LLM_PROVIDER`, `A2AT_LLM_MODEL`, `A2AT_LLM_API_KEY`, `A2AT_LLM_BASE_URL`), not from `models.yaml`. `configure_llm.sh` writes these four values from the same model and key, so the examples can only start after the chat model is configured. Without a model an executor fails to initialize and the examples server stops.
> - **The TLS certificate of orchestration-center.** The sample agents serve HTTPS with the backend's own certificate, so `--sample` turns `ORCH_ENABLE_HTTPS` on for the orchestration-center backend (the public entry and registry-center are unchanged).
> - **A chat model configured before the services start.** On a terminal, configure the model when `install.sh` asks for it: the examples start at the end of that run. Unattended, the model configuration is skipped, so the examples do not start during the first run: run `./configure_llm.sh` and then `./install.sh --sample` again (a reinstall over the kept data), which starts them.
>
> The addresses of the examples are those of the sample agent cards under `orchestration-center*/samples/agentcard`. The examples are demonstration material: do not use them in production.
---

## Service Ports and URLs

After deployment, services are accessible at the following addresses. `<entry>` is `https://[ip-of-vps]` by default, or `http(s)://[ip-of-vps]:<PUBLIC_PORT>` when `PUBLIC_PORT` is not the default of the public scheme.

| Service | Local Access | Remote Access (via the Nginx entry) |
|---------|--------------|-------------------------------------|
| registry-center | `http(s)://127.0.0.1:5000` (scheme per `REGISTRY_ENABLE_HTTPS`) | `<entry>/registry/`; portal mode also `<entry>/api/registry/` and `<entry>/api/registry-center/` |
| orchestration-center backend | `http(s)://127.0.0.1:5001` (scheme per `ORCH_ENABLE_HTTPS`) | `<entry>/api/orchestrate/` and `<entry>/api/v1/orchestrate/` (forwarded unchanged, Bearer only); portal mode also `<entry>/rest/v1/orchestrate/` |
| Web entry (portal or workflow-designer) | — | `<entry>/` |
| agents example server | addresses from the sample agent cards | — |
| Nginx public entry | — | `<entry>` (`PUBLIC_BIND:PUBLIC_PORT`) |

> **VPS remote access**: When deployed on a VPS, the summary auto-detects the VPS network IP (via `hostname -I`) and displays remote access URLs.
>
> All backend services bind to `127.0.0.1` and cannot be accessed externally. **Nginx is the sole remote entry point**, listening on `PUBLIC_BIND:PUBLIC_PORT` (default `0.0.0.0:443`).
>
> Every proxied API location uses HTTP/1.1 with an empty `Connection` header, passes the caller's `Authorization` through unchanged, overwrites `X-OpenAN-Browser-Gateway: 1` on the orchestration and registry gateway routes, and applies one streaming policy for SSE: `proxy_buffering off` and `proxy_read_timeout 3600s`.
>
> With `PUBLIC_TLS_DIR` empty, nginx uses a self-signed certificate. Browsers will show a security warning; choose "Proceed" to continue. To remove the warning, see [Replacing the Self-Signed Certificate with a CA-Signed Certificate](#replacing-the-self-signed-certificate-with-a-ca-signed-certificate).

---

## Web Entry: Portal and Fallback

`FRONTEND_TYPE` selects what nginx serves at `/` (deployment contract L20):

| Value | Web entry | Material |
|---|---|---|
| `workflow-designer` (default) | workflow-designer built from the bundled npm cache | `npm install --offline` + `npm run build` |
| `portal` | openan-portal release | `openan-portal-dist-<version>.tar.gz` in `dist/` or beside `install.sh`, SHA256-verified; the workflow-designer build is skipped |

The portal is opt-in: set `FRONTEND_TYPE=portal` in `config.env` and include the portal dist in the bundle to deploy it.

**Fallback rule (deployment contract L189):**

| `FRONTEND_TYPE` | Portal dist in the bundle | Result |
|---|---|---|
| `portal` set explicitly | absent, fails verification or unusable | **installation refused** |
| `portal` without a `config.env` entry (not produced by the built-in default) | absent | **falls back to workflow-designer with a warning** |
| `portal` without a `config.env` entry | present but fails verification, carries no checksum or is not a usable dist | installation refused (incomplete or corrupt media is an error, not a missing release) |
| `workflow-designer` (default) | — | workflow-designer, the portal media is not consumed |

A registry-only installation has no web entry. The webroot holds exactly one frontend: each run replaces `/var/www/openan/` completely.

**Portal routes the entry forwards (portal mode):**

| Request | Served by | Note |
|---|---|---|
| `/api/orchestrate/<rest>`, `/rest/v1/orchestrate/<rest>` | orchestration-center | the portal core and its orchestration-center plugin |
| `/api/registry-center/<rest>` | registry-center, prefix stripped | the registry-center plugin of the pinned `v1.0.0` dist: its manifest declares this gateway |
| `/api/registry/<rest>`, `/registry/<rest>` | registry-center, prefix stripped | the Compose gateway and the historical prefix |
| `/registry` (no trailing slash) | the portal | the registry-center plugin's page route; `/registry/` with the slash stays the API prefix |

**Verify after installing** (replace `<entry>` with the address the installer prints):

```bash
# the plugin gateway: a JSON Web Key Set, not the portal's index.html
curl -sk https://<entry>/api/registry-center/rest/v1/registry-center/keys
# the page route: the portal's entry document (the count must be 1)
curl -sk https://<entry>/registry | grep -c 'id="root"'
# the API prefix keeps its meaning
curl -sk https://<entry>/registry/rest/v1/registry-center/keys
```

Then open the portal, choose **Registry Center** and reload that page: the AgentCard list must load, and the browser's network view shows the requests under `/api/registry-center/rest/v1/registry-center/`. This runtime check is part of the portal acceptance; the static review of the dist does not replace it.

---

## Versions and Integrity

**Nothing is downloaded and nothing is selected by version.** The tarballs found in `dist/` (or beside `install.sh`) decide what is installed. Version flags therefore mean something different from the one-click installer:

| | one-click (online) | offline |
|---|---|---|
| `--reg-version` / `--orc-version` | **select** the component and the tag to **download** | **compare** with the version in the tarball name that auto-detect found; a mismatch refuses the installation; they select nothing |
| `REGISTRY_VERSION` / `ORCHESTRATION_VERSION` in `config.env` | tag to download | assertion against the media when set explicitly; the built-in default is never an assertion |
| `PORTAL_VERSION` | tag to download, must have a SHA256 pin | assertion against the portal dist when set explicitly |
| Effective version | printed in the summary | printed in the summary whether or not a flag was given |

> If you copy `config.env.example` to `config.env`, its explicit `PORTAL_VERSION` becomes an assertion: a portal dist of another version is then refused with a message naming the requested and the found version. Adjust or remove that key when installing different media.

**Integrity:** `pack.sh` pins the portal release and the database sources by SHA256 and records a sidecar for every artifact. The installer verifies each consumed artifact (service tarballs, portal dist, database media) before unpacking it; a tampered or incompletely transferred file is refused by name, and a missing checksum is reported as incomplete media that must be repacked or re-transferred. RC/OC source archives from GitHub have no stable upstream SHA256; the offline sidecar fixes the digest of what was packed.

**This installer deploys; it does not upgrade.** A retained tree of another version than the media is refused; to move an installation to another version, back up, `./uninstall.sh --purge` and install again.

---

## Demonstration and Production

**Demonstration** — the built-in defaults, for a lab or an evaluation only:

- Self-signed HTTPS entry on port 443, a bundled PostgreSQL or MySQL database under `.openan/` (created and run as the installing user, without root), a locally generated signing bundle and self-signed backend material when backend HTTPS is enabled. All of it is development material.
- Missing secrets are generated and persisted to `config.env`. `--sample` starts the sample agents server; it carries demo agents and must not be exposed.
- To evaluate quickly: transfer the bundle, run `./install.sh` (add `--sample` for the demo agents).

**Production** — provide `config.env` and review every ★ item in `config.env.example`:

- `PUBLIC_TLS_DIR`: a CA-issued entry certificate whose SAN matches the browser address. Never expose a self-signed entry.
- `DATABASE_INTERNAL=false`: external SQL with DBA-precreated, separate RC/OC databases and users; credentials supplied in `config.env`.
- `REGISTRY_SIGN_DIR`: a protected, CA-issued signing bundle (deployment contract L18).
- `REGISTRY_TLS_DIR`/`ORCH_TLS_DIR` with `*_ENABLE_HTTPS=true`, plus the nginx and OC client bundles (`*_PROXY_TLS_DIR`, `REGISTRY_CLIENT_TLS_DIR`), for backend HTTPS/mTLS. HTTP (public or backend) is for trusted networks only.
- Your own `integration_credentials.conf` (token digests only) and private runtime env files; `chmod 600` on all of them.
- Do **not** use `--sample` in production: the contract keeps sample accounts and agents out of the business deployment (deployment contract L175), and sample accounts are not part of any acceptance.

---

## Replacing the Self-Signed Certificate with a CA-Signed Certificate

The installer generates self-signed certificates automatically. For production use, replace them with certificates issued by a trusted CA (your organization's internal CA or a public CA). Keep the certificate roles separate:

| Certificate role | Files | Used by |
|------------------|-------|---------|
| Nginx entry-point TLS | `/etc/nginx/ssl/cert.pem` (certificate), `/etc/nginx/ssl/key.pem` (private key), optional `cert_pwd` | Nginx public entry on `PUBLIC_PORT` — the certificate every remote client sees |
| registry-center backend TLS | `registry-center-<version>-linux/etc/ssl/` (`server.cer`, `trust.cer`, `server_key.pem`, `cert_pwd`; mTLS adds `probe-client.*`) | registry-center backend HTTPS when `REGISTRY_ENABLE_HTTPS=true`; with HTTPS off no backend material is generated |
| orchestration-center backend TLS | `orchestration-center-<version>-linux/etc/ssl/` with the same layout | orchestration-center backend HTTPS when `ORCH_ENABLE_HTTPS=true` |
| registry-center signing | `registry-center-<version>-linux/etc/sign_cert/` (`sign.cer`, `sign_key.pem`, `cert_pwd`) | AgentCard JWS signing and JWK publication; independent of backend TLS, enabled by default |
| nginx proxy bundles | `/etc/nginx/pki/registry/`, `/etc/nginx/pki/orch/` | nginx → backend TLS verification and client certificates |

The preferred way to supply every bundle is `config.env` (`PUBLIC_TLS_DIR`, `REGISTRY_TLS_DIR`, `ORCH_TLS_DIR`, `REGISTRY_SIGN_DIR`, `*_PROXY_TLS_DIR`, `REGISTRY_CLIENT_TLS_DIR`) and to re-run `./install.sh`: it validates the required DNS/IP SANs at install time and restarts the services. Replacing the **Nginx certificate** removes the browser security warning and is what most deployments need. Signing rotation is a separate two-part procedure — new material, restart, distribute the public key, verify the JWKS — with its own section, [Signing Key Rotation](#signing-key-rotation); the service directory names here are versioned, so do not follow the one-click guide's paths.

**Key length:** registry-center and orchestration-center accept RSA keys of at least 3072 bits or ECDSA keys of at least 256 bits for their backend certificate and for the trusted CA certificate (`trust.cer`). They refuse to start with shorter keys, so `install.sh` rejects such a bundle when it is supplied. The certificate of the public nginx entry has no such limit.


> If your CA's root certificate is not already trusted on the offline machine, import it into the system trust store first (e.g., `sudo cp ca-root.crt /etc/pki/ca-trust/source/anchors/ && sudo update-ca-trust` on RHEL/CentOS, or `/usr/local/share/ca-certificates/` + `update-ca-certificates` on Debian/Ubuntu).

### 1. Obtain a CA-signed certificate

Request a certificate for the hostname clients will use to reach the server (e.g., `openan.example.com` — the name must appear in the certificate's SAN; a bare IP address only works if your CA issues IP-SAN certificates). Transfer the issued files to the offline machine along with the CA chain. You need:

- The certificate chain in PEM format (leaf + intermediates, often named `fullchain.pem`)
- The private key in PEM format. The Nginx commands below use an unencrypted key because Nginx runs unattended; protect it with `600` file permissions (see ADR-023). registry-center backend TLS instead follows its `ssl_keyfile_password` configuration, and signing keys follow the separate `jwk_private_key_password` setting — do not apply one role's password rule to another.

### 2. Replace the Nginx certificate

```bash
# Back up the self-signed certificate
sudo cp /etc/nginx/ssl/cert.pem /etc/nginx/ssl/cert.pem.bak
sudo cp /etc/nginx/ssl/key.pem /etc/nginx/ssl/key.pem.bak

# Install the CA-signed certificate (adjust the source file names to your CA's output)
sudo cp fullchain.pem /etc/nginx/ssl/cert.pem
sudo cp server.key /etc/nginx/ssl/key.pem
sudo chmod 600 /etc/nginx/ssl/key.pem

# Verify the certificate, then test and reload the Nginx configuration
openssl x509 -in /etc/nginx/ssl/cert.pem -noout -subject -dates
sudo nginx -t && sudo nginx -s reload
```

### 3. (Optional) Replace the registry-center backend TLS certificate

These steps replace only backend TLS material; they do not enable HTTPS/mTLS or configure JWK signing. Adjust the directory name to the installed version:

```bash
cd registry-center-1.0.2-linux   # adjust to the installed version

# Back up, then replace (adjust the source file names to your CA's output)
cp etc/ssl/server.cer etc/ssl/server.cer.bak
cp etc/ssl/server_key.pem etc/ssl/server_key.pem.bak
cp fullchain.pem etc/ssl/server.cer          # leaf + intermediate chain
cp ca-chain.pem etc/ssl/trust.cer            # CA chain used to verify peers
cp server.key etc/ssl/server_key.pem
chmod 600 etc/ssl/server_key.pem

# For an unencrypted backend key, also set ssl_keyfile_password= in
# etc/conf/server.conf. For an encrypted key, instead install the matching
# passphrase file at the configured path with 0600 permissions.

# Restart through the offline installer with the original literal configuration.
# Do not source openan-runtime.env: it is operational data, not shell code.
./install.sh --config /secure/openan/config.env --reg
```

### Notes

- The installer only generates certificates when they do not already exist, so re-running it will **not** overwrite your CA-signed files.
- These steps also apply to certificate renewal — repeat the copy and reload/restart steps with the renewed files.
- Nginx reload (`nginx -s reload`) applies the new certificate without dropping connections; the registry-center must be restarted as shown above.
- A default uninstall keeps `/etc/nginx/ssl/` and `/etc/nginx/pki/`; `--purge` removes them.

---

## Configuration Changes Are Not Hot-Reloaded

Signing material, `models.yaml` and the private `openan-runtime.env` are read when a service starts. Nothing is hot-reloaded (deployment contract L124/L134):

- After replacing `etc/sign_cert/*`, `etc/config/models.yaml` or `openan-runtime.env` — each under the versioned service directory, for example `registry-center-<version>-linux/` — restart the service: `sudo systemctl restart openan-registry-center.service` (or `openan-orchestration-center.service`), or re-run `./install.sh`, which stops and restarts the selected services with the re-rendered configuration. `install.sh` reports which of these files changed since its last start.
- Prefer `config.env` plus `configure_llm.sh` over editing the rendered files: a later run renders the managed values again from `config.env`.
- The nginx configuration is re-rendered on every run; nginx is reloaded.

---

## Signing Key Rotation

Signing material is never hot-updated: replacing `sign.cer`/`sign_key.pem` takes effect only after registry-center restarts. Rotation therefore has two parts, in this order — **new key signs, then the trusted public key is distributed**. Doing it the other way round opens a window in which freshly signed AgentCards fail verification because consumers still trust only the old key (deployment contract L122/L124).

1. **Replace the material.** Put the new CA-issued bundle (`sign.cer`, `sign_key.pem`, `cert_pwd`) into the directory named by `REGISTRY_SIGN_DIR` in `config.env` (a directory on the offline machine; nothing is fetched), or replace the files in `registry-center-<version>-linux/etc/sign_cert/` — the versioned directory of the installed release; this is where the one-click guide's `registry-center/etc/sign_cert/` lives here. Existing material is never overwritten by the installer: to let it generate a new local demonstration bundle instead, move the old `etc/sign_cert/` away first.
2. **Restart registry-center:** `sudo systemctl restart openan-registry-center.service`, or re-run `./install.sh --reg` (it re-syncs an operator bundle from `REGISTRY_SIGN_DIR` and replaces the running instance). The installer verifies the real signer before the service starts.
3. **Distribute the new public key** (`sign.cer`) to every consumer that verifies AgentCards, alongside the old one until the old key is retired. Consumers that do not fetch the JWKS (`REGISTRY_PUBLIC_BASE_URL` empty means signatures carry no `jku`) must be given the key explicitly.
4. **Verify the JWKS:** `curl -k https://<host>/registry/rest/v1/registry-center/keys` (or any HTTPS client available on the offline host) must list the new key (`kid` = the certificate serial in hexadecimal, printed by the installer), and a freshly registered AgentCard must verify with the new public key.

Keep the old public key trusted on consumers until no AgentCard signed with it is in circulation, then remove it. Rotate the related secrets in the database/providers as well as in the configuration.

---

## Log File Locations

| Service | Log Path |
|---------|----------|
| registry-center | `registry-center-*/log/registry-center.log` |
| orchestration backend | `orchestration-center-*/log/backend.log` |
| workflow-designer build (only when the designer is the web entry) | `orchestration-center-*/log/frontend-build.log` |
| agents example server | `orchestration-center-*/log/agents-server.log` |
| bundled database | `.openan/run/postgresql.log`, `.openan/run/mysql.log` |
| rendered nginx configuration (local copy, 0600) | `orchestration-center-*/etc/conf/openan-nginx.conf` |

> Log files are relative to the install directory. Directory names are versioned (e.g., `registry-center-1.0.2-linux/`). The `log/` directories are kept by a default uninstall.

---

## Stopping Services

The install script dynamically outputs the PIDs and stop command for services that were actually started. To stop:

```bash
# systemd
sudo systemctl stop openan-registry-center.service openan-orchestration-center.service

# without systemd: Python services
kill <REGISTRY_PID> <BACKEND_PID> <AGENTS_PID>

# Nginx
sudo systemctl stop nginx
# or
sudo nginx -s stop
```

> Replace `<PID>` with the actual PIDs output at the end of the install script. To stop the bundled database, run `./uninstall.sh` (it stops the database and keeps its data); the installer re-starts an existing database on its next run.
>
> The bundled database is started by `install.sh`, not by a systemd unit of its own: after a reboot re-run `./install.sh` (a retained-data reinstall that reuses `config.env`, credentials and data) to start it again.

---

## Single Instance, No HA

Run exactly one registry-center and one orchestration-center per set of databases. OC sessions and RC health-event SSE listeners, event wake-ups and the scheduler live in process memory; the shared SQL database does not coordinate between instances (deployment contract L134/L191). Do not start a second instance against the same databases — in particular do not unpack a second copy of the bundle and point it at the same `.openan/` data or external databases — and do not put the backend ports behind a load balancer. The installer binds both services to `127.0.0.1` behind the single nginx entry and refuses an occupied service port instead of replacing its listener. A restart invalidates OC sessions and reconnects SSE streams; users log in again.

**One installation per host.** The service units, the nginx entry configuration and the web root have fixed names, so a host holds exactly one binary installation, in one directory. To install the two services one after the other, run `install.sh` twice in that same directory (for example first with `--reg`, then with `--orc`); it keeps one `config.env` and one database that way. A second installation directory on the same host would create its own `config.env` with other passwords, cannot connect to the database of the first, and stopping one installation's services stops the other's as well.

---

## Reinstalling over Kept Data

A default uninstall leaves `etc/`, `data/` and `log/` in each service directory and the whole `.openan/` database directory. Re-running `./install.sh` is a **retained-data reinstall**, not a fresh installation:

- A directory that holds only the retained runtime directories gets the release from the tarball restored around it. Existing files in `etc/`, `data/` and `log/` are never replaced by a shipped template; `etc/conf/server.conf` is re-rendered deterministically from the retained `config.env`.
- PKI (`etc/ssl`, `etc/sign_cert`), the SQL accounts and the OC admin account are reused, never reset. Keep the `config.env` of the original installation.
- `data/` is cleaned only for a freshly extracted tree; the venv of an existing tree is kept (it is recreated only if its interpreter no longer runs).
- The bundled database in `.openan/db/data/` is reused: initialization is fresh-only, each selected service's database/user is ensured without password rotation.
- `python -m agent_registry.init --non-interactive` is re-run as a bounded validation; it is not an absolutely read-only or complete precheck.
- The media must carry the version of the retained tree: this installer deploys, it does not upgrade.

**When an installation fails, the bundled database it created does not stay behind.** If a failed run started the bundled database, `install.sh` stops it again before it exits, together with the service units it enabled. A data directory the failed run created is removed; a database whose data existed before the run (a reinstall over kept data) is stopped and its data kept, as a default uninstall keeps it. An external database is never touched. The service directories, the nginx entry and the web root stay: correct the cause and run `./install.sh` again in the same directory, which restores the release around them.

**The reinstall signal is the install marker plus the original `config.env`.** `install.sh` announces a retained-data reinstall (`[REINSTALL] …`) when it finds `<service>/etc/conf/.openan-installed`, and the summary reports `reinstall over kept data=true`. Keep the `config.env` of the original installation: the secrets generated at first install were written there and must match the retained SQL accounts, the orchestration-center admin and the signing keys. If the marker is found but `config.env` is missing, every secret would be generated anew and could not match the retained data — the installer says so in Step 2, right after the service directories have been determined and before the database or any service is touched: without a TTY it stops (and removes the `config.env` it had just generated), on a TTY it warns and lets you enter the original secrets at the prompts.

---

## Migration and Backup Notes

This installer deploys; it does not upgrade. Version changes of RC, OC or the portal over existing data are a separate activity: no schema migration, rollback or data compatibility is provided or validated here.

**Before an uninstall with `--purge`, a version change or a host move, back up explicitly:**

- SQL: `pg_dump` / `mysqldump` of both business databases (use a compatible PostgreSQL 15 / MySQL 8.4 client; the bundled runtime under `.openan/db/` carries the server binaries).
- PKI: `<service>/etc/ssl/`, `<service>/etc/sign_cert/`, `orchestration-center-*/etc/registry_tls/`, `/etc/nginx/ssl/`, `/etc/nginx/pki/`.
- Configuration: `config.env`, `integration_credentials.conf`, `registry.env`, `orchestration.env`, `<service>/etc/conf/` (including `openan-runtime.env`, `openan-nginx.conf` and `server.conf`) and `<service>/etc/config/models.yaml`.
- `<service>/data/` and `<service>/log/`.

**Moving data:**

- The bundled database can be moved to an external one, or the other way round, only with a standard `pg_dump`/`pg_restore` or `mysqldump`/`mysql` export and import. Reinstall with the target `DATABASE_INTERNAL`/`DB_HOST` settings and restore the dumps into the two business databases.
- Data of the old file-based storage mode of registry-center (for example `data/agentcard.json`) is demonstration data and is **not migrated** into SQL. There is no migration claim for it.
- Public workflow templates are a read-only resource that ships with the service source (`samples/workflow_templates/`); they do not live in the runtime `data/` directory. Custom templates of an older deployment must be reviewed by a person and moved into the service resource directory together with the new source. **Never copy the whole local `data/` directory over.**
- A database that this installation did not create is never removed by `uninstall.sh`; migrate it with your own database procedures.

---

## Uninstalling OpenAN

`uninstall.sh` has two levels. System software — Python, Node.js, npm, nginx and openssl — is never removed at any level.

```bash
./uninstall.sh                  # interactive confirmation; data is kept
./uninstall.sh --force          # skip the first confirmation; data is kept
./uninstall.sh --purge          # also remove data; requires typing "purge"
./uninstall.sh --force --purge  # only the "purge" confirmation remains
```

#### Disposition table

| Object | Location | Default uninstall | `--purge` |
|---|---|---|---|
| SQL data (bundled offline database) | `.openan/db/data/postgresql/` or `.openan/db/data/mysql/` | kept; the database is stopped through its own controller (`pg_ctl`) or PID, never the port sweep | **deleted** (the whole `.openan/`, only after the database has stopped) |
| SQL data (external database) | external instance | never touched | never touched |
| PKI | `<service>/etc/ssl/`, `<service>/etc/sign_cert/`, `/etc/nginx/ssl/`, `/etc/nginx/pki/{registry,orch}` | kept | **deleted** |
| Configuration | `config.env`, `integration_credentials.conf`, `<service>/etc/conf/` (`openan-runtime.env`, `openan-nginx.conf`, `server.conf`), `etc/config/models.yaml` | kept | **deleted** |
| Service data and logs | `<service>/data/`, `<service>/log/` | kept | **deleted** |
| Source tree and venv | everything directly inside `<service>/` except `etc/`, `data/`, `log/` | **deleted** (whitelist-retaining removal, the directory itself stays) | deleted (the whole directory) |
| nginx entry | `/etc/nginx/conf.d/openan.conf`, `/var/www/openan/`; a running nginx is reloaded, not stopped | **deleted** | deleted |
| nginx default site | `/etc/nginx/sites-available/default.openan-bak` | **restored** to `sites-enabled/default` | restored |
| systemd units | `openan-*.service` | stopped and disabled (files kept) | **deleted** |
| Offline media | tarballs, `.sha256` sidecars, `SHA256SUMS`, `install.sh`, `configure_llm.sh` | kept | kept (transfer media is yours to remove) |
| System tools | Python, Node.js, npm, nginx, openssl | kept | kept |

All matching service directories are handled, versioned (`registry-center-<version>-linux`) and unversioned alike.

#### Steps

| Step | Action | Description |
|------|--------|-------------|
| 1 | Stop OpenAN | Units disabled and stopped; processes found by port (5000/5001/8080/8899-8907/26335/26336) are killed only when their command line matches an OpenAN pattern. `--purge`: unit files deleted |
| 1.5 | Stop the bundled database | `pg_ctl stop` for PostgreSQL, `SIGTERM` for MySQL, each verified against the recorded PID and the installation's data directory; never `SIGKILL`, never the port sweep |
| 2 | nginx | nginx is **not stopped**: it is shared with the other sites of the host. A running nginx is reloaded in Step 3 |
| 3 | Remove the nginx entry | `openan.conf`, `/var/www/openan/`; the default site backup is restored. Then the remaining configuration is validated with `nginx -t` and a running nginx is reloaded, so the other sites keep being served. If the remaining configuration is invalid, nginx is left running with what it loaded and the uninstall says so. `--purge`: `/etc/nginx/ssl/` files and `/etc/nginx/pki/{registry,orch}` |
| 3.5 | `--purge`: database | `.openan/` is deleted **only after the database has stopped** |
| 4 | Service directories | Default: `find <service> -mindepth 1 -maxdepth 1 ! -name etc ! -name data ! -name log -exec rm -rf {} +`. `--purge`: the whole directory |
| 5 | `--purge`: configuration | `config.env`, the credential file, the installation record |

Every `--purge` path is checked against a whitelist before it is deleted: the installation directory (which holds `.openan/`), `/etc/nginx/ssl`, `/var/www/openan` and the exact nginx and systemd files the installer writes. Nothing outside it is removed. Files you provided yourself (`registry.env`, `orchestration.env`, model files, TLS or signing bundle directories) are never deleted — remove them yourself when they are no longer needed.

#### Confirmation

The first confirmation shows the plan (processes, units, database, nginx, project directories, level) and asks `Proceed with uninstallation? [y/N]`; `--force` skips it. With `--purge`, a second block lists every path that will be deleted permanently with the irreversibility warning (`External SQL is never touched.`) and requires the exact word `purge`:

```text
 PURGE — the following will be deleted permanently
==========================================
  /opt/openan/registry-center-1.0.2-linux  (registry-center: data, PKI, configuration, logs)
  /opt/openan/.openan  (offline database: SQL data and runtime)
  ...

WARNING: SQL data, PKI, configuration, data/ and log/ cannot be recovered
         afterwards. Back them up first. External SQL is never touched.

Type "purge" to continue (anything else aborts; nothing has been removed yet):
```

Both confirmations happen before anything is removed. `--force` never skips the second one: an unattended run cannot purge. When `--purge` was requested but not confirmed, `uninstall.sh` exits with status 1 and nothing has been removed, whichever confirmation stopped it: an unattended `./uninstall.sh --purge` without `--force` stops at the first one and also exits with status 1. Without `--purge`, a declined first confirmation exits with status 0. What to back up first and how data moves between bundled and external SQL: see [Migration and Backup Notes](#migration-and-backup-notes).

---

## LLM Configuration

LLM configuration is required for the chat model. You can configure it during installation or at any time afterwards using `configure_llm.sh`.

### Flags

| Flag | Description |
|------|-------------|
| `--reg` | Configure registry-center |
| `--orc` | Configure orchestration-center |
| (neither specified) | Default: configure both |
| `--model <name>` | LLM model name (non-interactive mode) |
| `--url <url>` | LLM API URL (non-interactive mode) |
| `--api-key <key>` | API key (or use `LLM_API_KEY` env var) |
| `--no-validate` | Skip API connection validation |
| `-h` / `--help` | Show help |

### Modes

- **Interactive** (auto-triggered when any of `--model`/`--url`/`--api-key` is missing): Prompts for each value, validates the connection, and offers retry on failure. In `--reg --orc` mode, configures registry first, then offers to reuse the same config for orchestration.
- **Non-interactive** (all parameters provided via flags): Validates once and writes the same config to all target projects.

### Examples

```bash
# Interactive (configure both projects separately, with reuse option):
./configure_llm.sh --reg --orc

# Non-interactive (same config for both projects):
./configure_llm.sh --model <model-name> --url <model-url> --api-key <your-api-key>

# API key via env var (avoids key in shell history):
LLM_API_KEY=<your-api-key> ./configure_llm.sh --model <model-name> --url <model-url>

# Update only a specific project:
./configure_llm.sh --reg --api-key <your-api-key>
./configure_llm.sh --orc --api-key <your-api-key>

# Skip validation:
./configure_llm.sh --reg --orc --model <model> --url <url> --api-key <key> --no-validate
```

> The script automatically detects installed projects via glob patterns over the versioned directories. If a project is not installed, it is skipped with a warning. Model definitions go to `etc/config/models.yaml`; the API key goes to `LLM_CHAT_API_KEY` in the private `etc/conf/openan-runtime.env` and is never written into `models.yaml`. Changes are not hot-reloaded: restart the service afterwards.
