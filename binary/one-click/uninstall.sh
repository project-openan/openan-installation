#!/bin/bash

# Copyright (c) 2026 Huawei Technologies Co., Ltd.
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
# OpenAN Uninstallation Script — two levels (design section 4, decision 7)
#
#   ./uninstall.sh            default: remove the application, keep the data
#   ./uninstall.sh --purge    also remove the data, after a second confirmation
#
# System-level shared software is never removed at any level: the system
# nginx, Python, Node.js, npm and openssl (ADR-007).
#
# Default level (the equivalent of `docker compose down`, apt remove or
# helm uninstall keeping its PVC):
#   removed   OpenAN processes; systemd units stopped and disabled; nginx
#             stopped; /etc/nginx/conf.d/openan.conf; the /var/www/openan
#             webroot; the local nginx conf copy; and inside each service
#             directory everything except etc/, data/ and log/ (source tree,
#             venv, __pycache__, build leftovers).
#   kept      SQL data; PKI (<svc>/etc/ssl, <svc>/etc/sign_cert, /etc/nginx/ssl,
#             /etc/nginx/pki); configuration (config.env, the credential file,
#             openan-runtime.env, models.yaml, server.conf); <svc>/data and
#             <svc>/log; the database packages; the installer's local
#             toolchains .python3.12/ and .node/; the portal release cache.
#   database  the bundled database that this installation created is stopped
#             through systemd or its PID file, never through the port sweep.
#             A cluster that existed before the installation is not touched.
#   nginx     the distro default site backed up by install.sh is restored.
#
# --purge: besides the first confirmation (which --force skips) a second
# confirmation that nothing skips requires typing "purge". It then also
# removes SQL data, PKI, configuration, data/ and log/, the database packages,
# the local toolchains, the portal cache and the installation record. Every
# purge path is checked against a whitelist first; nothing is removed without
# it. External SQL is never touched at any level.
#
# Usage: ./uninstall.sh [--force] [--purge] [-h, --help]
# =============================================================================
set -uo pipefail

# =============================================================================
# Argument parsing: --force | --purge | --help
# =============================================================================
FORCE=false
PURGE=false

print_usage() {
    cat << 'USAGE_EOF'
Usage: uninstall.sh [OPTIONS]

Uninstall OpenAN (registry-center, orchestration-center), stop all services
and remove the nginx entry. System software (Python, Node.js, npm, nginx,
openssl) is never removed.

Levels:
  (default)    Remove the application; keep SQL data, PKI, configuration,
               <service>/data and <service>/log, the database packages and
               the local toolchains (.python3.12/, .node/).
  --purge      Additionally remove all of that. A second confirmation that
               --force cannot skip requires typing "purge".

Options:
  --force       Skip the first interactive confirmation
  --purge       Second level: also remove data, PKI, configuration, the
                database packages and the local toolchains
  -h, --help    Show this help message and exit

Examples:
  ./uninstall.sh                  # Interactive confirmation, data kept
  ./uninstall.sh --force          # No first confirmation, data kept
  ./uninstall.sh --purge          # Interactive; type "purge" to delete data
  ./uninstall.sh --force --purge  # Only the "purge" confirmation remains
USAGE_EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --force)
            FORCE=true
            shift
            ;;
        --purge)
            PURGE=true
            shift
            ;;
        -h|--help)
            print_usage
            exit 0
            ;;
        *)
            echo "[ERROR] Unknown option: $1"
            print_usage
            exit 1
            ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="${SCRIPT_DIR}"

REGISTRY_DIR="${WORK_DIR}/registry-center"
ORCHESTRATION_DIR="${WORK_DIR}/orchestration-center"
NGINX_CONF_LOCAL="${WORK_DIR}/openan-nginx.conf"

NGINX_CONF_DEST="/etc/nginx/conf.d/openan.conf"
NGINX_SSL_DIR="/etc/nginx/ssl"
NGINX_PKI_DIR="/etc/nginx/pki"
NGINX_WEBROOT="/var/www/openan"
NGINX_DEFAULT_SITE="/etc/nginx/sites-enabled/default"
NGINX_DEFAULT_BACKUP="/etc/nginx/sites-available/default.openan-bak"
MYSQL_PID_FILE="/var/run/mysqld/openan.pid"
STATE_FILE="${WORK_DIR}/.openan-install-state"
PORTAL_CACHE_DIR="${WORK_DIR}/vendor/portal"
LOCAL_TOOLCHAINS=("${WORK_DIR}/.python3.12" "${WORK_DIR}/.node")
SYSTEMD_UNIT_DIR="/etc/systemd/system"

# =============================================================================
# Helper: run command with sudo if not root, or directly if root
# =============================================================================
run_sudo() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

# =============================================================================
# Helper: state_get <key> — one value of the installation record written by
# install.sh (literal KEY=VALUE, never sourced). Empty without a record, which
# is the case for installations made before the record existed.
# =============================================================================
state_get() {
    local key="$1" line
    [ -f "${STATE_FILE}" ] || return 0
    while IFS= read -r line || [ -n "${line}" ]; do
        case "${line}" in
            "${key}="*) printf '%s' "${line#*=}"; return 0 ;;
        esac
    done < "${STATE_FILE}"
    return 0
}

# =============================================================================
# Helper: find PIDs listening on a given TCP port.
# Priority: ss -tlnp (listeners only) → lsof -sTCP:LISTEN → fuser (last resort).
# Using ss/lsof with LISTEN filter avoids false positives from client connections
# that fuser reports (see ADR-008).
# Echoes space-separated PIDs on success, empty string if no process found.
# =============================================================================
find_pids_on_port() {
    local port="$1"
    local pids=""
    # 1. Prefer ss -tlnp (only returns listeners, not clients)
    if command -v ss >/dev/null 2>&1; then
        pids="$(ss -tlnp 2>/dev/null | grep ":${port}\b" | grep -oE 'pid=[0-9]+' | cut -d= -f2 | tr '\n' ' ')" || true
    fi
    # 2. Fall back to lsof with LISTEN filter (only listeners)
    if [ -z "${pids}" ] && command -v lsof >/dev/null 2>&1; then
        pids="$(lsof -t -i:"${port}" -sTCP:LISTEN 2>/dev/null)" || true
    fi
    # 3. Last resort: fuser (returns listeners AND clients — may produce false positives)
    if [ -z "${pids}" ] && command -v fuser >/dev/null 2>&1; then
        pids="$(fuser "${port}/tcp" 2>/dev/null)" || true
    fi
    echo "${pids}" | tr '\n' ' ' | sed 's/  */ /g' | sed 's/^ *//;s/ *$//'
}

# =============================================================================
# Helper: get full command line for a PID.
# Echoes the command line string, empty if PID invalid.
# =============================================================================
get_cmdline() {
    local pid="$1"
    if [ -n "${pid}" ] && [ -d "/proc/${pid}" ]; then
        cat "/proc/${pid}/cmdline" 2>/dev/null | tr '\0' ' ' || true
    elif command -v ps >/dev/null 2>&1; then
        ps -p "${pid}" -o args= 2>/dev/null || true
    fi
}

