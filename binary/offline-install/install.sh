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
# install.sh - Unified offline installer for OpenAN
#
# Merges install_orc.sh and install_reg.sh into a single script with
# --reg/--orc flag design (consistent with one-click install.sh).
#
# Finds tarballs produced by pack.sh, extracts them, creates venvs,
# installs dependencies from local wheels, builds frontend from npm cache,
# configures nginx HTTPS reverse proxy, and starts all services.
#
# Backend HTTPS/mTLS, the peer-verification switches and the nginx proxy_ssl
# matrix come from the literal ./config.env (deployment contract L79-88); no
# TLS switch disables Token identity or the orchestration-center account.
#
# Every artifact that is consumed (service tarballs, portal dist, database
# media) is verified against its SHA256 before anything is unpacked. The web
# entry is the workflow-designer build by default, or the openan-portal
# release packed by pack.sh when FRONTEND_TYPE=portal is configured.
#
# Lifecycle: this script deploys, it does not upgrade. Re-running it over an
# existing installation reuses etc/, data/ and log/ (PKI and SQL accounts are
# never reset); uninstall.sh keeps those by default and removes everything
# only with --purge plus a second confirmation.
#
# Usage:
#   ./install.sh              # Auto-detect and install available package(s)
#   ./install.sh --reg        # Install only registry-center
#   ./install.sh --orc        # Install only orchestration-center
#   ./install.sh --reg --orc  # Install both
#   ./install.sh --orc --orc-version v1.0.2   # Refuse media of another version
#
# Prerequisites on the offline machine:
#   - Python 3.12+ (pre-installed, required)
#   - Node.js 20.19+ + npm (pre-installed, required for --orc)
#   - nginx (pre-installed, required for --orc)
# =============================================================================

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# =============================================================================
# Argument parsing: --reg | --orc | --config | --sample | --help
# --reg and --orc form an order-independent union. With neither flag, Step 1
# auto-detects the available packages (ADR-022). --reg-version/--orc-version
# assert the version of the media found: offline installation never downloads,
# so the flags compare instead of selecting a download (design section 1.9).
# =============================================================================
REG_FLAG_SET=false
ORC_FLAG_SET=false
AUTO_DETECT=false
INSTALL_REGISTRY=false
INSTALL_ORCHESTRATION=false
USER_REGISTRY_URL=""
START_SAMPLE=false
CONFIG_FILE="${PWD}/config.env"
CONFIG_FLAG=false
REG_VERSION_FLAG=""
ORC_VERSION_FLAG=""

print_usage() {
    cat << 'USAGE_EOF'
Usage: install.sh [OPTIONS]

Options:
  --reg          Install registry-center
  --orc          Install orchestration-center
                 (default: auto-detect available packages if neither specified)
  --sample       Start agents examples server (port 8080, off by default)
  --config <path> Literal deployment config (default: ./config.env)
  --reg-version <tag>
                 Refuse registry-center media of another version (compares
                 with the tarball; never downloads)
  --orc-version <tag>
                 Refuse orchestration-center media of another version
  -h, --help     Show this help message and exit

Examples:
  ./install.sh                 # Auto-detect and install available package(s)
  ./install.sh --reg           # Install only registry-center
  ./install.sh --orc           # Install only orchestration-center
  ./install.sh --reg --orc     # Install both
  ./install.sh --reg --orc --sample  # Install everything and start sample agents
  ./install.sh --reg --orc --reg-version v1.0.2 --orc-version v1.0.2
USAGE_EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --reg)
            REG_FLAG_SET=true
            INSTALL_REGISTRY=true
            shift
            ;;
        --orc)
            ORC_FLAG_SET=true
            INSTALL_ORCHESTRATION=true
            shift
            ;;
        --config)
            if [ $# -lt 2 ]; then
                echo -e "${RED}Error: --config requires a path.${NC}"
                exit 1
            fi
            CONFIG_FILE="$2"
            CONFIG_FLAG=true
            shift 2
            ;;
        --sample)
            START_SAMPLE=true
            shift
            ;;
        --reg-version)
            if [ $# -lt 2 ]; then
                echo -e "${RED}Error: --reg-version requires a source tag.${NC}"
                exit 1
            fi
            REG_VERSION_FLAG="$2"
            shift 2
            ;;
        --orc-version)
            if [ $# -lt 2 ]; then
                echo -e "${RED}Error: --orc-version requires a source tag.${NC}"
                exit 1
            fi
            ORC_VERSION_FLAG="$2"
            shift 2
            ;;
        -h|--help)
            print_usage
            exit 0
            ;;
        --all)
            echo -e "${RED}Error: --all has been removed. Use --reg --orc (or no flags) instead.${NC}"
            echo "        See: ./install.sh --help"
            exit 1
            ;;
        *)
            echo -e "${RED}Error: Unknown option: $1${NC}"
            print_usage
            exit 1
            ;;
    esac
done

# If neither --reg nor --orc was specified, enable auto-detect mode.
# Step 1 will search for available tarballs and set flags accordingly (ADR-022).
if [ "${REG_FLAG_SET}" = "false" ] && [ "${ORC_FLAG_SET}" = "false" ]; then
    AUTO_DETECT=true
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# CERT_PASSWORD is initialized after the literal configuration/secret helpers.
CERT_PASSWORD="${CERT_PASSWORD:-}"

# Initialize PIDs for dynamic summary
REGISTRY_PID=""
OC_BACKEND_PID=""
AGENTS_PID=""
NGINX_PID=""
REGISTRY_STARTED=false
OC_STARTED=false
REGISTRY_VIA=""
OC_VIA=""

# =============================================================================
# Helper functions
# =============================================================================

run_sudo() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

# Listener discovery and safe port handling.
# Never reintroduce free_port(): service ports fail closed instead of killing
# arbitrary processes. Only residual samples may be killed, and only after an
# OPENAN_PATTERNS match. Database processes are deliberately not in that set.
find_pids_on_port() {
    local port="$1" pids=""
    if command -v ss >/dev/null 2>&1; then
        pids="$(ss -tlnp 2>/dev/null | grep ":${port}\b" | grep -oE 'pid=[0-9]+' | cut -d= -f2 | tr '\n' ' ')" || true
    fi
    if [ -z "${pids}" ] && command -v lsof >/dev/null 2>&1; then
        pids="$(lsof -t -i:"${port}" -sTCP:LISTEN 2>/dev/null)" || true
    fi
    if [ -z "${pids}" ] && command -v fuser >/dev/null 2>&1; then
        pids="$(fuser "${port}/tcp" 2>/dev/null)" || true
    fi
    echo "${pids}" | tr '\n' ' ' | sed 's/  */ /g' | sed 's/^ *//;s/ *$//'
}

port_in_use() {
    local port="$1"
    [ -n "$(find_pids_on_port "$port")" ] && return 0
    if command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -q ":${port}\b"; then
        return 0
    fi
    return 1
}

require_port_discovery() {
    if ! command -v ss >/dev/null 2>&1 && ! command -v lsof >/dev/null 2>&1 \
        && ! command -v fuser >/dev/null 2>&1; then
        echo -e "${RED}Error: a listener-discovery tool (ss, lsof, or fuser) is required for fail-closed port checks.${NC}" >&2
        exit 1
    fi
}
require_port_discovery

require_service_port() {
    local port="$1" label="$2" pids
    if port_in_use "$port"; then
        pids="$(find_pids_on_port "$port")"
        echo -e "${RED}Error: ${label} port ${port} is occupied; refusing to kill its listener.${NC}" >&2
        if [ -n "${pids}" ]; then
            echo "       Occupying PID(s): ${pids}" >&2
            ps -fp ${pids} >&2 2>/dev/null || true
        elif command -v ss >/dev/null 2>&1; then
            ss -tlnp 2>/dev/null | grep ":${port}\b" >&2 || true
        fi
        exit 1
    fi
}

# require_nginx_port <port> — nginx is reloaded, not restarted, when it already
# runs (Step 8), so its own master process on the port is expected on a re-run.
# Any other listener is refused exactly like require_service_port does.
require_nginx_port() {
    local port="$1" pids pid cmdline seen_nginx=false
    if ! port_in_use "${port}"; then return 0; fi
    pids="$(find_pids_on_port "${port}")"
    for pid in ${pids}; do
        cmdline="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
        case "${cmdline}" in
            *nginx*) seen_nginx=true ;;
            *) require_service_port "${port}" "nginx" ;;
        esac
    done
    # Without PID visibility (non-root ss), fall back to the nginx service state.
    if [ "${seen_nginx}" = "false" ] && [ -z "${pids}" ] \
        && { command -v systemctl >/dev/null 2>&1 && systemctl is-active nginx >/dev/null 2>&1 \
             || pgrep -x nginx >/dev/null 2>&1; }; then
        seen_nginx=true
    fi
    if [ "${seen_nginx}" = "true" ]; then
        echo "  nginx already listens on ${port}; its configuration will be reloaded."
    else
        require_service_port "${port}" "nginx"
    fi
}

# verify_nginx_entry — the public listener must be nginx serving the OpenAN
# entry: the OpenAN certificate on an HTTPS entry, the entry document on a
# plain HTTP one (probed with the orchestration-center venv; curl is not a
# dependency of the offline installer). A reload that could not bind the port
# would otherwise go unnoticed. openssl is optional on the offline host;
# without it the HTTPS check is skipped.
verify_nginx_entry() {
    local attempt served expected host code
    host="${PUBLIC_BIND}"
    [ "${host}" = "0.0.0.0" ] && host="127.0.0.1"
    if [ "${PUBLIC_ENABLE_HTTPS}" != "true" ]; then
        for attempt in $(seq 1 10); do
            code="$(PUBLIC_ENTRY_URL="http://${host}:${PUBLIC_PORT}/index.html" "${ORC_VENV_DIR}/bin/python" - <<'PY' 2>/dev/null || true
import os
import urllib.request

try:
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(os.environ["PUBLIC_ENTRY_URL"], timeout=5) as response:
        print(response.status)
except Exception:
    pass
PY
)"
            if [ "${code}" = "200" ]; then
                echo -e "  ${GREEN}✓ nginx serves the OpenAN entry document on http://${host}:${PUBLIC_PORT}.${NC}"
                return 0
            fi
            sleep 1
        done
        echo -e "${RED}Error: port ${PUBLIC_PORT} does not serve the OpenAN entry document (answer: HTTP ${code:-none}).${NC}" >&2
        echo "       Check '${NGINX_BIN:-nginx} -t' and the nginx error log; another server may own the port." >&2
        exit 1
    fi
    if ! command -v openssl >/dev/null 2>&1; then
        echo -e "  ${YELLOW}⚠ openssl not found: cannot confirm that nginx serves the OpenAN certificate on port ${PUBLIC_PORT}.${NC}"
        return 0
    fi
    expected="$(run_sudo openssl x509 -in /etc/nginx/ssl/cert.pem -noout -fingerprint -sha256 2>/dev/null || true)"
    [ -n "${expected}" ] || return 0
    for attempt in $(seq 1 10); do
        served="$(echo | timeout 10 openssl s_client -connect "${host}:${PUBLIC_PORT}" 2>/dev/null \
            | openssl x509 -noout -fingerprint -sha256 2>/dev/null || true)"
        if [ "${served}" = "${expected}" ]; then
            echo -e "  ${GREEN}✓ nginx serves the OpenAN certificate on port ${PUBLIC_PORT}.${NC}"
            return 0
        fi
        sleep 1
    done
    echo -e "${RED}Error: port ${PUBLIC_PORT} is not served by nginx with the OpenAN certificate (answer: ${served:-no TLS handshake}).${NC}" >&2
    echo "       Check '${NGINX_BIN:-nginx} -t' and the nginx error log; another server may own the port." >&2
    exit 1
}

OPENAN_PATTERNS="agent_registry|orchestrate|samples"
cleanup_sample_port() {
    local port="$1" pids pid cmdline
    pids="$(find_pids_on_port "$port")"
    for pid in ${pids}; do
        cmdline="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
        if echo "${cmdline}" | grep -qE "${OPENAN_PATTERNS}"; then
            echo -e "  ${YELLOW}Stopping residual OpenAN sample PID ${pid} on port ${port}.${NC}"
            kill "${pid}" 2>/dev/null || true
            # Let the stopped process release its port before the installation requires the port.
            for _ in $(seq 1 10); do
                kill -0 "${pid}" 2>/dev/null || break
                sleep 0.5
            done
            if kill -0 "${pid}" 2>/dev/null; then
                echo "  [CLEAN] PID ${pid} did not stop on SIGTERM; sending SIGKILL."
                kill -9 "${pid}" 2>/dev/null || true
                for _ in $(seq 1 10); do
                    kill -0 "${pid}" 2>/dev/null || break
                    sleep 0.5
                done
            fi
        elif [ -n "${pid}" ]; then
            echo -e "  ${YELLOW}⚠ Port ${port} listener PID ${pid} is not an OpenAN sample; leaving it untouched.${NC}"
        fi
    done
}

find_nginx_binary() {
    local nginx_bin
    if nginx_bin=$(command -v nginx 2>/dev/null); then
        echo "$nginx_bin"
        return 0
    fi
    for dir in /usr/sbin /sbin; do
        if [ -x "${dir}/nginx" ]; then
            echo "${dir}/nginx"
            return 0
        fi
    done
    return 1
}

# Find wheels directory: check vendor/wheels/ first (new pack.sh),
# then fall back to wheels/ (old pack_reg.sh compatibility)
find_wheels_dir() {
    local root="$1"
    if [ -d "${root}/vendor/wheels" ]; then
        echo "${root}/vendor/wheels"
    elif [ -d "${root}/wheels" ]; then
        echo "${root}/wheels"
    else
        return 1
    fi
}

# Find tarball by component name: search dist/ first, then script directory.
# Both gzip and xz media are supported (MySQL keeps its official .tar.xz form).
find_tarball() {
    local name="$1"
    local tarball=""
    local extension f
    for extension in tar.gz tar.xz; do
        for f in "${SCRIPT_DIR}"/dist/${name}-*."${extension}"; do
            [ -f "$f" ] && tarball="$f" && break
        done
        [ -n "${tarball}" ] && break
    done
    if [ -z "$tarball" ]; then
        for extension in tar.gz tar.xz; do
            for f in "${SCRIPT_DIR}"/${name}-*."${extension}"; do
                [ -f "$f" ] && tarball="$f" && break
            done
            [ -n "${tarball}" ] && break
        done
    fi
    echo "$tarball"
}

# source_tree_present <service_root> — the release tree is there, not only the
# runtime directories that a default uninstall leaves behind (etc/, data/, log/).
source_tree_present() {
    [ -f "$1/requirements.txt" ]
}

# merge_release_tree <staging-dir> <service_root> — move an unpacked release
# into a directory that still holds runtime state (review fix 41-2, the
# retained names of design section 4.1). Existing etc/, data/ and log/ files
# are never overwritten; every other release entry is added or replaces what
# is there, as a plain extraction would.
merge_release_tree() {
    local staging="$1" service_root="$2" entry name target
    # The caller runs this inside "if !", where set -e is suspended: every
    # copy is checked explicitly.
    while IFS= read -r -d '' entry; do
        name="${entry##*/}"
        target="${service_root}/${name}"
        case "${name}" in
            etc|data|log)
                if [ -d "${target}" ]; then
                    if ! (umask 077; cp -an "${entry}/." "${target}/"); then
                        echo -e "${RED}Error: the release ${name}/ could not be merged into the existing ${target} without overwriting files.${NC}" >&2
                        return 1
                    fi
                    echo -e "  ${GREEN}✓${NC} ${target}/: existing files kept, release files added."
                else
                    if ! mkdir -p "${target}" || ! (umask 077; cp -a "${entry}/." "${target}/"); then
                        echo -e "${RED}Error: the release ${name}/ could not be restored into ${target}.${NC}" >&2
                        return 1
                    fi
                fi
                ;;
            *)
                if [ -d "${entry}" ]; then
                    if ! mkdir -p "${target}" 2>/dev/null; then
                        echo -e "${RED}Error: ${target} exists and is not a directory; move it away and re-run.${NC}" >&2
                        return 1
                    fi
                    if ! (umask 077; cp -a "${entry}/." "${target}/"); then
                        echo -e "${RED}Error: the release directory ${name} could not be restored into ${target}.${NC}" >&2
                        return 1
                    fi
                else
                    if ! (umask 077; cp -a "${entry}" "${target}"); then
                        echo -e "${RED}Error: the release file ${name} could not be restored into ${service_root}.${NC}" >&2
                        return 1
                    fi
                fi
                ;;
        esac
    done < <(find "${staging}" -mindepth 1 -maxdepth 1 -print0)
    return 0
}

# installed_version <service_root> — the release tag recorded by the previous
# installation in <svc>/etc/conf/.openan-installed (mark_installed), or empty.
installed_version() {
    local marker="$1/etc/conf/.openan-installed" line
    [ -f "${marker}" ] || return 0
    while IFS= read -r line || [ -n "${line}" ]; do
        case "${line}" in
            version=*) printf '%s' "${line#version=}"; return 0 ;;
        esac
    done < "${marker}"
    return 0
}

# detect_reinstall <service_root> <label> — the reinstall signal of design
# section 1.11: a service tree that carries the install marker together with
# the retained config.env. The marker alone already means that the following
# steps reuse etc/, data/ and log/ (PKI, data and SQL accounts are never
# reset; the configuration is re-rendered from config.env). Without that
# config.env every secret is minted anew and cannot match the retained
# accounts, so the combination is reported here, before anything is touched.
# Sets REINSTALL_DETECTED and appends the label to REINSTALL_WITHOUT_CONFIG.
detect_reinstall() {
    local service_root="$1" label="$2"
    [ -f "${service_root}/etc/conf/.openan-installed" ] || return 0
    REINSTALL_DETECTED=true
    echo -e "  ${BLUE}[REINSTALL]${NC} ${label}: retained runtime state found in ${service_root} (etc/, data/ and"
    echo -e "  ${BLUE}            log/ are reused; PKI, data and SQL accounts are not reset; this installer deploys, it does not upgrade).${NC}"
    if [ "${CONFIG_SOURCE}" != "config.env" ]; then
        REINSTALL_WITHOUT_CONFIG="${REINSTALL_WITHOUT_CONFIG} ${label}"
    fi
}

# normalize_tag <text> — "v1.1.0" and "1.1.0" compare equal.
normalize_tag() {
    case "$1" in
        v*) printf '%s' "$1" ;;
        [0-9]*) printf 'v%s' "$1" ;;
        *) printf '%s' "$1" ;;
    esac
}

# media_version <artifact> <component> — the version part of a pack.sh
# artifact name (<component>-<version>-linux[.tar.gz|.tar.xz]); empty when the
# name does not follow that form.
media_version() {
    local base name
    base="$(basename "$1")"
    base="${base%.tar.gz}"
    base="${base%.tar.xz}"
    name="${base#"$2"-}"
    [ "${name}" != "${base}" ] || return 0
    name="${name%-linux-minimal}"
    name="${name%-linux}"
    printf '%s' "${name}"
}

# media_tag <artifact> <component> — "v<version>" of a pack.sh artifact name,
# or "unknown" for a name without a version part (what mark_installed records).
media_tag() {
    local version
    version="$(media_version "$1" "$2")"
    if [ -n "${version}" ]; then printf 'v%s' "${version}"; else printf 'unknown'; fi
}

# expected_version <config-key> <flag-value> — the version a flag or an
# explicitly configured key asks the media to have; empty = no assertion. The
# built-in default is never an assertion: the media found decides.
expected_version() {
    local expected="${2:-}"
    if [ -z "${expected}" ] && [ "${CONFIG_ORIGINS[$1]:-}" = "config" ]; then
        expected="${CONFIG_VALUES[$1]}"
    fi
    printf '%s' "${expected}"
}

# assert_media_version <artifact> <component> <expected|empty> <label>
# The offline version flags (and explicit config.env versions) compare with
# the media that Step 1 found; they never select or download anything (design
# section 1.9, review fix 41-2). The effective version is printed whether or
# not one was requested.
assert_media_version() {
    local artifact="$1" component="$2" expected="$3" label="$4" found
    found="$(media_version "${artifact}" "${component}")"
    if [ -z "${found}" ]; then
        echo -e "  ${YELLOW}⚠ ${label} media $(basename "${artifact}") carries no version in its name; none is recorded for it.${NC}"
    else
        echo -e "  ${BLUE}Media version:${NC} ${label} ${found} ($(basename "${artifact}"))"
    fi
    if [ "$(normalize_tag "${expected}")" = "latest" ]; then
        echo -e "${RED}Error: ${label} version \"latest\" cannot be checked offline: this installer never downloads or resolves a release tag. Give the exact tag the tarball carries, or remove the version assertion.${NC}" >&2
        exit 1
    fi
    if [ -n "${expected}" ]; then
        if [ -z "${found}" ] || [ "$(normalize_tag "${found}")" != "$(normalize_tag "${expected}")" ]; then
            echo -e "${RED}Error: ${label} media version mismatch: ${expected} was requested (version flag or config.env), the tarball carries ${found:-no version}: ${artifact}${NC}" >&2
            echo "       Offline installation never downloads another version; pack and transfer the matching media." >&2
            exit 1
        fi
        echo -e "  ${GREEN}✓${NC} ${label} media version matches the requested ${expected}"
    fi
}

# validate_registry_url <url> — the nginx routes carry
# scheme://host[:port][/base/path]: the historical /registry/ prefix location
# takes the base path in its proxy_pass URI, and the portal /api/registry
# gateway location (a regex location, where proxy_pass must not have a URI
# part) takes it in its rewrite. Credentials, query, fragment, '$', ';' and
# braces are rejected: nginx or the rewrite would reinterpret them.
validate_registry_url() {
    local url="$1" rest hostport port
    if ! printf '%s' "${url}" | grep -qE '^https?://(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9._~-]+)(:[0-9]{1,5})?(/[A-Za-z0-9._~/@-]*)?/?$'; then
        return 1
    fi
    rest="${url#*://}"
    hostport="${rest%%/*}"
    case "${hostport}" in
        \[*\]:*) port="${hostport##*\]:}" ;;
        \[*\]) port="" ;;
        *:*) port="${hostport##*:}" ;;
        *) port="" ;;
    esac
    if [ -n "${port}" ] && { [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; }; then
        return 1
    fi
    return 0
}

# verify_media_checksum <artifact> <label> — SHA256 of a consumed offline
# artifact before anything is unpacked or installed (design section 1.9;
# compose scripts/lib/common.sh:12-14: a failed check refuses the install).
# The digest comes from the sidecar <artifact>.sha256 or, for a subset
# transfer, from a SHA256SUMS entry beside the artifact or in the script
# directory. A missing digest is incomplete media, not a skippable warning.
verify_media_checksum() {
    local artifact="$1" label="$2" sidecar="${1}.sha256" name expected="" actual row
    name="$(basename "${artifact}")"
    command -v sha256sum >/dev/null 2>&1 || { echo -e "${RED}Error: sha256sum is required to verify ${artifact}.${NC}" >&2; exit 1; }
    expected="$(awk 'NR == 1 {print $1}' "${sidecar}" 2>/dev/null || true)"
    if [[ ! "${expected}" =~ ^[0-9a-fA-F]{64}$ ]]; then
        expected=""
        for row in "${sidecar%/*}/SHA256SUMS" "${SCRIPT_DIR}/SHA256SUMS" "${SCRIPT_DIR}/dist/SHA256SUMS"; do
            [ -f "${row}" ] || continue
            # sha256sum lists text mode as "<digest>  <name>" and binary mode
            # as "<digest> *<name>": both name the artifact.
            expected="$(awk -v name="${name}" '{ listed = $2; sub(/^\*/, "", listed) } listed == name { print $1; exit }' "${row}")"
            [[ "${expected}" =~ ^[0-9a-fA-F]{64}$ ]] && break
            expected=""
        done
    fi
    if [ -z "${expected}" ]; then
        echo -e "${RED}Error: required checksum is missing for ${artifact}: ${sidecar}, or an entry for ${name} in a SHA256SUMS file.${NC}" >&2
        echo "       The media is incomplete; repack or re-transfer the bundle. Checksum absence is not a skippable warning." >&2
        exit 1
    fi
    actual="$(sha256sum "${artifact}" | awk '{print $1}')"
    if [ "${actual,,}" != "${expected,,}" ]; then
        echo -e "${RED}Error: ${label} media checksum mismatch: ${artifact}${NC}" >&2
        echo "       expected ${expected}" >&2
        echo "       got      ${actual}" >&2
        echo "       The file was altered or the transfer is corrupt; refusing to install it." >&2
        exit 1
    fi
    echo -e "  ${GREEN}✓${NC} ${label} media SHA256 verified: ${name}"
}

# Extract tarball with top-level directory detection (ADR-019)
# Sets EXTRACT_RESULT to the extracted directory path and EXTRACT_FRESH to
# true when the directory was created by this run.
# An existing target directory is never removed (review fix 41-2): a tree that
# still has its release files is used as it is, or refreshed from the tarball
# on request; a tree that holds only the retained runtime directories of a
# default uninstall gets the release restored around them. In every case the
# existing etc/, data/ and log/ files are kept. The former "Overwrite? y"
# answer removed the whole versioned directory, data and logs included.
EXTRACT_RESULT=""
EXTRACT_FRESH=false
extract_tarball() {
    local tarball="$1"
    local label="$2"
    local top_levels top_level_count staging action="" message recorded found
    EXTRACT_FRESH=false
    top_levels=$(tar -tzf "$tarball" | cut -d/ -f1 | sort -u)
    top_level_count=$(echo "${top_levels}" | sed '/^$/d' | wc -l)
    if [ "${top_level_count}" -ne 1 ]; then
        echo -e "${RED}Error: Expected tarball to contain exactly ONE top-level directory.${NC}"
        echo "       Found: $(echo "${top_levels}" | tr '\n' ' ')"
        exit 1
    fi
    local extract_dir="${SCRIPT_DIR}/${top_levels}"

    # An empty leftover directory is no retained state: it is extracted afresh.
    if [ -d "$extract_dir" ] && [ -z "$(ls -A "$extract_dir" 2>/dev/null)" ]; then
        rmdir "$extract_dir"
    fi

    if [ -d "$extract_dir" ]; then
        echo -e "${YELLOW}  Directory already exists: ${extract_dir}${NC}"
        choice=""
        if ! source_tree_present "$extract_dir"; then
            recorded="$(installed_version "$extract_dir")"
            found="$(media_version "$tarball" "$label")"
            if [ -n "$recorded" ] && [ -n "$found" ] && [ "$(normalize_tag "$recorded")" != "$(normalize_tag "$found")" ]; then
                echo -e "${RED}Error: ${extract_dir} holds the retained data of ${label} ${recorded}, but the media is ${found}. This installer deploys; it does not upgrade retained data (deployment contract L9, L157).${NC}" >&2
                exit 1
            fi
            echo -e "  ${BLUE}Only the retained runtime directories (etc/, data/, log/) of a previous installation are present:${NC} the release is restored around them."
            action="restore"
        elif [ "${NON_INTERACTIVE}" = "false" ]; then
            read -r -p "  Refresh the release files from the tarball (existing etc/, data/ and log/ are kept)? [y/N]: " choice < /dev/tty || choice=""
        else
            echo "  Non-interactive mode: using the existing directory."
        fi
        case "$choice" in
            [Yy]|[Yy][Ee][Ss]) action="refresh" ;;
        esac
        case "${action}" in
            refresh|restore)
                staging="$(mktemp -d "${SCRIPT_DIR}/.${label}-release.XXXXXX")"
                if ! tar -xzf "$tarball" -C "$staging"; then
                    rm -rf "$staging"
                    echo -e "${RED}Error: ${tarball} could not be unpacked.${NC}" >&2
                    exit 1
                fi
                if ! merge_release_tree "${staging}/${top_levels}" "$extract_dir"; then
                    rm -rf "$staging"
                    echo -e "${RED}Error: the ${label} release could not be merged into ${extract_dir}; the existing files were left as they are.${NC}" >&2
                    exit 1
                fi
                rm -rf "$staging"
                if [ "${action}" = "restore" ]; then
                    message="Release files restored; existing runtime files were not overwritten."
                else
                    message="Release files refreshed; existing runtime files were kept."
                fi
                echo -e "  ${GREEN}✓${NC} ${message}"
                ;;
            *)
                echo -e "  ${GREEN}✓${NC} Using existing directory."
                ;;
        esac
    else
        tar -xzf "$tarball" -C "$SCRIPT_DIR"
        EXTRACT_FRESH=true
        echo -e "  ${GREEN}✓${NC} Extracted to: ${extract_dir}"
    fi
    EXTRACT_RESULT="$extract_dir"
}

# =============================================================================
# Print mode info
# =============================================================================
echo -e "${BLUE}========================================${NC}"
echo -e "${BLUE}  OpenAN Offline Installer${NC}"
echo -e "${BLUE}========================================${NC}"
echo ""
if [ "${AUTO_DETECT}" = "true" ]; then
    echo -e "  Mode: ${YELLOW}auto-detect${NC} (no --reg/--orc specified)"
    echo -e "  Will search for available packages and install what's found."
else
    echo -e "  Install targets:"
    echo -e "    registry-center:       ${INSTALL_REGISTRY}"
    echo -e "    orchestration-center:  ${INSTALL_ORCHESTRATION}"
fi
echo -e "  sample agents:         ${START_SAMPLE}"
echo ""

# =============================================================================
# Step 1: Find tarballs
# =============================================================================
echo -e "${YELLOW}Step 1: Finding offline packages...${NC}"

REG_TARBALL=""
ORC_TARBALL=""

if [ "${AUTO_DETECT}" = "true" ]; then
    # Auto-detect mode: search for both tarballs, install what's found (ADR-022)
    REG_TARBALL=$(find_tarball "registry-center")
    ORC_TARBALL=$(find_tarball "orchestration-center")

    if [ -n "$REG_TARBALL" ]; then
        INSTALL_REGISTRY=true
        echo -e "  ${GREEN}✓${NC} Found: ${REG_TARBALL}"
    else
        echo -e "  ${YELLOW}⚠ registry-center tarball not found.${NC}"
    fi

    if [ -n "$ORC_TARBALL" ]; then
        INSTALL_ORCHESTRATION=true
        echo -e "  ${GREEN}✓${NC} Found: ${ORC_TARBALL}"
    else
        echo -e "  ${YELLOW}⚠ orchestration-center tarball not found.${NC}"
    fi

    if [ "${INSTALL_REGISTRY}" = "false" ] && [ "${INSTALL_ORCHESTRATION}" = "false" ]; then
        echo -e "${RED}Error: No offline packages found.${NC}"
        echo "       Searched: ${SCRIPT_DIR}/dist/registry-center-*.tar.gz"
        echo "       Searched: ${SCRIPT_DIR}/registry-center-*.tar.gz"
        echo "       Searched: ${SCRIPT_DIR}/dist/orchestration-center-*.tar.gz"
        echo "       Searched: ${SCRIPT_DIR}/orchestration-center-*.tar.gz"
        echo "       Please run pack.sh first to build offline packages."
        exit 1
    fi

    echo ""
    echo -e "  ${BLUE}Auto-detect result:${NC}"
    echo -e "    registry-center:       ${INSTALL_REGISTRY}"
    echo -e "    orchestration-center:  ${INSTALL_ORCHESTRATION}"
else
    if [ "${INSTALL_REGISTRY}" = "true" ]; then
        REG_TARBALL=$(find_tarball "registry-center")
        if [ -z "$REG_TARBALL" ]; then
            echo -e "${RED}Error: No registry-center tarball found.${NC}"
            echo "       Searched: ${SCRIPT_DIR}/dist/registry-center-*.tar.gz"
            echo "       Searched: ${SCRIPT_DIR}/registry-center-*.tar.gz"
            echo "       Please run pack.sh --reg first to build the offline package."
            exit 1
        fi
        echo -e "  ${GREEN}✓${NC} Found: ${REG_TARBALL}"
    fi

    if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
        ORC_TARBALL=$(find_tarball "orchestration-center")
        if [ -z "$ORC_TARBALL" ]; then
            echo -e "${RED}Error: No orchestration-center tarball found.${NC}"
            echo "       Searched: ${SCRIPT_DIR}/dist/orchestration-center-*.tar.gz"
            echo "       Searched: ${SCRIPT_DIR}/orchestration-center-*.tar.gz"
            echo "       Please run pack.sh --orc first to build the offline package."
            exit 1
        fi
        echo -e "  ${GREEN}✓${NC} Found: ${ORC_TARBALL}"
    fi
fi

# Every artifact that is about to be consumed is verified before anything is
# unpacked or installed (design section 1.9). The portal dist is optional
# media: it is consumed only when FRONTEND_TYPE=portal is configured.
if [ -n "$REG_TARBALL" ]; then
    verify_media_checksum "$REG_TARBALL" "registry-center"
fi
if [ -n "$ORC_TARBALL" ]; then
    verify_media_checksum "$ORC_TARBALL" "orchestration-center"
fi
PORTAL_TARBALL=""
if [ "$INSTALL_ORCHESTRATION" = "true" ]; then
    PORTAL_TARBALL=$(find_tarball "openan-portal-dist")
    if [ -n "$PORTAL_TARBALL" ]; then
        echo -e "  ${GREEN}✓${NC} Found: ${PORTAL_TARBALL}"
    else
        echo -e "  ${BLUE}ℹ openan-portal dist not found (openan-portal-dist-*.tar.gz); it is only needed for FRONTEND_TYPE=portal.${NC}"
    fi
fi
if [ -n "${REG_VERSION_FLAG}" ] && [ -z "$REG_TARBALL" ]; then
    echo "  --reg-version has nothing to compare in this run: no registry-center media is installed."
fi
if [ -n "${ORC_VERSION_FLAG}" ] && [ -z "$ORC_TARBALL" ]; then
    echo "  --orc-version has nothing to compare in this run: no orchestration-center media is installed."
fi

# --sample requires orchestration-center; warn and disable if not installing it.
# Checked after Step 1 because auto-detect mode resolves INSTALL_ORCHESTRATION there (ADR-022).
if [ "${START_SAMPLE}" = "true" ] && [ "${INSTALL_ORCHESTRATION}" = "false" ]; then
    echo -e "${YELLOW}  ⚠ --sample has no effect without --orc (sample requires orchestration-center).${NC}"
    START_SAMPLE=false
fi
echo ""

# =============================================================================
# Literal deployment configuration (never source/eval operator-controlled files)
# =============================================================================
CONFIG_WHITELIST="PROJECT_NAME PUBLIC_BIND PUBLIC_PORT PUBLIC_ENABLE_HTTPS PUBLIC_TLS_DIR FRONTEND_TYPE DATABASE_TYPE DATABASE_INTERNAL DB_HOST DB_PORT REGISTRY_DB_NAME REGISTRY_DB_USERNAME REGISTRY_DB_PASSWORD ORCH_DB_NAME ORCH_DB_USERNAME ORCH_DB_PASSWORD POSTGRES_PASSWORD MYSQL_ROOT_PASSWORD REGISTRY_ENABLE_HTTPS REGISTRY_VERIFY_CLIENT REGISTRY_TLS_DIR ORCH_ENABLE_HTTPS ORCH_VERIFY_CLIENT ORCH_TLS_DIR REGISTRY_HEALTHCHECK_HOST ORCH_HEALTHCHECK_HOST BACKEND_VERIFY_SERVER ORCH_CLIENT_VERIFY_SERVER REGISTRY_PROXY_TLS_DIR ORCH_PROXY_TLS_DIR REGISTRY_CLIENT_TLS_DIR REGISTRY_SIGN_ENABLED REGISTRY_SIGN_DIR REGISTRY_PUBLIC_BASE_URL REGISTRY_AUTH_MODE REGISTRY_CREDENTIAL_FILE REGISTRY_MODELS_FILE ORCH_MODELS_FILE REGISTRY_RUNTIME_ENV_FILE ORCH_RUNTIME_ENV_FILE AGENT_REGISTRY_URL REGISTRY_VERSION ORCHESTRATION_VERSION PORTAL_VERSION OC_ADMIN_INITIAL_PASSWORD REGISTRY_ACCESS_TOKEN INTEGRATION_TOKEN_HMAC_KEY INTEGRATION_FINGERPRINT_KEY"

declare -A CONFIG_VALUES=()
declare -A CONFIG_ORIGINS=()
declare -A CONFIG_DEFAULTS=(
    [PROJECT_NAME]="openan"
    [PUBLIC_BIND]="0.0.0.0"
    [PUBLIC_PORT]="443"
    [PUBLIC_ENABLE_HTTPS]="true"
    [PUBLIC_TLS_DIR]=""
    [FRONTEND_TYPE]="workflow-designer"
    [DATABASE_TYPE]="postgresql"
    [DATABASE_INTERNAL]="true"
    [DB_HOST]=""
    [DB_PORT]=""
    [REGISTRY_DB_NAME]="registry_center"
    [REGISTRY_DB_USERNAME]="registry"
    [REGISTRY_DB_PASSWORD]=""
    [ORCH_DB_NAME]="orchestration_center"
    [ORCH_DB_USERNAME]="orchestration"
    [ORCH_DB_PASSWORD]=""
    [POSTGRES_PASSWORD]=""
    [MYSQL_ROOT_PASSWORD]=""
    [REGISTRY_ENABLE_HTTPS]="false"
    [REGISTRY_VERIFY_CLIENT]="false"
    [REGISTRY_TLS_DIR]=""
    [ORCH_ENABLE_HTTPS]="false"
    [ORCH_VERIFY_CLIENT]="false"
    [ORCH_TLS_DIR]=""
    [REGISTRY_HEALTHCHECK_HOST]="127.0.0.1"
    [ORCH_HEALTHCHECK_HOST]="127.0.0.1"
    [BACKEND_VERIFY_SERVER]="true"
    [ORCH_CLIENT_VERIFY_SERVER]="true"
    [REGISTRY_PROXY_TLS_DIR]=""
    [ORCH_PROXY_TLS_DIR]=""
    [REGISTRY_CLIENT_TLS_DIR]=""
    [REGISTRY_SIGN_ENABLED]="true"
    [REGISTRY_SIGN_DIR]=""
    [REGISTRY_PUBLIC_BASE_URL]=""
    [REGISTRY_AUTH_MODE]="static_bearer"
    [REGISTRY_CREDENTIAL_FILE]=""
    [REGISTRY_MODELS_FILE]=""
    [ORCH_MODELS_FILE]=""
    [REGISTRY_RUNTIME_ENV_FILE]=""
    [ORCH_RUNTIME_ENV_FILE]=""
    [AGENT_REGISTRY_URL]=""
    [REGISTRY_VERSION]="v1.0.2"
    [ORCHESTRATION_VERSION]="v1.0.2"
    [PORTAL_VERSION]="v1.0.0"
    [OC_ADMIN_INITIAL_PASSWORD]=""
    [REGISTRY_ACCESS_TOKEN]=""
    [INTEGRATION_TOKEN_HMAC_KEY]=""
    [INTEGRATION_FINGERPRINT_KEY]=""
)

