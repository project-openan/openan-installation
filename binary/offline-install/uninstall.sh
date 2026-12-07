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
# uninstall.sh - Unified offline uninstaller for OpenAN — two levels (design
# section 4, decision 7)
#
#   ./uninstall.sh            default: remove the application, keep the data
#   ./uninstall.sh --purge    also remove the data, after a second confirmation
#
# Adapted from one-click uninstall.sh with glob-based directory detection for
# versioned directory names (e.g. registry-center-1.0.0-linux/). Every match
# is handled, and the unversioned names are recognised as well (review fix 71).
#
# System-level software is never removed at any level: Python, Node.js, npm,
# nginx and openssl are pre-installed prerequisites of the offline host.
#
# Default level (the equivalent of `docker compose down`):
#   removed   OpenAN processes; systemd units stopped and disabled; nginx
#             stopped; /etc/nginx/conf.d/openan.conf; the /var/www/openan
#             webroot; and inside each service directory everything except
#             etc/, data/ and log/ (source tree, venv, __pycache__, build
#             leftovers).
#   kept      SQL data (.openan/db/data/); PKI (<svc>/etc/ssl,
#             <svc>/etc/sign_cert, /etc/nginx/ssl, /etc/nginx/pki);
#             configuration (config.env, the credential file,
#             openan-runtime.env, models.yaml, server.conf); <svc>/data and
#             <svc>/log; the offline database runtime (.openan/db/).
#   database  the bundled offline database is stopped through its own
#             controller or PID, never through the port sweep. Its data is
#             kept: "stopped on uninstall, deleted only by --purge".
#   nginx     the distro default site backed up by install.sh is restored.
#
# --purge: besides the first confirmation (which --force skips) a second
# confirmation that nothing skips requires typing "purge". It then also
# removes SQL data, PKI, configuration, data/ and log/, the whole .openan/
# directory and the installation record, after the database has stopped.
# Every purge path is checked against a whitelist first; nothing is removed
# without it. External SQL is never touched at any level.
#
# Usage: ./uninstall.sh [--force] [--purge] [-h, --help]
# =============================================================================

set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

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
               <service>/data and <service>/log and the offline database
               runtime under .openan/.
  --purge      Additionally remove all of that. A second confirmation that
               --force cannot skip requires typing "purge".

Options:
  --force       Skip the first interactive confirmation
  --purge       Second level: also remove data, PKI, configuration and
                the offline database under .openan/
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
            echo -e "${RED}Error: Unknown option: $1${NC}"
            print_usage
            exit 1
            ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="${SCRIPT_DIR}"

# =============================================================================
# Glob-based directory detection (handles versioned directory names). Every
# matching directory is collected, not only the first one, and the directory
# without a version suffix is recognised as well (review fix 71: the previous
# "take the first match and break" loop removed only one of several installed
# versions and never saw an unversioned name).
# =============================================================================
SERVICE_DIRS=()
SERVICE_LABELS=()
for d in "${WORK_DIR}"/registry-center-* "${WORK_DIR}/registry-center"; do
    if [ -d "$d" ]; then
        SERVICE_DIRS+=("$d")
        SERVICE_LABELS+=("registry-center")
    fi
done
for d in "${WORK_DIR}"/orchestration-center-* "${WORK_DIR}/orchestration-center"; do
    if [ -d "$d" ]; then
        SERVICE_DIRS+=("$d")
        SERVICE_LABELS+=("orchestration-center")
    fi
done

NGINX_CONF_DEST="/etc/nginx/conf.d/openan.conf"
NGINX_SSL_DIR="/etc/nginx/ssl"
NGINX_PKI_DIR="/etc/nginx/pki"
NGINX_WEBROOT="/var/www/openan"
NGINX_DEFAULT_SITE="/etc/nginx/sites-enabled/default"
NGINX_DEFAULT_BACKUP="/etc/nginx/sites-available/default.openan-bak"
OFFLINE_DB_ROOT="${WORK_DIR}/.openan"
STATE_FILE="${WORK_DIR}/.openan-install-state"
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
# install.sh (literal KEY=VALUE, never sourced). Empty without a record.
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