# =============================================================================
# Helper: kill a PID gracefully (SIGTERM first, then SIGKILL after 3s).
# =============================================================================
kill_pid() {
    local pid="$1"
    local label="$2"
    if [ -z "${pid}" ]; then
        return 0
    fi
    if ! kill -0 "${pid}" 2>/dev/null; then
        return 0
    fi
    echo "  [KILL] ${label} (PID: ${pid}) — sending SIGTERM..."
    kill "${pid}" 2>/dev/null || true
    local i
    for i in $(seq 1 3); do
        sleep 1
        if ! kill -0 "${pid}" 2>/dev/null; then
            echo "  [OK]   PID ${pid} terminated."
            return 0
        fi
    done
    echo "  [WARN] PID ${pid} did not respond to SIGTERM, sending SIGKILL..."
    kill -9 "${pid}" 2>/dev/null || true
    sleep 1
    if kill -0 "${pid}" 2>/dev/null; then
        echo "  [ERROR] Failed to kill PID ${pid}."
    else
        echo "  [OK]   PID ${pid} killed."
    fi
}

# =============================================================================
# Global OpenAN process patterns.
# If a process's cmdline matches ANY of these patterns (via grep -E),
# it is considered an OpenAN process and will be killed regardless of
# which port it is found on. This prevents cross-port process escape
# where a multi-port process (e.g. samples.start_agents_server) is
# skipped on all ports because no single per-port pattern matches.
# See ADR-008 for details.
# Database processes are deliberately not in this set.
# =============================================================================
OPENAN_PATTERNS="agent_registry|orchestrate|samples"

# =============================================================================
# Port-to-label mapping for scan display and kill logging.
# Format: "port:label"
# =============================================================================
#   port   label
#   5000   registry-center
#   5001   orchestration backend
#   8080   agents examples server (management port)
#   8899   sample agent — RAN Energy Saving Agent
#   8900   sample agent — Energy Saving Intent Agent
#   8901   sample agent — Live Streaming Agent
#   8902   sample agent — Assurance Agent
#   8903   sample agent — RAN Agent
#   8904   sample agent — Transport Workbench Agent
#   8905   sample agent — SPN Fault Handling Agent City1 OMC
#   8906   sample agent — SPN Fault Handling Agent City2 OMC
#   8907   sample agent — Uncertainty Simulation Agent
#   26335  sample agent — SPN Domain Agent
#   26336  sample agent — Workbench Platform Agent
#
# samples.start_agents_server is a single process listening on 12 ports
# (8080 + 11 agent ports). Killing it on any one port terminates all.
# See ADR-009 for the full sample agent port architecture.
OPENAN_PORTS=(
    "5000:registry-center"
    "5001:orchestration backend"
    "8080:agents examples server (management port)"
    "8899:sample agent — RAN Energy Saving Agent"
    "8900:sample agent — Energy Saving Intent Agent"
    "8901:sample agent — Live Streaming Agent"
    "8902:sample agent — Assurance Agent"
    "8903:sample agent — RAN Agent"
    "8904:sample agent — Transport Workbench Agent"
    "8905:sample agent — SPN Fault Handling Agent City1 OMC"
    "8906:sample agent — SPN Fault Handling Agent City2 OMC"
    "8907:sample agent — Uncertainty Simulation Agent"
    "26335:sample agent — SPN Domain Agent"
    "26336:sample agent — Workbench Platform Agent"
)

# Installer-rendered systemd units restart their service after a plain kill
# (Restart=always), so they are disabled and stopped before the port sweep.
OPENAN_UNITS=(openan-registry-center.service openan-orchestration-center.service)

# =============================================================================
# --purge whitelist (design section 4.2, review fix 51). Every path the purge
# level removes must pass purge_path_allowed after purge_path_valid; there is
# no rm -rf outside this list. Allowed: the installation directory; the
# PostgreSQL and MySQL data roots, with both PostgreSQL layouts (apt:
# /var/lib/postgresql, dnf: /var/lib/pgsql); the nginx certificate directory;
# the nginx proxy bundles; the webroot; and the exact nginx, MySQL PID and
# systemd files this installer writes.
# =============================================================================
# purge_canonical_path <absolute path> — the same path without "." components.
# install.sh records its default credential file as "<install dir>/./integration_credentials.conf";
# purge_path_valid refuses "." components, so without this step --purge left the
# credential file behind. ".." components are kept and still refused there.
purge_canonical_path() {
    local path="$1" part out="" _canonical_parts=()
    case "${path}" in /*) ;; *) printf '%s\n' "${path}"; return 0 ;; esac
    IFS=/ read -r -a _canonical_parts <<< "${path#/}"
    for part in "${_canonical_parts[@]}"; do
        [ "${part}" = "." ] && continue
        out="${out}/${part}"
    done
    printf '%s\n' "${out}"
}

purge_path_valid() {
    local path="$1" part
    local -a parts=()
    case "${path}" in
        /*) ;;
        *) return 1 ;;
    esac
    # A trailing slash must not turn a directory prefix into "its contents":
    # "/etc/nginx/ssl/" would otherwise match "/etc/nginx/ssl/*".
    case "${path}" in
        */) return 1 ;;
    esac
    [ "${#path}" -gt 1 ] || return 1
    IFS=/ read -r -a parts <<< "${path#/}"
    for part in "${parts[@]}"; do
        [ -n "${part}" ] && [ "${part}" != "." ] && [ "${part}" != ".." ] || return 1
    done
    return 0
}

purge_path_allowed() {
    local path="$1"
    case "${path}" in
        "${WORK_DIR}"/*) return 0 ;;
        /var/lib/postgresql|/var/lib/postgresql/*|/var/lib/pgsql|/var/lib/pgsql/*|/var/lib/mysql|/var/lib/mysql/*) return 0 ;;
        /etc/nginx/ssl/*) return 0 ;;
        /var/www/openan) return 0 ;;
        /etc/nginx/pki/registry|/etc/nginx/pki/registry/*|/etc/nginx/pki/orch|/etc/nginx/pki/orch/*) return 0 ;;
        /etc/nginx/conf.d/openan.conf|/var/run/mysqld/openan.pid) return 0 ;;
        # Package repository configurations install.sh adds for the bundled database
        # (only the ones the installation record names as created by the installation).
        /etc/apt/sources.list.d/mysql.list|/usr/share/keyrings/mysql.gpg) return 0 ;;
        /etc/apt/sources.list.d/pgdg.list|/usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg) return 0 ;;
        # Directories of the database packages, once the packages are gone
        /etc/postgresql|/var/lib/postgresql|/var/log/postgresql|/etc/mysql|/var/log/mysql) return 0 ;;
        /etc/systemd/system/openan-registry-center.service|/etc/systemd/system/openan-orchestration-center.service) return 0 ;;
    esac
    return 1
}

# db_data_path_allowed <path> — a database data directory is purged only when
# it is one of the layouts the installer itself initializes.
db_data_path_allowed() {
    case "$1" in
        /var/lib/mysql|/var/lib/postgresql/[0-9]*/[^/]*|/var/lib/pgsql/[0-9]*/data) return 0 ;;
    esac
    return 1
}