PARSED_VALUE=""
parse_literal_value() {
    local value="$1" state="unquoted" output="" ch
    local escaped=false token_started=false
    local i
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    for ((i = 0; i < ${#value}; i++)); do
        ch="${value:i:1}"
        if [ "${escaped}" = "true" ]; then
            escaped=false
            token_started=true
            if [ "${state}" = "double" ]; then
                case "$ch" in
                    '"'|'\'|'$'|'`') output+="$ch" ;;
                    *) output+="\\$ch" ;;
                esac
            else
                if [[ "$ch" == [[:space:]] || "$ch" == "#" ]]; then
                    echo -e "${RED}Error: whitespace and # in values must be quoted.${NC}" >&2
                    return 1
                fi
                output+="$ch"
            fi
            continue
        fi
        case "${state}" in
            single)
                if [ "$ch" = "'" ]; then state="unquoted"; else output+="$ch"; fi
                ;;
            double)
                case "$ch" in
                    '\') escaped=true ;;
                    '"') state="unquoted" ;;
                    *) output+="$ch" ;;
                esac
                ;;
            unquoted)
                case "$ch" in
                    '\') escaped=true; token_started=true ;;
                    "'") state="single"; token_started=true ;;
                    '"') state="double"; token_started=true ;;
                    '#'|[[:space:]])
                        echo -e "${RED}Error: inline comments are unsupported; quote whitespace/# in values.${NC}" >&2
                        return 1
                        ;;
                    *) output+="$ch"; token_started=true ;;
                esac
                ;;
        esac
    done
    if [ "${escaped}" = "true" ] || [ "${state}" != "unquoted" ]; then
        echo -e "${RED}Error: unterminated quote or escape in literal env value.${NC}" >&2
        return 1
    fi
    if [ "${token_started}" = "false" ]; then output=""; fi
    PARSED_VALUE="${output}"
}

# parse_env_file <path> <associative-array-name> <deployment|runtime>
parse_env_file() {
    local path="$1" destination_name="$2" domain="$3"
    local -n destination="${destination_name}"
    local line key raw number=0
    while IFS= read -r line || [ -n "$line" ]; do
        number=$((number + 1))
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [ -z "$line" ] && continue
        [[ "$line" == \#* ]] && continue
        if [[ ! "$line" =~ ^[A-Z][A-Z0-9_]*= ]]; then
            echo -e "${RED}Error: invalid key in ${path}:${number}; expected KEY=VALUE.${NC}" >&2
            return 1
        fi
        key="${line%%=*}"
        raw="${line#*=}"
        if [ "${destination[$key]+present}" = "present" ]; then
            echo -e "${RED}Error: duplicate key ${key} in ${path}:${number}.${NC}" >&2
            return 1
        fi
        if [ "${domain}" = "deployment" ]; then
            case " ${CONFIG_WHITELIST} " in
                *" ${key} "*) ;;
                *) echo -e "${RED}Error: unknown deployment key: ${key}${NC}" >&2; return 1 ;;
            esac
        fi
        parse_literal_value "$raw" || return 1
        destination[$key]="${PARSED_VALUE}"
    done < "$path"
}

if [[ "${CONFIG_FILE}" != /* ]]; then CONFIG_FILE="${PWD}/${CONFIG_FILE}"; fi
CONFIG_DIR="$(dirname "${CONFIG_FILE}")"
CONFIG_FILE_EXISTS=false
CONFIG_SOURCE="built-in defaults"
if [ -f "${CONFIG_FILE}" ]; then
    CONFIG_FILE_EXISTS=true
    CONFIG_SOURCE="config.env"
    parse_env_file "${CONFIG_FILE}" CONFIG_VALUES deployment
    for key in "${!CONFIG_VALUES[@]}"; do CONFIG_ORIGINS[$key]="config"; done
    if command -v stat >/dev/null 2>&1; then
        CONFIG_MODE="$(stat -c '%a' "${CONFIG_FILE}" 2>/dev/null || echo "")"
        if [ -n "${CONFIG_MODE}" ] && [ $((8#${CONFIG_MODE} & 077)) -ne 0 ]; then
            echo -e "${YELLOW}Warning: ${CONFIG_FILE} is group/other accessible; chmod 600 is recommended.${NC}"
        fi
    fi
elif [ "${CONFIG_FLAG}" = "true" ]; then
    echo -e "${RED}Error: explicit config file does not exist: ${CONFIG_FILE}${NC}" >&2
    exit 1
fi
for key in "${!CONFIG_DEFAULTS[@]}"; do
    if [ "${CONFIG_VALUES[$key]+present}" != "present" ]; then
        CONFIG_VALUES[$key]="${CONFIG_DEFAULTS[$key]}"
    fi
done
# Public listener and web entry (configure.py:223-226, 231-232): the bind
# address is an IPv4 literal, ports are 1..65535 and the frontend is one of the
# two supported entries.
is_ipv4_literal() {
    local address="$1" octet
    local -a octets=()
    [[ "${address}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r -a octets <<< "${address}"
    [ "${#octets[@]}" -eq 4 ] || return 1
    for octet in "${octets[@]}"; do
        [ "$((10#${octet}))" -le 255 ] || return 1
    done
    return 0
}
case "${CONFIG_VALUES[PUBLIC_ENABLE_HTTPS]}" in
    true|false) ;;
    *) echo -e "${RED}Error: PUBLIC_ENABLE_HTTPS must be true or false.${NC}" >&2; exit 1 ;;
esac
case "${CONFIG_VALUES[FRONTEND_TYPE]}" in
    portal|workflow-designer) ;;
    *) echo -e "${RED}Error: FRONTEND_TYPE supports portal/workflow-designer.${NC}" >&2; exit 1 ;;
esac
if ! is_ipv4_literal "${CONFIG_VALUES[PUBLIC_BIND]}"; then
    echo -e "${RED}Error: PUBLIC_BIND must be an IPv4 address such as 0.0.0.0 or 192.168.1.10.${NC}" >&2
    exit 1
fi
if [[ ! "${CONFIG_VALUES[PUBLIC_PORT]}" =~ ^[0-9]+$ ]] || [ "${CONFIG_VALUES[PUBLIC_PORT]}" -lt 1 ] || [ "${CONFIG_VALUES[PUBLIC_PORT]}" -gt 65535 ]; then
    echo -e "${RED}Error: Invalid PUBLIC_PORT (1-65535).${NC}" >&2
    exit 1
fi
PUBLIC_BIND="${CONFIG_VALUES[PUBLIC_BIND]}"
PUBLIC_PORT="${CONFIG_VALUES[PUBLIC_PORT]}"
PUBLIC_ENABLE_HTTPS="${CONFIG_VALUES[PUBLIC_ENABLE_HTTPS]}"
PORTAL_VERSION="${CONFIG_VALUES[PORTAL_VERSION]}"
# Registry-only has no OC backend/portal route. Reject only an explicitly
# configured portal choice; the default (workflow-designer) needs no change.
if [ "${INSTALL_REGISTRY}" = "true" ] && [ "${INSTALL_ORCHESTRATION}" = "false" ]; then
    if [ "${CONFIG_ORIGINS[FRONTEND_TYPE]:-}" = "config" ] && [ "${CONFIG_VALUES[FRONTEND_TYPE]}" = "portal" ]; then
        echo -e "${RED}Error: FRONTEND_TYPE=portal is unavailable for registry-only installation.${NC}" >&2
        exit 1
    fi
    CONFIG_VALUES[FRONTEND_TYPE]="workflow-designer"
fi

# refuse_missing_portal_media — FRONTEND_TYPE=portal was configured and the
# bundle carries no portal dist. Nothing has been unpacked when this is called.
refuse_missing_portal_media() {
    echo -e "${RED}Error: FRONTEND_TYPE=portal is configured but the offline bundle has no portal dist (openan-portal-dist-*.tar.gz in dist/ or beside install.sh).${NC}" >&2
    echo "       Pack it with './pack.sh --orc' (or --portal), transfer it, or set FRONTEND_TYPE=workflow-designer." >&2
    exit 1
}

# Media versions of this run (design section 1.9): always printed, asserted
# when a version flag or an explicit config.env value names a version.
if [ -n "$REG_TARBALL" ]; then
    assert_media_version "$REG_TARBALL" "registry-center" "$(expected_version REGISTRY_VERSION "${REG_VERSION_FLAG}")" "registry-center"
fi
if [ -n "$ORC_TARBALL" ]; then
    assert_media_version "$ORC_TARBALL" "orchestration-center" "$(expected_version ORCHESTRATION_VERSION "${ORC_VERSION_FLAG}")" "orchestration-center"
fi
# The portal dist that the web entry will use is media like the service
# tarballs: it is verified and its version asserted here, with them, before a
# secret is generated or anything is unpacked. A corrupted or incomplete
# portal dist used to be noticed only after both services had been extracted
# and configured (resolve_portal_media ran in Step 6). With
# FRONTEND_TYPE=workflow-designer the portal dist is not consumed and a
# damaged copy beside it does not refuse the installation.
if [ "${INSTALL_ORCHESTRATION}" = "true" ] && [ "${CONFIG_VALUES[FRONTEND_TYPE]}" = "portal" ]; then
    if [ -n "$PORTAL_TARBALL" ]; then
        verify_media_checksum "$PORTAL_TARBALL" "openan-portal dist"
        assert_media_version "$PORTAL_TARBALL" "openan-portal-dist" "$(expected_version PORTAL_VERSION "")" "openan-portal dist"
    elif [ "${CONFIG_ORIGINS[FRONTEND_TYPE]:-}" = "config" ]; then
        refuse_missing_portal_media
    fi
fi

NON_INTERACTIVE=false
if [ ! -t 0 ] || [ ! -t 1 ]; then NON_INTERACTIVE=true; fi
if [ "${NON_INTERACTIVE}" = "true" ] && [ "${CONFIG_FILE_EXISTS}" = "false" ]; then
    echo -e "  ${BLUE}No config.env and no TTY: using defaults; prompts are skipped.${NC}"
fi

case "${CONFIG_VALUES[DATABASE_TYPE]}" in
    mysql|postgresql) ;;
    *) echo -e "${RED}Error: DATABASE_TYPE supports mysql/postgresql.${NC}" >&2; exit 1 ;;
esac
case "${CONFIG_VALUES[DATABASE_INTERNAL]}" in
    true|false) ;;
    *) echo -e "${RED}Error: DATABASE_INTERNAL must be true or false.${NC}" >&2; exit 1 ;;
esac
if [[ ! "${CONFIG_VALUES[PROJECT_NAME]}" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
    echo -e "${RED}Error: invalid PROJECT_NAME.${NC}" >&2
    exit 1
fi
DATABASE_TYPE="${CONFIG_VALUES[DATABASE_TYPE]}"
DATABASE_INTERNAL="${CONFIG_VALUES[DATABASE_INTERNAL]}"
if [ -z "${CONFIG_VALUES[DB_PORT]}" ]; then
    if [ "${DATABASE_TYPE}" = "postgresql" ]; then CONFIG_VALUES[DB_PORT]="5432"; else CONFIG_VALUES[DB_PORT]="3306"; fi
fi
if [[ ! "${CONFIG_VALUES[DB_PORT]}" =~ ^[0-9]+$ ]] || [ "${CONFIG_VALUES[DB_PORT]}" -lt 1 ] || [ "${CONFIG_VALUES[DB_PORT]}" -gt 65535 ]; then
    echo -e "${RED}Error: invalid DB_PORT.${NC}" >&2
    exit 1
fi
DB_PORT="${CONFIG_VALUES[DB_PORT]}"
if [ "${DATABASE_INTERNAL}" = "true" ]; then
    CONFIG_VALUES[DB_HOST]="127.0.0.1"
fi
DB_HOST="${CONFIG_VALUES[DB_HOST]}"
if [ -z "${DB_HOST}" ]; then
    echo -e "${RED}Error: external SQL requires DB_HOST (127.0.0.1 is valid for a local external DB).${NC}" >&2
    exit 1
fi
DB_IDENTITY_KEYS=()
[ "${INSTALL_REGISTRY}" = "true" ] && DB_IDENTITY_KEYS+=(REGISTRY_DB_NAME REGISTRY_DB_USERNAME)
[ "${INSTALL_ORCHESTRATION}" = "true" ] && DB_IDENTITY_KEYS+=(ORCH_DB_NAME ORCH_DB_USERNAME)
for key in "${DB_IDENTITY_KEYS[@]}"; do
    if [[ ! "${CONFIG_VALUES[$key]}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        echo -e "${RED}Error: invalid SQL identifier in ${key}.${NC}" >&2
        exit 1
    fi
done
if [ "${INSTALL_REGISTRY}" = "true" ] && [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    if [ "${CONFIG_VALUES[REGISTRY_DB_NAME]}" = "${CONFIG_VALUES[ORCH_DB_NAME]}" ]; then
        echo -e "${RED}Error: registry and orchestration require distinct databases.${NC}" >&2
        exit 1
    fi
    if [ "${DATABASE_INTERNAL}" = "true" ] && [ "${CONFIG_VALUES[REGISTRY_DB_USERNAME]}" = "${CONFIG_VALUES[ORCH_DB_USERNAME]}" ]; then
        echo -e "${RED}Error: internal SQL requires distinct application users.${NC}" >&2
        exit 1
    fi
fi
REGISTRY_DB_NAME="${CONFIG_VALUES[REGISTRY_DB_NAME]}"
REGISTRY_DB_USERNAME="${CONFIG_VALUES[REGISTRY_DB_USERNAME]}"
ORCH_DB_NAME="${CONFIG_VALUES[ORCH_DB_NAME]}"
ORCH_DB_USERNAME="${CONFIG_VALUES[ORCH_DB_USERNAME]}"

resolve_config_path() {
    if [ -z "$1" ]; then
        printf '\n'
        return 0
    fi
    case "$1" in
        /*) printf '%s\n' "$1" ;;
        *) printf '%s/%s\n' "${CONFIG_DIR}" "$1" ;;
    esac
}

# =============================================================================
# Phase 2 inputs: authentication, signing and model files. Key names and the
# allowed values follow containerized/offline-install-compose/scripts/configure.py:270-285.
# =============================================================================
case "${CONFIG_VALUES[REGISTRY_SIGN_ENABLED]}" in
    true|false) ;;
    *) echo -e "${RED}Error: REGISTRY_SIGN_ENABLED must be true or false.${NC}" >&2; exit 1 ;;
esac
case "${CONFIG_VALUES[REGISTRY_AUTH_MODE]}" in
    static_bearer|oauth2_jwt|oauth2_introspection) ;;
    *) echo -e "${RED}Error: REGISTRY_AUTH_MODE must be a built-in Bearer authentication mode (static_bearer, oauth2_jwt or oauth2_introspection).${NC}" >&2; exit 1 ;;
esac
case "${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}" in
    true|false) ;;
    *) echo -e "${RED}Error: ORCH_CLIENT_VERIFY_SERVER must be true or false.${NC}" >&2; exit 1 ;;
esac
REGISTRY_SIGN_ENABLED="${CONFIG_VALUES[REGISTRY_SIGN_ENABLED]}"
REGISTRY_AUTH_MODE="${CONFIG_VALUES[REGISTRY_AUTH_MODE]}"
if [ -z "${CONFIG_VALUES[REGISTRY_CREDENTIAL_FILE]}" ]; then
    CONFIG_VALUES[REGISTRY_CREDENTIAL_FILE]="./integration_credentials.conf"
fi
REGISTRY_CREDENTIAL_SOURCE="$(resolve_config_path "${CONFIG_VALUES[REGISTRY_CREDENTIAL_FILE]}")"
# registry.public.base_url (REGISTRY_REGISTRY_PUBLIC_BASE_URL) is appended to
# signed AgentCards as "<base>/rest/v1/registry-center/keys", with the public
# HTTP(S) URL rules of agent_registry/signature/public_address.py.
REGISTRY_PUBLIC_BASE_URL="${CONFIG_VALUES[REGISTRY_PUBLIC_BASE_URL]}"
if [ -n "${REGISTRY_PUBLIC_BASE_URL}" ]; then
    if [[ ! "${REGISTRY_PUBLIC_BASE_URL}" =~ ^https?://[^/@[:space:]#?]+(/[^[:space:]#?]*)?$ ]]; then
        echo -e "${RED}Error: REGISTRY_PUBLIC_BASE_URL must be a public http:// or https:// base URL without credentials, query or fragment.${NC}" >&2
        exit 1
    fi
    case "${REGISTRY_PUBLIC_BASE_URL}" in
        http://*)
            echo -e "  ${YELLOW}⚠ REGISTRY_PUBLIC_BASE_URL uses http://: registry-center omits the jku header for an HTTP base, so consumers must pre-provision the trusted signing key.${NC}"
            ;;
        *)
            if [[ ! "${REGISTRY_PUBLIC_BASE_URL#*://}" =~ / ]]; then
                echo "  This installer publishes the JWKS through nginx under the /registry/ prefix. A base URL"
                echo "  without that path only works behind a proxy that routes /rest/v1/registry-center/keys to registry-center."
            fi
            ;;
    esac
fi
# validate_tls_config — static checks of the TLS matrix that need no material:
# the booleans (configure.py:218-220) and "verify_client requires HTTPS"
# (configure.py:254-256). Keys of a component that is not installed are not
# consumed and therefore not checked.
# --- Sample Agents Interactive Prompt ---
# Asked here, before any TLS material is generated: a "yes" then takes the
# same path as --sample below, which turns on the HTTPS of the
# orchestration-center backend that the sample agents need. Asked in Step 7
# it came after that material was generated, and the agents then failed with
# "declares HTTPS but TLS certificate/key is missing". The chat model is
# still configured later in this run, before the services start.
if [ "${INSTALL_ORCHESTRATION}" = "true" ] && [ "${START_SAMPLE}" = "false" ] && [ "${NON_INTERACTIVE}" = "false" ]; then
    echo ""
    echo -e "  ${YELLOW}Sample agents server provides demo agents for testing (the addresses are those of the sample agent cards).${NC}"
    read -r -p "        Start sample agents server? [y/N]: " START_SAMPLE_INPUT < /dev/tty || START_SAMPLE_INPUT=""
    case "${START_SAMPLE_INPUT}" in
        [yY]|[yY][eE][sS])
            START_SAMPLE=true
            echo -e "  ${GREEN}✓${NC} Sample agents server will be started."
            ;;
        *)
            echo -e "  ${YELLOW}⚠ Sample agents server will not be started.${NC}"
            ;;
    esac
fi

# The sample agents (--sample, or the prompt above) serve HTTPS with the
# certificate of
# orchestration-center and cannot start without it: their cards declare https
# URLs and host_agent/service.py takes the key pair from etc/ssl. --sample
# therefore turns the HTTPS of the orchestration-center backend on. The public
# entry and registry-center are unchanged.
if [ "${START_SAMPLE}" = "true" ] && [ "${CONFIG_VALUES[ORCH_ENABLE_HTTPS]}" != "true" ]; then
    CONFIG_VALUES[ORCH_ENABLE_HTTPS]="true"
    echo -e "${BLUE}[INFO] The sample agents need the TLS certificate of orchestration-center;${NC}"
    echo "       ORCH_ENABLE_HTTPS is turned on for the orchestration-center backend."
fi

validate_tls_config() {
    local key role host
    local -a roles=()
    for key in REGISTRY_ENABLE_HTTPS REGISTRY_VERIFY_CLIENT ORCH_ENABLE_HTTPS ORCH_VERIFY_CLIENT BACKEND_VERIFY_SERVER; do
        case "${CONFIG_VALUES[$key]}" in
            true|false) ;;
            *) echo -e "${RED}Error: ${key} must be true or false.${NC}" >&2; return 1 ;;
        esac
    done
    [ "${INSTALL_REGISTRY}" = "true" ] && roles+=(REGISTRY)
    [ "${INSTALL_ORCHESTRATION}" = "true" ] && roles+=(ORCH)
    for role in "${roles[@]}"; do
        if [ "${CONFIG_VALUES[${role}_VERIFY_CLIENT]}" = "true" ] && [ "${CONFIG_VALUES[${role}_ENABLE_HTTPS]}" != "true" ]; then
            echo -e "${RED}Error: ${role}_VERIFY_CLIENT requires HTTPS (${role}_ENABLE_HTTPS=true).${NC}" >&2
            return 1
        fi
        # The local probe always verifies the certificate (compose README:103)
        # and the service listens on 127.0.0.1 only: the probe host must be
        # 127.0.0.1 or a DNS name this host maps to it (checked when TLS is staged).
        host="${CONFIG_VALUES[${role}_HEALTHCHECK_HOST]}"
        if [[ "${host}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && [ "${host}" != "127.0.0.1" ]; then
            echo -e "${RED}Error: ${role}_HEALTHCHECK_HOST must be 127.0.0.1 (the service listens on 127.0.0.1 only) or a DNS name that resolves to it: ${host}${NC}" >&2
            return 1
        fi
        if [ "${host}" != "127.0.0.1" ] \
            && [[ ! "${host}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]; then
            echo -e "${RED}Error: ${role}_HEALTHCHECK_HOST must be 127.0.0.1 or a DNS name that resolves to 127.0.0.1 on this host: ${host}${NC}" >&2
            return 1
        fi
    done
    return 0
}

# Effective schemes of the managed OC values, taken from what this installer
# renders. Each backend protocol follows its own ENABLE_HTTPS key (Phase 3);
# the public scheme follows PUBLIC_ENABLE_HTTPS (configure.py:289, the Cookie
# Secure flag of deployment contract L142).
PUBLIC_SCHEME="https"
REGISTRY_SCHEME="http"
ORCH_SCHEME="http"
if [ "${CONFIG_VALUES[REGISTRY_ENABLE_HTTPS]}" = "true" ]; then REGISTRY_SCHEME="https"; fi
if [ "${CONFIG_VALUES[ORCH_ENABLE_HTTPS]}" = "true" ]; then ORCH_SCHEME="https"; fi
if [ "${PUBLIC_ENABLE_HTTPS}" != "true" ]; then
    PUBLIC_SCHEME="http"
    echo -e "  ${YELLOW}⚠ PUBLIC_ENABLE_HTTPS=false: the public entry is plain HTTP, for trusted networks or demonstrations only; credentials travel unencrypted (deployment contract L130, L140).${NC}"
fi
validate_tls_config || exit 1

declare -A REGISTRY_PRIVATE=()
declare -A ORCH_PRIVATE=()
validate_runtime_value() {
    local key="$1" value="$2"
    if [[ ! "$value" =~ ^[[:print:]]*$ ]] || [[ "$value" =~ [[:space:]#\%\"\'\\] ]]; then
        echo -e "${RED}Error: ${key} is outside the runtime safe subset (no whitespace, #, %, quotes, or backslash).${NC}" >&2
        return 1
    fi
}

load_private_env() {
    local role="$1" file="$2" destination_name="$3"
    local -n private_values="${destination_name}"
    local key
    [ -z "$file" ] && return 0
    if [ ! -f "$file" ]; then
        echo -e "${RED}Error: ${role} private env file not found: ${file}${NC}" >&2
        return 1
    fi
    parse_env_file "$file" "$destination_name" runtime
    for key in "${!private_values[@]}"; do
        case "$key" in
            DB_*|MYSQL_*|POSTGRES_*|POSTGRESQL_*|REGISTRY_MYSQL_*|REGISTRY_POSTGRESQL_*|ORCH_MYSQL_*|ORCH_POSTGRESQL_*|REGISTRY_SSL_*|ORCH_SSL_*|PORT|ENABLE_HTTPS|APP_HOME|DATABASE_CONFIG_DIR|PG_CONNECT_TIMEOUT|REGISTRY_PERSISTENCE_MODE|ORCH_PERSISTENCE_MODE|PERSISTENCE_MODE)
                echo -e "${RED}Error: ${role} runtime env overrides managed key: ${key}${NC}" >&2
                return 1
                ;;
        esac
        if [ "${role}" = "REGISTRY" ]; then
            case "$key" in
                REGISTRY_IP|REGISTRY_PORT|REGISTRY_ENABLE_HTTPS|REGISTRY_VERIFY_CLIENT|REGISTRY_FORWARDED_ALLOW_IPS|REGISTRY_HEALTHCHECK_HOST|REGISTRY_HEALTHCHECK_CLIENT_CERT|REGISTRY_HEALTHCHECK_CLIENT_KEY|REGISTRY_REGISTRY_SIGN_ENABLED|REGISTRY_REGISTRY_PUBLIC_BASE_URL|REGISTRY_STARTUP_STRICT_IDENTITY|REGISTRY_OWNER_IDENTITY_MODE|REGISTRY_INTEGRATION_ENABLED|REGISTRY_INTEGRATION_AUTH_MODE|REGISTRY_JWK_CERT_PATH|REGISTRY_JWK_PRIVATE_KEY_PATH|REGISTRY_JWK_PRIVATE_KEY_PASSWORD|REGISTRY_USE_VECTORDB|REGISTRY_SIGNATURE_VALIDATION_ENABLED|REGISTRY_AGENT_APPROVAL_ENABLED|LLM_CONFIG_FILE)
                    echo -e "${RED}Error: REGISTRY runtime env overrides managed key: ${key}${NC}" >&2
                    return 1
                    ;;
            esac
        else
            case "$key" in
                ORCH_IP|ORCH_PORT|ORCH_ENABLE_HTTPS|ORCH_VERIFY_CLIENT|ORCH_FORWARDED_ALLOW_IPS|ORCH_HEALTHCHECK_HOST|ORCH_HEALTHCHECK_CLIENT_CERT|ORCH_HEALTHCHECK_CLIENT_KEY|ORCH_CLIENT_VERIFY_SERVER|AGENT_REGISTRY_URL|REGISTRY_CA_FILE|REGISTRY_CLIENT_CERT|REGISTRY_CLIENT_KEY|ORCH_EXTERNAL_AUTH_MODE|ORCH_PUBLIC_SCHEME|LLM_CONFIG_FILE)
                    echo -e "${RED}Error: ORCH runtime env overrides managed key: ${key}${NC}" >&2
                    return 1
                    ;;
            esac
        fi
        validate_runtime_value "${key}" "${private_values[$key]}" || return 1
    done
}
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    load_private_env REGISTRY "$(resolve_config_path "${CONFIG_VALUES[REGISTRY_RUNTIME_ENV_FILE]}")" REGISTRY_PRIVATE
fi
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    load_private_env ORCH "$(resolve_config_path "${CONFIG_VALUES[ORCH_RUNTIME_ENV_FILE]}")" ORCH_PRIVATE
fi

random_chars() {
    local alphabet="$1" wanted="$2" result="" chunk
    while [ "${#result}" -lt "$wanted" ]; do
        chunk="$(LC_ALL=C tr -dc "$alphabet" < /dev/urandom | head -c "$wanted" || true)"
        result+="$chunk"
    done
    printf '%s' "${result:0:wanted}"
}
validate_secret() {
    local key="$1" value="$2"
    # 8..256 characters: OC rejects a longer initial admin password
    # (orchestrate/server/security_preflight.py:65); the class quotas exceed the
    # two-of-four rule of both services' password_util and of the signing key.
    if [ "${#value}" -lt 8 ] || [ "${#value}" -gt 256 ] || [[ ! "$value" =~ [A-Z] ]] || [[ ! "$value" =~ [a-z] ]] || [[ ! "$value" =~ [0-9] ]]; then
        echo -e "${RED}Error: ${key} must be 8-256 characters and contain uppercase, lowercase, and digits.${NC}" >&2
        return 1
    fi
    if [[ ! "$value" =~ ^[[:print:]]+$ ]] || [[ "$value" =~ [[:space:]#\%\"\'\\] ]]; then
        echo -e "${RED}Error: ${key} is outside the runtime safe subset (no whitespace, #, %, quotes, or backslash).${NC}" >&2
        return 1
    fi
}
generate_secret() {
    local upper lower digits rest secret
    upper="$(random_chars 'A-Z' 12)"
    lower="$(random_chars 'a-z' 12)"
    digits="$(random_chars '0-9' 12)"
    rest="$(random_chars 'A-Za-z0-9' 12)"
    secret="${upper}${lower}${digits}${rest}"
    validate_secret "generated secret" "$secret" || return 1
    printf '%s' "$secret"
}

declare -A CONFIG_UPDATES=()
declare -A SECRET_VALUES=()
provide_missing_secret() {
    local key="$1" candidate input origin
    candidate="$(generate_secret)" || return 1
    input="${candidate}"
    origin="generated"
    if [ "${NON_INTERACTIVE}" = "false" ]; then
        while true; do
            input=""
            read -r -s -p "Enter ${key} (hidden; Enter saves a generated random secret): " input < /dev/tty || input=""
            echo
            if [ -z "${input}" ]; then
                input="${candidate}"
                origin="generated"
            else
                origin="interactive"
            fi
            if validate_secret "${key}" "${input}"; then
                break
            fi
            echo -e "  ${YELLOW}Re-enter ${key}, or press Enter to use the random default.${NC}"
        done
    fi
    CONFIG_VALUES[$key]="${input}"
    CONFIG_ORIGINS[$key]="${origin}"
    CONFIG_UPDATES[$key]="${input}"
}
ensure_db_secret() {
    local key="$1"
    if [ -z "${CONFIG_VALUES[$key]}" ]; then
        if [ "${DATABASE_INTERNAL}" != "true" ]; then
            echo -e "${RED}Error: ${key} is required. External SQL credentials must be supplied in config.env.${NC}" >&2
            return 1
        fi
        provide_missing_secret "$key"
    fi
    validate_secret "$key" "${CONFIG_VALUES[$key]}"
    SECRET_VALUES[$key]="${CONFIG_VALUES[$key]}"
}
ensure_private_secret() {
    local key="$1" private_name="$2"
    local -n private_values="${private_name}"
    # An explicit non-empty config value wins; an empty value has no secret to
    # override a usable private-env value and therefore falls through.
    if [ "${CONFIG_ORIGINS[$key]:-}" = "config" ] && [ -n "${CONFIG_VALUES[$key]}" ]; then
        if [ "${private_values[$key]+present}" = "present" ] && [ "${private_values[$key]}" != "${CONFIG_VALUES[$key]}" ]; then
            echo -e "${YELLOW}Warning: ${key} differs between config.env and private env; config.env wins.${NC}"
        fi
        SECRET_VALUES[$key]="${CONFIG_VALUES[$key]}"
    elif [ -n "${private_values[$key]:-}" ]; then
        # Accepted private-env secrets join the same stable config.env snapshot
        # as generated values; subsequent reinstalls therefore have one source.
        SECRET_VALUES[$key]="${private_values[$key]}"
        CONFIG_VALUES[$key]="${private_values[$key]}"
        CONFIG_ORIGINS[$key]="private"
        CONFIG_UPDATES[$key]="${private_values[$key]}"
    elif [ "${DATABASE_INTERNAL}" = "true" ]; then
        provide_missing_secret "$key"
        SECRET_VALUES[$key]="${CONFIG_VALUES[$key]}"
    else
        echo -e "${RED}Error: ${key} is required in config.env or the service private env file when DATABASE_INTERNAL=false.${NC}" >&2
        return 1
    fi
    validate_secret "$key" "${SECRET_VALUES[$key]}"
}
if [ "${INSTALL_REGISTRY}" = "true" ]; then ensure_db_secret REGISTRY_DB_PASSWORD; fi
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then ensure_db_secret ORCH_DB_PASSWORD; fi
if [ "${DATABASE_INTERNAL}" = "true" ]; then
    if [ "${DATABASE_TYPE}" = "postgresql" ]; then ensure_db_secret POSTGRES_PASSWORD; else ensure_db_secret MYSQL_ROOT_PASSWORD; fi
fi
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    ensure_private_secret INTEGRATION_TOKEN_HMAC_KEY REGISTRY_PRIVATE
    ensure_private_secret INTEGRATION_FINGERPRINT_KEY REGISTRY_PRIVATE
fi
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    ensure_private_secret OC_ADMIN_INITIAL_PASSWORD ORCH_PRIVATE
    ensure_private_secret REGISTRY_ACCESS_TOKEN ORCH_PRIVATE
fi
REGISTRY_DB_PASSWORD="${SECRET_VALUES[REGISTRY_DB_PASSWORD]:-}"
ORCH_DB_PASSWORD="${SECRET_VALUES[ORCH_DB_PASSWORD]:-}"
POSTGRES_PASSWORD="${SECRET_VALUES[POSTGRES_PASSWORD]:-}"
MYSQL_ROOT_PASSWORD="${SECRET_VALUES[MYSQL_ROOT_PASSWORD]:-}"

# ---- Phase 2: pairing token for registry-center's static Bearer credential ----
# registry-center serves token identity only with an enabled credential
# (agent_registry/integration/authn.py:192-194), so a registry-only run needs
# the pairing token as well whenever the operator supplied no credential file.
# The token itself never reaches a log; only its HMAC digest is persisted.
REGISTRY_ACCESS_TOKEN_VALUE=""
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    REGISTRY_HMAC_KEY="${SECRET_VALUES[INTEGRATION_TOKEN_HMAC_KEY]}"
else
    # An external registry-center is not provisioned here: its key comes from config.env.
    REGISTRY_HMAC_KEY="${CONFIG_VALUES[INTEGRATION_TOKEN_HMAC_KEY]}"
fi
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    REGISTRY_ACCESS_TOKEN_VALUE="${SECRET_VALUES[REGISTRY_ACCESS_TOKEN]}"
    if [ "${INSTALL_REGISTRY}" = "false" ] && [ "${REGISTRY_AUTH_MODE}" = "static_bearer" ]; then
        if [ -z "${REGISTRY_HMAC_KEY}" ] || [ ! -f "${REGISTRY_CREDENTIAL_SOURCE}" ]; then
            echo -e "${RED}Error: installing orchestration-center against an external registry-center in static_bearer mode requires that registry's INTEGRATION_TOKEN_HMAC_KEY and its REGISTRY_CREDENTIAL_FILE (${REGISTRY_CREDENTIAL_SOURCE}) in config.env: REGISTRY_ACCESS_TOKEN must be verified as provisioned before orchestration-center starts.${NC}" >&2
            exit 1
        fi
    fi
elif [ "${INSTALL_REGISTRY}" = "true" ] && [ "${REGISTRY_AUTH_MODE}" = "static_bearer" ] && [ ! -f "${REGISTRY_CREDENTIAL_SOURCE}" ]; then
    if [ -n "${CONFIG_VALUES[REGISTRY_ACCESS_TOKEN]}" ]; then
        validate_secret REGISTRY_ACCESS_TOKEN "${CONFIG_VALUES[REGISTRY_ACCESS_TOKEN]}"
        SECRET_VALUES[REGISTRY_ACCESS_TOKEN]="${CONFIG_VALUES[REGISTRY_ACCESS_TOKEN]}"
    elif [ "${DATABASE_INTERNAL}" = "true" ]; then
        provide_missing_secret REGISTRY_ACCESS_TOKEN
        SECRET_VALUES[REGISTRY_ACCESS_TOKEN]="${CONFIG_VALUES[REGISTRY_ACCESS_TOKEN]}"
    else
        echo -e "${RED}Error: registry-only installation without ${REGISTRY_CREDENTIAL_SOURCE} needs REGISTRY_ACCESS_TOKEN in config.env: registry-center token identity requires at least one provisioned credential.${NC}" >&2
        exit 1
    fi
    REGISTRY_ACCESS_TOKEN_VALUE="${SECRET_VALUES[REGISTRY_ACCESS_TOKEN]}"
fi

persist_config_updates() {
    [ "${#CONFIG_UPDATES[@]}" -eq 0 ] && return 0
    local tmp key line trimmed
    mkdir -p "${CONFIG_DIR}"
    tmp="$(mktemp "${CONFIG_FILE}.tmp.XXXXXX")"
    chmod 600 "$tmp"
    declare -A seen=()
    if [ -f "${CONFIG_FILE}" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            key=""
            trimmed="${line#"${line%%[![:space:]]*}"}"
            if [[ "$trimmed" =~ ^[A-Z][A-Z0-9_]*= ]]; then key="${trimmed%%=*}"; fi
            if [ -n "$key" ] && [ "${CONFIG_UPDATES[$key]+present}" = "present" ]; then
                printf '%s=%s\n' "$key" "${CONFIG_UPDATES[$key]}" >> "$tmp"
                seen[$key]=true
            else
                printf '%s\n' "$line" >> "$tmp"
            fi
        done < "${CONFIG_FILE}"
    fi
    for key in "${!CONFIG_UPDATES[@]}"; do
        if [ "${seen[$key]+present}" != "present" ]; then
            printf '%s=%s\n' "$key" "${CONFIG_UPDATES[$key]}" >> "$tmp"
        fi
    done
    chmod 600 "$tmp"
    mv -f "$tmp" "${CONFIG_FILE}"
    CONFIG_FILE_EXISTS=true
    echo -e "  ${GREEN}✓${NC} Generated/accepted secrets persisted to ${CONFIG_FILE} (0600)."
}
persist_config_updates

if [ -z "${CERT_PASSWORD}" ]; then
    CERT_PASSWORD="$(generate_secret)"
    CERT_PASSWORD_SOURCE="generated"
else
    validate_secret CERT_PASSWORD "${CERT_PASSWORD}"
    CERT_PASSWORD_SOURCE="environment"
fi

# =============================================================================
# Step 2: Extract tarballs
# =============================================================================
echo -e "${YELLOW}Step 2: Extracting packages...${NC}"

REG_ROOT_DIR=""
ORC_ROOT_DIR=""
REG_FRESH_EXTRACT=false

if [ "${INSTALL_REGISTRY}" = "true" ]; then
    extract_tarball "$REG_TARBALL" "registry-center"
    REG_ROOT_DIR="$EXTRACT_RESULT"
    REG_FRESH_EXTRACT="$EXTRACT_FRESH"
fi

if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    extract_tarball "$ORC_TARBALL" "orchestration-center"
    ORC_ROOT_DIR="$EXTRACT_RESULT"
fi

# Retained-data reinstall signal (design section 1.11): the install marker of
# an existing tree together with the config.env it was installed with. It is
# checked right after extraction, before the database or any service is
# touched.
REINSTALL_DETECTED=false
REINSTALL_WITHOUT_CONFIG=""
if [ "${INSTALL_REGISTRY}" = "true" ]; then detect_reinstall "${REG_ROOT_DIR}" registry-center; fi
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then detect_reinstall "${ORC_ROOT_DIR}" orchestration-center; fi
if [ -n "${REINSTALL_WITHOUT_CONFIG}" ]; then
    echo -e "  ${YELLOW}⚠ Retained installation data found for${REINSTALL_WITHOUT_CONFIG}, but ${CONFIG_FILE} did not exist when this run started.${NC}"
    echo "       Secrets that were not entered at a prompt or taken from a private env file have been generated anew"
    echo "       and written to ${CONFIG_FILE}: those values do not match the retained SQL accounts, the"
    echo "       orchestration-center admin or the signing keys."
    if [ "${NON_INTERACTIVE}" = "true" ]; then
        # Nothing can supply the original secrets without a TTY: the retained
        # data could not be reused. Leave the trees as they were, including
        # the absence of config.env, and stop before anything else is touched.
        rm -f "${CONFIG_FILE}"
        echo -e "${RED}Error: non-interactive reinstall over retained data requires the original config.env.${NC}" >&2
        echo "       Restore it (or pass --config <path>) and re-run; to start from scratch instead, run" >&2
        echo "       ./uninstall.sh --purge first. The config.env generated by this run was removed again." >&2
        exit 1
    fi
    echo "       If the original values were not just entered, stop with Ctrl+C, restore the original config.env"
    echo "       and re-run; the retained data cannot be reused with generated secrets."
fi

# Managed runtime files of the (possibly versioned) service directories.
REG_RUNTIME_ENV="${REG_ROOT_DIR}/etc/conf/openan-runtime.env"
ORC_RUNTIME_ENV="${ORC_ROOT_DIR}/etc/conf/openan-runtime.env"
REG_VENV_DIR="${REG_ROOT_DIR}/venv"
ORC_VENV_DIR="${ORC_ROOT_DIR}/venv"
# A bundled database is ordered before the application units by name only
# (After=); the offline database itself is started by this script, so after a
# reboot install.sh must be re-run before the units can connect.
DB_SYSTEMD_UNIT=""
if [ "${DATABASE_INTERNAL}" = "true" ]; then
    if [ "${DATABASE_TYPE}" = "postgresql" ]; then DB_SYSTEMD_UNIT="postgresql.service"; else DB_SYSTEMD_UNIT="mysqld.service"; fi
fi
echo ""

# =============================================================================
# Step 3: Detect architecture and verify bundles
# =============================================================================
echo -e "${YELLOW}Step 3: Detecting system architecture...${NC}"

RAW_ARCH="$(uname -m)"
case "$RAW_ARCH" in
    x86_64|amd64)
        NORMALIZED_ARCH="x86_64"
        ;;
    aarch64|arm64)
        NORMALIZED_ARCH="aarch64"
        ;;
    *)
        echo -e "${RED}Error: Unsupported architecture '${RAW_ARCH}'. Supported: x86_64, aarch64.${NC}"
        exit 1
        ;;
esac
echo -e "  ${GREEN}✓${NC} Detected: ${RAW_ARCH} → ${NORMALIZED_ARCH}"

# Verify wheels exist for detected architecture in each component
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    REG_WHEELS_DIR=$(find_wheels_dir "$REG_ROOT_DIR") || {
        echo -e "${RED}Error: Wheels directory not found in ${REG_ROOT_DIR}${NC}"
        exit 1
    }
    REG_ARCH_WHEELS=$(find "$REG_WHEELS_DIR" -name "*.whl" 2>/dev/null | grep -i "$NORMALIZED_ARCH" | head -1)
    if [ -z "$REG_ARCH_WHEELS" ]; then
        echo -e "${RED}Error: No wheels found for architecture '${NORMALIZED_ARCH}' in ${REG_WHEELS_DIR}.${NC}"
        exit 1
    fi
    REG_WHEEL_COUNT=$(find "$REG_WHEELS_DIR" -name "*.whl" 2>/dev/null | wc -l)
    echo -e "  ${GREEN}✓${NC} registry-center: ${REG_WHEEL_COUNT} wheels (${NORMALIZED_ARCH} confirmed)"
fi

if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    ORC_WHEELS_DIR=$(find_wheels_dir "$ORC_ROOT_DIR") || {
        echo -e "${RED}Error: Wheels directory not found in ${ORC_ROOT_DIR}${NC}"
        exit 1
    }
    ORC_ARCH_WHEELS=$(find "$ORC_WHEELS_DIR" -name "*.whl" 2>/dev/null | grep -i "$NORMALIZED_ARCH" | head -1)
    if [ -z "$ORC_ARCH_WHEELS" ]; then
        echo -e "${RED}Error: No wheels found for architecture '${NORMALIZED_ARCH}' in ${ORC_WHEELS_DIR}.${NC}"
        exit 1
    fi
    ORC_WHEEL_COUNT=$(find "$ORC_WHEELS_DIR" -name "*.whl" 2>/dev/null | wc -l)
    echo -e "  ${GREEN}✓${NC} orchestration-center: ${ORC_WHEEL_COUNT} wheels (${NORMALIZED_ARCH} confirmed)"

    # Check npm cache
    ORC_NPM_CACHE_DIR="${ORC_ROOT_DIR}/vendor/npm-cache"
    if [ -d "${ORC_ROOT_DIR}/workflow-designer" ] && [ ! -d "$ORC_NPM_CACHE_DIR" ]; then
        echo -e "  ${YELLOW}⚠ npm cache not found, frontend will not be available.${NC}"
    elif [ -d "$ORC_NPM_CACHE_DIR" ]; then
        echo -e "  ${GREEN}✓${NC} npm cache found"
    fi
fi

# Create runtime directories
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    mkdir -p "${REG_ROOT_DIR}/log" "${REG_ROOT_DIR}/run"
fi
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    mkdir -p "${ORC_ROOT_DIR}/log" "${ORC_ROOT_DIR}/run"
fi
echo ""

# =============================================================================
# Step 4: Check prerequisites
# =============================================================================
echo -e "${YELLOW}Step 4: Checking prerequisites...${NC}"

# Check Python 3.12+ (always required)
PYTHON_CMD=""
for candidate in python3.13 python3.12 python3; do
    if command -v "$candidate" &>/dev/null; then
        CAND_VERSION=$("$candidate" -c "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}')" 2>/dev/null)
        CAND_MAJOR=$(echo "$CAND_VERSION" | cut -d. -f1)
        CAND_MINOR=$(echo "$CAND_VERSION" | cut -d. -f2)
        if [ "$CAND_MAJOR" -eq 3 ] && [ "$CAND_MINOR" -ge 12 ]; then
            PYTHON_CMD="$candidate"
            SYSTEM_PY="$CAND_VERSION"
            break
        fi
    fi
done
if [ -z "$PYTHON_CMD" ]; then
    echo -e "${RED}Error: Python 3.12+ not found.${NC}"
    echo "       Searched: python3.13, python3.12, python3"
    echo "       Please install Python 3.12+ and try again."
    exit 1
fi
echo -e "  ${GREEN}✓${NC} Python ${SYSTEM_PY} ($PYTHON_CMD)"

# Check Node.js 20.19+ and npm (only for orchestration-center)
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    if ! command -v node &>/dev/null; then
        echo -e "${RED}Error: Node.js not found. Need Node.js 20.19+.${NC}"
        echo "       Please install Node.js 20.19+ and try again."
        exit 1
    fi
    NODE_VERSION=$(node --version | sed 's/v//')
    NODE_MAJOR=$(echo "$NODE_VERSION" | cut -d. -f1)
    NODE_MINOR=$(echo "$NODE_VERSION" | cut -d. -f2)
    if [ "$NODE_MAJOR" -lt 20 ] || { [ "$NODE_MAJOR" -eq 20 ] && [ "$NODE_MINOR" -lt 19 ]; }; then
        echo -e "${RED}Error: Node.js 20.19+ required, found v${NODE_VERSION}.${NC}"
        exit 1
    fi
    echo -e "  ${GREEN}✓${NC} Node.js v${NODE_VERSION}"

    if ! command -v npm &>/dev/null; then
        echo -e "${RED}Error: npm not found. Need npm for frontend build.${NC}"
        exit 1
    fi
    echo -e "  ${GREEN}✓${NC} npm $(npm --version)"

    # Check nginx (required for HTTPS reverse proxy)
    if ! find_nginx_binary >/dev/null 2>&1; then
        echo -e "${RED}Error: nginx not found.${NC}"
        echo "       nginx is required for HTTPS reverse proxy and frontend serving."
        exit 1
    fi
    NGINX_BIN=$(find_nginx_binary)
    echo -e "  ${GREEN}✓${NC} nginx $("$NGINX_BIN" -v 2>&1 | awk '{print $3}')"

    # Check openssl
    if ! command -v openssl &>/dev/null; then
        echo -e "${YELLOW}  ⚠ openssl not found: it is required for the public entry certificate, for HTTPS backends and for every certificate SAN check; install it from OS media.${NC}"
    else
        echo -e "  ${GREEN}✓${NC} openssl $(openssl version 2>/dev/null | awk '{print $2}')"
    fi
else
    echo -e "  ${YELLOW}⚠ Node.js/npm/nginx check skipped (not needed for registry-only install).${NC}"
fi
echo ""

# =============================================================================
# Private runtime environment channel and offline database resolution
# =============================================================================
write_runtime_env() {
    local file="$1" values_name="$2" tmp key
    local -n values="${values_name}"
    mkdir -p "$(dirname "${file}")"
    chmod 700 "$(dirname "${file}")"
    tmp="$(mktemp "${file}.tmp.XXXXXX")"
    chmod 600 "${tmp}"
    while IFS= read -r key; do
        [ -n "${key}" ] || continue
        validate_runtime_value "${key}" "${values[$key]}" || return 1
        printf '%s=%s\n' "${key}" "${values[$key]}" >> "${tmp}"
    done < <(printf '%s\n' "${!values[@]}" | sort)
    chmod 600 "${tmp}"
    mv -f "${tmp}" "${file}"
}

# Inject secrets through the child's environment, never through external env(1)
# arguments where they would briefly appear in /proc/<pid>/cmdline or exec audit.
run_with_runtime_env() (
    local file="$1"
    shift
    declare -A runtime_values=()
    local key name
    [ -f "${file}" ] || { echo -e "${RED}Error: Missing runtime environment: ${file}${NC}" >&2; return 1; }
    # Service-relevant namespaces come from the runtime file only, exactly as
    # with systemd's EnvironmentFile=: whatever the installer inherited
    # (a stray REGISTRY_*/PORT/PG* in the operator's shell) is dropped first.
    while IFS= read -r name; do
        case "${name}" in
            REGISTRY_*|ORCH_*|INTEGRATION_*|DB_*|OC_*|LLM_*|RETRIEVAL_*|PERSISTENCE_MODE|AGENT_REGISTRY_URL|PORT|MYSQL_*|POSTGRES_*|POSTGRESQL_*|PG_*|PGPASSWORD|PGHOST|PGPORT|PGUSER|PGDATABASE|PGSERVICE)
                unset "${name}" ;;
        esac
    done < <(compgen -A export)
    parse_env_file "${file}" runtime_values runtime
    for key in "${!runtime_values[@]}"; do
        validate_runtime_value "${key}" "${runtime_values[$key]}"
        export "${key}=${runtime_values[$key]}"
    done
    exec "$@"
)

# =============================================================================
# Phase 2 helpers: model files, signing material, static Bearer credentials and
# the independent signer / authentication / JWKS acceptance checks. Secrets are
# passed to Python through the environment only (ADR-023), never through argv.
# =============================================================================

# mask_secret — first/last 4 characters like configure_llm.sh mask_key; secrets
# shorter than 20 characters are masked completely so a minimal password is not
# reconstructed from the summary.
mask_secret() {
    local secret="$1"
    if [ "${#secret}" -ge 20 ]; then echo "${secret:0:4}...${secret: -4}"; else echo "********"; fi
}

# minimal_models_yaml — used only when a service source ships no template. It is
# the active part of templates/models.yaml.example: chat stays a placeholder
# until configure_llm.sh runs; embed/rerank/custom belong in *_MODELS_FILE.
minimal_models_yaml() {
    cat <<'MODELS_EOF'
# Generated by the OpenAN binary installer: model definitions only. Secrets are
# read by the service from its private runtime env through api_key_env.
models:
  chat:
    provider: openai_compatible
    model: replace-with-model-id
    url: https://model.example.invalid/v1/chat/completions
    api_key_env: LLM_CHAT_API_KEY
MODELS_EOF
}

# install_models_file <service_root> <config_key> <label>
# A configured *_MODELS_FILE is the source of truth and replaces the target;
# otherwise an existing file is kept (configure_llm.sh manages it) and a first
# install gets the service's own template, so LLM_CONFIG_FILE always resolves.
install_models_file() {
    local service_root="$1" config_key="$2" label="$3" source_file=""
    local target="${service_root}/etc/config/models.yaml"
    mkdir -p "${service_root}/etc/config"
    chmod 700 "${service_root}/etc" "${service_root}/etc/config"
    if [ -n "${CONFIG_VALUES[$config_key]}" ]; then
        source_file="$(resolve_config_path "${CONFIG_VALUES[$config_key]}")"
        if [ ! -f "${source_file}" ]; then
            echo -e "${RED}Error: ${config_key} must name an existing file: ${source_file}${NC}" >&2
            exit 1
        fi
        if [ ! "${source_file}" -ef "${target}" ]; then
            (umask 077; cp -f "${source_file}" "${target}")
        fi
        chmod 600 "${target}"
        echo -e "  ${GREEN}✓ ${label} models.yaml installed from ${source_file} (0600).${NC}"
    elif [ ! -f "${target}" ]; then
        if [ -f "${service_root}/etc/config/models.yaml.example" ]; then
            (umask 077; cp "${service_root}/etc/config/models.yaml.example" "${target}")
            echo -e "  ${GREEN}✓ ${label} models.yaml generated from the service's own template (chat placeholder, 0600).${NC}"
        else
            (umask 077; minimal_models_yaml > "${target}")
            echo -e "  ${GREEN}✓ ${label} models.yaml generated as a minimal chat placeholder (service template not found, 0600).${NC}"
        fi
        chmod 600 "${target}"
    else
        chmod 600 "${target}"
        echo -e "  ${YELLOW}⚠ ${label} models.yaml already exists; keeping it (set ${config_key} to replace it).${NC}"
    fi
}

# validate_models_file <venv_python> <runtime_env> <service_root> <role> <label>
# Invalid YAML or structure is fatal. An api_key_env/auth.*_env variable that is
# not set in the private runtime env is only a warning (keyless endpoints omit
# it) — except with OC vector retrieval, which loads the whole file at startup.
# When every reference resolves, the service's own loader gets the final word.
validate_models_file() {
    local python_bin="$1" runtime_env="$2" service_root="$3" role="$4" label="$5"
    if ! (cd "${service_root}" && MODELS_ROLE="${role}" MODELS_LABEL="${label}" \
        run_with_runtime_env "${runtime_env}" "${python_bin}" - <<'PY'
import os
import sys

import yaml

role, label = os.environ["MODELS_ROLE"], os.environ["MODELS_LABEL"]


def fail(message):
    print(f"  [ERROR] {label} models.yaml: {message}", file=sys.stderr)
    raise SystemExit(1)


try:
    with open(os.environ["LLM_CONFIG_FILE"], encoding="utf-8") as stream:
        document = yaml.safe_load(stream)
except (OSError, UnicodeError, yaml.YAMLError) as exc:
    fail(f"invalid or unreadable YAML ({type(exc).__name__})")
if not isinstance(document, dict) or set(document) != {"models"} or not isinstance(document["models"], dict):
    fail("expected a single top-level 'models' mapping and nothing else")

unset = []


def references(node, capability, location):
    if isinstance(node, dict):
        for name, value in node.items():
            if isinstance(name, str) and name.endswith("_env") and isinstance(value, str):
                # model_sources.py treats a blank variable as "not set".
                if not os.environ.get(value, "").strip():
                    unset.append((capability, f"{location}.{name}", value))
            else:
                references(value, capability, f"{location}.{name}")


for capability, raw in document["models"].items():
    if not isinstance(raw, dict):
        fail(f"'{capability}' must be a mapping")
    references(raw, capability, capability)

if role == "orchestration":
    def flag(name):
        return str(os.environ.get(name, "false")).strip().lower() in ("true", "1", "yes", "on")

    # Same local checks as orchestrate/core/psop_vector_index.py:100-114.
    if flag("RETRIEVAL_VECTOR_ENABLED"):
        required = ["embed"] + (["rerank"] if flag("RETRIEVAL_VECTOR_RERANK") else [])
        for capability in required:
            if capability not in document["models"]:
                fail(f"RETRIEVAL_VECTOR_ENABLED=true requires a configured '{capability}' model")
        if unset:
            names = ", ".join(f"{location}={name}" for _, location, name in unset)
            fail(f"vector retrieval loads the whole file at startup; set every referenced variable ({names})")

for capability, location, name in unset:
    print(f"  [WARN] {label} models.yaml: {location} names {name}, which is not set in the private runtime env;"
          f" '{capability}' model calls fail until configure_llm.sh provides it (keyless endpoints omit api_key_env).")
if not unset:
    try:
        from common.llm.config.model_sources import load_model_configs

        load_model_configs()
    except Exception as exc:
        fail(f"rejected by the service model loader: {exc}")
    print(f"  [OK] {label} models.yaml accepted by the service model loader.")
PY
    ); then
        echo -e "${RED}Error: ${label} models.yaml validation failed; refusing to start with a broken model file.${NC}" >&2
        exit 1
    fi
}

# apply_permission_baseline <service_root> — runtime directories 0700 and the
# installer-managed files 0600, owned by the installing user. Only top-level
# directories are touched: existing business data is never chown'ed or recursed.
apply_permission_baseline() {
    local service_root="$1" dir
    for dir in data log run etc/conf etc/config etc/ssl etc/sign_cert etc/cert; do
        if [ ! -d "${service_root}/${dir}" ]; then
            case "${dir}" in
                data|log|run) mkdir -p "${service_root}/${dir}" ;;
                *) continue ;;
            esac
        fi
        chmod 700 "${service_root}/${dir}" 2>/dev/null || true
    done
    chmod 700 "${service_root}/etc" 2>/dev/null || true
    for dir in etc/ssl etc/sign_cert; do
        if [ -d "${service_root}/${dir}" ]; then
            find "${service_root}/${dir}" -maxdepth 1 -type f -exec chmod 600 {} + 2>/dev/null || true
        fi
    done
}

# carry_forward_model_keys <runtime_env> <private_map_name>
# configure_llm.sh writes LLM_*_API_KEY into the rendered runtime env. Keep
# those installer-managed model keys across re-renders; an operator's private
# env file still wins for the same key.
carry_forward_model_keys() {
    local path="$1" private_name="$2" key
    local -n private_values="${private_name}"
    [ -f "${path}" ] || return 0
    local -A previous_runtime=()
    parse_env_file "${path}" previous_runtime runtime || return 1
    for key in LLM_CHAT_API_KEY LLM_EMBED_API_KEY LLM_RERANK_API_KEY; do
        if [ "${private_values[$key]+present}" != "present" ] && [ "${previous_runtime[$key]+present}" = "present" ]; then
            private_values[$key]="${previous_runtime[$key]}"
        fi
    done
}

# Restart-required tracking (review fix 32): signing material, models.yaml and
# the private runtime env are read at process start only. The digests of what
# the installer last started are kept so a later run can report what changed.
config_state_file() {
    printf '%s/etc/conf/.openan-restart-state\n' "$1"
}

config_state_digest() {
    if [ -f "$1" ]; then
        sha256sum "$1" | awk '{print $1}'
    else
        printf -- '-\n'   # absent file (e.g. signing disabled): not a change
    fi
}

config_state_report() {
    local label="$1" service_root="$2" entry tag path recorded current changed=""
    shift 2
    local state
    state="$(config_state_file "${service_root}")"
    [ -f "${state}" ] || return 0
    for entry in "$@"; do
        tag="${entry%%=*}"
        path="${entry#*=}"
        recorded="$(awk -v tag="${tag}" '$2 == tag {print $1}' "${state}")"
        current="$(config_state_digest "${path}")"
        if [ "${recorded}" != "-" ] && [ "${recorded}" != "${current}" ]; then changed="${changed} ${tag}"; fi
    done
    if [ -n "${changed}" ]; then
        RESTART_HINTS+=("${label}:${changed} changed since the last installer start.")
    fi
    return 0
}

config_state_record() {
    local service_root="$1" entry state tmp
    shift
    state="$(config_state_file "${service_root}")"
    tmp="$(mktemp "${state}.tmp.XXXXXX")"
    chmod 600 "${tmp}"
    for entry in "$@"; do
        printf '%s %s\n' "$(config_state_digest "${entry#*=}")" "${entry%%=*}" >> "${tmp}"
    done
    mv -f "${tmp}" "${state}"
}

# credential_file_tool <generate|check> <python> <credential_file> <hmac_key> <access_token>
# generate: create the OC identity entry with the token's HMAC-SHA256 digest
#          (the entry of templates/integration_credentials.conf.example).
# check:   configure.py:376-391 — at least one token_hash must equal the digest
#          of the access token and belong to an enabled identity with a known role.
credential_file_tool() {
    local action="$1" python_bin="$2" cred_file="$3"
    CRED_ACTION="${action}" CRED_FILE="${cred_file}" CRED_HMAC_KEY="$4" CRED_TOKEN="$5" "${python_bin}" - <<'PY'
import hashlib
import hmac
import os
import sys
from pathlib import Path

ROLES = {"nms_oss", "vendor_agent", "partner_service", "analytics_tool"}
action, path = os.environ["CRED_ACTION"], Path(os.environ["CRED_FILE"])
key, token = os.environ["CRED_HMAC_KEY"], os.environ["CRED_TOKEN"]
if not key or not token:
    print("[ERROR] INTEGRATION_TOKEN_HMAC_KEY and REGISTRY_ACCESS_TOKEN are both required.", file=sys.stderr)
    raise SystemExit(1)
digest = hmac.new(key.encode(), token.encode(), hashlib.sha256).hexdigest()

if action == "generate":
    content = (
        "# Generated by the OpenAN binary installer. token_hash is the HMAC-SHA256 digest of the\n"
        "# orchestration-center access token under INTEGRATION_TOKEN_HMAC_KEY\n"
        "# (python -m agent_registry.integration.token_digest). Never store a plaintext token here.\n"
        "credential.orchestration.identity=orchestration-service\n"
        f"credential.orchestration.token_hash={digest}\n"
        "# role vendor_agent: since v1.0.1 registry-center lets only vendor_agent and nms_oss\n"
        "# register agent cards on its main port; partner_service and analytics_tool are read-only there.\n"
        "credential.orchestration.role=vendor_agent\n"
        "credential.orchestration.enabled=true\n"
    )
    try:
        # Exclusive creation: an existing operator file is never overwritten.
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        print(f"[ERROR] Refusing to overwrite existing credential file {path}.", file=sys.stderr)
        raise SystemExit(1)
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        stream.write(content)
    print(f"  [OK] Static Bearer credential file generated at {path} (0600, digest only).")
    raise SystemExit(0)

credentials = {}
for line in path.read_text(encoding="utf-8").splitlines():
    if line.strip() and not line.lstrip().startswith("#") and "=" in line:
        name, value = line.split("=", 1)
        credentials[name.strip()] = value.strip()


def same_digest(value):
    try:
        return hmac.compare_digest(value, digest)
    except TypeError:  # non-ASCII text can never be a hexadecimal digest
        return False


matching_roles = {
    credentials.get(name[:-len("token_hash")] + "role")
    for name, value in credentials.items() if name.endswith(".token_hash")
    and same_digest(value)
    and credentials.get(name[:-len("token_hash")] + "enabled", "true").lower() != "false"
    and credentials.get(name[:-len("token_hash")] + "identity")
}
valid = any(role in ROLES for role in matching_roles)
if not valid:
    print("REGISTRY_ACCESS_TOKEN has no enabled matching identity in credential file", file=sys.stderr)
    raise SystemExit(1)
# orchestration-center registers, updates and removes agent cards on the main
# port of registry-center. Since registry-center v1.0.1 (agent_registry/
# main_auth.py) only vendor_agent and nms_oss may do so; every other role is
# answered with 403 and no agent can be registered. The file is the operator's,
# so this is a warning, not a refusal.
CARD_WRITE_ROLES = {"vendor_agent", "nms_oss"}
if matching_roles and not matching_roles & CARD_WRITE_ROLES:
    print(f"[WARN] The identity matching REGISTRY_ACCESS_TOKEN has role(s) {', '.join(sorted(r or 'none' for r in matching_roles))}."
          " registry-center v1.0.1 and later refuse agent card registration from that role (403),"
          " so orchestration-center cannot register agents. Use role vendor_agent (own cards) or nms_oss.",
          file=sys.stderr)
print("  [OK] REGISTRY_ACCESS_TOKEN matches an enabled identity in the credential file.")
PY
}

# prepare_registry_credentials — provide etc/conf/integration_credentials.conf
# for the locally installed registry-center (Compose bind-mounts the same file
# at the same path). An operator file is used verbatim and never rewritten; a
# missing file is generated from the pairing token.
prepare_registry_credentials() {
    local target="${REG_ROOT_DIR}/etc/conf/integration_credentials.conf"
    if [ "${REGISTRY_AUTH_MODE}" != "static_bearer" ]; then
        echo -e "  ${YELLOW}⚠ The static Bearer credential file is not used with REGISTRY_AUTH_MODE=${REGISTRY_AUTH_MODE}.${NC}"
        return 0
    fi
    if [ ! -f "${REGISTRY_CREDENTIAL_SOURCE}" ]; then
        mkdir -p "${CONFIG_DIR}"
        credential_file_tool generate "${REG_ROOT_DIR}/venv/bin/python" "${REGISTRY_CREDENTIAL_SOURCE}" \
            "${REGISTRY_HMAC_KEY}" "${REGISTRY_ACCESS_TOKEN_VALUE}"
    fi
    if [ ! "${REGISTRY_CREDENTIAL_SOURCE}" -ef "${target}" ]; then
        (umask 077; cp -f "${REGISTRY_CREDENTIAL_SOURCE}" "${target}")
    fi
    chmod 600 "${target}"
    echo -e "  ${GREEN}✓ Static Bearer credential file installed at ${target} (0600).${NC}"
}

# prepare_signing_bundle — stage etc/sign_cert (sign.cer / sign_key.pem /
# cert_pwd), which is separate from the TLS material in etc/ssl. Operator
# material (REGISTRY_SIGN_DIR) is always re-synced from its source; an empty
# REGISTRY_SIGN_DIR keeps an existing bundle and otherwise generates the local
# demonstration bundle with the service's own dataSigning generator. Existing
# material is never regenerated or overwritten.
prepare_signing_bundle() {
    local sign_dir="${REG_ROOT_DIR}/etc/sign_cert" source_dir="" name mode
    if [ "${REGISTRY_SIGN_ENABLED}" != "true" ]; then
        echo -e "  ${YELLOW}⚠ AgentCard signing is disabled (REGISTRY_SIGN_ENABLED=false).${NC}"
        return 0
    fi
    mkdir -p "${sign_dir}"
    chmod 700 "${sign_dir}"
    if [ -n "${CONFIG_VALUES[REGISTRY_SIGN_DIR]}" ]; then
        source_dir="$(resolve_config_path "${CONFIG_VALUES[REGISTRY_SIGN_DIR]}")"
        if [ ! -d "${source_dir}" ]; then
            echo -e "${RED}Error: REGISTRY_SIGN_DIR must name an existing directory: ${source_dir}${NC}" >&2
            exit 1
        fi
        source_dir="$(cd "${source_dir}" && pwd)"
        for name in sign.cer sign_key.pem cert_pwd; do
            if [ ! -f "${source_dir}/${name}" ]; then
                echo -e "${RED}Error: Registry signing requires ${name} in ${source_dir}.${NC}" >&2
                exit 1
            fi
            mode="$(stat -c '%a' "${source_dir}/${name}" 2>/dev/null || echo "")"
            if [[ "${mode}" =~ ^[0-7]+$ ]] && [ $((0${mode} & 077)) -ne 0 ]; then
                echo -e "  ${YELLOW}⚠ ${source_dir}/${name} is group/other accessible; the installed copy is tightened to 0600.${NC}"
            fi
            if [ ! "${source_dir}/${name}" -ef "${sign_dir}/${name}" ]; then
                (umask 077; cp -f "${source_dir}/${name}" "${sign_dir}/${name}")
            fi
            chmod 600 "${sign_dir}/${name}"
        done
        SIGNING_SOURCE="operator bundle ${source_dir}"
        echo -e "  ${GREEN}✓ Signing bundle installed from ${source_dir} (etc/sign_cert, 0600).${NC}"
        return 0
    fi
    if [ -f "${sign_dir}/sign.cer" ] || [ -f "${sign_dir}/sign_key.pem" ] || [ -f "${sign_dir}/cert_pwd" ] \
        || [ -f "${sign_dir}/server_RSA.cer" ] || [ -f "${sign_dir}/server_key_RSA.pem" ]; then
        for name in sign.cer sign_key.pem cert_pwd; do
            if [ ! -f "${sign_dir}/${name}" ]; then
                echo -e "${RED}Error: Incomplete existing signing material in ${sign_dir} (missing ${name}). Existing material is never overwritten: move it away or set REGISTRY_SIGN_DIR.${NC}" >&2
                exit 1
            fi
        done
        SIGNING_SOURCE="existing bundle etc/sign_cert"
        echo -e "  ${YELLOW}⚠ Existing signing bundle kept (etc/sign_cert).${NC}"
        return 0
    fi
    # The key password is generated, never prompted and never confirmed by a
    # weak-password fallback: validate_secret exceeds the complexity rule of
    # common/util/password_util.py, and it lives only in etc/sign_cert/cert_pwd.
    SIGN_KEY_PASSWORD="$(generate_secret)" || exit 1
    SIGN_DIR="${sign_dir}" SIGN_KEY_PASSWORD="${SIGN_KEY_PASSWORD}" "${REG_ROOT_DIR}/venv/bin/python" - <<'PY' || exit 1
import os
import sys

sys.path.insert(0, os.getcwd())
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import serialization

from common.cert.certificate_generator import CertificateGenerator

sign_dir = Path(os.environ["SIGN_DIR"])
password = os.environ["SIGN_KEY_PASSWORD"]
created = []


def write_new(name, data):
    fd = os.open(sign_dir / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    created.append(sign_dir / name)
    with os.fdopen(fd, "wb") as stream:
        stream.write(data)


try:
    # Same library call as `generate_selfsign_cert.py dataSigning`, with the
    # private key password supplied programmatically instead of via getpass.
    if not CertificateGenerator(key_algorithm="RSA").generate_self_signed_cert(str(sign_dir), "dataSigning", password):
        raise SystemExit("dataSigning certificate generation failed")
    created += [sign_dir / "server_RSA.cer", sign_dir / "server_key_RSA.pem"]
    cert_data = (sign_dir / "server_RSA.cer").read_bytes()
    key_data = (sign_dir / "server_key_RSA.pem").read_bytes()
    key = serialization.load_pem_private_key(key_data, password=password.encode("utf-8"))
    certificate = x509.load_pem_x509_certificate(cert_data)
    if key.public_key().public_numbers() != certificate.public_key().public_numbers():
        raise SystemExit("generated signing certificate does not match its private key")
    # Deployment files exactly as generate_selfsign_cert._write_deploy_files writes them for dataSigning.
    write_new("sign.cer", cert_data)
    write_new("sign_key.pem", key_data)
    write_new("cert_pwd", password.encode("utf-8"))
except BaseException:
    # Remove only this run's partial bundle so nothing incomplete is left behind.
    for path in created:
        try:
            os.unlink(path)
        except OSError:
            pass
    raise
print("  [OK] Local demonstration signing bundle generated in etc/sign_cert (sign.cer, sign_key.pem, cert_pwd; 0600).")
print("       Development material only: set REGISTRY_SIGN_DIR to a CA-issued bundle for production (deployment contract L18).")
PY
    unset SIGN_KEY_PASSWORD
    SIGNING_SOURCE="locally generated demonstration bundle"
}

# verify_registry_auth_readiness — the token-policy construction registry-center
# performs at startup (main_auth.py MainTokenPolicy.start), run out of process
# before any port is bound. It proves the selected provider is configured
# (credential file, OAuth2 material); it never proves that a caller is authorized.
verify_registry_auth_readiness() {
    echo -e "${BLUE}[CHECK] Verifying registry-center authentication readiness (identity=token, ${REGISTRY_AUTH_MODE})...${NC}"
    if ! (cd "${REG_ROOT_DIR}" && run_with_runtime_env "${REG_ROOT_DIR}/etc/conf/openan-runtime.env" \
        "${REG_ROOT_DIR}/venv/bin/python" - <<'PY'
import asyncio
import os
import sys

sys.path.insert(0, os.getcwd())
from agent_registry.identity import TOKEN, identity_mode, strict_startup_failures
from agent_registry.integration.authn import ThirdPartyAuthnHandler
from common.util.app_config import get_conf

conf = get_conf()
if identity_mode(conf) != TOKEN:
    raise SystemExit("owner.identity.mode is not 'token' in the effective configuration")
failures = strict_startup_failures(conf)
if failures:
    raise SystemExit("; ".join(failures))
handler = ThirdPartyAuthnHandler(config=conf)
try:
    handler.validate_configuration()
finally:
    asyncio.run(handler.aclose())
print(f"  [OK] Token identity provider '{handler.mode}' accepted the effective configuration.")
PY
    ); then
        echo -e "${RED}Error: registry-center authentication is not ready; refusing to start it.${NC}" >&2
        exit 1
    fi
}

# verify_registry_signer — build the real AgentCardSigner from the effective
# configuration, sign a sample AgentCard and verify its JWS with the certificate
# key, the way consumers do (a2a.utils.signing.create_signature_verifier).
# server.py:160-174 silently skips a signer whose material file is missing, so
# this out-of-process check is what turns that degradation into a refusal.
verify_registry_signer() {
    local output
    if [ "${REGISTRY_SIGN_ENABLED}" != "true" ]; then
        echo -e "${BLUE}[CHECK] AgentCard signing is off (REGISTRY_SIGN_ENABLED=false): no signer or JWKS acceptance applies.${NC}"
        REGISTRY_SIGN_KID=""
        return 0
    fi
    echo -e "${BLUE}[CHECK] Verifying the actual registry-center signer, its JWS and the public key address...${NC}"
    if ! output="$(cd "${REG_ROOT_DIR}" && run_with_runtime_env "${REG_ROOT_DIR}/etc/conf/openan-runtime.env" \
        "${REG_ROOT_DIR}/venv/bin/python" - <<'PY' 2>&1
import os
import sys

sys.path.insert(0, os.getcwd())
from a2a.types import AgentCard
from a2a.utils.signing import create_signature_verifier
from cryptography import x509

from agent_registry.agent_registry.agent_card_signer import AgentCardSigner
from agent_registry.signature.public_address import registry_jku_url
from common.util.app_config import get_conf

conf = get_conf()
if str(conf.get("registry.sign.enabled", "false")).lower() != "true":
    raise SystemExit("registry.sign.enabled is not 'true' in the effective configuration")
cert_path = str(conf.get("jwk_cert_path", ""))
key_path = str(conf.get("jwk_private_key_path", ""))
password_path = str(conf.get("jwk_private_key_password", ""))
for name, candidate in (("jwk_cert_path", cert_path), ("jwk_private_key_path", key_path)):
    if not candidate or not os.path.isfile(candidate):
        raise SystemExit(f"signing material missing: {name}={candidate!r}")
if password_path and not os.path.isfile(password_path):
    raise SystemExit(f"signing material missing: jwk_private_key_password={password_path!r}")
try:
    jku = registry_jku_url(conf)
except ValueError as exc:
    raise SystemExit(f"registry public key address rejected: {exc}") from None
signer = AgentCardSigner(private_key_path=key_path, cert_path=cert_path,
                         password_path=password_path or None, jku_url=jku, sign_enabled=True)
if not signer.is_enabled():
    raise SystemExit("the registry signer is disabled although signing is enabled")
card = signer.sign_agent_card(AgentCard(name="openan-installer-signing-probe"))
with open(cert_path, "rb") as stream:
    certificate = x509.load_pem_x509_certificate(stream.read())
create_signature_verifier(lambda kid, jku: certificate.public_key(), ["RS256"])(card)
kid = format(certificate.serial_number, "x")  # same derivation as the JWKS endpoint
print("  [OK] The signer signed a sample AgentCard and its RS256 JWS verified with sign.cer.")
print(f"  [OK] kid={kid}")
print(f"  [OK] jku={jku or '(omitted: consumers must pre-provision the trusted key)'}")
print(f"SIGNER_KID={kid}")
PY
    )"; then
        printf '%s\n' "${output}" >&2
        echo -e "${RED}Error: Signing is enabled but the real registry-center signer could not be verified. A disabled-signer fallback is not accepted; refusing to install.${NC}" >&2
        exit 1
    fi
    printf '%s\n' "${output}"
    REGISTRY_SIGN_KID="$(printf '%s\n' "${output}" | sed -n 's/^SIGNER_KID=//p')"
    if [ -z "${REGISTRY_SIGN_KID}" ]; then
        echo -e "${RED}Error: Could not determine the signing key id.${NC}" >&2
        exit 1
    fi
}

# verify_registry_jwks — the running service must publish the signer's key at
# GET /rest/v1/registry-center/keys (server.py:2065-2093); process liveness or
# the non-interactive check says nothing about that.
verify_registry_jwks() {
    local attempt output client_cert=""
    if [ "${REGISTRY_SIGN_ENABLED}" != "true" ]; then
        echo "  The JWKS endpoint is unavailable by design while signing is disabled."
        return 0
    fi
    # An HTTPS listener is read with the same trust and probe identity as the
    # local health probe.
    if [ "${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]}" = "true" ]; then
        client_cert="${REG_ROOT_DIR}/etc/ssl/probe-client.cer"
    fi
    for attempt in $(seq 1 15); do
        if output="$(REGISTRY_EXPECTED_KID="${REGISTRY_SIGN_KID}" REGISTRY_SCHEME="${REGISTRY_SCHEME}" \
            JWKS_CA_FILE="${REG_ROOT_DIR}/etc/ssl/trust.cer" \
            JWKS_CLIENT_CERT="${client_cert}" \
            JWKS_CLIENT_KEY="${REG_ROOT_DIR}/etc/ssl/probe-client.key" \
            "${REG_ROOT_DIR}/venv/bin/python" - <<'PY' 2>&1
import json
import os
import ssl

from urllib.request import ProxyHandler, HTTPSHandler, build_opener

expected = os.environ["REGISTRY_EXPECTED_KID"]
# Loopback only; proxies from the installer environment are ignored. HTTPS
# always verifies trust.cer and, for an mTLS listener, presents probe-client.
handlers = [ProxyHandler({})]
if os.environ["REGISTRY_SCHEME"] == "https":
    context = ssl.create_default_context(cafile=os.environ["JWKS_CA_FILE"])
    if os.environ["JWKS_CLIENT_CERT"]:
        context.load_cert_chain(os.environ["JWKS_CLIENT_CERT"], os.environ["JWKS_CLIENT_KEY"])
    handlers.append(HTTPSHandler(context=context))
scheme = os.environ["REGISTRY_SCHEME"]
with build_opener(*handlers).open(scheme + "://127.0.0.1:5000/rest/v1/registry-center/keys", timeout=5) as response:
    document = json.loads(response.read().decode("utf-8"))
keys = document.get("keys") if isinstance(document, dict) else None
if not isinstance(keys, list) or not any(
        isinstance(key, dict) and key.get("kty") == "RSA" and key.get("kid") == expected for key in keys):
    raise SystemExit("the published JWKS does not contain the active RSA signing key")
print(f"  [OK] registry-center publishes its signing key at /rest/v1/registry-center/keys (kid {expected}).")
PY
        )"; then
            printf '%s\n' "${output}"
            return 0
        fi
        sleep 2
    done
    printf '%s\n' "${output}" >&2
    echo -e "${RED}Error: registry-center does not publish its signing key; consumers could not verify AgentCard signatures.${NC}" >&2
    return 1
}

# verify_public_jwks — best effort through the public entry named by
# REGISTRY_PUBLIC_BASE_URL, with the registry-center venv. TLS is not verified
# here because the default public certificate is the installer's self-signed
# demo certificate. A reachable endpoint that serves another key is an error;
# an address this host cannot reach is reported, not assumed broken.
verify_public_jwks() {
    local url="${REGISTRY_PUBLIC_BASE_URL%/}/rest/v1/registry-center/keys" output
    [ -n "${REGISTRY_PUBLIC_BASE_URL}" ] && [ "${REGISTRY_SIGN_ENABLED}" = "true" ] || return 0
    if ! output="$(PUBLIC_JWKS_URL="${url}" REGISTRY_EXPECTED_KID="${REGISTRY_SIGN_KID}" \
        "${REG_VENV_DIR}/bin/python" - <<'PY' 2>&1
import json
import os
import ssl
import sys
import urllib.request

context = ssl.create_default_context()
context.check_hostname = False
context.verify_mode = ssl.CERT_NONE
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), urllib.request.HTTPSHandler(context=context))
with opener.open(os.environ["PUBLIC_JWKS_URL"], timeout=10) as response:
    keys = json.loads(response.read().decode("utf-8")).get("keys", [])
if not any(isinstance(key, dict) and key.get("kid") == os.environ["REGISTRY_EXPECTED_KID"] for key in keys):
    raise SystemExit("wrong key")
PY
    )"; then
        if printf '%s\n' "${output}" | grep -q "wrong key"; then
            echo -e "${RED}Error: ${url} does not serve the registry-center signing key (kid ${REGISTRY_SIGN_KID}).${NC}" >&2
            exit 1
        fi
        echo -e "  ${YELLOW}⚠ Public JWKS ${url} is not reachable from this host; verify it from a consumer.${NC}"
        return 0
    fi
    echo -e "  ${GREEN}✓ Public JWKS ${url} serves the active signing key.${NC}"
}

# registry_tls_probe <registry_url> <timeout> — GET /health through the
# orchestration-center venv (no curl dependency) the way its client connects
# (orchestrate/registry_client/client.py): the managed REGISTRY_CA_FILE /
# REGISTRY_CLIENT_CERT / REGISTRY_CLIENT_KEY and the private
# REGISTRY_CLIENT_KEY_PASSWORD, with ORCH_CLIENT_VERIFY_SERVER as the only
# switch for server verification. A CA together with disabled verification is
# refused exactly like the client does (client.py:60-61), and a client identity
# is loaded even when verification is off (client.py:62-69).
registry_tls_probe() {
    PROBE_REGISTRY_URL="$1" PROBE_TIMEOUT="$2" PROBE_VERIFY="${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}" \
    PROBE_CA_FILE="${REGISTRY_CA_FILE}" PROBE_CLIENT_CERT="${REGISTRY_CLIENT_CERT}" PROBE_CLIENT_KEY="${REGISTRY_CLIENT_KEY}" \
    PROBE_CLIENT_KEY_PASSWORD="${ORCH_PRIVATE[REGISTRY_CLIENT_KEY_PASSWORD]:-}" \
        "${ORC_VENV_DIR}/bin/python" - <<'PY'
import os
import ssl
import sys
import urllib.request

url = os.environ["PROBE_REGISTRY_URL"].rstrip("/") + "/health"
timeout = float(os.environ["PROBE_TIMEOUT"])
verify = os.environ.get("PROBE_VERIFY", "true").strip().lower() == "true"
ca_file = os.environ.get("PROBE_CA_FILE", "")
cert = os.environ.get("PROBE_CLIENT_CERT", "")
key = os.environ.get("PROBE_CLIENT_KEY", "")
password = os.environ.get("PROBE_CLIENT_KEY_PASSWORD", "")
handlers = [urllib.request.ProxyHandler({})]  # never an installer-host proxy
if url.lower().startswith("https://"):
    if not verify and ca_file:
        raise SystemExit("CA/CRL configuration requires server verification")
    identity = bool(cert or key)
    context = ssl.create_default_context(cafile=ca_file or None)
    if identity:
        context.load_cert_chain(cert, key or None, password if password else None)
    if not verify:
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
    handlers.append(urllib.request.HTTPSHandler(context=context))
try:
    with urllib.request.build_opener(*handlers).open(url, timeout=timeout) as response:
        status = response.status
except Exception as exc:
    print(f"Error: orchestration-center's TLS options were not accepted by registry-center at {url} ({type(exc).__name__}).", file=sys.stderr)
    print("       Check the certificate chain and SAN against REGISTRY_CA_FILE, the client certificate against registry-center's trust.cer,", file=sys.stderr)
    print("       and REGISTRY_CLIENT_KEY_PASSWORD for an encrypted client key.", file=sys.stderr)
    raise SystemExit(1)
if status != 200:
    print(f"Error: registry-center answered HTTP {status} at {url}.", file=sys.stderr)
    raise SystemExit(1)
PY
}

registry_health_ok() {
    registry_tls_probe "$1" 5 >/dev/null 2>&1
}

# probe_external_registry <url> — reachability is a hard installation gate
# (review fix 27): an unreachable registry is refused before OC is configured.
# TLS verification follows ORCH_CLIENT_VERIFY_SERVER: true uses the configured
# REGISTRY_CLIENT_TLS_DIR CA or the host trust store, false skips verification
# explicitly (never implicitly).
probe_external_registry() {
    local registry_url="$1"
    if [ "${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}" = "false" ]; then
        echo -e "  ${YELLOW}⚠ ORCH_CLIENT_VERIFY_SERVER=false: the registry-center TLS certificate is not verified.${NC}"
    fi
    registry_tls_probe "${registry_url}" 10 || {
        echo -e "${RED}Error: External registry-center is not reachable with the TLS options of orchestration-center at ${registry_url%/}/health.${NC}" >&2
        echo "       Check AGENT_REGISTRY_URL and that the service is running. With ORCH_CLIENT_VERIFY_SERVER=true its" >&2
        echo "       certificate must chain to REGISTRY_CLIENT_TLS_DIR/trust.cer (when configured) or to this host's trust store;" >&2
        echo "       with REGISTRY_VERIFY_CLIENT=true the bundle must carry the client certificate that registry-center expects." >&2
        exit 1
    }
    echo -e "  ${GREEN}✓ External registry-center answered /health at ${registry_url%/}.${NC}"
}

# =============================================================================
# Phase 3 helpers: backend TLS/mTLS material, the peer-verification matrix and
# the nginx proxy_ssl rendering. Names and validation order follow
# containerized/offline-install-compose/scripts/configure.py:87-107 (tls_proxy)
# and 254-317 (backend TLS). Red line (deployment contract L79-88, L193): no TLS
# switch adds, disables or replaces authentication. Token identity and the OC
# account stay in force in every cell of the matrix, and a caller that disables
# its own server verification must still present the client certificate that a
# verifyClient=true backend requires. Self-signed material is a development
# bootstrap only: production uses CA-issued bundles with complete trust, DNS/IP
# SANs and the required client material.
# =============================================================================
NGINX_PKI_DIR="/etc/nginx/pki"
NGINX_WEBROOT="/var/www/openan"
NGINX_DEFAULT_SITE="/etc/nginx/sites-enabled/default"
NGINX_DEFAULT_BACKUP="/etc/nginx/sites-available/default.openan-bak"
FRONTEND_TYPE_EFFECTIVE=""   # portal | workflow-designer, after resolve_portal_media
FRONTEND_DEPLOYED=""         # summary text of the deployed web entry
PORTAL_DIST_FILE=""          # verified portal dist tarball
PORTAL_DIST_DIR=""           # temporary unpack directory
PORTAL_DIST_ROOT=""          # payload directory inside PORTAL_DIST_DIR
# First address of this host (the one the summary advertises). As an IPv4
# literal it becomes an extra SAN of generated certificates (review fix 25).
PUBLIC_ACCESS_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
if ! [[ "${PUBLIC_ACCESS_IP}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then PUBLIC_ACCESS_IP=""; fi
REGISTRY_TLS_SOURCE="none"       # none | self-signed | operator
ORCH_TLS_SOURCE="none"
REGISTRY_TLS_CRL=""              # etc/ssl/revocationlist.crl when a CRL is installed, else empty
ORCH_TLS_CRL=""
REGISTRY_CA_FILE=""              # OC -> RC managed keys (absolute paths, empty = not injected)
REGISTRY_CLIENT_CERT=""
REGISTRY_CLIENT_KEY=""
REGISTRY_CLIENT_TLS_SOURCE="none"
REGISTRY_PROXY_TLS_SOURCE="none"
ORCH_PROXY_TLS_SOURCE="none"
REGISTRY_PROXY_TLS_BLOCK=""
ORCH_PROXY_TLS_BLOCK=""
PUBLIC_TLS_BLOCK=""
PUBLIC_TLS_SOURCE=""
PUBLIC_TLS_SAN=""

# tls_host_is_ipv4 <text> — a dotted IPv4 literal.
tls_host_is_ipv4() {
    [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]
}

# tls_host_is_name <text> — a DNS host name (no scheme, port or wildcard).
tls_host_is_name() {
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]
}

# certificate_san_entries <certificate> — one "DNS:<name>" / "IP:<address>"
# line per subjectAltName entry, as printed by
# `openssl x509 -in <certificate> -noout -ext subjectAltName`.
certificate_san_entries() {
    local certificate="$1" text line token
    local -a tokens=()
    text="$(openssl x509 -in "${certificate}" -noout -ext subjectAltName 2>/dev/null)" || return 1
    while IFS= read -r line; do
        case "${line}" in
            *"Subject Alternative Name"*) continue ;;
        esac
        line="${line#"${line%%[![:space:]]*}"}"
        [ -n "${line}" ] || continue
        IFS=',' read -r -a tokens <<< "${line}"
        for token in "${tokens[@]}"; do
            token="${token#"${token%%[![:space:]]*}"}"
            token="${token%"${token##*[![:space:]]}"}"
            case "${token}" in
                DNS:*) printf 'DNS:%s\n' "${token#DNS:}" ;;
                "IP Address:"*) printf 'IP:%s\n' "${token#IP Address:}" ;;
            esac
        done
    done <<< "${text}"
    return 0
}

# certificate_san_covers <san-entries> <identity> — identity is a DNS name or
# an IPv4 literal. Host names compare case-insensitively; wildcards are not
# expanded: the SAN must name the identity itself.
certificate_san_covers() {
    local entries="$1" identity="$2" entry
    if tls_host_is_ipv4 "${identity}"; then
        while IFS= read -r entry; do
            [ "${entry}" = "IP:${identity}" ] && return 0
        done <<< "${entries}"
    else
        while IFS= read -r entry; do
            [ "${entry,,}" = "dns:${identity,,}" ] && return 0
        done <<< "${entries}"
    fi
    return 1
}

# certificate_san_require <label> <certificate> <identity>... — the single
# install-time exit for certificate identities (review fix 4): operator-provided
# and generated certificates are both rejected here when a required DNS/IP SAN
# is missing or the certificate has no SAN at all (a CommonName is not enough).
certificate_san_require() {
    local label="$1" certificate="$2" entries identity missing="" list
    shift 2
    if ! entries="$(certificate_san_entries "${certificate}")"; then
        echo -e "${RED}Error: ${label} is not a readable X.509 certificate: ${certificate}${NC}" >&2
        exit 1
    fi
    list="${entries//$'\n'/, }"
    for identity in "$@"; do
        certificate_san_covers "${entries}" "${identity}" || missing="${missing} ${identity}"
    done
    if [ -z "${entries}" ] || [ -n "${missing}" ]; then
        echo -e "${RED}Error: ${label} does not carry the required subjectAltName (deployment contract L130, compose README:101-106).${NC}" >&2
        echo "        Certificate:         ${certificate}" >&2
        echo "        Required DNS/IP SAN:${*:+ $*}" >&2
        echo "        Missing:              ${missing:- none by name, but the certificate has no SAN at all}" >&2
        echo "        Certificate SAN:      ${list:-none}" >&2
        echo "        A CommonName alone is not accepted; re-issue the certificate with these DNS/IP SANs." >&2
        exit 1
    fi
    echo -e "  ${GREEN}✓ ${label} SAN: ${list}${NC}"
}

# certificate_key_require <label> <certificate> — registry-center and
# orchestration-center refuse to start with an RSA key shorter than 3072 bits
# or an elliptic curve key shorter than 256 bits (common/cert/
# cert_validater.py). An operator bundle is checked against that rule here,
# when it is accepted, with a message that names the requirement; otherwise
# the installation stops later at the service's own validation.
certificate_key_require() {
    local label="$1" certificate="$2" text algorithm bits minimum kind
    text="$(openssl x509 -in "${certificate}" -noout -text 2>/dev/null)" || text=""
    algorithm="$(printf '%s\n' "${text}" | sed -nE 's/^ *Public Key Algorithm: *//p' | head -n 1)"
    bits="$(printf '%s\n' "${text}" | sed -nE 's/^ *Public-Key: *\(([0-9]+) bit\).*/\1/p' | head -n 1)"
    case "${algorithm}" in
        rsaEncryption) minimum=3072; kind="RSA" ;;
        id-ecPublicKey) minimum=256; kind="elliptic curve" ;;
        *)
            echo "[ERROR] ${label} uses a key algorithm the services do not accept (${algorithm:-unknown}): ${certificate}" >&2
            echo "        registry-center and orchestration-center accept RSA and ECDSA keys." >&2
            exit 1
            ;;
    esac
    if [ -z "${bits}" ] || [ "${bits}" -lt "${minimum}" ]; then
        echo "[ERROR] ${label} has a ${kind} key of ${bits:-an unknown} bits: ${certificate}" >&2
        echo "        registry-center and orchestration-center require ${kind} keys of at least ${minimum} bits." >&2
        echo "        Have the certificate re-issued with a longer key; a 2048-bit RSA key is not sufficient." >&2
        exit 1
    fi
    echo "  [OK] ${label} key: ${kind} ${bits} bits"
}

# tls_material <directory> <label> <name>... — configure.py material(): every
# named file must exist in the directory.
tls_material() {
    local directory="$1" label="$2" name
    shift 2
    for name in "$@"; do
        if [ ! -f "${directory}/${name}" ]; then
            echo -e "${RED}Error: ${label} requires ${name} in ${directory}.${NC}" >&2
            exit 1
        fi
    done
}

# install_private_file <source> <target> — copy operator material to its
# installed location with private permissions (ADR-023); the source is never
# modified and a file that is already at its target is only tightened.
install_private_file() {
    local source="$1" target="$2" current
    if [ -f "${source}" ] && [ ! "${source}" -ef "${target}" ]; then
        current="$(stat -c '%a' "${source}" 2>/dev/null || echo "")"
        if [[ "${current}" =~ ^[0-7]+$ ]] && [ $((0${current} & 077)) -ne 0 ]; then
            echo -e "  ${YELLOW}⚠ ${source} is group/other accessible; the installed copy is tightened to 0600.${NC}"
        fi
    fi
    mkdir -p "$(dirname "${target}")"
    if [ ! "${source}" -ef "${target}" ]; then
        (umask 077; cp -f "${source}" "${target}")
    fi
    chmod 600 "${target}"
}

# install_root_file <source> <target> <mode> — the nginx-side copy under
# /etc/nginx, written through run_sudo and owned by root.
install_root_file() {
    local source="$1" target="$2" mode="$3"
    if [ "${source}" -ef "${target}" ]; then
        run_sudo chmod "${mode}" "${target}"
    else
        run_sudo install -m "${mode}" "${source}" "${target}"
    fi
}

# tls_healthcheck_host_usable <host> <python> <key> — the local probe always
# verifies the certificate against HEALTHCHECK_HOST (compose README:103) and
# the service listens on 127.0.0.1 only: the host must be 127.0.0.1 or a DNS
# name that resolves to it on this host (binary has no Pod hostAliases).
tls_healthcheck_host_usable() {
    local host="$1" python_bin="$2" key="$3"
    [ "${host}" = "127.0.0.1" ] && return 0
    TLS_PROBE_HOST="${host}" TLS_PROBE_KEY="${key}" "${python_bin}" - <<'PY' || exit 1
import os
import socket
import sys

host, key = os.environ["TLS_PROBE_HOST"], os.environ["TLS_PROBE_KEY"]
try:
    addresses = sorted({info[4][0] for info in socket.getaddrinfo(host, None, proto=socket.IPPROTO_TCP)})
except OSError as exc:
    print(f"  [ERROR] {key}={host} does not resolve on this host ({exc.strerror or exc}). The service listens on 127.0.0.1 only:", file=sys.stderr)
    print("         map the probe name to 127.0.0.1 (e.g. /etc/hosts) or keep the default 127.0.0.1.", file=sys.stderr)
    raise SystemExit(1)
if "127.0.0.1" not in addresses:
    print(f"  [ERROR] {key}={host} resolves to {', '.join(addresses)}, not to 127.0.0.1 where the service listens.", file=sys.stderr)
    raise SystemExit(1)
PY
    echo -e "  ${GREEN}✓ ${key}=${host} resolves to 127.0.0.1 on this host.${NC}"
    return 0
}

# tls_self_signed_generate <service_root> <ssl_dir> <dns-names> <ip-addresses>
# — `generate_selfsign_cert.py <ssl_dir> serverAuth --dns ... --ip ...` with
# the key password supplied programmatically instead of through its getpass
# prompt, and with the dynamic SAN set of review fix 25.
tls_self_signed_generate() {
    local service_root="$1" ssl_dir="$2" dns_names="$3" ip_addresses="$4"
    (cd "${service_root}" && TLS_DIR="${ssl_dir}" TLS_KEY_PASSWORD="${CERT_PASSWORD}" \
        TLS_DNS_NAMES="${dns_names}" TLS_IPS="${ip_addresses}" "${service_root}/venv/bin/python" - <<'PY'
import os
import sys
from pathlib import Path

sys.path.insert(0, os.getcwd())
from cryptography import x509
from cryptography.hazmat.primitives import serialization

from common.cert.certificate_generator import CertificateGenerator

ssl_dir = Path(os.environ["TLS_DIR"])
password = os.environ["TLS_KEY_PASSWORD"]
dns_names = os.environ.get("TLS_DNS_NAMES", "").split()
ip_addresses = os.environ.get("TLS_IPS", "").split()
created = []


def write_new(name, data):
    fd = os.open(ssl_dir / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    created.append(ssl_dir / name)
    with os.fdopen(fd, "wb") as stream:
        stream.write(data)


try:
    # Same library call as `generate_selfsign_cert.py serverAuth --dns/--ip`:
    # the explicit lists replace the tool's loopback defaults.
    generator = CertificateGenerator(key_algorithm="RSA", dns_names=dns_names, ip_addresses=ip_addresses)
    if not generator.generate_self_signed_cert(str(ssl_dir), "serverAuth", password):
        raise SystemExit("serverAuth certificate generation failed (existing files are never overwritten)")
    created += [ssl_dir / "server_RSA.cer", ssl_dir / "server_key_RSA.pem"]
    cert_data = (ssl_dir / "server_RSA.cer").read_bytes()
    key_data = (ssl_dir / "server_key_RSA.pem").read_bytes()
    key = serialization.load_pem_private_key(key_data, password=password.encode("utf-8"))
    certificate = x509.load_pem_x509_certificate(cert_data)
    if key.public_key().public_numbers() != certificate.public_key().public_numbers():
        raise SystemExit("generated certificate does not match its private key")
    # Deployment files exactly as generate_selfsign_cert._write_deploy_files writes them for serverAuth.
    write_new("server.cer", cert_data)
    write_new("trust.cer", cert_data)
    write_new("server_key.pem", key_data)
    write_new("cert_pwd", password.encode("utf-8"))
except BaseException:
    # Remove only this run's partial bundle so nothing incomplete is left behind.
    for path in created:
        try:
            os.unlink(path)
        except OSError:
            pass
    raise
print(f"  [OK] Self-signed serverAuth bundle generated in {ssl_dir} (server.cer, trust.cer, server_key.pem, cert_pwd; 0600).")
PY
    ) || { echo -e "${RED}Error: Self-signed serverAuth generation failed in ${ssl_dir}.${NC}" >&2; exit 1; }
}

# issue_tls_client_certificate <service_root> <name> —
# `generate_selfsign_cert.py <etc/ssl> serverAuth --issue-client <name>` from
# the existing self-signed CA material: writes etc/ssl/<name>-client.cer and
# <name>-client.key (unencrypted). The password is read from cert_pwd by the
# tool itself; no prompt is involved. An existing pair is kept, never
# overwritten, and must still chain to the installed trust.cer.
issue_tls_client_certificate() {
    local service_root="$1" name="$2"
    local ssl_dir="${service_root}/etc/ssl" cert="${service_root}/etc/ssl/${name}-client.cer" key="${service_root}/etc/ssl/${name}-client.key"
    if [ -e "${cert}" ] || [ -e "${key}" ]; then
        if [ ! -f "${cert}" ] || [ ! -f "${key}" ]; then
            echo -e "${RED}Error: Incomplete existing client credential ${name}-client.cer/${name}-client.key in ${ssl_dir}. Existing files are never overwritten: move it away.${NC}" >&2
            exit 1
        fi
    else
        (cd "${service_root}" && TLS_DIR="${ssl_dir}" TLS_CLIENT_NAME="${name}" "${service_root}/venv/bin/python" - <<'PY' || exit 1
import os
import sys

sys.path.insert(0, os.getcwd())
from generate_selfsign_cert import issue_client_cert

issue_client_cert(os.environ["TLS_DIR"], os.environ["TLS_CLIENT_NAME"])
print(f"  [OK] Client certificate {os.environ['TLS_CLIENT_NAME']}-client.cer issued from the existing serverAuth CA (unencrypted key, 0600).")
PY
        ) || { echo -e "${RED}Error: Issuing the ${name} client certificate in ${ssl_dir} failed.${NC}" >&2; exit 1; }
    fi
    chmod 600 "${cert}" "${key}"
    if ! openssl verify -CAfile "${ssl_dir}/trust.cer" "${cert}" >/dev/null 2>&1; then
        echo -e "${RED}Error: ${cert} was not issued by ${ssl_dir}/trust.cer. Existing files are never overwritten: move the stale client credential away.${NC}" >&2
        exit 1
    fi
    return 0
}

# prepare_tls_bundle <ROLE> <service_root> <dns_name> <source-variable>
# Stages <service_root>/etc/ssl (compose: bind(<ROLE>_TLS_DIR, home + "/etc/ssl")).
#   <ROLE>_TLS_DIR set: the operator bundle is the source of truth. It is never
#     modified, is re-synced on every run and must be complete (configure.py:307,
#     311: server.cer, server_key.pem, cert_pwd, trust.cer; mTLS adds
#     probe-client.cer/probe-client.key; revocationlist.crl is optional).
#   <ROLE>_TLS_DIR empty: the installer's development-only self-signed bundle,
#     generated with the dynamic SAN set and kept across re-installs. Existing
#     raw, deployment and client files are never overwritten
#     (generate_selfsign_cert.py semantics); an incomplete bundle is an error.
# Both branches leave through certificate_san_require. Sets the source variable
# to none|self-signed|operator and TLS_CRL to the runtime CRL path or empty.
prepare_tls_bundle() {
    local role="$1" service_root="$2" dns_name="$3" source_name="$4"
    local -n tls_source="${source_name}"
    local https verify host ssl_dir="${service_root}/etc/ssl" source_dir="" certificate="" name identity python_bin
    local -a required=() names=() dns_names=("${dns_name}" "localhost") ip_addresses=("127.0.0.1") existing=()
    https="${CONFIG_VALUES[${role}_ENABLE_HTTPS]}"
    verify="${CONFIG_VALUES[${role}_VERIFY_CLIENT]}"
    host="${CONFIG_VALUES[${role}_HEALTHCHECK_HOST]}"
    python_bin="${service_root}/venv/bin/python"
    tls_source="none"
    TLS_CRL=""
    if [ "${https}" != "true" ]; then
        echo -e "  ${YELLOW}⚠ ${dns_name} TLS is off (${role}_ENABLE_HTTPS=false): no TLS material is generated or installed.${NC}"
        if [ "${host}" != "127.0.0.1" ]; then
            echo "  [INFO] ${role}_HEALTHCHECK_HOST=${host} is not used while ${dns_name} is HTTP (configure.py:309)."
        fi
        return 0
    fi
    command -v openssl >/dev/null 2>&1 || { echo -e "${RED}Error: openssl is required to validate the TLS material of ${dns_name}.${NC}" >&2; exit 1; }
    tls_healthcheck_host_usable "${host}" "${python_bin}" "${role}_HEALTHCHECK_HOST" || exit 1
    required=("${dns_name}" "${host}")
    # orchestration-center reaches a locally installed registry-center at
    # https://127.0.0.1:5000: with server verification on, that address must be
    # a SAN of the certificate as well (compose README:101-103).
    if [ "${role}" = "REGISTRY" ] && [ "${INSTALL_ORCHESTRATION}" = "true" ] \
        && [ "${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}" = "true" ]; then
        required+=("127.0.0.1")
    fi
    if [ -n "${CONFIG_VALUES[${role}_TLS_DIR]}" ]; then
        source_dir="$(resolve_config_path "${CONFIG_VALUES[${role}_TLS_DIR]}")"
        if [ ! -d "${source_dir}" ]; then
            echo -e "${RED}Error: ${role}_TLS_DIR must name an existing directory: ${source_dir}${NC}" >&2
            exit 1
        fi
        source_dir="$(cd "${source_dir}" && pwd)"
        names=(server.cer server_key.pem cert_pwd trust.cer)
        if [ "${verify}" = "true" ]; then names+=(probe-client.cer probe-client.key); fi
        tls_material "${source_dir}" "${role} TLS/probe" "${names[@]}"
        certificate_san_require "${dns_name} server certificate" "${source_dir}/server.cer" "${required[@]}"
        certificate_key_require "${dns_name} server certificate" "${source_dir}/server.cer"
        certificate_key_require "${dns_name} trusted CA certificate" "${source_dir}/trust.cer"
        # Nothing is written before the bundle passed its checks.
        mkdir -p "${ssl_dir}"
        chmod 700 "${ssl_dir}"
        for name in "${names[@]}" revocationlist.crl; do
            if [ -f "${source_dir}/${name}" ]; then
                install_private_file "${source_dir}/${name}" "${ssl_dir}/${name}"
            elif [ ! "${source_dir}" -ef "${ssl_dir}" ]; then
                # The installed bundle mirrors the operator directory.
                rm -f "${ssl_dir}/${name}"
            fi
        done
        tls_source="operator"
        # Validated again as the installed copy: both branches leave through the same exit.
        certificate="${ssl_dir}/server.cer"
    else
        for name in server_RSA.cer server_key_RSA.pem server.cer server_key.pem cert_pwd trust.cer probe-client.cer probe-client.key; do
            if [ -e "${ssl_dir}/${name}" ]; then existing+=("${name}"); fi
        done
        if [ "${#existing[@]}" -gt 0 ]; then
            for name in server_RSA.cer server_key_RSA.pem server.cer server_key.pem cert_pwd trust.cer; do
                if [ ! -f "${ssl_dir}/${name}" ]; then
                    echo -e "${RED}Error: Incomplete existing TLS material in ${ssl_dir} (missing ${name}). Existing raw, deployment and client files are never overwritten: move them away or set ${role}_TLS_DIR.${NC}" >&2
                    exit 1
                fi
            done
            if [ "${verify}" = "true" ] && { [ ! -e "${ssl_dir}/probe-client.cer" ] || [ ! -e "${ssl_dir}/probe-client.key" ]; }; then
                # Issuing a missing client identity never overwrites existing files.
                issue_tls_client_certificate "${service_root}" "probe"
            fi
            tls_source="self-signed"
            echo -e "  ${YELLOW}⚠ Existing ${dns_name} TLS bundle kept (etc/ssl).${NC}"
        else
            for identity in "${host}" "${PUBLIC_ACCESS_IP}"; do
                [ -n "${identity}" ] || continue
                if tls_host_is_ipv4 "${identity}"; then ip_addresses+=("${identity}"); else dns_names+=("${identity}"); fi
            done
            # CERT_PASSWORD keys a newly generated private key and travels only
            # through the process environment (ADR-023). It is validated
            # explicitly: the installer safe subset (8-256 characters with
            # upper/lower/digit, no whitespace/#/%/quotes/backslash) exceeds the
            # complexity rule of common/util/password_util.py, so the tool's
            # weak-password confirmation can never be reached. The reserved
            # config-cipher prefix is refused like generate_selfsign_cert.py.
            validate_secret CERT_PASSWORD "${CERT_PASSWORD}" || exit 1
            case "${CERT_PASSWORD}" in
                enc:v1:*) echo -e "${RED}Error: CERT_PASSWORD must not start with the reserved config-cipher prefix enc:v1:.${NC}" >&2; exit 1 ;;
            esac
            mkdir -p "${ssl_dir}"
            chmod 700 "${ssl_dir}"
            tls_self_signed_generate "${service_root}" "${ssl_dir}" "${dns_names[*]}" "${ip_addresses[*]}"
            if [ "${verify}" = "true" ]; then issue_tls_client_certificate "${service_root}" "probe"; fi
            tls_source="self-signed"
            echo "       Development material only: set ${role}_TLS_DIR to a CA-issued bundle for production (deployment contract L114, L128)."
        fi
        certificate="${ssl_dir}/server.cer"
    fi
    certificate_san_require "${dns_name} server certificate" "${certificate}" "${required[@]}"
    if [ -f "${ssl_dir}/revocationlist.crl" ]; then TLS_CRL="etc/ssl/revocationlist.crl"; fi
    find "${ssl_dir}" -maxdepth 1 -type f -exec chmod 600 {} + 2>/dev/null || true
    echo -e "  ${GREEN}✓ ${dns_name} TLS bundle ready in ${ssl_dir} (source: ${tls_source}; verify_client=${verify}${TLS_CRL:+; CRL=${TLS_CRL}}).${NC}"
    return 0
}

# prepare_registry_client_bundle <registry_url> — the material
# orchestration-center uses to reach registry-center (compose: bind(
# REGISTRY_CLIENT_TLS_DIR, home + "/etc/registry_tls"), configure.py:292-304).
# trust.cer is installed and REGISTRY_CA_FILE injected only while
# ORCH_CLIENT_VERIFY_SERVER=true (deployment contract L86: switching verification
# off never injects the CA, and "verification off + CA still specified" is
# rejected). client.cer/client_key.pem are required and injected whenever
# registry-center verifies clients, independently of the verification switch.
# A locally installed self-signed registry bundle issues the client identity
# with --issue-client (review fix 33); operator material is only checked.
prepare_registry_client_bundle() {
    local registry_url="$1" client_dir="${ORC_ROOT_DIR}/etc/registry_tls" source_dir=""
    local need_trust=false need_client=false scheme
    REGISTRY_CA_FILE=""
    REGISTRY_CLIENT_CERT=""
    REGISTRY_CLIENT_KEY=""
    REGISTRY_CLIENT_TLS_SOURCE="none"
    scheme="${registry_url%%:*}"
    if [ "${scheme}" != "https" ]; then
        if [ "${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]}" = "true" ]; then
            echo -e "${RED}Error: REGISTRY_VERIFY_CLIENT=true requires an HTTPS registry-center URL: ${registry_url}${NC}" >&2
            exit 1
        fi
        echo -e "  ${YELLOW}⚠ registry-center is reached over HTTP (${registry_url}): no client TLS material.${NC}"
        return 0
    fi
    [ "${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}" = "true" ] && need_trust=true
    [ "${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]}" = "true" ] && need_client=true
    mkdir -p "${client_dir}"
    chmod 700 "${client_dir}"
    if [ -n "${CONFIG_VALUES[REGISTRY_CLIENT_TLS_DIR]}" ]; then
        source_dir="$(resolve_config_path "${CONFIG_VALUES[REGISTRY_CLIENT_TLS_DIR]}")"
        if [ ! -d "${source_dir}" ]; then
            echo -e "${RED}Error: REGISTRY_CLIENT_TLS_DIR must name an existing directory: ${source_dir}${NC}" >&2
            exit 1
        fi
        source_dir="$(cd "${source_dir}" && pwd)"
        if [ "${need_trust}" != "true" ] && [ -f "${source_dir}/trust.cer" ]; then
            echo -e "${RED}Error: ORCH_CLIENT_VERIFY_SERVER=false but REGISTRY_CLIENT_TLS_DIR still specifies a CA (${source_dir}/trust.cer).${NC}" >&2
            echo "        Disabling server verification and specifying a CA is not a valid combination (deployment contract L86, configure.py:296-304):" >&2
            echo "        remove trust.cer from the client bundle, or re-enable ORCH_CLIENT_VERIFY_SERVER." >&2
            exit 1
        fi
        if [ "${need_trust}" = "true" ]; then
            tls_material "${source_dir}" "Registry client" trust.cer
            install_private_file "${source_dir}/trust.cer" "${client_dir}/trust.cer"
        fi
        if [ "${need_client}" = "true" ]; then
            tls_material "${source_dir}" "Registry client mTLS" client.cer client_key.pem
            install_private_file "${source_dir}/client.cer" "${client_dir}/client.cer"
            install_private_file "${source_dir}/client_key.pem" "${client_dir}/client_key.pem"
            # An encrypted client key needs its password, both for the check the
            # installer makes before orchestration-center starts and for the
            # service itself (REGISTRY_CLIENT_KEY_PASSWORD). The bundle carries it
            # in cert_pwd; an unencrypted key has no such file.
            if [ -f "${source_dir}/cert_pwd" ]; then
                ORCH_PRIVATE[REGISTRY_CLIENT_KEY_PASSWORD]="$(tr -d '\r\n' < "${source_dir}/cert_pwd")"
            else
                unset 'ORCH_PRIVATE[REGISTRY_CLIENT_KEY_PASSWORD]'
            fi
        fi
        REGISTRY_CLIENT_TLS_SOURCE="operator bundle ${source_dir}"
    elif [ "${INSTALL_REGISTRY}" = "true" ] && [ "${REGISTRY_TLS_SOURCE}" = "self-signed" ]; then
        if [ "${need_trust}" = "true" ]; then
            install_private_file "${REG_ROOT_DIR}/etc/ssl/trust.cer" "${client_dir}/trust.cer"
        fi
        if [ "${need_client}" = "true" ]; then
            issue_tls_client_certificate "${REG_ROOT_DIR}" "orchestration"
            install_private_file "${REG_ROOT_DIR}/etc/ssl/orchestration-client.cer" "${client_dir}/client.cer"
            install_private_file "${REG_ROOT_DIR}/etc/ssl/orchestration-client.key" "${client_dir}/client_key.pem"
        fi
        REGISTRY_CLIENT_TLS_SOURCE="issued from the local self-signed registry-center CA"
    elif [ "${need_trust}" = "true" ] || [ "${need_client}" = "true" ]; then
        echo -e "${RED}Error: REGISTRY_CLIENT_TLS_DIR is required for registry TLS (configure.py:303-304): registry-center is HTTPS with ORCH_CLIENT_VERIFY_SERVER=${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]} and REGISTRY_VERIFY_CLIENT=${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]},${NC}" >&2
        echo "        but the client bundle is empty while the registry certificate is not a locally generated self-signed bundle (operator bundle or external registry-center)." >&2
        echo "        Provide trust.cer (server verification) and/or client.cer with client_key.pem (registry mTLS) in REGISTRY_CLIENT_TLS_DIR." >&2
        exit 1
    else
        echo -e "  ${YELLOW}⚠ registry-center is HTTPS but orchestration-center neither verifies its certificate nor presents a client certificate (ORCH_CLIENT_VERIFY_SERVER=false, REGISTRY_VERIFY_CLIENT=false); REGISTRY_CA_FILE is not injected.${NC}"
        REGISTRY_CLIENT_TLS_SOURCE="none (server verification disabled, no client certificate)"
        return 0
    fi
    # The installed bundle mirrors the configuration: no stale trust or identity file.
    if [ ! "${source_dir}" -ef "${client_dir}" ]; then
        if [ "${need_trust}" != "true" ]; then rm -f "${client_dir}/trust.cer"; fi
        if [ "${need_client}" != "true" ]; then rm -f "${client_dir}/client.cer" "${client_dir}/client_key.pem"; fi
    fi
    if [ "${need_trust}" = "true" ]; then REGISTRY_CA_FILE="${client_dir}/trust.cer"; fi
    if [ "${need_client}" = "true" ]; then
        REGISTRY_CLIENT_CERT="${client_dir}/client.cer"
        REGISTRY_CLIENT_KEY="${client_dir}/client_key.pem"
    fi
    echo -e "  ${GREEN}✓ orchestration-center -> registry-center TLS material ready in ${client_dir} (source: ${REGISTRY_CLIENT_TLS_SOURCE}; server verification=${need_trust}; client certificate=${need_client}).${NC}"
    return 0
}

# proxy_tls_directives <role> <dns_name> <verify> <client> <password_file> <bundle>
# — the nginx proxy_ssl lines of one HTTPS upstream, directive for directive the
# tls_proxy() rendering of configure.py:94-106. Without a bundle only the
# explicit "proxy_ssl_verify off" remains (configure.py:92).
proxy_tls_directives() {
    local role="$1" dns_name="$2" verify="$3" client="$4" password_file="$5" bundle="$6"
    local target="${NGINX_PKI_DIR}/${role,,}"
    if [ "${bundle}" != "true" ]; then
        printf '\n\n        proxy_ssl_verify off;\n'
        return 0
    fi
    printf '\n\n        # nginx -> %s TLS (configure.py:94-106)\n' "${dns_name}"
    printf '        proxy_ssl_server_name on;\n'
    printf '        proxy_ssl_name %s;\n' "${dns_name}"
    if [ "${verify}" = "true" ]; then
        printf '        proxy_ssl_verify on;\n'
        printf '        proxy_ssl_verify_depth 5;\n'
        printf '        proxy_ssl_trusted_certificate %s/trust.cer;\n' "${target}"
    else
        printf '        proxy_ssl_verify off;\n'
    fi
    if [ "${client}" = "true" ]; then
        printf '        proxy_ssl_certificate %s/client.cer;\n' "${target}"
        printf '        proxy_ssl_certificate_key %s/client_key.pem;\n' "${target}"
        if [ "${password_file}" = "true" ]; then
            printf '        proxy_ssl_password_file %s/cert_pwd;\n' "${target}"
        fi
    fi
    return 0
}

# install_nginx_proxy_bundle <ROLE> <service_root> <dns_name> <bundle_source>
# <source-variable> <block-variable> — nginx's material for one HTTPS upstream
# (compose tls_proxy, configure.py:87-107), installed under /etc/nginx/pki/<role>/
# which the rendered conf references. BACKEND_VERIFY_SERVER decides trust.cer,
# <ROLE>_VERIFY_CLIENT decides the nginx client certificate; both come from
# <ROLE>_PROXY_TLS_DIR (operator) or from the local self-signed backend bundle.
# An HTTP backend gets no proxy_ssl directive at all.
install_nginx_proxy_bundle() {
    local role="$1" service_root="$2" dns_name="$3" bundle_source="$4" source_name="$5" block_name="$6"
    local target="${NGINX_PKI_DIR}/${role,,}" verify client source_dir="" trust="" cert="" key="" password_file=false bundle=false
    local ssl_dir="${service_root}/etc/ssl" proxy_source="none" block=""
    # The source description and the directive block are stored through dynamic
    # names (printf -v) into the caller's variables.
    printf -v "${source_name}" '%s' "${proxy_source}"
    printf -v "${block_name}" '%s' ""
    if [ "${CONFIG_VALUES[${role}_ENABLE_HTTPS]}" != "true" ]; then
        echo -e "  ${YELLOW}⚠ nginx -> ${dns_name}: HTTP backend, no proxy_ssl directive is rendered.${NC}"
        return 0
    fi
    verify="${CONFIG_VALUES[BACKEND_VERIFY_SERVER]}"
    client="${CONFIG_VALUES[${role}_VERIFY_CLIENT]}"
    if [ -n "${CONFIG_VALUES[${role}_PROXY_TLS_DIR]}" ]; then
        source_dir="$(resolve_config_path "${CONFIG_VALUES[${role}_PROXY_TLS_DIR]}")"
        if [ ! -d "${source_dir}" ]; then
            echo -e "${RED}Error: ${role}_PROXY_TLS_DIR must name an existing directory: ${source_dir}${NC}" >&2
            exit 1
        fi
        source_dir="$(cd "${source_dir}" && pwd)"
        bundle=true
        if [ "${verify}" = "true" ]; then
            tls_material "${source_dir}" "${role} proxy TLS" trust.cer
            trust="${source_dir}/trust.cer"
        elif [ -f "${source_dir}/trust.cer" ]; then
            echo -e "  ${YELLOW}⚠ BACKEND_VERIFY_SERVER=false: trust.cer in ${source_dir} is not used; nginx does not verify the ${dns_name} certificate.${NC}"
        fi
        if [ "${client}" = "true" ]; then
            tls_material "${source_dir}" "${role} proxy mTLS" client.cer client_key.pem
            cert="${source_dir}/client.cer"
            key="${source_dir}/client_key.pem"
            if [ -f "${source_dir}/cert_pwd" ]; then password_file=true; fi
        fi
        proxy_source="operator bundle ${source_dir}"
    elif [ "${bundle_source}" = "self-signed" ]; then
        if [ "${verify}" = "true" ]; then trust="${ssl_dir}/trust.cer"; fi
        if [ "${client}" = "true" ]; then
            issue_tls_client_certificate "${service_root}" "nginx"
            cert="${ssl_dir}/nginx-client.cer"
            key="${ssl_dir}/nginx-client.key"
        fi
        if [ -n "${trust}" ] || [ -n "${cert}" ]; then bundle=true; fi
        proxy_source="issued from the local self-signed ${dns_name} CA"
    elif [ "${verify}" = "true" ]; then
        echo -e "${RED}Error: ${role}_PROXY_TLS_DIR is required for upstream CA verification (configure.py:88-90): BACKEND_VERIFY_SERVER=true with an HTTPS ${dns_name}.${NC}" >&2
        exit 1
    elif [ "${client}" = "true" ]; then
        echo -e "${RED}Error: ${role}_PROXY_TLS_DIR is required for proxy mTLS (configure.py:101-102): ${role}_VERIFY_CLIENT=true needs the nginx client certificate client.cer/client_key.pem.${NC}" >&2
        exit 1
    else
        echo -e "  ${YELLOW}⚠ nginx -> ${dns_name}: BACKEND_VERIFY_SERVER=false and ${role}_VERIFY_CLIENT=false; nginx neither verifies the ${dns_name} certificate nor presents a client certificate.${NC}"
        proxy_source="none (server verification disabled, no client certificate)"
    fi
    # Command substitution strips the trailing newline; the block ends with one
    # so the following "    }" stays on its own line.
    # Command substitution strips the trailing newline; it is added back so the
    # following "    }" of the location stays on its own line.
    block="$(proxy_tls_directives "${role}" "${dns_name}" "${verify}" "${client}" "${password_file}" "${bundle}")"$'\n'
    printf -v "${block_name}" '%s' "${block}"
    printf -v "${source_name}" '%s' "${proxy_source}"
    if [ "${bundle}" = "true" ]; then
        run_sudo mkdir -p "${target}"
        run_sudo chmod 700 "${target}"
        if [ -n "${trust}" ]; then
            install_root_file "${trust}" "${target}/trust.cer" 0600
        else
            run_sudo rm -f "${target}/trust.cer"
        fi
        if [ -n "${cert}" ]; then
            install_root_file "${cert}" "${target}/client.cer" 0600
            install_root_file "${key}" "${target}/client_key.pem" 0600
            if [ "${password_file}" = "true" ]; then
                install_root_file "${source_dir}/cert_pwd" "${target}/cert_pwd" 0600
            else
                run_sudo rm -f "${target}/cert_pwd"
            fi
        else
            run_sudo rm -f "${target}/client.cer" "${target}/client_key.pem" "${target}/cert_pwd"
        fi
        echo -e "  ${GREEN}✓ nginx -> ${dns_name} TLS bundle installed in ${target} (source: ${proxy_source}; verify=${verify}; client certificate=$([ -n "${cert}" ] && echo yes || echo no); root, 0600).${NC}"
    fi
    return 0
}

# prepare_public_tls — the certificate nginx presents on the public entry
# (compose: bind(PUBLIC_TLS_DIR, "/etc/nginx/pki/public"), configure.py:413-417);
# this installer keeps its historical /etc/nginx/ssl/cert.pem|key.pem location.
# An operator bundle (server.cer, server_key.pem, optional cert_pwd) replaces
# the installed copy on every run and must carry a subjectAltName. Without
# PUBLIC_TLS_DIR an existing certificate is kept and a missing one is generated
# with DNS/IP SANs for localhost, this host's name and address and the host of
# REGISTRY_PUBLIC_BASE_URL (review fix 25); the SAN of the public certificate
# must match the browser address (compose README:105-106).
prepare_public_tls() {
    local nginx_ssl_dir="/etc/nginx/ssl" source_dir="" certificate="" san_dns="DNS:localhost" san_ip="IP:127.0.0.1"
    local base_host="" candidate entries has_pwd=false
    PUBLIC_TLS_BLOCK="    ssl_certificate ${nginx_ssl_dir}/cert.pem;
    ssl_certificate_key ${nginx_ssl_dir}/key.pem;"
    PUBLIC_TLS_SOURCE=""
    PUBLIC_TLS_SAN=""
    if [ -n "${REGISTRY_PUBLIC_BASE_URL}" ]; then
        base_host="${REGISTRY_PUBLIC_BASE_URL#*://}"
        base_host="${base_host%%/*}"
        base_host="${base_host%%:*}"
        if tls_host_is_ipv4 "${base_host}"; then
            :
        elif tls_host_is_name "${base_host}"; then
            base_host="${base_host,,}"
        else
            base_host=""
        fi
    fi
    command -v openssl >/dev/null 2>&1 || { echo -e "${RED}Error: openssl is required for the public entry certificate.${NC}" >&2; exit 1; }
    if [ -n "${CONFIG_VALUES[PUBLIC_TLS_DIR]}" ]; then
        source_dir="$(resolve_config_path "${CONFIG_VALUES[PUBLIC_TLS_DIR]}")"
        if [ ! -d "${source_dir}" ]; then
            echo -e "${RED}Error: PUBLIC_TLS_DIR must name an existing directory: ${source_dir}${NC}" >&2
            exit 1
        fi
        source_dir="$(cd "${source_dir}" && pwd)"
        tls_material "${source_dir}" "Public HTTPS" server.cer server_key.pem
        certificate_san_require "Public entry certificate" "${source_dir}/server.cer" ${base_host:+"${base_host}"}
        if [ -f "${source_dir}/cert_pwd" ]; then has_pwd=true; fi
        run_sudo mkdir -p "${nginx_ssl_dir}"
        install_root_file "${source_dir}/server.cer" "${nginx_ssl_dir}/cert.pem" 0644
        install_root_file "${source_dir}/server_key.pem" "${nginx_ssl_dir}/key.pem" 0600
        if [ "${has_pwd}" = "true" ]; then
            install_root_file "${source_dir}/cert_pwd" "${nginx_ssl_dir}/cert_pwd" 0600
            PUBLIC_TLS_BLOCK="${PUBLIC_TLS_BLOCK}
    ssl_password_file ${nginx_ssl_dir}/cert_pwd;"
        else
            run_sudo rm -f "${nginx_ssl_dir}/cert_pwd"
        fi
        PUBLIC_TLS_SOURCE="operator bundle ${source_dir}"
    elif [ -f "${nginx_ssl_dir}/cert.pem" ] || [ -f "${nginx_ssl_dir}/key.pem" ]; then
        if [ ! -f "${nginx_ssl_dir}/cert.pem" ] || [ ! -f "${nginx_ssl_dir}/key.pem" ]; then
            echo -e "${RED}Error: Incomplete existing public certificate in ${nginx_ssl_dir} (cert.pem and key.pem are both required). Existing files are never overwritten: move them away or set PUBLIC_TLS_DIR.${NC}" >&2
            exit 1
        fi
        PUBLIC_TLS_SOURCE="existing certificate"
        echo -e "  ${GREEN}✓ SSL certificate already exists at ${nginx_ssl_dir}${NC}"
        # An operator key installed by an earlier run keeps its password file.
        if [ -f "${nginx_ssl_dir}/cert_pwd" ]; then
            PUBLIC_TLS_BLOCK="${PUBLIC_TLS_BLOCK}
    ssl_password_file ${nginx_ssl_dir}/cert_pwd;"
        fi
        entries="$(certificate_san_entries "${nginx_ssl_dir}/cert.pem")" || entries=""
        if [ -z "${entries}" ]; then
            echo -e "  ${YELLOW}⚠ The existing ${nginx_ssl_dir}/cert.pem has no subjectAltName; current browsers reject it. Move it away to regenerate a certificate with SANs, or set PUBLIC_TLS_DIR.${NC}"
        elif [ -n "${base_host}" ] && ! certificate_san_covers "${entries}" "${base_host}"; then
            echo -e "  ${YELLOW}⚠ The existing ${nginx_ssl_dir}/cert.pem does not name ${base_host} (REGISTRY_PUBLIC_BASE_URL); browsers on that address reject it.${NC}"
        fi
    else
        for candidate in "$(hostname -s 2>/dev/null || true)" "$(hostname -f 2>/dev/null || true)" "${base_host}"; do
            if tls_host_is_name "${candidate}"; then san_dns="${san_dns},DNS:${candidate,,}"; fi
        done
        if [ -n "${PUBLIC_ACCESS_IP}" ]; then san_ip="${san_ip},IP:${PUBLIC_ACCESS_IP}"; fi
        if tls_host_is_ipv4 "${base_host}"; then san_ip="${san_ip},IP:${base_host}"; fi
        echo -e "  ${YELLOW}Generating self-signed SSL certificate...${NC}"
        run_sudo mkdir -p "${nginx_ssl_dir}"
        if ! run_sudo openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
            -keyout "${nginx_ssl_dir}/key.pem" -out "${nginx_ssl_dir}/cert.pem" \
            -subj "/CN=localhost" -addext "subjectAltName=${san_dns},${san_ip}" 2>/dev/null; then
            echo -e "${RED}Error: Failed to generate SSL certificate.${NC}" >&2
            exit 1
        fi
        if [ ! -f "${nginx_ssl_dir}/cert.pem" ] || [ ! -f "${nginx_ssl_dir}/key.pem" ]; then
            echo -e "${RED}Error: Failed to generate SSL certificate.${NC}" >&2
            exit 1
        fi
        # The private key is unencrypted at rest; protect it (ADR-023).
        run_sudo chmod 600 "${nginx_ssl_dir}/key.pem"
        run_sudo chmod 644 "${nginx_ssl_dir}/cert.pem"
        run_sudo rm -f "${nginx_ssl_dir}/cert_pwd"
        certificate_san_require "Public entry certificate" "${nginx_ssl_dir}/cert.pem" localhost ${base_host:+"${base_host}"} \
            ${PUBLIC_ACCESS_IP:+"${PUBLIC_ACCESS_IP}"}
        PUBLIC_TLS_SOURCE="self-signed demonstration certificate"
    fi
    entries="$(certificate_san_entries "${nginx_ssl_dir}/cert.pem")" || entries=""
    PUBLIC_TLS_SAN="${entries//$'\n'/, }"
    return 0
}

# nginx_api_common <marker:gateway|none> — directives shared by every proxied
# API location (configure.py:133-145): HTTP/1.1 with an empty Connection header
# (R8: the fixed portal dist uses EventSource/SSE, not WebSocket), the caller's
# account Bearer unchanged (deployment contract L181), no buffering and one
# read timeout for all streaming routes. Review fix 14: 3600s is the only value.
nginx_api_common() {
    cat << 'NGINX_EOF'
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Authorization $http_authorization;
NGINX_EOF
    if [ "$1" = "gateway" ]; then
        cat << 'NGINX_EOF'
        # The browser gateway marker is always overwritten; orchestration-center
        # treats it as a restriction only, never as an identity (deployment
        # contract L181, configure.py:127-129).
        proxy_set_header X-OpenAN-Browser-Gateway "1";
NGINX_EOF
    fi
    cat << 'NGINX_EOF'
        gzip off;
        proxy_buffering off;
        proxy_read_timeout 3600s;
NGINX_EOF
}

# nginx_close_location <tls-block> — the proxy_ssl lines of the upstream and
# the closing brace. An HTTP backend has an empty block.
nginx_close_location() {
    local block="$1"
    if [ -n "${block}" ]; then
        printf '%s' "${block}"
        # The closing brace must start its own line whatever the caller passed.
        case "${block}" in *$'\n') ;; *) printf '\n' ;; esac
    fi
    cat << 'NGINX_EOF'
    }

NGINX_EOF
}

# nginx_prefix_location <prefix> <proxy_pass-target> <tls-block> <marker>
# — a plain prefix proxy: a target ending in "/" strips the prefix
# (compose: "A trailing slash strips only the proxy prefix"), a target without
# a URI forwards the request URI unchanged. ^~ keeps API paths away from the
# static regex locations.
nginx_prefix_location() {
    printf '    location ^~ %s {\n        proxy_pass %s;\n' "$1" "$2"
    nginx_api_common "$4"
    nginx_close_location "$3"
}

# nginx_gateway_location <prefix> <backend-origin> <base-path|empty> <tls-block>
# — portal gateway mode with prefix strip (default.conf.template:44-60 and
# 62-78): /<prefix>/<rest> reaches the backend as /<rest>. A backend reached
# under a base path (an external registry-center URL with a path) receives
# /<base-path>/<rest>: the path is folded into the rewrite, because a
# proxy_pass in a regular-expression location must not carry a URI part.
nginx_gateway_location() {
    local prefix="$1" origin="$2" base="$3" target="/\$2"
    if [ -n "${base}" ]; then target="/${base#/}/\$2"; fi
    cat << NGINX_EOF
    location ~ ^${prefix}(/|\$)(.*)\$ {
        rewrite ^${prefix}(/|\$)(.*)\$ ${target} break;
        proxy_pass ${origin};
NGINX_EOF
    nginx_api_common gateway
    nginx_close_location "$4"
}

# render_nginx_conf — the OpenAN entry as one server block in conf.d. The
# single nginx of a native deployment replaces the portal container's own
# nginx; the two entrypoint files are not copied (design section 3.2).
#   http part  log_format without query strings, the http-context item of the
#              Compose global block (configure.py:180-192). The Compose
#              resolver 127.0.0.11 is Docker's embedded DNS and is not
#              reproduced (review fix 15); upstream addresses are literal.
#   listener   PUBLIC_BIND/PUBLIC_PORT and, with PUBLIC_ENABLE_HTTPS, the
#              certificate block of prepare_public_tls.
#   API        default.conf.template:44-97 routes, one SSE policy, the account
#              Bearer and the browser gateway marker; /registry/ keeps the
#              historical prefix. Beyond the template: /api/registry-center/,
#              the gateway the fixed portal dist's registry-center plugin
#              declares (see nginx_gateway_location /api/registry-center).
#              /api/v1/orchestrate/ is the Compose public API path
#              (configure.py:321, no gateway marker); in portal mode the exact
#              /registry answers that plugin's page route.
#   static     portal: SPA with a no-store entry document, immutable hashed
#              assets (configure.py:168-179) and no-cache/CORS plugin bundles
#              (default.conf.template:99-106). workflow-designer: the previous
#              static hosting, unchanged.
# client_max_body_size and the headers are set on this server only, so other
# sites of the host keep their own limits. The security response headers
# (issue #55) are the Compose set; X-XSS-Protection is deliberately not
# added: the Compose renderer omits the deprecated filter (configure.py:217).
nginx_security_headers() {
    cat << 'NGINX_EOF'
    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options SAMEORIGIN always;
    add_header Content-Security-Policy "default-src 'self'; frame-ancestors 'self'" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Permissions-Policy "camera=(), microphone=(), geolocation=(), payment=()" always;
NGINX_EOF
}

render_nginx_conf() {
    cat << 'NGINX_EOF'
# OpenAN public entry, rendered by install.sh.
log_format openan_safe '$remote_addr $request_method $uri $status';

server {
NGINX_EOF
    if [ "${PUBLIC_ENABLE_HTTPS}" = "true" ]; then
        printf '    listen %s:%s ssl;\n' "${PUBLIC_BIND}" "${PUBLIC_PORT}"
    else
        printf '    listen %s:%s;\n' "${PUBLIC_BIND}" "${PUBLIC_PORT}"
    fi
    cat << 'NGINX_EOF'
    server_name _;
    root /var/www/openan;
    index index.html;
    access_log /var/log/nginx/access.log openan_safe;
    client_max_body_size 50m;
NGINX_EOF
    nginx_security_headers
    if [ -n "${PUBLIC_TLS_BLOCK}" ]; then
        printf '%s\n\n' "${PUBLIC_TLS_BLOCK}"
    else
        echo
    fi
    if [ "${FRONTEND_TYPE_EFFECTIVE}" = "portal" ]; then
        cat << 'NGINX_EOF'
    # Orchestration Center, gateway mode: /api/orchestrate/<rest> reaches the
    # backend as /<rest> (portal core, auth and SSE streams).
NGINX_EOF
        nginx_gateway_location /api/orchestrate "${BACKEND_ORIGIN}" "${BACKEND_BASE}" "${ORCH_PROXY_TLS_BLOCK}"
        cat << 'NGINX_EOF'
    # Registry Center, gateway mode (the portal adds /api/registry/,
    # configure.py:318-319): /api/registry/<rest> reaches registry-center as /<rest>.
NGINX_EOF
        nginx_gateway_location /api/registry "${REGISTRY_ORIGIN}" "${REGISTRY_BASE}" "${REGISTRY_PROXY_TLS_BLOCK}"
        cat << 'NGINX_EOF'
    # Registry Center, gateway of its portal plugin. The fixed portal dist
    # declares "backend.gateway": "/api/registry-center"
    # (plugins/registry-center/plugin.manifest.json) and the portal core uses
    # that value as the axios baseURL, so the plugin's calls arrive as
    # /api/registry-center/rest/v1/registry-center/<rest>. This prefix is not
    # in default.conf.template and ^/api/registry(/|$) does not cover it.
    # Verified statically on dist v1.0.0 (pinned above); re-check when the
    # portal version or its hash changes.
NGINX_EOF
        nginx_gateway_location /api/registry-center "${REGISTRY_ORIGIN}" "${REGISTRY_BASE}" "${REGISTRY_PROXY_TLS_BLOCK}"
        cat << 'NGINX_EOF'
    # Orchestration Center, direct path of the orchestration-center plugin in
    # integrated mode: forwarded unchanged. The exact prefix redirects so it is
    # not swallowed by the static rules (configure.py:124-126, 131).
    location = /rest/v1/orchestrate { return 308 /rest/v1/orchestrate/; }
NGINX_EOF
        nginx_prefix_location /rest/v1/orchestrate/ "${BACKEND_URL}" "${ORCH_PROXY_TLS_BLOCK}" gateway
    else
        cat << 'NGINX_EOF'
    # Orchestration backend API (trailing slash strips /api/orchestrate prefix)
NGINX_EOF
        nginx_prefix_location /api/orchestrate/ "${ORCH_BACKEND_SCHEME}://127.0.0.1:5001/" "${ORCH_PROXY_TLS_BLOCK}" gateway
    fi
    cat << 'NGINX_EOF'
    # Orchestration Center public API path (configure.py:321), forwarded
    # unchanged: /api/v1/orchestrate/<rest>, for example the psop callback
    # path. As in Compose it carries no browser gateway marker: a Bearer is
    # required here and a session cookie is not authorization.
    location = /api/v1/orchestrate { return 308 /api/v1/orchestrate/; }
NGINX_EOF
    nginx_prefix_location /api/v1/orchestrate/ "${BACKEND_URL}" "${ORCH_PROXY_TLS_BLOCK}" none
    cat << 'NGINX_EOF'
    # Registry Center (trailing slash strips the /registry prefix)
NGINX_EOF
    nginx_prefix_location /registry/ "${REGISTRY_URL}/" "${REGISTRY_PROXY_TLS_BLOCK}" none
    if [ "${FRONTEND_TYPE_EFFECTIVE}" = "portal" ]; then
        cat << 'NGINX_EOF'

    # Page route of the registry-center plugin: its manifest declares "/registry"
    # and no route below it. /registry/ (with the slash) stays the API prefix; a
    # proxy location named with a trailing slash makes nginx redirect /registry
    # to /registry/, which took a direct open or a reload of the page to
    # registry-center instead of the portal.
    location = /registry {
        try_files $uri /index.html;
    }

    # Portal static site. The entry document is never cached and
    # content-hashed assets are immutable (configure.py:168-179). Each of
    # these locations declares add_header, which stops nginx from inheriting
    # the server-level headers: the security set is repeated in each one.
    location = /index.html {
        add_header Cache-Control "no-store";
NGINX_EOF
        nginx_security_headers
        cat << 'NGINX_EOF'
    }

    # Plugin bundles: no-cache (hot update) and CORS for remote debugging
    # (default.conf.template:99-106). ^~ keeps them out of the asset regex.
    location ^~ /plugins/ {
        add_header Cache-Control "no-cache";
        add_header Access-Control-Allow-Origin *;
NGINX_EOF
        nginx_security_headers
        cat << 'NGINX_EOF'
        try_files $uri =404;
    }

    # The regex is quoted: an unquoted "{" starts a block for the nginx parser.
    location ~ "^/assets/[^/]+-[A-Za-z0-9_-]{8,}\.(js|css|svg|png|jpg|woff2)$" {
        try_files $uri =404;
        add_header Cache-Control "public, max-age=31536000, immutable";
NGINX_EOF
        nginx_security_headers
        cat << 'NGINX_EOF'
    }

    # SPA fallback
    location / {
        try_files $uri $uri/ /index.html;
    }
NGINX_EOF
    else
        cat << 'NGINX_EOF'

    # Frontend (workflow-designer static files, see ADR-014)
    location / {
        try_files $uri $uri/ /index.html;
    }
NGINX_EOF
    fi
    cat << 'NGINX_EOF'
}
NGINX_EOF
}

# backup_nginx_default_site — Debian/Ubuntu ship a default server. It is moved
# out of the way instead of deleted (review fix 44) so uninstall.sh can restore
# it. The backup must not stay in sites-enabled/: nginx includes every file
# there, which would keep the default site active.
backup_nginx_default_site() {
    if [ -e "${NGINX_DEFAULT_BACKUP}" ]; then
        if [ -e "${NGINX_DEFAULT_SITE}" ]; then
            echo -e "  ${YELLOW}⚠ ${NGINX_DEFAULT_BACKUP} already exists: ${NGINX_DEFAULT_SITE} is left in place and is not backed up again.${NC}"
        fi
        return 0
    fi
    [ -e "${NGINX_DEFAULT_SITE}" ] || return 0
    run_sudo mkdir -p "$(dirname "${NGINX_DEFAULT_BACKUP}")"
    if run_sudo mv "${NGINX_DEFAULT_SITE}" "${NGINX_DEFAULT_BACKUP}"; then
        echo -e "  ${GREEN}✓${NC} nginx default site moved to ${NGINX_DEFAULT_BACKUP}; uninstall.sh restores it."
    else
        echo -e "  ${YELLOW}⚠ Could not move ${NGINX_DEFAULT_SITE} away; remove it manually if it conflicts with the OpenAN entry.${NC}"
    fi
}

# deploy_webroot <source-dir> — replace /var/www/openan with one frontend
# (ADR-014: nginx cannot traverse a user home, so the files are copied with
# world-readable permissions). The webroot holds exactly one frontend: a clean
# directory keeps a previous portal (plugins/, hashed assets) from mixing with
# designer files or the other way round.
deploy_webroot() {
    local source_dir="$1"
    if [ ! -f "${source_dir}/index.html" ]; then
        echo -e "${RED}Error: ${source_dir} has no index.html; refusing to deploy an incomplete frontend.${NC}" >&2
        exit 1
    fi
    run_sudo mkdir -p "${NGINX_WEBROOT}"
    run_sudo find "${NGINX_WEBROOT}" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
    run_sudo cp -r "${source_dir}/." "${NGINX_WEBROOT}/"
    run_sudo chmod -R 755 "${NGINX_WEBROOT}"
    echo -e "  ${GREEN}✓${NC} Static assets deployed to ${NGINX_WEBROOT}/"
}

# portal_stage_root <directory> — echo the directory that holds the release
# payload (index.html, assets/, plugins/): the archive root of the GitHub
# release, or its single top-level directory as pack.sh writes it for the
# offline installer. Failure prints why and returns 1.
portal_stage_root() {
    local directory="$1" entry
    local -a top_levels=()
    if [ -f "${directory}/index.html" ]; then
        printf '%s\n' "${directory}"
        return 0
    fi
    while IFS= read -r -d '' entry; do
        top_levels+=("${entry}")
    done < <(find "${directory}" -mindepth 1 -maxdepth 1 -print0)
    if [ "${#top_levels[@]}" -ne 1 ] || [ ! -d "${top_levels[0]}" ] || [ ! -f "${top_levels[0]}/index.html" ]; then
        echo "the release must contain index.html, assets/ and plugins/ at its root or in one top-level directory" >&2
        return 1
    fi
    printf '%s\n' "${top_levels[0]}"
}

# stage_portal_dist <verified-tarball> — unpack a verified release into a
# private temporary directory and check the payload layout of
# build-portal-image.sh:175-180 (index.html, plugins/). Sets PORTAL_DIST_DIR to
# the temporary directory and PORTAL_DIST_ROOT to the payload directory inside
# it, for the caller to deploy and remove.
stage_portal_dist() {
    local tarball="$1"
    PORTAL_DIST_DIR="$(mktemp -d "${SCRIPT_DIR}/.portal-dist.XXXXXX")"
    PORTAL_DIST_ROOT=""
    if ! tar -xzf "${tarball}" -C "${PORTAL_DIST_DIR}"; then
        echo -e "  ${YELLOW}the release archive cannot be unpacked${NC}" >&2
        rm -rf "${PORTAL_DIST_DIR}"
        PORTAL_DIST_DIR=""
        return 1
    fi
    if ! PORTAL_DIST_ROOT="$(portal_stage_root "${PORTAL_DIST_DIR}" 2>&1)"; then
        echo -e "  ${YELLOW}${PORTAL_DIST_ROOT}${NC}" >&2
        rm -rf "${PORTAL_DIST_DIR}"
        PORTAL_DIST_DIR=""
        return 1
    fi
    if [ ! -d "${PORTAL_DIST_ROOT}/plugins" ] || [ ! -d "${PORTAL_DIST_ROOT}/assets" ]; then
        echo -e "  ${YELLOW}the release has no plugins/ or assets/ directory next to index.html${NC}" >&2
        rm -rf "${PORTAL_DIST_DIR}"
        PORTAL_DIST_DIR=""
        return 1
    fi
}

# resolve_portal_media — decide the web entry from the media found in Step 1
# (design sections 1.8 and 3.1). The checksum and, when PORTAL_VERSION is
# configured explicitly, the version of the portal dist were verified right
# after the configuration was read; what remains here is its layout.
#   FRONTEND_TYPE=portal configured: missing media or an unexpected layout
#     refuse the installation.
#   FRONTEND_TYPE=portal not set in config.env (the built-in default is
#     workflow-designer, so this is not reached by default): a bundle without
#     portal media degrades to workflow-designer with a warning (deployment
#     contract L189). Media that is present but fails verification still
#     refuses: that is corruption, not a release without portal.
# Sets FRONTEND_TYPE_EFFECTIVE; for the portal also PORTAL_DIST_FILE,
# PORTAL_DIST_DIR and PORTAL_DIST_ROOT.
resolve_portal_media() {
    local explicit=false expected
    FRONTEND_TYPE_EFFECTIVE="${CONFIG_VALUES[FRONTEND_TYPE]}"
    PORTAL_DIST_FILE=""
    PORTAL_DIST_DIR=""
    PORTAL_DIST_ROOT=""
    if [ "${INSTALL_ORCHESTRATION}" != "true" ] || [ "${FRONTEND_TYPE_EFFECTIVE}" != "portal" ]; then
        return 0
    fi
    [ "${CONFIG_ORIGINS[FRONTEND_TYPE]:-}" = "config" ] && explicit=true
    if [ -z "${PORTAL_TARBALL}" ]; then
        if [ "${explicit}" = "true" ]; then
            refuse_missing_portal_media
        fi
        FRONTEND_TYPE_EFFECTIVE="workflow-designer"
        echo -e "  ${YELLOW}⚠ The bundle carries no portal dist; the web entry falls back to workflow-designer (deployment contract L189).${NC}"
        echo "       Set FRONTEND_TYPE=workflow-designer in config.env to make the fallback explicit."
        return 0
    fi
    if ! stage_portal_dist "${PORTAL_TARBALL}"; then
        echo -e "${RED}Error: the portal dist ${PORTAL_TARBALL} is not a usable release; refusing to install it.${NC}" >&2
        exit 1
    fi
    PORTAL_DIST_FILE="${PORTAL_TARBALL}"
}

# =============================================================================
# Data lifecycle (design sections 1.11 and 4). A default uninstall keeps
# etc/, data/ and log/ of each service and removes everything else; a re-run
# over such a tree restores the release around the retained directories and
# never replaces a retained file with a shipped template. PKI, data and SQL
# accounts are reused, not reset. This installer deploys; it does not upgrade.
# =============================================================================
INSTALL_STATE_FILE="${SCRIPT_DIR}/.openan-install-state"

# mark_installed <service_root> <version> — record that this tree carries
# runtime state. The marker lives in etc/conf/, which a default uninstall
# preserves, so uninstall.sh and the next installation find it.
mark_installed() {
    local service_root="$1" version="$2" marker
    marker="${service_root}/etc/conf/.openan-installed"
    mkdir -p "${service_root}/etc/conf"
    (umask 077; printf '# OpenAN binary installer marker: this tree carries runtime state (etc/, data/,\n# log/) that uninstall.sh preserves by default. Do not edit.\nversion=%s\n' "${version}" > "${marker}")
}

# state_get <key> — one value of the installation record of the last run
# (literal KEY=VALUE, never sourced); empty when there is no record.
state_get() {
    local key="$1" line
    [ -f "${INSTALL_STATE_FILE}" ] || return 0
    while IFS= read -r line || [ -n "${line}" ]; do
        case "${line}" in
            "${key}="*) printf '%s' "${line#*=}"; return 0 ;;
        esac
    done < "${INSTALL_STATE_FILE}"
    return 0
}

# write_install_state — record for uninstall.sh (no secrets): the bundled
# database of this installation and the operator files it consumed. The
# offline database lives inside the installation directory and is always
# owned by it.
write_install_state() {
    local tmp db_data_dir="" db_pid_file=""
    if [ "${DATABASE_INTERNAL}" = "true" ]; then
        db_data_dir="${DB_DATA_DIR}"
        db_pid_file="${DB_PID_FILE}"
    fi
    tmp="$(mktemp "${INSTALL_STATE_FILE}.tmp.XXXXXX")" || return 1
    chmod 600 "${tmp}"
    {
        echo "# Written by install.sh; read by uninstall.sh. Literal KEY=VALUE, no secrets."
        echo "DATABASE_TYPE=${DATABASE_TYPE}"
        echo "DATABASE_INTERNAL=${DATABASE_INTERNAL}"
        echo "DB_PORT=${DB_PORT}"
        echo "DB_DATA_DIR=${db_data_dir}"
        echo "DB_DATA_PREEXISTED=false"
        echo "DB_PID_FILE=${db_pid_file}"
        echo "CONFIG_FILE=${CONFIG_FILE}"
        echo "REGISTRY_CREDENTIAL_FILE=${REGISTRY_CREDENTIAL_SOURCE}"
    } > "${tmp}"
    mv -f "${tmp}" "${INSTALL_STATE_FILE}"
}


# verify_orchestration_tls — the TLS validation orchestration-center performs
# before binding its port (orchestrate/start.py:222-226: CertValidator over the
# effective configuration), run out of process so a wrong key password, a
# mismatched key pair or a weak key fails the installation with its message.
verify_orchestration_tls() {
    echo -e "${BLUE}[CHECK] Verifying orchestration-center TLS material with the service's own validator...${NC}"
    (cd "${ORC_ROOT_DIR}" && run_with_runtime_env "${ORC_RUNTIME_ENV}" "${ORC_ROOT_DIR}/venv/bin/python" - <<'PY'
import os
import sys

sys.path.insert(0, os.getcwd())
from common.cert.cert_validator import CertValidator
from common.util.conf_util import get_conf_singleton

result = CertValidator(get_conf_singleton()).validate()
if not result.is_valid:
    raise SystemExit(result.message)
print("  [OK] orchestration-center accepted etc/ssl (certificate, encrypted key, password, trust chain).")
PY
    ) || { echo -e "${RED}Error: orchestration-center rejected its TLS material; refusing to start it.${NC}" >&2; exit 1; }
}

# wait_for_orchestration_https_ready — the service's own local probe
# (orchestrate/server/healthcheck.py) over the HTTPS listener: the certificate
# is verified against etc/ssl/trust.cer and an mTLS listener is entered with
# the probe-client identity from the managed env.
wait_for_orchestration_https_ready() {
    local attempt
    for attempt in $(seq 1 30); do
        if (cd "${ORC_ROOT_DIR}" && run_with_runtime_env "${ORC_RUNTIME_ENV}" \
            "${ORC_ROOT_DIR}/venv/bin/python" -m orchestrate.server.healthcheck >/dev/null 2>&1); then
            echo -e "  ${GREEN}✓ orchestration-center /health is ready over HTTPS (verify_client=${CONFIG_VALUES[ORCH_VERIFY_CLIENT]}).${NC}"
            return 0
        fi
        sleep 2
    done
    echo -e "${RED}Error: orchestration-center did not answer /health over HTTPS within the startup timeout (probe host=${CONFIG_VALUES[ORCH_HEALTHCHECK_HOST]}, verify_client=${CONFIG_VALUES[ORCH_VERIFY_CLIENT]}).${NC}" >&2
    return 1
}

# assert_auth_red_line <runtime_env> <role> — red line of deployment contract
# L79-88/L193 in code: the rendered runtime env must carry the authentication
# keys whatever the TLS switches are. A later change to the TLS matrix that
# drops or alters one of them fails the installation here.
assert_auth_red_line() {
    local runtime_env="$1" role="$2" entry
    local -a expected=()
    if [ "${role}" = "REGISTRY" ]; then
        expected=("REGISTRY_OWNER_IDENTITY_MODE=token" "REGISTRY_STARTUP_STRICT_IDENTITY=true" "REGISTRY_INTEGRATION_AUTH_MODE=${REGISTRY_AUTH_MODE}")
    else
        expected=("ORCH_EXTERNAL_AUTH_MODE=user" "ORCH_CLIENT_VERIFY_SERVER=${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}")
    fi
    for entry in "${expected[@]}"; do
        if ! grep -qxF "${entry}" "${runtime_env}"; then
            echo -e "${RED}Error: ${runtime_env} lacks the authentication key ${entry}: TLS switches must never add, drop or change authentication (deployment contract L79-88).${NC}" >&2
            exit 1
        fi
    done
    if [ "${role}" != "REGISTRY" ] && { ! grep -qE '^OC_ADMIN_INITIAL_PASSWORD=.+' "${runtime_env}" || ! grep -qE '^REGISTRY_ACCESS_TOKEN=.+' "${runtime_env}"; }; then
        echo -e "${RED}Error: ${runtime_env} lacks the OC account or registry token credential: authentication stays in force in every TLS mode.${NC}" >&2
        exit 1
    fi
}

# tls_summary — the rendered matrix, to compare with deployment contract L79-88.
tls_summary() {
    echo "  TLS/mTLS matrix (peer verification never disables Token identity or OC accounts):"
    if [ "${REGISTRY_STARTED}" = "true" ]; then
        echo "   registry-center:       ${REGISTRY_SCHEME}; verifyClient=${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]}; TLS=${REGISTRY_TLS_SOURCE}; probe host=${CONFIG_VALUES[REGISTRY_HEALTHCHECK_HOST]}"
    fi
    if [ "${OC_STARTED}" = "true" ]; then
        echo "   orchestration-center:  ${ORCH_SCHEME}; verifyClient=${CONFIG_VALUES[ORCH_VERIFY_CLIENT]}; TLS=${ORCH_TLS_SOURCE}; probe host=${CONFIG_VALUES[ORCH_HEALTHCHECK_HOST]}"
        if [ "${AGENT_REGISTRY_URL%%:*}" = "https" ]; then
            echo "   OC -> registry-center: ORCH_CLIENT_VERIFY_SERVER=${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}; CA=${REGISTRY_CA_FILE:-not injected}; client certificate=${REGISTRY_CLIENT_CERT:-none} (${REGISTRY_CLIENT_TLS_SOURCE})"
        else
            echo "   OC -> registry-center: plain HTTP (${AGENT_REGISTRY_URL}); no peer verification applies"
        fi
        echo "   nginx -> backends:     BACKEND_VERIFY_SERVER=${CONFIG_VALUES[BACKEND_VERIFY_SERVER]}; proxy bundles ${NGINX_PKI_DIR}/{registry,orch} (registry: ${REGISTRY_PROXY_TLS_SOURCE}; orchestration: ${ORCH_PROXY_TLS_SOURCE})"
        echo "   public entry:          ${PUBLIC_SCHEME} ${PUBLIC_BIND}:${PUBLIC_PORT}; certificate: ${PUBLIC_TLS_SOURCE:-none (plain HTTP)}; SAN: ${PUBLIC_TLS_SAN:-none}"
    fi
}

# =============================================================================
# systemd units, rendered here. The services' own etc/systemd/*.service and
# bin/install_service.sh are reference only and are never installed (they copy
# the source tree under /opt and have no EnvironmentFile= for the managed env).
# openan-runtime.env is restricted by validate_runtime_value to KEY=VALUE lines
# that systemd's EnvironmentFile= parser reads back unchanged.
# =============================================================================
SERVICE_MANAGER="none"
SYSTEMD_UNIT_DIR="/etc/systemd/system"
SYSTEMD_FILE_LOG=true
SYSTEMD_UNITS_STARTED=""
RESTART_HINTS=()
SIGNING_SOURCE=""
REGISTRY_SIGN_KID=""

resolve_service_manager() {
    if [ ! -d /run/systemd/system ] || ! command -v systemctl >/dev/null 2>&1; then
        echo "  systemd is not running: services start with nohup and must be restarted by re-running install.sh after a reboot."
        return 0
    fi
    if [ "$(id -u)" -ne 0 ] && ! command -v sudo >/dev/null 2>&1; then
        echo -e "  ${YELLOW}⚠ Installing systemd units needs root and sudo is unavailable: services start with nohup and must be restarted by re-running install.sh after a reboot.${NC}"
        return 0
    fi
    local major
    major="$(systemctl --version 2>/dev/null | awk 'NR == 1 {print $2}' || true)"
    # StandardOutput=append: needs systemd 240; older versions log to the journal.
    if ! [[ "${major}" =~ ^[0-9]+$ ]] || [ "${major}" -lt 240 ]; then
        SYSTEMD_FILE_LOG=false
    fi
    SERVICE_MANAGER="systemd"
}

# unit_paths_usable <path>... — WorkingDirectory=/EnvironmentFile=/log paths
# are written unescaped into the unit, where systemd would reinterpret
# whitespace, quotes, backslashes and '%' specifiers. Such paths fall back to nohup.
unit_paths_usable() {
    local path
    for path in "$@"; do
        [[ "${path}" =~ [[:space:]\"\'\\%] ]] && return 1
    done
    return 0
}

# unit_argument <text> — one quoted ExecStart token: systemd's argv parser
# applies C-style escapes and '%' specifier expansion inside double quotes.
unit_argument() {
    local text="$1"
    text="${text//%/%%}"
    text="${text//\\/\\\\}"
    text="${text//\"/\\\"}"
    printf '"%s"' "${text}"
}

# render_service_unit <service_root> <entry_module> <log_file> <db_unit>
render_service_unit() {
    local service_root="$1" module="$2" log_file="$3" db_unit="$4"
    local runtime_env="${service_root}/etc/conf/openan-runtime.env"
    local openssl_conf="${service_root}/etc/conf/custom_openssl.cnf"
    local unit_group=""
    cat <<UNIT_EOF
[Unit]
Description=OpenAN ${module} (rendered by install.sh)
After=network.target${db_unit:+ ${db_unit}}
Wants=network.target

[Service]
Type=simple
UNIT_EOF
    if [ "$(id -u)" -ne 0 ]; then
        # Services run as the installing user (review fix 34); root installs omit both.
        printf 'User=%s\n' "$(id -un)"
        unit_group="$(id -gn 2>/dev/null || true)"
        if [ -n "${unit_group}" ]; then printf 'Group=%s\n' "${unit_group}"; fi
    fi
    cat <<UNIT_EOF
WorkingDirectory=${service_root}
EnvironmentFile=${runtime_env}
Environment=APP_USER=$(id -un) APP_UID=$(id -u) APP_GID=$(id -g)
UNIT_EOF
    # The services' own units restrict TLS groups through OPENSSL_CONF. Set it
    # only where that configuration really exists in the installed tree.
    if [ -f "${openssl_conf}" ]; then
        printf 'Environment=OPENSSL_CONF=%s\n' "${openssl_conf}"
    fi
    printf 'ExecStart=%s -m %s\n' "$(unit_argument "${service_root}/venv/bin/python")" "${module}"
    cat <<UNIT_EOF
Restart=always
RestartSec=5
UMask=0077
LimitNOFILE=65535
UNIT_EOF
    if [ "${SYSTEMD_FILE_LOG}" = "true" ]; then
        printf 'StandardOutput=append:%s\nStandardError=inherit\n' "${log_file}"
    else
        printf 'StandardOutput=journal\nStandardError=journal\n'
    fi
    cat <<UNIT_EOF

[Install]
WantedBy=multi-user.target
UNIT_EOF
}

# stop_owned_unit <unit> <port> — stop the installer's own unit first, so the
# fail-closed port check cannot mistake its process for a foreign listener.
# A foreign listener is still refused by require_service_port, never killed.
stop_owned_unit() {
    local unit="$1" port="$2" attempt
    [ "${SERVICE_MANAGER}" = "systemd" ] || return 0
    [ -f "${SYSTEMD_UNIT_DIR}/${unit}" ] || return 0
    if run_sudo systemctl is-active --quiet "${unit}" 2>/dev/null; then
        echo -e "${BLUE}[STOP] Stopping ${unit} so it restarts with the re-rendered configuration.${NC}"
    fi
    run_sudo systemctl stop "${unit}" 2>/dev/null || true
    for attempt in $(seq 1 30); do
        port_in_use "${port}" || return 0
        sleep 1
    done
}

# start_service <unit> <service_root> <entry_module> <runtime_env> <log_file> <port> <label> <db_unit>
# Sets STARTED_VIA (systemd|nohup) and SERVICE_PID.
start_service() {
    local unit="$1" service_root="$2" module="$3" runtime_env="$4" log_file="$5" port="$6" label="$7" db_unit="$8"
    if [ "${SERVICE_MANAGER}" = "systemd" ] \
        && ! unit_paths_usable "${service_root}" "${runtime_env}" "${log_file}"; then
        echo -e "  ${YELLOW}⚠ The installation path contains whitespace, quotes, backslashes or '%', which cannot be rendered into a systemd unit; services start with nohup.${NC}"
        SERVICE_MANAGER="none"
    fi
    stop_owned_unit "${unit}" "${port}"
    require_service_port "${port}" "${label}"
    if [ "${SERVICE_MANAGER}" = "systemd" ]; then
        echo -e "${BLUE}[START] ${label} (systemd unit ${unit})...${NC}"
        deploy_service_unit "${unit}" "$(render_service_unit "${service_root}" "${module}" "${log_file}" "${db_unit}")"
        # systemd opens a StandardOutput=append: file as PID 1 before it switches
        # to User=: a file created that way is root-owned 0600 and neither the
        # service owner nor install.sh can read it later. An existing file is
        # only opened, so the installing user creates it first.
        if [ "$(id -u)" -ne 0 ] && [ ! -e "${log_file}" ]; then (umask 077; : > "${log_file}"); fi
        if ! run_sudo systemctl enable --now "${unit}" 2>&1; then
            echo -e "${RED}Error: Failed to enable/start ${unit}.${NC}" >&2
            exit 1
        fi
        STARTED_VIA="systemd"
        SYSTEMD_UNITS_STARTED="${SYSTEMD_UNITS_STARTED} ${unit}"
        SERVICE_PID="$(run_sudo systemctl show -p MainPID --value "${unit}" 2>/dev/null || true)"
        [ "${SERVICE_PID}" = "0" ] && SERVICE_PID=""
        echo "  Unit: ${unit} (enabled at boot, Restart=always; MainPID: ${SERVICE_PID:-pending})"
    else
        echo -e "${BLUE}[START] ${label} (nohup; restart by re-running install.sh after a reboot)...${NC}"
        cd "${service_root}"
        # run_with_runtime_env drops inherited service namespaces (including a
        # bare PORT, which OC would otherwise use as its listen port).
        run_with_runtime_env "${runtime_env}" \
            nohup "${service_root}/venv/bin/python" -m "${module}" > "${log_file}" 2>&1 &
        STARTED_VIA="nohup"
        SERVICE_PID=$!
        echo "  PID: ${SERVICE_PID}"
    fi
}

# deploy_service_unit <unit> <content>
deploy_service_unit() {
    local unit="$1" content="$2" tmp
    tmp="$(mktemp "${SCRIPT_DIR}/.${unit}.XXXXXX")"
    chmod 600 "${tmp}"
    printf '%s\n' "${content}" > "${tmp}"
    # Unit files hold paths only (no secrets) and are world-readable by convention.
    run_sudo install -m 0644 "${tmp}" "${SYSTEMD_UNIT_DIR}/${unit}"
    rm -f "${tmp}"
    run_sudo systemctl daemon-reload
}

# print_service_diagnostics <unit> <log_file>
print_service_diagnostics() {
    local unit="$1" log_file="$2"
    if [ "${STARTED_VIA:-}" = "systemd" ]; then
        run_sudo systemctl status "${unit}" --no-pager -n 0 >&2 2>/dev/null || true
        run_sudo journalctl -u "${unit}" --no-pager -n 40 >&2 2>/dev/null || true
    fi
    if [ -f "${log_file}" ]; then
        echo "  Last log lines of ${log_file}:"
        tail -n 40 "${log_file}" >&2 || true
    fi
}

# fail_service <unit> <log_file> — a service that was started but failed its
# acceptance is stopped again (fail closed: nothing half-accepted is left
# enabled or running), then its diagnostics are printed and the install ends.
fail_service() {
    print_service_diagnostics "$1" "$2"
    echo -e "${RED}Error: ${1} did not pass acceptance; stopping it.${NC}" >&2
    if [ "${STARTED_VIA:-}" = "systemd" ]; then
        run_sudo systemctl disable --now "$1" >/dev/null 2>&1 || true
    elif [ -n "${SERVICE_PID:-}" ] && kill -0 "${SERVICE_PID}" 2>/dev/null; then
        kill "${SERVICE_PID}" 2>/dev/null || true
    fi
    exit 1
}

write_registry_runtime_env() {
    local key
    declare -A runtime=()
    # configure_llm.sh writes LLM_*_API_KEY into the previous runtime env.
    carry_forward_model_keys "${REG_RUNTIME_ENV}" REGISTRY_PRIVATE || return 1
    for key in "${!REGISTRY_PRIVATE[@]}"; do runtime[$key]="${REGISTRY_PRIVATE[$key]}"; done
    runtime[INTEGRATION_TOKEN_HMAC_KEY]="${SECRET_VALUES[INTEGRATION_TOKEN_HMAC_KEY]}"
    runtime[INTEGRATION_FINGERPRINT_KEY]="${SECRET_VALUES[INTEGRATION_FINGERPRINT_KEY]}"
    runtime[PERSISTENCE_MODE]="${DATABASE_TYPE}"
    runtime[REGISTRY_PERSISTENCE_MODE]="${DATABASE_TYPE}"
    runtime[DB_HOST]="${DB_HOST}"
    runtime[DB_PORT]="${DB_PORT}"
    runtime[DB_NAME]="${REGISTRY_DB_NAME}"
    runtime[DB_USERNAME]="${REGISTRY_DB_USERNAME}"
    runtime[DB_PASSWORD]="${REGISTRY_DB_PASSWORD}"
    # Preserve the Phase 00 R6 values without its temporary env -u guard. The
    # HTTPS/verifyClient switches are computed from config.env (Phase 3).
    runtime[REGISTRY_IP]="127.0.0.1"
    runtime[REGISTRY_PORT]="5000"
    runtime[REGISTRY_ENABLE_HTTPS]="${CONFIG_VALUES[REGISTRY_ENABLE_HTTPS]}"
    runtime[REGISTRY_VERIFY_CLIENT]="${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]}"
    runtime[REGISTRY_FORWARDED_ALLOW_IPS]="127.0.0.1"
    # Compose sets the probe host and identity only for a secure listener
    # (configure.py:309-313).
    if [ "${REGISTRY_SCHEME}" = "https" ]; then
        runtime[REGISTRY_HEALTHCHECK_HOST]="${CONFIG_VALUES[REGISTRY_HEALTHCHECK_HOST]}"
        if [ "${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]}" = "true" ]; then
            runtime[REGISTRY_HEALTHCHECK_CLIENT_CERT]="${REG_ROOT_DIR}/etc/ssl/probe-client.cer"
            runtime[REGISTRY_HEALTHCHECK_CLIENT_KEY]="${REG_ROOT_DIR}/etc/ssl/probe-client.key"
        fi
    fi
    # Managed keys of configure.py:272-276, 282-285, 265-266.
    runtime[REGISTRY_REGISTRY_SIGN_ENABLED]="${REGISTRY_SIGN_ENABLED}"
    runtime[REGISTRY_REGISTRY_PUBLIC_BASE_URL]="${REGISTRY_PUBLIC_BASE_URL}"
    runtime[REGISTRY_STARTUP_STRICT_IDENTITY]="true"
    runtime[REGISTRY_OWNER_IDENTITY_MODE]="token"
    runtime[REGISTRY_INTEGRATION_ENABLED]="false"
    runtime[REGISTRY_INTEGRATION_AUTH_MODE]="${REGISTRY_AUTH_MODE}"
    runtime[REGISTRY_JWK_CERT_PATH]="etc/sign_cert/sign.cer"
    runtime[REGISTRY_JWK_PRIVATE_KEY_PATH]="etc/sign_cert/sign_key.pem"
    runtime[REGISTRY_JWK_PRIVATE_KEY_PASSWORD]="etc/sign_cert/cert_pwd"
    runtime[REGISTRY_USE_VECTORDB]="false"
    runtime[REGISTRY_SIGNATURE_VALIDATION_ENABLED]="false"
    runtime[REGISTRY_AGENT_APPROVAL_ENABLED]="false"
    runtime[LLM_CONFIG_FILE]="${REG_ROOT_DIR}/etc/config/models.yaml"
    write_runtime_env "${REG_RUNTIME_ENV}" runtime
}

render_registry_configuration() {
    REGISTRY_ROOT="${REG_ROOT_DIR}" DATABASE_TYPE="${DATABASE_TYPE}" \
    REGISTRY_SIGN_ENABLED="${REGISTRY_SIGN_ENABLED}" REGISTRY_AUTH_MODE="${REGISTRY_AUTH_MODE}" \
    REGISTRY_PUBLIC_BASE_URL="${REGISTRY_PUBLIC_BASE_URL}" \
    REGISTRY_ENABLE_HTTPS="${CONFIG_VALUES[REGISTRY_ENABLE_HTTPS]}" \
    REGISTRY_VERIFY_CLIENT="${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]}" \
    REGISTRY_TLS_CRL="${REGISTRY_TLS_CRL}" "${REG_VENV_DIR}/bin/python" - <<'PY'
import json
import os
import tempfile
from pathlib import Path

root = Path(os.environ["REGISTRY_ROOT"])
database_type = os.environ["DATABASE_TYPE"]
if database_type not in {"postgresql", "mysql"}:
    raise SystemExit("Unsupported SQL persistence mode")
conf_dir = root / "etc" / "conf"
for name in ("server.conf", "server.properties", "persistence.conf"):
    if not (conf_dir / name).is_file():
        raise SystemExit(f"Missing required Registry Center config: etc/conf/{name}")

server_values = {
    "ip": "127.0.0.1",
    "port": "5000",
    # HTTPS/verifyClient/TLS values are computed by the installer (Phase 3).
    "enable_https": os.environ["REGISTRY_ENABLE_HTTPS"],
    "verify_client": os.environ["REGISTRY_VERIFY_CLIENT"],
    # The TLS bundle is staged in etc/ssl; the paths are written explicitly
    # instead of relying on the shipped defaults.
    "ssl_certfile": "etc/ssl/server.cer",
    "ssl_keyfile": "etc/ssl/server_key.pem",
    "ssl_keyfile_password": "etc/ssl/cert_pwd",
    "ssl_ca_certs": "etc/ssl/trust.cer",
    # Revocation is optional and uses the key the runtime reads (cert_validater.py:92,325),
    # never the wizard's ssl_cert_certs; empty means "no CRL".
    "ssl_crl_file": os.environ["REGISTRY_TLS_CRL"],
    "registry.sign.enabled": os.environ["REGISTRY_SIGN_ENABLED"],
    "jwk_cert_path": "etc/sign_cert/sign.cer",
    "jwk_private_key_path": "etc/sign_cert/sign_key.pem",
    "jwk_private_key_password": "etc/sign_cert/cert_pwd",
    "use_vectordb": "false",
    "signature_validation_enabled": "false",
    "agent_approval_enabled": "false",
}

# Token identity needs the integration/identity keys that the source tree only
# declares in server.conf.example (container images use that file as their
# server.conf, Dockerfile:100). They are appended when absent. The two secret
# references stay literal: registry-center resolves them from the private
# runtime env (integration/authn.py:387), so no secret is written to disk here.
appended_values = {
    "integration.enabled": "false",
    "owner.identity.mode": "token",
    "startup.strict.identity": "true",
    "integration.auth.mode": os.environ["REGISTRY_AUTH_MODE"],
    "integration.auth.fingerprint_key": "${INTEGRATION_FINGERPRINT_KEY}",
    "integration.auth.static.hmac_key": "${INTEGRATION_TOKEN_HMAC_KEY}",
    "integration.credential.file": "etc/conf/integration_credentials.conf",
    "registry.public.base_url": os.environ["REGISTRY_PUBLIC_BASE_URL"],
}


def active_keys(path):
    keys = set()
    for line in path.read_text(encoding="utf-8").splitlines():
        stripped = line.strip()
        if stripped and not stripped.startswith("#") and "=" in stripped:
            key = stripped.split("=", 1)[0].strip().lower()
            if key in keys:
                raise SystemExit(f"Duplicate key {key} in {path}")
            keys.add(key)
    return keys


properties_keys = active_keys(conf_dir / "server.properties")
overrides = properties_keys & (set(server_values) | set(appended_values) | {"persistence.mode"})
if overrides:
    raise SystemExit(
        "Deployment keys must not also live in server.properties: "
        + ", ".join(sorted(overrides))
    )


def render(path, values, appendable=frozenset()):
    lines = path.read_text(encoding="utf-8").splitlines()
    active = set()
    for line in lines:
        stripped = line.strip()
        if stripped and not stripped.startswith("#") and "=" in stripped:
            active.add(stripped.split("=", 1)[0].strip().lower())
    # An optional managed key that the shipped file only declares as a commented
    # line (e.g. "#ssl_crl_file=...") is activated at that place, not appended.
    activate = {}
    claimed = set()
    for index, line in enumerate(lines):
        stripped = line.strip()
        if stripped.startswith("#") and "=" in stripped[1:]:
            key = stripped[1:].split("=", 1)[0].strip().lower()
            if key in values and key in appendable and key not in active and key not in claimed:
                activate[index] = key
                claimed.add(key)
    output = []
    seen = set()
    for index, line in enumerate(lines):
        if index in activate:
            key = activate[index]
            seen.add(key)
            output.append(f"{key}={values[key]}")
            continue
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or "=" not in stripped:
            output.append(line)
            continue
        key = stripped.split("=", 1)[0].strip()
        canonical = key.lower()
        if canonical not in values:
            output.append(line)
            continue
        if canonical in seen:
            raise SystemExit(f"Duplicate key {key} in {path}")
        seen.add(canonical)
        output.append(f"{key}={values[canonical]}")
    missing = set(values) - seen
    if missing - appendable:
        raise SystemExit(f"Missing keys in {path}: {', '.join(sorted(missing - appendable))}")
    if missing:
        # Deterministic order keeps repeated renders byte-identical.
        if output and output[-1].strip():
            output.append("")
        output.append("# Managed by the OpenAN binary installer; declared in server.conf.example.")
        for canonical in sorted(missing):
            output.append(f"{canonical}={values[canonical]}")
    return "\n".join(output) + "\n"


# SQL JSON is optional because all connection fields arrive through managed env.
# If present, it must not reintroduce a literal password or a second password env.
profile_path = conf_dir / "db" / f"{database_type}.json"
if profile_path.is_file():
    try:
        profile = json.loads(profile_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise SystemExit(f"Invalid active SQL profile {profile_path}: {exc}")
    if not isinstance(profile, dict):
        raise SystemExit(f"Active SQL profile must be a JSON object: {profile_path}")
    if "password" in profile:
        raise SystemExit(f"Literal passwords are forbidden in active SQL profile: {profile_path}")
    if profile.get("password_env", "DB_PASSWORD") != "DB_PASSWORD":
        raise SystemExit(f"Active SQL profile password_env must be DB_PASSWORD or omitted: {profile_path}")

def atomic_write_private(path, content):
    fd, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            os.fchmod(stream.fileno(), 0o600)
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    except BaseException:
        try:
            os.close(fd)
        except OSError:
            pass
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass
        raise


rendered = {
    "server.conf": render(
        conf_dir / "server.conf", {**server_values, **appended_values},
        frozenset({*appended_values, "ssl_crl_file"}),
    ),
    "persistence.conf": render(
        conf_dir / "persistence.conf", {"persistence.mode": database_type}
    ),
}
for name, content in rendered.items():
    atomic_write_private(conf_dir / name, content)
PY
}

write_orchestration_runtime_env() {
    local key
    declare -A runtime=()
    # configure_llm.sh writes LLM_*_API_KEY into the previous runtime env.
    carry_forward_model_keys "${ORC_RUNTIME_ENV}" ORCH_PRIVATE || return 1
    for key in "${!ORCH_PRIVATE[@]}"; do runtime[$key]="${ORCH_PRIVATE[$key]}"; done
    runtime[OC_ADMIN_INITIAL_PASSWORD]="${SECRET_VALUES[OC_ADMIN_INITIAL_PASSWORD]}"
    runtime[REGISTRY_ACCESS_TOKEN]="${SECRET_VALUES[REGISTRY_ACCESS_TOKEN]}"
    runtime[PERSISTENCE_MODE]="${DATABASE_TYPE}"
    runtime[DB_HOST]="${DB_HOST}"
    runtime[DB_PORT]="${DB_PORT}"
    runtime[DB_NAME]="${ORCH_DB_NAME}"
    runtime[DB_USERNAME]="${ORCH_DB_USERNAME}"
    runtime[DB_PASSWORD]="${ORCH_DB_PASSWORD}"
    runtime[ORCH_IP]="127.0.0.1"
    runtime[ORCH_PORT]="5001"
    runtime[ORCH_ENABLE_HTTPS]="${CONFIG_VALUES[ORCH_ENABLE_HTTPS]}"
    runtime[ORCH_VERIFY_CLIENT]="${CONFIG_VALUES[ORCH_VERIFY_CLIENT]}"
    runtime[ORCH_FORWARDED_ALLOW_IPS]="127.0.0.1"
    runtime[AGENT_REGISTRY_URL]="${AGENT_REGISTRY_URL}"
    # Managed keys of configure.py:289-291, 265-266. auth=user is explicit even
    # without mTLS (deployment contract L185); the public scheme follows the
    # rendered nginx entry; LLM_CONFIG_FILE is the managed models.yaml.
    runtime[ORCH_EXTERNAL_AUTH_MODE]="user"
    runtime[ORCH_PUBLIC_SCHEME]="${PUBLIC_SCHEME}"
    # Peer verification of OC's own client never widens authentication: with the
    # CA absent (verification off) the managed REGISTRY_CLIENT_CERT/KEY identity
    # is still injected when registry-center verifies clients (contract L86).
    runtime[ORCH_CLIENT_VERIFY_SERVER]="${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}"
    if [ "${ORCH_SCHEME}" = "https" ]; then
        # Probe host and identity exist only for a secure listener (configure.py:309-313).
        runtime[ORCH_HEALTHCHECK_HOST]="${CONFIG_VALUES[ORCH_HEALTHCHECK_HOST]}"
        if [ "${CONFIG_VALUES[ORCH_VERIFY_CLIENT]}" = "true" ]; then
            runtime[ORCH_HEALTHCHECK_CLIENT_CERT]="${ORC_ROOT_DIR}/etc/ssl/probe-client.cer"
            runtime[ORCH_HEALTHCHECK_CLIENT_KEY]="${ORC_ROOT_DIR}/etc/ssl/probe-client.key"
        fi
        if [ -n "${ORCH_TLS_CRL}" ]; then runtime[ORCH_SSL_CRL_FILE]="${ORCH_TLS_CRL}"; fi
    fi
    # REGISTRY_CA_FILE is injected only while OC verifies registry-center's
    # certificate; closing verification never injects the CA (deployment contract L86).
    if [ -n "${REGISTRY_CA_FILE}" ]; then runtime[REGISTRY_CA_FILE]="${REGISTRY_CA_FILE}"; fi
    if [ -n "${REGISTRY_CLIENT_CERT}" ]; then
        runtime[REGISTRY_CLIENT_CERT]="${REGISTRY_CLIENT_CERT}"
        runtime[REGISTRY_CLIENT_KEY]="${REGISTRY_CLIENT_KEY}"
    fi
    runtime[LLM_CONFIG_FILE]="${ORC_ROOT_DIR}/etc/config/models.yaml"
    write_runtime_env "${ORC_RUNTIME_ENV}" runtime
}

validate_orchestration_sql_profile() {
    ORCHESTRATION_ROOT="${ORC_ROOT_DIR}" DATABASE_TYPE="${DATABASE_TYPE}" "${ORC_VENV_DIR}/bin/python" - <<'PY'
import json
import os
from pathlib import Path

root = Path(os.environ["ORCHESTRATION_ROOT"])
database_type = os.environ["DATABASE_TYPE"]
profile_path = root / "etc" / "conf" / "db" / f"{database_type}.json"
if profile_path.is_file():
    try:
        profile = json.loads(profile_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise SystemExit(f"Invalid active SQL profile {profile_path}: {exc}")
    if not isinstance(profile, dict):
        raise SystemExit(f"Active SQL profile must be a JSON object: {profile_path}")
    if "password" in profile:
        raise SystemExit(f"Literal passwords are forbidden in active SQL profile: {profile_path}")
    if profile.get("password_env", "DB_PASSWORD") != "DB_PASSWORD":
        raise SystemExit(f"Active SQL profile password_env must be DB_PASSWORD or omitted: {profile_path}")
PY
}

DB_DATA_EXISTED=false
BUNDLED_DB_STARTED_THIS_RUN=false
DB_DATA_DIR="${SCRIPT_DIR}/.openan/db/data/${DATABASE_TYPE}"
DB_MEDIA_DIR="${SCRIPT_DIR}/.openan/db/${DATABASE_TYPE}"
DB_RUN_DIR="${SCRIPT_DIR}/.openan/run"
DB_PID_FILE="${DB_RUN_DIR}/${DATABASE_TYPE}.pid"
DB_PID=""
DB_BIN_DIR=""
DB_HOME=""
DB_LOCATION="external ${DB_HOST}:${DB_PORT}"
SELINUX_ADJUSTED=false

prepare_selinux() {
    if command -v dnf >/dev/null 2>&1 && command -v getenforce >/dev/null 2>&1 \
        && [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; then
        if [ "$(id -u)" -ne 0 ] && ! command -v sudo >/dev/null 2>&1; then
            echo -e "${RED}Error: SELinux is Enforcing and sudo is unavailable.${NC}" >&2
            echo "       Run: sudo setsebool -P httpd_can_network_connect on" >&2
            exit 1
        fi
        if ! run_sudo setsebool -P httpd_can_network_connect on; then
            echo -e "${RED}Error: failed to enable SELinux httpd_can_network_connect.${NC}" >&2
            echo "       Run: sudo setsebool -P httpd_can_network_connect on" >&2
            exit 1
        fi
        SELINUX_ADJUSTED=true
        echo -e "  ${GREEN}✓${NC} SELinux httpd_can_network_connect=on (persistent)"
    fi
}

directory_nonempty() {
    [ -d "$1" ] && [ -n "$(find "$1" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]
}

snapshot_database_directory() {
    DB_DATA_EXISTED=false
    if directory_nonempty "${DB_DATA_DIR}"; then DB_DATA_EXISTED=true; fi
    # Snapshot before media unpack/initialization. Existing data reuses its DB;
    # a fresh data directory plus an occupied port is always an error.
    if [ "${DB_DATA_EXISTED}" = "false" ] && port_in_use "${DB_PORT}"; then
        echo -e "${RED}Error: fresh ${DATABASE_TYPE} data directory but DB_PORT ${DB_PORT} is occupied.${NC}" >&2
        echo "       Occupying PID(s): $(find_pids_on_port "${DB_PORT}")" >&2
        exit 1
    fi
    echo "  Database data snapshot: ${DB_DATA_DIR} (existing=${DB_DATA_EXISTED})"
}

verify_db_checksum() {
    local tarball="$1" checksum_file="${1}.sha256" expected actual
    if [ ! -f "${checksum_file}" ]; then
        echo -e "${RED}Error: required DB checksum is missing: ${checksum_file}${NC}" >&2
        echo "       Repack the offline bundle; checksum absence is not a skippable warning." >&2
        exit 1
    fi
    expected="$(awk 'NR == 1 {print $1}' "${checksum_file}")"
    expected="${expected,,}"
    if [[ ! "${expected}" =~ ^[0-9a-fA-F]{64}$ ]]; then
        echo -e "${RED}Error: invalid DB checksum file: ${checksum_file}${NC}" >&2
        exit 1
    fi
    if ! command -v sha256sum >/dev/null 2>&1; then
        echo -e "${RED}Error: sha256sum is required to verify ${tarball}.${NC}" >&2
        exit 1
    fi
    actual="$(sha256sum "${tarball}" | awk '{print $1}')"
    if [ "${actual}" != "${expected}" ]; then
        echo -e "${RED}Error: DB media checksum mismatch: ${tarball}${NC}" >&2
        exit 1
    fi
    echo -e "  ${GREEN}✓${NC} DB media SHA256 verified"
}

check_glibc_baseline() {
    local media="$1" required_glibc="${2:-}" version_text host_glibc
    if ! command -v ldd >/dev/null 2>&1; then
        echo -e "${RED}Error: ldd is required for DB glibc/shared-library prechecks.${NC}" >&2
        exit 1
    fi
    version_text="$(ldd --version 2>&1 | sed -n '1p' || true)"
    if ! echo "${version_text}" | grep -qiE 'glibc|gnu libc|gnu c library'; then
        echo -e "${RED}Error: offline DB media requires a glibc host; found: ${version_text}${NC}" >&2
        exit 1
    fi
    if [[ ! "${version_text}" =~ ([0-9]+\.[0-9]+) ]]; then
        echo -e "${RED}Error: unable to determine host glibc version.${NC}" >&2
        exit 1
    fi
    host_glibc="${BASH_REMATCH[1]}"
    if [ -z "${required_glibc}" ] && [[ "$(basename "${media}")" =~ glibc([0-9]+\.[0-9]+) ]]; then
        required_glibc="${BASH_REMATCH[1]}"
    fi
    if [ -n "${required_glibc}" ]; then
        if ! awk -v have="${host_glibc}" -v need="${required_glibc}" 'BEGIN {
            split(have, h, "."); split(need, n, ".");
            exit !((h[1] + 0) > (n[1] + 0) || ((h[1] + 0) == (n[1] + 0) && (h[2] + 0) >= (n[2] + 0)))
        }'; then
            echo -e "${RED}Error: DB media requires glibc >= ${required_glibc}; host has ${host_glibc}.${NC}" >&2
            exit 1
        fi
        echo -e "  ${GREEN}✓${NC} glibc ${host_glibc} satisfies media baseline ${required_glibc}"
    else
        echo "  glibc ${host_glibc} detected (media filename declares no separate baseline)"
    fi
}

check_postgresql_glibc_metadata() {
    [ "${DATABASE_TYPE}" = "postgresql" ] || return 0
    local metadata="${DB_HOME}/.openan-glibc-baseline" required_glibc
    if [ ! -f "${metadata}" ]; then
        echo -e "${RED}Error: PostgreSQL media lacks its per-architecture glibc baseline: ${metadata}${NC}" >&2
        echo "       Repack with the current pack.sh; refusing media without an explicit runtime floor." >&2
        exit 1
    fi
    required_glibc="$(cat "${metadata}")"
    if [[ ! "${required_glibc}" =~ ^[0-9]+\.[0-9]+$ ]]; then
        echo -e "${RED}Error: invalid PostgreSQL glibc baseline metadata: ${metadata}${NC}" >&2
        exit 1
    fi
    check_glibc_baseline "${DB_HOME}" "${required_glibc}"
}

find_db_bin_dir() {
    local server_binary candidate
    if [ "${DATABASE_TYPE}" = "postgresql" ]; then server_binary="postgres"; else server_binary="mysqld"; fi
    if [ -x "${DB_MEDIA_DIR}/bin/${server_binary}" ]; then
        DB_BIN_DIR="${DB_MEDIA_DIR}/bin"
        return 0
    fi
    # Compatibility with previously unpacked nested layouts must still select
    # the requested architecture; never accept the other arch by find order.
    if [ "${DATABASE_TYPE}" = "postgresql" ]; then
        candidate="$(find "${DB_MEDIA_DIR}" -type f \
            \( -path "*/postgresql/${NORMALIZED_ARCH}/bin/postgres" -o \
               -path "*/postgresql15/${NORMALIZED_ARCH}/bin/postgres" \) \
            -print -quit 2>/dev/null)"
    else
        candidate="$(find "${DB_MEDIA_DIR}" -type f \
            \( -path "*/mysql/${NORMALIZED_ARCH}/bin/mysqld" -o \
               -path "*/mysql8.4/${NORMALIZED_ARCH}/bin/mysqld" \) \
            -print -quit 2>/dev/null)"
    fi
    if [ -n "${candidate}" ] && [ -x "${candidate}" ]; then
        DB_BIN_DIR="$(dirname "${candidate}")"
        return 0
    fi
    return 1
}

validate_db_media_paths() {
    local listing="$1" path
    while IFS= read -r path; do
        case "${path}" in
            /*|*../*|../*|*/..)
                echo -e "${RED}Error: unsafe path in DB media: ${path}${NC}" >&2
                exit 1
                ;;
        esac
    done < "${listing}"
}

prepare_mysql_inner_media() {
    local inner inner_count listing top_levels top_count
    [ "${DATABASE_TYPE}" = "mysql" ] || return 0

    # Current packs carry both the extracted runtime and the pristine official
    # archive. Older valid packs carry only the latter; verify it independently
    # and unpack it when the outer transport did not include runnable binaries.
    inner_count="$(find "${DB_MEDIA_DIR}" -maxdepth 4 -type f \
        -name "mysql-*-linux-glibc*-${NORMALIZED_ARCH}-minimal.tar.xz" -print | wc -l)"
    if [ "${inner_count}" -eq 0 ]; then
        return 0
    fi
    if [ "${inner_count}" -ne 1 ]; then
        echo -e "${RED}Error: multiple official MySQL archives found for ${NORMALIZED_ARCH}.${NC}" >&2
        exit 1
    fi
    inner="$(find "${DB_MEDIA_DIR}" -maxdepth 4 -type f \
        -name "mysql-*-linux-glibc*-${NORMALIZED_ARCH}-minimal.tar.xz" -print -quit)"
    if ! command -v xz >/dev/null 2>&1; then
        echo -e "${RED}Error: xz is required to verify/unpack the official MySQL archive; install it from OS media.${NC}" >&2
        exit 1
    fi
    verify_db_checksum "${inner}"
    # The outer dual-architecture filename has no glibc variant. The unchanged
    # inner official filename does, so enforce its baseline before server start.
    check_glibc_baseline "${inner}"
    listing="${DB_RUN_DIR}/.${DATABASE_TYPE}-inner-media.list"
    (umask 077; tar -tf "${inner}" > "${listing}")
    validate_db_media_paths "${listing}"
    if ! find_db_bin_dir; then
        top_levels="$(cut -d/ -f1 "${listing}" | sort -u)"
        top_count="$(printf '%s\n' "${top_levels}" | sed '/^$/d' | wc -l)"
        if [ "${top_count}" -ne 1 ]; then
            echo -e "${RED}Error: official MySQL archive must have one top-level directory.${NC}" >&2
            exit 1
        fi
        (umask 077; tar -xf "${inner}" -C "${DB_MEDIA_DIR}" --strip-components=1)
        echo -e "  ${GREEN}✓${NC} Extracted verified official MySQL runtime"
    else
        echo -e "  ${GREEN}✓${NC} Pristine official MySQL archive verified"
    fi
}

extract_db_media() {
    local tarball="$1" media_name top_levels top_count prefix="" path listing
    local flavor escaped_flavor strip_components
    local flavors=("${DATABASE_TYPE}")
    if [ "${DATABASE_TYPE}" = "postgresql" ]; then
        flavors+=(postgresql15)
    else
        flavors+=(mysql8.4)
    fi
    media_name="$(basename "${tarball}")"
    case "${media_name}" in
        *x86_64*|*amd64*) [ "${NORMALIZED_ARCH}" = "x86_64" ] || { echo -e "${RED}Error: DB media architecture mismatch.${NC}" >&2; exit 1; } ;;
        *aarch64*|*arm64*) [ "${NORMALIZED_ARCH}" = "aarch64" ] || { echo -e "${RED}Error: DB media architecture mismatch.${NC}" >&2; exit 1; } ;;
    esac
    if [[ "${tarball}" == *.tar.xz ]] && ! command -v xz >/dev/null 2>&1; then
        echo -e "${RED}Error: xz is required to unpack ${media_name}; install it from OS media.${NC}" >&2
        exit 1
    fi
    mkdir -p "${DB_MEDIA_DIR}" "${DB_RUN_DIR}"
    chmod 700 "${SCRIPT_DIR}/.openan" "${SCRIPT_DIR}/.openan/db" "${DB_MEDIA_DIR}" "${DB_RUN_DIR}"
    listing="${DB_RUN_DIR}/.${DATABASE_TYPE}-media.list"
    (umask 077; tar -tf "${tarball}" > "${listing}")
    validate_db_media_paths "${listing}"

    # Accept both the canonical <flavor>/<arch>/ archive and an outer package
    # directory wrapping it. Select only the host architecture, never whichever
    # postgres/mysqld binary a recursive find happens to encounter first.
    for flavor in "${flavors[@]}"; do
        escaped_flavor="${flavor//./\\.}"
        while IFS= read -r path; do
            if [[ "${path}" =~ ^(.*/)?${escaped_flavor}/${NORMALIZED_ARCH}/ ]]; then
                prefix="${BASH_REMATCH[0]}"
                break
            fi
        done < "${listing}"
        [ -n "${prefix}" ] && break
    done
    if ! find_db_bin_dir; then
        if directory_nonempty "${DB_MEDIA_DIR}"; then
            echo -e "${RED}Error: incomplete existing DB runtime at ${DB_MEDIA_DIR}.${NC}" >&2
            exit 1
        fi
        if [ -n "${prefix}" ]; then
            strip_components="$(printf '%s\n' "${prefix%/}" | awk -F/ '{print NF}')"
            (umask 077; tar -xf "${tarball}" -C "${DB_MEDIA_DIR}" \
                --strip-components="${strip_components}" -- "${prefix}")
        else
            # A wrapper directory is not an official single-runtime fallback
            # when it contains a recognized layout for another architecture.
            for flavor in "${flavors[@]}"; do
                escaped_flavor="${flavor//./\\.}"
                if grep -Eq "(^|/)${escaped_flavor}/(x86_64|aarch64)/" "${listing}"; then
                    echo -e "${RED}Error: DB media does not contain architecture ${NORMALIZED_ARCH}.${NC}" >&2
                    exit 1
                fi
            done
            top_levels="$(cut -d/ -f1 "${listing}" | sort -u)"
            top_count="$(printf '%s\n' "${top_levels}" | sed '/^$/d' | wc -l)"
            if [ "${top_count}" -ne 1 ]; then
                echo -e "${RED}Error: DB media lacks ${DATABASE_TYPE}/${NORMALIZED_ARCH}/ or one official top-level directory.${NC}" >&2
                exit 1
            fi
            (umask 077; tar -xf "${tarball}" -C "${DB_MEDIA_DIR}" --strip-components=1)
        fi
    fi
    prepare_mysql_inner_media
    if ! find_db_bin_dir; then
        echo -e "${RED}Error: selected DB media has no ${NORMALIZED_ARCH} server binaries.${NC}" >&2
        exit 1
    fi
    DB_HOME="$(cd "${DB_BIN_DIR}/.." && pwd)"
    chmod 700 "${DB_MEDIA_DIR}"
}

run_db_binary() {
    LD_LIBRARY_PATH="${DB_HOME}/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" "$@"
}

check_db_shared_libraries() {
    local binary output status missing="" names=()
    if [ "${DATABASE_TYPE}" = "postgresql" ]; then
        names=(postgres initdb pg_ctl psql)
    else
        names=(mysqld mysql mysqladmin)
    fi
    for binary in "${names[@]}"; do
        if [ ! -x "${DB_BIN_DIR}/${binary}" ]; then
            echo -e "${RED}Error: required DB executable is missing: ${DB_BIN_DIR}/${binary}${NC}" >&2
            exit 1
        fi
        if output="$(run_db_binary ldd "${DB_BIN_DIR}/${binary}" 2>&1)"; then
            status=0
        else
            status=$?
        fi
        if echo "${output}" | grep -q 'not a dynamic executable'; then continue; fi
        if echo "${output}" | grep -qE '=>[[:space:]]*not found|version .* not found'; then
            missing+="$(printf '%s\n' "${output}" | grep -E '=>[[:space:]]*not found|version .* not found')"
        elif [ "${status}" -ne 0 ]; then
            missing+="$(printf '%s: ldd exited %s: %s\n' "${binary}" "${status}" "${output}")"
        fi
    done
    if [ -n "${missing}" ]; then
        echo -e "${RED}Error: DB shared-library/glibc precheck failed:${NC}" >&2
        printf '%s\n' "${missing}" >&2
        echo "       Install the missing libraries (MySQL commonly needs libaio/numa/ncurses) from OS media." >&2
        echo "       A GLIBC_* version-not-found error also means the host glibc is below the binary's baseline." >&2
        exit 1
    fi
    echo -e "  ${GREEN}✓${NC} DB shared-library/glibc precheck passed"
}

verify_db_version() {
    local version
    if [ "${DATABASE_TYPE}" = "postgresql" ]; then
        version="$(run_db_binary "${DB_BIN_DIR}/postgres" --version 2>&1)"
        if ! echo "${version}" | grep -qE 'postgres \(PostgreSQL\) 15\.'; then
            echo -e "${RED}Error: offline PostgreSQL 15.x is required; found: ${version}${NC}" >&2
            exit 1
        fi
    else
        version="$(run_db_binary "${DB_BIN_DIR}/mysqld" --version 2>&1)"
        if ! echo "${version}" | grep -q 'Ver 8\.4\.' || echo "${version}" | grep -qi MariaDB; then
            echo -e "${RED}Error: Oracle MySQL 8.4.x is required; found: ${version}${NC}" >&2
            exit 1
        fi
    fi
    echo -e "  ${GREEN}✓${NC} ${version}"
}

create_postgresql_account() {
    local db_name="$1" db_user="$2" db_password="$3"
    PGPASSWORD="${POSTGRES_PASSWORD}" APP_DB_NAME="${db_name}" APP_DB_USERNAME="${db_user}" APP_DB_PASSWORD="${db_password}" \
        run_db_binary "${DB_BIN_DIR}/psql" -h 127.0.0.1 -p "${DB_PORT}" --username postgres --dbname postgres --set=ON_ERROR_STOP=1 <<'SQL'
\getenv app_db APP_DB_NAME
\getenv app_user APP_DB_USERNAME
\getenv app_password APP_DB_PASSWORD
SELECT 'CREATE USER ' || quote_ident(:'app_user') || ' WITH PASSWORD ' || quote_literal(:'app_password')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'app_user') \gexec
SELECT 'CREATE DATABASE ' || quote_ident(:'app_db') || ' OWNER ' || quote_ident(:'app_user')
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'app_db') \gexec
GRANT ALL PRIVILEGES ON DATABASE :"app_db" TO :"app_user";
SQL
}

start_and_initialize_postgresql() {
    if [ "$(id -u)" -eq 0 ]; then
        echo -e "${RED}Error: offline PostgreSQL must be initialized and run as a non-root installation user.${NC}" >&2
        exit 1
    fi
    mkdir -p "${DB_DATA_DIR}" "${DB_RUN_DIR}"
    chmod 700 "${DB_DATA_DIR}" "${DB_RUN_DIR}"
    if [ "${DB_DATA_EXISTED}" = "false" ]; then
        POSTGRES_PASSWORD="${POSTGRES_PASSWORD}" run_db_binary "${DB_BIN_DIR}/initdb" \
            -D "${DB_DATA_DIR}" --username=postgres --auth-local=scram-sha-256 --auth-host=scram-sha-256 \
            --pwfile=<(printf '%s\n' "${POSTGRES_PASSWORD}")
    fi
    if ! port_in_use "${DB_PORT}"; then
        (umask 077; run_db_binary "${DB_BIN_DIR}/pg_ctl" -w -D "${DB_DATA_DIR}" \
            -l "${DB_RUN_DIR}/postgresql.log" -o "-p ${DB_PORT} -h 127.0.0.1" start)
    elif [ ! -s "${DB_DATA_DIR}/postmaster.pid" ]; then
        echo -e "${RED}Error: DB_PORT ${DB_PORT} is occupied but the existing PostgreSQL data directory has no live-instance PID file.${NC}" >&2
        exit 1
    fi
    if [ ! -s "${DB_DATA_DIR}/postmaster.pid" ]; then
        echo -e "${RED}Error: PostgreSQL PID file was not created.${NC}" >&2
        exit 1
    fi
    DB_PID="$(head -n 1 "${DB_DATA_DIR}/postmaster.pid")"
    (umask 077; printf '%s\n' "${DB_PID}" > "${DB_PID_FILE}")
    # Root/cluster initialization above is fresh-only. Selected application
    # objects are ensured on every run so sequential --reg/--orc installs can
    # share one retained instance without rotating existing passwords.
    if [ "${INSTALL_REGISTRY}" = "true" ]; then
        create_postgresql_account "${REGISTRY_DB_NAME}" "${REGISTRY_DB_USERNAME}" "${REGISTRY_DB_PASSWORD}"
    fi
    if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
        create_postgresql_account "${ORCH_DB_NAME}" "${ORCH_DB_USERNAME}" "${ORCH_DB_PASSWORD}"
    fi
    DB_LOCATION="offline pg_ctl 127.0.0.1:${DB_PORT} (data: ${DB_DATA_DIR})"
}

wait_for_mysql_socket() {
    local attempt
    for attempt in $(seq 1 60); do
        if [ "${DB_DATA_EXISTED}" = "true" ]; then
            if MYSQL_PWD="${MYSQL_ROOT_PASSWORD}" run_db_binary "${DB_BIN_DIR}/mysqladmin" \
                --no-defaults --protocol=socket --socket="${DB_RUN_DIR}/mysql.sock" -u root ping >/dev/null 2>&1; then
                return 0
            fi
        else
            if MYSQL_PWD="" run_db_binary "${DB_BIN_DIR}/mysqladmin" \
                --no-defaults --protocol=socket --socket="${DB_RUN_DIR}/mysql.sock" -u root ping >/dev/null 2>&1; then
                return 0
            fi
        fi
        sleep 2
    done
    echo -e "${RED}Error: MySQL socket did not become ready.${NC}" >&2
    return 1
}

create_mysql_account() {
    local db_name="$1" db_user="$2" db_password="$3" escaped_password
    escaped_password="${db_password//\'/\'\'}"
    # Identifiers were prevalidated. NO_BACKSLASH_ESCAPES and doubled quotes
    # preserve password literals without putting them in process arguments.
    MYSQL_PWD="${MYSQL_ROOT_PASSWORD}" run_db_binary "${DB_BIN_DIR}/mysql" \
        --no-defaults --protocol=socket --socket="${DB_RUN_DIR}/mysql.sock" -u root <<EOSQL
SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
CREATE DATABASE IF NOT EXISTS \`${db_name}\` CHARACTER SET utf8mb4;
CREATE USER IF NOT EXISTS '${db_user}'@'%' IDENTIFIED BY '${escaped_password}';
GRANT ALL PRIVILEGES ON \`${db_name}\`.* TO '${db_user}'@'%';
EOSQL
}

start_and_initialize_mysql() {
    local escaped_root
    mkdir -p "${DB_DATA_DIR}" "${DB_RUN_DIR}"
    chmod 700 "${DB_DATA_DIR}" "${DB_RUN_DIR}"
    if [ "${DB_DATA_EXISTED}" = "false" ]; then
        run_db_binary "${DB_BIN_DIR}/mysqld" --no-defaults --initialize-insecure \
            --user="$(id -un)" --basedir="${DB_HOME}" --datadir="${DB_DATA_DIR}"
    fi
    if ! port_in_use "${DB_PORT}"; then
        (umask 077; run_db_binary "${DB_BIN_DIR}/mysqld" --no-defaults --daemonize \
            --user="$(id -un)" --basedir="${DB_HOME}" --datadir="${DB_DATA_DIR}" \
            --port="${DB_PORT}" --bind-address=127.0.0.1 --mysqlx=OFF \
            --socket="${DB_RUN_DIR}/mysql.sock" --pid-file="${DB_PID_FILE}" \
            --log-error="${DB_RUN_DIR}/mysql.log")
    fi
    wait_for_mysql_socket
    DB_PID=""
    for attempt in $(seq 1 60); do
        if [ -s "${DB_PID_FILE}" ]; then
            candidate="$(head -n 1 "${DB_PID_FILE}")"
            if [[ "${candidate}" =~ ^[0-9]+$ ]] && kill -0 "${candidate}" 2>/dev/null \
                && ps -p "${candidate}" -o args= 2>/dev/null | grep -q mysqld; then
                DB_PID="${candidate}"
                break
            fi
        fi
        sleep 2
    done
    if [ -z "${DB_PID}" ]; then
        echo -e "${RED}Error: MySQL did not provide a live numeric PID: ${DB_PID_FILE}${NC}" >&2
        echo "       Check log: ${DB_RUN_DIR}/mysql.log" >&2
        exit 1
    fi
    chmod 600 "${DB_PID_FILE}" "${DB_RUN_DIR}/mysql.log" 2>/dev/null || true
    if [ "${DB_DATA_EXISTED}" = "false" ]; then
        escaped_root="${MYSQL_ROOT_PASSWORD//\'/\'\'}"
        MYSQL_PWD="" run_db_binary "${DB_BIN_DIR}/mysql" \
            --no-defaults --protocol=socket --socket="${DB_RUN_DIR}/mysql.sock" -u root <<EOSQL
SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
ALTER USER 'root'@'localhost' IDENTIFIED BY '${escaped_root}';
EOSQL
    fi
    # Ensure only selected application objects; IF NOT EXISTS never changes an
    # existing account's password. Root alteration remains fresh-only.
    if [ "${INSTALL_REGISTRY}" = "true" ]; then
        create_mysql_account "${REGISTRY_DB_NAME}" "${REGISTRY_DB_USERNAME}" "${REGISTRY_DB_PASSWORD}"
    fi
    if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
        create_mysql_account "${ORCH_DB_NAME}" "${ORCH_DB_USERNAME}" "${ORCH_DB_PASSWORD}"
    fi
    DB_LOCATION="offline mysqld 127.0.0.1:${DB_PORT} (data: ${DB_DATA_DIR})"
}

# rollback_failed_install <exit status> — EXIT trap. A failed installation
# must not leave behind what this run started: the service units it enabled,
# and the bundled database it created. A data directory left by a failed run
# would be taken for a kept database by the next attempt, which then never
# runs the fresh-only root initialization; and mysqld or postgres would keep
# the database port. Only what this run created is removed. A database whose
# data existed before the run is stopped and its data kept, as a default
# uninstall keeps it; an external database is never touched. The service
# directories, the nginx entry and the web root are kept: the next run in the
# same directory restores the release around them and starts over.
rollback_failed_install() {
    local rc="$1" pid unit cmdline attempt stopped=false
    [ "${rc}" -ne 0 ] || return 0
    # Nothing this run started: no message.
    if [ -z "${SYSTEMD_UNITS_STARTED:-}" ] && [ -z "${REGISTRY_PID}${OC_BACKEND_PID}" ] \
            && [ "${BUNDLED_DB_STARTED_THIS_RUN}" != "true" ]; then
        return 0
    fi
    trap - EXIT
    set +e
    echo "" >&2
    echo "[ROLLBACK] The installation failed (exit status ${rc}). Stopping what this run started." >&2
    for unit in ${SYSTEMD_UNITS_STARTED:-}; do
        if run_sudo systemctl disable --now "${unit}" >/dev/null 2>&1; then
            echo "  [OK]   Stopped and disabled ${unit}" >&2
        fi
    done
    for pid in "${REGISTRY_PID}" "${OC_BACKEND_PID}"; do
        if [ -n "${pid}" ] && [ -d "/proc/${pid}" ]; then
            cmdline="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
            if printf '%s' "${cmdline}" | grep -qE 'agent_registry|orchestrate'; then
                kill "${pid}" 2>/dev/null && echo "  [OK]   Stopped PID ${pid}" >&2
            fi
        fi
    done
    if [ "${BUNDLED_DB_STARTED_THIS_RUN}" = "true" ]; then
        pid="${DB_PID}"
        if [ "${DATABASE_TYPE}" = "postgresql" ] && [ -x "${DB_BIN_DIR}/pg_ctl" ]; then
            LD_LIBRARY_PATH="${DB_MEDIA_DIR}/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" \
                "${DB_BIN_DIR}/pg_ctl" -D "${DB_DATA_DIR}" stop -m fast >/dev/null 2>&1 || kill "${pid}" 2>/dev/null || true
        elif [[ "${pid}" =~ ^[0-9]+$ ]] && [ -d "/proc/${pid}" ] \
                && tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null | grep -q 'mysqld'; then
            # mysqld shuts down cleanly on SIGTERM; it is never SIGKILLed.
            kill "${pid}" 2>/dev/null || true
        fi
        for attempt in $(seq 1 60); do
            if [ -z "${pid}" ] || [ ! -d "/proc/${pid}" ]; then stopped=true; break; fi
            sleep 1
        done
        if [ "${stopped}" = "true" ]; then
            echo "  [OK]   Stopped the bundled ${DATABASE_TYPE} database (PID ${pid})" >&2
            if [ "${DB_DATA_EXISTED}" = "false" ]; then
                rm -rf -- "${DB_DATA_DIR}"
                echo "  [OK]   Removed the data directory ${DB_DATA_DIR} created by this run" >&2
            else
                echo "  [OK]   Kept the data directory ${DB_DATA_DIR}: it existed before this run" >&2
            fi
        else
            echo "  [WARN] The bundled ${DATABASE_TYPE} database (PID ${pid}) did not stop; it is not killed." >&2
            echo "         Its data directory is kept: ${DB_DATA_DIR}" >&2
        fi
    fi
    echo "[ROLLBACK] Correct the cause and run ./install.sh again." >&2
}
trap 'rollback_failed_install $?' EXIT

resolve_database() {
    if [ "${DATABASE_INTERNAL}" = "false" ]; then
        echo "  External ${DATABASE_TYPE} at ${DB_HOST}:${DB_PORT}; separate databases/users must be precreated."
        return 0
    fi
    local media_name tarball
    snapshot_database_directory
    if [ "${DATABASE_TYPE}" = "postgresql" ]; then media_name="openan-db-postgresql15"; else media_name="openan-db-mysql8.4"; fi
    tarball="$(find_tarball "${media_name}")"
    if [ -z "${tarball}" ]; then
        echo -e "${RED}Error: internal ${DATABASE_TYPE} media not found (${media_name}-*.tar.gz|tar.xz).${NC}" >&2
        exit 1
    fi
    verify_db_checksum "${tarball}"
    extract_db_media "${tarball}"
    check_postgresql_glibc_metadata
    check_db_shared_libraries
    verify_db_version
    if [ "${DATABASE_TYPE}" = "postgresql" ]; then
        start_and_initialize_postgresql
    else
        start_and_initialize_mysql
    fi
    # From here on this run started the bundled database: a later failure
    # stops it again and removes the data directory if this run created it
    # (rollback_failed_install).
    BUNDLED_DB_STARTED_THIS_RUN=true
}

# Application credentials probe each service's own database. This is deliberately
# not a root SELECT 1; independent post-start information_schema acceptance follows.
wait_for_application_database() {
    local python_bin="$1" runtime_file="$2" label="$3"
    # The label is passed as an argument: run_with_runtime_env drops every
    # inherited DB_* variable, so DB_LABEL could not travel through the
    # environment and the probe stopped with KeyError: 'DB_LABEL'.
    DATABASE_INTERNAL="${DATABASE_INTERNAL}" \
        run_with_runtime_env "${runtime_file}" "${python_bin}" - "${label}" <<'PY'
import os
import sys
import time

label = sys.argv[1]
kind = os.environ["PERSISTENCE_MODE"]
last_error = None
for _ in range(60):
    try:
        if kind == "postgresql":
            import psycopg2
            connection = psycopg2.connect(host=os.environ["DB_HOST"], port=int(os.environ["DB_PORT"]),
                                          dbname=os.environ["DB_NAME"], user=os.environ["DB_USERNAME"],
                                          password=os.environ["DB_PASSWORD"], connect_timeout=5)
        else:
            import pymysql
            connection = pymysql.connect(host=os.environ["DB_HOST"], port=int(os.environ["DB_PORT"]),
                                         database=os.environ["DB_NAME"], user=os.environ["DB_USERNAME"],
                                         password=os.environ["DB_PASSWORD"], connect_timeout=5,
                                         read_timeout=5, write_timeout=5)
        with connection.cursor() as cursor:
            cursor.execute("SELECT 1")
            cursor.fetchone()
        connection.close()
        print(f"  Application database connection is ready for {label}.")
        print("  Connectivity is ready; independent schema acceptance follows service startup.")
        break
    except Exception as exc:
        last_error = exc
        time.sleep(2)
else:
    print(f"Error: timed out connecting {label} to its {kind} database: {last_error}", file=sys.stderr)
    if os.environ["DATABASE_INTERNAL"] == "false":
        print("       Ask the DBA to precreate the separate database/user and grant access.", file=sys.stderr)
    print("       Connectivity does not prove schema migration or complete business readiness.", file=sys.stderr)
    raise SystemExit(1)
PY
}

wait_for_application_schema() {
    local python_bin="$1" runtime_file="$2" role="$3" label="$4" attempt output last_output=""
    # The role is passed as an argument: run_with_runtime_env drops every
    # inherited DB_* variable, so it cannot travel through the environment.
    for attempt in $(seq 1 60); do
        if output="$(run_with_runtime_env "${runtime_file}" "${python_bin}" - "${role}" <<'PY'
import os
import sys

role = sys.argv[1]
kind = os.environ["PERSISTENCE_MODE"]
if kind not in ("postgresql", "mysql"):
    raise SystemExit(1)
if role == "registry":
    expected = {
        "agent_card": {"name", "organization", "agent_card_json", "owner", "status", "tags", "layer"},
        "tag": {"tag_id", "name"},
        "agent_status_history": {"name", "organization", "to_status", "created_at"},
        "registry_events": {"event_id", "registry_version", "payload", "status"},
        "registry_event_deliveries": {"subscription_id", "event_id", "registry_version", "status", "attempts"},
        "registry_event_counter": {"counter_name", "version"},
        "subscriptions": {"subscription_id", "callback_url", "event_types_json", "filters_json"},
        "agent_health": {"agent_name", "organization", "last_heartbeat_at", "status"},
        "agent_health_history": {"event_id", "agent_name", "organization", "previous_status", "new_status", "changed_at"},
    }
else:
    expected = {
        "psop": {"id", "name", "psop_content"},
        "execution_records": {"execution_id", "psop_id", "record_content"},
        "users": {"username", "password_hash", "salt", "must_change_password", "password_scheme"},
    }

connection = None
try:
    if kind == "postgresql":
        import psycopg2
        connection = psycopg2.connect(
            host=os.environ["DB_HOST"], port=int(os.environ["DB_PORT"]),
            dbname=os.environ["DB_NAME"], user=os.environ["DB_USERNAME"],
            password=os.environ["DB_PASSWORD"], connect_timeout=5,
            options="-c default_transaction_read_only=on -c statement_timeout=15000",
        )
        connection.set_session(isolation_level="REPEATABLE READ", readonly=True, autocommit=False)
        schema_expression = "current_schema()"
        database_query = "SELECT current_database()"
    else:
        import pymysql
        connection = pymysql.connect(
            host=os.environ["DB_HOST"], port=int(os.environ["DB_PORT"]),
            database=os.environ["DB_NAME"], user=os.environ["DB_USERNAME"],
            password=os.environ["DB_PASSWORD"], connect_timeout=5,
            read_timeout=10, write_timeout=5, charset="utf8mb4", autocommit=False,
        )
        schema_expression = "DATABASE()"
        database_query = "SELECT DATABASE()"

    with connection.cursor() as cursor:
        if kind == "mysql":
            cursor.execute("SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ")
            cursor.execute("SET SESSION TRANSACTION READ ONLY")
        cursor.execute(database_query)
        row = cursor.fetchone()
        if row is None or row[0] != os.environ["DB_NAME"]:
            raise RuntimeError("unexpected database")
        cursor.execute(
            "SELECT table_name, column_name FROM information_schema.columns "
            f"WHERE table_schema = {schema_expression}"
        )
        actual = {}
        for table, column in cursor.fetchall():
            actual.setdefault(table, set()).add(column)
    missing = []
    for table, columns in expected.items():
        absent = sorted(columns - actual.get(table, set()))
        if not actual.get(table):
            missing.append(f"table {table}")
        elif absent:
            missing.append(f"{table} columns {','.join(absent)}")
    if missing:
        for item in missing:
            print(f"MISSING_SCHEMA {item}")
        raise SystemExit(1)
    print("SCHEMA_OK")
except SystemExit:
    raise
except Exception as exc:
    print(f"SCHEMA_PROBE_ERROR {type(exc).__name__}")
    raise SystemExit(1)
finally:
    if connection is not None:
        try:
            connection.rollback()
            connection.close()
        except Exception as exc:
            print(f"SCHEMA_CLEANUP_ERROR {type(exc).__name__}")
            raise SystemExit(1)
PY
        )"; then
            printf '%s\n' "${output}"
            echo -e "  ${GREEN}✓${NC} ${label} schema/migration acceptance passed."
            return 0
        fi
        last_output="${output}"
        sleep 2
    done
    printf '%s\n' "${last_output}" >&2
    echo -e "${RED}Error: ${label} schema/migration acceptance timed out.${NC}" >&2
    return 1
}

wait_for_registry_ready() {
    local attempt
    if [ "${INSTALL_REGISTRY}" = "true" ]; then
        for attempt in $(seq 1 60); do
            if (cd "${REG_ROOT_DIR}" && run_with_runtime_env "${REG_ROOT_DIR}/etc/conf/openan-runtime.env" "${REG_VENV_DIR}/bin/python" -m agent_registry.healthcheck >/dev/null 2>&1); then
                echo -e "  ${GREEN}✓${NC} registry-center /health is ready."
                return 0
            fi
            sleep 2
        done
    else
        for attempt in $(seq 1 60); do
            if registry_health_ok "${AGENT_REGISTRY_URL}"; then
                echo -e "  ${GREEN}✓${NC} external registry-center /health is ready."
                return 0
            fi
            sleep 2
        done
    fi
    echo -e "${RED}Error: registry-center did not become healthy within the startup timeout.${NC}" >&2
    echo "       /health is independent of DB connectivity and schema acceptance." >&2
    return 1
}

# ensure_venv <venv-dir> — create the virtual environment when it is missing
# and keep an existing one (design section 1.11, review fix 41-2: it was
# rebuilt unconditionally). A venv whose interpreter no longer runs, for
# example after a system Python upgrade, is the only case recreated.
ensure_venv() {
    local venv_dir="$1"
    if [ -d "${venv_dir}" ]; then
        if [ -x "${venv_dir}/bin/python" ] && "${venv_dir}/bin/python" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 12) else 1)' >/dev/null 2>&1; then
            echo -e "  ${GREEN}✓${NC} Existing venv kept at ${venv_dir} (re-installation; it is not rebuilt)."
            return 0
        fi
        echo -e "  ${YELLOW}The existing venv at ${venv_dir} has no usable Python 3.12+ interpreter; it is recreated.${NC}"
        rm -rf "${venv_dir}"
    fi
    "$PYTHON_CMD" -m venv "${venv_dir}"
    echo -e "  ${GREEN}✓${NC} venv created at ${venv_dir}"
}

# =============================================================================
# Step 4.5: Resolve the selected database (offline, no network access)
# =============================================================================
echo -e "${YELLOW}Step 4.5: Resolving ${DATABASE_TYPE} (internal=${DATABASE_INTERNAL})...${NC}"
prepare_selinux
resolve_database
write_install_state || echo -e "  ${YELLOW}⚠ Could not write ${INSTALL_STATE_FILE}; uninstall.sh then uses its default paths.${NC}"
echo ""

# =============================================================================
# Step 5: Install registry-center
# =============================================================================
if [ "${INSTALL_REGISTRY}" = "true" ]; then
echo -e "${YELLOW}Step 5: Setting up registry-center...${NC}"

REG_VENV_DIR="${REG_ROOT_DIR}/venv"
REG_REQUIREMENTS_FILE="${REG_ROOT_DIR}/requirements.txt"

cd "$REG_ROOT_DIR"

# The venv is an installation product that a re-installation keeps.
ensure_venv "$REG_VENV_DIR"

# Upgrade pip from local wheels
"${REG_VENV_DIR}/bin/pip" install --upgrade pip wheel setuptools --no-index --find-links "$REG_WHEELS_DIR" 2>/dev/null || true

# Install dependencies from local wheels (no internet needed)
echo -e "  ${YELLOW}Installing dependencies from wheels (this may take a moment)...${NC}"
if ! "${REG_VENV_DIR}/bin/pip" install --no-index --find-links "$REG_WHEELS_DIR" \
    -r "$REG_REQUIREMENTS_FILE" 2>&1 | sed 's/^/  /'; then
    echo -e "${RED}Error: Failed to install dependencies.${NC}"
    exit 1
fi
echo -e "  ${GREEN}✓${NC} Python dependencies installed"

# TLS material of the registry-center listener (etc/ssl). With HTTPS off
# nothing is generated. REGISTRY_TLS_DIR names an operator bundle; otherwise the
# installer generates its development-only self-signed bundle with the dynamic
# SAN set, and with REGISTRY_VERIFY_CLIENT=true the probe-client pair of the
# local health probe. CERT_PASSWORD keys a newly generated private key and is
# passed through the process environment only (ADR-023). Any failure ends the
# installation here (review fix 46: no "warn and continue" on a broken bundle);
# existing raw, deployment and client files are never overwritten.
echo -e "  ${YELLOW}Preparing registry-center TLS material...${NC}"
prepare_tls_bundle REGISTRY "${REG_ROOT_DIR}" registry-center REGISTRY_TLS_SOURCE
REGISTRY_TLS_CRL="${TLS_CRL}"

# data/ is runtime state of the service. Only a freshly extracted tree is
# cleaned of what the release ships there (the stale agent-card data of an
# earlier --sample run, ADR-009); an existing tree keeps data/ across
# re-installations and default uninstalls (design section 1.11). The former
# unconditional removal destroyed the data a default uninstall preserves.
if [ "${REG_FRESH_EXTRACT}" = "true" ]; then
    if [ -d "${REG_ROOT_DIR}/data" ]; then
        rm -rf "${REG_ROOT_DIR}/data"
        echo -e "  ${GREEN}✓${NC} Removed the release data/ directory of the fresh tree."
    fi
else
    echo -e "  ${GREEN}✓${NC} Existing ${REG_ROOT_DIR}/data kept (re-installation over an existing installation)."
fi

echo -e "  ${YELLOW}Installing registry-center model file, signing material and credentials...${NC}"
install_models_file "${REG_ROOT_DIR}" REGISTRY_MODELS_FILE registry-center
prepare_signing_bundle
prepare_registry_credentials

# Render configuration directly instead of answering the dynamic init wizard.
# Validation and startup consume the same 0600 managed runtime environment.
echo -e "  ${YELLOW}Rendering registry-center configuration...${NC}"
write_registry_runtime_env
render_registry_configuration

# Bounded static/TLS validation only; DB, migration and readiness have separate checks.
echo -e "  ${YELLOW}Validating registry-center configuration (non-interactive)...${NC}"
(cd "${REG_ROOT_DIR}" && run_with_runtime_env "${REG_RUNTIME_ENV}" \
    "${REG_VENV_DIR}/bin/python" -m agent_registry.init --non-interactive)
assert_auth_red_line "${REG_RUNTIME_ENV}" REGISTRY
# Independent acceptance: the non-interactive entry instantiates neither the
# signer nor the token provider, and a missing file makes the service skip its
# signer at runtime, so both are exercised here before anything is started.
verify_registry_auth_readiness
verify_registry_signer
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    if [ "${REGISTRY_AUTH_MODE}" = "static_bearer" ]; then
        echo -e "${BLUE}[CHECK] Verifying that REGISTRY_ACCESS_TOKEN is provisioned for registry-center...${NC}"
        credential_file_tool check "${REG_VENV_DIR}/bin/python" "${REGISTRY_CREDENTIAL_SOURCE}" \
            "${REGISTRY_HMAC_KEY}" "${REGISTRY_ACCESS_TOKEN_VALUE}"
    fi
elif [ "${REGISTRY_AUTH_MODE}" = "static_bearer" ] && [ -n "${REGISTRY_ACCESS_TOKEN_VALUE}" ]; then
    # Registry-only: no orchestration-center starts now, so a mismatch is reported, not fatal.
    credential_file_tool check "${REG_VENV_DIR}/bin/python" "${REGISTRY_CREDENTIAL_SOURCE}" \
        "${REGISTRY_HMAC_KEY}" "${REGISTRY_ACCESS_TOKEN_VALUE}" \
        || echo -e "  ${YELLOW}⚠ A later --orc installation will be refused until this token is provisioned in ${REGISTRY_CREDENTIAL_SOURCE}.${NC}"
fi
apply_permission_baseline "${REG_ROOT_DIR}"
# The tree now carries valid runtime state (design section 1.11).
mark_installed "${REG_ROOT_DIR}" "$(media_tag "$REG_TARBALL" "registry-center")"
echo -e "  ${GREEN}✓${NC} Configuration complete."

cd "$SCRIPT_DIR"
echo ""
else
    echo -e "${YELLOW}Step 5: Setting up registry-center...${NC}"
    echo -e "  ${YELLOW}⚠ Skipped (--orc only, no --reg).${NC}"
    echo ""
fi

# =============================================================================
# Step 6: Install orchestration-center
# =============================================================================
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
echo -e "${YELLOW}Step 6: Setting up orchestration-center...${NC}"

ORC_VENV_DIR="${ORC_ROOT_DIR}/venv"
ORC_REQUIREMENTS_FILE="${ORC_ROOT_DIR}/requirements.txt"
ORC_FRONTEND_DIR="${ORC_ROOT_DIR}/workflow-designer"

cd "$ORC_ROOT_DIR"

# The venv is an installation product that a re-installation keeps.
ensure_venv "$ORC_VENV_DIR"

# Upgrade pip from local wheels
"${ORC_VENV_DIR}/bin/pip" install --upgrade pip wheel setuptools --no-index --find-links "$ORC_WHEELS_DIR" 2>/dev/null || true

# Install dependencies from local wheels (no internet needed)
echo -e "  ${YELLOW}Installing dependencies from wheels (this may take a moment)...${NC}"
if ! "${ORC_VENV_DIR}/bin/pip" install --no-index --find-links "$ORC_WHEELS_DIR" \
    -r "$ORC_REQUIREMENTS_FILE" 2>&1 | sed 's/^/  /'; then
    echo -e "${RED}Error: Failed to install dependencies.${NC}"
    exit 1
fi
echo -e "  ${GREEN}✓${NC} Python dependencies installed"

# Web entry (deployment contract L20, L189): the openan-portal release from
# the bundle when FRONTEND_TYPE=portal is configured, otherwise the
# workflow-designer build. The decision is taken before the designer build,
# which the portal makes unnecessary.
echo -e "  ${YELLOW}Selecting the web entry (FRONTEND_TYPE=${CONFIG_VALUES[FRONTEND_TYPE]})...${NC}"
resolve_portal_media
if [ "${FRONTEND_TYPE_EFFECTIVE}" = "portal" ]; then
    echo -e "  ${YELLOW}Deploying the openan-portal release to ${NGINX_WEBROOT}/...${NC}"
    deploy_webroot "${PORTAL_DIST_ROOT}"
    rm -rf "${PORTAL_DIST_DIR}"
    FRONTEND_DEPLOYED="openan-portal $(media_version "$PORTAL_DIST_FILE" "openan-portal-dist") (verified offline media $(basename "$PORTAL_DIST_FILE"))"
    echo -e "  ${YELLOW}⚠ workflow-designer build skipped: the portal is the web entry.${NC}"
else
    FRONTEND_DEPLOYED="workflow-designer (built from the npm cache)"
    # Build frontend from npm cache
    if [ -d "$ORC_FRONTEND_DIR" ] && [ -d "$ORC_NPM_CACHE_DIR" ]; then
        cd "$ORC_FRONTEND_DIR"

        echo -e "  ${YELLOW}Running npm install (offline, from cache)...${NC}"
        npm install --force --offline --no-audit --no-fund --cache "$ORC_NPM_CACHE_DIR" 2>&1 | sed 's/^/  /' || {
            echo -e "${RED}Error: npm install failed.${NC}"
            echo "       The npm cache may be incomplete."
            cd "$SCRIPT_DIR"
            exit 1
        }
        echo -e "  ${GREEN}✓${NC} Frontend dependencies installed"

        echo -e "  ${YELLOW}Building frontend static assets...${NC}"
        npm run build > "${ORC_ROOT_DIR}/log/frontend-build.log" 2>&1 || {
            echo -e "${RED}Error: Frontend build failed.${NC}"
            echo "       Check log: ${ORC_ROOT_DIR}/log/frontend-build.log"
            cd "$SCRIPT_DIR"
            exit 1
        }
        echo -e "  ${GREEN}✓${NC} Frontend built to dist/"

        # Deploy static assets to the system web directory (see ADR-014)
        echo -e "  ${YELLOW}Deploying static assets to ${NGINX_WEBROOT}/...${NC}"
        deploy_webroot "${ORC_FRONTEND_DIR}/dist"

        cd "$ORC_ROOT_DIR"
    else
        echo -e "${YELLOW}  Frontend not available (no npm cache or no frontend dir): nginx serves no web entry.${NC}"
        echo "       Pack orchestration-center with its npm cache, or add openan-portal-dist-<version>.tar.gz to the bundle."
    fi
fi

# TLS material of the orchestration-center listener (etc/ssl): operator bundle
# (ORCH_TLS_DIR) or the installer's self-signed bundle with the dynamic SAN set
# and, with ORCH_VERIFY_CLIENT=true, the probe-client pair of the local health
# probe. With HTTPS off nothing is generated; any failure ends the installation.
echo -e "  ${YELLOW}Preparing orchestration-center TLS material...${NC}"
prepare_tls_bundle ORCH "${ORC_ROOT_DIR}" orchestration-center ORCH_TLS_SOURCE
ORCH_TLS_CRL="${TLS_CRL}"

# The managed LLM_CONFIG_FILE target; configure_llm.sh in Step 7 fills the chat entry.
echo -e "  ${YELLOW}Installing orchestration-center model file...${NC}"
install_models_file "${ORC_ROOT_DIR}" ORCH_MODELS_FILE orchestration-center

cd "$SCRIPT_DIR"
echo ""
else
    echo -e "${YELLOW}Step 6: Setting up orchestration-center...${NC}"
    echo -e "  ${YELLOW}⚠ Skipped (--reg only, no --orc).${NC}"
    echo ""
fi

# =============================================================================
# Step 7: Configure registry URL, OC environment & LLM
# =============================================================================
echo -e "${YELLOW}Step 7: Configuring registry URL, OC environment & LLM...${NC}"

# --- Configure agent_registry_url and the OC private runtime environment ---
# The registry URL is one computed value shared by the OC managed env and
# server.conf: a locally installed RC follows the scheme the installer renders
# for it, while an external RC URL comes from config input or the interactive
# prompt and is never scheme-rewritten. It is resolved before the LLM step
# because configure_llm.sh writes into the OC runtime env.
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    ORC_SERVER_CONF="${ORC_ROOT_DIR}/etc/conf/server.conf"
    if [ "${INSTALL_REGISTRY}" = "false" ]; then
        DEFAULT_REGISTRY_URL="${CONFIG_VALUES[AGENT_REGISTRY_URL]:-https://127.0.0.1:5000}"
        USER_REGISTRY_URL="${DEFAULT_REGISTRY_URL}"
        if [ "${NON_INTERACTIVE}" = "false" ]; then
            echo ""
            echo -e "  ${YELLOW}Orchestration-center needs to connect to a running registry-center.${NC}"
            read -r -p "        Enter registry center URL [${DEFAULT_REGISTRY_URL}]: " USER_REGISTRY_URL < /dev/tty || USER_REGISTRY_URL=""
            USER_REGISTRY_URL="${USER_REGISTRY_URL:-${DEFAULT_REGISTRY_URL}}"
        fi
        AGENT_REGISTRY_URL="${USER_REGISTRY_URL}"
    else
        # The locally installed RC endpoint follows the rendered backend scheme.
        AGENT_REGISTRY_URL="${REGISTRY_SCHEME}://127.0.0.1:5000"
    fi
    if ! validate_registry_url "${AGENT_REGISTRY_URL}"; then
        echo -e "${RED}Error: AGENT_REGISTRY_URL must be http(s)://host[:port][/base/path] without credentials, query or fragment.${NC}" >&2
        exit 1
    fi
    validate_runtime_value AGENT_REGISTRY_URL "${AGENT_REGISTRY_URL}"
    # TLS material orchestration-center uses towards registry-center
    # (etc/registry_tls): trust.cer only with ORCH_CLIENT_VERIFY_SERVER=true,
    # the client identity whenever registry-center verifies clients; issued from
    # a local self-signed registry bundle or taken from REGISTRY_CLIENT_TLS_DIR.
    prepare_registry_client_bundle "${AGENT_REGISTRY_URL}"
    if [ "${INSTALL_REGISTRY}" = "false" ]; then
        # Review fix 27: fail now, not after OC is installed, when the external
        # registry cannot be reached or does not know the OC credential.
        probe_external_registry "${AGENT_REGISTRY_URL}"
        if [ "${REGISTRY_AUTH_MODE}" = "static_bearer" ]; then
            echo -e "${BLUE}[CHECK] Verifying that REGISTRY_ACCESS_TOKEN is provisioned on the external registry-center...${NC}"
            credential_file_tool check "${ORC_VENV_DIR}/bin/python" "${REGISTRY_CREDENTIAL_SOURCE}" \
                "${REGISTRY_HMAC_KEY}" "${REGISTRY_ACCESS_TOKEN_VALUE}"
        fi
    fi
    if [ ! -f "${ORC_SERVER_CONF}" ] || [ ! -f "${ORC_ROOT_DIR}/etc/conf/server.properties" ]; then
        echo -e "${RED}Error: OC server.conf/server.properties are required for managed URL rendering.${NC}" >&2
        exit 1
    fi
    ORC_ROOT="${ORC_ROOT_DIR}" DATABASE_TYPE="${DATABASE_TYPE}" AGENT_REGISTRY_URL="${AGENT_REGISTRY_URL}" "${ORC_VENV_DIR}/bin/python" - <<'PY'
import json
import os
import tempfile
from pathlib import Path

root = Path(os.environ["ORC_ROOT"])
conf_dir = root / "etc" / "conf"
server = conf_dir / "server.conf"
properties = conf_dir / "server.properties"
profile_path = conf_dir / "db" / f"{os.environ['DATABASE_TYPE']}.json"
if profile_path.is_file():
    try:
        profile = json.loads(profile_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise SystemExit(f"Invalid active SQL profile {profile_path}: {exc}")
    if not isinstance(profile, dict):
        raise SystemExit(f"Active SQL profile must be a JSON object: {profile_path}")
    if "password" in profile:
        raise SystemExit(f"Literal passwords are forbidden in active SQL profile: {profile_path}")
    if profile.get("password_env", "DB_PASSWORD") != "DB_PASSWORD":
        raise SystemExit(f"Active SQL profile password_env must be DB_PASSWORD or omitted: {profile_path}")
for line in properties.read_text(encoding="utf-8").splitlines():
    stripped = line.strip()
    if stripped and not stripped.startswith("#") and "=" in stripped:
        if stripped.split("=", 1)[0].strip().lower() == "agent_registry_url":
            raise SystemExit("agent_registry_url must not also live in server.properties")
output = []
seen = False
for line in server.read_text(encoding="utf-8").splitlines():
    stripped = line.strip()
    if stripped and not stripped.startswith("#") and "=" in stripped:
        key = stripped.split("=", 1)[0].strip()
        if key.lower() == "agent_registry_url":
            if seen:
                raise SystemExit("Duplicate agent_registry_url in server.conf")
            seen = True
            line = f"{key}={os.environ['AGENT_REGISTRY_URL']}"
    output.append(line)
if not seen:
    raise SystemExit("Missing agent_registry_url in server.conf")
content = "\n".join(output) + "\n"
fd, temporary = tempfile.mkstemp(prefix=".server.conf.", dir=str(conf_dir))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        os.fchmod(stream.fileno(), 0o600)
        stream.write(content)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, server)
except BaseException:
    try:
        os.close(fd)
    except OSError:
        pass
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
PY
    write_orchestration_runtime_env
    assert_auth_red_line "${ORC_RUNTIME_ENV}" ORCH
    validate_orchestration_sql_profile
    if [ "${ORCH_SCHEME}" = "https" ]; then verify_orchestration_tls; fi
    # The tree now carries valid runtime state (design section 1.11).
    mark_installed "${ORC_ROOT_DIR}" "$(media_tag "$ORC_TARBALL" "orchestration-center")"
    echo -e "  ${GREEN}✓${NC} OC registry URL and private runtime environment rendered."
fi

# --- LLM Configuration ---
# Build LLM_FLAGS from install targets
LLM_FLAGS=""
[ "${INSTALL_REGISTRY}" = "true" ] && LLM_FLAGS="--reg"
[ "${INSTALL_ORCHESTRATION}" = "true" ] && LLM_FLAGS="${LLM_FLAGS} --orc"
LLM_FLAGS="${LLM_FLAGS# }"

echo -e "  ${YELLOW}LLM configuration is required for the chat model.${NC}"
echo ""
echo "  You can skip this step and run configure_llm.sh later."
echo ""
LLM_SKIPPED=false
if [ "${NON_INTERACTIVE}" = "true" ]; then
    LLM_SKIPPED=true
    echo -e "  ${YELLOW}⚠ Non-interactive mode: LLM configuration skipped.${NC}"
else
    read -r -p "        Skip LLM configuration and configure manually? [y/N]: " SKIP_LLM_INPUT < /dev/tty || SKIP_LLM_INPUT=""
    case "${SKIP_LLM_INPUT}" in
        [yY]|[yY][eE][sS])
            LLM_SKIPPED=true
            echo -e "  ${YELLOW}⚠ LLM configuration skipped.${NC}"
            echo "         Run configure_llm.sh later to configure."
            ;;
    esac
fi

if [ "${LLM_SKIPPED}" = "false" ]; then
    echo -e "  ${YELLOW}Starting interactive LLM configuration via configure_llm.sh...${NC}"
    echo ""
    bash "${SCRIPT_DIR}/configure_llm.sh" ${LLM_FLAGS}
else
    echo -e "  ${YELLOW}⚠ LLM configuration skipped. Default values will be used.${NC}"
fi

# Always print configure_llm.sh usage
echo ""
echo -e "  ${YELLOW}To reconfigure LLM at any time:${NC}"
echo "    ./configure_llm.sh --reg --orc"
echo "    ./configure_llm.sh --model <model> --url <url> --api-key <key>"
echo "    LLM_API_KEY=your-key ./configure_llm.sh --model <model> --url <url>"
echo ""
echo ""

# =============================================================================
# Step 8: Configure nginx (the public entry and the backend routes)
# =============================================================================
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
echo -e "${YELLOW}Step 8: Configuring nginx...${NC}"

# Public entry certificate: an operator bundle (PUBLIC_TLS_DIR), the existing
# certificate, or a self-signed one with DNS/IP SANs (review fix 25). Only an
# HTTPS entry loads a certificate; PUBLIC_ENABLE_HTTPS=false renders a plain
# listener (trusted networks/demonstrations only, deployment contract L140).
if [ "${PUBLIC_ENABLE_HTTPS}" = "true" ]; then
    prepare_public_tls
else
    PUBLIC_TLS_BLOCK=""
    PUBLIC_TLS_SOURCE=""
    PUBLIC_TLS_SAN=""
    echo -e "  ${YELLOW}⚠ PUBLIC_ENABLE_HTTPS=false: the public entry is plain HTTP; no certificate is generated or loaded.${NC}"
fi

# Backend discovery, rendered at install time: the equivalent of
# containerized/build/portal/15-openan-backends.envsh:17-25 (design section
# 1.8). The scheme follows each backend's ENABLE_HTTPS, the host is 127.0.0.1
# and the ports are 5001/5000; an external registry-center (--orc only) uses
# the operator URL unchanged, its scheme included.
# nginx-side material of each locally installed HTTPS backend and the proxy_ssl
# lines of its location (configure.py:87-107). An external registry-center keeps
# its plain proxy_pass: its TLS is not managed by this installation.
REGISTRY_BACKEND_SCHEME="http"
ORCH_BACKEND_SCHEME="${ORCH_SCHEME}"
BACKEND_URL="${ORCH_BACKEND_SCHEME}://127.0.0.1:5001"
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    REGISTRY_BACKEND_SCHEME="${REGISTRY_SCHEME}"
    REGISTRY_URL="${REGISTRY_BACKEND_SCHEME}://127.0.0.1:5000"
    install_nginx_proxy_bundle REGISTRY "${REG_ROOT_DIR}" registry-center "${REGISTRY_TLS_SOURCE}" REGISTRY_PROXY_TLS_SOURCE REGISTRY_PROXY_TLS_BLOCK
else
    REGISTRY_URL="${AGENT_REGISTRY_URL%/}"
fi
# Origin and base path of each upstream for the renderers. The local backends
# have no base path; an external registry-center URL may carry one.
BACKEND_ORIGIN="${BACKEND_URL}"
BACKEND_BASE=""
REGISTRY_ORIGIN="${REGISTRY_URL}"
REGISTRY_BASE=""
case "${REGISTRY_URL}" in
    *://*/*)
        rc_rest="${REGISTRY_URL#*://}"
        REGISTRY_ORIGIN="${REGISTRY_URL%%://*}://${rc_rest%%/*}"
        REGISTRY_BASE="/${rc_rest#*/}"
        echo -e "  ${BLUE}External registry-center is reached under the base path ${REGISTRY_BASE} (${REGISTRY_ORIGIN}).${NC}"
        ;;
esac
install_nginx_proxy_bundle ORCH "${ORC_ROOT_DIR}" orchestration-center "${ORCH_TLS_SOURCE}" ORCH_PROXY_TLS_SOURCE ORCH_PROXY_TLS_BLOCK

# Generate nginx configuration file
echo -e "  ${YELLOW}Generating nginx configuration (frontend: ${FRONTEND_TYPE_EFFECTIVE}; entry: ${PUBLIC_SCHEME}://${PUBLIC_BIND}:${PUBLIC_PORT})...${NC}"
NGINX_CONF_LOCAL="${ORC_ROOT_DIR}/etc/conf/openan-nginx.conf"
# Review fix 49: the rendered conf lives beside the runtime env (etc/conf,
# 0600), not in the preserved log/ directory.
mkdir -p "${ORC_ROOT_DIR}/etc/conf"
(umask 077; render_nginx_conf > "$NGINX_CONF_LOCAL")
chmod 600 "$NGINX_CONF_LOCAL"

# Deploy configuration to nginx conf.d
NGINX_CONF_DEST="/etc/nginx/conf.d/openan.conf"
run_sudo cp "$NGINX_CONF_LOCAL" "$NGINX_CONF_DEST"
echo -e "  ${GREEN}✓${NC} Configuration deployed to ${NGINX_CONF_DEST}"

# Debian/Ubuntu ship a default site; it is backed up, not deleted (review fix 44).
backup_nginx_default_site

# Test nginx configuration
echo -e "  ${YELLOW}Validating nginx configuration...${NC}"
if run_sudo "$NGINX_BIN" -t 2>&1; then
    echo -e "  ${GREEN}✓${NC} nginx configuration is valid."
else
    echo -e "${RED}Error: nginx configuration test failed.${NC}"
    exit 1
fi
echo ""
else
    echo -e "${YELLOW}Step 8: Configuring nginx...${NC}"
    echo -e "  ${YELLOW}⚠ Skipped (--reg only, no --orc).${NC}"
    echo ""
fi

# =============================================================================
# Step 9: Start services
# =============================================================================
echo -e "${YELLOW}Step 9: Starting services...${NC}"

# systemd units when available, nohup otherwise (see render_service_unit).
resolve_service_manager

# Clean all sample agent ports (defensive — residual samples.start_agents_server
# processes from a previous --sample run can cause 404 on orchestration API routes).
# See ADR-009 for the full 11-port sample agent architecture.
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    for sap in 8899 8900 8901 8902 8903 8904 8905 8906 8907 26335 26336; do
        cleanup_sample_port "${sap}"
    done
fi

# Start registry-center (port 5000), then require /health, the published JWKS
# and schema acceptance. The model file is checked against the final runtime
# env because configure_llm.sh may just have added LLM_CHAT_API_KEY.
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    wait_for_application_database "${REG_VENV_DIR}/bin/python" "${REG_RUNTIME_ENV}" "registry-center"
    validate_models_file "${REG_VENV_DIR}/bin/python" "${REG_RUNTIME_ENV}" "${REG_ROOT_DIR}" registry registry-center
    config_state_report "registry-center" "${REG_ROOT_DIR}" \
        "models.yaml=${REG_ROOT_DIR}/etc/config/models.yaml" "runtime.env=${REG_RUNTIME_ENV}" \
        "sign.cer=${REG_ROOT_DIR}/etc/sign_cert/sign.cer" "sign_key.pem=${REG_ROOT_DIR}/etc/sign_cert/sign_key.pem"
    start_service "openan-registry-center.service" "${REG_ROOT_DIR}" "agent_registry.start" "${REG_RUNTIME_ENV}" \
        "${REG_ROOT_DIR}/log/registry-center.log" 5000 "registry-center" "${DB_SYSTEMD_UNIT}"
    REGISTRY_PID="${SERVICE_PID}"
    REGISTRY_VIA="${STARTED_VIA}"
    if ! wait_for_registry_ready; then
        fail_service "openan-registry-center.service" "${REG_ROOT_DIR}/log/registry-center.log"
    fi
    if ! verify_registry_jwks; then
        fail_service "openan-registry-center.service" "${REG_ROOT_DIR}/log/registry-center.log"
    fi
    if ! wait_for_application_schema "${REG_VENV_DIR}/bin/python" "${REG_RUNTIME_ENV}" registry registry-center; then
        fail_service "openan-registry-center.service" "${REG_ROOT_DIR}/log/registry-center.log"
    fi
    config_state_record "${REG_ROOT_DIR}" \
        "models.yaml=${REG_ROOT_DIR}/etc/config/models.yaml" "runtime.env=${REG_RUNTIME_ENV}" \
        "sign.cer=${REG_ROOT_DIR}/etc/sign_cert/sign.cer" "sign_key.pem=${REG_ROOT_DIR}/etc/sign_cert/sign_key.pem"
    REGISTRY_STARTED=true
fi

# Start orchestration-center only after the selected local or remote RC is ready.
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    wait_for_application_database "${ORC_VENV_DIR}/bin/python" "${ORC_RUNTIME_ENV}" "orchestration-center"
    if [ "${INSTALL_REGISTRY}" = "false" ]; then
        if ! wait_for_registry_ready; then
            echo -e "${RED}Error: external registry-center at ${AGENT_REGISTRY_URL} did not become healthy; orchestration-center was not started.${NC}" >&2
            exit 1
        fi
    fi
    if [ "${INSTALL_REGISTRY}" = "true" ] && [ "${REGISTRY_SCHEME}" = "https" ]; then
        # Acceptance of the OC -> registry-center cell with the managed client
        # material: the certificate verifies against REGISTRY_CA_FILE with the
        # host name 127.0.0.1 (or verification is explicitly off) and an mTLS
        # registry accepts the client identity. Failure stops the started registry.
        echo -e "${BLUE}[CHECK] Verifying orchestration-center -> registry-center TLS (server verification=${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}, client certificate=${REGISTRY_CLIENT_CERT:-none})...${NC}"
        if ! registry_tls_probe "${AGENT_REGISTRY_URL}" 10; then
            echo -e "${RED}Error: orchestration-center cannot reach registry-center with its TLS options; refusing to start it and stopping registry-center.${NC}" >&2
            fail_service "openan-registry-center.service" "${REG_ROOT_DIR}/log/registry-center.log"
        fi
        echo -e "  ${GREEN}✓${NC} registry-center accepted the TLS options of orchestration-center."
    fi
    validate_models_file "${ORC_VENV_DIR}/bin/python" "${ORC_RUNTIME_ENV}" "${ORC_ROOT_DIR}" orchestration orchestration-center
    config_state_report "orchestration-center" "${ORC_ROOT_DIR}" \
        "models.yaml=${ORC_ROOT_DIR}/etc/config/models.yaml" "runtime.env=${ORC_RUNTIME_ENV}"
    apply_permission_baseline "${ORC_ROOT_DIR}"
    start_service "openan-orchestration-center.service" "${ORC_ROOT_DIR}" "orchestrate.start" "${ORC_RUNTIME_ENV}" \
        "${ORC_ROOT_DIR}/log/backend.log" 5001 "orchestration-center" "${DB_SYSTEMD_UNIT}"
    OC_BACKEND_PID="${SERVICE_PID}"
    OC_VIA="${STARTED_VIA}"
    if [ "${ORCH_SCHEME}" = "https" ]; then
        wait_for_orchestration_https_ready || fail_service "openan-orchestration-center.service" "${ORC_ROOT_DIR}/log/backend.log"
    fi
    if ! wait_for_application_schema "${ORC_VENV_DIR}/bin/python" "${ORC_RUNTIME_ENV}" orchestration orchestration-center; then
        fail_service "openan-orchestration-center.service" "${ORC_ROOT_DIR}/log/backend.log"
    fi
    config_state_record "${ORC_ROOT_DIR}" \
        "models.yaml=${ORC_ROOT_DIR}/etc/config/models.yaml" "runtime.env=${ORC_RUNTIME_ENV}"
    OC_STARTED=true
fi

# stop_examples <pid> — the examples server does not always exit on SIGTERM
# (its graceful shutdown can hang), so it gets a few seconds and then SIGKILL,
# as uninstall.sh does with sample processes.
stop_examples() {
    local pid="$1" _
    kill "${pid}" 2>/dev/null || true
    for _ in $(seq 1 10); do kill -0 "${pid}" 2>/dev/null || return 0; sleep 0.5; done
    kill -9 "${pid}" 2>/dev/null || true
    for _ in $(seq 1 10); do kill -0 "${pid}" 2>/dev/null || return 0; sleep 0.5; done
    return 1
}

# examples_pid — the PID of the examples server of this installation. The
# server is started through run_with_runtime_env, whose subshell becomes the
# Python process: the PID of the background job is not the server's.
examples_pid() {
    pgrep -u "$(id -u)" -f "^${ORC_VENV_DIR}/bin/python -m samples.start_agents_server$" | head -n 1
}

# examples_listening <pid> — the examples server owns a listening socket. Its
# ports come from the sample agent cards (the host agent and the SPN agents of
# the pinned release), so the check names no port: the 8080 of earlier releases
# is not used any more.
examples_listening() {
    command -v ss >/dev/null 2>&1 || return 1
    ss -ltnp 2>/dev/null | grep -q "pid=${1},"
}

# Start agents examples server (provides sample agents for testing)
if [ "${INSTALL_ORCHESTRATION}" = "true" ] && [ "${START_SAMPLE}" = "true" ]; then
    AGENTS_PORT=8080
    require_service_port "${AGENTS_PORT}" "agents examples server"
    echo -e "  ${YELLOW}Starting agents examples server (the addresses are those of the sample agent cards)...${NC}"
    cd "$ORC_ROOT_DIR"
    # The examples register their cards in registry-center and therefore need the
    # managed environment of orchestration-center (AGENT_REGISTRY_URL, the
    # integration token). Started without it every call fails authentication and
    # registry-center bans this host for its cooldown, which also cuts off
    # orchestration-center and the nginx entry.
    run_with_runtime_env "${ORC_RUNTIME_ENV}" \
        nohup "${ORC_VENV_DIR}/bin/python" -m samples.start_agents_server \
        > "${ORC_ROOT_DIR}/log/agents-server.log" 2>&1 &
    AGENTS_PID=""
    # The examples count as running only when their process listens and none of
    # the sample agents failed to initialize: an executor without its chat model
    # settings does not stop the whole server (the host agent keeps running), but
    # the examples are not usable then.
    # The installer runs with set -e and pipefail: a lookup that finds no
    # process (the server has exited) must not end the installation here
    # without a word, the message below names the cause.
    for attempt in $(seq 1 30); do
        AGENTS_PID="$(examples_pid || true)"
        [ -n "${AGENTS_PID}" ] || break
        examples_listening "${AGENTS_PID}" && break
        sleep 1
    done
    examples_failed="$(grep -c 'Failed to initialize agent' "${ORC_ROOT_DIR}/log/agents-server.log" 2>/dev/null || true)"
    if [ -z "${AGENTS_PID}" ] || ! examples_listening "${AGENTS_PID}"; then
        # the installer runs with set -e: the command may fail once the server is gone
        [ -z "${AGENTS_PID}" ] || stop_examples "${AGENTS_PID}" || true
        AGENTS_PID=""
        echo -e "  ${RED}[WARN] The agents examples server did not start: it stopped again before any of its servers listened.${NC}"
        echo "        Last lines of ${ORC_ROOT_DIR}/log/agents-server.log:"
        { tail -n 5 "${ORC_ROOT_DIR}/log/agents-server.log" 2>/dev/null || true; } | cut -c1-200
    elif [ "${examples_failed}" != "0" ]; then
        stop_examples "${AGENTS_PID}" || true
        AGENTS_PID=""
        echo -e "  ${RED}[WARN] ${examples_failed} sample agent(s) failed to initialize, so the examples are not usable; the server was stopped again.${NC}"
        echo "        From ${ORC_ROOT_DIR}/log/agents-server.log:"
        { grep 'Failed to initialize agent' "${ORC_ROOT_DIR}/log/agents-server.log" 2>/dev/null | head -n 3 || true; } | cut -c1-200
    fi
    echo "  PID: ${AGENTS_PID:-none}"
elif [ "${INSTALL_ORCHESTRATION}" = "true" ] && [ "${START_SAMPLE}" = "false" ]; then
    echo -e "  ${YELLOW}⚠ Sample agents server skipped (use --sample to enable).${NC}"
fi

# Start nginx (the public entry on PUBLIC_BIND:PUBLIC_PORT)
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    require_nginx_port "${PUBLIC_PORT}"
    echo -e "  ${YELLOW}Starting nginx (${PUBLIC_SCHEME}://localhost:${PUBLIC_PORT})...${NC}"
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active nginx >/dev/null 2>&1; then
        echo -e "  ${YELLOW}nginx is already running, reloading configuration...${NC}"
        run_sudo "$NGINX_BIN" -s reload 2>/dev/null || true
    elif command -v systemctl >/dev/null 2>&1; then
        run_sudo systemctl start nginx 2>/dev/null || run_sudo "$NGINX_BIN"
    else
        run_sudo "$NGINX_BIN" 2>/dev/null || true
    fi
    sleep 1
    NGINX_PID="$(pgrep -f 'nginx: master' 2>/dev/null | head -1)" || NGINX_PID=""
    if [ -n "$NGINX_PID" ]; then
        echo -e "  ${GREEN}✓${NC} nginx started (PID: ${NGINX_PID})"
    else
        echo -e "${YELLOW}  ⚠ Could not determine nginx master PID.${NC}"
    fi
    verify_nginx_entry
    if [ "${INSTALL_REGISTRY}" = "true" ]; then
        verify_public_jwks
    fi
fi
echo ""

# =============================================================================
# Step 10: Summary
# =============================================================================
# The advertised entry carries the port unless it is the default of the scheme.
VPS_IP="$(hostname -I 2>/dev/null | awk '{print $1}')" || VPS_IP=""
[ -z "${VPS_IP}" ] && VPS_IP="localhost"
PUBLIC_ENTRY_URL="${PUBLIC_SCHEME}://${VPS_IP}"
case "${PUBLIC_SCHEME}:${PUBLIC_PORT}" in
    https:443|http:80) ;;
    *) PUBLIC_ENTRY_URL="${PUBLIC_ENTRY_URL}:${PUBLIC_PORT}" ;;
esac

echo -e "${BLUE}========================================${NC}"
echo -e "${GREEN}  OpenAN installed and started!${NC}"
echo -e "${BLUE}========================================${NC}"
echo ""
echo "  Configuration source:   ${CONFIG_SOURCE} (flags > config.env > defaults)"
echo "  Configuration file:     ${CONFIG_FILE}"
echo "  Retained data:          reinstall over kept data=${REINSTALL_DETECTED} (true = etc/, data/ and log/ of the existing trees were reused)"
echo "  Database:               ${DATABASE_TYPE} (internal=${DATABASE_INTERNAL})"
echo "  Database location:      ${DB_LOCATION}"
if [ "${DATABASE_INTERNAL}" = "true" ]; then
    echo "  Database data existed:  ${DB_DATA_EXISTED} (selected users/databases ensured; no password rotation)"
    if [ -n "${DB_PID}" ]; then echo "  Database PID:           ${DB_PID} (${DB_PID_FILE})"; fi
else
    echo "  External SQL data:      untouched; no database/user creation attempted"
fi
echo "  DB verification:        business-credential connectivity plus independent post-start schema acceptance"
echo "  Media versions (SHA256-verified offline media; nothing is downloaded):"
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    echo "    registry-center:      $(media_version "$REG_TARBALL" "registry-center") ($(basename "$REG_TARBALL"))"
fi
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    echo "    orchestration-center: $(media_version "$ORC_TARBALL" "orchestration-center") ($(basename "$ORC_TARBALL"))"
    echo "    web entry:            ${FRONTEND_DEPLOYED}"
fi
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    echo "  Startup readiness:      RC /health + JWKS + schema accepted before OC; OC schema accepted after startup"
fi
if [ "${SELINUX_ADJUSTED}" = "true" ]; then
    echo "  SELinux:                httpd_can_network_connect=on (persistent)"
fi
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    echo "  RC runtime env:         ${REG_RUNTIME_ENV} (0600)"
fi
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    echo "  OC runtime env:         ${ORC_RUNTIME_ENV} (0600)"
fi
echo ""
echo "  Authentication and signing:"
if [ "${REGISTRY_STARTED}" = "true" ]; then
    echo "  registry identity:      token (owner.identity.mode=token, startup.strict.identity=true); provider=${REGISTRY_AUTH_MODE}"
    if [ "${REGISTRY_SIGN_ENABLED}" = "true" ]; then
        echo "  AgentCard signing:      enabled; ${SIGNING_SOURCE}; kid=${REGISTRY_SIGN_KID}"
        if [ -n "${REGISTRY_PUBLIC_BASE_URL}" ]; then
            echo "  JWKS (jku in signatures): ${REGISTRY_PUBLIC_BASE_URL%/}/rest/v1/registry-center/keys"
        else
            echo "  JWKS:                   /registry/rest/v1/registry-center/keys through nginx; REGISTRY_PUBLIC_BASE_URL is empty,"
            echo "                          so signatures carry no jku and consumers must pre-provision the trusted key"
        fi
    else
        echo "  AgentCard signing:      disabled (REGISTRY_SIGN_ENABLED=false); the JWKS endpoint answers 503 by design"
    fi
fi
if [ "${OC_STARTED}" = "true" ]; then
    echo "  OC accounts:            external.auth.mode=user. The initial 'admin' is created only on an empty user store"
    echo "                          and must change its password at the first web login; only after that does"
    echo "                          POST /api/orchestrate/api/v1/auth/token issue a Bearer token (403 before)."
fi
tls_summary
echo "  Secrets (masked; full values exist only in the 0600 private files):"
for key in POSTGRES_PASSWORD MYSQL_ROOT_PASSWORD REGISTRY_DB_PASSWORD ORCH_DB_PASSWORD OC_ADMIN_INITIAL_PASSWORD REGISTRY_ACCESS_TOKEN INTEGRATION_TOKEN_HMAC_KEY INTEGRATION_FINGERPRINT_KEY; do
    if [ "${SECRET_VALUES[$key]+present}" = "present" ]; then
        echo "    ${key}=$(mask_secret "${SECRET_VALUES[$key]}")"
    fi
done
echo "    CERT_PASSWORD=$(mask_secret "${CERT_PASSWORD}") (source: ${CERT_PASSWORD_SOURCE}; keys the TLS private keys generated in this run)"

echo ""
echo "  Service manager:"
if [ "${REGISTRY_VIA:-}" = "systemd" ] || [ "${OC_VIA:-}" = "systemd" ]; then
    echo "    systemd units (enabled at boot, Restart=always, managed env via EnvironmentFile=):"
    if [ "${REGISTRY_VIA:-}" = "systemd" ]; then echo "      openan-registry-center.service"; fi
    if [ "${OC_VIA:-}" = "systemd" ]; then echo "      openan-orchestration-center.service"; fi
    echo "    manage: sudo systemctl {status,restart,stop} <unit>    logs: journalctl -u <unit> -f"
else
    echo "    no systemd: services were started with nohup and do not survive a reboot."
    echo "               After a reboot re-run ./install.sh; it reuses config.env, credentials and data."
fi
if [ "${#RESTART_HINTS[@]}" -gt 0 ]; then
    echo ""
    echo "  Configuration changed since the last installer start (never hot-reloaded):"
    for hint in "${RESTART_HINTS[@]}"; do
        echo "    ${hint}"
    done
    echo "    The restart in this run loaded them. Later manual edits of models.yaml, openan-runtime.env"
    echo "    or etc/sign_cert take effect only after the service is restarted."
fi

echo ""
if [ "${REGISTRY_STARTED}" = "true" ]; then
    if [ "${REGISTRY_VIA}" = "systemd" ]; then
        echo "  registry-center:        ${REGISTRY_SCHEME}://127.0.0.1:5000  (systemd: openan-registry-center.service)"
    else
        echo "  registry-center:        ${REGISTRY_SCHEME}://127.0.0.1:5000  (PID: ${REGISTRY_PID})"
    fi
fi
if [ "${OC_STARTED}" = "true" ]; then
    if [ "${OC_VIA}" = "systemd" ]; then
        echo "  orchestration backend:  ${ORCH_SCHEME}://127.0.0.1:5001  (systemd: openan-orchestration-center.service)"
    else
        echo "  orchestration backend:  ${ORCH_SCHEME}://127.0.0.1:5001  (PID: ${OC_BACKEND_PID})"
    fi
fi
if [ -n "${AGENTS_PID}" ]; then
    echo "  agents examples server: running (PID: ${AGENTS_PID}; addresses: the sample agent cards under orchestration-center-*/samples/agentcard)"
fi
if [ -n "${NGINX_PID}" ]; then
    echo "  nginx (public entry):   ${PUBLIC_ENTRY_URL}  (PID: ${NGINX_PID})"
fi

echo ""
echo "  Logs:"
if [ "${REGISTRY_STARTED}" = "true" ]; then
    echo "    registry-center:      ${REG_ROOT_DIR}/log/registry-center.log"
fi
if [ "${OC_STARTED}" = "true" ]; then
    echo "    backend:              ${ORC_ROOT_DIR}/log/backend.log"
    echo "    frontend build:       ${ORC_ROOT_DIR}/log/frontend-build.log"
fi
if [ -n "${AGENTS_PID}" ]; then
    echo "    agents server:        ${ORC_ROOT_DIR}/log/agents-server.log"
fi

echo ""
echo "  To stop:"
STOP_PIDS=""
if [ "${REGISTRY_STARTED}" = "true" ] && [ "${REGISTRY_VIA}" != "systemd" ]; then
    STOP_PIDS="${REGISTRY_PID}"
fi
if [ "${OC_STARTED}" = "true" ] && [ "${OC_VIA}" != "systemd" ]; then
    STOP_PIDS="${STOP_PIDS} ${OC_BACKEND_PID}"
fi
if [ -n "${AGENTS_PID}" ]; then
    STOP_PIDS="${STOP_PIDS} ${AGENTS_PID}"
fi
STOP_PIDS="$(echo ${STOP_PIDS})"
if [ -n "${STOP_PIDS}" ]; then
    echo "    kill ${STOP_PIDS}"
fi
if [ -n "${SYSTEMD_UNITS_STARTED}" ]; then
    echo "    sudo systemctl stop${SYSTEMD_UNITS_STARTED}"
fi
if [ -n "${NGINX_PID}" ]; then
    echo "    nginx: sudo systemctl stop nginx  (or: sudo ${NGINX_BIN} -s stop)"
fi

echo ""
echo -e "  ${YELLOW}Configuration files (edit and restart if needed):${NC}"
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    echo "    ${REG_ROOT_DIR}/etc/conf/server.conf"
    echo "    ${REG_ROOT_DIR}/etc/config/models.yaml + LLM_CHAT_API_KEY in the runtime env (./configure_llm.sh --reg)"
fi
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    echo "    ${ORC_ROOT_DIR}/etc/conf/server.conf"
    echo "    ${ORC_ROOT_DIR}/etc/config/models.yaml + LLM_CHAT_API_KEY in the runtime env (./configure_llm.sh --orc)"
fi

echo ""
echo -e "  ${YELLOW}To uninstall (two levels):${NC}"
echo "    ./uninstall.sh            removes the application, the nginx entry and the webroot; keeps SQL data, PKI,"
echo "                              config, <service>/data and <service>/log, .openan/db data and the system tools"
echo "    ./uninstall.sh --purge    also removes all of that after typing 'purge'; system nginx/Python/Node stay"
echo "    re-running ./install.sh   reuses etc/, data/ and log/ of an existing installation (deploy only, no upgrade)"
echo ""
echo -e "${BLUE}========================================${NC}"