# Operator files consumed by the installation, for the purge level. Without a
# record (older installations) the default locations beside install.sh apply.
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

CONFIG_FILE_RECORDED="$(state_get CONFIG_FILE)"
[ -n "${CONFIG_FILE_RECORDED}" ] || CONFIG_FILE_RECORDED="${WORK_DIR}/config.env"
CONFIG_FILE_RECORDED="$(purge_canonical_path "${CONFIG_FILE_RECORDED}")"
CREDENTIAL_FILE_RECORDED="$(purge_canonical_path "$(state_get REGISTRY_CREDENTIAL_FILE)")"
[ -n "${CREDENTIAL_FILE_RECORDED}" ] || CREDENTIAL_FILE_RECORDED="${WORK_DIR}/integration_credentials.conf"

# =============================================================================
# Helper: find PIDs listening on a given TCP port.
# =============================================================================
find_pids_on_port() {
    local port="$1"
    local pids=""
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

# =============================================================================
# Helper: get full command line for a PID.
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
    echo -e "  ${YELLOW}[KILL]${NC} ${label} (PID: ${pid}) — sending SIGTERM..."
    kill "${pid}" 2>/dev/null || true
    local i
    for i in $(seq 1 3); do
        sleep 1
        if ! kill -0 "${pid}" 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC}   PID ${pid} terminated."
            return 0
        fi
    done
    echo -e "  ${YELLOW}⚠ PID ${pid} did not respond to SIGTERM, sending SIGKILL...${NC}"
    kill -9 "${pid}" 2>/dev/null || true
    sleep 1
    if kill -0 "${pid}" 2>/dev/null; then
        echo -e "  ${RED}Error: Failed to kill PID ${pid}.${NC}"
    else
        echo -e "  ${GREEN}✓${NC}   PID ${pid} killed."
    fi
}