# =============================================================================
# Helpers of the purge level
# =============================================================================

# remove_path <path> — rm -rf of a path that purge_remove_path has validated:
# directly when the owning directory belongs to the caller (the installation
# directory needs no root), through sudo for root-owned system locations.
remove_path() {
    local path="$1"
    if [ "$(id -u)" -eq 0 ] || [ -O "$(dirname -- "${path}")" ]; then
        rm -rf -- "${path}"
    else
        run_sudo rm -rf -- "${path}"
    fi
}

# purge_remove_path <path> <label> — the recursive deletion of the purge
# level. An absent path is skipped; every other path must pass the whitelist
# again here, at deletion time (design section 4.2: "删除前逐路径白名单前缀校验").
purge_remove_path() {
    local path="$1" label="$2"
    if [ ! -e "${path}" ] && [ ! -L "${path}" ]; then
        return 0
    fi
    if ! purge_path_valid "${path}" || ! purge_path_allowed "${path}"; then
        echo "  [REFUSED] ${path} is outside the purge whitelist; it is not removed." >&2
        return 0
    fi
    if [ -n "${label}" ]; then
        echo "  [DEL]  ${path} (${label})"
    else
        echo "  [DEL]  ${path}"
    fi
    if remove_path "${path}"; then
        echo "  [OK]    Removed."
    else
        echo "  [WARN]  Failed to remove ${path}. Delete it manually."
    fi
}

# database_packages <postgresql|mysql> — the packages install.sh installs for
# the bundled database (install_postgresql15 / install_mysql84), limited to
# those actually present on this host. Each is removed on its own by
# remove_database_packages: one failure is a warning, not an abort.
# On Debian the versioned PostgreSQL packages pull in postgresql-common and
# postgresql-client-common as dependencies; they belong to the list when no
# other PostgreSQL version is installed that would still need them.
database_packages() {
    local flavor="$1" pkg other
    local -a candidates=() present=()
    if [ "${flavor}" = "postgresql" ]; then
        candidates=(postgresql-15 postgresql-client-15 postgresql15-server postgresql15 postgresql-server postgresql)
    else
        # mysql-server and mysql-client are metapackages; the server, the client
        # and their plugins come in the *-core packages that depend on them.
        candidates=(mysql-server mysql-community-server mysql-client mysql-community-client mysql-community-server-core mysql-community-client-core mysql-community-client-plugins mysql-common)
    fi
    for pkg in "${candidates[@]}"; do
        if command -v dpkg >/dev/null 2>&1 && dpkg -s "${pkg}" 2>/dev/null | grep -q 'Status: install ok installed'; then
            present+=("${pkg}")
        elif command -v rpm >/dev/null 2>&1 && rpm -q "${pkg}" >/dev/null 2>&1; then
            present+=("${pkg}")
        fi
    done
    if [ "${flavor}" = "postgresql" ] && command -v dpkg >/dev/null 2>&1 && [ "${#present[@]}" -gt 0 ]; then
        other="$(dpkg-query -W -f='${Package} ${db:Status-Abbrev}\n' 'postgresql-[0-9]*' 'postgresql-client-[0-9]*' 2>/dev/null | awk '$2 == "ii" && $1 != "postgresql-15" && $1 != "postgresql-client-15" {print $1}' | tr '\n' ' ')"
        if [ -z "${other}" ]; then
            for pkg in postgresql-common postgresql-client-common; do
                if dpkg -s "${pkg}" 2>/dev/null | grep -q 'Status: install ok installed'; then present+=("${pkg}"); fi
            done
        fi
    fi
    printf '%s' "${present[*]}"
}

remove_database_packages() {
    local pkg pkg_mgr
    local -a packages=()
    if [ -z "${PURGE_PACKAGES}" ]; then
        echo "  [SKIP] No database package of this installation is present."
        return 0
    fi
    read -r -a packages <<< "${PURGE_PACKAGES}"
    if command -v apt-get >/dev/null 2>&1; then
        local planned removal
        planned="$(printf '%s\n' "${packages[@]}")"
        for pkg in "${packages[@]}"; do
            # purge, not remove: the package's configuration files go as well
            # instead of staying behind in the "removed, config remaining" state.
            # A package is only purged when that would remove nothing else:
            # another package on this host may still depend on it.
            removal="$(run_sudo apt-get -s purge "${pkg}" 2>/dev/null | sed -n '/will be REMOVED:/,/^[0-9]* upgraded/p' | grep -E '^[[:space:]]+[a-z0-9]' | sed -E 's/^[[:space:]]+//; s/[\[*].*//' | sort -u)"
            extra=""
            [ -n "${removal}" ] && extra="$(printf '%s\n' "${removal}" | comm -23 - <(printf '%s\n' "${planned}" | sort -u))"
            if [ -n "${extra}" ]; then
                echo "  [WARN] Kept package ${pkg}: removing it would also remove $(printf '%s' "${extra}" | tr '\n' ' ')."
                continue
            fi
            if run_sudo env DEBIAN_FRONTEND=noninteractive apt-get purge -y "${pkg}"; then
                echo "  [OK]   Removed package ${pkg}."
            else
                echo "  [WARN] Could not remove package ${pkg}; remove it manually. The other removals continue."
            fi
        done
    elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        pkg_mgr="$(command -v dnf 2>/dev/null || command -v yum 2>/dev/null)"
        for pkg in "${packages[@]}"; do
            if run_sudo "${pkg_mgr}" remove -y "${pkg}"; then
                echo "  [OK]   Removed package ${pkg}."
            else
                echo "  [WARN] Could not remove package ${pkg}; remove it manually. The other removals continue."
            fi
        done
    else
        echo "  [WARN] No supported package manager; remove manually: ${PURGE_PACKAGES}"
    fi
}

# database_pid — the PID of the bundled database from the recorded PID file;
# empty without a record or file.
database_pid() {
    local pid=""
    case "${DB_MANAGED_BY}" in
        pg_ctl:*)
            pid="$(run_sudo head -n 1 "${DB_MANAGED_BY#pg_ctl:}/postmaster.pid" 2>/dev/null || true)"
            ;;
        mysqld_safe:*)
            pid="$(run_sudo head -n 1 "${DB_MANAGED_BY#mysqld_safe:}" 2>/dev/null || true)"
            ;;
    esac
    printf '%s' "${pid}"
}

