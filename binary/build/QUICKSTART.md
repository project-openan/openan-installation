# OpenAN Offline Package Builder

`pack.sh` builds **self-contained offline deployment packages** for OpenAN. Run it on an **online build machine**; transfer the resulting archives, checksum files, and offline installer to an offline machine. Installation requires no internet access, but the offline host must still provide the documented OS architecture, glibc, tools, and shared libraries.

---

## Table of Contents

- [How It Works](#how-it-works)
- [Prerequisites](#prerequisites)
- [Usage](#usage)
- [What the Script Does](#what-the-script-does)
- [Portal Media Pin](#portal-media-pin)
- [Database Media Pins](#database-media-pins)
- [PostgreSQL CI Build Environments](#postgresql-ci-build-environments)
- [Output](#output)
- [Offline Database Host Requirements](#offline-database-host-requirements)
- [Checksum Verification](#checksum-verification)
- [Next Steps](#next-steps)

---

## How It Works

```
 ┌───────────────────────┐          ┌───────────────────────┐
 │   Online Machine      │          │  Offline Machine      │
 │                       │          │                       │
 │  1. ./pack.sh         │  transfer│  2. ./install.sh      │
 │     ↓                 │ ───────> │     ↓                 │
 │  dist/*.tar.* +       │  USB/SCP │  Verify checksums,    │
 │  *.sha256 +           │          │  extract, install     │
 │  SHA256SUMS           │          │  and start services   │
 └───────────────────────┘          └───────────────────────┘
```

Registry-center and orchestration-center are packed independently with:

- Full project source code.
- Pre-downloaded Python wheels for **both x86_64 and aarch64**.
- npm cache for the offline frontend build (orchestration-center only).

The openan-portal release (an optional web entry, used by the offline installer when `FRONTEND_TYPE=portal` is configured; the default web entry is workflow-designer) is downloaded from its GitHub release, verified against a per-tag SHA256 pin and wrapped as one architecture-independent artifact. Each selected database flavor is also packed as one dual-architecture artifact. PostgreSQL is compiled from pinned official source for each architecture. MySQL uses the unchanged official minimal archive for each architecture inside an OpenAN outer transport package.

---

## Prerequisites

| Component | Minimum version / requirement | When needed |
|-----------|-------------------------------|-------------|
| OS | Linux x86_64 or aarch64 | Always; PostgreSQL dual-architecture builds require one of these as the native CI host |
| Python | 3.12+ | `--reg` or `--orc` only |
| Node.js | 20.19+ with npm | `--orc` only |
| curl, tar | Standard Linux versions | Downloads and archives |
| sha256sum, awk | Standard Linux versions | Media verification and artifact checksums |
| xz | Standard Linux version | `--db mysql` or `--db both`; verifies inner archives and creates the outer `.tar.xz` |
| GNU make, C compiler, readelf | GCC or Clang toolchain; binutils/readelf | `--db postgresql` or `--db both` |
| Native and target development files | readline, zlib, and OpenSSL headers/libraries | PostgreSQL native build and the other architecture's cross-build sysroot |
| Internet | GitHub, PyPI, npm, PostgreSQL, and MySQL access as selected | Online packaging only |

When packing `--orc`, `npm install` requires npm registry access. Database-only packaging does **not** check for Python, Node.js, npm, or create a Python venv.

PostgreSQL has no official generic Linux binary tarball. The script therefore fails closed if its compiler, target sysroot, readline/zlib/OpenSSL development files, or other build dependencies are missing. It never substitutes third-party binaries or silently emits a single-architecture package.

---

## Usage

#### 1. Clone and enter the build directory

```bash
git clone https://github.com/project-openan/openan-installation.git
cd openan-installation/binary/build
```

#### 2. Grant execute permission (if needed)

```bash
chmod +x pack.sh
```

#### 3. Run the packager

```bash
./pack.sh
# Default: the latest published registry-center and orchestration-center releases
#          + openan-portal v1.0.0
#          + PostgreSQL and MySQL (both database flavors)
```

Component selection is the union of all component flags and is order-independent. `--reg-version` and `--orc-version` each select their component and pin its source tag (ADR-024). `--db` composes independently with either service component and either version flag. The portal dist is an optional web entry for the offline installer (`FRONTEND_TYPE=portal`): it is packed whenever `--orc` is packed, and on its own with `--portal`.

| Flag | Description |
|------|-------------|
| `--reg` | Pack registry-center (default version) |
| `--orc` | Pack orchestration-center (default version) and the portal dist |
| `--portal` | Pack the openan-portal release (web entry) |
| `--portal-version <tag>` | Select portal packaging and pin the openan-portal release tag; the tag must have a SHA256 pin |
| `--db postgresql` | Pack only the dual-architecture PostgreSQL artifact unless RC/OC is also selected |
| `--db mysql` | Pack only the dual-architecture MySQL artifact unless RC/OC is also selected |
| `--db both` | Pack both database flavors |
| `--reg-version <tag>` | Select registry-center and pin its source tag |
| `--orc-version <tag>` | Select orchestration-center and pin its source tag |
| (no component flag) | Default: RC + OC + portal + both databases, equivalent to `--reg --orc --db both` |
| `-h` / `--help` | Show help and exit |

```bash
# Service-only, portal-only and database-only builds
./pack.sh --reg                         # RC only; no DB media, no portal
./pack.sh --orc                         # OC + portal; no DB media
./pack.sh --reg --orc                   # RC + OC + portal; no DB media
./pack.sh --portal                      # Portal dist only; no Python/Node prerequisite
./pack.sh --db postgresql               # PostgreSQL only; no Python/Node prerequisite
./pack.sh --db mysql                    # MySQL only; no compilation
./pack.sh --db both                     # Both DB flavors; no RC/OC/portal

# Independent composition
./pack.sh --reg --db mysql
./pack.sh --orc --db postgresql
./pack.sh --reg --orc --db both
./pack.sh --db mysql --reg-version v1.0.2
./pack.sh --reg --orc-version v1.1.0    # Default RC + pinned OC + portal; no DB media

./pack.sh --help
```

Database versions and the portal release are deliberately pinned in `pack.sh`; they are not arbitrary CLI version overrides. A version bump must update the source/variant availability review and every architecture's SHA256 pin.

---

## What the Script Does

1. Resolves the independent RC/OC/portal/DB component selection (the portal follows `--orc`).
2. Checks only the prerequisites required by that selection; missing DB build tools or media pins abort the run.
3. Downloads RC/OC source from GitHub and Python wheels for x86_64 and aarch64 when selected.
4. Runs `npm install` for orchestration-center to populate its offline cache; `node_modules` is not bundled.
5. For the portal, downloads the pinned openan-portal release, verifies its SHA256, checks the payload layout (`index.html`, `assets/`, `plugins/`) and wraps it into one top-level directory. A tag without a pin aborts the run.
6. For PostgreSQL, verifies the official source SHA256, builds and installs each architecture into a separate staging directory, and verifies the resulting ELF architecture.
7. For MySQL, verifies both official minimal archives against their SHA256 pins, tests their xz integrity, and copies them unchanged into the outer package.
8. Creates each selected artifact in `dist/`, writes its `<artifact>.sha256`, and regenerates deterministic sidecars plus `dist/SHA256SUMS` for every retained top-level delivery tarball after the selected components succeed.
9. Prints the artifact inventory and database glibc information.

A temporary packaging venv and database build directory are created under `/tmp` only when needed and removed automatically on exit.

---

## Portal Media Pin

| Item | Pinned value |
|------|--------------|
| Release | `v1.0.0` of `project-openan/openan-portal` |
| Asset | `https://github.com/project-openan/openan-portal/releases/download/v1.0.0/openan-portal-dist.tar.gz` |
| SHA256 | `b43d943f45328ba8008dcb4d60d105e9e934e5737d040a6d8634986c0e04f9f5` |
| Output | `openan-portal-dist-1.0.0.tar.gz` (one top-level directory `openan-portal-dist-1.0.0/` holding `index.html`, `assets/`, `plugins/`) |

The pin table in `pack.sh` is fail-closed: a tag without an entry aborts the run before anything is downloaded (the portal image build script only warns for such tags; that behaviour is deliberately not reproduced here). To pack a new release, review it (the static conclusion that the dist uses EventSource/SSE and no WebSocket is bound to this digest), add its SHA256 to `PORTAL_DIST_SHA256` and pass `--portal-version <tag>`.

The portal dist is architecture-independent. The offline installer uses the workflow-designer frontend by default; set `FRONTEND_TYPE=portal` in its `config.env` to deploy the portal from this dist (deployment contract L189).

## Database Media Pins

### PostgreSQL

| Item | Pinned value |
|------|--------------|
| Version | `15.20` |
| Official source | `https://ftp.postgresql.org/pub/source/v15.20/postgresql-15.20.tar.gz` |
| Source SHA256 | `9f47c08bb886abf66cdaf3ec871252793cf35083a6b0150e63776c5eb0ca005a` |
| SHA256 provenance | Adjacent official `postgresql-15.20.tar.gz.sha256`; also checked against the downloaded official bytes |
| Output | `openan-db-postgresql15-15.20-linux.tar.gz` |

The build enables readline, zlib, and OpenSSL. Optional ICU, XML/XSLT, LZ4, Zstd, PAM, BSD auth, LDAP, GSSAPI, SELinux, and systemd integrations are disabled to reduce media size and runtime dependencies.

### MySQL

| Architecture | Official inner archive | SHA256 |
|--------------|------------------------|--------|
| x86_64 | `mysql-8.4.0-linux-glibc2.17-x86_64-minimal.tar.xz` | `d466dd5cf4aea59965b9514b8eecda24cc550a765d43f8c9410868d53bf4aa93` |
| aarch64 | `mysql-8.4.0-linux-glibc2.17-aarch64-minimal.tar.xz` | `3f24752a314feec73666944423d20dc741085efb34521c47ed7a79f5e983c953` |

Both files are downloaded from `https://cdn.mysql.com/Downloads/MySQL-8.4/<official-name>`. MySQL 8.4.0 is the reviewed 8.4 pin with authenticated official **glibc2.17 minimal** archives for both architectures. The lower glibc variant is intentional for broader compatibility.

Upstream publishes MD5 values for these archives rather than SHA256. The pinned SHA256 values above were calculated from official downloads after verifying upstream's MD5 values (`9c59dfc42f6998b94b4d03ad7a1afad8` for x86_64 and `26de779a5cffc0e0741a891939a6a07f` for aarch64). They are derived checksums, not values claimed to be published by MySQL.

The output `openan-db-mysql8.4-8.4.0-linux-minimal.tar.xz` is an **OpenAN outer transport archive**, not a renamed official file. This resolves dual-architecture single-package delivery without modifying either official inner `.tar.xz`. The script verifies each inner file again after staging and places its SHA256 sidecar beside it inside the outer package, so offline extraction can independently verify the official bytes.

---

## PostgreSQL CI Build Environments

A PostgreSQL packaging run needs a native x86_64 or aarch64 Linux builder and a cross-toolchain for the other architecture. The native architecture is built first so its native `zic` can be used by the cross-build, as required by PostgreSQL's cross-compilation rules.

Default compiler selection:

| Build host | x86_64 target compiler | aarch64 target compiler |
|------------|------------------------|-------------------------|
| x86_64 | `cc` | `aarch64-linux-gnu-gcc` |
| aarch64 | `x86_64-linux-gnu-gcc` | `cc` |

Each target sysroot must provide compatible readline, zlib, and OpenSSL development headers/libraries. `configure` checks these with the target compiler and stops on missing or incompatible dependencies. Build on the oldest supported glibc sysroot to maximize runtime compatibility; the script scans packaged executables/shared objects and prints the highest referenced GLIBC symbol version as the detected runtime floor for each architecture.

Optional environment controls:

| Variable | Purpose |
|----------|---------|
| `PG_CC_X86_64`, `PG_CC_AARCH64` | Compiler executable for each target; defaults shown above |
| `PG_JOBS` | Positive parallel make job count; default `2` |
| `PG_CPPFLAGS_<ARCH>`, `PG_CFLAGS_<ARCH>`, `PG_LDFLAGS_<ARCH>` | Per-target compile/link flags |
| `PG_PKG_CONFIG_PATH_<ARCH>`, `PG_PKG_CONFIG_LIBDIR_<ARCH>`, `PG_PKG_CONFIG_SYSROOT_DIR_<ARCH>` | Per-target pkg-config/sysroot settings |

`<ARCH>` is `X86_64` or `AARCH64`. For example, on an x86_64 CI builder with an aarch64 cross-sysroot:

```bash
PG_CC_AARCH64=aarch64-linux-gnu-gcc \
PG_PKG_CONFIG_LIBDIR_AARCH64=/usr/aarch64-linux-gnu/lib/pkgconfig \
PG_JOBS=8 \
./pack.sh --db postgresql
```

Adjust the sysroot flags to the CI image; do not point a target build at host-architecture headers or libraries. No compiler command strings are evaluated, and there is no implicit container, emulator, download-of-binaries, or single-architecture fallback.

---

## Output

A full default build produces these package artifacts (RC/OC names show the latest releases at the time of writing; the database versions and the portal release are pinned in `pack.sh`):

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

Only selected components are emitted. Each package has a single top-level directory (the portal release archive itself is flat; it is wrapped for the same rule). The portal package layout is:

```
openan-portal-dist-1.0.0/
├── index.html
├── assets/
└── plugins/
```

Database package layouts are:

```
postgresql/
├── x86_64/
│   ├── .openan-glibc-baseline
│   ├── bin/
│   ├── lib/
│   └── share/
└── aarch64/
    ├── .openan-glibc-baseline
    ├── bin/
    ├── lib/
    └── share/

mysql/
├── x86_64/
│   ├── bin/, lib/, and other verified runtime files
│   ├── mysql-8.4.0-linux-glibc2.17-x86_64-minimal.tar.xz
│   └── mysql-8.4.0-linux-glibc2.17-x86_64-minimal.tar.xz.sha256
└── aarch64/
    ├── bin/, lib/, and other verified runtime files
    ├── mysql-8.4.0-linux-glibc2.17-aarch64-minimal.tar.xz
    └── mysql-8.4.0-linux-glibc2.17-aarch64-minimal.tar.xz.sha256
```

`SHA256SUMS` is regenerated after every successful composable run in C-locale basename order. It covers **all retained immediate `dist/*.tar.gz` and `dist/*.tar.xz` delivery files**, including artifacts from earlier component selections; nested build outputs, sidecars, and the aggregate itself are excluded. Every retained artifact's sidecar is refreshed from the same newly computed hash. Existing unselected artifacts are not deleted. Keep `dist/` limited to intended delivery media, and do not run concurrent pack invocations against the same output directory.

A run that is interrupted never damages a complete artifact: each archive is written under a temporary name ending in `.incomplete.XXXXXX` and renamed once it is complete. Such a file is not found by the installer and is not listed in `SHA256SUMS`; one left behind by an interrupted run can be deleted. After an interruption, `(cd dist && sha256sum -c SHA256SUMS)` still passes for every complete artifact.

---

## Offline Database Host Requirements

Offline installation performs no downloads. Before using internal DB media, provision missing prerequisites from OS installation media:

- **Both flavors:** a supported x86_64 or aarch64 Linux host, `tar`, `sha256sum`, `ldd`, and sufficient disk space.
- **MySQL:** `xz`, glibc **2.17 or newer**, and the shared libraries required by the official binaries: for 8.4.0, `libaio.so.1` and `libnuma.so.1` (`mysqld`) and `libncurses.so.5` and `libtinfo.so.5` (`mysql` client). The ncurses libraries are version 5; a host with only ncurses 6 is refused. Debian 12 provides them as `libncurses5` and `libtinfo5`, which are not installed by default.
- **PostgreSQL:** glibc at or above the per-architecture floor recorded in that architecture's `.openan-glibc-baseline` file (and printed by `pack.sh`), plus compatible readline, zlib, and OpenSSL runtime libraries. The installer rejects missing/invalid baseline metadata or an older host glibc before initialization. The PG build is dynamically linked; its package does not turn these OS libraries into static dependencies.

A checksum mismatch, missing checksum file, unsupported architecture, inadequate glibc, or missing required shared library must be treated as incomplete/unusable media, not as permission to download a substitute during offline installation.

---

## Checksum Verification

From the build directory after packaging:

```bash
(cd dist && sha256sum -c SHA256SUMS)
```

Or verify one artifact using its sidecar file:

```bash
cd dist
sha256sum -c openan-db-mysql8.4-8.4.0-linux-minimal.tar.xz.sha256
```

Transfer `SHA256SUMS` and every selected artifact's `.sha256` sidecar together with the artifacts and offline installer. Repeat verification on the offline host before extraction. The aggregate describes the complete retained `dist/` inventory: transfer every listed tarball before running an unfiltered `sha256sum -c SHA256SUMS`. For a subset transfer, verify those artifacts with their individual sidecars or deliberately create a subset manifest; do not treat missing unselected files as checksum corruption. Internal DB media always requires its own sidecar. At install time the offline installer verifies each consumed service tarball and the portal dist against its sidecar or against an entry in a `SHA256SUMS` file beside the artifact or beside `install.sh` (a subset manifest is acceptable); a mismatch names the file and refuses the installation, and a missing digest is reported as incomplete media.

---

## Next Steps

Transfer the selected tarballs and checksum files together with the [offline-install](../offline-install/QUICKSTART.md) scripts (`install.sh`, `uninstall.sh`, `configure_llm.sh`, `config.env.example`, `templates/`) to the offline machine, then run `./install.sh`. Include `openan-portal-dist-<version>.tar.gz` and set `FRONTEND_TYPE=portal` in `config.env` for the portal web entry; the default is the workflow-designer build. Every consumed artifact is verified against its `.sha256` sidecar (or its `SHA256SUMS` entry) before it is unpacked; a mismatch or a missing checksum refuses the installation. Uninstall keeps SQL data, PKI, configuration, `data/` and `log/`; `./uninstall.sh --purge` removes them after typing `purge`. See [Phase 2 of the offline deployment guide](../offline-install/QUICKSTART.md#phase-2-install-on-offline-machine) for details.