# =============================================================================
# Global OpenAN process patterns and port-to-label mapping. Database processes
# are deliberately not in this set: the bundled database is stopped through
# its own controller or PID below, never through this sweep (ADR-008).
# =============================================================================
OPENAN_PATTERNS="agent_registry|orchestrate|samples"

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
# --purge whitelist (design section 4.2). Every path the purge level removes
# must pass purge_path_allowed after purge_path_valid; there is no rm -rf
# outside this list. Allowed: the installation directory (which also holds
# .openan/ with the offline database); the nginx certificate directory; the
# nginx proxy bundles; the webroot; and the exact nginx and systemd files this
# installer writes. The offline database lives inside the installation
# directory, so the system database roots of the one-click installer are not
# needed here.
# =============================================================================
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
        /etc/nginx/ssl/*) return 0 ;;
        /var/www/openan) return 0 ;;
        /etc/nginx/pki/registry|/etc/nginx/pki/registry/*|/etc/nginx/pki/orch|/etc/nginx/pki/orch/*) return 0 ;;
        /etc/nginx/conf.d/openan.conf) return 0 ;;
        /etc/systemd/system/openan-registry-center.service|/etc/systemd/system/openan-orchestration-center.service) return 0 ;;
    esac
    return 1
}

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
# again here, at deletion time (design section 4.2).
purge_remove_path() {
    local path="$1" label="$2"
    if [ ! -e "${path}" ] && [ ! -L "${path}" ]; then
        return 0
    fi
    if ! purge_path_valid "${path}" || ! purge_path_allowed "${path}"; then
        echo -e "  ${RED}Refused: ${path} is outside the purge whitelist; it is not removed.${NC}" >&2
        return 0
    fi
    if [ -n "${label}" ]; then
        echo -e "  ${YELLOW}[DEL]${NC} ${path} (${label})"
    else
        echo -e "  ${YELLOW}[DEL]${NC} ${path}"
    fi
    if remove_path "${path}"; then
        echo -e "  ${GREEN}✓${NC} Removed."
    else
        echo -e "  ${YELLOW}⚠ Failed to remove ${path}. Delete it manually.${NC}"
    fi
}

# =============================================================================
# Bundled offline database: PostgreSQL data in .openan/db/data/postgresql
# (PID in its postmaster.pid), MySQL data in .openan/db/data/mysql (PID in
# .openan/run/mysql.pid). Both flavors are examined, so an installation made
# with the other DATABASE_TYPE than the last run is found as well.
# =============================================================================
offline_database_pid() {
    local flavor="$1" pid=""
    if [ "${flavor}" = "postgresql" ]; then
        pid="$(head -n 1 "${OFFLINE_DB_ROOT}/db/data/${flavor}/postmaster.pid" 2>/dev/null || true)"
    else
        pid="$(head -n 1 "${OFFLINE_DB_ROOT}/run/${flavor}.pid" 2>/dev/null || true)"
    fi
    printf '%s' "${pid}"
}

# pid_is_database <pid> <flavor> — the PID is the bundled server of this
# installation: the expected program, running on this installation's data
# directory. A stale PID file can never make this script signal another
# database server.
pid_is_database() {
    local pid="$1" flavor="$2" cmdline
    [[ "${pid}" =~ ^[0-9]+$ ]] || return 1
    [ -d "/proc/${pid}" ] || return 1
    cmdline="$(get_cmdline "${pid}")"
    case "${flavor}" in
        postgresql) printf '%s' "${cmdline}" | grep -q 'postgres' ;;
        mysql) printf '%s' "${cmdline}" | grep -q 'mysqld' ;;
    esac || return 1
    printf '%s' "${cmdline}" | grep -qF -- "${OFFLINE_DB_ROOT}/db/data/${flavor}"
}

# offline_database_running — true while any bundled database process is alive.
offline_database_running() {
    local flavor pid
    for flavor in postgresql mysql; do
        pid="$(offline_database_pid "${flavor}")"
        if [ -n "${pid}" ] && pid_is_database "${pid}" "${flavor}"; then
            return 0
        fi
    done
    return 1
}

# stop_offline_database — the server's own controller when the media is still
# there (pg_ctl), otherwise SIGTERM. A database is never SIGKILLed and never
# stopped through the port sweep.
stop_offline_database() {
    local flavor pid home data_dir _attempt stopped
    for flavor in postgresql mysql; do
        [ -d "${OFFLINE_DB_ROOT}/db/data/${flavor}" ] || continue
        pid="$(offline_database_pid "${flavor}")"
        if [ -z "${pid}" ] || ! pid_is_database "${pid}" "${flavor}"; then
            echo "  Bundled ${flavor} is not running."
            continue
        fi
        home="${OFFLINE_DB_ROOT}/db/${flavor}"
        data_dir="${OFFLINE_DB_ROOT}/db/data/${flavor}"
        echo -e "  ${YELLOW}Stopping the bundled ${flavor} database (PID ${pid})...${NC}"
        if [ "${flavor}" = "postgresql" ] && [ -x "${home}/bin/pg_ctl" ]; then
            # pg_ctl performs a fast, clean shutdown of this data directory.
            LD_LIBRARY_PATH="${home}/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" \
                "${home}/bin/pg_ctl" -D "${data_dir}" stop -m fast >/dev/null 2>&1 \
                || kill "${pid}" 2>/dev/null || true
        else
            # mysqld shuts down cleanly on SIGTERM.
            kill "${pid}" 2>/dev/null || true
        fi
        stopped=false
        for _attempt in $(seq 1 60); do
            if [ ! -d "/proc/${pid}" ]; then
                stopped=true
                break
            fi
            sleep 1
        done
        if [ "${stopped}" = "true" ]; then
            echo -e "  ${GREEN}✓${NC} Bundled ${flavor} stopped; its data in ${data_dir} is kept."
            rm -f "${OFFLINE_DB_ROOT}/run/${flavor}.pid"
        else
            echo -e "  ${YELLOW}⚠ Bundled ${flavor} (PID ${pid}) did not stop within 60 seconds; it is not killed.${NC}"
            echo "       Its data directory must not be removed while it runs."
        fi
    done
}

# =============================================================================
# Pre-uninstall scan: detect what will be removed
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
if [ -d "${OFFLINE_DB_ROOT}/db/data/postgresql" ] || [ -d "${OFFLINE_DB_ROOT}/db/data/mysql" ]; then
    SCAN_DB="  stop the bundled offline database (kept: .openan/db data)\n"
fi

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
if [ -f "${NGINX_SSL_DIR}/cert.pem" ] || [ -f "${NGINX_SSL_DIR}/key.pem" ] || [ -d "${NGINX_PKI_DIR}/registry" ] || [ -d "${NGINX_PKI_DIR}/orch" ]; then
    if [ "${PURGE}" = "true" ]; then
        SCAN_NGINX="${SCAN_NGINX}  delete ${NGINX_SSL_DIR}/ certificates and ${NGINX_PKI_DIR}/{registry,orch} (PKI, --purge)\n"
    else
        SCAN_NGINX="${SCAN_NGINX}  keep ${NGINX_SSL_DIR}/ certificates and ${NGINX_PKI_DIR}/{registry,orch} (PKI; --purge removes them)\n"
    fi
fi

SCAN_DIRS=""
index=0
while [ "${index}" -lt "${#SERVICE_DIRS[@]}" ]; do
    if [ "${PURGE}" = "true" ]; then
        SCAN_DIRS="${SCAN_DIRS}  delete ${SERVICE_DIRS[$index]}/\n"
    else
        SCAN_DIRS="${SCAN_DIRS}  ${SERVICE_DIRS[$index]}/: delete everything except etc/, data/ and log/\n"
    fi
    index=$((index + 1))
done

# =============================================================================
# --purge target list (design section 4.2): every path the second level
# removes, built and whitelist-checked before anything is deleted, so the
# confirmation shows exactly what will happen. Paths outside the whitelist
# are reported and never removed.
# =============================================================================
PURGE_PATHS=()
PURGE_LABELS=()
# Paths of the last step (configuration).
PURGE_FINAL_PATHS=()
PURGE_FINAL_LABELS=()
purge_add_path() {
    local path="$1" label="$2"
    if [ ! -e "${path}" ] && [ ! -L "${path}" ]; then return 1; fi
    if ! purge_path_valid "${path}" || ! purge_path_allowed "${path}"; then
        echo -e "${RED}Refused: ${path} (${label}) is outside the purge whitelist; it is not removed.${NC}" >&2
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
    index=0
    while [ "${index}" -lt "${#SERVICE_DIRS[@]}" ]; do
        purge_add_path "${SERVICE_DIRS[$index]}" "${SERVICE_LABELS[$index]}: data, PKI, configuration, logs"
        index=$((index + 1))
    done
    purge_add_path "${NGINX_SSL_DIR}/cert.pem" "public entry certificate"
    purge_add_path "${NGINX_SSL_DIR}/key.pem" "public entry private key"
    purge_add_path "${NGINX_SSL_DIR}/cert_pwd" "public entry key password"
    purge_add_path "${NGINX_PKI_DIR}/registry" "nginx -> registry-center proxy bundle"
    purge_add_path "${NGINX_PKI_DIR}/orch" "nginx -> orchestration-center proxy bundle"
    for unit in "${OPENAN_UNITS[@]}"; do
        purge_add_path "${SYSTEMD_UNIT_DIR}/${unit}" "systemd unit"
    done
    purge_add_path "${OFFLINE_DB_ROOT}" "offline database: SQL data and runtime"
    purge_add_final_path "${CONFIG_FILE_RECORDED}" "config.env (secrets)"
    purge_add_final_path "${CREDENTIAL_FILE_RECORDED}" "integration credentials (token digests)"
    purge_add_final_path "${STATE_FILE}" "installation record"
fi

# =============================================================================
# Interactive confirmation (skip with --force)
# =============================================================================
if [ "${FORCE}" = "false" ]; then
    echo -e "${BLUE}========================================${NC}"
    echo -e "${BLUE}  OpenAN Uninstallation Plan${NC}"
    echo -e "${BLUE}========================================${NC}"
    echo ""
    if [ -n "${SCAN_PROCESSES}" ]; then
        echo "Processes to kill:"
        printf "%b" "${SCAN_PROCESSES}"
    else
        echo -e "Processes to kill: ${YELLOW}(none detected)${NC}"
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
        echo -e "Nginx to clean: ${YELLOW}(none detected)${NC}"
    fi
    echo ""
    if [ -n "${SCAN_DIRS}" ]; then
        echo "Project directories:"
        printf "%b" "${SCAN_DIRS}"
    else
        echo -e "Project directories: ${YELLOW}(none detected)${NC}"
    fi
    echo ""
    if [ "${PURGE}" = "true" ]; then
        echo "Level: --purge — SQL data, PKI, configuration, data/ and log/ and the"
        echo "       offline database are removed as well (see the list below)."
    else
        echo "Level: default — PRESERVED: SQL data, PKI, configuration, <service>/data and"
        echo "       <service>/log and the offline database under .openan/."
        echo "       Use --purge to remove them as well."
    fi
    echo "Environment tools (Python, Node.js, npm, nginx) will be PRESERVED."
    echo ""
    read -r -p "Proceed with uninstallation? [y/N]: " CONFIRM < /dev/tty || CONFIRM=""
    case "${CONFIRM}" in
        [yY]|[yY][eE][sS])
            echo ""
            ;;
        *)
            echo -e "${YELLOW}[CANCEL] Uninstallation aborted.${NC}"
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
    echo -e "${BLUE}========================================${NC}"
    echo -e "${RED}  PURGE — the following will be deleted permanently${NC}"
    echo -e "${BLUE}========================================${NC}"
    index=0
    while [ "${index}" -lt "${#PURGE_PATHS[@]}" ]; do
        echo "  ${PURGE_PATHS[$index]}  (${PURGE_LABELS[$index]})"
        index=$((index + 1))
    done
    echo ""
    echo "WARNING: SQL data, PKI, configuration, data/ and log/ cannot be recovered"
    echo "         afterwards. Back them up first. External SQL is never touched."
    echo ""
    read -r -p 'Type "purge" to continue (anything else aborts; nothing has been removed yet): ' PURGE_CONFIRM < /dev/tty || PURGE_CONFIRM=""
    if [ "${PURGE_CONFIRM}" != "purge" ]; then
        echo -e "${YELLOW}[CANCEL] Purge was not confirmed. Uninstallation aborted; nothing has been removed.${NC}"
        # A requested --purge that did not run is not a successful uninstall:
        # an unattended caller must be able to tell.
        exit 1
    fi
    echo ""
elif [ "${PURGE}" = "true" ]; then
    echo "  --purge: nothing of the second level is present in this directory."
fi

# =============================================================================
# Step 1: Kill OpenAN processes by port with smart identification
# =============================================================================
echo -e "${BLUE}========================================${NC}"
echo -e "${YELLOW} Step 1: Stopping OpenAN processes${NC}"
echo -e "${BLUE}========================================${NC}"

for unit in "${OPENAN_UNITS[@]}"; do
    if [ -f "${SYSTEMD_UNIT_DIR}/${unit}" ]; then
        echo "  Disabling and stopping ${unit}..."
        run_sudo systemctl disable --now "${unit}" 2>/dev/null \
            || echo -e "  ${YELLOW}⚠ Could not disable ${unit}; do it manually: sudo systemctl disable --now ${unit}${NC}"
    fi
done

for entry in "${OPENAN_PORTS[@]}"; do
    port="${entry%%:*}"
    label="${entry#*:}"

    pids="$(find_pids_on_port "${port}")"
    if [ -z "${pids}" ]; then
        echo -e "  ${YELLOW}⚠${NC} Port ${port} (${label}) — no process listening."
        continue
    fi

    for pid in ${pids}; do
        cmdline="$(get_cmdline "${pid}")"
        if echo "${cmdline}" | grep -qE "${OPENAN_PATTERNS}"; then
            kill_pid "${pid}" "${label} (port ${port})"
        else
            echo -e "  ${YELLOW}⚠${NC} Port ${port} (PID: ${pid}) — cmdline does not match any OpenAN pattern."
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
# Step 1.5: Stop the bundled offline database (its own controller or PID)
# =============================================================================
echo -e "${BLUE}========================================${NC}"
echo -e "${YELLOW} Step 1.5: Stopping the bundled offline database${NC}"
echo -e "${BLUE}========================================${NC}"
stop_offline_database
echo ""

# =============================================================================
# Step 2: nginx keeps running
# =============================================================================
echo -e "${BLUE}========================================${NC}"
echo -e "${YELLOW} Step 2: Checking nginx${NC}"
echo -e "${BLUE}========================================${NC}"

# nginx is shared with the other sites of the host and is not stopped: the
# OpenAN entry is removed in Step 3 and a running nginx is reloaded there, so
# the other sites keep being served. nginx is left as it is when it was not
# running before the uninstall.
NGINX_WAS_ACTIVE=false
if pgrep -x nginx >/dev/null 2>&1; then
    NGINX_WAS_ACTIVE=true
    echo -e "  ${GREEN}✓${NC} nginx is running; it is reloaded once the OpenAN entry is removed."
else
    echo -e "  ${YELLOW}⚠${NC} nginx is not running; it is left as it is."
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
echo -e "${BLUE}========================================${NC}"
echo -e "${YELLOW} Step 3: Removing nginx configuration${NC}"
echo -e "${BLUE}========================================${NC}"

# Remove deployed nginx config
if [ -f "${NGINX_CONF_DEST}" ]; then
    echo -e "  ${YELLOW}[DEL]${NC} ${NGINX_CONF_DEST}"
    run_sudo rm -f "${NGINX_CONF_DEST}" 2>/dev/null && echo -e "  ${GREEN}✓${NC} Removed." || \
        echo -e "  ${YELLOW}⚠ Failed to remove. Please delete manually: sudo rm -f ${NGINX_CONF_DEST}${NC}"
else
    echo -e "  ${YELLOW}⚠${NC} ${NGINX_CONF_DEST} — not found."
fi

# Remove static assets directory (frontend dist deployed by ADR-014)
if [ -d "${NGINX_WEBROOT}" ]; then
    echo -e "  ${YELLOW}[DEL]${NC} ${NGINX_WEBROOT}"
    run_sudo rm -rf "${NGINX_WEBROOT}" 2>/dev/null && echo -e "  ${GREEN}✓${NC} Static assets removed." || \
        echo -e "  ${YELLOW}⚠ Failed to remove. Please delete manually: sudo rm -rf ${NGINX_WEBROOT}${NC}"
else
    echo -e "  ${YELLOW}⚠${NC} ${NGINX_WEBROOT} — not found."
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
    echo -e "  ${GREEN}✓${NC} Kept ${NGINX_SSL_DIR}/ certificates and ${NGINX_PKI_DIR}/{registry,orch} (PKI; --purge removes them)."
fi

# Restore the distro default site that install.sh moved aside (review fix 44).
if [ -e "${NGINX_DEFAULT_BACKUP}" ]; then
    if [ -e "${NGINX_DEFAULT_SITE}" ]; then
        echo -e "  ${YELLOW}⚠ ${NGINX_DEFAULT_SITE} exists; the backup ${NGINX_DEFAULT_BACKUP} is left in place.${NC}"
    elif run_sudo mv "${NGINX_DEFAULT_BACKUP}" "${NGINX_DEFAULT_SITE}"; then
        echo -e "  ${GREEN}✓${NC} Restored the nginx default site from ${NGINX_DEFAULT_BACKUP}."
    else
        echo -e "  ${YELLOW}⚠ Could not restore ${NGINX_DEFAULT_SITE}; restore it manually from ${NGINX_DEFAULT_BACKUP}.${NC}"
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
            echo -e "  ${GREEN}✓${NC} nginx reloaded: the OpenAN entry is gone and the other sites of this host are still served."
        else
            NGINX_OUTCOME="running with the OpenAN entry until nginx is reloaded"
            echo -e "  ${YELLOW}⚠ Could not reload nginx; it still serves the removed entry until it is reloaded.${NC}"
            echo "         Reload it manually: sudo nginx -t && sudo systemctl reload nginx"
        fi
    else
        NGINX_OUTCOME="running; the remaining nginx configuration is invalid and nginx was not reloaded"
        echo -e "  ${YELLOW}⚠ The nginx configuration that remains does not pass validation; nginx was not reloaded and keeps its loaded configuration.${NC}"
        if [ -n "${NGINX_BIN}" ]; then run_sudo "${NGINX_BIN}" -t 2>&1 | sed 's/^/         /'; fi
        echo "         nginx still serves the other sites of this host, but it will not start again until the configuration is repaired."
    fi
fi

# The rendered conf copy lives in <service>/etc/conf/openan-nginx.conf, inside
# the retained etc/ directory: the default level keeps it with the other
# configuration, --purge removes it with the service directory.
echo ""

# =============================================================================
# Step 3.5: --purge only — the offline database (SQL data and runtime). It is
# removed only after the database has stopped, never while it runs.
# =============================================================================
if [ "${PURGE}" = "true" ]; then
    echo -e "${BLUE}========================================${NC}"
    echo -e "${YELLOW} Step 3.5: Removing the offline database (--purge)${NC}"
    echo -e "${BLUE}========================================${NC}"
    if offline_database_running; then
        echo -e "  ${RED}Error: a bundled database is still running; ${OFFLINE_DB_ROOT} is NOT removed.${NC}"
        echo "       Stop it and re-run ./uninstall.sh --purge."
    else
        purge_remove_path "${OFFLINE_DB_ROOT}" "offline database: SQL data and runtime"
    fi
    echo ""
fi

# =============================================================================
# Step 4: Remove project directories
# =============================================================================
echo -e "${BLUE}========================================${NC}"
echo -e "${YELLOW} Step 4: Removing project directories${NC}"
echo -e "${BLUE}========================================${NC}"

# remove_application_files <service-dir> <label> — whitelist-retaining removal
# (review fix 3). Only the installation products go: everything directly inside
# the service directory except the runtime directories etc/, data/ and log/
# (configuration, PKI, data and logs). The directory itself stays, even when
# emptied, so a re-installation finds its path. --purge removes the directory.
remove_application_files() {
    local dir="$1" label="$2" entry kept=""
    if [ ! -d "${dir}" ]; then
        echo -e "  ${YELLOW}⚠${NC} ${dir} — not found."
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
        echo -e "  ${GREEN}✓${NC} ${label} ${dir}: kept${kept} (configuration, PKI, data and logs); everything else removed."
    else
        echo -e "  ${GREEN}✓${NC} ${label} ${dir}: nothing to keep."
    fi
}

if [ "${#SERVICE_DIRS[@]}" -eq 0 ]; then
    echo -e "  ${YELLOW}⚠ No registry-center-* or orchestration-center-* directory found.${NC}"
fi
index=0
while [ "${index}" -lt "${#SERVICE_DIRS[@]}" ]; do
    remove_application_files "${SERVICE_DIRS[$index]}" "${SERVICE_LABELS[$index]}"
    index=$((index + 1))
done

echo ""

# =============================================================================
# Step 5: --purge only — configuration and installation record
# =============================================================================
if [ "${PURGE}" = "true" ]; then
    echo -e "${BLUE}========================================${NC}"
    echo -e "${YELLOW} Step 5: Removing configuration (--purge)${NC}"
    echo -e "${BLUE}========================================${NC}"
    index=0
    while [ "${index}" -lt "${#PURGE_FINAL_PATHS[@]}" ]; do
        purge_remove_path "${PURGE_FINAL_PATHS[$index]}" "${PURGE_FINAL_LABELS[$index]}"
        index=$((index + 1))
    done
    echo ""
fi

# =============================================================================
# Summary
# =============================================================================
echo -e "${BLUE}========================================${NC}"
echo -e "${GREEN}  Uninstallation complete!${NC}"
echo -e "${BLUE}========================================${NC}"
echo ""
echo "  Removed:"
echo "   - OpenAN processes (ports 5000, 5001, 8080, 8899-8907, 26335, 26336)"
if [ "${PURGE}" = "true" ]; then
    echo "   - systemd units disabled, stopped and deleted"
else
    echo "   - systemd units disabled and stopped"
fi
echo "   - the OpenAN entry of nginx (${NGINX_OUTCOME})"
echo "   - nginx config: ${NGINX_CONF_DEST}"
echo "   - static web entry: ${NGINX_WEBROOT}/"
if [ -n "${SCAN_DB}" ]; then
    echo "   - bundled offline database stopped"
fi
index=0
while [ "${index}" -lt "${#SERVICE_DIRS[@]}" ]; do
    if [ "${PURGE}" = "true" ]; then
        echo "   - ${SERVICE_DIRS[$index]}/ entirely (data, PKI, configuration, logs)"
    else
        echo "   - in ${SERVICE_DIRS[$index]}/: everything except etc/, data/ and log/"
    fi
    index=$((index + 1))
done
if [ "${PURGE}" = "true" ]; then
    echo "   - PKI: ${NGINX_SSL_DIR}/ and ${NGINX_PKI_DIR}/{registry,orch}"
    echo "   - ${OFFLINE_DB_ROOT}/ (offline database: SQL data and runtime)"
    echo "   - config.env, credential file, installation record"
    echo ""
    echo "  Purge notes:"
    echo "   - External SQL was never touched."
    echo "   - Operator-provided files are not removed by this script: registry.env, orchestration.env,"
    echo "     model files, credential or TLS/signing bundle directories. Delete them yourself when no longer needed."
    echo "   - The offline media (tarballs, .sha256 sidecars, SHA256SUMS) stay in place; remove them yourself."
    echo ""
    echo "  Preserved (system-level software, never removed):"
    echo "   - Python, Node.js, npm, nginx binary and package, openssl"
else
    echo ""
    echo "  Database:"
    echo "   - bundled offline database stopped; SQL data kept under ${OFFLINE_DB_ROOT}/db/data/"
    echo "   - external SQL: never touched"
    echo ""
    echo "  Preserved (default level; --purge removes them):"
    echo "   - SQL data (${OFFLINE_DB_ROOT}/db/data/), PKI (<service>/etc/ssl, etc/sign_cert, ${NGINX_SSL_DIR}, ${NGINX_PKI_DIR})"
    echo "   - configuration (config.env, credential file, openan-runtime.env, openan-nginx.conf, models.yaml, server.conf)"
    echo "   - <service>/data and <service>/log"
    echo ""
    echo "  Preserved (system-level software, never removed):"
    echo "   - Python, Node.js, npm, nginx binary and package, openssl"
    echo "   - offline media (tarballs, checksum files) and configure_llm.sh"
fi
echo ""
echo "  To reinstall OpenAN:"
echo "    ./install.sh"
echo -e "${BLUE}========================================${NC}"