# pid_is_database <pid> — the PID really is the expected database server
# (postgres or mysqld on its command line), so a stale PID file can never make
# this script signal another process.
pid_is_database() {
    local pid="$1" cmdline
    [[ "${pid}" =~ ^[0-9]+$ ]] || return 1
    [ -d "/proc/${pid}" ] || return 1
    cmdline="$(get_cmdline "${pid}")"
    if [ "${DB_TYPE}" = "postgresql" ]; then
        printf '%s' "${cmdline}" | grep -q 'postgres'
    else
        printf '%s' "${cmdline}" | grep -q 'mysqld'
    fi
}

# database_still_running — true while the bundled database process is alive.
database_still_running() {
    local unit pid
    case "${DB_MANAGED_BY}" in
        systemd:*)
            unit="${DB_MANAGED_BY#systemd:}"
            command -v systemctl >/dev/null 2>&1 && run_sudo systemctl is-active --quiet "${unit}" 2>/dev/null
            ;;
        *)
            pid="$(database_pid)"
            [ -n "${pid}" ] && pid_is_database "${pid}"
            ;;
    esac
}

# stop_owned_database — systemd or PID, never the port sweep (ADR-008). The
# database gets SIGTERM and time to shut down cleanly; it is never SIGKILLed.
stop_owned_database() {
    local unit pid _attempt
    case "${DB_MANAGED_BY}" in
        systemd:*)
            unit="${DB_MANAGED_BY#systemd:}"
            if ! command -v systemctl >/dev/null 2>&1; then
                echo "  [WARN] systemctl is not available; stop ${unit} manually."
            elif run_sudo systemctl stop "${unit}" 2>/dev/null; then
                echo "  [OK]   Stopped ${unit}."
            else
                echo "  [WARN] Could not stop ${unit}; stop it manually: sudo systemctl stop ${unit}"
            fi
            ;;
        pg_ctl:*|mysqld_safe:*)
            pid="$(database_pid)"
            if [ -z "${pid}" ] || ! pid_is_database "${pid}"; then
                echo "  [SKIP] The bundled ${DB_TYPE} database is not running."
                return 0
            fi
            echo "  [STOP] ${DB_TYPE} (PID ${pid}) — sending SIGTERM..."
            run_sudo kill "${pid}" 2>/dev/null || echo "  [WARN] Could not signal PID ${pid}."
            for _attempt in $(seq 1 60); do
                if [ ! -d "/proc/${pid}" ]; then
                    echo "  [OK]   PID ${pid} terminated."
                    return 0
                fi
                sleep 1
            done
            echo "  [WARN] PID ${pid} did not stop within 60 seconds; it is not killed."
            echo "         The data directory must not be removed while the database runs."
            ;;
        *)
            echo "  [SKIP] No recorded way to stop the bundled database; stop it manually if it runs."
            ;;
    esac
}

# =============================================================================
# Database of this installation, from the installation record. The record is
# written by install.sh; without one (older installations) the database is
# left exactly as it is, as before this two-level uninstall existed.
# =============================================================================
DB_TYPE="$(state_get DATABASE_TYPE)"
DB_INTERNAL="$(state_get DATABASE_INTERNAL)"
DB_DATA_DIR="$(state_get DB_DATA_DIR)"
DB_PREEXISTING="$(state_get DB_DATA_PREEXISTED)"
DB_MANAGED_BY="$(state_get DB_MANAGED_BY)"
CONFIG_FILE_RECORDED="$(state_get CONFIG_FILE)"
CREDENTIAL_FILE_RECORDED="$(purge_canonical_path "$(state_get REGISTRY_CREDENTIAL_FILE)")"
# Without a record (an installation made before it existed) the default
# locations beside install.sh apply; files given through --config elsewhere are
# unknown to this script and stay.
[ -n "${CONFIG_FILE_RECORDED}" ] || CONFIG_FILE_RECORDED="${WORK_DIR}/config.env"
[ -n "${CREDENTIAL_FILE_RECORDED}" ] || CREDENTIAL_FILE_RECORDED="${WORK_DIR}/integration_credentials.conf"
CONFIG_FILE_RECORDED="$(purge_canonical_path "${CONFIG_FILE_RECORDED}")"
# This installation owns the bundled database only if it created the cluster.
# A cluster that existed before the first installation may serve other
# applications: it is neither stopped nor purged.
DB_OWNED=false
if [ "${DB_INTERNAL}" = "true" ] && [ "${DB_PREEXISTING}" = "false" ] \
    && [ -n "${DB_DATA_DIR}" ] && purge_path_valid "${DB_DATA_DIR}" && db_data_path_allowed "${DB_DATA_DIR}"; then
    DB_OWNED=true
fi
PURGE_PACKAGES=""
if [ "${PURGE}" = "true" ] && [ "${DB_OWNED}" = "true" ]; then
    PURGE_PACKAGES="$(database_packages "${DB_TYPE}")"
fi

# =============================================================================
# Pre-uninstall scan: detect what will be removed (for confirmation display)
# =============================================================================
SCAN_PROCESSES=""
for entry in "${OPENAN_PORTS[@]}"; do
    port="${entry%%:*}"
    label="${entry#*:}"
    pids="$(find_pids_on_port "${port}")"
    if [ -n "${pids}" ]; then
        for pid in ${pids}; do
            cmdline="$(get_cmdline "${pid}")"
            if echo "${cmdline}" | grep -qE "${OPENAN_PATTERNS}"; then
                SCAN_PROCESSES="${SCAN_PROCESSES}  kill PID ${pid} (port ${port}, ${label})\n"
            fi
        done
    fi
done

SCAN_UNITS=""
for unit in "${OPENAN_UNITS[@]}"; do
    if [ -f "${SYSTEMD_UNIT_DIR}/${unit}" ]; then
        SCAN_UNITS="${SCAN_UNITS}  disable and stop ${unit}\n"
    fi
done

SCAN_DB=""
if [ "${DB_OWNED}" = "true" ]; then
    SCAN_DB="  stop the bundled ${DB_TYPE} database that this installation created\n"
fi

# Check nginx
SCAN_NGINX=""
if pgrep -x nginx >/dev/null 2>&1; then
    SCAN_NGINX="  reload nginx (it keeps serving the other sites of this host)\n"
fi
if [ -f "${NGINX_CONF_DEST}" ]; then
    SCAN_NGINX="${SCAN_NGINX}  delete ${NGINX_CONF_DEST}\n"
fi
if [ -d "${NGINX_WEBROOT}" ]; then
    SCAN_NGINX="${SCAN_NGINX}  delete ${NGINX_WEBROOT}/ (static web entry)\n"
fi
if [ -e "${NGINX_DEFAULT_BACKUP}" ]; then
    SCAN_NGINX="${SCAN_NGINX}  restore the nginx default site from ${NGINX_DEFAULT_BACKUP}\n"
fi
if [ -f "${NGINX_CONF_LOCAL}" ]; then
    SCAN_NGINX="${SCAN_NGINX}  delete ${NGINX_CONF_LOCAL}\n"
