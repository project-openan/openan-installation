#!/bin/bash

# Copyright (c) 2026 Huawei Technologies Co., Ltd.
# All Rights Reserved.
#
# SPDX-License-Identifier: Apache-2.0
#
#    Licensed under the Apache License, Version 2.0 (the "License"); you may
#    not use this file except in compliance with the License. You may obtain
#    a copy of the License at
#
#         http://www.apache.org/licenses/LICENSE-2.0
#
#    Unless required by applicable law or agreed to in writing, software
#    distributed under the License is distributed on an "AS IS" BASIS, WITHOUT
#    WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
#    License for the specific language governing permissions and limitations
#    under the License.

# =============================================================================
# pack.sh - Unified offline packager for OpenAN
#
# Merges pack_orc.sh and pack_reg.sh into a single script with
# --reg/--orc component flags and independently composable --db packaging.
#
# Run this on the ONLINE machine to build self-contained offline deployment
# packages. Each component produces an independent tarball in dist/.
#
# Usage:
#   ./pack.sh                          # Pack RC, OC, portal and both databases
#   ./pack.sh --reg                    # Pack only registry-center
#   ./pack.sh --orc                    # Pack orchestration-center and the portal
#   ./pack.sh --db postgresql          # Pack only dual-architecture PostgreSQL
#   ./pack.sh --reg --db mysql         # Pack registry-center + dual-architecture MySQL
#   ./pack.sh --reg --orc-version v1.1.0
#                                      # Pack registry-center (default) + orchestration-center v1.1.0
#                                      # (--orc-version also selects orchestration-center, ADR-024)
#   ./pack.sh --portal                 # Pack only the openan-portal release (web entry)
#
# Prerequisites on the online machine:
#   - Python 3.12+ (required for --reg/--orc)
#   - Node.js 20.19+ + npm (required for --orc)
#   - curl, tar, sha256sum
#   - xz (required to verify/extract official MySQL archives and create the outer package)
#   - GNU make, a C compiler, readelf and target readline/zlib/OpenSSL
#     development files (required when compiling PostgreSQL)
#   - Internet access (for source/media downloads, pip and npm)
# =============================================================================

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# =============================================================================
# Argument parsing: --reg | --orc | --db | --help + version flags
# Component selection is the union of all explicitly selected components.
# With no component flags, RC, OC, the portal and both databases are packed. --db defaults
# to both flavors whenever database packaging is selected.
# =============================================================================
# Track flag presence for order-independent selection
REG_GENERAL=false        # --reg given
ORC_GENERAL=false        # --orc given
REG_SPECIFIED=false      # --reg-version given
ORC_SPECIFIED=false      # --orc-version given
PORTAL_GENERAL=false     # --portal given
PORTAL_SPECIFIED=false   # --portal-version given
DB_SPECIFIED=false       # --db given
DB_SELECTION="both"
PACK_REGISTRY=true
PACK_ORCHESTRATION=true
PACK_PORTAL=true
PACK_POSTGRESQL=false
PACK_MYSQL=false
REG_VERSION_FLAG=""
ORC_VERSION_FLAG=""
PORTAL_VERSION_FLAG=""

print_usage() {
    cat << 'USAGE_EOF'
Usage: pack.sh [OPTIONS]

Component selection is the union of all selected components and is
order-independent. With no component flags, RC, OC, the portal and both
databases are packed. The portal dist is the optional web entry of
orchestration-center (used by the offline installer when
FRONTEND_TYPE=portal is configured): it is packed whenever --orc is packed.
Database flavors default to both whenever --db is used.

Options:
  --reg                Pack registry-center (default version)
  --orc                Pack orchestration-center (default version) and the portal
  --portal             Pack only the openan-portal release (web entry)
  --db <flavor>        Pack database media: postgresql, mysql or both
                       (default: both when database packaging is selected)
  --reg-version <tag>  registry-center source tag (default: latest published
                       release; also selects registry-center)
  --orc-version <tag>  orchestration-center source tag (default: latest
                       published release; also selects orchestration-center)
  --portal-version <tag>
                        openan-portal release tag (default: v1.0.0); also
                        selects portal packaging. The tag must have a SHA256
                        pin in this script
  -h, --help           Show this help message and exit

Version overrides (precedence: flag > built-in default):
  Tags accept "v1.1.0" or "1.1.0"; the tarball name strips the leading "v".
  Database versions and their SHA256 values are pinned in this script.

Examples:
  ./pack.sh                              # Pack RC, OC, portal, PostgreSQL and MySQL
  ./pack.sh --reg                        # Pack only registry-center
  ./pack.sh --orc                        # Pack orchestration-center + portal (no database media)
  ./pack.sh --portal                     # Pack only the portal dist
  ./pack.sh --db postgresql              # Pack only dual-arch PostgreSQL
  ./pack.sh --db mysql                   # Pack only dual-arch MySQL
  ./pack.sh --reg --db mysql             # Pack registry-center + MySQL
  ./pack.sh --reg --orc                  # Pack RC + OC + portal (no database media)
  ./pack.sh --reg --orc-version v1.1.0   # registry-center (default) + orchestration-center v1.1.0
  ./pack.sh --orc-version v1.1.0         # Pack orchestration-center v1.1.0 + portal
USAGE_EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --reg)
            REG_GENERAL=true
            shift
            ;;
        --orc)
            ORC_GENERAL=true
            shift
            ;;
        --reg-version)
            if [ $# -lt 2 ]; then
                echo -e "${RED}Error: --reg-version requires a source tag.${NC}"
                exit 1
            fi
            REG_VERSION_FLAG="$2"
            REG_SPECIFIED=true
            shift 2
            ;;
        --orc-version)
            if [ $# -lt 2 ]; then
                echo -e "${RED}Error: --orc-version requires a source tag.${NC}"
                exit 1
            fi
            ORC_VERSION_FLAG="$2"
            ORC_SPECIFIED=true
            shift 2
            ;;
        --portal)
            PORTAL_GENERAL=true
            shift
            ;;
        --portal-version)
            if [ $# -lt 2 ]; then
                echo -e "${RED}Error: --portal-version requires a release tag.${NC}"
                exit 1
            fi
            PORTAL_VERSION_FLAG="$2"
            PORTAL_SPECIFIED=true
            shift 2
            ;;
        --db)
            if [ $# -lt 2 ]; then
                echo -e "${RED}Error: --db requires postgresql, mysql or both.${NC}"
                exit 1
            fi
            case "$2" in
                postgresql|mysql|both)
                    DB_SELECTION="$2"
                    DB_SPECIFIED=true
                    ;;
                *)
                    echo -e "${RED}Error: Invalid --db flavor: $2 (expected postgresql, mysql or both).${NC}"
                    exit 1
                    ;;
            esac
            shift 2
            ;;
        -h|--help)
            print_usage
            exit 0
            ;;
        *)
            echo -e "${RED}Error: Unknown option: $1${NC}"
            print_usage
            exit 1
            ;;
    esac
done

# Component selection: union of general and specific flags (ADR-024).
# A specific flag (--reg-version/--orc-version) selects its component just
# like the general flag does. --db is independent of those flags, so callers
# can build database-only media or combine either flavor with any RC/OC set.
if [ "${REG_GENERAL}" = "true" ] || [ "${REG_SPECIFIED}" = "true" ]; then
    PACK_REGISTRY=true
else
    PACK_REGISTRY=false
fi
if [ "${ORC_GENERAL}" = "true" ] || [ "${ORC_SPECIFIED}" = "true" ]; then
    PACK_ORCHESTRATION=true
else
    PACK_ORCHESTRATION=false
fi

if [ "${DB_SPECIFIED}" = "true" ]; then
    case "${DB_SELECTION}" in
        postgresql)
            PACK_POSTGRESQL=true
            PACK_MYSQL=false
            ;;
        mysql)
            PACK_POSTGRESQL=false
            PACK_MYSQL=true
            ;;
        both)
            PACK_POSTGRESQL=true
            PACK_MYSQL=true
            ;;
    esac
fi

