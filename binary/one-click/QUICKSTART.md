# OpenAN One-Click Deployment & Uninstallation Script Guide

This script deploys the full OpenAN stack on a Linux server in one command: registry-center, orchestration-center, the workflow-designer web entry (or the openan-portal release when `FRONTEND_TYPE=portal` is configured), an optional agents example server, a bundled or external SQL database, and one Nginx entry that is the only publicly reachable component. The following guide provides a solution of deploying projects on vps and access the frontend on local machine，and, currently, we do not provide any solution in other way. When deployed on a VPS, the script auto-detects the VPS IP and displays remote access URLs (`https://[ip-of-vps]`) in the summary output, accessible directly from a local browser.

---

### Table of Contents

- [Prerequisites](#prerequisites)
- [From Clone to Running](#from-clone-to-running)
- [Literal configuration and database selection](#4-literal-configuration-and-database-selection)
- [Script Execution Flow](#script-execution-flow)
- [Interactive Prompts](#interactive-prompts)
- [Service Ports and URLs](#service-ports-and-urls)
- [Web Entry: Portal and Fallback](#web-entry-portal-and-fallback)
- [Versions and Integrity](#versions-and-integrity)
- [Replacing the Self-Signed Certificate with a CA-Signed Certificate](#replacing-the-self-signed-certificate-with-a-ca-signed-certificate)
- [Configuration Changes Are Not Hot-Reloaded](#configuration-changes-are-not-hot-reloaded)
- [Signing Key Rotation](#signing-key-rotation)
- [Single Instance, No HA](#single-instance-no-ha)
- [Demonstration and Production](#demonstration-and-production)
- [Log File Locations](#log-file-locations)
- [Stopping Services](#stopping-services)
- [Reinstalling over Kept Data](#reinstalling-over-kept-data)
- [Uninstalling OpenAN](#uninstalling-openan)
- [Migration and Backup Notes](#migration-and-backup-notes)

---

### Prerequisites

| Component | Minimum Version | Notes |
|-----------|----------------|-------|
| OS | Linux (x86_64 / aarch64) | Supports Debian/Ubuntu, CentOS/RHEL/Rocky/Alma/openEuler |
| Python | 3.12+ | Auto-detected; script will attempt to install |
| Node.js | 20.19+ | Auto-detected; script will attempt to install (needed for the workflow-designer build) |
| npm | Bundled with Node.js | — |
| curl | Any | Pre-installed |
| ss / lsof / fuser | At least one | Required for fail-closed listener and service-port checks |
| tar, sha256sum | Any | sha256sum verifies the portal release |
| Network | Required | GitHub access to download the component releases, and the openan-portal release when `FRONTEND_TYPE=portal` is configured |

> If Python 3.12+, Node.js 20.19+, or nginx is not installed, the script will attempt to install them via the system package manager or prebuilt binaries. This may require **sudo privileges**.

---

### From Clone to Running

#### 1. Clone the repository

```bash
git clone https://github.com/project-openan/openan-installation.git
cd openan-installation/binary/one-click
```

#### 2. Grant execute permission (if needed)

```bash
chmod +x install.sh uninstall.sh configure_llm.sh
```

#### 3. Run the script

```bash
./install.sh
```

The script handles downloads, database setup, configuration, and service startup. Interactive prompts use `/dev/tty`; when no config file exists and stdin/stdout is not a TTY, built-in demonstration defaults are used and prompts are explicitly skipped. Required demonstration secrets are generated with guaranteed uppercase/lowercase/digit quotas and persisted to a private `config.env` (0600). On a TTY, missing internal-mode secrets prompt with hidden input; pressing Enter accepts the generated random default, which is persisted in the same way.

#### 4. Literal configuration and database selection

Start from the aligned example and templates when configuring manually:

```bash
cp config.env.example config.env
cp templates/registry.env.example registry.env
cp templates/orchestration.env.example orchestration.env
chmod 600 config.env registry.env orchestration.env
./install.sh --config ./config.env
# An explicit alternate path is also supported:
./install.sh --config /secure/openan/config.env
```

`config.env` and private runtime env files are **literal data, never sourced or evaluated**. Deployment keys must match `^[A-Z][A-Z0-9_]*=`; unknown and duplicate `config.env` keys are errors. Private runtime files accept non-managed keys, but managed-key collisions and unsafe values are rejected. There are no inline comments after values: the literal parser accepts quoted whitespace or `#`, but every value propagated to `openan-runtime.env` must additionally exclude whitespace, `#`, `%`, quotes, and backslashes—quoting does not bypass runtime validation. `$`, backticks, and command substitution are not expanded. Relative paths in `config.env` resolve against that file's directory. Precedence is **flag > config.env > built-in default**. When the same secret is present in config and private env, config wins and a difference produces a warning; accepted private-env values are also persisted to the stable `config.env` snapshot. `templates/models.yaml.example` and `templates/integration_credentials.conf.example` are the aligned references for model definitions and static Bearer credentials.

**Difference from the Compose `config.env`:** key names, defaults of the Compose renderer and validation are aligned so that a Compose file can be read, with two deliberate differences. (1) The Compose parser accepts inline comments after unquoted values (`configure.py:47-50`); this parser does not — put every comment on its own line and quote any value that contains whitespace or `#`. (2) The binary defaults are demonstration defaults (see below): `PUBLIC_PORT=443`, `PUBLIC_ENABLE_HTTPS=true`, `DATABASE_INTERNAL=true`, `DATABASE_TYPE=postgresql` and a locally generated signing bundle.

**The binary demonstration defaults differ deliberately from Compose production defaults.** Port 443 with a self-signed certificate, a bundled database and a locally generated signing bundle are demo-only choices. Use a trusted CA certificate, external DBA-managed SQL and a protected production signing bundle in production.

Database matrix:

| `DATABASE_TYPE` | `DATABASE_INTERNAL=true` | `DATABASE_INTERNAL=false` |
|---|---|---|
| `postgresql` | Install/reuse PostgreSQL 15 through the OS package manager; default port 5432 | DBA pre-creates the RC/OC databases and users; default port 5432 |
| `mysql` | Install/reuse MySQL 8.4 (never MariaDB); default port 3306 | DBA pre-creates the RC/OC databases and users; default port 3306 |

When both services are selected, use distinct RC/OC database names; internal mode additionally requires distinct application usernames. Single-service installation creates and probes only that service's internal database. `DB_HOST=127.0.0.1` is valid for an external database on the same native host. The installer does not create external databases or users. It probes each selected database with that service's own venv and business credentials before startup; a probe failure is fatal. Existing internal data is reused: cluster/root initialization is fresh-only, while each selected service's missing database/user is ensured idempotently without rotating existing passwords. Changing `config.env` therefore does not reset an existing SQL account. Root credentials are passed only through the installation process environment, not runtime env files.

The installer records in `.openan-install-state` (beside `install.sh`, no secrets) which database this installation runs and whether it created the cluster. `uninstall.sh` stops and purges only a database that this installation created; a PostgreSQL 15 or MySQL 8.4 instance that already existed and was reused is never stopped or removed.

Each selected service receives `<service>/etc/conf/openan-runtime.env` (0600). The same literal environment drives registry non-interactive validation and service startup. A successful connection, `--non-interactive` check, or `/health` response does **not by itself** prove schema migration or full business readiness. The installer therefore performs a separate bounded post-start probe for every selected service, using its venv driver and business credentials to read `information_schema` in the effective PostgreSQL schema or MySQL database and verify the pinned RC/OC migration sentinels. Missing objects or timeout fail installation; no DDL, DML, or seed rows are performed by the probe.

#### 5. Choose installation mode (optional)

The script selects installation targets with **general flags** (`--reg`, `--orc`), consistent with `configure_llm.sh`'s flag design. Version flags are **specific flags**: each also selects its component and pins its source tag (ADR-024). Selection is the union of all component flags and is order-independent:

| Flag | Description |
|------|-------------|
| `--reg` | General: install registry-center (default version) |
| `--orc` | General: install orchestration-center (default version) |
| `--reg-version <tag>` | Specific: install registry-center and pin its source tag |
| `--orc-version <tag>` | Specific: install orchestration-center and pin its source tag |
| `--portal-version <tag>` | Pin the openan-portal release tag (default `v1.0.0`); selects no component, the tag must have a SHA256 pin in `install.sh` |
| (no component flag) | Default: install both (equivalent to `--reg --orc`) |
| `--sample` | Start the bundled sample agents (off by default; see the note below on what `--sample` needs) |
| `--config <path>` | Read literal deployment configuration (default: `./config.env`) |
| `-h` / `--help` | Show help and exit |

```bash
# Examples
./install.sh                    # Install everything (default: --reg --orc)
./install.sh --reg               # Install only registry-center
./install.sh --orc               # Install only orchestration-center
./install.sh --reg --orc --sample # Install everything and start sample agents
./install.sh --reg --orc-version v1.1.0 # registry-center (default) + orchestration-center v1.1.0
./install.sh --help              # Show help
```

> A specific flag is never ignored because another component's flag was used: `--reg --orc-version 1.0.2` installs registry-center (default version) **and** orchestration-center 1.0.2.

> **What `--sample` needs.** The examples server starts one service per bundled sample agent and registers their cards in registry-center with the integration token. It needs three things, and `install.sh` reports the examples as running only once their services listen (otherwise it prints the last lines of `orchestration-center*/agents-server.log`):
>
> - **A chat model.** The sample agents take their model settings from the `.env` file of the orchestration-center directory (`A2AT_LLM_PROVIDER`, `A2AT_LLM_MODEL`, `A2AT_LLM_API_KEY`, `A2AT_LLM_BASE_URL`), not from `models.yaml`. `configure_llm.sh` writes these four values from the same model and key, so the examples can only start after the chat model is configured. Without a model an executor fails to initialize and the examples server stops.
> - **The TLS certificate of orchestration-center.** The sample agents serve HTTPS with the backend's own certificate, so `--sample` turns `ORCH_ENABLE_HTTPS` on for the orchestration-center backend (the public entry and registry-center are unchanged).
> - **A chat model configured before the services start.** On a terminal, configure the model when `install.sh` asks for it: the examples start at the end of that run. Unattended, the model configuration is skipped, so the examples do not start during the first run: run `./configure_llm.sh` and then `./install.sh --sample` again (a reinstall over the kept data), which starts them.
>
> The addresses of the examples are those of the sample agent cards under `orchestration-center*/samples/agentcard`. The examples are demonstration material: do not use them in production.
**Component/config interaction:** the keys in `config.env` apply to whichever service is installed.

- **Both (default):** RC and OC, two business databases, one nginx entry with the workflow-designer web entry. OC is paired with the locally installed RC; the portal is deployed only when `FRONTEND_TYPE=portal` is configured.
- **`--reg` only:** no OC keys, no OC database, no nginx and no web entry. RC token identity still needs one enabled credential: supply `REGISTRY_CREDENTIAL_FILE`, or the installer generates one for `REGISTRY_ACCESS_TOKEN` (bundled database only) so that a later `--orc` run pairs with it. An explicitly configured `FRONTEND_TYPE=portal` is rejected (no `/api/orchestrate/` backend); otherwise the frontend is forced to `workflow-designer`.
- **`--orc` only:** `AGENT_REGISTRY_URL` must point at a reachable external RC; with `REGISTRY_AUTH_MODE=static_bearer` its `INTEGRATION_TOKEN_HMAC_KEY` and credential file must be supplied in `config.env` so that `REGISTRY_ACCESS_TOKEN` is verified before OC starts. That RC's database is never touched. The registry routes of nginx point at that URL unchanged.
- **One at a time:** `--reg` then `--orc` (or the reverse) share one bundled database; only the selected service's database and user are ensured.

Distinct database-name/internal-username checks apply only when both services are selected.

> In orchestration-only mode, set `AGENT_REGISTRY_URL` in `config.env` for noninteractive remote-RC input. The complete `http://` or `https://` URL is used verbatim for OC runtime configuration, `server.conf`, nginx and the RC readiness probe; no scheme conversion is applied. When the key is blank, the interactive prompt and the existing `https://127.0.0.1:5000` non-TTY fallback remain available. Local RC installation ignores this external-mode key and uses its explicit loopback endpoint.

**Step comparison by mode:**

| Step | `--reg --orc` | `--reg` | `--orc` |
|------|---------------|---------|---------|
| Python 3.12+ check | ✅ | ✅ | ✅ |
| Node.js / npm check & install | ✅ | ❌ Skipped | ✅ |
| Nginx check & install | ✅ | ❌ Skipped | ✅ |
| Download registry-center | ✅ | ✅ | ❌ Skipped |
| Download orchestration-center | ✅ | ❌ Skipped | ✅ |
| Portal release (download, SHA256) | ✅ | ❌ Skipped | ✅ |
| Configure registry-center | ✅ | ✅ | ❌ Skipped |
| Configure orchestration-center | ✅ | ❌ Skipped | ✅ |
| LLM configuration | ✅ Both | ✅ Registry only | ✅ Orchestration only |
| Prompt for registry URL | ❌ Direct local URL render | ❌ Not needed | ✅ Config or interactive input |
| Nginx configuration | ✅ | ❌ Skipped | ✅ `/registry/` → external URL |
| Start registry-center | ✅ | ✅ | ❌ |
| Start orchestration backend | ✅ | ❌ | ✅ |
| Start agents server | ⬜ Optional | ❌ | ⬜ Optional |
| Start Nginx | ✅ | ❌ | ✅ |

#### 6. Uninstall (optional)

```bash
./uninstall.sh           # Interactive confirmation; data is kept
./uninstall.sh --purge   # Also remove data, after typing "purge"
```

> See [Uninstalling OpenAN](#uninstalling-openan) for the two levels and the disposition table.

---

### Script Execution Flow

#### Step 0: Environment Check

- **Python 3.12+**: Tries `python3.12` → `python3` in order. If neither exists, auto-detects the distribution and attempts:
  - Debian/Ubuntu: `apt-get install python3.12` (with deadsnakes PPA fallback)
  - CentOS/RHEL/Rocky/Alma/openEuler: `dnf/yum install python3.12` (with module enable fallback)
  - Final fallback: Download standalone Python from [python-build-standalone](https://github.com/indygreg/python-build-standalone) into `.python3.12/`
- **Node.js 20.19+**: Tries existing `node` command. If not found or version insufficient, auto-detects the distribution and attempts:
  - Debian/Ubuntu: `apt-get install nodejs npm` (with NodeSource setup_20.x fallback)
  - CentOS/RHEL/Rocky/Alma/openEuler: `dnf/yum install nodejs npm` (with NodeSource setup_20.x fallback)
  - Final fallback: Download prebuilt binary from [nodejs.org](https://nodejs.org/dist/) (v20.19.0, includes npm, installed to `.node/`)
- **npm**: Verified alongside Node.js; if Node.js exists but npm is missing, attempts to install npm via package manager
- **curl / tar / sha256sum**: Checks availability

#### Step 0.5: Check Nginx

- If `nginx` or `openssl` is not installed, auto-installs via package manager (apt / dnf / yum)
- Requires sudo privileges

#### Step 0.7: Resolve the configured database

- Uses the pre-installation data-directory snapshot to distinguish a fresh installation from reuse; it never infers ownership from a systemd unit name or PID.
- Internal PostgreSQL is pinned to 15.x and internal MySQL to 8.4.x; an unsupported fresh database port fails instead of killing its listener.
- Initializes the cluster/root credentials only on fresh data; on every run it ensures each selected service's database/user idempotently and probes both selected services with their own business credentials. Existing application passwords are never rotated.
- On dnf-family hosts with SELinux Enforcing, persistently enables `httpd_can_network_connect`; lack of required sudo/root access is an explicit error.
- Writes `.openan-install-state` for `uninstall.sh`.

#### Step 1: Download Component Source

Downloads and extracts from GitHub Release (using `curl` + `tar`, no `git clone` dependency).

Defaults (overridable via config or flags; precedence: flag > config.env > built-in default):

| Component | Download URL | Version |
|-----------|-------------|---------|
| registry-center | `https://github.com/project-openan/registry-center/archive/refs/tags/<tag>.tar.gz` | latest published release (resolved via the GitHub API at install time; falls back to v1.0.0 when unreachable) |
| orchestration-center | `https://github.com/project-openan/orchestration-center/archive/refs/tags/<tag>.tar.gz` | latest published release (resolved via the GitHub API at install time; falls back to v1.0.0 when unreachable) |
| openan-portal | `https://github.com/project-openan/openan-portal/releases/download/v1.0.0/openan-portal-dist.tar.gz` | v1.0.0 (SHA256 pinned) |

Override the source tag per component to pin a different reviewed release. Version flags also select their component (ADR-024). Each download URL is derived from the built-in official GitHub source base and the selected tag; full-URL override flags are not supported:

```bash
./install.sh --reg --reg-version v1.1.0
./install.sh --reg --orc-version v1.1.0   # --orc-version also selects orchestration-center
```

> Tags accept "v1.1.0" or "1.1.0" ("v" prefix optional). Run `./install.sh --help` for details.

> If the directory already exists with its release files, the download is skipped. A `.source-version` marker records the installed tag; if it differs from the requested one, a warning is printed and the installed release is kept: this installer deploys, it does not upgrade. If only the retained runtime directories (`etc/`, `data/`, `log/`) of a default uninstall remain, the release is downloaded again and merged around them without replacing an existing file (see [Reinstalling over Kept Data](#reinstalling-over-kept-data)).

#### Step 2: Configure registry-center

1. Create a Python virtual environment (venv); an existing venv is kept
2. Install Python dependencies (`pip install -r requirements.txt`)
3. Prepare the backend TLS material (`etc/ssl/`): nothing when `REGISTRY_ENABLE_HTTPS=false`, the operator bundle from `REGISTRY_TLS_DIR`, or a development-only self-signed bundle with dynamic DNS/IP SANs. The key password is the `CERT_PASSWORD` environment variable or a generated random value — never hard-coded (ADR-023). Existing material is never overwritten
4. Install the model file (`etc/config/models.yaml`), the signing bundle (`etc/sign_cert/`, independent of TLS) and the static Bearer credential file
5. Render the deployment values directly into `etc/conf/server.conf` and `etc/conf/persistence.conf` (no init wizard); reject missing keys, duplicate keys and deployment-key overlaps in `server.properties`, then atomically replace each file through a private `0600` temporary file
6. Merge private and computed managed values into `etc/conf/openan-runtime.env` (0600), rejecting managed-key conflicts; an optional active SQL JSON profile must omit `password_env` or set it to `DB_PASSWORD`
7. Run `python -m agent_registry.init --non-interactive` as bounded static/TLS validation with the exact managed runtime env used at startup, then the independent checks: the token provider accepts the configuration, the real AgentCard signer signs and verifies a sample card, and `REGISTRY_ACCESS_TOKEN` has an enabled identity in the credential file. Any failure aborts the installation

The non-interactive check does not test database connectivity or migration, instantiate the actual signer, completely validate integration/JWK/Milvus, or prove business readiness. Its validation chain may create or chmod `log/audit` or generate `etc/conf/cipher.key`, so it is not an absolutely read-only precheck. Database connectivity is checked separately with business credentials. RC `/health` readiness, the published JWKS and independent RC schema acceptance are all required before OC startup; none is replaced by the non-interactive check.

#### Step 3: Configure orchestration-center

1. Create a Python virtual environment (venv); an existing venv is kept
2. Install backend Python dependencies
3. Prepare the backend TLS material (`etc/ssl/`) as for registry-center
4. Deploy the web entry to `/var/www/openan/`: the workflow-designer build (`npm install --force`, `npm run build`), or — when `FRONTEND_TYPE=portal` is configured — the verified portal release

#### Step 3.5: Configure registry URL, managed OC environment & LLM

**This step involves user interaction. See [Interactive Prompts](#interactive-prompts).**

- Option to skip LLM configuration
- Delegates to `configure_llm.sh` for interactive input, validation, and writing (in `--reg --orc` mode, configures registry and orchestration separately with a reuse option)
- `configure_llm.sh` writes the chat model into the service's `etc/config/models.yaml` and the API key into `LLM_CHAT_API_KEY` of the private `etc/conf/openan-runtime.env`; no plaintext key goes into `models.yaml`
- Automatic LLM connectivity validation (per-project, sends a test request); allows re-entry or skipping on validation failure
- Regardless of whether skipped, the script always prints `configure_llm.sh` usage at the end of Step 3.5 for users to reconfigure LLM at any time
- `--reg --orc` mode: directly renders the explicit local RC endpoint (its scheme follows `REGISTRY_ENABLE_HTTPS`) into OC configuration; no broad `https→http` replacement is used
- `--orc` (without `--reg`) mode: reads `AGENT_REGISTRY_URL` from literal config input or prompts on a TTY, then renders the complete URL verbatim through private atomic `0600` replacement
- Renders the managed OC environment (account mode `user`, public scheme from `PUBLIC_ENABLE_HTTPS`, database and TLS keys) into `orchestration-center/etc/conf/openan-runtime.env`; with `ORCH_ENABLE_HTTPS=true` the service's own certificate validator must accept `etc/ssl` before anything starts

#### Step 3.7: Configure Nginx

1. Prepare the public entry certificate only for `PUBLIC_ENABLE_HTTPS=true`: operator bundle (`PUBLIC_TLS_DIR`), the existing `/etc/nginx/ssl/cert.pem|key.pem`, or a self-signed certificate with DNS/IP SANs (valid for 365 days)
2. Install the nginx-side proxy bundles of HTTPS backends under `/etc/nginx/pki/<role>/`
3. Generate the nginx configuration (`/api/orchestrate`, `/api/registry`, `/api/registry-center`, `/rest/v1/orchestrate`, `/api/v1/orchestrate` and `/registry` routes, the static web entry, one SSE policy, the safe log format) and deploy it to `/etc/nginx/conf.d/openan.conf`
4. Back up the Debian/Ubuntu default site: it is moved to `/etc/nginx/sites-available/default.openan-bak`, not deleted; `uninstall.sh` restores it
5. Test the nginx configuration (`nginx -t`)

#### Step 4: Start All Services

Starts the selected services in order. An occupied service port is an error and its listener is printed; the installer never frees a service port by killing an arbitrary process, and preflight fails if no supported listener-discovery tool is available. Residual sample processes are cleaned only after OpenAN command-line identification. RC `/health`, the published JWKS and independent RC schema acceptance complete before OC starts; OC must also pass its own schema acceptance before the success summary.

| Service | Port | Start Method |
|---------|------|-------------|
| registry-center | 5000 | `python -m agent_registry.start` |
| orchestration-center backend | 5001 | `python -m orchestrate.start` |
| agents example server | the ports of the sample agent cards | `python -m samples.start_agents_server` |
| Nginx public entry | `PUBLIC_PORT` (default 443) | `systemctl start nginx` or `nginx` |

> Where systemd runs, the installer renders and enables `openan-registry-center.service` and `openan-orchestration-center.service` (`Restart=always`, managed env via `EnvironmentFile=`). Without systemd the services start with `nohup` and must be restarted by re-running `install.sh` after a reboot.
>
> The web entry is static files served by nginx, not a separate process (see ADR-014).

---

### Interactive Prompts

During execution, the script may present the following prompts. Missing internal-mode secrets also prompt with hidden input; Enter accepts and persists a generated random default. Other prompts concern sudo authentication or LLM configuration.

#### 1. sudo Password Prompt (may appear multiple times)

```
[sudo] password for <username>:
```

**When**: When the script needs to install Python, Node.js, npm, nginx, openssl, or modify `/etc/nginx/` and `/var/www/openan`.

**What to do**: Enter your sudo password. If running as root, this prompt will not appear.

---

#### 2. Skip LLM Configuration

```
Skip LLM configuration and configure manually? [y/N]:
```

**What**: Choose whether to skip the LLM configuration step. If skipped, the script will not ask for model name, API URL, or API Key and leaves the generated placeholder model definition in place. If not skipped, `configure_llm.sh` handles the interactive configuration: in `--reg --orc` mode, it configures registry first, then prompts whether to use the same config for orchestration.

**Default**: `N` (do not skip, enter interactive configuration)

**What to do**:
- Press Enter (or type `n`) to enter the interactive LLM configuration flow
- Type `y` to skip LLM configuration and use the placeholder

> Regardless of whether you skip, the script always prints `configure_llm.sh` usage at the end of Step 3.5 for you to reconfigure the LLM at any time:

```bash
# Reconfigure LLM (run from the script directory):
./configure_llm.sh --model <model-name> --url <model-url> --api-key <your-api-key>

# Or pass API key via env var (avoids key in shell history):
LLM_API_KEY=<your-api-key> ./configure_llm.sh --model <model-name> --url <model-url>

# Interactive mode (configure registry and orchestration separately, with reuse option):
./configure_llm.sh --reg --orc

# Update only a specific project (default: both):
./configure_llm.sh --reg --api-key <your-api-key>
./configure_llm.sh --orc --api-key <your-api-key>

# Show full help:
./configure_llm.sh --help
```

> **`--reg`/`--orc` flags**: The install script and `configure_llm.sh` use the same flags. If the specified project is not installed, the script detects this before asking for config and skips it with a warning. If neither project is installed, the script exits with an error.
>
> If you skipped interactive configuration, LLM-related features will not work until `configure_llm.sh` has configured the chat model.

---

> **Split-asking flow in `--reg --orc` mode**: `configure_llm.sh` first asks for registry's LLM config (prompts 3-5 below), then after validation prompts "Use same LLM config for orchestration? [Y/n]". Choose Y to reuse all registry config values; choose n to enter orchestration config separately. When only `--reg` or `--orc` is specified, only one project is configured.

#### 3. LLM Model Name

```
Enter LLM model name:
```

**What**: Specifies the LLM chat model name. The script uses this name to call the LLM API.

**Default**: None (must be entered)

**What to do**: Type your model name.

---

#### 4. LLM API URL

```
Enter LLM API URL:
```

**What**: The LLM service API endpoint (OpenAI-compatible format). The script automatically appends `/chat/completions` if not already present.

**Default**: None (must be entered)

**What to do**: Type your API URL.

---

#### 5. LLM API Key

```
Enter your API key:
```

**What**: The API key for calling the LLM API, used for authentication.

**Default**: None (must be entered)

**What to do**: Enter the API key obtained from your LLM provider. If left empty, validation is skipped and you must configure the key later with `configure_llm.sh`.

> The key is masked in output (only first 4 and last 4 characters shown).

---

#### 6. Retry Prompt After LLM Validation Failure

When API Key / URL / model validation fails, the script re-prompts for all three:

```
[RETRY] Please re-enter LLM configuration.
        (Type 'skip' at any prompt to bypass validation)

Model [current model]:
API URL [current URL]:
API key [***]:
```

**What to do**:
- Correct the erroneous value and press Enter
- Type `skip` at any prompt to bypass validation (the configuration may be incorrect; re-run `configure_llm.sh` later)
- Press Enter to keep the current value unchanged

---

#### 7. Registry Center URL (--orc mode only, without --reg)

```
Enter registry center URL [configured AGENT_REGISTRY_URL, or https://127.0.0.1:5000]:
```

**What**: In `--orc` mode (without `--reg`), orchestration-center needs to connect to a running registry-center. Set `AGENT_REGISTRY_URL` in `config.env` for noninteractive input; on a TTY, that value becomes the prompt default.

**Default**: `AGENT_REGISTRY_URL` when configured, otherwise `https://127.0.0.1:5000`

**What to do**:
- Press Enter for the default (for a locally running registry-center)
- Enter the actual URL of a remote registry-center (e.g., `https://10.0.0.5:5000`)

> The URL is written as-is to `agent_registry_url` in `server.conf` and the `AGENT_REGISTRY_URL` environment variable — no `https→http` conversion. Ensure the URL matches the registry-center's actual running mode (HTTP or HTTPS).
>
> The Nginx `/registry/` location also proxies to this URL.

---

### Service Ports and URLs

After deployment, services are accessible at the following addresses. `<entry>` is `https://[ip-of-vps]` by default, or `http(s)://[ip-of-vps]:<PUBLIC_PORT>` when `PUBLIC_PORT` is not the default of the public scheme.

| Service | Local Access | Remote Access (via the Nginx entry) |
|---------|--------------|-------------------------------------|
| registry-center | `http(s)://127.0.0.1:5000` (scheme per `REGISTRY_ENABLE_HTTPS`) | `<entry>/registry/`; portal mode also `<entry>/api/registry/` and `<entry>/api/registry-center/` |
| orchestration-center backend | `http(s)://127.0.0.1:5001` (scheme per `ORCH_ENABLE_HTTPS`) | `<entry>/api/orchestrate/` and `<entry>/api/v1/orchestrate/` (forwarded unchanged, Bearer only); portal mode also `<entry>/rest/v1/orchestrate/` |
| Web entry (portal or workflow-designer) | — | `<entry>/` |
| agents example server | addresses from the sample agent cards | — (no nginx proxy) |
| Nginx public entry | — | `<entry>` (`PUBLIC_BIND:PUBLIC_PORT`) |

| Route on the entry | Target | Rewriting |
|--------------------|--------|-----------|
| `/` | static web entry in `/var/www/openan` | SPA fallback to `index.html` |
| `/api/orchestrate/<rest>` | orchestration-center | prefix stripped: the backend receives `/<rest>` |
| `/api/registry/<rest>` (portal mode) | registry-center | prefix stripped |
| `/api/registry-center/<rest>` (portal mode) | registry-center | prefix stripped; the gateway the portal's registry-center plugin declares (portal dist v1.0.0) |
| `/rest/v1/orchestrate/<rest>` (portal mode) | orchestration-center | forwarded unchanged; `/rest/v1/orchestrate` redirects to the trailing-slash form |
| `/api/v1/orchestrate/<rest>` | orchestration-center | forwarded unchanged, no browser gateway marker (Bearer only, as in Compose); `/api/v1/orchestrate` redirects to the trailing-slash form |
| `/registry/<rest>` | registry-center (or the external RC URL in `--orc`-only mode) | prefix stripped |
| `/registry` (portal mode, no trailing slash) | portal entry document | the registry-center plugin's page route |
| `/plugins/` (portal) | static plugin bundles | no-cache, CORS allowed |

> **VPS remote access**: When the script runs on a VPS, the summary auto-detects the VPS network IP (via `hostname -I`) and displays remote access URLs. Replace `[ip-of-vps]` with your actual VPS IP address (e.g., `https://203.0.113.50`).
>
> All backend services bind to `127.0.0.1` and cannot be accessed externally. **Nginx is the sole remote entry point**, listening on `PUBLIC_BIND:PUBLIC_PORT` (default `0.0.0.0:443`). The agents example server has no nginx proxy and is not remotely accessible.
>
> Every proxied API location uses HTTP/1.1 with an empty `Connection` header, passes the caller's `Authorization` through unchanged, overwrites `X-OpenAN-Browser-Gateway: 1` on the orchestration and registry gateway routes, and applies one streaming policy for SSE: `proxy_buffering off` and `proxy_read_timeout 3600s`. The access log of the entry (`log_format openan_safe`) records address, method, URI and status without query strings.
>
> With `PUBLIC_TLS_DIR` empty, nginx uses a self-signed certificate and browsers show a security warning. To remove the warning, see [Replacing the Self-Signed Certificate with a CA-Signed Certificate](#replacing-the-self-signed-certificate-with-a-ca-signed-certificate).

---

### Web Entry: Portal and Fallback

`FRONTEND_TYPE` selects what nginx serves at `/` (deployment contract L20):

| Value | Web entry | Material |
|---|---|---|
| `workflow-designer` (default) | workflow-designer built from the orchestration-center source | `npm install --force` + `npm run build` |
| `portal` | openan-portal release (`index.html` + `assets/` + `plugins/`) | downloaded once into `vendor/portal/openan-portal-dist-<tag>.tar.gz`, SHA256-verified against the per-tag pin table in `install.sh` on every use; the workflow-designer build is skipped |

The portal is opt-in: set `FRONTEND_TYPE=portal` in `config.env` to deploy it.

**Integrity is fail-closed.** The portal tag (`PORTAL_VERSION`, default `v1.0.0`) must have a SHA256 pin in `install.sh`; a tag without a pin, or bytes that do not match their pin, refuses the installation — an unpinned portal dist is never installed. The static conclusion about the pinned `v1.0.0` dist (it uses EventSource/SSE and no WebSocket) is bound to that digest; a version or digest change requires a re-check.

**Fallback rule (deployment contract L189):**

| `FRONTEND_TYPE` | Portal release | Result |
|---|---|---|
| `portal` set explicitly | cannot be fetched, fails verification or is unusable | **installation refused** |
| `portal` without a `config.env` entry (not produced by the built-in default) | cannot be fetched (offline, unknown asset) | **falls back to workflow-designer with a warning** |
| `portal` without a `config.env` entry | downloaded bytes fail the pin, or the verified archive is not a usable dist | installation refused (corruption or tampering, not a missing release) |
| `workflow-designer` (default) | — | workflow-designer, nothing is downloaded |

A cached archive that no longer matches its pin (for example after manual modification) is discarded and downloaded again; a damaged cache is never installed. A registry-only installation has no web entry.

The webroot holds exactly one frontend: each run replaces `/var/www/openan/` completely, so a portal never mixes with a previous designer build or the other way round.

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

### Versions and Integrity

| Component | Pin | Integrity |
|---|---|---|
| registry-center | `REGISTRY_VERSION`, `--reg-version` (default: the latest published release, resolved through the GitHub API at install time) | tag pin + `.source-version` marker; GitHub archive tarballs have no stable SHA256, so no digest is pinned |
| orchestration-center | `ORCHESTRATION_VERSION`, `--orc-version` (default: the latest published release) | same as registry-center |
| openan-portal | `PORTAL_VERSION`, `--portal-version` (default `v1.0.0`) | SHA256 pin table in `install.sh`, fail-closed |

Precedence is flag > `config.env` > built-in default. The summary prints the effective versions of all three. A different tag requested for an installation that already exists on disk is reported with a warning and the installed release is kept: **this installer deploys, it does not upgrade.** To move an existing installation to another version, back up (see [Migration and Backup Notes](#migration-and-backup-notes)), run `./uninstall.sh --purge` and install again.

> **Difference from the offline installer:** here `--reg-version`/`--orc-version` select the component and the tag to **download**. The [offline installer](../offline-install/QUICKSTART.md#versions-and-integrity) never downloads, so there the same flags only **compare** with the version of the tarball that auto-detect found and refuse a mismatch.

---

### Replacing the Self-Signed Certificate with a CA-Signed Certificate

The installer generates self-signed certificates automatically. For production use, replace them with certificates issued by a trusted CA (your organization's internal CA or a public CA). Keep the certificate roles separate:

| Certificate role | Files | Used by |
|------------------|-------|---------|
| Nginx entry-point TLS | `/etc/nginx/ssl/cert.pem` (certificate), `/etc/nginx/ssl/key.pem` (private key), optional `cert_pwd` | Nginx public entry on `PUBLIC_PORT` — the certificate every remote client (browser, agent) sees |
| registry-center backend TLS | `registry-center/etc/ssl/server.cer` (certificate), `etc/ssl/trust.cer` (CA trust chain), `etc/ssl/server_key.pem` (private key), `cert_pwd`; mTLS adds `probe-client.cer`/`.key` | registry-center backend HTTPS when `REGISTRY_ENABLE_HTTPS=true`; with HTTPS off no backend material is generated |
| orchestration-center backend TLS | `orchestration-center/etc/ssl/` with the same layout | orchestration-center backend HTTPS when `ORCH_ENABLE_HTTPS=true` |
| registry-center signing | `registry-center/etc/sign_cert/sign.cer`, `sign_key.pem`, `cert_pwd` | AgentCard JWS signing and JWK public-key publication; independent of backend TLS, enabled by default |
| nginx proxy bundles | `/etc/nginx/pki/registry/`, `/etc/nginx/pki/orch/` | nginx → backend TLS verification and client certificates |

The preferred way to supply every bundle is `config.env` (`PUBLIC_TLS_DIR`, `REGISTRY_TLS_DIR`, `ORCH_TLS_DIR`, `REGISTRY_SIGN_DIR`, `*_PROXY_TLS_DIR`, `REGISTRY_CLIENT_TLS_DIR`) and to re-run `./install.sh`: it validates the required DNS/IP SANs at install time and restarts the services. The steps below replace files in place.

**Key length:** registry-center and orchestration-center accept RSA keys of at least 3072 bits or ECDSA keys of at least 256 bits for their backend certificate and for the trusted CA certificate (`trust.cer`). They refuse to start with shorter keys, so `install.sh` rejects such a bundle when it is supplied. The certificate of the public nginx entry has no such limit.


Replacing the **Nginx certificate** removes the browser security warning and is what most deployments need. The registry-center backend TLS certificate only needs replacement when backend HTTPS is enabled. Rotating signing material is a separate operation; see [Signing Key Rotation](#signing-key-rotation).

#### 1. Obtain a CA-signed certificate

Request a certificate for the hostname clients will use to reach the server (e.g., `openan.example.com` — the name must appear in the certificate's SAN; a bare IP address only works if your CA issues IP-SAN certificates). You need:

- The certificate chain in PEM format (leaf + intermediates, often named `fullchain.pem`)
- The private key in PEM format. The Nginx commands below use an unencrypted key because Nginx runs unattended; protect it with `600` file permissions (see ADR-023). registry-center backend TLS instead follows its `ssl_keyfile_password` configuration, and signing keys follow the separate `jwk_private_key_password` setting — do not apply one role's password rule to another.

#### 2. Replace the Nginx certificate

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

#### 3. (Optional) Replace the registry-center backend TLS certificate

These steps replace only backend TLS material; they do not enable HTTPS/mTLS or configure JWK signing. The registry-center reads its backend certificate from `etc/ssl/` inside its install directory (`server.conf` points to the `etc/ssl/` copies):

```bash
cd registry-center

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

# Restart through the installer with the original literal configuration.
# Do not source openan-runtime.env: it is operational data, not shell code.
./install.sh --config /secure/openan/config.env --reg
```

The installer reloads the same 0600 `etc/conf/openan-runtime.env` for validation and startup. Do not export a second set of database values manually.

#### Notes

- The installer only generates certificates when they do not already exist, so re-running it will **not** overwrite your CA-signed files.
- These steps also apply to certificate renewal — repeat the copy and reload/restart steps with the renewed files.
- Nginx reload (`nginx -s reload`) applies the new certificate without dropping connections; the registry-center must be restarted as shown above.
- A default uninstall keeps `/etc/nginx/ssl/` and `/etc/nginx/pki/`; `--purge` removes them.

---

### Configuration Changes Are Not Hot-Reloaded

Signing material, `models.yaml` and the private `openan-runtime.env` are read when a service starts. Nothing is hot-reloaded (deployment contract L124/L134):

- After replacing `etc/sign_cert/*`, `etc/config/models.yaml` or `openan-runtime.env`, restart the service: `sudo systemctl restart openan-registry-center.service` (or `openan-orchestration-center.service`), or re-run `./install.sh`, which stops and restarts with the re-rendered configuration. `install.sh` reports which of these files changed since its last start.
- Prefer `config.env` plus `configure_llm.sh` over editing the rendered files: a later run renders the managed values again from `config.env`.
- The nginx configuration is re-rendered on every run; nginx is reloaded.

---

### Signing Key Rotation

Signing material is never hot-updated: replacing `sign.cer`/`sign_key.pem` takes effect only after registry-center restarts. Rotation therefore has two parts, in this order — **new key signs, then the trusted public key is distributed**. Doing it the other way round opens a window in which freshly signed AgentCards fail verification because consumers still trust only the old key (deployment contract L122/L124).

1. **Replace the material.** Put the new CA-issued bundle (`sign.cer`, `sign_key.pem`, `cert_pwd`) into the directory named by `REGISTRY_SIGN_DIR`, or replace the files in `registry-center/etc/sign_cert/`. Existing material is never overwritten by the installer: to let it generate a new local demonstration bundle instead, move the old `etc/sign_cert/` away first.
2. **Restart registry-center:** `sudo systemctl restart openan-registry-center.service`, or re-run `./install.sh --reg` (it re-syncs an operator bundle from `REGISTRY_SIGN_DIR` and restarts the service). The installer verifies the real signer before the service starts.
3. **Distribute the new public key** (`sign.cer`) to every consumer that verifies AgentCards, alongside the old one until the old key is retired. Consumers that do not fetch the JWKS (`REGISTRY_PUBLIC_BASE_URL` empty means signatures carry no `jku`) must be given the key explicitly.
4. **Verify the JWKS:** `curl -k https://<host>/registry/rest/v1/registry-center/keys` must list the new key (`kid` = the certificate serial in hexadecimal, printed by the installer), and a freshly registered AgentCard must verify with the new public key.

Keep the old public key trusted on consumers until no AgentCard signed with it is in circulation, then remove it. Rotate the related secrets in the database/providers as well as in the configuration.

---

### Single Instance, No HA

Run exactly one registry-center and one orchestration-center per set of databases. OC sessions and RC health-event SSE listeners, event wake-ups and the scheduler live in process memory; the shared SQL database does not coordinate between instances (deployment contract L134/L191). Do not start a second instance against the same databases and do not put the backend ports behind a load balancer. The installer binds both services to `127.0.0.1` behind the single nginx entry and refuses an occupied service port instead of replacing its listener. A restart invalidates OC sessions and reconnects SSE streams; users log in again.

**One installation per host.** The service units, the nginx entry configuration and the web root have fixed names, so a host holds exactly one binary installation, in one directory. To install the two services one after the other, run `install.sh` twice in that same directory (for example first with `--reg`, then with `--orc`); it keeps one `config.env` and one database that way. A second installation directory on the same host would create its own `config.env` with other passwords, cannot connect to the database of the first, and stopping one installation's services stops the other's as well.

---

### Demonstration and Production

**Demonstration (default, no `config.env`)** — for a local or lab evaluation only:

- Self-signed HTTPS entry on port 443, a bundled PostgreSQL/MySQL database, a locally generated signing bundle and self-signed backend material when HTTPS is enabled. These are development material.
- Missing secrets are generated and persisted to `config.env`; the sample agents server can be started with `--sample` (it carries demo agents and must not be exposed).
- To evaluate quickly: `./install.sh --sample` on a TTY, or `./install.sh` without a TTY for an unattended demo.

**Production** — provide `config.env` and review every ★ item in `config.env.example`:

- `PUBLIC_TLS_DIR`: a CA-issued entry certificate whose SAN matches the browser address. Never expose a self-signed entry.
- `DATABASE_INTERNAL=false`: external SQL with DBA-precreated, separate RC/OC databases and users; credentials supplied in `config.env`.
- `REGISTRY_SIGN_DIR`: a protected, CA-issued signing bundle (deployment contract L18).
- `REGISTRY_TLS_DIR`/`ORCH_TLS_DIR` with `*_ENABLE_HTTPS=true`, plus the nginx and OC client bundles (`*_PROXY_TLS_DIR`, `REGISTRY_CLIENT_TLS_DIR`), for backend HTTPS/mTLS. HTTP (public or backend) is for trusted networks only: credentials then travel unencrypted.
- Your own `integration_credentials.conf` (token digests only) and private runtime env files; `chmod 600` on all of them.
- Do **not** use `--sample` in production: the contract keeps sample accounts and agents out of the business deployment (deployment contract L175), and sample accounts are not part of any acceptance.

---

### Log File Locations

| Service | Log Path |
|---------|----------|
| registry-center | `registry-center/registry-center.log` |
| orchestration backend | `orchestration-center/backend.log` |
| workflow-designer build (only when the designer is the web entry) | `orchestration-center/frontend-build.log` |
| agents example server | `orchestration-center/agents-server.log` |
| registry-center audit | `registry-center/log/audit/` |

> Paths are relative to the script directory (i.e., `binary/one-click/`). With systemd 240 or newer the units write to these files (`StandardOutput=append:`); older systemd sends the streams to the journal instead (`journalctl -u <unit>`). The process logs at the top of a service directory are removed by a default uninstall together with the application; the service-owned `log/` directory is kept.

---

### Stopping Services

The script dynamically outputs the PIDs and stop command for services that were actually started. To stop:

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

> Replace `<PID>` with the actual PIDs output at the end of the script.

---

### Reinstalling over Kept Data

A default uninstall (and any interrupted removal) leaves `etc/`, `data/` and `log/` in each service directory. Re-running `./install.sh` over such a tree is a **retained-data reinstall**, not a fresh installation:

- The release is fetched again and merged around the existing directories. Existing files in `etc/`, `data/` and `log/` are never replaced by a shipped template; a stale `etc/conf/server.conf` is not "restored" but re-rendered deterministically from the retained `config.env`.
- PKI (`etc/ssl`, `etc/sign_cert`), the SQL accounts and the OC admin account are reused, never reset. Keep the `config.env` of the original installation: the generated secrets in it must match the retained data.
- `data/` is cleaned only for a brand-new tree; the venv of an existing tree is kept.
- `python -m agent_registry.init --non-interactive` is re-run as a bounded validation. It is not an absolutely read-only or complete precheck (see Step 2).
- The release tag recorded by the installed tree wins over a different requested tag: this installer deploys, it does not upgrade.

**The reinstall signal is the install marker plus the original `config.env`.** `install.sh` announces a retained-data reinstall (`[REINSTALL] …`) when it finds `<service>/etc/conf/.openan-installed`, and the summary reports `reinstall over kept data=true`. Keep the `config.env` of the original installation: the secrets generated at first install were written there and must match the retained SQL accounts, the orchestration-center admin and the signing keys. If the marker is found but `config.env` is missing, every secret would be generated anew and could not match the retained data — the installer says so before it touches anything: without a TTY it stops (and removes the `config.env` it had just generated), on a TTY it warns and lets you enter the original secrets at the prompts.

**When an installation fails, the host is left as it was.** If the failed run created the bundled database, `install.sh` removes it again before it exits: the data directory, the packages it installed and the package repository configuration it added. The services it started are stopped. Correct the cause and run `./install.sh` again, in the same directory: its `config.env` is reused and the database is created anew. A database that existed before the run (a reinstall over kept data) and an external database are never touched.

---

### Uninstalling OpenAN

`uninstall.sh` has two levels. System-level shared software — the system nginx, Python, Node.js, npm and openssl — is never removed at any level (ADR-007).

```bash
./uninstall.sh                  # interactive confirmation; data is kept
./uninstall.sh --force          # skip the first confirmation; data is kept
./uninstall.sh --purge          # also remove data; requires typing "purge"
./uninstall.sh --force --purge  # only the "purge" confirmation remains
```

#### Disposition table

| Object | Location | Default uninstall | `--purge` |
|---|---|---|---|
| SQL data (bundled database this installation created) | PostgreSQL `/var/lib/postgresql/15/main` (apt) or `/var/lib/pgsql/15/data` (dnf), MySQL `/var/lib/mysql` | kept; the database is stopped through systemd or its PID file | **deleted** (only after it has stopped) |
| SQL data (cluster that existed before the installation) | same roots | never stopped, never deleted | never stopped, never deleted |
| SQL data (external database) | external instance | never touched | never touched |
| PKI | `<service>/etc/ssl/`, `<service>/etc/sign_cert/`, `/etc/nginx/ssl/`, `/etc/nginx/pki/{registry,orch}` | kept | **deleted** |
| Configuration | `config.env`, `integration_credentials.conf`, `<service>/etc/conf/openan-runtime.env`, `etc/config/models.yaml`, `etc/conf/server.conf` | kept | **deleted** |
| Service data and logs | `<service>/data/`, `<service>/log/` | kept | **deleted** |
| Source tree and venv | everything directly inside `<service>/` except `etc/`, `data/`, `log/` | **deleted** (whitelist-retaining removal, the directory itself stays) | deleted (the whole directory) |
| Local toolchains | `.python3.12/`, `.node/` | kept (rebuilding needs network access) | **deleted** |
| Portal release cache | `vendor/portal/` | kept | **deleted** |
| nginx entry | `/etc/nginx/conf.d/openan.conf`, `/var/www/openan/`, local `openan-nginx.conf`; a running nginx is reloaded, not stopped | **deleted** | deleted |
| nginx default site | `/etc/nginx/sites-available/default.openan-bak` | **restored** to `sites-enabled/default` | restored |
| systemd units | `openan-*.service` | stopped and disabled (files kept) | **deleted** |
| Database packages (one-click) | apt/dnf PostgreSQL 15 / MySQL 8.4 packages; on Debian also `postgresql-common` and `postgresql-client-common` when no other PostgreSQL version is installed, and the MySQL `*-core` packages | kept | **removed** (a failing package is a warning; the others continue; a package that another installed package depends on is kept) |
| Package repository configuration (one-click) | `/etc/apt/sources.list.d/mysql.list`, `/usr/share/keyrings/mysql.gpg`, `/etc/apt/sources.list.d/pgdg.list`, `/usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg`, only those that `install.sh` created | kept while the database packages are kept | **deleted** |
| System tools | system Python, Node.js, npm, nginx, openssl | kept | kept |

The database that `uninstall.sh` stops or purges is the one recorded in `.openan-install-state`. Without a record (an installation made before the record existed) the database is left exactly as it is.

#### Steps

| Step | Action | Description |
|------|--------|-------------|
| 1 | Stop OpenAN | Units disabled and stopped; processes found by port (5000/5001/8080/8899-8907/26335/26336) are killed only when their command line matches an OpenAN pattern. `--purge`: unit files deleted |
| 1.5 | Stop the bundled database | systemd unit or PID recorded by `install.sh`; never the port sweep, never `SIGKILL`. Not done for a pre-existing or external database |
| 2 | nginx | nginx is **not stopped**: it is shared with the other sites of the host. A running nginx is reloaded in Step 3 |
| 3 | Remove the nginx entry | `openan.conf`, `/var/www/openan/`, local conf copy; the default site backup is restored. `--purge`: `/etc/nginx/ssl/` files and `/etc/nginx/pki/{registry,orch}` |
| 3.5 | `--purge`: database | The data directory is deleted **only after the database has stopped**; the database packages are removed one by one |
| 4 | Service directories | Default: `find <service> -mindepth 1 -maxdepth 1 ! -name etc ! -name data ! -name log -exec rm -rf {} +`. `--purge`: the whole directory |
| 5 | `--purge`: toolchains and configuration | `.python3.12/`, `.node/`, `vendor/portal/`, `config.env`, the credential file, the installation record |

Every `--purge` path is checked against a whitelist before it is deleted: the installation directory, `/var/lib/postgresql`, `/var/lib/pgsql`, `/var/lib/mysql`, `/etc/nginx/ssl`, `/var/www/openan` and the exact nginx and systemd files the installer writes. Nothing outside it is removed; a path outside it is reported and left alone. Files you provided yourself (`registry.env`, `orchestration.env`, model files, TLS or signing bundle directories outside the installation directory) are never deleted — remove them yourself when they are no longer needed.

#### Confirmation

```text
==========================================
 OpenAN Uninstallation Plan
==========================================

Processes to kill:
  kill PID 12345 (port 5000, registry-center)
  ...

Nginx to clean:
  reload nginx (it keeps serving the other sites of this host)
  delete /etc/nginx/conf.d/openan.conf
  ...

Project directories:
  /opt/openan/registry-center/: delete everything except etc/, data/ and log/
  ...

Level: default — PRESERVED: SQL data, PKI, configuration, <service>/data and
       <service>/log, the database packages, .python3.12/ and .node/.
       Use --purge to remove them as well.

Proceed with uninstallation? [y/N]:
```

Type `y` to confirm, or anything else to cancel. `--force` skips this confirmation. With `--purge`, a second block lists every path that will be deleted permanently, the database packages to remove and the irreversibility warning, and requires the exact word `purge`:

```text
 PURGE — the following will be deleted permanently
==========================================
  /opt/openan/registry-center  (registry-center: data, PKI, configuration, logs)
  /var/lib/postgresql/15/main  (SQL data of the bundled postgresql database)
  ...
Database packages to remove: postgresql-15 postgresql-client-15

WARNING: SQL data, PKI, configuration, data/ and log/ cannot be recovered
         afterwards. Back them up first. External SQL is never touched.

Type "purge" to continue (anything else aborts; nothing has been removed yet):
```

Both confirmations happen before anything is removed. `--force` never skips the second one: an unattended run cannot purge. When `--purge` was requested but not confirmed, `uninstall.sh` exits with status 1 and nothing has been removed.

---

### Migration and Backup Notes

This installer deploys; it does not upgrade. Version changes of RC, OC or the portal over existing data are a separate activity: no schema migration, rollback or data compatibility is provided or validated here.

**Before an uninstall with `--purge`, a version change or a host move, back up explicitly:**

- SQL: `pg_dump` / `mysqldump` of both business databases.
- PKI: `<service>/etc/ssl/`, `<service>/etc/sign_cert/`, `orchestration-center/etc/registry_tls/`, `/etc/nginx/ssl/`, `/etc/nginx/pki/`.
- Configuration: `config.env`, `integration_credentials.conf`, `registry.env`, `orchestration.env`, `<service>/etc/conf/` (including `openan-runtime.env` and `server.conf`) and `<service>/etc/config/models.yaml`.
- `<service>/data/` and `<service>/log/`.

**Moving data:**

- A bundled database can be moved to an external one, or the other way round, only with a standard `pg_dump`/`pg_restore` or `mysqldump`/`mysql` export and import. Reinstall with the target `DATABASE_INTERNAL`/`DB_HOST` settings and restore the dumps into the two business databases.
- Data of the old file-based storage mode of registry-center (for example `data/agentcard.json`) is demonstration data and is **not migrated** into SQL. There is no migration claim for it.
- Public workflow templates are a read-only resource that ships with the service source (`samples/workflow_templates/`); they do not live in the runtime `data/` directory. Custom templates of an older deployment must be reviewed by a person and moved into the service resource directory together with the new source. **Never copy the whole local `data/` directory over.**
- A database or cluster that this installation did not create is never removed by `uninstall.sh`; migrate it with your own database procedures.