fi
if [ -f "${NGINX_SSL_DIR}/cert.pem" ] || [ -f "${NGINX_SSL_DIR}/key.pem" ] || [ -d "${NGINX_PKI_DIR}/registry" ] || [ -d "${NGINX_PKI_DIR}/orch" ]; then
    if [ "${PURGE}" = "true" ]; then
        SCAN_NGINX="${SCAN_NGINX}  delete ${NGINX_SSL_DIR}/ certificates and ${NGINX_PKI_DIR}/{registry,orch} (PKI, --purge)\n"
    else
        SCAN_NGINX="${SCAN_NGINX}  keep ${NGINX_SSL_DIR}/ certificates and ${NGINX_PKI_DIR}/{registry,orch} (PKI; --purge removes them)\n"
    fi
fi

# Check project directories
SCAN_DIRS=""
if [ -d "${REGISTRY_DIR}" ]; then
    if [ "${PURGE}" = "true" ]; then
        SCAN_DIRS="${SCAN_DIRS}  delete ${REGISTRY_DIR}/\n"
    else
        SCAN_DIRS="${SCAN_DIRS}  ${REGISTRY_DIR}/: delete everything except etc/, data/ and log/\n"
    fi
fi
if [ -d "${ORCHESTRATION_DIR}" ]; then
    if [ "${PURGE}" = "true" ]; then
        SCAN_DIRS="${SCAN_DIRS}  delete ${ORCHESTRATION_DIR}/\n"
    else
        SCAN_DIRS="${SCAN_DIRS}  ${ORCHESTRATION_DIR}/: delete everything except etc/, data/ and log/\n"
    fi
fi

# =============================================================================
# --purge target list (design section 4.2): every path the second level
# removes, built and whitelist-checked before anything is deleted, so the
# confirmation shows exactly what will happen. Paths outside the whitelist
# are reported and never removed.
# =============================================================================
PURGE_PATHS=()
PURGE_LABELS=()
# Paths of the last step (local toolchains, portal cache, configuration).
PURGE_FINAL_PATHS=()
PURGE_FINAL_LABELS=()
# database_repository_files — "path|label" of the package repository
# configurations that install.sh created for the bundled database of this
# installation. The installation record names them; a repository configuration
# that existed before the installation is not recorded and is never removed.
database_repository_files() {
    local repo
    for repo in $(state_get DB_REPOSITORIES_CREATED); do
        case "${repo}" in
            pgdg)
                printf '%s|%s\n' /etc/apt/sources.list.d/pgdg.list "PostgreSQL repository source of this installation" \
                    /usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg "PostgreSQL repository key of this installation" ;;
            mysql)
                printf '%s|%s\n' /etc/apt/sources.list.d/mysql.list "MySQL repository source of this installation" \
                    /usr/share/keyrings/mysql.gpg "MySQL repository key of this installation" ;;
        esac
    done
}
purge_add_path() {
    local path="$1" label="$2"
    if [ ! -e "${path}" ] && [ ! -L "${path}" ]; then return 1; fi
    if ! purge_path_valid "${path}" || ! purge_path_allowed "${path}"; then
        echo "[REFUSED] ${path} (${label}) is outside the purge whitelist; it is not removed." >&2
        return 1
    fi
    PURGE_PATHS+=("${path}")
    PURGE_LABELS+=("${label}")
}
purge_add_final_path() {
    if purge_add_path "$1" "$2"; then
        PURGE_FINAL_PATHS+=("$1")
        PURGE_FINAL_LABELS+=("$2")
    fi
}

if [ "${PURGE}" = "true" ]; then
    purge_add_path "${REGISTRY_DIR}" "registry-center: data, PKI, configuration, logs"
    purge_add_path "${ORCHESTRATION_DIR}" "orchestration-center: data, PKI, configuration, logs"
    purge_add_path "${NGINX_SSL_DIR}/cert.pem" "public entry certificate"
    purge_add_path "${NGINX_SSL_DIR}/key.pem" "public entry private key"
    purge_add_path "${NGINX_SSL_DIR}/cert_pwd" "public entry key password"
    purge_add_path "${NGINX_PKI_DIR}/registry" "nginx -> registry-center proxy bundle"
    purge_add_path "${NGINX_PKI_DIR}/orch" "nginx -> orchestration-center proxy bundle"
    for unit in "${OPENAN_UNITS[@]}"; do
        purge_add_path "${SYSTEMD_UNIT_DIR}/${unit}" "systemd unit"
    done
    if [ "${DB_OWNED}" = "true" ]; then
        purge_add_path "${DB_DATA_DIR}" "SQL data of the bundled ${DB_TYPE} database"
        purge_add_path "${MYSQL_PID_FILE}" "MySQL PID file of this installation"
        while IFS='|' read -r path label; do
            [ -n "${path}" ] && purge_add_path "${path}" "${label}"
        done < <(database_repository_files)
    fi
    for path in "${LOCAL_TOOLCHAINS[@]}"; do
        purge_add_final_path "${path}" "local toolchain"
    done
    purge_add_final_path "${PORTAL_CACHE_DIR}" "portal release cache"
    purge_add_final_path "${CONFIG_FILE_RECORDED}" "config.env (secrets)"
    purge_add_final_path "${CREDENTIAL_FILE_RECORDED}" "integration credentials (token digests)"
    purge_add_final_path "${STATE_FILE}" "installation record"
fi

# =============================================================================
# Interactive confirmation (skip with --force)
# =============================================================================
if [ "${FORCE}" = "false" ]; then
    echo "=========================================="
    echo " OpenAN Uninstallation Plan"
    echo "=========================================="
    echo ""
    if [ -n "${SCAN_PROCESSES}" ]; then
        echo "Processes to kill:"
        printf "%b" "${SCAN_PROCESSES}"
    else
        echo "Processes to kill: (none detected)"
    fi
    echo ""
    if [ -n "${SCAN_UNITS}" ]; then
        echo "Systemd units to disable/stop:"
        printf "%b" "${SCAN_UNITS}"
    fi
    if [ -n "${SCAN_DB}" ]; then
        echo "Database:"
        printf "%b" "${SCAN_DB}"
    fi
    if [ -n "${SCAN_NGINX}" ]; then
        echo "Nginx to clean:"
        printf "%b" "${SCAN_NGINX}"
    else
        echo "Nginx to clean: (none detected)"
    fi
    echo ""
    if [ -n "${SCAN_DIRS}" ]; then
        echo "Project directories:"
        printf "%b" "${SCAN_DIRS}"
    else
        echo "Project directories: (none detected)"
    fi
    echo ""
    if [ "${PURGE}" = "true" ]; then
        echo "Level: --purge — data, PKI, configuration, database packages and"
        echo "       the local toolchains are removed as well (see the list below)."
    else
        echo "Level: default — PRESERVED: SQL data, PKI, configuration, <service>/data and"
        echo "       <service>/log, the database packages, .python3.12/ and .node/."
        echo "       Use --purge to remove them as well."
    fi
    echo "Environment tools (Python, Node.js, npm, nginx, openssl) will be PRESERVED."
    echo ""
    read -r -p "Proceed with uninstallation? [y/N]: " CONFIRM < /dev/tty || CONFIRM=""
    case "${CONFIRM}" in
        [yY]|[yY][eE][sS])
            echo ""
            ;;
        *)
            echo "[CANCEL] Uninstallation aborted."
            # Without --force the first confirmation cannot be answered
            # without a terminal. A requested --purge that did not run is not
            # a successful uninstall, whichever confirmation stopped it: an
            # unattended caller must be able to tell.
            [ "${PURGE}" = "true" ] && exit 1
            exit 0
            ;;
    esac