# No component flag at all -> pack RC, OC, portal and both database flavors.
if [ "${REG_GENERAL}" = "false" ] && [ "${ORC_GENERAL}" = "false" ] \
   && [ "${REG_SPECIFIED}" = "false" ] && [ "${ORC_SPECIFIED}" = "false" ] \
   && [ "${PORTAL_GENERAL}" = "false" ] && [ "${PORTAL_SPECIFIED}" = "false" ] \
    && [ "${DB_SPECIFIED}" = "false" ]; then
    PACK_REGISTRY=true
    PACK_ORCHESTRATION=true
    PACK_POSTGRESQL=true
    PACK_MYSQL=true
fi
# The portal dist is the optional web entry of orchestration-center
# (FRONTEND_TYPE=portal in the offline installer, whose default is
# workflow-designer): it is packed whenever orchestration-center is packed,
# and on its own with --portal.
if [ "${PORTAL_GENERAL}" = "true" ] || [ "${PORTAL_SPECIFIED}" = "true" ] || [ "${PACK_ORCHESTRATION}" = "true" ]; then
    PACK_PORTAL=true
else
    PACK_PORTAL=false
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# =============================================================================
# Constants & version/source resolution
# =============================================================================
OUTPUT_DIR="${SCRIPT_DIR}/dist"
PYTHON_VERSION="3.12"

# Built-in defaults, overridable via flags (precedence: flag > default)
DEFAULT_REGISTRY_VERSION="latest"
DEFAULT_ORCHESTRATION_VERSION="latest"
REGISTRY_SOURCE_BASE="https://github.com/project-openan/registry-center/archive/refs/tags"
ORCHESTRATION_SOURCE_BASE="https://github.com/project-openan/orchestration-center/archive/refs/tags"

# Accept "v1.1.0" or "1.1.0" (plain numbers get the "v" prefix); pass custom tags through
normalize_tag() {
    case "$1" in
        v*) echo "$1" ;;
        [0-9]*) echo "v$1" ;;
        *) echo "$1" ;;
    esac
}