fi

# =============================================================================
# Second confirmation of --purge. --force only skips the first one; this one
# is never skipped, so an unattended run cannot purge (design section 4.2).
# It happens before anything is removed: a wrong answer leaves the system as
# it is.
# =============================================================================
if [ "${PURGE}" = "true" ] && [ "${#PURGE_PATHS[@]}" -gt 0 ]; then
    echo "=========================================="
    echo " PURGE — the following will be deleted permanently"
    echo "=========================================="
    index=0
    while [ "${index}" -lt "${#PURGE_PATHS[@]}" ]; do
        echo "  ${PURGE_PATHS[$index]}  (${PURGE_LABELS[$index]})"
        index=$((index + 1))
    done
    if [ -n "${PURGE_PACKAGES}" ]; then
        echo "Database packages to remove: ${PURGE_PACKAGES}"
    fi
    echo ""
    echo "WARNING: SQL data, PKI, configuration, data/ and log/ cannot be recovered"
    echo "         afterwards. Back them up first. External SQL is never touched."
    echo ""
    read -r -p 'Type "purge" to continue (anything else aborts; nothing has been removed yet): ' PURGE_CONFIRM < /dev/tty || PURGE_CONFIRM=""
    if [ "${PURGE_CONFIRM}" != "purge" ]; then
        echo "[CANCEL] Purge was not confirmed. Uninstallation aborted; nothing has been removed."
        # A requested --purge that did not run is not a successful uninstall:
        # an unattended caller must be able to tell.
        exit 1
    fi
    echo ""
elif [ "${PURGE}" = "true" ]; then
    echo "[INFO] --purge: nothing of the second level is present on this host."
fi

# =============================================================================
# Step 1: Kill OpenAN processes by port with smart identification
# =============================================================================
echo "=========================================="
echo " Step 1: Stopping OpenAN processes"
echo "=========================================="

for unit in "${OPENAN_UNITS[@]}"; do
    if [ -f "${SYSTEMD_UNIT_DIR}/${unit}" ]; then
        echo "  [UNIT] Disabling and stopping ${unit}..."
        run_sudo systemctl disable --now "${unit}" 2>/dev/null \
            || echo "  [WARN] Could not disable ${unit}; do it manually: sudo systemctl disable --now ${unit}"
    fi
done

for entry in "${OPENAN_PORTS[@]}"; do
    port="${entry%%:*}"
    label="${entry#*:}"

    pids="$(find_pids_on_port "${port}")"
    if [ -z "${pids}" ]; then
        echo "  [SKIP] Port ${port} (${label}) — no process listening."
        continue
    fi

    for pid in ${pids}; do
        cmdline="$(get_cmdline "${pid}")"
        if echo "${cmdline}" | grep -qE "${OPENAN_PATTERNS}"; then
            kill_pid "${pid}" "${label} (port ${port})"
        else
            echo "  [WARN] Port ${port} (PID: ${pid}) — cmdline does not match any OpenAN pattern."
            echo "         cmdline: $(printf '%.120s' "${cmdline}")"
            echo "         Skipping to avoid killing non-OpenAN process."
        fi
    done
done

# The unit files are installation products: the default level keeps them
# disabled, --purge removes them (design section 0.2).
if [ "${PURGE}" = "true" ]; then
    for unit in "${OPENAN_UNITS[@]}"; do
        purge_remove_path "${SYSTEMD_UNIT_DIR}/${unit}" "systemd unit"
    done
    run_sudo systemctl daemon-reload 2>/dev/null || true
fi

echo ""

# =============================================================================
# Step 1.5: Stop the bundled database (systemd or PID, never the port sweep)
# =============================================================================
echo "=========================================="
echo " Step 1.5: Stopping the bundled database"
echo "=========================================="

if [ "${DB_OWNED}" = "true" ]; then
    stop_owned_database
elif [ -n "${DB_TYPE}" ] && [ "${DB_INTERNAL}" = "true" ]; then
    echo "  [KEEP] The ${DB_TYPE} cluster at ${DB_DATA_DIR:-an external location} existed before this"
    echo "         installation: it is not stopped, and its data and packages are kept."
elif [ -n "${DB_TYPE}" ]; then
    echo "  [SKIP] External ${DB_TYPE}: never touched by this script."
else
    echo "  [SKIP] No installation record of a bundled database (older installation, or none);"
    echo "         the database is left as it is."
fi

echo ""

# =============================================================================
# Step 2: nginx keeps running
# =============================================================================
echo "=========================================="
echo " Step 2: Checking nginx"
echo "=========================================="

# nginx is shared with the other sites of the host and is not stopped: the
# OpenAN entry is removed in Step 3 and a running nginx is reloaded there, so
# the other sites keep being served. nginx is left as it is when it was not
# running before the uninstall.
NGINX_WAS_ACTIVE=false
if pgrep -x nginx >/dev/null 2>&1; then
    NGINX_WAS_ACTIVE=true
    echo "  [OK] nginx is running; it is reloaded once the OpenAN entry is removed."
else
    echo "  [SKIP] nginx is not running; it is left as it is."
fi
NGINX_BIN=""
if command -v nginx >/dev/null 2>&1; then
    NGINX_BIN="nginx"
elif [ -x /usr/sbin/nginx ]; then
    NGINX_BIN="/usr/sbin/nginx"
elif [ -x /sbin/nginx ]; then
    NGINX_BIN="/sbin/nginx"
fi

echo ""

# =============================================================================
# Step 3: Remove nginx configuration files
# =============================================================================
echo "=========================================="
echo " Step 3: Removing nginx configuration"
echo "=========================================="

# Remove deployed nginx config
if [ -f "${NGINX_CONF_DEST}" ]; then
    echo "  [DEL] ${NGINX_CONF_DEST}"
    run_sudo rm -f "${NGINX_CONF_DEST}" 2>/dev/null && echo "  [OK] Removed." || \
        echo "  [WARN] Failed to remove. Please delete manually: sudo rm -f ${NGINX_CONF_DEST}"
else
    echo "  [SKIP] ${NGINX_CONF_DEST} — not found."
fi