# Resolve "latest" to the newest published release tag (issue #60).
# Falls back to v1.0.0 with a warning when the GitHub API is unreachable.
resolve_latest_tag() {  # $1 = repo name (registry-center / orchestration-center)
    local api_url="https://api.github.com/repos/project-openan/$1/releases/latest"
    local tag
    tag="$(curl -fsSL "$api_url" 2>/dev/null | grep -oP '"tag_name":\s*"\K[^"]+' || true)"
    if [ -z "$tag" ]; then
        echo "  [WARN] Could not resolve the latest $1 release (GitHub API unreachable); falling back to v1.0.0" >&2
        echo "v1.0.0"
    else
        echo "$tag"
    fi
}

# --- registry-center: tag ---
REGISTRY_VERSION_SOURCE="default"
if [ -n "${REG_VERSION_FLAG}" ]; then REGISTRY_VERSION_SOURCE="flag"; fi
REGISTRY_VERSION="$(normalize_tag "${REG_VERSION_FLAG:-${DEFAULT_REGISTRY_VERSION}}")"
if [ "$REGISTRY_VERSION" = "latest" ]; then
    REGISTRY_VERSION="$(resolve_latest_tag registry-center)"
    REGISTRY_VERSION_SOURCE="default-latest"
fi
# Package (tarball) version is derived from the tag, with the leading "v" stripped
REGISTRY_PKG_VERSION="${REGISTRY_VERSION#v}"
# Source URL is always derived from the built-in GitHub base + tag
# (official GitHub source only, no override)
REGISTRY_SOURCE_URL="${REGISTRY_SOURCE_BASE}/${REGISTRY_VERSION}.tar.gz"

# --- orchestration-center: tag ---
ORCHESTRATION_VERSION_SOURCE="default"
if [ -n "${ORC_VERSION_FLAG}" ]; then ORCHESTRATION_VERSION_SOURCE="flag"; fi
ORCHESTRATION_VERSION="$(normalize_tag "${ORC_VERSION_FLAG:-${DEFAULT_ORCHESTRATION_VERSION}}")"
if [ "$ORCHESTRATION_VERSION" = "latest" ]; then
    ORCHESTRATION_VERSION="$(resolve_latest_tag orchestration-center)"
    ORCHESTRATION_VERSION_SOURCE="default-latest"
fi
ORCHESTRATION_PKG_VERSION="${ORCHESTRATION_VERSION#v}"
ORCHESTRATION_SOURCE_URL="${ORCHESTRATION_SOURCE_BASE}/${ORCHESTRATION_VERSION}.tar.gz"

# --- openan-portal: the optional web entry of the offline installer ---
# Pinned sha256 of the release asset, per tag
# (containerized/build/portal/build-portal-image.sh:66-70). Unlike that script
# (161-163, warn and skip for unknown tags) a tag without an entry aborts in
# download_verified: fail-closed (review fix 10).
DEFAULT_PORTAL_VERSION="v1.0.0"
PORTAL_SOURCE_BASE="https://github.com/project-openan/openan-portal/releases/download"
declare -A PORTAL_DIST_SHA256=(
    [v1.0.0]="b43d943f45328ba8008dcb4d60d105e9e934e5737d040a6d8634986c0e04f9f5"
)
PORTAL_VERSION_SOURCE="default"
if [ -n "${PORTAL_VERSION_FLAG}" ]; then PORTAL_VERSION_SOURCE="flag"; fi
PORTAL_VERSION="$(normalize_tag "${PORTAL_VERSION_FLAG:-${DEFAULT_PORTAL_VERSION}}")"
PORTAL_PKG_VERSION="${PORTAL_VERSION#v}"
PORTAL_SOURCE_URL="${PORTAL_SOURCE_BASE}/${PORTAL_VERSION}/openan-portal-dist.tar.gz"
PORTAL_DIST_SHA="${PORTAL_DIST_SHA256[$PORTAL_VERSION]:-}"

# Database pins. Every version must have an authoritative source archive and a
# fail-closed SHA256 entry for every supported architecture.
PG_VERSION="15.20"
PG_MAJOR_VERSION="${PG_VERSION%%.*}"
PG_SOURCE_URL="https://ftp.postgresql.org/pub/source/v${PG_VERSION}/postgresql-${PG_VERSION}.tar.gz"
declare -A PG_SOURCE_SHA256=(
    [15.20]="9f47c08bb886abf66cdaf3ec871252793cf35083a6b0150e63776c5eb0ca005a"
)

# MySQL 8.4.0 provides official minimal glibc2.17 archives for both x86_64
# and aarch64. The lower glibc variant maximizes target compatibility.
MYSQL_VERSION="8.4.0"
MYSQL_GLIBC_BASELINE="2.17"
MYSQL_SOURCE_BASE="https://cdn.mysql.com/Downloads/MySQL-8.4"
# MySQL upstream publishes MD5 rather than SHA256 for these files. These SHA256
# pins were calculated from the official CDN bytes; their MD5 values match the
# official CDN ETags:
#   x86_64:  9c59dfc42f6998b94b4d03ad7a1afad8
#   aarch64: 26de779a5cffc0e0741a891939a6a07f
# The inner official .tar.xz files are never recompressed or otherwise changed.
declare -A MYSQL_DIST_SHA256=(
    [8.4.0:x86_64]="d466dd5cf4aea59965b9514b8eecda24cc550a765d43f8c9410868d53bf4aa93"
    [8.4.0:aarch64]="3f24752a314feec73666944423d20dc741085efb34521c47ed7a79f5e983c953"
)

DB_ARCHES=(x86_64 aarch64)
PG_BUILD_ORDER=()
PG_NATIVE_ARCH=""
PG_JOBS="${PG_JOBS:-2}"
declare -A PG_CC_BY_ARCH=()
declare -A PG_TRIPLET_BY_ARCH=()
declare -A PG_GLIBC_BY_ARCH=()
CHECKSUM_TEMP_FILES=()
ARCHIVE_TEMP_FILES=()

# Platform tags for each architecture (newer packages like cryptography require manylinux_2_28+)
PIP_PLATFORMS_X86_64=(
    "manylinux_2_34_x86_64"
    "manylinux_2_28_x86_64"
    "manylinux_2_17_x86_64"
    "manylinux2014_x86_64"
)
PIP_PLATFORMS_AARCH64=(
    "manylinux_2_34_aarch64"
    "manylinux_2_28_aarch64"
    "manylinux_2_17_aarch64"
    "manylinux2014_aarch64"
)

# =============================================================================
# Common integrity helpers
# =============================================================================
fail() {
    echo -e "${RED}Error: $*${NC}" >&2
    exit 1
}

require_command() {
    local command_name="$1"
    local purpose="$2"
    if ! command -v "$command_name" &>/dev/null; then
        fail "${command_name} not found. Required ${purpose}."
    fi
}

verify_sha256() {
    local file="$1"
    local expected="$2"
    local description="$3"
    local actual

    [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || \
        fail "Missing or invalid SHA256 pin for ${description}; refusing unverified media."
    [ -f "$file" ] || fail "Missing downloaded media: ${file}"
    actual="$(sha256sum "$file" | awk '{print $1}')"
    if [ "$actual" != "$expected" ]; then
        rm -f "$file"
        fail "SHA256 mismatch for ${description}. Expected ${expected}, got ${actual}."
    fi
    echo -e "  ${GREEN}✓${NC} SHA256 verified: ${description}"
}

# fetch <curl arguments> — a download with retries, as in the installers: a
# transfer that is cut once on an unstable link succeeds on the next attempt.
CURL_RETRY_FLAGS="--retry 3 --retry-delay 2 --retry-max-time 60 --connect-timeout 30"
if curl --help all 2>/dev/null | grep -q -- '--retry-all-errors'; then
    CURL_RETRY_FLAGS="${CURL_RETRY_FLAGS} --retry-all-errors"
fi
fetch() {
    curl -fsSL ${CURL_RETRY_FLAGS} "$@"
}

download_verified() {
    local url="$1"
    local destination="$2"
    local expected="$3"
    local description="$4"

    # Check the pin before accessing the network so a table miss is fail-closed.
    [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || \
        fail "No SHA256 pin for ${description}; refusing to download unverified media."
    echo -e "  ${YELLOW}Downloading ${description}...${NC}"
    if ! curl -fSL --retry 3 --connect-timeout 30 "$url" -o "$destination"; then
        rm -f "$destination"
        fail "Failed to download ${description} from ${url}"
    fi
    verify_sha256 "$destination" "$expected" "$description"
}

record_artifact() {
    local artifact="$1"
    local artifact_name="${artifact##*/}"

    [ -s "$artifact" ] || fail "Refusing to checksum missing or empty artifact: ${artifact}"
    (
        cd "$OUTPUT_DIR"
        sha256sum "$artifact_name"
    ) > "${artifact}.sha256.incomplete" || { rm -f "${artifact}.sha256.incomplete"; fail "Unable to checksum artifact: ${artifact}"; }
    mv -f "${artifact}.sha256.incomplete" "${artifact}.sha256"
}

# create_archive <artifact> <tar arguments...> — write a delivery archive
# under a temporary name and move it into place only after tar has succeeded.
# tar writing straight to the final path replaced the complete artifact of an
# earlier run with a truncated file whenever a run was interrupted while the
# archive was written; the old sidecar and SHA256SUMS entry then described a
# file that no longer existed. The temporary name ends in neither .tar.gz nor
# .tar.xz, so it is neither found by the installer nor listed in SHA256SUMS.
create_archive() {
    local artifact="$1" archive_tmp
    shift
    archive_tmp="$(mktemp "${artifact}.incomplete.XXXXXX")" || return 1
    ARCHIVE_TEMP_FILES+=("${archive_tmp}")
    tar "$@" -f "$archive_tmp" || return 1
    chmod "$(umask -S)" "$archive_tmp"
    mv -f "$archive_tmp" "$artifact"
}

# =============================================================================
# Helper function: download wheels for a specific architecture
# Args: arch_name, requirements_file, wheels_dir, platform_tags...
# Uses global: VENV_PACKAGING_DIR, PYTHON_VERSION
# =============================================================================
download_wheels_for_arch() {
    local arch_name="$1"
    local requirements_file="$2"
    local wheels_dir="$3"
    shift 3
    local platforms=("$@")
    local flags=()
    for p in "${platforms[@]}"; do
        flags+=("--platform" "$p")
    done

    echo -e "  ${YELLOW}Downloading binary wheels for ${arch_name}...${NC}"
    "${VENV_PACKAGING_DIR}/bin/pip" install --upgrade pip wheel >/dev/null 2>&1
    # NOTE: no '|| true' here — a failed download must abort the pack run so
    # the error surfaces at pack time, not at install time (see ADR-018).
    "${VENV_PACKAGING_DIR}/bin/pip" download \
        -r "$requirements_file" \
        "${flags[@]}" \
        --python-version "$PYTHON_VERSION" \
        --only-binary=:all: \
        --dest "$wheels_dir" \
        2>&1 | sed 's/^/  /'
}

# =============================================================================
# Pack registry-center
# =============================================================================
pack_registry() {
    local pkg_name="registry-center-${REGISTRY_PKG_VERSION}-linux"
    local build_dir="${OUTPUT_DIR}/build/${pkg_name}"
    local wheels_dir="${build_dir}/vendor/wheels"

    echo -e "${BLUE}--- Packing registry-center ---${NC}"
    echo ""

    # Clean previous build
    echo -e "${YELLOW}Cleaning previous build...${NC}"
    rm -rf "$build_dir"
    mkdir -p "$build_dir"
    echo -e "  ${GREEN}✓${NC} Build directory ready: $build_dir"
    echo ""

    # Download project source
    echo -e "${YELLOW}Downloading project source ${REGISTRY_VERSION}...${NC}"
    local tmp_tar
    tmp_tar=$(mktemp /tmp/registry-center-source-XXXXXX.tar.gz)
    if ! fetch "${REGISTRY_SOURCE_URL}" -o "${tmp_tar}"; then
        echo -e "${RED}Error: Failed to download registry-center source ${REGISTRY_VERSION} from:${NC}"
        echo -e "${RED}  ${REGISTRY_SOURCE_URL}${NC}"
        rm -f "${tmp_tar}"
        exit 1
    fi
    tar -xzf "${tmp_tar}" -C "${build_dir}" --strip-components=1
    rm -f "${tmp_tar}"
    echo -e "  ${GREEN}✓${NC} Source downloaded and extracted"
    echo ""

    # Clean unnecessary files
    find "$build_dir" -type d -name "__pycache__" -exec rm -rf {} + 2>/dev/null || true
    find "$build_dir" -type f -name "*.pyc" -delete 2>/dev/null || true
    rm -rf "${build_dir}/bin/package_offline.sh" 2>/dev/null || true

    # Create empty runtime directories
    mkdir -p "${build_dir}/log" "${build_dir}/run" "${build_dir}/data"

    # Download wheel packages for both architectures
    echo -e "${YELLOW}Downloading wheel packages for x86_64 and aarch64...${NC}"
    mkdir -p "$wheels_dir"

    download_wheels_for_arch "x86_64" "${build_dir}/requirements.txt" "$wheels_dir" "${PIP_PLATFORMS_X86_64[@]}"
    download_wheels_for_arch "aarch64" "${build_dir}/requirements.txt" "$wheels_dir" "${PIP_PLATFORMS_AARCH64[@]}"

    # Verify wheels were downloaded
    local wheel_count x86_count aarch64_count
    wheel_count=$(find "$wheels_dir" -name "*.whl" | wc -l)
    x86_count=$(find "$wheels_dir" -name "*.whl" | grep -i "x86_64" | wc -l)
    aarch64_count=$(find "$wheels_dir" -name "*.whl" | grep -i "aarch64" | wc -l)
    if [ "$wheel_count" -eq 0 ]; then
        echo -e "${RED}Error: No wheel packages downloaded. Check network and platform settings.${NC}"
        exit 1
    fi
    echo -e "  ${GREEN}✓${NC} Downloaded ${wheel_count} wheel packages (x86_64: ${x86_count}, aarch64: ${aarch64_count})"
    echo ""

    # Generate README_OFFLINE.txt
    echo -e "${YELLOW}Generating README_OFFLINE.txt...${NC}"
    cat > "${build_dir}/README_OFFLINE.txt" <<EOF
==========================================================
 Registry Center v${REGISTRY_PKG_VERSION} - Offline Deployment Package
 Target: linux/x86_64, aarch64 | Python ${PYTHON_VERSION}
==========================================================

This package contains wheels for both x86_64 and aarch64 architectures.
The setup script will auto-detect the current machine architecture and
install the appropriate wheels.

Prerequisites:
  - Linux x86_64 or aarch64
  - Python ${PYTHON_VERSION} (pre-installed)
  - No internet connection required

Quick Start:
  Copy this tarball and install.sh into the SAME directory, then run:
  ./install.sh --reg

  It handles everything: extraction, venv creation, dependency
  installation, certificate generation, auto-configuration, and
  service start.

Configuration (can be re-run anytime):
  ./configure_llm.sh --reg

  Or manually edit (then restart the service; nothing is hot-reloaded):
  - etc/conf/server.conf       (IP, port, TLS, signing)
  - etc/conf/persistence.conf  (storage mode: file/postgresql)
  - etc/config/models.yaml + LLM_CHAT_API_KEY in etc/conf/openan-runtime.env

Directory Layout:
  agent_registry/       Application source code
  common/               Shared modules and config templates
  etc/conf/             Configuration files
  etc/systemd/          Systemd service templates
  bin/                  Operational scripts
  vendor/wheels/        Pre-downloaded Python wheel packages (x86_64 + aarch64)
  venv/                 Virtual environment (created by install.sh)
  log/                  Runtime logs
  run/                  Runtime PID/socket files
  data/                 File-based storage data

Offline media (transfer the selected set with install.sh, uninstall.sh and
configure_llm.sh into one directory; verify before installing with
"(cd dist && sha256sum -c SHA256SUMS)"):
  registry-center-<version>-linux.tar.gz        this package
  orchestration-center-<version>-linux.tar.gz   orchestration-center
  openan-portal-dist-<version>.tar.gz           portal web entry (only consumed with
                                               FRONTEND_TYPE=portal in the offline
                                               config.env)
  openan-db-postgresql15-<version>-linux.tar.gz bundled PostgreSQL 15
  openan-db-mysql8.4-<version>-linux-minimal.tar.xz
                                               bundled MySQL 8.4
  <artifact>.sha256, SHA256SUMS                 checksums; the installer refuses
                                               media without them
Host baseline of the database media: MySQL requires glibc >= ${MYSQL_GLIBC_BASELINE}
(official minimal archives); PostgreSQL requires the per-architecture glibc
floor recorded in .openan-glibc-baseline inside its package (pack.sh prints
it). The installer refuses media below the host's glibc and never downloads a
substitute.

Configuration and lifecycle: install.sh reads the literal config.env beside
it (see config.env.example; the file is never sourced). Re-running install.sh
reuses the existing configuration, PKI and data. ./uninstall.sh removes the
application and keeps SQL data, PKI, configuration, data/ and log/;
./uninstall.sh --purge removes them as well after typing "purge".
EOF
    echo -e "  ${GREEN}✓${NC} README generated"
    echo ""

    # Create tarball
    echo -e "${YELLOW}Creating archive...${NC}"
    mkdir -p "$OUTPUT_DIR"
    create_archive "${OUTPUT_DIR}/${pkg_name}.tar.gz" -cz -C "${OUTPUT_DIR}/build" "$pkg_name"
    record_artifact "${OUTPUT_DIR}/${pkg_name}.tar.gz"

    # Cleanup build directory
    rm -rf "$build_dir"

    local archive_size
    archive_size=$(du -h "${OUTPUT_DIR}/${pkg_name}.tar.gz" | cut -f1)
    echo -e "  ${GREEN}✓${NC} Tarball created: ${OUTPUT_DIR}/${pkg_name}.tar.gz (${archive_size})"
    echo ""
}

# =============================================================================
# Pack orchestration-center
# =============================================================================
pack_orchestration() {
    local pkg_name="orchestration-center-${ORCHESTRATION_PKG_VERSION}-linux"
    local build_dir="${OUTPUT_DIR}/build/${pkg_name}"
    local wheels_dir="${build_dir}/vendor/wheels"

    echo -e "${BLUE}--- Packing orchestration-center ---${NC}"
    echo ""

    # Clean previous build
    echo -e "${YELLOW}Cleaning previous build...${NC}"
    rm -rf "$build_dir"
    mkdir -p "$build_dir"
    echo -e "  ${GREEN}✓${NC} Build directory ready: $build_dir"
    echo ""

    # Download project source
    echo -e "${YELLOW}Downloading project source ${ORCHESTRATION_VERSION}...${NC}"
    local tmp_tar
    tmp_tar=$(mktemp /tmp/orchestration-center-source-XXXXXX.tar.gz)
    if ! fetch "${ORCHESTRATION_SOURCE_URL}" -o "${tmp_tar}"; then
        echo -e "${RED}Error: Failed to download orchestration-center source ${ORCHESTRATION_VERSION} from:${NC}"
        echo -e "${RED}  ${ORCHESTRATION_SOURCE_URL}${NC}"
        rm -f "${tmp_tar}"
        exit 1
    fi

    # Extract to a temp source dir, then rsync to build dir with excludes
    local tmp_source
    tmp_source=$(mktemp -d /tmp/orchestration-center-src-XXXXXX)
    tar -xzf "${tmp_tar}" -C "${tmp_source}" --strip-components=1
    rm -f "${tmp_tar}"

    if command -v rsync &>/dev/null; then
        rsync -a \
            --exclude='.git' \
            --exclude='__pycache__' \
            --exclude='*.pyc' \
            --exclude='.venv' \
            --exclude='venv' \
            --exclude='node_modules' \
            --exclude='.pytest_cache' \
            --exclude='.ruff_cache' \
            --exclude='.mypy_cache' \
            --exclude='/log/' \
            --exclude='/run/' \
            --exclude='*.log' \
            "$tmp_source/" "$build_dir/"
    else
        # Fallback: cp + manual cleanup
        cp -r "$tmp_source"/* "$build_dir/"
        cp -r "$tmp_source"/.??* "$build_dir/" 2>/dev/null || true
        rm -rf "$build_dir/.git"
        find "$build_dir" -type d -name '__pycache__' -exec rm -rf {} + 2>/dev/null || true
        find "$build_dir" -name '*.pyc' -delete 2>/dev/null || true
        rm -rf "$build_dir/.venv" "$build_dir/venv" "$build_dir/workflow-designer/node_modules"
        rm -rf "$build_dir/.pytest_cache" "$build_dir/.ruff_cache" "$build_dir/.mypy_cache"
    fi
    rm -rf "$tmp_source"
    echo -e "  ${GREEN}✓${NC} Source downloaded and copied"
    echo ""

    # Download Python wheels for both architectures
    echo -e "${YELLOW}Downloading Python wheels (x86_64 + aarch64)...${NC}"
    mkdir -p "$wheels_dir"

    download_wheels_for_arch "x86_64" "${build_dir}/requirements.txt" "$wheels_dir" "${PIP_PLATFORMS_X86_64[@]}"
    download_wheels_for_arch "aarch64" "${build_dir}/requirements.txt" "$wheels_dir" "${PIP_PLATFORMS_AARCH64[@]}"

    # Verify wheels were downloaded
    local wheel_count x86_count aarch64_count
    wheel_count=$(find "$wheels_dir" -name "*.whl" | wc -l)
    x86_count=$(find "$wheels_dir" -name "*.whl" | grep -i "x86_64" | wc -l)
    aarch64_count=$(find "$wheels_dir" -name "*.whl" | grep -i "aarch64" | wc -l)
    if [ "$wheel_count" -eq 0 ]; then
        echo -e "${RED}Error: No wheel packages downloaded. Check network and requirements.txt.${NC}"
        exit 1
    fi
    echo -e "  ${GREEN}✓${NC} Wheels downloaded: ${wheel_count} total (x86_64: ${x86_count}, aarch64: ${aarch64_count})"
    echo ""

    # Prepare npm cache for offline frontend build
    echo -e "${YELLOW}Preparing npm cache for offline frontend build...${NC}"
    local frontend_dir="${build_dir}/workflow-designer"
    cd "$frontend_dir"

    echo -e "  ${YELLOW}Running npm install to fill cache (this may take a while)...${NC}"
    echo -e "  ${YELLOW}(node_modules will NOT be bundled — built on the target machine)${NC}"
    npm install --force
    echo -e "  ${GREEN}✓${NC} npm install completed (cache populated)"

    # Copy npm cache for offline use
    local npm_cache_dir="${build_dir}/vendor/npm-cache"
    mkdir -p "$npm_cache_dir"
    npm cache verify 2>/dev/null || true
    local npm_global_cache
    npm_global_cache=$(npm config get cache 2>/dev/null || echo "")
    if [ -n "$npm_global_cache" ] && [ -d "$npm_global_cache" ]; then
        cp -r "$npm_global_cache"/* "$npm_cache_dir/" 2>/dev/null || true
        echo -e "  ${GREEN}✓${NC} npm cache copied to vendor/npm-cache/"
    else
        echo -e "  ${YELLOW}⚠ npm cache not found, frontend offline build may fail${NC}"
    fi

    # Clean up node_modules — not bundled (target machine will rebuild from cache)
    rm -rf "$frontend_dir/node_modules"
    cd "$SCRIPT_DIR"
    echo ""

    # Ensure bin scripts are executable
    echo -e "${YELLOW}Ensuring scripts are executable...${NC}"
    chmod +x "${build_dir}/bin/"*.sh 2>/dev/null || true
    echo -e "  ${GREEN}✓${NC} Scripts are executable"
    echo ""

    # Create bundle manifest
    echo -e "${YELLOW}Creating manifest...${NC}"
    local manifest="${build_dir}/OFFLINE_BUNDLE_MANIFEST.txt"
    cat > "$manifest" << EOF
============================================================
  Orchestration Center - Offline Deployment Bundle
============================================================

Bundle created:    $(date -u '+%Y-%m-%d %H:%M:%S UTC')
Created on host:   $(hostname)
Python version:    $("$PYTHON_BIN" --version)
Node.js version:   $(node --version)
npm version:       $(npm --version)
Target archs:      x86_64, aarch64

Contents:
  - Project source code (Python + React)
  - vendor/wheels/       — Pre-downloaded Python wheels (x86_64 + aarch64)
  - vendor/npm-cache/    — npm cache for offline frontend build
  - etc/conf/            — Configuration files (EDIT THESE on target machine)
  - etc/config/          — models.yaml (LLM definitions; secrets stay in the
                           private runtime env written by configure_llm.sh)

Note: venv and node_modules are NOT pre-built. They will be created on the
target machine from the bundled wheels and npm cache. This ensures architecture
compatibility (the target machine may have a different CPU architecture).

Offline media (transfer the selected set with install.sh, uninstall.sh and
configure_llm.sh into one directory; verify before installing with
"(cd dist && sha256sum -c SHA256SUMS)"):
  orchestration-center-<version>-linux.tar.gz   this package
  registry-center-<version>-linux.tar.gz        registry-center
  openan-portal-dist-<version>.tar.gz           portal web entry (only consumed with
                                               FRONTEND_TYPE=portal in the offline
                                               config.env)
  openan-db-postgresql15-<version>-linux.tar.gz bundled PostgreSQL 15
  openan-db-mysql8.4-<version>-linux-minimal.tar.xz
                                               bundled MySQL 8.4
  <artifact>.sha256, SHA256SUMS                 checksums; the installer refuses
                                               media without them
Host baseline of the database media: MySQL requires glibc >= ${MYSQL_GLIBC_BASELINE}
(official minimal archives); PostgreSQL requires the per-architecture glibc
floor recorded in .openan-glibc-baseline inside its package (pack.sh prints
it). The installer refuses media below the host's glibc and never downloads a
substitute.

Configuration and lifecycle: install.sh reads the literal config.env beside
it (see config.env.example; the file is never sourced). Re-running install.sh
reuses the existing configuration, PKI and data. ./uninstall.sh removes the
application and keeps SQL data, PKI, configuration, data/ and log/;
./uninstall.sh --purge removes them as well after typing "purge".

To install on the offline machine:
  Copy this tarball and install.sh into the SAME directory, then run
  ./install.sh --orc — it handles everything: extraction, venv creation,
  dependency installation, frontend deployment, nginx configuration, and
  service start.

EOF
    echo -e "  ${GREEN}✓${NC} Manifest created"
    echo ""

    # Create the tarball
    echo -e "${YELLOW}Creating tarball...${NC}"
    mkdir -p "$OUTPUT_DIR"
    create_archive "${OUTPUT_DIR}/${pkg_name}.tar.gz" -cz -C "${OUTPUT_DIR}/build" "$pkg_name"
    record_artifact "${OUTPUT_DIR}/${pkg_name}.tar.gz"

    # Cleanup build directory
    rm -rf "$build_dir"

    local archive_size
    archive_size=$(du -h "${OUTPUT_DIR}/${pkg_name}.tar.gz" | cut -f1)
    echo -e "  ${GREEN}✓${NC} Tarball created: ${OUTPUT_DIR}/${pkg_name}.tar.gz (${archive_size})"
    echo ""
}

# =============================================================================
# Pack the openan-portal release (optional web entry of the offline installer)
# The GitHub release archive carries index.html, assets/ and plugins/ at its
# root (containerized/build/portal/build-portal-image.sh:175-180). It is
# wrapped into one top-level directory so that the offline installer's
# single-top-level-directory rule (ADR-019) applies to it as to every other
# artifact. The wrapper is the independent artifact
# dist/openan-portal-dist-<version>.tar.gz with its own .sha256 sidecar.
# The release is verified against the per-tag pin before it is unpacked; a
# tag without a pin aborts in download_verified instead of skipping the check.
# =============================================================================
pack_portal() {
    local pkg_name="openan-portal-dist-${PORTAL_PKG_VERSION}"
    local build_dir="${OUTPUT_DIR}/build/${pkg_name}"
    local release_tar="${OUTPUT_DIR}/build/${pkg_name}.release.tar.gz"
    local artifact="${OUTPUT_DIR}/${pkg_name}.tar.gz"

    echo -e "${BLUE}--- Packing openan-portal ${PORTAL_VERSION} release ---${NC}"
    rm -rf "$build_dir"
    mkdir -p "$build_dir"
    download_verified "$PORTAL_SOURCE_URL" "$release_tar" "$PORTAL_DIST_SHA" \
        "openan-portal ${PORTAL_VERSION} dist"
    tar -xzf "$release_tar" -C "$build_dir"
    rm -f "$release_tar"
    [ -f "$build_dir/index.html" ] || fail "openan-portal ${PORTAL_VERSION} release has no index.html."
    [ -d "$build_dir/plugins" ] || fail "openan-portal ${PORTAL_VERSION} release has no plugins/."
    [ -d "$build_dir/assets" ] || fail "openan-portal ${PORTAL_VERSION} release has no assets/."
    create_archive "$artifact" -cz -C "${OUTPUT_DIR}/build" "$pkg_name"
    record_artifact "$artifact"
    rm -rf "$build_dir"

    local archive_size
    archive_size=$(du -h "$artifact" | cut -f1)
    echo -e "  ${GREEN}✓${NC} Tarball created: ${artifact} (${archive_size})"
    echo ""
}

# =============================================================================
# PostgreSQL source-build helpers
# CI must provide a native toolchain plus a cross-toolchain and target sysroot
# for the other architecture. There is deliberately no binary-download or
# silently-degraded single-architecture fallback.
# =============================================================================
prepare_postgresql_build() {
    require_command make "to compile PostgreSQL"
    require_command readelf "to verify PostgreSQL target architectures and glibc symbols"

    if ! make --version 2>/dev/null | grep -q 'GNU Make'; then
        fail "GNU make is required to compile PostgreSQL."
    fi
    [[ "$PG_JOBS" =~ ^[1-9][0-9]*$ ]] || fail "PG_JOBS must be a positive integer."

    case "$(uname -m)" in
        x86_64|amd64)
            PG_NATIVE_ARCH="x86_64"
            PG_BUILD_ORDER=(x86_64 aarch64)
            ;;
        aarch64|arm64)
            PG_NATIVE_ARCH="aarch64"
            PG_BUILD_ORDER=(aarch64 x86_64)
            ;;
        *)
            fail "PostgreSQL dual-architecture builds require an x86_64 or aarch64 CI host."
            ;;
    esac

    local arch suffix variable_name compiler default_compiler triplet
    for arch in "${PG_BUILD_ORDER[@]}"; do
        suffix="${arch^^}"
        variable_name="PG_CC_${suffix}"
        compiler="${!variable_name-}"
        if [ -z "$compiler" ]; then
            if [ "$arch" = "$PG_NATIVE_ARCH" ]; then
                default_compiler="cc"
            elif [ "$arch" = "aarch64" ]; then
                default_compiler="aarch64-linux-gnu-gcc"
            else
                default_compiler="x86_64-linux-gnu-gcc"
            fi
            compiler="$default_compiler"
        fi
        require_command "$compiler" "to compile PostgreSQL for ${arch}; install the CI toolchain or set ${variable_name}"

        if ! triplet="$("$compiler" -dumpmachine 2>/dev/null)" || [ -z "$triplet" ]; then
            fail "Unable to determine the ${arch} compiler target with: ${compiler} -dumpmachine"
        fi
        case "$arch" in
            x86_64)
                [[ "$triplet" == *x86_64* ]] || \
                    fail "${variable_name} targets ${triplet}, not x86_64."
                ;;
            aarch64)
                [[ "$triplet" == *aarch64* || "$triplet" == *arm64* ]] || \
                    fail "${variable_name} targets ${triplet}, not aarch64."
                ;;
        esac
        PG_CC_BY_ARCH[$arch]="$compiler"
        PG_TRIPLET_BY_ARCH[$arch]="$triplet"
        echo -e "  ${GREEN}✓${NC} PostgreSQL ${arch} compiler: ${compiler} (${triplet})"
    done
}

verify_pg_architecture() {
    local arch="$1"
    local postgres_binary="$2"
    local machine

    if ! machine="$(readelf -h "$postgres_binary" | awk -F: '/Machine:/{sub(/^[[:space:]]+/, "", $2); print $2}')"; then
        fail "Unable to inspect the compiled PostgreSQL binary: ${postgres_binary}"
    fi
    case "${arch}:${machine}" in
        x86_64:*X86-64*|aarch64:*AArch64*) ;;
        *) fail "PostgreSQL architecture mismatch for ${arch}: readelf reports '${machine}'." ;;
    esac
}

detect_pg_glibc_baseline() {
    local install_dir="$1"
    local symbol_dump baseline

    # The highest referenced GLIBC symbol version is the practical runtime floor.
    # Scan executables and shared objects; static libraries and readelf failures
    # are irrelevant to this dynamic-linking check.
    symbol_dump="$(
        while IFS= read -r -d '' binary; do
            readelf --version-info "$binary" 2>/dev/null || true
        done < <(find "$install_dir/bin" "$install_dir/lib" -type f \
            \( -perm /111 -o -name '*.so' -o -name '*.so.*' \) -print0)
    )"
    baseline="$(
        printf '%s\n' "$symbol_dump" | \
            grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' 2>/dev/null | \
            sed 's/^GLIBC_//' | sort -Vu | tail -n 1 || true
    )"
    [ -n "$baseline" ] || \
        fail "Could not determine the PostgreSQL glibc baseline from ${install_dir}."
    printf '%s' "$baseline"
}

build_postgresql_arch() {
    local arch="$1"
    local source_tar="$2"
    local package_dir="$3"
    local suffix="${arch^^}"
    local compiler="${PG_CC_BY_ARCH[$arch]}"
    local source_dir="${DB_WORK_DIR}/postgresql-src-${arch}"
    local install_dir="${package_dir}/postgresql/${arch}"
    local native_zic="${package_dir}/postgresql/${PG_NATIVE_ARCH}/bin/zic"
    local binary baseline

    echo -e "${YELLOW}Building PostgreSQL ${PG_VERSION} for ${arch} (${PG_TRIPLET_BY_ARCH[$arch]})...${NC}"
    mkdir -p "$source_dir" "$install_dir"
    tar -xzf "$source_tar" -C "$source_dir" --strip-components=1

    local configure_args=(
        "--prefix=${install_dir}"
        --with-openssl
        --with-readline
        --with-zlib
        --without-icu
        --without-libxml
        --without-libxslt
        --without-lz4
        --without-zstd
        --without-pam
        --without-bsd-auth
        --without-ldap
        --without-gssapi
        --without-selinux
        --without-systemd
    )
    local configure_env=("CC=${compiler}")
    if [ "$arch" != "$PG_NATIVE_ARCH" ]; then
        [ -x "$native_zic" ] || fail "Native zic not found at ${native_zic}; cannot cross-compile PostgreSQL."
        configure_args+=("--host=${PG_TRIPLET_BY_ARCH[$arch]}")
        configure_env+=("ZIC=${native_zic}")
    fi

    # Per-arch flags accommodate CI sysroots without executing shell command hooks.
    # Unset variables inherit the normal configure environment for both builds.
    local flag variable_name value
    for flag in CPPFLAGS CFLAGS LDFLAGS PKG_CONFIG_PATH PKG_CONFIG_LIBDIR PKG_CONFIG_SYSROOT_DIR; do
        variable_name="PG_${flag}_${suffix}"
        value="${!variable_name-}"
        if [ -n "$value" ]; then
            configure_env+=("${flag}=${value}")
        fi
    done

    (
        cd "$source_dir"
        # configure performs the target-header/library checks for readline, zlib
        # and OpenSSL and stops here when the supplied sysroot is incomplete.
        env "${configure_env[@]}" ./configure "${configure_args[@]}"
        make -j"$PG_JOBS"
        make install
        # PostgreSQL's "make install" runs zic to install the timezone data
        # but never installs the zic program itself (src/timezone/Makefile in
        # every supported release). Install the built one: the media carries
        # it, and the cross-build of the other architecture needs the native
        # one at <package>/postgresql/<native arch>/bin/zic.
        install -m 755 src/timezone/zic "${install_dir}/bin/zic"
    )

    for binary in postgres initdb pg_ctl psql zic; do
        [ -x "${install_dir}/bin/${binary}" ] || \
            fail "PostgreSQL ${arch} build did not install bin/${binary}."
    done
    verify_pg_architecture "$arch" "${install_dir}/bin/postgres"
    baseline="$(detect_pg_glibc_baseline "$install_dir")"
    PG_GLIBC_BY_ARCH[$arch]="$baseline"
    # Carry the detected per-target floor inside the verified offline artifact;
    # the installer must compare it with the target host before initialization.
    printf '%s\n' "$baseline" > "${install_dir}/.openan-glibc-baseline"
    echo -e "  ${GREEN}✓${NC} PostgreSQL ${arch} built; detected glibc floor: ${baseline}"
}

pack_postgresql() {
    local pkg_name="openan-db-postgresql${PG_MAJOR_VERSION}-${PG_VERSION}-linux"
    local package_dir="${DB_WORK_DIR}/${pkg_name}"
    local source_tar="${DB_WORK_DIR}/postgresql-${PG_VERSION}.tar.gz"
    local source_sha="${PG_SOURCE_SHA256[$PG_VERSION]:-}"
    local artifact="${OUTPUT_DIR}/${pkg_name}.tar.gz"
    local arch

    echo -e "${BLUE}--- Packing PostgreSQL ${PG_VERSION} from official source ---${NC}"
    download_verified "$PG_SOURCE_URL" "$source_tar" "$source_sha" "PostgreSQL ${PG_VERSION} source"
    mkdir -p "$package_dir"
    for arch in "${PG_BUILD_ORDER[@]}"; do
        build_postgresql_arch "$arch" "$source_tar" "$package_dir"
    done

    # The archive root is postgresql/<arch>/, the layout consumed by
    # offline-install/install.sh when it selects the target architecture.
    create_archive "$artifact" -cz -C "$package_dir" postgresql
    record_artifact "$artifact"
    echo -e "  ${GREEN}✓${NC} Tarball created: ${artifact}"
    echo ""
}

# =============================================================================
# MySQL official minimal media
# The OpenAN outer .tar.xz is only a dual-architecture transport container. Its
# mysql/<arch>/ entries preserve the official pinned .tar.xz byte-for-byte and
# also contain the verified runtime files extracted from that same archive.
# The extracted bin/lib layout is what offline-install/install.sh consumes.
# =============================================================================
pack_mysql() {
    local pkg_name="openan-db-mysql8.4-${MYSQL_VERSION}-linux-minimal"
    local package_dir="${DB_WORK_DIR}/${pkg_name}"
    local artifact="${OUTPUT_DIR}/${pkg_name}.tar.xz"
    local arch pin_key official_name source_url expected source_file arch_dir staged_file binary

    echo -e "${BLUE}--- Packing official MySQL ${MYSQL_VERSION} minimal media ---${NC}"
    for arch in "${DB_ARCHES[@]}"; do
        pin_key="${MYSQL_VERSION}:${arch}"
        expected="${MYSQL_DIST_SHA256[$pin_key]:-}"
        official_name="mysql-${MYSQL_VERSION}-linux-glibc${MYSQL_GLIBC_BASELINE}-${arch}-minimal.tar.xz"
        source_url="${MYSQL_SOURCE_BASE}/${official_name}"
        source_file="${DB_WORK_DIR}/${official_name}"
        arch_dir="${package_dir}/mysql/${arch}"
        staged_file="${arch_dir}/${official_name}"

        download_verified "$source_url" "$source_file" "$expected" "MySQL ${MYSQL_VERSION} ${arch} minimal"
        xz -t "$source_file"
        mkdir -p "$arch_dir"
        cp "$source_file" "$staged_file"
        # Prove that staging did not alter the official bytes or their pin semantics.
        verify_sha256 "$staged_file" "$expected" "Staged official MySQL ${arch} archive"
        # Carry the inner pin with the bytes so offline extraction can verify the
        # official archive independently of the outer transport checksum.
        printf '%s  %s\n' "$expected" "$official_name" > "${staged_file}.sha256"

        # install.sh extracts mysql/<arch>/ directly into its runtime directory.
        # Keep the pristine upstream archive beside the extracted files so both
        # offline execution and independent upstream-hash verification are possible.
        tar -xJf "$source_file" -C "$arch_dir" --strip-components=1
        for binary in mysqld mysql mysqladmin; do
            [ -x "${arch_dir}/bin/${binary}" ] || \
                fail "Official MySQL ${arch} archive did not provide bin/${binary}."
        done
    done

    create_archive "$artifact" -cJ -C "$package_dir" mysql
    record_artifact "$artifact"
    echo -e "  ${GREEN}✓${NC} Outer dual-architecture tarball created: ${artifact}"
    echo -e "  ${GREEN}✓${NC} Inner official archives unchanged; minimum glibc: ${MYSQL_GLIBC_BASELINE}"
    echo ""
}

regenerate_delivery_checksums() {
    local manifest_tmp inventory_tmp sidecar_tmp="" artifact row
    local -a artifacts=()

    manifest_tmp="$(mktemp "${OUTPUT_DIR}/.SHA256SUMS.XXXXXX")" || return 1
    CHECKSUM_TEMP_FILES+=("${manifest_tmp}")
    inventory_tmp="$(mktemp "${OUTPUT_DIR}/.checksum-inventory.XXXXXX")" || return 1
    CHECKSUM_TEMP_FILES+=("${inventory_tmp}")

    if ! find "$OUTPUT_DIR" -mindepth 1 -maxdepth 1 -type f \
        \( -name '*.tar.gz' -o -name '*.tar.xz' \) -printf '%f\0' | \
        LC_ALL=C sort -z > "$inventory_tmp"; then
        fail "Unable to enumerate retained delivery artifacts in ${OUTPUT_DIR}."
    fi
    mapfile -d '' -t artifacts < "$inventory_tmp"
    if [ "${#artifacts[@]}" -eq 0 ]; then
        fail "Refusing to publish an empty SHA256SUMS inventory."
    fi

    for artifact in "${artifacts[@]}"; do
        [ -s "${OUTPUT_DIR}/${artifact}" ] || \
            fail "Refusing to checksum missing or empty retained artifact: ${artifact}"
        if ! row="$(cd "$OUTPUT_DIR" && sha256sum -- "$artifact")"; then
            fail "Unable to checksum retained artifact: ${artifact}"
        fi
        sidecar_tmp="$(mktemp "${OUTPUT_DIR}/.sidecar.XXXXXX")" || return 1
        CHECKSUM_TEMP_FILES+=("${sidecar_tmp}")
        printf '%s\n' "$row" > "$sidecar_tmp"
        mv -f "$sidecar_tmp" "${OUTPUT_DIR}/${artifact}.sha256"
        printf '%s\n' "$row" >> "$manifest_tmp"
    done

    # Publish the aggregate only after every retained artifact and sidecar is
    # complete. A failed run cannot replace the previous aggregate with a
    # partial inventory.
    mv -f "$manifest_tmp" "${OUTPUT_DIR}/SHA256SUMS"
    echo -e "  ${GREEN}✓${NC} Refreshed checksums for ${#artifacts[@]} retained delivery artifact(s)."
}

# =============================================================================
# Print mode info
# =============================================================================
echo -e "${BLUE}========================================${NC}"
echo -e "${BLUE}  OpenAN Offline Packager${NC}"
echo -e "${BLUE}========================================${NC}"
echo ""
echo -e "  Pack targets:"
echo -e "    registry-center:       ${PACK_REGISTRY}"
echo -e "    orchestration-center:  ${PACK_ORCHESTRATION}"
echo -e "    portal:                ${PACK_PORTAL}"
echo -e "    postgresql:            ${PACK_POSTGRESQL}"
echo -e "    mysql:                 ${PACK_MYSQL}"
echo -e "  Versions (flag > default):"
echo -e "    registry-center:       ${REGISTRY_VERSION} (${REGISTRY_VERSION_SOURCE})"
echo -e "      ${REGISTRY_SOURCE_URL}"
echo -e "    orchestration-center:  ${ORCHESTRATION_VERSION} (${ORCHESTRATION_VERSION_SOURCE})"
echo -e "      ${ORCHESTRATION_SOURCE_URL}"
if [ "${PACK_PORTAL}" = "true" ]; then
    echo -e "    portal:                ${PORTAL_VERSION} (${PORTAL_VERSION_SOURCE}); dist SHA256 pin: ${PORTAL_DIST_SHA:-none: a tag without a pin is refused}"
    echo -e "      ${PORTAL_SOURCE_URL}"
fi
if [ "${PACK_POSTGRESQL}" = "true" ]; then
    echo -e "    postgresql:            ${PG_VERSION} (pinned official source)"
    echo -e "      ${PG_SOURCE_URL}"
fi
if [ "${PACK_MYSQL}" = "true" ]; then
    echo -e "    mysql:                 ${MYSQL_VERSION} minimal (pinned official media)"
    echo -e "      glibc variant:       ${MYSQL_GLIBC_BASELINE}"
fi
echo -e "  Target archs:    x86_64, aarch64"
echo -e "  Python version:  ${PYTHON_VERSION}"
echo -e "  Output:          ${OUTPUT_DIR}"
echo ""

# =============================================================================
# Check prerequisites
# =============================================================================
echo -e "${YELLOW}Checking prerequisites...${NC}"

require_command curl "to download source code and database media"
require_command tar "to extract and create packages"
require_command sha256sum "to verify media and checksum artifacts"
require_command awk "to inspect build outputs"
echo -e "  ${GREEN}✓${NC} curl, tar, sha256sum and awk"

# Python and its temporary venv are unnecessary for database-only packaging.
PYTHON_BIN=""
if [ "${PACK_REGISTRY}" = "true" ] || [ "${PACK_ORCHESTRATION}" = "true" ]; then
    for candidate in python3.13 python3.12 python3.11 python3; do
        if command -v "$candidate" &>/dev/null; then
            CAND_VERSION=$("$candidate" -c "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}')" 2>/dev/null)
            CAND_MAJOR=$(echo "$CAND_VERSION" | cut -d. -f1)
            CAND_MINOR=$(echo "$CAND_VERSION" | cut -d. -f2)
            if [ "$CAND_MAJOR" -eq 3 ] && [ "$CAND_MINOR" -ge 12 ]; then
                PYTHON_BIN="$candidate"
                PY_VERSION="$CAND_VERSION"
                break
            fi
        fi
    done
    if [ -z "$PYTHON_BIN" ]; then
        echo -e "${RED}Error: Python 3.12+ not found.${NC}"
        echo "       Searched: python3.13, python3.12, python3.11, python3"
        exit 1
    fi
    echo -e "  ${GREEN}✓${NC} Python ${PY_VERSION} ($PYTHON_BIN)"
else
    echo -e "  ${YELLOW}Python check skipped (RC/OC not selected).${NC}"
fi

# Check Node.js and npm (only for orchestration-center)
if [ "${PACK_ORCHESTRATION}" = "true" ]; then
    if ! command -v node &>/dev/null; then
        echo -e "${RED}Error: node not found. Need Node.js 20.19+.${NC}"
        exit 1
    fi
    NODE_VERSION=$(node --version | sed 's/v//')
    echo -e "  ${GREEN}✓${NC} Node.js ${NODE_VERSION}"

    if ! command -v npm &>/dev/null; then
        echo -e "${RED}Error: npm not found.${NC}"
        exit 1
    fi
    echo -e "  ${GREEN}✓${NC} npm $(npm --version)"
else
    echo -e "  ${YELLOW}Node.js/npm check skipped (orchestration-center not selected).${NC}"
fi

if [ "${PACK_MYSQL}" = "true" ]; then
    require_command xz "to verify official MySQL archives and create the outer package"
    echo -e "  ${GREEN}✓${NC} xz (MySQL media)"
fi
if [ "${PACK_POSTGRESQL}" = "true" ]; then
    prepare_postgresql_build
fi
echo ""

# =============================================================================
# Create temporary build directories only for the selected components
# =============================================================================
VENV_PACKAGING_DIR=""
DB_WORK_DIR=""
cleanup() {
    if [ -n "$VENV_PACKAGING_DIR" ] && [ -d "$VENV_PACKAGING_DIR" ]; then
        rm -rf "$VENV_PACKAGING_DIR"
    fi
    if [ -n "$DB_WORK_DIR" ] && [ -d "$DB_WORK_DIR" ]; then
        rm -rf "$DB_WORK_DIR"
    fi
    if [ "${#CHECKSUM_TEMP_FILES[@]}" -gt 0 ]; then
        rm -f "${CHECKSUM_TEMP_FILES[@]}" || true
    fi
    if [ "${#ARCHIVE_TEMP_FILES[@]}" -gt 0 ]; then
        rm -f "${ARCHIVE_TEMP_FILES[@]}" || true
    fi
}
trap cleanup EXIT

if [ "${PACK_REGISTRY}" = "true" ] || [ "${PACK_ORCHESTRATION}" = "true" ]; then
    echo -e "${YELLOW}Creating packaging venv...${NC}"
    VENV_PACKAGING_DIR=$(mktemp -d /tmp/pack-openan-venv-XXXXXX)
    "$PYTHON_BIN" -m venv "$VENV_PACKAGING_DIR"
    echo -e "  ${GREEN}✓${NC} Packaging venv created: ${VENV_PACKAGING_DIR}"
    echo ""
fi

if [ "${PACK_POSTGRESQL}" = "true" ] || [ "${PACK_MYSQL}" = "true" ]; then
    DB_WORK_DIR=$(mktemp -d /tmp/pack-openan-db-XXXXXX)
    echo -e "  ${GREEN}✓${NC} Database build directory: ${DB_WORK_DIR}"
fi

mkdir -p "$OUTPUT_DIR"
echo ""

# =============================================================================
# Pack components
# =============================================================================
if [ "${PACK_REGISTRY}" = "true" ]; then
    pack_registry
fi

if [ "${PACK_ORCHESTRATION}" = "true" ]; then
    pack_orchestration
fi

if [ "${PACK_PORTAL}" = "true" ]; then
    pack_portal
fi

if [ "${PACK_POSTGRESQL}" = "true" ]; then
    pack_postgresql
fi

if [ "${PACK_MYSQL}" = "true" ]; then
    pack_mysql
fi

# Refresh sidecars and the aggregate across every retained top-level delivery
# artifact, including artifacts produced by earlier composable selections.
regenerate_delivery_checksums

# =============================================================================
# Summary
# =============================================================================
echo -e "${BLUE}========================================${NC}"
echo -e "${GREEN}  Package(s) built successfully!${NC}"
echo -e "${BLUE}========================================${NC}"
echo ""

if [ "${PACK_REGISTRY}" = "true" ]; then
    REG_TARBALL="${OUTPUT_DIR}/registry-center-${REGISTRY_PKG_VERSION}-linux.tar.gz"
    REG_SIZE=$(du -h "$REG_TARBALL" | cut -f1)
    echo "  registry-center:        ${REG_TARBALL} (${REG_SIZE})"
fi
if [ "${PACK_ORCHESTRATION}" = "true" ]; then
    ORC_TARBALL="${OUTPUT_DIR}/orchestration-center-${ORCHESTRATION_PKG_VERSION}-linux.tar.gz"
    ORC_SIZE=$(du -h "$ORC_TARBALL" | cut -f1)
    echo "  orchestration-center:   ${ORC_TARBALL} (${ORC_SIZE})"
fi
if [ "${PACK_PORTAL}" = "true" ]; then
    PORTAL_TARBALL="${OUTPUT_DIR}/openan-portal-dist-${PORTAL_PKG_VERSION}.tar.gz"
    PORTAL_SIZE=$(du -h "$PORTAL_TARBALL" | cut -f1)
    echo "  portal:                ${PORTAL_TARBALL} (${PORTAL_SIZE}); release ${PORTAL_VERSION}, SHA256 pin ${PORTAL_DIST_SHA}"
fi
if [ "${PACK_POSTGRESQL}" = "true" ]; then
    PG_TARBALL="${OUTPUT_DIR}/openan-db-postgresql${PG_MAJOR_VERSION}-${PG_VERSION}-linux.tar.gz"
    PG_SIZE=$(du -h "$PG_TARBALL" | cut -f1)
    echo "  postgresql:             ${PG_TARBALL} (${PG_SIZE})"
    for arch in "${DB_ARCHES[@]}"; do
        echo "    ${arch}: built from official ${PG_VERSION} source; detected glibc floor ${PG_GLIBC_BY_ARCH[$arch]}"
    done
fi
if [ "${PACK_MYSQL}" = "true" ]; then
    MYSQL_TARBALL="${OUTPUT_DIR}/openan-db-mysql8.4-${MYSQL_VERSION}-linux-minimal.tar.xz"
    MYSQL_SIZE=$(du -h "$MYSQL_TARBALL" | cut -f1)
    echo "  mysql:                  ${MYSQL_TARBALL} (${MYSQL_SIZE})"
    echo "    official glibc${MYSQL_GLIBC_BASELINE} minimal archives, unchanged inside the outer package"
    echo "    runtime minimum:      glibc ${MYSQL_GLIBC_BASELINE}"
fi

echo ""
echo "  Per-artifact checksums: <artifact>.sha256"
echo "  Aggregate checksums:    ${OUTPUT_DIR}/SHA256SUMS"
echo ""
echo -e "${YELLOW}Next steps:${NC}"
echo "  1. Verify retained dist inventory: (cd dist && sha256sum -c SHA256SUMS)"
echo "     For a subset transfer, use its sidecars/subset manifest instead."
echo "  2. Copy the selected tarball(s), their .sha256 sidecars (or SHA256SUMS) and the"
echo "     offline-install scripts (install.sh, uninstall.sh, configure_llm.sh, config.env.example,"
echo "     templates/) to the offline machine (USB, SCP, etc.)"
echo "  3. Install:  ./install.sh        (every consumed artifact is verified before it is unpacked)"
echo "     Web entry: the default is the workflow-designer build; include openan-portal-dist-<version>.tar.gz"
echo "     and set FRONTEND_TYPE=portal in config.env for the portal web entry."
echo "     Uninstall: ./uninstall.sh keeps data; ./uninstall.sh --purge removes it after typing \"purge\"."
echo ""
echo -e "${BLUE}========================================${NC}"