# Remove static assets directory (frontend dist deployed by ADR-014)
if [ -d "${NGINX_WEBROOT}" ]; then
    echo "  [DEL] ${NGINX_WEBROOT}"
    run_sudo rm -rf "${NGINX_WEBROOT}" 2>/dev/null && echo "  [OK] Static assets removed." || \
        echo "  [WARN] Failed to remove. Please delete manually: sudo rm -rf ${NGINX_WEBROOT}"
else
    echo "  [SKIP] ${NGINX_WEBROOT} — not found."
fi

# Public entry certificate and nginx proxy bundles are PKI: the default level
# keeps them (review fix 80 and 26), --purge removes them.
if [ "${PURGE}" = "true" ]; then
    purge_remove_path "${NGINX_SSL_DIR}/cert.pem" "public entry certificate"
    purge_remove_path "${NGINX_SSL_DIR}/key.pem" "public entry private key"
    purge_remove_path "${NGINX_SSL_DIR}/cert_pwd" "public entry key password"
    purge_remove_path "${NGINX_PKI_DIR}/registry" "nginx -> registry-center proxy bundle"
    purge_remove_path "${NGINX_PKI_DIR}/orch" "nginx -> orchestration-center proxy bundle"
    # Remove the parent only when the bundles of this installer were its only content.
    if [ -d "${NGINX_PKI_DIR}" ] && [ -z "$(run_sudo ls -A "${NGINX_PKI_DIR}" 2>/dev/null)" ]; then
        run_sudo rmdir "${NGINX_PKI_DIR}" 2>/dev/null || true
    fi
elif [ -f "${NGINX_SSL_DIR}/cert.pem" ] || [ -f "${NGINX_SSL_DIR}/key.pem" ] || [ -d "${NGINX_PKI_DIR}/registry" ] || [ -d "${NGINX_PKI_DIR}/orch" ]; then
    echo "  [KEEP] ${NGINX_SSL_DIR}/ certificates and ${NGINX_PKI_DIR}/{registry,orch} (PKI; --purge removes them)."
fi

# Restore the distro default site that install.sh moved aside (review fix 44).
if [ -e "${NGINX_DEFAULT_BACKUP}" ]; then
    if [ -e "${NGINX_DEFAULT_SITE}" ]; then
        echo "  [SKIP] ${NGINX_DEFAULT_SITE} exists; the backup ${NGINX_DEFAULT_BACKUP} is left in place."
    elif run_sudo mv "${NGINX_DEFAULT_BACKUP}" "${NGINX_DEFAULT_SITE}"; then
        echo "  [OK] Restored the nginx default site from ${NGINX_DEFAULT_BACKUP}."
    else
        echo "  [WARN] Could not restore ${NGINX_DEFAULT_SITE}; restore it manually from ${NGINX_DEFAULT_BACKUP}."
    fi
fi

# Reload a running nginx so that it drops the OpenAN entry and keeps serving
# the other sites of the host. nginx is not stopped here: a host often shares
# it with other sites, and stopping it took them down until someone restarted
# nginx by hand. When the remaining configuration is invalid, nginx is left
# running with what it loaded and the operator is told: it still serves the
# other sites, and a restart would fail until the configuration is repaired.
NGINX_OUTCOME="not running before the uninstall; left as it is"
if [ "${NGINX_WAS_ACTIVE}" = "true" ]; then
    if [ -n "${NGINX_BIN}" ] && run_sudo "${NGINX_BIN}" -t >/dev/null 2>&1; then
        NGINX_RELOADED=false
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active nginx >/dev/null 2>&1; then
            run_sudo systemctl reload nginx >/dev/null 2>&1 && NGINX_RELOADED=true
        elif pgrep -x nginx >/dev/null 2>&1; then
            run_sudo "${NGINX_BIN}" -s reload >/dev/null 2>&1 && NGINX_RELOADED=true
        fi
        if [ "${NGINX_RELOADED}" = "true" ]; then
            NGINX_OUTCOME="reloaded; the other sites of this host keep being served"
            echo "  [OK] nginx reloaded: the OpenAN entry is gone and the other sites of this host are still served."
        else
            NGINX_OUTCOME="running with the OpenAN entry until nginx is reloaded"
            echo "  [WARN] Could not reload nginx; it still serves the removed entry until it is reloaded."
            echo "         Reload it manually: sudo nginx -t && sudo systemctl reload nginx"
        fi
    else
        NGINX_OUTCOME="running; the remaining nginx configuration is invalid and nginx was not reloaded"
        echo "  [WARN] The nginx configuration that remains does not pass validation; nginx was not reloaded and keeps its loaded configuration."
        if [ -n "${NGINX_BIN}" ]; then run_sudo "${NGINX_BIN}" -t 2>&1 | sed 's/^/         /'; fi
        echo "         nginx still serves the other sites of this host, but it will not start again until the configuration is repaired."
    fi
fi

# Remove local nginx config copy
if [ -f "${NGINX_CONF_LOCAL}" ]; then
    echo "  [DEL] ${NGINX_CONF_LOCAL}"
    rm -f "${NGINX_CONF_LOCAL}" && echo "  [OK] Removed." || \
        echo "  [WARN] Failed to remove ${NGINX_CONF_LOCAL}."
else
    echo "  [SKIP] ${NGINX_CONF_LOCAL} — not found."
fi

echo ""

# =============================================================================
# Step 3.5: --purge only — SQL data and database packages. The data directory
# is removed only after the database has stopped (never while it runs).
# =============================================================================
if [ "${PURGE}" = "true" ]; then
    echo "=========================================="
    echo " Step 3.5: Removing SQL data and database packages (--purge)"
    echo "=========================================="

    if [ "${DB_OWNED}" != "true" ]; then
        if [ -n "${DB_TYPE}" ] && [ "${DB_INTERNAL}" = "true" ]; then
            echo "  [KEEP] The ${DB_TYPE} cluster at ${DB_DATA_DIR:-an external location} existed before this"
            echo "         installation: its data and packages are not OpenAN's and are kept."
        else
            echo "  [SKIP] No bundled database of this installation to remove. External SQL is never touched."
        fi
    elif database_still_running; then
        echo "  [ERROR] The bundled ${DB_TYPE} database is still running; its data directory is NOT removed."
        echo "          Stop it (systemctl or the recorded PID) and re-run ./uninstall.sh --purge."
    else
        if db_data_path_allowed "${DB_DATA_DIR}"; then
            purge_remove_path "${DB_DATA_DIR}" "SQL data of the bundled ${DB_TYPE} database"
        else
            echo "  [REFUSED] ${DB_DATA_DIR} is not a database data directory of this installer; it is not removed." >&2
        fi
        purge_remove_path "${MYSQL_PID_FILE}" "MySQL PID file of this installation"
        remove_database_packages
        while IFS='|' read -r path label; do
            [ -n "${path}" ] && purge_remove_path "${path}" "${label}"
        done < <(database_repository_files)
        # With the packages gone, their directories are empty leftovers. They
        # are removed only when no package of this database family is left.
        if command -v dpkg >/dev/null 2>&1 && [ -z "$(dpkg -l 2>/dev/null | awk -v f="${DB_TYPE}" '$1 ~ /^(ii|rc)/ && index($2, (f == "postgresql" ? "postgresql" : "mysql")) == 1 {print $2}')" ]; then
            if [ "${DB_TYPE}" = "postgresql" ]; then
                for path in /etc/postgresql /var/lib/postgresql /var/log/postgresql; do
                    purge_remove_path "${path}" "directory of the removed PostgreSQL packages"
                done
            else
                for path in /etc/mysql /var/log/mysql; do
                    purge_remove_path "${path}" "directory of the removed MySQL packages"
                done
            fi
        fi
    fi
    echo ""
fi

# =============================================================================
# Step 4: Remove project directories
# =============================================================================
echo "=========================================="
echo " Step 4: Removing project directories"
echo "=========================================="

# remove_application_files <service-dir> <label> — whitelist-retaining removal
# (review fix 3). Only the installation products go: everything directly inside
# the service directory except the runtime directories etc/, data/ and log/
# (configuration, PKI, data and logs). The directory itself stays, even when
# emptied, so a re-installation finds its path. --purge removes the directory.
remove_application_files() {
    local dir="$1" label="$2" entry kept=""
    if [ ! -d "${dir}" ]; then
        echo "  [SKIP] ${dir} — not found."
        return 0
    fi
    if [ "${PURGE}" = "true" ]; then
        purge_remove_path "${dir}" "${label}: data, PKI, configuration, logs"
        return 0
    fi
    find "${dir}" -mindepth 1 -maxdepth 1 ! -name etc ! -name data ! -name log -exec rm -rf {} +
    for entry in etc data log; do
        if [ -e "${dir}/${entry}" ]; then kept="${kept} ${entry}/"; fi
    done
    if [ -n "${kept}" ]; then
        echo "  [KEEP] ${label}: kept${kept} (configuration, PKI, data and logs); everything else in ${dir} removed."
    else
        echo "  [OK]   ${label}: nothing to keep in ${dir}."
    fi
}

remove_application_files "${REGISTRY_DIR}" "registry-center"
remove_application_files "${ORCHESTRATION_DIR}" "orchestration-center"

echo ""

# =============================================================================
# Step 5: --purge only — local toolchains, portal cache, configuration, record
# =============================================================================
if [ "${PURGE}" = "true" ]; then
    echo "=========================================="
    echo " Step 5: Removing local toolchains and configuration (--purge)"
    echo "=========================================="
    index=0
    while [ "${index}" -lt "${#PURGE_FINAL_PATHS[@]}" ]; do
        purge_remove_path "${PURGE_FINAL_PATHS[$index]}" "${PURGE_FINAL_LABELS[$index]}"
        index=$((index + 1))
    done
    # The portal cache was the installer's only content of vendor/: an empty
    # parent goes with it (rmdir never removes anything else).
    if [ -d "${WORK_DIR}/vendor" ] && [ -z "$(ls -A "${WORK_DIR}/vendor" 2>/dev/null)" ]; then
        rmdir "${WORK_DIR}/vendor" 2>/dev/null || true
    fi
    echo ""
fi

# =============================================================================
# Summary
# =============================================================================
echo "=========================================="
echo " Uninstallation complete!"
echo "=========================================="
echo ""
echo " Removed:"
echo "   - OpenAN processes (ports 5000, 5001, 8080, 8899-8907, 26335, 26336)"
if [ "${PURGE}" = "true" ]; then
    echo "   - systemd units disabled, stopped and deleted"
else
    echo "   - systemd units disabled and stopped"
fi
echo "   - the OpenAN entry of nginx (${NGINX_OUTCOME})"
echo "   - nginx config: ${NGINX_CONF_DEST}"
echo "   - static web entry: ${NGINX_WEBROOT}/"
echo "   - local nginx config: ${NGINX_CONF_LOCAL}"
if [ "${DB_OWNED}" = "true" ]; then
    echo "   - bundled ${DB_TYPE} database stopped"
fi
if [ "${PURGE}" = "true" ]; then
    echo "   - PKI: ${NGINX_SSL_DIR}/ and ${NGINX_PKI_DIR}/{registry,orch}"
    echo "   - registry-center/ and orchestration-center/ entirely (data, PKI, configuration, logs)"
    echo "   - .python3.12/, .node/, vendor/portal/, config.env, credential file, installation record"
    if [ -n "${PURGE_PACKAGES}" ]; then
        echo "   - database packages: ${PURGE_PACKAGES}"
    fi
    echo ""
    echo " Purge notes:"
    echo "   - External SQL was never touched."
    if [ -n "${DB_TYPE}" ] && [ "${DB_INTERNAL}" = "true" ] && [ "${DB_OWNED}" != "true" ]; then
        echo "   - The ${DB_TYPE} cluster at ${DB_DATA_DIR:-an external location} existed before this installation:"
        echo "     its data and packages were kept."
    fi
    echo "   - Operator-provided files are not removed by this script: registry.env, orchestration.env,"
    echo "     model files, credential or TLS/signing bundle directories. Delete them yourself when no longer needed."
    echo ""
    echo " Preserved (system-level shared software, never removed):"
    echo "   - Python (system), Node.js, npm, nginx binary and package, openssl"
else
    echo "   - in registry-center/ and orchestration-center/: everything except etc/, data/ and log/"
    echo ""
    if [ -n "${DB_TYPE}" ]; then
        echo " Database:"
        if [ "${DB_OWNED}" = "true" ]; then
            echo "   - ${DB_TYPE} data kept at ${DB_DATA_DIR}; database package kept"
        elif [ "${DB_INTERNAL}" = "true" ]; then
            echo "   - ${DB_TYPE} cluster at ${DB_DATA_DIR:-an external location} is not owned by this installation and was not touched"
        else
            echo "   - external ${DB_TYPE}: never touched"
        fi
    fi
    echo ""
    echo " Preserved (default level; --purge removes them):"
    echo "   - SQL data, PKI (<service>/etc/ssl, etc/sign_cert, ${NGINX_SSL_DIR}, ${NGINX_PKI_DIR})"
    echo "   - configuration (config.env, credential file, openan-runtime.env, models.yaml, server.conf)"
    echo "   - <service>/data and <service>/log"
    echo "   - database packages"
    echo "   - ${WORK_DIR}/.python3.12/ and ${WORK_DIR}/.node/ (if present)"
    echo "   - ${PORTAL_CACHE_DIR}/ (verified portal release cache)"
    echo ""
    echo " Preserved (system-level shared software, never removed):"
    echo "   - Python (system), Node.js, npm, nginx binary and package, openssl"
fi
echo ""
echo " To reinstall OpenAN:"
echo "   ./install.sh"
echo "=========================================="
