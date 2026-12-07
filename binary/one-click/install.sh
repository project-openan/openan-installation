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
# Development environment setup script
# Downloads registry-center & orchestration-center releases, creates venvs, and starts all services.
# Prerequisites: curl, tar (required); python3.12+ & node 20.19+ & npm (auto-installed if missing)
#
# Deployment inputs come from the literal ./config.env (never sourced). Each
# service reads a managed etc/conf/openan-runtime.env and, where systemd runs,
# an installer-rendered openan-*.service unit; without systemd it is started
# with nohup and must be restarted by re-running this script after a reboot.
# Backend HTTPS/mTLS, the peer-verification switches and the nginx proxy_ssl
# matrix come from the same file (deployment contract L79-88). No TLS switch
# disables Token identity or the orchestration-center account.
#
# The web entry is the workflow-designer build by default, or the
# openan-portal release when FRONTEND_TYPE=portal is configured (SHA256
# pinned per tag), served from /var/www/openan by nginx (deployment
# contract L20, L189). nginx routes /api/orchestrate,
# /api/registry, /rest/v1/orchestrate and /registry to the backends.
#
# Lifecycle: this script deploys, it does not upgrade. Re-running it over an
# existing installation reuses etc/, data/ and log/ (PKI and SQL accounts are
# never reset); uninstall.sh keeps those by default and removes everything
# only with --purge plus a second confirmation.
# =============================================================================
set -euo pipefail
umask 077

# =============================================================================
# Argument parsing: --reg | --orc | --sample | --help + version flags
# Component selection (ADR-024): every flag that names a component selects it.
#   General flags:  --reg, --orc                          (default version)
#   Specific flags: --reg-version, --orc-version          (pinned source tag)
# Selection is the union of all component flags, is order-independent, and
# defaults to both components when no component flag is given. --portal-version
# pins the portal release tag; it selects no component.
# =============================================================================
# Track flag presence for order-independent selection
REG_GENERAL=false        # --reg given
ORC_GENERAL=false        # --orc given
REG_SPECIFIED=false      # --reg-version given
ORC_SPECIFIED=false      # --orc-version given
INSTALL_REGISTRY=true
INSTALL_ORCHESTRATION=true
USER_REGISTRY_URL=""
START_SAMPLE=false
REG_VERSION_FLAG=""
ORC_VERSION_FLAG=""
PORTAL_VERSION_FLAG=""
CONFIG_FILE="${PWD}/config.env"
CONFIG_FLAG=false
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="${SCRIPT_DIR}"

print_usage() {
    cat << 'USAGE_EOF'
Usage: install.sh [OPTIONS]

Component selection: every flag that names a component selects it.
General flags select at the default version; specific flags select AND pin
the source tag. Selection is order-independent.

Options:
  --reg                Install registry-center (default version)
  --orc                Install orchestration-center (default version)
                       (default: both if no component flag is specified)
  --sample             Start agents examples server (port 8080, off by default)
  --config <path>      Literal deployment config (default: ./config.env)
  --reg-version <tag>  registry-center source tag (default: latest published
                       release; also selects registry-center)
  --orc-version <tag>  orchestration-center source tag (default: latest
                       published release; also selects orchestration-center)
  --portal-version <tag>
                         openan-portal release tag (default: v1.0.0); only used with
                         FRONTEND_TYPE=portal in config.env; the release
                         must have a SHA256 pin in this script
  -h, --help           Show this help message and exit

Version overrides (precedence: flag > config.env > built-in default):
  Tags accept "v1.1.0" or "1.1.0".

Examples:
  ./install.sh                              # Install everything (default: --reg --orc)
  ./install.sh --reg                        # Install only registry-center
  ./install.sh --orc                        # Install only orchestration-center
  ./install.sh --reg --orc --sample         # Install everything and start sample agents
  ./install.sh --reg --orc-version v1.1.0   # registry-center (default) + orchestration-center v1.1.0
  ./install.sh --orc-version v1.1.0         # Install only orchestration-center v1.1.0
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
        --sample)
            START_SAMPLE=true
            shift
            ;;
        --config)
            if [ $# -lt 2 ]; then
                echo "[ERROR] --config requires a path."
                exit 1
            fi
            CONFIG_FILE="$2"
            CONFIG_FLAG=true
            shift 2
            ;;
        --reg-version)
            if [ $# -lt 2 ]; then
                echo "[ERROR] --reg-version requires a tag."
                exit 1
            fi
            REG_VERSION_FLAG="$2"
            REG_SPECIFIED=true
            shift 2
            ;;
        --orc-version)
            if [ $# -lt 2 ]; then
                echo "[ERROR] --orc-version requires a tag."
                exit 1
            fi
            ORC_VERSION_FLAG="$2"
            ORC_SPECIFIED=true
            shift 2
            ;;
        --portal-version)
            if [ $# -lt 2 ]; then
                echo "[ERROR] --portal-version requires a tag."
                exit 1
            fi
            PORTAL_VERSION_FLAG="$2"
            shift 2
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

# Component selection: union of general and specific flags (ADR-024).
# A specific flag (--reg-version/--orc-version) selects
# its component just like the general flag does, so e.g.
#   ./install.sh --reg --orc-version v1.0.2
# installs registry-center (default version) AND orchestration-center v1.0.2.
if [ "${REG_GENERAL}" = "true" ] || [ "${REG_SPECIFIED}" = "true" ]; then
    INSTALL_REGISTRY=true
else
    INSTALL_REGISTRY=false
fi
if [ "${ORC_GENERAL}" = "true" ] || [ "${ORC_SPECIFIED}" = "true" ]; then
    INSTALL_ORCHESTRATION=true
else
    INSTALL_ORCHESTRATION=false
fi

# No component flag at all -> install both (consistent with configure_llm.sh).
if [ "${REG_GENERAL}" = "false" ] && [ "${ORC_GENERAL}" = "false" ] \
   && [ "${REG_SPECIFIED}" = "false" ] && [ "${ORC_SPECIFIED}" = "false" ]; then
    INSTALL_REGISTRY=true
    INSTALL_ORCHESTRATION=true
fi

# --sample requires orchestration-center; warn and disable if not installing it.
if [ "${START_SAMPLE}" = "true" ] && [ "${INSTALL_ORCHESTRATION}" = "false" ]; then
    echo "[INFO] --sample has no effect without --orc (sample requires orchestration-center)."
    START_SAMPLE=false
fi
# The portal is the web entry of orchestration-center; registry-only has none.
if [ -n "${PORTAL_VERSION_FLAG}" ] && [ "${INSTALL_ORCHESTRATION}" = "false" ]; then
    echo "[INFO] --portal-version has no effect without --orc (the portal is the orchestration-center web entry)."
fi

# =============================================================================
# Literal deployment configuration (never source/eval operator-controlled files)
# =============================================================================
# registry-center and orchestration-center default to "latest": the newest
# published release, resolved through the GitHub API at run time (issue #60).
# openan-portal stays pinned: a dist is only installed for a tag with a
# SHA256 entry in PORTAL_DIST_SHA256.
DEFAULT_REGISTRY_VERSION="latest"
DEFAULT_ORCHESTRATION_VERSION="latest"
DEFAULT_PORTAL_VERSION="v1.0.0"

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
    [REGISTRY_VERSION]="${DEFAULT_REGISTRY_VERSION}"
    [ORCHESTRATION_VERSION]="${DEFAULT_ORCHESTRATION_VERSION}"
    [PORTAL_VERSION]="${DEFAULT_PORTAL_VERSION}"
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
                    echo "[ERROR] Whitespace and # in values must be double/single quoted." >&2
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
                        echo "[ERROR] Inline comments are unsupported; quote whitespace/# in values." >&2
                        return 1
                        ;;
                    *) output+="$ch"; token_started=true ;;
                esac
                ;;
        esac
    done
    if [ "${escaped}" = "true" ] || [ "${state}" != "unquoted" ]; then
        echo "[ERROR] Unterminated quote or escape in literal env value." >&2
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
            echo "[ERROR] Invalid key in ${path}:${number}; expected KEY=VALUE." >&2
            return 1
        fi
        key="${line%%=*}"
        raw="${line#*=}"
        if [ "${destination[$key]+present}" = "present" ]; then
            echo "[ERROR] Duplicate key ${key} in ${path}:${number}." >&2
            return 1
        fi
        if [ "${domain}" = "deployment" ]; then
            case " ${CONFIG_WHITELIST} " in
                *" ${key} "*) ;;
                *) echo "[ERROR] Unknown deployment key: ${key}" >&2; return 1 ;;
            esac
        fi
        parse_literal_value "$raw" || return 1
        destination[$key]="${PARSED_VALUE}"
    done < "$path"
}

if [[ "${CONFIG_FILE}" != /* ]]; then CONFIG_FILE="${PWD}/${CONFIG_FILE}"; fi
CONFIG_DIR="$(dirname "${CONFIG_FILE}")"
CONFIG_FILE_EXISTS=false
CONFIG_INPUT_SOURCE="default"
if [ -f "${CONFIG_FILE}" ]; then
    CONFIG_FILE_EXISTS=true
    CONFIG_INPUT_SOURCE="config"
    parse_env_file "${CONFIG_FILE}" CONFIG_VALUES deployment
    for key in "${!CONFIG_VALUES[@]}"; do CONFIG_ORIGINS[$key]="config"; done
    if command -v stat >/dev/null 2>&1; then
        CONFIG_MODE="$(stat -c '%a' "${CONFIG_FILE}" 2>/dev/null || echo "")"
        if [ -n "${CONFIG_MODE}" ] && [ $((8#${CONFIG_MODE} & 077)) -ne 0 ]; then
            echo "[WARN] ${CONFIG_FILE} is group/other accessible; chmod 600 is recommended."
        fi
    fi
elif [ "${CONFIG_FLAG}" = "true" ]; then
    echo "[ERROR] Explicit config file does not exist: ${CONFIG_FILE}" >&2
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
    *) echo "[ERROR] PUBLIC_ENABLE_HTTPS must be true or false." >&2; exit 1 ;;
esac
case "${CONFIG_VALUES[FRONTEND_TYPE]}" in
    portal|workflow-designer) ;;
    *) echo "[ERROR] FRONTEND_TYPE supports portal/workflow-designer." >&2; exit 1 ;;
esac
if ! is_ipv4_literal "${CONFIG_VALUES[PUBLIC_BIND]}"; then
    echo "[ERROR] PUBLIC_BIND must be an IPv4 address such as 0.0.0.0 or 192.168.1.10." >&2
    exit 1
fi
if [[ ! "${CONFIG_VALUES[PUBLIC_PORT]}" =~ ^[0-9]+$ ]] || [ "${CONFIG_VALUES[PUBLIC_PORT]}" -lt 1 ] || [ "${CONFIG_VALUES[PUBLIC_PORT]}" -gt 65535 ]; then
    echo "[ERROR] Invalid PUBLIC_PORT (1-65535)." >&2
    exit 1
fi
PUBLIC_BIND="${CONFIG_VALUES[PUBLIC_BIND]}"
PUBLIC_PORT="${CONFIG_VALUES[PUBLIC_PORT]}"
PUBLIC_ENABLE_HTTPS="${CONFIG_VALUES[PUBLIC_ENABLE_HTTPS]}"
# Registry-only has no OC backend/portal route. Reject only an explicitly
# configured portal choice; the default (workflow-designer) needs no change.
if [ "${INSTALL_REGISTRY}" = "true" ] && [ "${INSTALL_ORCHESTRATION}" = "false" ]; then
    if [ "${CONFIG_ORIGINS[FRONTEND_TYPE]:-}" = "config" ] && [ "${CONFIG_VALUES[FRONTEND_TYPE]}" = "portal" ]; then
        echo "[ERROR] FRONTEND_TYPE=portal is unavailable for registry-only installation." >&2
        exit 1
    fi
    CONFIG_VALUES[FRONTEND_TYPE]="workflow-designer"
fi

NON_INTERACTIVE=false
if [ ! -t 0 ] || [ ! -t 1 ]; then NON_INTERACTIVE=true; fi
if [ "${NON_INTERACTIVE}" = "true" ] && [ "${CONFIG_FILE_EXISTS}" = "false" ]; then
    echo "[MODE] No config.env and no TTY: using built-in defaults; prompts are skipped."
fi

case "${CONFIG_VALUES[DATABASE_TYPE]}" in mysql|postgresql) ;; *) echo "[ERROR] DATABASE_TYPE supports mysql/postgresql." >&2; exit 1 ;; esac
case "${CONFIG_VALUES[DATABASE_INTERNAL]}" in true|false) ;; *) echo "[ERROR] DATABASE_INTERNAL must be true or false." >&2; exit 1 ;; esac
DATABASE_TYPE="${CONFIG_VALUES[DATABASE_TYPE]}"
DATABASE_INTERNAL="${CONFIG_VALUES[DATABASE_INTERNAL]}"
if [ -z "${CONFIG_VALUES[DB_PORT]}" ]; then
    if [ "${DATABASE_TYPE}" = "postgresql" ]; then CONFIG_VALUES[DB_PORT]="5432"; else CONFIG_VALUES[DB_PORT]="3306"; fi
fi
if [[ ! "${CONFIG_VALUES[DB_PORT]}" =~ ^[0-9]+$ ]] || [ "${CONFIG_VALUES[DB_PORT]}" -lt 1 ] || [ "${CONFIG_VALUES[DB_PORT]}" -gt 65535 ]; then
    echo "[ERROR] Invalid DB_PORT." >&2
    exit 1
fi
DB_PORT="${CONFIG_VALUES[DB_PORT]}"
if [ "${DATABASE_INTERNAL}" = "true" ]; then
    # The bundled database is always loopback in native-binary deployments.
    CONFIG_VALUES[DB_HOST]="127.0.0.1"
fi
DB_HOST="${CONFIG_VALUES[DB_HOST]}"
if [ -z "${DB_HOST}" ]; then
    echo "[ERROR] External SQL requires DB_HOST in config.env (127.0.0.1 is valid for a local external DB)." >&2
    exit 1
fi
DB_IDENTITY_KEYS=()
[ "${INSTALL_REGISTRY}" = "true" ] && DB_IDENTITY_KEYS+=(REGISTRY_DB_NAME REGISTRY_DB_USERNAME)
[ "${INSTALL_ORCHESTRATION}" = "true" ] && DB_IDENTITY_KEYS+=(ORCH_DB_NAME ORCH_DB_USERNAME)
for key in "${DB_IDENTITY_KEYS[@]}"; do
    if [[ ! "${CONFIG_VALUES[$key]}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        echo "[ERROR] Invalid SQL identifier in ${key}." >&2
        exit 1
    fi
done
if [ "${INSTALL_REGISTRY}" = "true" ] && [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    if [ "${CONFIG_VALUES[REGISTRY_DB_NAME]}" = "${CONFIG_VALUES[ORCH_DB_NAME]}" ]; then
        echo "[ERROR] Registry and orchestration require distinct databases." >&2
        exit 1
    fi
    if [ "${DATABASE_INTERNAL}" = "true" ] && [ "${CONFIG_VALUES[REGISTRY_DB_USERNAME]}" = "${CONFIG_VALUES[ORCH_DB_USERNAME]}" ]; then
        echo "[ERROR] Internal SQL requires distinct application users." >&2
        exit 1
    fi
fi
REGISTRY_DB_NAME="${CONFIG_VALUES[REGISTRY_DB_NAME]}"
REGISTRY_DB_USERNAME="${CONFIG_VALUES[REGISTRY_DB_USERNAME]}"
ORCH_DB_NAME="${CONFIG_VALUES[ORCH_DB_NAME]}"
ORCH_DB_USERNAME="${CONFIG_VALUES[ORCH_DB_USERNAME]}"

resolve_config_path() {
    case "$1" in /*) printf '%s\n' "$1" ;; *) printf '%s/%s\n' "${CONFIG_DIR}" "$1" ;; esac
}

# =============================================================================
# Phase 2 inputs: authentication, signing and model files. Key names and the
# allowed values follow containerized/offline-install-compose/scripts/configure.py:270-285.
# =============================================================================
case "${CONFIG_VALUES[REGISTRY_SIGN_ENABLED]}" in
    true|false) ;;
    *) echo "[ERROR] REGISTRY_SIGN_ENABLED must be true or false." >&2; exit 1 ;;
esac
case "${CONFIG_VALUES[REGISTRY_AUTH_MODE]}" in
    static_bearer|oauth2_jwt|oauth2_introspection) ;;
    *) echo "[ERROR] REGISTRY_AUTH_MODE must be a built-in Bearer authentication mode (static_bearer, oauth2_jwt or oauth2_introspection)." >&2; exit 1 ;;
esac
case "${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}" in
    true|false) ;;
    *) echo "[ERROR] ORCH_CLIENT_VERIFY_SERVER must be true or false." >&2; exit 1 ;;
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
        echo "[ERROR] REGISTRY_PUBLIC_BASE_URL must be a public http:// or https:// base URL without credentials, query or fragment." >&2
        exit 1
    fi
    case "${REGISTRY_PUBLIC_BASE_URL}" in
        http://*)
            echo "[WARN] REGISTRY_PUBLIC_BASE_URL uses http://: registry-center omits the jku header for an HTTP base, so consumers must pre-provision the trusted signing key."
            ;;
        *)
            if [[ ! "${REGISTRY_PUBLIC_BASE_URL#*://}" =~ / ]]; then
                echo "[INFO] This installer publishes the JWKS through nginx under the /registry/ prefix. A base URL"
                echo "       without that path only works behind a proxy that routes /rest/v1/registry-center/keys to registry-center."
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
    echo "[INPUT] Sample agents server provides demo agents for testing (the addresses are those of the sample agent cards)."
    read -r -p "        Start sample agents server? [y/N]: " START_SAMPLE_INPUT < /dev/tty || START_SAMPLE_INPUT=""
    case "${START_SAMPLE_INPUT}" in
        [yY]|[yY][eE][sS])
            START_SAMPLE=true
            echo "  [OK] Sample agents server will be started."
            ;;
        *)
            echo "  [SKIP] Sample agents server will not be started."
            ;;
    esac
fi

# The sample agents (--sample, or the prompt above) serve HTTPS with the
# certificate of orchestration-center and cannot start without it: their
# cards declare https URLs and host_agent/service.py takes the key pair from
# etc/ssl. --sample therefore turns the HTTPS of the orchestration-center
# backend on. The public entry and registry-center are unchanged.
if [ "${START_SAMPLE}" = "true" ] && [ "${CONFIG_VALUES[ORCH_ENABLE_HTTPS]}" != "true" ]; then
    CONFIG_VALUES[ORCH_ENABLE_HTTPS]="true"
    echo "[INFO] The sample agents need the TLS certificate of orchestration-center;"
    echo "       ORCH_ENABLE_HTTPS is turned on for the orchestration-center backend."
fi

validate_tls_config() {
    local key role host
    local -a roles=()
    for key in REGISTRY_ENABLE_HTTPS REGISTRY_VERIFY_CLIENT ORCH_ENABLE_HTTPS ORCH_VERIFY_CLIENT BACKEND_VERIFY_SERVER; do
        case "${CONFIG_VALUES[$key]}" in
            true|false) ;;
            *) echo "[ERROR] ${key} must be true or false." >&2; return 1 ;;
        esac
    done
    [ "${INSTALL_REGISTRY}" = "true" ] && roles+=(REGISTRY)
    [ "${INSTALL_ORCHESTRATION}" = "true" ] && roles+=(ORCH)
    for role in "${roles[@]}"; do
        if [ "${CONFIG_VALUES[${role}_VERIFY_CLIENT]}" = "true" ] && [ "${CONFIG_VALUES[${role}_ENABLE_HTTPS]}" != "true" ]; then
            echo "[ERROR] ${role}_VERIFY_CLIENT requires HTTPS (${role}_ENABLE_HTTPS=true)." >&2
            return 1
        fi
        # The local probe always verifies the certificate (compose README:103)
        # and the service listens on 127.0.0.1 only: the probe host must be
        # 127.0.0.1 or a DNS name this host maps to it (checked when TLS is staged).
        host="${CONFIG_VALUES[${role}_HEALTHCHECK_HOST]}"
        if [[ "${host}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && [ "${host}" != "127.0.0.1" ]; then
            echo "[ERROR] ${role}_HEALTHCHECK_HOST must be 127.0.0.1 (the service listens on 127.0.0.1 only) or a DNS name that resolves to it: ${host}" >&2
            return 1
        fi
        if [ "${host}" != "127.0.0.1" ] \
            && [[ ! "${host}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]]; then
            echo "[ERROR] ${role}_HEALTHCHECK_HOST must be 127.0.0.1 or a DNS name that resolves to 127.0.0.1 on this host: ${host}" >&2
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
    echo "[WARN] PUBLIC_ENABLE_HTTPS=false: the public entry is plain HTTP, for trusted networks or demonstrations only; credentials travel unencrypted (deployment contract L130, L140)."
fi
validate_tls_config || exit 1

declare -A REGISTRY_PRIVATE=()
declare -A ORCH_PRIVATE=()
load_private_env() {
    local role="$1" configured_file="$2" destination_name="$3" file=""
    local -n private_values="${destination_name}"
    local key
    [ -z "$configured_file" ] && return 0
    file="$(resolve_config_path "$configured_file")"
    if [ ! -f "$file" ]; then echo "[ERROR] ${role} private env file not found: ${file}" >&2; return 1; fi
    parse_env_file "$file" "$destination_name" runtime
    for key in "${!private_values[@]}"; do
        case "$key" in
            DB_*|MYSQL_*|POSTGRES_*|POSTGRESQL_*|REGISTRY_MYSQL_*|REGISTRY_POSTGRESQL_*|ORCH_MYSQL_*|ORCH_POSTGRESQL_*|REGISTRY_SSL_*|ORCH_SSL_*|PORT|ENABLE_HTTPS|APP_HOME|DATABASE_CONFIG_DIR|PG_CONNECT_TIMEOUT|PERSISTENCE_MODE|REGISTRY_PERSISTENCE_MODE|ORCH_PERSISTENCE_MODE|AGENT_REGISTRY_URL|REGISTRY_IP|REGISTRY_PORT|REGISTRY_ENABLE_HTTPS|REGISTRY_VERIFY_CLIENT|REGISTRY_FORWARDED_ALLOW_IPS|REGISTRY_HEALTHCHECK_HOST|REGISTRY_HEALTHCHECK_CLIENT_CERT|REGISTRY_HEALTHCHECK_CLIENT_KEY|REGISTRY_CA_FILE|REGISTRY_CLIENT_CERT|REGISTRY_CLIENT_KEY|REGISTRY_REGISTRY_SIGN_ENABLED|REGISTRY_REGISTRY_PUBLIC_BASE_URL|REGISTRY_JWK_CERT_PATH|REGISTRY_JWK_PRIVATE_KEY_PATH|REGISTRY_JWK_PRIVATE_KEY_PASSWORD|REGISTRY_USE_VECTORDB|REGISTRY_SIGNATURE_VALIDATION_ENABLED|REGISTRY_AGENT_APPROVAL_ENABLED|REGISTRY_STARTUP_STRICT_IDENTITY|REGISTRY_OWNER_IDENTITY_MODE|REGISTRY_INTEGRATION_ENABLED|REGISTRY_INTEGRATION_AUTH_MODE|ORCH_IP|ORCH_PORT|ORCH_ENABLE_HTTPS|ORCH_VERIFY_CLIENT|ORCH_HEALTHCHECK_HOST|ORCH_HEALTHCHECK_CLIENT_CERT|ORCH_HEALTHCHECK_CLIENT_KEY|ORCH_CLIENT_VERIFY_SERVER|ORCH_EXTERNAL_AUTH_MODE|ORCH_PUBLIC_SCHEME|LLM_CONFIG_FILE)
                echo "[ERROR] ${role} runtime env overrides managed key: ${key}" >&2
                return 1
                ;;
        esac
    done
}
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    load_private_env REGISTRY "${CONFIG_VALUES[REGISTRY_RUNTIME_ENV_FILE]}" REGISTRY_PRIVATE
fi
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    load_private_env ORCH "${CONFIG_VALUES[ORCH_RUNTIME_ENV_FILE]}" ORCH_PRIVATE
fi

random_chars() {
    local alphabet="$1" wanted="$2" result="" chunk
    while [ "${#result}" -lt "$wanted" ]; do
        chunk="$(LC_ALL=C tr -dc "$alphabet" < /dev/urandom | head -c "$wanted" || true)"
        result+="$chunk"
    done
    printf '%s' "${result:0:wanted}"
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
validate_secret() {
    local key="$1" value="$2"
    # 8..256 characters: OC rejects a longer initial admin password
    # (orchestrate/server/security_preflight.py:65); the class quotas exceed the
    # two-of-four rule of both services' password_util and of the signing key.
    if [ "${#value}" -lt 8 ] || [ "${#value}" -gt 256 ] || [[ ! "$value" =~ [A-Z] ]] || [[ ! "$value" =~ [a-z] ]] || [[ ! "$value" =~ [0-9] ]]; then
        echo "[ERROR] ${key} must be 8-256 characters and contain uppercase, lowercase, and digits." >&2
        return 1
    fi
    if [[ ! "$value" =~ ^[[:print:]]+$ ]] || [[ "$value" =~ [[:space:]#\%\"\'\\] ]]; then
        echo "[ERROR] ${key} contains characters outside the runtime safe subset (no whitespace, #, %, quotes, or backslash)." >&2
        return 1
    fi
}

declare -A CONFIG_UPDATES=()
declare -A SECRET_VALUES=()
declare -A SECRET_ORIGINS=()
PROVIDED_SECRET=""
PROVIDED_SECRET_ORIGIN=""
provide_missing_secret() {
    local key="$1" candidate input
    candidate="$(generate_secret)" || return 1
    input="${candidate}"
    PROVIDED_SECRET_ORIGIN="generated"
    if [ "${NON_INTERACTIVE}" = "false" ]; then
        while true; do
            input=""
            read -r -s -p "Enter ${key} (hidden; Enter saves a generated random secret): " input < /dev/tty || input=""
            echo
            if [ -z "${input}" ]; then
                input="${candidate}"
                PROVIDED_SECRET_ORIGIN="generated"
            else
                PROVIDED_SECRET_ORIGIN="interactive"
            fi
            if validate_secret "${key}" "${input}"; then
                break
            fi
            echo "  [WARN] Re-enter ${key}, or press Enter to use the random default."
        done
    fi
    CONFIG_VALUES[$key]="${input}"
    CONFIG_ORIGINS[$key]="${PROVIDED_SECRET_ORIGIN}"
    CONFIG_UPDATES[$key]="${input}"
    PROVIDED_SECRET="${input}"
}
ensure_db_secret() {
    local key="$1"
    if [ -z "${CONFIG_VALUES[$key]}" ]; then
        if [ "${DATABASE_INTERNAL}" != "true" ]; then
            echo "[ERROR] ${key} is required. External SQL credentials must be supplied in config.env." >&2
            return 1
        fi
        provide_missing_secret "${key}" || return 1
    fi
    validate_secret "${key}" "${CONFIG_VALUES[$key]}"
    SECRET_VALUES[$key]="${CONFIG_VALUES[$key]}"
    SECRET_ORIGINS[$key]="${CONFIG_ORIGINS[$key]:-config}"
}
ensure_private_secret() {
    local key="$1" private_name="$2"
    local -n private_values="${private_name}"
    if [ -n "${CONFIG_VALUES[$key]}" ]; then
        if [ "${private_values[$key]+present}" = "present" ] && [ "${private_values[$key]}" != "${CONFIG_VALUES[$key]}" ]; then
            echo "[WARN] ${key} differs between config.env and private env; config.env wins."
        fi
        SECRET_VALUES[$key]="${CONFIG_VALUES[$key]}"
        SECRET_ORIGINS[$key]="config"
    elif [ -n "${private_values[$key]:-}" ]; then
        SECRET_VALUES[$key]="${private_values[$key]}"
        SECRET_ORIGINS[$key]="private"
        # Accepted private values join the stable config.env snapshot so a
        # later run cannot silently generate a different credential.
        CONFIG_VALUES[$key]="${private_values[$key]}"
        CONFIG_ORIGINS[$key]="private"
        CONFIG_UPDATES[$key]="${private_values[$key]}"
    elif [ "${DATABASE_INTERNAL}" = "true" ]; then
        provide_missing_secret "${key}" || return 1
        SECRET_VALUES[$key]="${PROVIDED_SECRET}"
        SECRET_ORIGINS[$key]="${PROVIDED_SECRET_ORIGIN}"
    else
        echo "[ERROR] ${key} is required in config.env or the service private env file." >&2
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
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    REGISTRY_PRIVATE[INTEGRATION_TOKEN_HMAC_KEY]="${SECRET_VALUES[INTEGRATION_TOKEN_HMAC_KEY]}"
    REGISTRY_PRIVATE[INTEGRATION_FINGERPRINT_KEY]="${SECRET_VALUES[INTEGRATION_FINGERPRINT_KEY]}"
fi
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    ORCH_PRIVATE[OC_ADMIN_INITIAL_PASSWORD]="${SECRET_VALUES[OC_ADMIN_INITIAL_PASSWORD]}"
    ORCH_PRIVATE[REGISTRY_ACCESS_TOKEN]="${SECRET_VALUES[REGISTRY_ACCESS_TOKEN]}"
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
            echo "[ERROR] Installing orchestration-center against an external registry-center in static_bearer mode requires that registry's INTEGRATION_TOKEN_HMAC_KEY and its REGISTRY_CREDENTIAL_FILE (${REGISTRY_CREDENTIAL_SOURCE}) in config.env: REGISTRY_ACCESS_TOKEN must be verified as provisioned before orchestration-center starts." >&2
            exit 1
        fi
    fi
elif [ "${INSTALL_REGISTRY}" = "true" ] && [ "${REGISTRY_AUTH_MODE}" = "static_bearer" ] && [ ! -f "${REGISTRY_CREDENTIAL_SOURCE}" ]; then
    if [ -n "${CONFIG_VALUES[REGISTRY_ACCESS_TOKEN]}" ]; then
        validate_secret REGISTRY_ACCESS_TOKEN "${CONFIG_VALUES[REGISTRY_ACCESS_TOKEN]}"
        SECRET_VALUES[REGISTRY_ACCESS_TOKEN]="${CONFIG_VALUES[REGISTRY_ACCESS_TOKEN]}"
        SECRET_ORIGINS[REGISTRY_ACCESS_TOKEN]="config"
    elif [ "${DATABASE_INTERNAL}" = "true" ]; then
        provide_missing_secret REGISTRY_ACCESS_TOKEN
        SECRET_VALUES[REGISTRY_ACCESS_TOKEN]="${PROVIDED_SECRET}"
        SECRET_ORIGINS[REGISTRY_ACCESS_TOKEN]="${PROVIDED_SECRET_ORIGIN}"
    else
        echo "[ERROR] Registry-only installation without ${REGISTRY_CREDENTIAL_SOURCE} needs REGISTRY_ACCESS_TOKEN in config.env: registry-center token identity requires at least one provisioned credential." >&2
        exit 1
    fi
    REGISTRY_ACCESS_TOKEN_VALUE="${SECRET_VALUES[REGISTRY_ACCESS_TOKEN]}"
fi

persist_config_updates() {
    [ "${#CONFIG_UPDATES[@]}" -eq 0 ] && return 0
    local tmp key line written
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
    echo "[CONFIG] Generated/accepted secrets persisted privately to ${CONFIG_FILE} (0600)."
}
persist_config_updates

# Runtime files use a deliberately small, literal KEY=VALUE subset. They are
# never sourced. Private values are merged first; computed managed values win.
# The same file feeds systemd's EnvironmentFile= parser, whose quoting,
# continuation and '%' specifier rules differ from this parser; the rejected
# characters (whitespace, '#', '%', quotes, backslash, non-printables) are
# exactly what those rules would reinterpret.
validate_runtime_value() {
    local key="$1" value="$2"
    if [[ ! "$value" =~ ^[[:print:]]*$ ]] || [[ "$value" =~ [[:space:]#\%\"\'\\] ]]; then
        echo "[ERROR] Runtime value ${key} contains whitespace, #, %, quotes, backslash, or non-printable characters." >&2
        echo "        Use the literal safe subset required for openan-runtime.env." >&2
        return 1
    fi
}

write_runtime_env() {
    local path="$1" private_name="$2" managed_name="$3"
    local -n private_values="${private_name}"
    local -n managed_values="${managed_name}"
    local -A merged=()
    local key tmp
    for key in "${!private_values[@]}"; do
        validate_runtime_value "$key" "${private_values[$key]}" || return 1
        merged[$key]="${private_values[$key]}"
    done
    for key in "${!managed_values[@]}"; do
        validate_runtime_value "$key" "${managed_values[$key]}" || return 1
        merged[$key]="${managed_values[$key]}"
    done
    mkdir -p "$(dirname "${path}")"
    chmod 700 "$(dirname "${path}")"
    tmp="$(mktemp "${path}.tmp.XXXXXX")"
    chmod 600 "$tmp"
    while IFS= read -r key; do
        [ -n "$key" ] && printf '%s=%s\n' "$key" "${merged[$key]}" >> "$tmp"
    done < <(printf '%s\n' "${!merged[@]}" | LC_ALL=C sort)
    chmod 600 "$tmp"
    mv -f "$tmp" "${path}"
    echo "  [OK] Wrote private runtime environment: ${path} (0600)"
}

# Inject secrets through the child's environment, never through external env(1)
# arguments where they would briefly appear in /proc/<pid>/cmdline or exec audit.
run_with_runtime_env() (
    local path="$1"
    shift
    declare -A RUNTIME_VALUES=()
    local key name
    [ -f "${path}" ] || { echo "[ERROR] Missing runtime environment: ${path}" >&2; return 1; }
    # Service-relevant namespaces come from the runtime file only, exactly as
    # with systemd's EnvironmentFile=: whatever the installer inherited
    # (a stray REGISTRY_*/PORT/PG* in the operator's shell) is dropped first.
    while IFS= read -r name; do
        case "${name}" in
            REGISTRY_*|ORCH_*|INTEGRATION_*|DB_*|OC_*|LLM_*|RETRIEVAL_*|PERSISTENCE_MODE|AGENT_REGISTRY_URL|PORT|MYSQL_*|POSTGRES_*|POSTGRESQL_*|PG_*|PGPASSWORD|PGHOST|PGPORT|PGUSER|PGDATABASE|PGSERVICE)
                unset "${name}" ;;
        esac
    done < <(compgen -A export)
    parse_env_file "${path}" RUNTIME_VALUES runtime
    for key in "${!RUNTIME_VALUES[@]}"; do
        validate_runtime_value "$key" "${RUNTIME_VALUES[$key]}"
        export "${key}=${RUNTIME_VALUES[$key]}"
    done
    exec "$@"
)

validate_sql_profile() {
    local service_root="$1" python_bin="$2"
    SERVICE_ROOT="${service_root}" DB_KIND="${DATABASE_TYPE}" "${python_bin}" - <<'PY'
import json
import os
from pathlib import Path

path = Path(os.environ["SERVICE_ROOT"]) / "etc" / "conf" / "db" / (os.environ["DB_KIND"] + ".json")
if not path.exists():
    print(f"  [INFO] Optional SQL profile is not generated; managed DB_* env is authoritative: {path}")
    raise SystemExit(0)
try:
    profile = json.loads(path.read_text(encoding="utf-8"))
except (OSError, ValueError) as exc:
    raise SystemExit(f"Invalid active SQL profile {path}: {exc}")
if not isinstance(profile, dict):
    raise SystemExit(f"Active SQL profile must contain a JSON object: {path}")
if "password" in profile:
    raise SystemExit(f"Literal passwords are forbidden in active SQL profile: {path}")
if "password_env" in profile and profile["password_env"] != "DB_PASSWORD":
    raise SystemExit(
        f"Active SQL profile {path} must omit password_env or set it to DB_PASSWORD; "
        f"found {profile['password_env']!r}"
    )
print(f"  [OK] Optional SQL profile uses the managed DB_PASSWORD channel: {path}")
PY
}

# Managed R6 values replace Phase 00's temporary env -u guard. Both persistence
# aliases are pinned to the same computed value so inherited aliases cannot
# silently select file storage or a different database flavor.
declare -A REGISTRY_MANAGED=(
    [PERSISTENCE_MODE]="${DATABASE_TYPE}"
    [REGISTRY_PERSISTENCE_MODE]="${DATABASE_TYPE}"
    [DB_HOST]="${DB_HOST}"
    [DB_PORT]="${DB_PORT}"
    [DB_NAME]="${REGISTRY_DB_NAME}"
    [DB_USERNAME]="${REGISTRY_DB_USERNAME}"
    [DB_PASSWORD]="${REGISTRY_DB_PASSWORD}"
    [REGISTRY_IP]="127.0.0.1"
    [REGISTRY_PORT]="5000"
    [REGISTRY_ENABLE_HTTPS]="${CONFIG_VALUES[REGISTRY_ENABLE_HTTPS]}"
    [REGISTRY_VERIFY_CLIENT]="${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]}"
    [REGISTRY_FORWARDED_ALLOW_IPS]="127.0.0.1"
    [REGISTRY_REGISTRY_SIGN_ENABLED]="${REGISTRY_SIGN_ENABLED}"
    [REGISTRY_REGISTRY_PUBLIC_BASE_URL]="${REGISTRY_PUBLIC_BASE_URL}"
    [REGISTRY_STARTUP_STRICT_IDENTITY]="true"
    [REGISTRY_OWNER_IDENTITY_MODE]="token"
    [REGISTRY_INTEGRATION_ENABLED]="false"
    [REGISTRY_INTEGRATION_AUTH_MODE]="${REGISTRY_AUTH_MODE}"
    [REGISTRY_JWK_CERT_PATH]="etc/sign_cert/sign.cer"
    [REGISTRY_JWK_PRIVATE_KEY_PATH]="etc/sign_cert/sign_key.pem"
    [REGISTRY_JWK_PRIVATE_KEY_PASSWORD]="etc/sign_cert/cert_pwd"
    [REGISTRY_USE_VECTORDB]="false"
    [REGISTRY_SIGNATURE_VALIDATION_ENABLED]="false"
    [REGISTRY_AGENT_APPROVAL_ENABLED]="false"
)
declare -A ORCH_MANAGED=()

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
            echo "[ERROR] ${config_key} must name an existing file: ${source_file}" >&2
            exit 1
        fi
        if [ ! "${source_file}" -ef "${target}" ]; then
            (umask 077; cp -f "${source_file}" "${target}")
        fi
        chmod 600 "${target}"
        echo "  [OK] ${label} models.yaml installed from ${source_file} (0600)."
    elif [ ! -f "${target}" ]; then
        if [ -f "${service_root}/etc/config/models.yaml.example" ]; then
            (umask 077; cp "${service_root}/etc/config/models.yaml.example" "${target}")
            echo "  [OK] ${label} models.yaml generated from the service's own template (chat placeholder, 0600)."
        else
            (umask 077; minimal_models_yaml > "${target}")
            echo "  [OK] ${label} models.yaml generated as a minimal chat placeholder (service template not found, 0600)."
        fi
        chmod 600 "${target}"
    else
        chmod 600 "${target}"
        echo "  [SKIP] ${label} models.yaml already exists; keeping it (set ${config_key} to replace it)."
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
        echo "[ERROR] ${label} models.yaml validation failed; refusing to start with a broken model file." >&2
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
    local target="${REGISTRY_DIR}/etc/conf/integration_credentials.conf"
    if [ "${REGISTRY_AUTH_MODE}" != "static_bearer" ]; then
        echo "  [SKIP] The static Bearer credential file is not used with REGISTRY_AUTH_MODE=${REGISTRY_AUTH_MODE}."
        return 0
    fi
    if [ ! -f "${REGISTRY_CREDENTIAL_SOURCE}" ]; then
        mkdir -p "${CONFIG_DIR}"
        credential_file_tool generate "${REGISTRY_DIR}/venv/bin/python" "${REGISTRY_CREDENTIAL_SOURCE}" \
            "${REGISTRY_HMAC_KEY}" "${REGISTRY_ACCESS_TOKEN_VALUE}"
    fi
    if [ ! "${REGISTRY_CREDENTIAL_SOURCE}" -ef "${target}" ]; then
        (umask 077; cp -f "${REGISTRY_CREDENTIAL_SOURCE}" "${target}")
    fi
    chmod 600 "${target}"
    echo "  [OK] Static Bearer credential file installed at ${target} (0600)."
}

# prepare_signing_bundle — stage etc/sign_cert (sign.cer / sign_key.pem /
# cert_pwd), which is separate from the TLS material in etc/ssl. Operator
# material (REGISTRY_SIGN_DIR) is always re-synced from its source; an empty
# REGISTRY_SIGN_DIR keeps an existing bundle and otherwise generates the local
# demonstration bundle with the service's own dataSigning generator. Existing
# material is never regenerated or overwritten.
prepare_signing_bundle() {
    local sign_dir="${REGISTRY_DIR}/etc/sign_cert" source_dir="" name mode
    if [ "${REGISTRY_SIGN_ENABLED}" != "true" ]; then
        echo "  [SKIP] AgentCard signing is disabled (REGISTRY_SIGN_ENABLED=false)."
        return 0
    fi
    mkdir -p "${sign_dir}"
    chmod 700 "${sign_dir}"
    if [ -n "${CONFIG_VALUES[REGISTRY_SIGN_DIR]}" ]; then
        source_dir="$(resolve_config_path "${CONFIG_VALUES[REGISTRY_SIGN_DIR]}")"
        if [ ! -d "${source_dir}" ]; then
            echo "[ERROR] REGISTRY_SIGN_DIR must name an existing directory: ${source_dir}" >&2
            exit 1
        fi
        source_dir="$(cd "${source_dir}" && pwd)"
        for name in sign.cer sign_key.pem cert_pwd; do
            if [ ! -f "${source_dir}/${name}" ]; then
                echo "[ERROR] Registry signing requires ${name} in ${source_dir}." >&2
                exit 1
            fi
            mode="$(stat -c '%a' "${source_dir}/${name}" 2>/dev/null || echo "")"
            if [[ "${mode}" =~ ^[0-7]+$ ]] && [ $((0${mode} & 077)) -ne 0 ]; then
                echo "  [WARN] ${source_dir}/${name} is group/other accessible; the installed copy is tightened to 0600."
            fi
            if [ ! "${source_dir}/${name}" -ef "${sign_dir}/${name}" ]; then
                (umask 077; cp -f "${source_dir}/${name}" "${sign_dir}/${name}")
            fi
            chmod 600 "${sign_dir}/${name}"
        done
        SIGNING_SOURCE="operator bundle ${source_dir}"
        echo "  [OK] Signing bundle installed from ${source_dir} (etc/sign_cert, 0600)."
        return 0
    fi
    if [ -f "${sign_dir}/sign.cer" ] || [ -f "${sign_dir}/sign_key.pem" ] || [ -f "${sign_dir}/cert_pwd" ] \
        || [ -f "${sign_dir}/server_RSA.cer" ] || [ -f "${sign_dir}/server_key_RSA.pem" ]; then
        for name in sign.cer sign_key.pem cert_pwd; do
            if [ ! -f "${sign_dir}/${name}" ]; then
                echo "[ERROR] Incomplete existing signing material in ${sign_dir} (missing ${name}). Existing material is never overwritten: move it away or set REGISTRY_SIGN_DIR." >&2
                exit 1
            fi
        done
        SIGNING_SOURCE="existing bundle etc/sign_cert"
        echo "  [SKIP] Existing signing bundle kept (etc/sign_cert)."
        return 0
    fi
    # The key password is generated, never prompted and never confirmed by a
    # weak-password fallback: validate_secret exceeds the complexity rule of
    # common/util/password_util.py, and it lives only in etc/sign_cert/cert_pwd.
    SIGN_KEY_PASSWORD="$(generate_secret)" || exit 1
    SIGN_DIR="${sign_dir}" SIGN_KEY_PASSWORD="${SIGN_KEY_PASSWORD}" "${REGISTRY_DIR}/venv/bin/python" - <<'PY' || exit 1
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
    echo "[CHECK] Verifying registry-center authentication readiness (identity=token, ${REGISTRY_AUTH_MODE})..."
    if ! (cd "${REGISTRY_DIR}" && run_with_runtime_env "${REGISTRY_DIR}/etc/conf/openan-runtime.env" \
        "${REGISTRY_DIR}/venv/bin/python" - <<'PY'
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
        echo "[ERROR] registry-center authentication is not ready; refusing to start it." >&2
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
        echo "[CHECK] AgentCard signing is off (REGISTRY_SIGN_ENABLED=false): no signer or JWKS acceptance applies."
        REGISTRY_SIGN_KID=""
        return 0
    fi
    echo "[CHECK] Verifying the actual registry-center signer, its JWS and the public key address..."
    if ! output="$(cd "${REGISTRY_DIR}" && run_with_runtime_env "${REGISTRY_DIR}/etc/conf/openan-runtime.env" \
        "${REGISTRY_DIR}/venv/bin/python" - <<'PY' 2>&1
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
        echo "[ERROR] Signing is enabled but the real registry-center signer could not be verified. A disabled-signer fallback is not accepted; refusing to install." >&2
        exit 1
    fi
    printf '%s\n' "${output}"
    REGISTRY_SIGN_KID="$(printf '%s\n' "${output}" | sed -n 's/^SIGNER_KID=//p')"
    if [ -z "${REGISTRY_SIGN_KID}" ]; then
        echo "[ERROR] Could not determine the signing key id." >&2
        exit 1
    fi
}

# verify_registry_jwks — the running service must publish the signer's key at
# GET /rest/v1/registry-center/keys (server.py:2065-2093); process liveness or
# the non-interactive check says nothing about that. An HTTPS listener is read
# with the same trust and probe identity as the local health probe.
verify_registry_jwks() {
    local attempt output
    if [ "${REGISTRY_SIGN_ENABLED}" != "true" ]; then
        echo "  [INFO] The JWKS endpoint is unavailable by design while signing is disabled."
        return 0
    fi
    for attempt in $(seq 1 15); do
        if output="$(REGISTRY_EXPECTED_KID="${REGISTRY_SIGN_KID}" REGISTRY_SCHEME="${REGISTRY_SCHEME}" \
            JWKS_CA_FILE="${REGISTRY_DIR}/etc/ssl/trust.cer" \
            JWKS_CLIENT_CERT="${REGISTRY_MANAGED[REGISTRY_HEALTHCHECK_CLIENT_CERT]:-}" \
            JWKS_CLIENT_KEY="${REGISTRY_MANAGED[REGISTRY_HEALTHCHECK_CLIENT_KEY]:-}" \
            "${REGISTRY_DIR}/venv/bin/python" - <<'PY' 2>&1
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
    echo "[ERROR] registry-center does not publish its signing key; consumers could not verify AgentCard signatures." >&2
    return 1
}

# verify_public_jwks — best effort through the public entry named by
# REGISTRY_PUBLIC_BASE_URL. A reachable endpoint that serves another key is an
# error; an address this host cannot reach is reported, not assumed broken.
verify_public_jwks() {
    local url="${REGISTRY_PUBLIC_BASE_URL%/}/rest/v1/registry-center/keys" body code
    [ -n "${REGISTRY_PUBLIC_BASE_URL}" ] && [ "${REGISTRY_SIGN_ENABLED}" = "true" ] || return 0
    # -k: the default public certificate is the installer's self-signed demo certificate.
    body="$(curl -sk -w '\n%{http_code}' --max-time 10 "${url}" 2>/dev/null || true)"
    code="${body##*$'\n'}"
    body="${body%$'\n'*}"
    if [ "${code}" != "200" ]; then
        echo "  [WARN] Public JWKS ${url} is not reachable from this host (HTTP ${code}); verify it from a consumer."
        return 0
    fi
    if ! printf '%s' "${body}" | REGISTRY_EXPECTED_KID="${REGISTRY_SIGN_KID}" "${REGISTRY_DIR}/venv/bin/python" -c '
import json, os, sys
try:
    keys = json.load(sys.stdin).get("keys", [])
except (ValueError, AttributeError):
    keys = []
if not any(isinstance(key, dict) and key.get("kid") == os.environ["REGISTRY_EXPECTED_KID"] for key in keys):
    raise SystemExit(1)
'; then
        echo "[ERROR] ${url} does not serve the registry-center signing key (kid ${REGISTRY_SIGN_KID})." >&2
        exit 1
    fi
    echo "  [OK] Public JWKS ${url} serves the active signing key."
}

# registry_health_ok <url> — GET /health of an external registry-center. HTTPS
# is probed with exactly the TLS options of orchestration-center's client
# (registry_tls_probe); plain HTTP checks the status with curl.
registry_health_ok() {
    local registry_url="$1" code
    case "${registry_url}" in
        https://*) registry_tls_probe "${registry_url}" 5 >/dev/null 2>&1 ;;
        *)
            code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${registry_url%/}/health" 2>/dev/null || true)"
            [ "${code}" = "200" ]
            ;;
    esac
}

# probe_external_registry <url> — reachability is a hard installation gate
# (review fix 27): an unreachable registry is refused before OC is configured.
# TLS verification follows ORCH_CLIENT_VERIFY_SERVER: true uses the configured
# REGISTRY_CLIENT_TLS_DIR CA or the host trust store, false skips verification
# explicitly (never implicitly).
probe_external_registry() {
    local registry_url="$1" insecure=() code
    if [ "${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}" = "false" ]; then
        echo "  [WARN] ORCH_CLIENT_VERIFY_SERVER=false: the registry-center TLS certificate is not verified."
        insecure=(-k)
    fi
    case "${registry_url}" in
        https://*)
            registry_tls_probe "${registry_url}" 10 || {
                echo "[ERROR] External registry-center is not reachable with the TLS options of orchestration-center at ${registry_url%/}/health." >&2
                echo "        Check AGENT_REGISTRY_URL and that the service is running. With ORCH_CLIENT_VERIFY_SERVER=true its" >&2
                echo "        certificate must chain to REGISTRY_CLIENT_TLS_DIR/trust.cer (when configured) or to this host's trust store;" >&2
                echo "        with REGISTRY_VERIFY_CLIENT=true the bundle must carry the client certificate that registry-center expects." >&2
                exit 1
            }
            ;;
        *)
            code="$(curl -s -o /dev/null -w '%{http_code}' ${insecure[@]+"${insecure[@]}"} \
                --max-time 10 "${registry_url%/}/health" 2>/dev/null || true)"
            if [ "${code}" != "200" ]; then
                echo "[ERROR] External registry-center is not reachable at ${registry_url%/}/health (HTTP ${code})." >&2
                echo "        Check AGENT_REGISTRY_URL and that the service is running; for HTTPS its certificate must chain to this host's trust store." >&2
                exit 1
            fi
            ;;
    esac
    echo "  [OK] External registry-center answered /health at ${registry_url%/}."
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
# Portal release pins, one SHA256 per tag (containerized/build/portal/
# build-portal-image.sh:66-70). A tag without an entry is refused (fail-closed,
# review fix 10): the warn-and-skip of build-portal-image.sh:161-163 is not
# reproduced, so a new PORTAL_VERSION never silently loses integrity protection.
# The pin is bound to the statically reviewed v1.0.0 dist (recon section 3:
# EventSource/SSE, no WebSocket); a version or digest change requires a re-check.
declare -A PORTAL_DIST_SHA256=(
    [v1.0.0]="b43d943f45328ba8008dcb4d60d105e9e934e5737d040a6d8634986c0e04f9f5"
)
PORTAL_RELEASE_BASE="https://github.com/project-openan/openan-portal/releases/download"
PORTAL_CACHE_DIR="${WORK_DIR}/vendor/portal"
FRONTEND_TYPE_EFFECTIVE=""   # portal | workflow-designer, after resolve_portal_media
FRONTEND_DEPLOYED=""         # summary text of the deployed web entry
PORTAL_DIST_DIR=""           # temporary unpack directory of the release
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
        echo "[ERROR] ${label} is not a readable X.509 certificate: ${certificate}" >&2
        exit 1
    fi
    list="${entries//$'\n'/, }"
    for identity in "$@"; do
        certificate_san_covers "${entries}" "${identity}" || missing="${missing} ${identity}"
    done
    if [ -z "${entries}" ] || [ -n "${missing}" ]; then
        echo "[ERROR] ${label} does not carry the required subjectAltName (deployment contract L130, compose README:101-106)." >&2
        echo "        Certificate:         ${certificate}" >&2
        echo "        Required DNS/IP SAN:${*:+ $*}" >&2
        echo "        Missing:              ${missing:- none by name, but the certificate has no SAN at all}" >&2
        echo "        Certificate SAN:      ${list:-none}" >&2
        echo "        A CommonName alone is not accepted; re-issue the certificate with these DNS/IP SANs." >&2
        exit 1
    fi
    echo "  [OK] ${label} SAN: ${list}"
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
            echo "[ERROR] ${label} requires ${name} in ${directory}." >&2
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
            echo "  [WARN] ${source} is group/other accessible; the installed copy is tightened to 0600."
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
    echo "  [OK] ${key}=${host} resolves to 127.0.0.1 on this host."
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
    ) || { echo "[ERROR] Self-signed serverAuth generation failed in ${ssl_dir}." >&2; exit 1; }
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
            echo "[ERROR] Incomplete existing client credential ${name}-client.cer/${name}-client.key in ${ssl_dir}. Existing files are never overwritten: move it away." >&2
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
        ) || { echo "[ERROR] Issuing the ${name} client certificate in ${ssl_dir} failed." >&2; exit 1; }
    fi
    chmod 600 "${cert}" "${key}"
    if ! openssl verify -CAfile "${ssl_dir}/trust.cer" "${cert}" >/dev/null 2>&1; then
        echo "[ERROR] ${cert} was not issued by ${ssl_dir}/trust.cer. Existing files are never overwritten: move the stale client credential away." >&2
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
        echo "  [SKIP] ${dns_name} TLS is off (${role}_ENABLE_HTTPS=false): no TLS material is generated or installed."
        if [ "${host}" != "127.0.0.1" ]; then
            echo "  [INFO] ${role}_HEALTHCHECK_HOST=${host} is not used while ${dns_name} is HTTP (configure.py:309)."
        fi
        return 0
    fi
    command -v openssl >/dev/null 2>&1 || { echo "[ERROR] openssl is required to validate the TLS material of ${dns_name}." >&2; exit 1; }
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
            echo "[ERROR] ${role}_TLS_DIR must name an existing directory: ${source_dir}" >&2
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
                    echo "[ERROR] Incomplete existing TLS material in ${ssl_dir} (missing ${name}). Existing raw, deployment and client files are never overwritten: move them away or set ${role}_TLS_DIR." >&2
                    exit 1
                fi
            done
            if [ "${verify}" = "true" ] && { [ ! -e "${ssl_dir}/probe-client.cer" ] || [ ! -e "${ssl_dir}/probe-client.key" ]; }; then
                # Issuing a missing client identity never overwrites existing files.
                issue_tls_client_certificate "${service_root}" "probe"
            fi
            tls_source="self-signed"
            echo "  [SKIP] Existing ${dns_name} TLS bundle kept (etc/ssl)."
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
                enc:v1:*) echo "[ERROR] CERT_PASSWORD must not start with the reserved config-cipher prefix enc:v1:." >&2; exit 1 ;;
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
    echo "  [OK] ${dns_name} TLS bundle ready in ${ssl_dir} (source: ${tls_source}; verify_client=${verify}${TLS_CRL:+; CRL=${TLS_CRL}})."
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
    local registry_url="$1" client_dir="${ORCHESTRATION_DIR}/etc/registry_tls" source_dir=""
    local need_trust=false need_client=false scheme
    REGISTRY_CA_FILE=""
    REGISTRY_CLIENT_CERT=""
    REGISTRY_CLIENT_KEY=""
    REGISTRY_CLIENT_TLS_SOURCE="none"
    scheme="${registry_url%%:*}"
    if [ "${scheme}" != "https" ]; then
        if [ "${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]}" = "true" ]; then
            echo "[ERROR] REGISTRY_VERIFY_CLIENT=true requires an HTTPS registry-center URL: ${registry_url}" >&2
            exit 1
        fi
        echo "  [SKIP] registry-center is reached over HTTP (${registry_url}): no client TLS material."
        return 0
    fi
    [ "${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}" = "true" ] && need_trust=true
    [ "${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]}" = "true" ] && need_client=true
    mkdir -p "${client_dir}"
    chmod 700 "${client_dir}"
    if [ -n "${CONFIG_VALUES[REGISTRY_CLIENT_TLS_DIR]}" ]; then
        source_dir="$(resolve_config_path "${CONFIG_VALUES[REGISTRY_CLIENT_TLS_DIR]}")"
        if [ ! -d "${source_dir}" ]; then
            echo "[ERROR] REGISTRY_CLIENT_TLS_DIR must name an existing directory: ${source_dir}" >&2
            exit 1
        fi
        source_dir="$(cd "${source_dir}" && pwd)"
        if [ "${need_trust}" != "true" ] && [ -f "${source_dir}/trust.cer" ]; then
            echo "[ERROR] ORCH_CLIENT_VERIFY_SERVER=false but REGISTRY_CLIENT_TLS_DIR still specifies a CA (${source_dir}/trust.cer)." >&2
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
            install_private_file "${REGISTRY_DIR}/etc/ssl/trust.cer" "${client_dir}/trust.cer"
        fi
        if [ "${need_client}" = "true" ]; then
            issue_tls_client_certificate "${REGISTRY_DIR}" "orchestration"
            install_private_file "${REGISTRY_DIR}/etc/ssl/orchestration-client.cer" "${client_dir}/client.cer"
            install_private_file "${REGISTRY_DIR}/etc/ssl/orchestration-client.key" "${client_dir}/client_key.pem"
        fi
        REGISTRY_CLIENT_TLS_SOURCE="issued from the local self-signed registry-center CA"
    elif [ "${need_trust}" = "true" ] || [ "${need_client}" = "true" ]; then
        echo "[ERROR] REGISTRY_CLIENT_TLS_DIR is required for registry TLS (configure.py:303-304): registry-center is HTTPS with ORCH_CLIENT_VERIFY_SERVER=${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]} and REGISTRY_VERIFY_CLIENT=${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]}," >&2
        echo "        but the client bundle is empty while the registry certificate is not a locally generated self-signed bundle (operator bundle or external registry-center)." >&2
        echo "        Provide trust.cer (server verification) and/or client.cer with client_key.pem (registry mTLS) in REGISTRY_CLIENT_TLS_DIR." >&2
        exit 1
    else
        echo "  [WARN] registry-center is HTTPS but orchestration-center neither verifies its certificate nor presents a client certificate (ORCH_CLIENT_VERIFY_SERVER=false, REGISTRY_VERIFY_CLIENT=false); REGISTRY_CA_FILE is not injected."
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
    echo "  [OK] orchestration-center -> registry-center TLS material ready in ${client_dir} (source: ${REGISTRY_CLIENT_TLS_SOURCE}; server verification=${need_trust}; client certificate=${need_client})."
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
        echo "  [SKIP] nginx -> ${dns_name}: HTTP backend, no proxy_ssl directive is rendered."
        return 0
    fi
    verify="${CONFIG_VALUES[BACKEND_VERIFY_SERVER]}"
    client="${CONFIG_VALUES[${role}_VERIFY_CLIENT]}"
    if [ -n "${CONFIG_VALUES[${role}_PROXY_TLS_DIR]}" ]; then
        source_dir="$(resolve_config_path "${CONFIG_VALUES[${role}_PROXY_TLS_DIR]}")"
        if [ ! -d "${source_dir}" ]; then
            echo "[ERROR] ${role}_PROXY_TLS_DIR must name an existing directory: ${source_dir}" >&2
            exit 1
        fi
        source_dir="$(cd "${source_dir}" && pwd)"
        bundle=true
        if [ "${verify}" = "true" ]; then
            tls_material "${source_dir}" "${role} proxy TLS" trust.cer
            trust="${source_dir}/trust.cer"
        elif [ -f "${source_dir}/trust.cer" ]; then
            echo "  [WARN] BACKEND_VERIFY_SERVER=false: trust.cer in ${source_dir} is not used; nginx does not verify the ${dns_name} certificate."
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
        echo "[ERROR] ${role}_PROXY_TLS_DIR is required for upstream CA verification (configure.py:88-90): BACKEND_VERIFY_SERVER=true with an HTTPS ${dns_name}." >&2
        exit 1
    elif [ "${client}" = "true" ]; then
        echo "[ERROR] ${role}_PROXY_TLS_DIR is required for proxy mTLS (configure.py:101-102): ${role}_VERIFY_CLIENT=true needs the nginx client certificate client.cer/client_key.pem." >&2
        exit 1
    else
        echo "  [WARN] nginx -> ${dns_name}: BACKEND_VERIFY_SERVER=false and ${role}_VERIFY_CLIENT=false; nginx neither verifies the ${dns_name} certificate nor presents a client certificate."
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
        echo "  [OK] nginx -> ${dns_name} TLS bundle installed in ${target} (source: ${proxy_source}; verify=${verify}; client certificate=$([ -n "${cert}" ] && echo yes || echo no); root, 0600)."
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
    command -v openssl >/dev/null 2>&1 || { echo "[ERROR] openssl is required for the public entry certificate." >&2; exit 1; }
    if [ -n "${CONFIG_VALUES[PUBLIC_TLS_DIR]}" ]; then
        source_dir="$(resolve_config_path "${CONFIG_VALUES[PUBLIC_TLS_DIR]}")"
        if [ ! -d "${source_dir}" ]; then
            echo "[ERROR] PUBLIC_TLS_DIR must name an existing directory: ${source_dir}" >&2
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
            echo "[ERROR] Incomplete existing public certificate in ${nginx_ssl_dir} (cert.pem and key.pem are both required). Existing files are never overwritten: move them away or set PUBLIC_TLS_DIR." >&2
            exit 1
        fi
        PUBLIC_TLS_SOURCE="existing certificate"
        echo "[SKIP] SSL certificate already exists at ${nginx_ssl_dir}"
        # An operator key installed by an earlier run keeps its password file.
        if [ -f "${nginx_ssl_dir}/cert_pwd" ]; then
            PUBLIC_TLS_BLOCK="${PUBLIC_TLS_BLOCK}
    ssl_password_file ${nginx_ssl_dir}/cert_pwd;"
        fi
        entries="$(certificate_san_entries "${nginx_ssl_dir}/cert.pem")" || entries=""
        if [ -z "${entries}" ]; then
            echo "  [WARN] The existing ${nginx_ssl_dir}/cert.pem has no subjectAltName; current browsers reject it. Move it away to regenerate a certificate with SANs, or set PUBLIC_TLS_DIR."
        elif [ -n "${base_host}" ] && ! certificate_san_covers "${entries}" "${base_host}"; then
            echo "  [WARN] The existing ${nginx_ssl_dir}/cert.pem does not name ${base_host} (REGISTRY_PUBLIC_BASE_URL); browsers on that address reject it."
        fi
    else
        for candidate in "$(hostname -s 2>/dev/null || true)" "$(hostname -f 2>/dev/null || true)" "${base_host}"; do
            if tls_host_is_name "${candidate}"; then san_dns="${san_dns},DNS:${candidate,,}"; fi
        done
        if [ -n "${PUBLIC_ACCESS_IP}" ]; then san_ip="${san_ip},IP:${PUBLIC_ACCESS_IP}"; fi
        if tls_host_is_ipv4 "${base_host}"; then san_ip="${san_ip},IP:${base_host}"; fi
        echo "[SSL] Generating self-signed SSL certificate..."
        run_sudo mkdir -p "${nginx_ssl_dir}"
        if ! run_sudo openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
            -keyout "${nginx_ssl_dir}/key.pem" -out "${nginx_ssl_dir}/cert.pem" \
            -subj "/CN=localhost" -addext "subjectAltName=${san_dns},${san_ip}" 2>/dev/null; then
            echo "[ERROR] Failed to generate SSL certificate." >&2
            exit 1
        fi
        if [ ! -f "${nginx_ssl_dir}/cert.pem" ] || [ ! -f "${nginx_ssl_dir}/key.pem" ]; then
            echo "[ERROR] Failed to generate SSL certificate." >&2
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
            echo "[WARN] ${NGINX_DEFAULT_BACKUP} already exists: ${NGINX_DEFAULT_SITE} is left in place and is not backed up again."
        fi
        return 0
    fi
    [ -e "${NGINX_DEFAULT_SITE}" ] || return 0
    run_sudo mkdir -p "$(dirname "${NGINX_DEFAULT_BACKUP}")"
    if run_sudo mv "${NGINX_DEFAULT_SITE}" "${NGINX_DEFAULT_BACKUP}"; then
        echo "[BACKUP] nginx default site moved to ${NGINX_DEFAULT_BACKUP}; uninstall.sh restores it."
    else
        echo "[WARN] Could not move ${NGINX_DEFAULT_SITE} away; remove it manually if it conflicts with the OpenAN entry."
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
        echo "[ERROR] ${source_dir} has no index.html; refusing to deploy an incomplete frontend." >&2
        exit 1
    fi
    run_sudo mkdir -p "${NGINX_WEBROOT}"
    run_sudo find "${NGINX_WEBROOT}" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
    run_sudo cp -r "${source_dir}/." "${NGINX_WEBROOT}/"
    run_sudo chmod -R 755 "${NGINX_WEBROOT}"
    echo "  [OK] Static assets deployed to ${NGINX_WEBROOT}/"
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
    PORTAL_DIST_DIR="$(mktemp -d "${WORK_DIR}/.portal-dist.XXXXXX")"
    PORTAL_DIST_ROOT=""
    if ! tar -xzf "${tarball}" -C "${PORTAL_DIST_DIR}"; then
        echo "        the release archive cannot be unpacked" >&2
        rm -rf "${PORTAL_DIST_DIR}"
        PORTAL_DIST_DIR=""
        return 1
    fi
    if ! PORTAL_DIST_ROOT="$(portal_stage_root "${PORTAL_DIST_DIR}" 2>&1)"; then
        echo "        ${PORTAL_DIST_ROOT}" >&2
        rm -rf "${PORTAL_DIST_DIR}"
        PORTAL_DIST_DIR=""
        return 1
    fi
    if [ ! -d "${PORTAL_DIST_ROOT}/plugins" ] || [ ! -d "${PORTAL_DIST_ROOT}/assets" ]; then
        echo "        the release has no plugins/ or assets/ directory next to index.html" >&2
        rm -rf "${PORTAL_DIST_DIR}"
        PORTAL_DIST_DIR=""
        return 1
    fi
}

# verify_portal_dist <file> <pin> — SHA256 of the release archive against its
# pin; a mismatch prints both digests.
verify_portal_dist() {
    local file="$1" pin="$2" actual
    command -v sha256sum >/dev/null 2>&1 || { echo "[ERROR] sha256sum (coreutils) is required to verify the portal release." >&2; exit 1; }
    actual="$(sha256sum "${file}" | awk '{print $1}')"
    if [ "${actual}" != "${pin}" ]; then
        echo "        expected ${pin}" >&2
        echo "        got      ${actual}" >&2
        return 1
    fi
}

# resolve_portal_media — decide the web entry and obtain the portal release
# (design sections 1.8 and 3.1). The release is downloaded once into
# <WORK_DIR>/vendor/portal/ and verified against the pin table on every use.
#   FRONTEND_TYPE=portal: a release that fails verification or has an
#     unexpected layout refuses the installation.
#   FRONTEND_TYPE=portal not set in config.env (the built-in default is
#     workflow-designer, so this is not reached by default): a release that
#     cannot be fetched degrades to workflow-designer with a warning
#     (deployment contract L189). Bytes that were downloaded but fail their
#     pin still refuse: that is corruption or tampering, not a release
#     without portal. A cached archive that no longer matches its pin is
#     discarded and fetched again, so a damaged cache alone is never
#     installed and never decides alone.
#   A tag without a SHA256 pin always refuses (fail-closed, review fix 10).
# Sets FRONTEND_TYPE_EFFECTIVE and, for the portal, PORTAL_DIST_DIR (temporary
# unpack directory) and PORTAL_DIST_ROOT (payload directory inside it).
resolve_portal_media() {
    local pin="" cache_file="" url="" explicit=false
    FRONTEND_TYPE_EFFECTIVE="${CONFIG_VALUES[FRONTEND_TYPE]}"
    PORTAL_DIST_DIR=""
    PORTAL_DIST_ROOT=""
    if [ "${INSTALL_ORCHESTRATION}" != "true" ] || [ "${FRONTEND_TYPE_EFFECTIVE}" != "portal" ]; then
        return 0
    fi
    [ "${CONFIG_ORIGINS[FRONTEND_TYPE]:-}" = "config" ] && explicit=true
    pin="${PORTAL_DIST_SHA256[${PORTAL_VERSION}]:-}"
    if ! [[ "${pin}" =~ ^[0-9a-f]{64}$ ]]; then
        echo "[ERROR] PORTAL_VERSION=${PORTAL_VERSION} has no SHA256 pin in install.sh (pinned: ${!PORTAL_DIST_SHA256[*]}). The portal release is refused: review the release, then add its digest to PORTAL_DIST_SHA256. No unverified portal dist is installed." >&2
        exit 1
    fi
    mkdir -p "${PORTAL_CACHE_DIR}"
    cache_file="${PORTAL_CACHE_DIR}/openan-portal-dist-${PORTAL_VERSION}.tar.gz"
    if [ -f "${cache_file}" ] && ! verify_portal_dist "${cache_file}" "${pin}" >/dev/null 2>&1; then
        echo "[WARN] Cached ${cache_file} does not match its SHA256 pin; it is downloaded again."
        rm -f "${cache_file}"
    fi
    if [ ! -f "${cache_file}" ]; then
        url="${PORTAL_RELEASE_BASE}/${PORTAL_VERSION}/openan-portal-dist.tar.gz"
        echo "[DOWNLOAD] openan-portal ${PORTAL_VERSION} release: ${url}"
        if ! curl -fSL --retry 3 -o "${cache_file}.part" "${url}"; then
            rm -f "${cache_file}.part"
            if [ "${explicit}" = "true" ]; then
                echo "[ERROR] FRONTEND_TYPE=portal is configured but the portal release could not be fetched: ${url}" >&2
                echo "        Check the network and the tag, or set FRONTEND_TYPE=workflow-designer." >&2
                exit 1
            fi
            FRONTEND_TYPE_EFFECTIVE="workflow-designer"
            echo "[WARN] The portal release could not be fetched; the web entry falls back to workflow-designer (deployment contract L189)."
            echo "       Set FRONTEND_TYPE=workflow-designer in config.env to make the fallback explicit."
            return 0
        fi
        mv -f "${cache_file}.part" "${cache_file}"
    fi
    echo "[VERIFY] portal dist ${cache_file} (PORTAL_VERSION=${PORTAL_VERSION})"
    if ! verify_portal_dist "${cache_file}" "${pin}"; then
        rm -f "${cache_file}"
        echo "[ERROR] The portal release ${cache_file} failed its SHA256 pin for ${PORTAL_VERSION}; refusing to install unverified media." >&2
        exit 1
    fi
    echo "  [OK] portal dist SHA256 verified (${pin})"
    if ! stage_portal_dist "${cache_file}"; then
        echo "[ERROR] The portal release for ${PORTAL_VERSION} is not a usable dist." >&2
        exit 1
    fi
}

# =============================================================================
# Data lifecycle (design sections 1.11 and 4). A default uninstall keeps
# etc/, data/ and log/ of each service and removes everything else; a re-run
# over such a tree restores the release around the retained directories and
# never replaces a retained file with a shipped template. PKI, data and SQL
# accounts are reused, not reset. This installer deploys; it does not upgrade.
# =============================================================================
INSTALL_STATE_FILE="${WORK_DIR}/.openan-install-state"

# installed_version <service_root> — the release tag recorded by the previous
# installation in <svc>/etc/conf/.openan-installed, or empty.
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
    echo "[REINSTALL] ${label}: retained runtime state found in ${service_root} (etc/, data/ and log/ are reused;"
    echo "            PKI, data and SQL accounts are not reset; this installer deploys, it does not upgrade)."
    if [ "${CONFIG_INPUT_SOURCE}" != "config" ]; then
        REINSTALL_WITHOUT_CONFIG="${REINSTALL_WITHOUT_CONFIG} ${label}"
    fi
}

# mark_installed <service_root> <version> — record that this tree carries
# runtime state. The marker lives in etc/conf/, which a default uninstall
# preserves, so uninstall.sh and the next installation find it.
mark_installed() {
    local service_root="$1" version="$2" marker
    marker="${service_root}/etc/conf/.openan-installed"
    mkdir -p "${service_root}/etc/conf"
    (umask 077; printf '# OpenAN binary installer marker: this tree carries runtime state (etc/, data/,\n# log/) that uninstall.sh preserves by default. Do not edit.\nversion=%s\n' "${version}" > "${marker}")
}

# source_version_of <service_root> <requested> — the tag the source tree on
# disk was fetched from, else the tag requested now.
source_version_of() {
    local recorded
    recorded="$(cat "$1/.source-version" 2>/dev/null || true)"
    printf '%s' "${recorded:-$2}"
}

# source_tree_present <service_root> — the release tree is there, not only the
# runtime directories a default uninstall leaves behind.
source_tree_present() {
    [ -f "$1/.source-version" ] || [ -f "$1/requirements.txt" ]
}

# merge_release_tree <staging-dir> <service_root> — move a freshly unpacked
# release into a directory that still holds runtime state (review fix 41-2,
# the retained names of design section 4.1). Existing etc/, data/ and log/
# files are never overwritten; every other release entry is added or replaces
# what is there, as a plain extraction would.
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
                        echo "[ERROR] The release ${name}/ could not be merged into the existing ${target} without overwriting files." >&2
                        return 1
                    fi
                    echo "  [KEEP] ${target}/: existing files kept, release files added."
                else
                    if ! mkdir -p "${target}" || ! (umask 077; cp -a "${entry}/." "${target}/"); then
                        echo "[ERROR] The release ${name}/ could not be restored into ${target}." >&2
                        return 1
                    fi
                fi
                ;;
            *)
                if [ -d "${entry}" ]; then
                    if ! mkdir -p "${target}" 2>/dev/null; then
                        echo "[ERROR] ${target} exists and is not a directory; move it away and re-run." >&2
                        return 1
                    fi
                    if ! (umask 077; cp -a "${entry}/." "${target}/"); then
                        echo "[ERROR] The release directory ${name} could not be restored into ${target}." >&2
                        return 1
                    fi
                else
                    if ! (umask 077; cp -a "${entry}" "${target}"); then
                        echo "[ERROR] The release file ${name} could not be restored into ${service_root}." >&2
                        return 1
                    fi
                fi
                ;;
        esac
    done < <(find "${staging}" -mindepth 1 -maxdepth 1 -print0)
    return 0
}

# fetch <curl arguments> — a download with retries. One failed attempt used to
# end the installation: on a slow or unstable link a transfer is often cut once
# (a reset connection, a timeout, an interrupted HTTP/2 stream) and succeeds on
# the next try. The portal release download below uses the same settings.
CURL_RETRY_FLAGS="--retry 3 --retry-delay 2 --retry-max-time 60 --connect-timeout 30"
if curl --help all 2>/dev/null | grep -q -- '--retry-all-errors'; then
    # curl 7.71 and newer: also retry transfers that were interrupted (curl
    # error 18), which the plain --retry does not cover.
    CURL_RETRY_FLAGS="${CURL_RETRY_FLAGS} --retry-all-errors"
fi
fetch() {
    curl -fsSL ${CURL_RETRY_FLAGS} "$@"
}

# fetch_release_tree <label> <service_root> <version> <url> — fresh
# installation: a clean directory receives the release.
fetch_release_tree() {
    local label="$1" service_root="$2" version="$3" url="$4" tmp_tar
    rm -rf "${service_root}"
    echo "[DOWNLOAD] ${label} release ${version}..."
    tmp_tar="$(mktemp "/tmp/${label}-XXXXXX.tar.gz")"
    if ! fetch "${url}" -o "${tmp_tar}"; then
        echo "  [ERROR] Failed to download ${label} release ${version} from:" >&2
        echo "          ${url}" >&2
        rm -f "${tmp_tar}"
        exit 1
    fi
    mkdir -p "${service_root}"
    tar -xzf "${tmp_tar}" -C "${service_root}" --strip-components=1
    rm -f "${tmp_tar}"
    echo "${version}" > "${service_root}/.source-version"
    echo "  [OK] ${label} ${version} downloaded and extracted."
}

# refetch_release_tree <label> <service_root> <version> <url> — the source
# tree is gone but runtime directories remain (after a default uninstall). The
# release is restored around them (retained-data reinstall, design section
# 1.11). The tag recorded by the installed tree wins over the requested one:
# this installer deploys, it does not upgrade (design section 0.4).
refetch_release_tree() {
    local label="$1" service_root="$2" version="$3" url="$4" tmp_tar staging installed
    installed="$(installed_version "${service_root}")"
    if [ -n "${installed}" ] && [ "${installed}" != "${version}" ]; then
        echo "[WARN] ${label} on disk is ${installed}, but ${version} was requested. The installed release is restored:"
        echo "       this installer deploys but does not upgrade retained data (deployment contract L9, L157)."
        version="${installed}"
        url="${url%/*}/${version}.tar.gz"
    fi
    echo "[DOWNLOAD] ${label} release ${version} (source tree restored around the existing runtime directories)..."
    tmp_tar="$(mktemp "/tmp/${label}-XXXXXX.tar.gz")"
    staging="$(mktemp -d "${WORK_DIR}/.${label}-release.XXXXXX")"
    if ! fetch "${url}" -o "${tmp_tar}"; then
        echo "  [ERROR] Failed to download ${label} release ${version} from:" >&2
        echo "          ${url}" >&2
        rm -f "${tmp_tar}"
        rm -rf "${staging}"
        exit 1
    fi
    if ! tar -xzf "${tmp_tar}" -C "${staging}" --strip-components=1; then
        echo "  [ERROR] The ${label} release archive could not be unpacked." >&2
        rm -f "${tmp_tar}"
        rm -rf "${staging}"
        exit 1
    fi
    rm -f "${tmp_tar}"
    if ! merge_release_tree "${staging}" "${service_root}"; then
        rm -rf "${staging}"
        echo "[ERROR] ${label} ${version} could not be restored around ${service_root}; the existing files were left as they are." >&2
        exit 1
    fi
    rm -rf "${staging}"
    echo "${version}" > "${service_root}/.source-version"
    echo "  [OK] ${label} ${version} source tree restored; existing runtime files were not overwritten."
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

# write_install_state — record for uninstall.sh (no secrets): which database
# this installation runs, where its data lives and whether this installation
# created it. Ownership is decided by the first installation: a cluster that
# existed before it is not owned and is neither stopped nor purged later.
write_install_state() {
    local tmp recorded_type recorded_preexisting preexisting=""
    if [ "${DATABASE_INTERNAL}" = "true" ]; then
        recorded_type="$(state_get DATABASE_TYPE)"
        recorded_preexisting="$(state_get DB_DATA_PREEXISTED)"
        if [ -n "${recorded_type}" ] && [ "${recorded_type}" = "${DATABASE_TYPE}" ] && [ -n "${recorded_preexisting}" ]; then
            preexisting="${recorded_preexisting}"
        else
            preexisting="${DB_DATA_EXISTED}"
        fi
    fi
    tmp="$(mktemp "${INSTALL_STATE_FILE}.tmp.XXXXXX")" || return 1
    chmod 600 "${tmp}"
    {
        echo "# Written by install.sh; read by uninstall.sh. Literal KEY=VALUE, no secrets."
        echo "DATABASE_TYPE=${DATABASE_TYPE}"
        echo "DATABASE_INTERNAL=${DATABASE_INTERNAL}"
        echo "DB_PORT=${DB_PORT}"
        echo "DB_DATA_DIR=${DB_DATA_DIR}"
        echo "DB_DATA_PREEXISTED=${preexisting}"
        echo "DB_MANAGED_BY=${DB_MANAGED_BY}"
        # Package repository configurations this installation created; only those are removed by --purge.
        echo "DB_REPOSITORIES_CREATED=${DB_REPOSITORIES_CREATED# }"
        echo "CONFIG_FILE=${CONFIG_FILE}"
        echo "REGISTRY_CREDENTIAL_FILE=${REGISTRY_CREDENTIAL_SOURCE}"
    } > "${tmp}"
    mv -f "${tmp}" "${INSTALL_STATE_FILE}"
}

# database_package_candidates — the packages the bundled database consists of.
# Keep in step with database_packages in uninstall.sh.
database_package_candidates() {
    if [ "${DATABASE_TYPE}" = "postgresql" ]; then
        printf '%s\n' postgresql-15 postgresql-client-15 postgresql-common postgresql-client-common \
            postgresql15-server postgresql15 postgresql-server postgresql
    else
        printf '%s\n' mysql-server mysql-community-server mysql-client mysql-community-client \
            mysql-community-server-core mysql-community-client-core mysql-community-client-plugins mysql-common
    fi
}

# rollback_failed_install <exit status> — EXIT trap. A failed installation must
# not leave the bundled database behind when this run created it: the next
# attempt in another directory would generate other passwords and could never
# connect to it. Only what this run created is removed. A database whose data
# or packages existed before the run (a reinstall) and an external database are
# never touched.
rollback_failed_install() {
    local rc="$1" pkg unit repo planned removal extra
    [ "${rc}" -ne 0 ] || return 0
    [ "${DB_CREATED_THIS_RUN:-false}" = "true" ] || return 0
    trap - EXIT
    set +e
    echo "" >&2
    echo "[ROLLBACK] The installation failed (exit status ${rc}). This run created the bundled ${DATABASE_TYPE} database;" >&2
    echo "           what it created is removed again so that the host is left as it was." >&2
    for unit in ${SYSTEMD_UNITS_STARTED:-}; do
        run_sudo systemctl disable --now "${unit}" >/dev/null 2>&1
    done
    if [ "${DATABASE_TYPE}" = "postgresql" ]; then
        for unit in postgresql@15-main postgresql-15 postgresql; do run_sudo systemctl stop "${unit}" >/dev/null 2>&1; done
    else
        for unit in mysqld mysql; do run_sudo systemctl stop "${unit}" >/dev/null 2>&1; done
    fi
    if [ -n "${DB_DATA_DIR}" ] && run_sudo rm -rf -- "${DB_DATA_DIR}"; then
        echo "  [OK]   Removed the data directory ${DB_DATA_DIR}" >&2
    fi
    if [ "${DB_PACKAGES_PREEXISTING}" = "false" ]; then
        planned="$(database_package_candidates)"
        for pkg in ${planned}; do
            removal="$(run_sudo apt-get -s purge "${pkg}" 2>/dev/null | sed -n '/will be REMOVED:/,/^[0-9]* upgraded/p' | grep -E '^[[:space:]]+[a-z0-9]' | sed -E 's/^[[:space:]]+//; s/[\[*].*//' | sort -u)"
            extra=""
            [ -n "${removal}" ] && extra="$(printf '%s\n' "${removal}" | comm -23 - <(printf '%s\n' "${planned}" | sort -u))"
            if [ -n "${extra}" ]; then
                echo "  [WARN] Kept package ${pkg}: removing it would also remove $(printf '%s' "${extra}" | tr '\n' ' ')" >&2
                continue
            fi
            if command -v apt-get >/dev/null 2>&1 && run_sudo env DEBIAN_FRONTEND=noninteractive apt-get purge -y "${pkg}" >/dev/null 2>&1; then
                echo "  [OK]   Removed package ${pkg}" >&2
            elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
                run_sudo "$(command -v dnf 2>/dev/null || command -v yum 2>/dev/null)" remove -y "${pkg}" >/dev/null 2>&1 && echo "  [OK]   Removed package ${pkg}" >&2
            fi
        done
        # With the packages gone, their directories are empty leftovers.
        if ! command -v dpkg >/dev/null 2>&1 || [ -z "$(dpkg -l 2>/dev/null | awk -v p="${DATABASE_TYPE}" '$1 ~ /^(ii|rc)/ && index($2, (p == "postgresql" ? "postgresql" : "mysql")) == 1 {print $2}')" ]; then
            if [ "${DATABASE_TYPE}" = "postgresql" ]; then
                for repo in /etc/postgresql /var/lib/postgresql /var/log/postgresql /var/run/postgresql; do run_sudo rm -rf -- "${repo}" 2>/dev/null; done
            else
                for repo in /etc/mysql /var/lib/mysql /var/log/mysql; do run_sudo rm -rf -- "${repo}" 2>/dev/null; done
            fi
        fi
    fi
    for repo in ${DB_REPOSITORIES_CREATED}; do
        case "${repo}" in
            pgdg) run_sudo rm -f /etc/apt/sources.list.d/pgdg.list /usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg ;;
            mysql) run_sudo rm -f /etc/apt/sources.list.d/mysql.list /usr/share/keyrings/mysql.gpg ;;
        esac
        echo "  [OK]   Removed the ${repo} package repository configuration" >&2
    done
    echo "[ROLLBACK] Done. Correct the cause and run ./install.sh again; the database is created anew." >&2
}
trap 'rollback_failed_install $?' EXIT

# registry_tls_probe <registry_url> <timeout> — GET /health the way
# orchestration-center's client connects (orchestrate/registry_client/client.py):
# the managed REGISTRY_CA_FILE / REGISTRY_CLIENT_CERT / REGISTRY_CLIENT_KEY and
# the private REGISTRY_CLIENT_KEY_PASSWORD, with ORCH_CLIENT_VERIFY_SERVER as
# the only switch for server verification. A CA together with disabled
# verification is refused exactly like the client does (client.py:60-61), and a
# client identity is loaded even when verification is off (client.py:62-69).
registry_tls_probe() {
    PROBE_REGISTRY_URL="$1" PROBE_TIMEOUT="$2" PROBE_VERIFY="${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}" \
    PROBE_CA_FILE="${REGISTRY_CA_FILE}" PROBE_CLIENT_CERT="${REGISTRY_CLIENT_CERT}" PROBE_CLIENT_KEY="${REGISTRY_CLIENT_KEY}" \
    PROBE_CLIENT_KEY_PASSWORD="${ORCH_PRIVATE[REGISTRY_CLIENT_KEY_PASSWORD]:-}" \
        "${ORCHESTRATION_DIR}/venv/bin/python" - <<'PY'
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
    print(f"  [ERROR] orchestration-center's TLS options were not accepted by registry-center at {url} ({type(exc).__name__}: {exc}).", file=sys.stderr)
    print("        Check the certificate chain and SAN against REGISTRY_CA_FILE, the client certificate against registry-center's trust.cer,", file=sys.stderr)
    print("        and REGISTRY_CLIENT_KEY_PASSWORD for an encrypted client key.", file=sys.stderr)
    raise SystemExit(1)
if status != 200:
    print(f"  [ERROR] registry-center answered HTTP {status} at {url}.", file=sys.stderr)
    raise SystemExit(1)
PY
}

# verify_orchestration_tls — the TLS validation orchestration-center performs
# before binding its port (orchestrate/start.py:222-226: CertValidator over the
# effective configuration), run out of process so a wrong key password, a
# mismatched key pair or a weak key fails the installation with its message.
verify_orchestration_tls() {
    echo "[CHECK] Verifying orchestration-center TLS material with the service's own validator..."
    (cd "${ORCHESTRATION_DIR}" && run_with_runtime_env "${ORCH_RUNTIME_ENV}" "${ORCHESTRATION_DIR}/venv/bin/python" - <<'PY'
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
    ) || { echo "[ERROR] orchestration-center rejected its TLS material; refusing to start it." >&2; exit 1; }
}

# wait_for_orchestration_https_ready — the service's own local probe
# (orchestrate/server/healthcheck.py) over the HTTPS listener: the certificate
# is verified against etc/ssl/trust.cer and an mTLS listener is entered with
# the probe-client identity from the managed env.
wait_for_orchestration_https_ready() {
    local attempt
    for attempt in $(seq 1 30); do
        if (cd "${ORCHESTRATION_DIR}" && run_with_runtime_env "${ORCH_RUNTIME_ENV}" \
            "${ORCHESTRATION_DIR}/venv/bin/python" -m orchestrate.server.healthcheck >/dev/null 2>&1); then
            echo "  [OK] orchestration-center /health is ready over HTTPS (verify_client=${CONFIG_VALUES[ORCH_VERIFY_CLIENT]})."
            return 0
        fi
        sleep 2
    done
    echo "[ERROR] orchestration-center did not answer /health over HTTPS within the startup timeout (probe host=${CONFIG_VALUES[ORCH_HEALTHCHECK_HOST]}, verify_client=${CONFIG_VALUES[ORCH_VERIFY_CLIENT]})." >&2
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
            echo "[ERROR] ${runtime_env} lacks the authentication key ${entry}: TLS switches must never add, drop or change authentication (deployment contract L79-88)." >&2
            exit 1
        fi
    done
    if [ "${role}" != "REGISTRY" ] && { ! grep -qE '^OC_ADMIN_INITIAL_PASSWORD=.+' "${runtime_env}" || ! grep -qE '^REGISTRY_ACCESS_TOKEN=.+' "${runtime_env}"; }; then
        echo "[ERROR] ${runtime_env} lacks the OC account or registry token credential: authentication stays in force in every TLS mode." >&2
        exit 1
    fi
}

# tls_summary — the rendered matrix, to compare with deployment contract L79-88.
tls_summary() {
    echo " TLS/mTLS matrix (peer verification never disables Token identity or OC accounts):"
    if [ "${REGISTRY_STARTED}" = "true" ]; then
        echo "   registry-center:       ${REGISTRY_SCHEME}; verifyClient=${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]}; TLS=${REGISTRY_TLS_SOURCE}; probe host=${CONFIG_VALUES[REGISTRY_HEALTHCHECK_HOST]}"
    fi
    if [ "${OC_STARTED}" = "true" ]; then
        echo "   orchestration-center:  ${ORCH_SCHEME}; verifyClient=${CONFIG_VALUES[ORCH_VERIFY_CLIENT]}; TLS=${ORCH_TLS_SOURCE}; probe host=${CONFIG_VALUES[ORCH_HEALTHCHECK_HOST]}"
        if [ "${OC_REGISTRY_URL%%:*}" = "https" ]; then
            echo "   OC -> registry-center: ORCH_CLIENT_VERIFY_SERVER=${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}; CA=${REGISTRY_CA_FILE:-not injected}; client certificate=${REGISTRY_CLIENT_CERT:-none} (${REGISTRY_CLIENT_TLS_SOURCE})"
        else
            echo "   OC -> registry-center: plain HTTP (${OC_REGISTRY_URL}); no peer verification applies"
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
        echo "  [INFO] systemd is not running: services start with nohup and must be restarted by re-running install.sh after a reboot."
        return 0
    fi
    if [ "$(id -u)" -ne 0 ] && ! command -v sudo >/dev/null 2>&1; then
        echo "  [WARN] Installing systemd units needs root and sudo is unavailable: services start with nohup and must be restarted by re-running install.sh after a reboot."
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
        echo "  [STOP] Stopping ${unit} so it restarts with the re-rendered configuration."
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
        echo "[WARN] The installation path contains whitespace, quotes, backslashes or '%', which cannot be rendered into a systemd unit; services start with nohup." >&2
        SERVICE_MANAGER="none"
    fi
    stop_owned_unit "${unit}" "${port}"
    require_service_port "${port}" "${label}"
    if [ "${SERVICE_MANAGER}" = "systemd" ]; then
        echo "[START] ${label} (systemd unit ${unit})..."
        deploy_service_unit "${unit}" "$(render_service_unit "${service_root}" "${module}" "${log_file}" "${db_unit}")"
        # systemd opens a StandardOutput=append: file as PID 1 before it switches
        # to User=: a file created that way is root-owned 0600 and neither the
        # service owner nor install.sh can read it later. An existing file is
        # only opened, so the installing user creates it first.
        if [ "$(id -u)" -ne 0 ] && [ ! -e "${log_file}" ]; then (umask 077; : > "${log_file}"); fi
        if ! run_sudo systemctl enable --now "${unit}" 2>&1; then
            echo "[ERROR] Failed to enable/start ${unit}." >&2
            exit 1
        fi
        STARTED_VIA="systemd"
        SYSTEMD_UNITS_STARTED="${SYSTEMD_UNITS_STARTED} ${unit}"
        SERVICE_PID="$(run_sudo systemctl show -p MainPID --value "${unit}" 2>/dev/null || true)"
        [ "${SERVICE_PID}" = "0" ] && SERVICE_PID=""
        echo "  Unit: ${unit} (enabled at boot, Restart=always; MainPID: ${SERVICE_PID:-pending})"
    else
        echo "[START] ${label} (nohup; restart by re-running install.sh after a reboot)..."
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
    tmp="$(mktemp "${WORK_DIR}/.${unit}.XXXXXX")"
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
        echo "  [INFO] Last log lines of ${log_file}:" >&2
        tail -n 40 "${log_file}" >&2 || true
    fi
}

# fail_service <unit> <log_file> — a service that was started but failed its
# acceptance is stopped again (fail closed: nothing half-accepted is left
# enabled or running), then its diagnostics are printed and the install ends.
fail_service() {
    print_service_diagnostics "$1" "$2"
    echo "[ERROR] ${1} did not pass acceptance; stopping it." >&2
    if [ "${STARTED_VIA:-}" = "systemd" ]; then
        run_sudo systemctl disable --now "$1" >/dev/null 2>&1 || true
    elif [ -n "${SERVICE_PID:-}" ] && kill -0 "${SERVICE_PID}" 2>/dev/null; then
        kill "${SERVICE_PID}" 2>/dev/null || true
    fi
    exit 1
}

# =============================================================================
# Version / source URL resolution (flag > config.env > built-in default)
# =============================================================================
REGISTRY_SOURCE_BASE="https://github.com/project-openan/registry-center/archive/refs/tags"
ORCHESTRATION_SOURCE_BASE="https://github.com/project-openan/orchestration-center/archive/refs/tags"

# =============================================================================
# Interactive prompt helpers (issue #40): validate-and-retry pattern shared
# with the containerized installers — re-prompt the failing field up to
# MAX_ATTEMPTS, then offer skip-or-abort.
# =============================================================================
MAX_ATTEMPTS=3

# ask_with_retry <label> <validate-fn> <reprompt-fn>
#   Runs validate-fn; on failure re-runs reprompt-fn + validate-fn up to
#   MAX_ATTEMPTS, then offers skip-or-abort.
ask_with_retry() {
    local label="$1" validate_fn="$2" reprompt_fn="$3"
    if $validate_fn; then
        return 0
    fi
    local attempt=1
    while [ "$attempt" -lt "$MAX_ATTEMPTS" ]; do
        echo "  [WARN] $label: validation failed (attempt $attempt/$MAX_ATTEMPTS). Re-prompting."
        $reprompt_fn
        if $validate_fn; then
            return 0
        fi
        attempt=$((attempt + 1))
    done
    echo "  [ERROR] $label still invalid after $MAX_ATTEMPTS attempts."
    if [ "${NON_INTERACTIVE}" = "true" ]; then
        echo "  [ERROR] Non-interactive mode cannot prompt for corrected input." >&2
        exit 1
    fi
    read -r -p "        Skip $label validation and continue anyway (not recommended)? [y/N]: " _skip_input < /dev/tty || _skip_input=""
    case "${_skip_input}" in
        [yY]|[yY][eE][sS])
            echo "  [WARN] Continuing with invalid $label."
            return 0
            ;;
        *)
            echo "  [ERROR] Aborting. Re-run the installer to start over."
            exit 1
            ;;
    esac
}

# --- Registry URL validator / re-prompter (issue #40) -----------------------
# The nginx routes carry scheme://host[:port][/base/path]: the historical
# /registry/ prefix location takes the base path in its proxy_pass URI, and
# the portal /api/registry gateway location (a regex location, where
# proxy_pass must not have a URI part) takes it in its rewrite. Credentials,
# query, fragment, '$', ';' and braces are rejected: nginx or the rewrite would
# reinterpret them.
validate_registry_url() {
    local rest hostport port
    if ! printf '%s' "${USER_REGISTRY_URL}" | grep -qE '^https?://(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9._~-]+)(:[0-9]{1,5})?(/[A-Za-z0-9._~/@-]*)?/?$'; then
        echo "  [ERROR] Registry URL must start with http:// or https:// (http(s)://host[:port][/base/path] without credentials, query or fragment): ${USER_REGISTRY_URL}"
        return 1
    fi
    rest="${USER_REGISTRY_URL#*://}"
    hostport="${rest%%/*}"
    case "${hostport}" in
        \[*\]:*) port="${hostport##*\]:}" ;;
        \[*\]) port="" ;;
        *:*) port="${hostport##*:}" ;;
        *) port="" ;;
    esac
    if [ -n "${port}" ] && { [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; }; then
        echo "  [ERROR] Registry URL port must be 1-65535: ${USER_REGISTRY_URL}"
        return 1
    fi
    return 0
}
reprompt_registry_url() {
    USER_REGISTRY_URL=""
    read -r -p "        Enter registry center URL [${DEFAULT_REGISTRY_URL}]: " USER_REGISTRY_URL < /dev/tty || USER_REGISTRY_URL=""
    USER_REGISTRY_URL="${USER_REGISTRY_URL:-${DEFAULT_REGISTRY_URL}}"
}

# Accept "v1.1.0" or "1.1.0" (plain numbers get the "v" prefix); pass custom tags through
normalize_tag() {
    case "$1" in
        v*) echo "$1" ;;
        [0-9]*) echo "v$1" ;;
        *) echo "$1" ;;
    esac
}

# Resolve "latest" to the newest published release tag (issue #60).
# Falls back to v1.0.0 with a warning when the GitHub API is unreachable
# (the script must work offline / behind firewalls without hard-failing).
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

# --- registry-center ---
REGISTRY_VERSION_SOURCE="default"
if [ "${CONFIG_ORIGINS[REGISTRY_VERSION]:-}" = "config" ]; then REGISTRY_VERSION_SOURCE="config"; fi
if [ -n "${REG_VERSION_FLAG}" ]; then REGISTRY_VERSION_SOURCE="flag"; fi
REGISTRY_VERSION="$(normalize_tag "${REG_VERSION_FLAG:-${CONFIG_VALUES[REGISTRY_VERSION]}}")"
if [ "$REGISTRY_VERSION" = "latest" ]; then
    REGISTRY_VERSION="$(resolve_latest_tag registry-center)"
    REGISTRY_VERSION_SOURCE="${REGISTRY_VERSION_SOURCE}-latest"
fi
REGISTRY_SOURCE_URL="${REGISTRY_SOURCE_BASE}/${REGISTRY_VERSION}.tar.gz"

# --- orchestration-center ---
ORCHESTRATION_VERSION_SOURCE="default"
if [ "${CONFIG_ORIGINS[ORCHESTRATION_VERSION]:-}" = "config" ]; then ORCHESTRATION_VERSION_SOURCE="config"; fi
if [ -n "${ORC_VERSION_FLAG}" ]; then ORCHESTRATION_VERSION_SOURCE="flag"; fi
ORCHESTRATION_VERSION="$(normalize_tag "${ORC_VERSION_FLAG:-${CONFIG_VALUES[ORCHESTRATION_VERSION]}}")"
if [ "$ORCHESTRATION_VERSION" = "latest" ]; then
    ORCHESTRATION_VERSION="$(resolve_latest_tag orchestration-center)"
    ORCHESTRATION_VERSION_SOURCE="${ORCHESTRATION_VERSION_SOURCE}-latest"
fi
ORCHESTRATION_SOURCE_URL="${ORCHESTRATION_SOURCE_BASE}/${ORCHESTRATION_VERSION}.tar.gz"

# --- openan-portal (the web entry; its version flag selects no component) ---
PORTAL_VERSION_SOURCE="default"
if [ "${CONFIG_ORIGINS[PORTAL_VERSION]:-}" = "config" ]; then PORTAL_VERSION_SOURCE="config"; fi
if [ -n "${PORTAL_VERSION_FLAG}" ]; then PORTAL_VERSION_SOURCE="flag"; fi
PORTAL_VERSION="$(normalize_tag "${PORTAL_VERSION_FLAG:-${CONFIG_VALUES[PORTAL_VERSION]}}")"
PORTAL_VERSION_PIN="${PORTAL_DIST_SHA256[${PORTAL_VERSION}]:-}"

echo "[MODE] Install targets:"
echo "       registry-center:       ${INSTALL_REGISTRY}"
echo "       orchestration-center:  ${INSTALL_ORCHESTRATION}"
echo "       agents sample:         ${START_SAMPLE}"
echo "       versions (flag > config.env > built-in default):"
echo "         registry-center:       ${REGISTRY_VERSION} (${REGISTRY_VERSION_SOURCE})"
echo "           ${REGISTRY_SOURCE_URL}"
echo "         orchestration-center:  ${ORCHESTRATION_VERSION} (${ORCHESTRATION_VERSION_SOURCE})"
echo "           ${ORCHESTRATION_SOURCE_URL}"
if [ "${CONFIG_VALUES[FRONTEND_TYPE]}" = "portal" ]; then
    echo "         openan-portal:         ${PORTAL_VERSION} (${PORTAL_VERSION_SOURCE}); dist SHA256 pin: ${PORTAL_VERSION_PIN:-none: a tag without a pin is refused}"
else
    echo "         openan-portal:         not deployed (FRONTEND_TYPE=${CONFIG_VALUES[FRONTEND_TYPE]}; PORTAL_VERSION applies only with FRONTEND_TYPE=portal)"
fi
echo ""

REGISTRY_DIR="${WORK_DIR}/registry-center"
ORCHESTRATION_DIR="${WORK_DIR}/orchestration-center"

# Retained-data reinstall signal (design section 1.11): the install marker of
# an existing tree together with the config.env it was installed with.
REINSTALL_DETECTED=false
REINSTALL_WITHOUT_CONFIG=""
if [ "${INSTALL_REGISTRY}" = "true" ]; then detect_reinstall "${REGISTRY_DIR}" registry-center; fi
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then detect_reinstall "${ORCHESTRATION_DIR}" orchestration-center; fi
if [ -n "${REINSTALL_WITHOUT_CONFIG}" ]; then
    echo "[WARN] Retained installation data found for${REINSTALL_WITHOUT_CONFIG}, but ${CONFIG_FILE} did not exist"
    echo "       when this run started. Secrets that were not entered at a prompt or taken from a private"
    echo "       env file have been generated anew and written to ${CONFIG_FILE}: those values do not match the"
    echo "       retained SQL accounts, the orchestration-center admin or the signing keys."
    if [ "${NON_INTERACTIVE}" = "true" ]; then
        # Nothing can supply the original secrets without a TTY: the retained
        # data could not be reused. Leave the tree as it was, including the
        # absence of config.env, and stop before anything else is touched.
        rm -f "${CONFIG_FILE}"
        echo "[ERROR] Non-interactive reinstall over retained data requires the original config.env." >&2
        echo "        Restore it (or pass --config <path>) and re-run; to start from scratch instead, run" >&2
        echo "        ./uninstall.sh --purge first. The config.env generated by this run was removed again." >&2
        exit 1
    fi
    echo "       If the original values were not just entered, stop with Ctrl+C, restore the original config.env"
    echo "       and re-run; the retained data cannot be reused with generated secrets."
fi

# Managed model-file locations (compose: home + "/etc/config/models.yaml").
REGISTRY_MANAGED[LLM_CONFIG_FILE]="${REGISTRY_DIR}/etc/config/models.yaml"
REGISTRY_RUNTIME_ENV="${REGISTRY_DIR}/etc/conf/openan-runtime.env"
ORCH_RUNTIME_ENV="${ORCHESTRATION_DIR}/etc/conf/openan-runtime.env"
# A bundled database is a system unit; the application units are only ordered
# after it (After=), never bound to its lifecycle.
DB_SYSTEMD_UNIT=""
if [ "${DATABASE_INTERNAL}" = "true" ]; then
    if [ "${DATABASE_TYPE}" = "postgresql" ]; then DB_SYSTEMD_UNIT="postgresql.service"; else DB_SYSTEMD_UNIT="mysqld.service"; fi
fi


if [ -z "${CERT_PASSWORD:-}" ]; then
    CERT_PASSWORD="$(generate_secret)"
    CERT_PASSWORD_SOURCE="generated"
else
    validate_secret CERT_PASSWORD "${CERT_PASSWORD}"
    CERT_PASSWORD_SOURCE="environment"
fi

# =============================================================================
# Python 3.12+ resolution functions
# Tries: existing python3.12/python3 → apt/dnf install → standalone download
# Supports: x86_64 & aarch64, Debian/Ubuntu & CentOS/RHEL/Rocky/Alma
# =============================================================================

PYTHON_CMD=""

# Check if a given Python command provides version >= 3.12.
# Echoes the version string on success; returns 1 on failure.
check_python_version() {
    local cmd="$1"
    local ver
    ver=$("$cmd" --version 2>&1 | awk '{print $2}') || return 1
    [ -n "$ver" ] || return 1
    local major minor
    major=$(echo "$ver" | cut -d. -f1)
    minor=$(echo "$ver" | cut -d. -f2)
    if [ "${major}" -eq 3 ] && [ "${minor}" -ge 12 ]; then
        echo "$ver"
        return 0
    fi
    return 1
}

# Run a command with sudo if not root, or directly if root.
run_sudo() {
    if [ "$(id -u)" -eq 0 ]; then
        if [ "${1:-}" = "-E" ]; then shift; fi
        "$@"
    else
        sudo "$@"
    fi
}

# Try to install Python 3.12 via apt (Debian/Ubuntu).
install_python_apt() {
    echo "  [TRY] Attempting apt install python3.12..."
    if [ "$(id -u)" -ne 0 ] && ! command -v sudo >/dev/null 2>&1; then
        echo "  [WARN] sudo not available, skipping apt install."
        return 1
    fi

    run_sudo apt-get update -qq 2>/dev/null || true
    run_sudo apt-get install -y -qq python3.12 python3.12-venv 2>/dev/null || true

    if command -v python3.12 >/dev/null 2>&1; then
        local ver
        ver=$(check_python_version python3.12 2>/dev/null) || true
        if [ -n "$ver" ]; then
            PYTHON_CMD="python3.12"
            echo "  [OK] Python $ver installed via apt"
            return 0
        fi
    fi

    # Try deadsnakes PPA (Ubuntu)
    if command -v add-apt-repository >/dev/null 2>&1; then
        echo "  [TRY] Adding deadsnakes PPA (Ubuntu)..."
        run_sudo add-apt-repository -y ppa:deadsnakes/ppa 2>/dev/null || true
        run_sudo apt-get update -qq 2>/dev/null || true
        run_sudo apt-get install -y -qq python3.12 python3.12-venv 2>/dev/null || true
        if command -v python3.12 >/dev/null 2>&1; then
            local ver2
            ver2=$(check_python_version python3.12 2>/dev/null) || true
            if [ -n "$ver2" ]; then
                PYTHON_CMD="python3.12"
                echo "  [OK] Python $ver2 installed via deadsnakes PPA"
                return 0
            fi
        fi
    fi

    echo "  [WARN] apt install did not provide Python 3.12."
    return 1
}

# Try to install Python 3.12 via dnf/yum (CentOS/RHEL/Rocky/Alma).
install_python_yum() {
    local pkg_mgr=""
    if command -v dnf >/dev/null 2>&1; then
        pkg_mgr="dnf"
    elif command -v yum >/dev/null 2>&1; then
        pkg_mgr="yum"
    else
        echo "  [WARN] Neither dnf nor yum found."
        return 1
    fi

    echo "  [TRY] Attempting $pkg_mgr install python3.12..."
    if [ "$(id -u)" -ne 0 ] && ! command -v sudo >/dev/null 2>&1; then
        echo "  [WARN] sudo not available, skipping $pkg_mgr install."
        return 1
    fi

    run_sudo "$pkg_mgr" install -y python3.12 2>/dev/null || true

    if command -v python3.12 >/dev/null 2>&1; then
        local ver
        ver=$(check_python_version python3.12 2>/dev/null) || true
        if [ -n "$ver" ]; then
            PYTHON_CMD="python3.12"
            echo "  [OK] Python $ver installed via $pkg_mgr"
            return 0
        fi
    fi

    # Try dnf module (RHEL 8/9)
    run_sudo "$pkg_mgr" module enable python3.12 2>/dev/null || true
    run_sudo "$pkg_mgr" install -y python3.12 2>/dev/null || true

    if command -v python3.12 >/dev/null 2>&1; then
        local ver2
        ver2=$(check_python_version python3.12 2>/dev/null) || true
        if [ -n "$ver2" ]; then
            PYTHON_CMD="python3.12"
            echo "  [OK] Python $ver2 installed via $pkg_mgr module"
            return 0
        fi
    fi

    echo "  [WARN] $pkg_mgr install did not provide Python 3.12."
    return 1
}

# Download a prebuilt standalone Python 3.12 (python-build-standalone project).
# Works on any Linux with glibc, regardless of distribution.
install_python_standalone() {
    local py_arch="$1"
    local INSTALL_DIR="${WORK_DIR}/.python3.12"

    command -v curl >/dev/null 2>&1 || { echo "  [ERROR] curl is required to download Python."; return 1; }
    command -v tar  >/dev/null 2>&1 || { echo "  [ERROR] tar is required to extract Python.";  return 1; }

    local API_URL="https://api.github.com/repos/indygreg/python-build-standalone/releases/latest"
    echo "  [DOWNLOAD] Fetching latest Python 3.12 standalone build for ${py_arch}..."

    local release_info
    release_info=$(curl -fsSL "$API_URL" 2>/dev/null) || {
        echo "  [ERROR] Failed to fetch release info from GitHub API."
        return 1
    }

    # Find the matching asset: cpython-3.12.*-<arch>-unknown-linux-gnu-install_only_stripped.tar.gz
    local asset_url
    asset_url=$(echo "$release_info" | grep '"browser_download_url"' | \
        grep 'cpython-3\.12\.' | \
        grep "${py_arch}-unknown-linux-gnu" | \
        grep 'install_only_stripped\.tar\.gz' | \
        head -1 | sed 's/.*"browser_download_url": *"//;s/".*//') || asset_url=""

    if [ -z "$asset_url" ]; then
        echo "  [ERROR] Could not find a Python 3.12 standalone build for ${py_arch}."
        return 1
    fi

    echo "  [DOWNLOAD] URL: $asset_url"
    local tmp_tar
    tmp_tar=$(mktemp /tmp/python-3.12-XXXXXX.tar.gz)
    if ! fetch "$asset_url" -o "$tmp_tar"; then
        echo "  [ERROR] Failed to download Python 3.12."
        rm -f "$tmp_tar"
        return 1
    fi

    rm -rf "$INSTALL_DIR"
    mkdir -p "$INSTALL_DIR"
    tar -xzf "$tmp_tar" -C "$INSTALL_DIR"
    rm -f "$tmp_tar"

    # The standalone build extracts to python/bin/python3.12
    local py_bin="${INSTALL_DIR}/python/bin/python3.12"
    if [ ! -f "$py_bin" ]; then
        py_bin="${INSTALL_DIR}/python/bin/python3"
    fi
    if [ ! -f "$py_bin" ]; then
        echo "  [ERROR] Python binary not found after extraction."
        return 1
    fi

    chmod +x "$py_bin"
    # Ensure python3 and python symlinks exist
    ln -sf "$py_bin" "${INSTALL_DIR}/python/bin/python3"
    ln -sf "$py_bin" "${INSTALL_DIR}/python/bin/python"

    # Add to PATH for this session
    export PATH="${INSTALL_DIR}/python/bin:${PATH}"
    PYTHON_CMD="$py_bin"

    local ver
    ver=$("$PYTHON_CMD" --version 2>&1 | awk '{print $2}')
    echo "  [OK] Python $ver installed (standalone)"
    echo "  [INFO] Location: ${INSTALL_DIR}/python"

    # Verify venv module works (required for later steps)
    if ! "$PYTHON_CMD" -m venv --help >/dev/null 2>&1; then
        echo "  [ERROR] venv module not available in standalone Python."
        return 1
    fi
}

# Main Python resolution: try existing → package manager → standalone download.
resolve_python() {
    # 1. Try python3.12
    if command -v python3.12 >/dev/null 2>&1; then
        local ver
        ver=$(check_python_version python3.12 2>/dev/null) || true
        if [ -n "$ver" ]; then
            PYTHON_CMD="python3.12"
            echo "  [OK] Python $ver (python3.12)"
            return 0
        fi
    fi

    # 2. Try python3
    if command -v python3 >/dev/null 2>&1; then
        local ver
        ver=$(check_python_version python3 2>/dev/null) || true
        if [ -n "$ver" ]; then
            PYTHON_CMD="python3"
            echo "  [OK] Python $ver (python3)"
            return 0
        fi
    fi

    # 3. Not found — attempt automatic installation
    echo "  [INFO] Python 3.12+ not found on this system."
    echo "         Will attempt automatic installation..."

    # Detect architecture
    local arch py_arch
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64)  py_arch="x86_64" ;;
        aarch64|arm64) py_arch="aarch64" ;;
        *)
            echo "[ERROR] Unsupported architecture: $arch"
            echo "        Please install Python 3.12+ manually."
            exit 1
            ;;
    esac

    # Detect distribution
    local distro="unknown"
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        case "${ID:-}" in
            debian|ubuntu) distro="debian" ;;
            centos|rhel|rocky|almalinux|fedora|amzn|openEuler|openeuler) distro="centos" ;;
            *)
                case "${ID_LIKE:-}" in
                    *debian*) distro="debian" ;;
                    *rhel*|*fedora*|*centos*) distro="centos" ;;
                esac
                ;;
        esac
    elif [ -f /etc/debian_version ]; then
        distro="debian"
    elif [ -f /etc/centos-release ] || [ -f /etc/redhat-release ]; then
        distro="centos"
    fi

    echo "  [INFO] Architecture: $py_arch, Distribution: $distro"

    # Try package manager first
    if [ "$distro" = "debian" ]; then
        install_python_apt || true
    elif [ "$distro" = "centos" ]; then
        install_python_yum || true
    fi

    if [ -n "$PYTHON_CMD" ]; then
        return 0
    fi

    # Fallback: download standalone Python (works on any distro with glibc)
    echo "  [INFO] Package manager install unavailable or failed."
    echo "         Downloading standalone Python 3.12 (python-build-standalone)..."
    install_python_standalone "$py_arch" || {
        echo "[ERROR] All Python installation methods failed."
        echo "        Please install Python 3.12+ manually from https://www.python.org/downloads/"
        exit 1
    }
}

# =============================================================================
# Node.js 20.19+ resolution functions
# Tries: existing node → apt/dnf install (with NodeSource fallback) → prebuilt binary
# Supports: x86_64 & aarch64, Debian/Ubuntu & CentOS/RHEL/Rocky/Alma
# =============================================================================

NODE_VERSION_TARGET="20.19.0"

# Check if a given Node.js command provides version >= 20.19.
# Echoes the version string on success; returns 1 on failure.
check_node_version() {
    local cmd="$1"
    local ver
    ver=$("$cmd" --version 2>&1 | sed 's/v//') || return 1
    [ -n "$ver" ] || return 1
    local major minor
    major=$(echo "$ver" | cut -d. -f1)
    minor=$(echo "$ver" | cut -d. -f2)
    if [ "${major}" -gt 20 ] || { [ "${major}" -eq 20 ] && [ "${minor}" -ge 19 ]; }; then
        echo "$ver"
        return 0
    fi
    return 1
}

# Ensure npm is available; if not, attempt to install via package manager.
# Returns 0 if npm is available, 1 otherwise.
ensure_npm() {
    local distro="$1"
    if command -v npm >/dev/null 2>&1; then
        echo "  [OK] npm $(npm --version 2>/dev/null)"
        return 0
    fi
    echo "  [WARN] npm not found. Attempting to install npm..."
    if [ "$distro" = "debian" ]; then
        run_sudo apt-get install -y -qq npm 2>/dev/null || true
    elif [ "$distro" = "centos" ]; then
        local pm=""
        command -v dnf >/dev/null 2>&1 && pm="dnf"
        command -v yum >/dev/null 2>&1 && [ -z "$pm" ] && pm="yum"
        [ -n "$pm" ] && run_sudo "$pm" install -y npm 2>/dev/null || true
    fi
    if command -v npm >/dev/null 2>&1; then
        echo "  [OK] npm $(npm --version 2>/dev/null)"
        return 0
    fi
    return 1
}

# Try to install Node.js via apt (Debian/Ubuntu).
# First tries default repos, then NodeSource setup_20.x as fallback.
install_node_apt() {
    echo "  [TRY] Attempting apt install nodejs npm..."
    if [ "$(id -u)" -ne 0 ] && ! command -v sudo >/dev/null 2>&1; then
        echo "  [WARN] sudo not available, skipping apt install."
        return 1
    fi

    # 1. Try default repos
    run_sudo apt-get update -qq 2>/dev/null || true
    run_sudo apt-get install -y -qq nodejs npm 2>/dev/null || true

    if command -v node >/dev/null 2>&1; then
        local ver
        ver=$(check_node_version node 2>/dev/null) || true
        if [ -n "$ver" ]; then
            echo "  [OK] Node.js $ver installed via apt"
            return 0
        fi
    fi

    # 2. Try NodeSource setup_20.x
    echo "  [TRY] Adding NodeSource repository for Node.js 20.x..."
    if [ "$(id -u)" -eq 0 ]; then
        curl -fsSL https://deb.nodesource.com/setup_20.x | bash - 2>/dev/null || true
    else
        curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash - 2>/dev/null || true
    fi
    run_sudo apt-get install -y -qq nodejs 2>/dev/null || true

    if command -v node >/dev/null 2>&1; then
        local ver2
        ver2=$(check_node_version node 2>/dev/null) || true
        if [ -n "$ver2" ]; then
            echo "  [OK] Node.js $ver2 installed via NodeSource"
            return 0
        fi
    fi

    echo "  [WARN] apt install did not provide Node.js 20.19+."
    return 1
}

# Try to install Node.js via dnf/yum (CentOS/RHEL/Rocky/Alma).
# First tries default repos, then NodeSource setup_20.x as fallback.
install_node_yum() {
    local pkg_mgr=""
    if command -v dnf >/dev/null 2>&1; then
        pkg_mgr="dnf"
    elif command -v yum >/dev/null 2>&1; then
        pkg_mgr="yum"
    else
        echo "  [WARN] Neither dnf nor yum found."
        return 1
    fi

    echo "  [TRY] Attempting $pkg_mgr install nodejs npm..."
    if [ "$(id -u)" -ne 0 ] && ! command -v sudo >/dev/null 2>&1; then
        echo "  [WARN] sudo not available, skipping $pkg_mgr install."
        return 1
    fi

    # 1. Try default repos
    run_sudo "$pkg_mgr" install -y nodejs npm 2>/dev/null || true

    if command -v node >/dev/null 2>&1; then
        local ver
        ver=$(check_node_version node 2>/dev/null) || true
        if [ -n "$ver" ]; then
            echo "  [OK] Node.js $ver installed via $pkg_mgr"
            return 0
        fi
    fi

    # 2. Try NodeSource setup_20.x
    echo "  [TRY] Adding NodeSource repository for Node.js 20.x..."
    if [ "$(id -u)" -eq 0 ]; then
        curl -fsSL https://rpm.nodesource.com/setup_20.x | bash - 2>/dev/null || true
    else
        curl -fsSL https://rpm.nodesource.com/setup_20.x | sudo -E bash - 2>/dev/null || true
    fi
    run_sudo "$pkg_mgr" install -y nodejs 2>/dev/null || true

    if command -v node >/dev/null 2>&1; then
        local ver2
        ver2=$(check_node_version node 2>/dev/null) || true
        if [ -n "$ver2" ]; then
            echo "  [OK] Node.js $ver2 installed via NodeSource"
            return 0
        fi
    fi

    echo "  [WARN] $pkg_mgr install did not provide Node.js 20.19+."
    return 1
}

# Download a prebuilt Node.js binary from nodejs.org.
# Works on any Linux with glibc, regardless of distribution.
install_node_prebuilt() {
    local node_arch="$1"
    local INSTALL_DIR="${WORK_DIR}/.node"

    command -v curl >/dev/null 2>&1 || { echo "  [ERROR] curl is required to download Node.js."; return 1; }
    command -v tar  >/dev/null 2>&1 || { echo "  [ERROR] tar is required to extract Node.js.";  return 1; }

    local download_url="https://nodejs.org/dist/v${NODE_VERSION_TARGET}/node-v${NODE_VERSION_TARGET}-linux-${node_arch}.tar.xz"

    echo "  [DOWNLOAD] Fetching Node.js v${NODE_VERSION_TARGET} prebuilt binary for ${node_arch}..."
    echo "  [DOWNLOAD] URL: $download_url"

    local tmp_tar
    tmp_tar=$(mktemp /tmp/node-XXXXXX.tar.xz)
    if ! fetch "$download_url" -o "$tmp_tar"; then
        echo "  [ERROR] Failed to download Node.js v${NODE_VERSION_TARGET}."
        rm -f "$tmp_tar"
        return 1
    fi

    rm -rf "$INSTALL_DIR"
    mkdir -p "$INSTALL_DIR"
    tar -xJf "$tmp_tar" -C "$INSTALL_DIR" --strip-components=1
    rm -f "$tmp_tar"

    local node_bin="${INSTALL_DIR}/bin/node"
    local npm_bin="${INSTALL_DIR}/bin/npm"

    if [ ! -f "$node_bin" ]; then
        echo "  [ERROR] Node.js binary not found after extraction."
        return 1
    fi

    chmod +x "$node_bin"
    [ -f "$npm_bin" ] && chmod +x "$npm_bin"

    # Add to PATH for this session
    export PATH="${INSTALL_DIR}/bin:${PATH}"

    local ver
    ver=$("$node_bin" --version 2>&1 | sed 's/v//')
    echo "  [OK] Node.js v${ver} installed (prebuilt)"
    echo "  [INFO] Location: ${INSTALL_DIR}"

    # Verify npm (bundled with prebuilt Node.js)
    if ! "$npm_bin" --version >/dev/null 2>&1; then
        echo "  [ERROR] npm not available in prebuilt Node.js."
        return 1
    fi
    echo "  [OK] npm $("$npm_bin" --version 2>/dev/null)"
}

# Main Node.js resolution: try existing → package manager → prebuilt download.
resolve_node() {
    # Detect architecture
    local arch node_arch
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64)  node_arch="x64" ;;
        aarch64|arm64) node_arch="arm64" ;;
        *)
            echo "[ERROR] Unsupported architecture: $arch"
            echo "        Please install Node.js 20.19+ manually."
            exit 1
            ;;
    esac

    # Detect distribution (inline, matching resolve_python pattern)
    local distro="unknown"
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        case "${ID:-}" in
            debian|ubuntu) distro="debian" ;;
            centos|rhel|rocky|almalinux|fedora|amzn|openEuler|openeuler) distro="centos" ;;
            *)
                case "${ID_LIKE:-}" in
                    *debian*) distro="debian" ;;
                    *rhel*|*fedora*|*centos*) distro="centos" ;;
                esac
                ;;
        esac
    elif [ -f /etc/debian_version ]; then
        distro="debian"
    elif [ -f /etc/centos-release ] || [ -f /etc/redhat-release ]; then
        distro="centos"
    fi

    # 1. Try existing node
    if command -v node >/dev/null 2>&1; then
        local ver
        ver=$(check_node_version node 2>/dev/null) || true
        if [ -n "$ver" ]; then
            echo "  [OK] Node.js v${ver}"
            ensure_npm "$distro" || {
                echo "  [ERROR] npm is not installed and could not be installed."
                echo "          Please install npm manually."
                exit 1
            }
            return 0
        else
            # Node exists but version < 20.19
            local existing_ver
            existing_ver=$(node --version 2>/dev/null | sed 's/v//')
            echo "  [INFO] Node.js v${existing_ver} found but 20.19+ required."
            echo "         Will attempt to install a compatible version locally..."
        fi
    else
        echo "  [INFO] Node.js not found on this system."
        echo "         Will attempt automatic installation..."
    fi

    echo "  [INFO] Architecture: $node_arch, Distribution: $distro"

    # 2. Try package manager
    if [ "$distro" = "debian" ]; then
        install_node_apt || true
    elif [ "$distro" = "centos" ]; then
        install_node_yum || true
    fi

    # Check if package manager succeeded
    if command -v node >/dev/null 2>&1; then
        local ver
        ver=$(check_node_version node 2>/dev/null) || true
        if [ -n "$ver" ]; then
            ensure_npm "$distro" || {
                echo "  [ERROR] npm is not installed and could not be installed."
                echo "          Please install npm manually."
                exit 1
            }
            return 0
        fi
    fi

    # 3. Fallback: download prebuilt Node.js (works on any distro with glibc)
    echo "  [INFO] Package manager install unavailable or did not provide Node.js 20.19+."
    echo "         Downloading prebuilt Node.js ${NODE_VERSION_TARGET} from nodejs.org..."
    install_node_prebuilt "$node_arch" || {
        echo "[ERROR] All Node.js installation methods failed."
        echo "        Please install Node.js 20.19+ manually from https://nodejs.org/"
        exit 1
    }
}

# =============================================================================
# Step 0: Verify prerequisites
# =============================================================================
echo "=========================================="
echo " Step 0: Verifying prerequisites"
echo "=========================================="

# Check Python 3.12+ (auto-install if not found)
resolve_python

# Check Node.js 20.19+ and npm (auto-install if not found, only needed for orchestration-center)
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    resolve_node
else
    echo "  [SKIP] Node.js/npm check skipped (not needed for registry-only install)."
fi

# Check curl and tar
command -v curl >/dev/null 2>&1 || { echo "[ERROR] curl is not installed."; exit 1; }
command -v tar >/dev/null 2>&1 || { echo "[ERROR] tar is not installed."; exit 1; }
command -v sha256sum >/dev/null 2>&1 || { echo "[ERROR] sha256sum (coreutils) is required to track configuration changes."; exit 1; }
echo "  [OK] curl, tar and sha256sum available"
echo ""

# -----------------------------------------------------------------------------
# Listener discovery and safe port handling.
# Never reintroduce free_port(): service ports fail closed instead of killing
# arbitrary processes. Only sample cleanup may kill, after OPENAN_PATTERNS match.
# Database processes are deliberately outside OPENAN_PATTERNS.
# -----------------------------------------------------------------------------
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
    if command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -q ":${port}\b"; then return 0; fi
    return 1
}

require_port_discovery() {
    if ! command -v ss >/dev/null 2>&1 && ! command -v lsof >/dev/null 2>&1 \
        && ! command -v fuser >/dev/null 2>&1; then
        echo "[ERROR] A listener-discovery tool (ss, lsof, or fuser) is required for fail-closed port checks." >&2
        exit 1
    fi
}
require_port_discovery

require_service_port() {
    local port="$1" label="$2" pids
    if port_in_use "$port"; then
        pids="$(find_pids_on_port "$port")"
        echo "[ERROR] ${label} port ${port} is already occupied; refusing to kill its listener." >&2
        if [ -n "$pids" ]; then
            echo "        Occupying PID(s): ${pids}" >&2
            ps -fp $pids >&2 2>/dev/null || true
        else
            ss -tlnp 2>/dev/null | grep ":${port}\b" >&2 || true
        fi
        exit 1
    fi
}

# require_nginx_port <port> — nginx is reloaded, not restarted, when it already
# runs (Step 4), so its own master process on the port is expected on a re-run.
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
        echo "  [INFO] nginx already listens on ${port}; its configuration will be reloaded."
    else
        require_service_port "${port}" "nginx"
    fi
}

# verify_nginx_entry — the public listener must be nginx serving the OpenAN
# entry: the OpenAN certificate on an HTTPS entry, the entry document on a
# plain HTTP one. A reload that could not bind the port would otherwise go
# unnoticed. PUBLIC_BIND names the probe address unless it is wildcard.
verify_nginx_entry() {
    local attempt served expected host code
    host="${PUBLIC_BIND}"
    [ "${host}" = "0.0.0.0" ] && host="127.0.0.1"
    if [ "${PUBLIC_ENABLE_HTTPS}" != "true" ]; then
        for attempt in $(seq 1 10); do
            code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${host}:${PUBLIC_PORT}/index.html" 2>/dev/null || true)"
            if [ "${code}" = "200" ]; then
                echo "  [OK] nginx serves the OpenAN entry document on http://${host}:${PUBLIC_PORT}."
                return 0
            fi
            sleep 1
        done
        echo "[ERROR] Port ${PUBLIC_PORT} does not serve the OpenAN entry document (answer: HTTP ${code:-none})." >&2
        echo "        Check 'sudo nginx -t' and the nginx error log; another server may own the port." >&2
        exit 1
    fi
    expected="$(run_sudo openssl x509 -in /etc/nginx/ssl/cert.pem -noout -fingerprint -sha256 2>/dev/null || true)"
    [ -n "${expected}" ] || return 0
    for attempt in $(seq 1 10); do
        served="$(echo | timeout 10 openssl s_client -connect "${host}:${PUBLIC_PORT}" 2>/dev/null \
            | openssl x509 -noout -fingerprint -sha256 2>/dev/null || true)"
        if [ "${served}" = "${expected}" ]; then
            echo "  [OK] nginx serves the OpenAN certificate on port ${PUBLIC_PORT}."
            return 0
        fi
        sleep 1
    done
    echo "[ERROR] Port ${PUBLIC_PORT} is not served by nginx with the OpenAN certificate (answer: ${served:-no TLS handshake})." >&2
    echo "        Check 'sudo nginx -t' and the nginx error log; another server may own the port." >&2
    exit 1
}

OPENAN_PATTERNS="agent_registry|orchestrate|samples"
cleanup_sample_port() {
    local port="$1" pids pid cmdline
    pids="$(find_pids_on_port "$port")"
    for pid in $pids; do
        cmdline="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
        if echo "$cmdline" | grep -qE "${OPENAN_PATTERNS}"; then
            echo "  [CLEAN] Stopping residual OpenAN sample PID ${pid} on port ${port}."
            kill "$pid" 2>/dev/null || true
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
        else
            echo "  [WARN] Port ${port} listener PID ${pid} is not an OpenAN sample; leaving it untouched."
        fi
    done
}

# -----------------------------------------------------------------------------
# Detect Linux distribution for package manager selection.
# Echoes "debian", "centos", or "unknown".
# -----------------------------------------------------------------------------
detect_distro() {
    local distro="unknown"
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        case "${ID:-}" in
            debian|ubuntu) distro="debian" ;;
            centos|rhel|rocky|almalinux|fedora|amzn|openEuler|openeuler) distro="centos" ;;
            *)
                case "${ID_LIKE:-}" in
                    *debian*) distro="debian" ;;
                    *rhel*|*fedora*|*centos*) distro="centos" ;;
                esac
                ;;
        esac
    elif [ -f /etc/debian_version ]; then
        distro="debian"
    elif [ -f /etc/centos-release ] || [ -f /etc/redhat-release ]; then
        distro="centos"
    fi
    echo "$distro"
}

# -----------------------------------------------------------------------------
# Find nginx binary path, checking PATH then common sbin locations.
# On Debian/CentOS, nginx installs to /usr/sbin which is not in non-root PATH.
# Echoes the binary path on success; returns 1 if not found.
# -----------------------------------------------------------------------------
find_nginx_binary() {
    local nginx_bin
    local dir
    # 1. Check PATH (works for root or if already in PATH)
    if nginx_bin=$(command -v nginx 2>/dev/null); then
        echo "$nginx_bin"
        return 0
    fi
    # 2. Check common sbin locations (Debian/CentOS install nginx to /usr/sbin)
    for dir in /usr/sbin /sbin; do
        if [ -x "${dir}/nginx" ]; then
            echo "${dir}/nginx"
            return 0
        fi
    done
    return 1
}

# -----------------------------------------------------------------------------
# Install nginx and openssl if not already present.
# Uses apt (Debian/Ubuntu) or dnf/yum (CentOS/RHEL/Rocky/Alma).
# -----------------------------------------------------------------------------
setup_nginx() {
    local need_nginx=false
    local need_openssl=false
    local nginx_bin=""

    if ! find_nginx_binary >/dev/null 2>&1; then
        need_nginx=true
    fi
    if ! command -v openssl >/dev/null 2>&1; then
        need_openssl=true
    fi

    if [ "$need_nginx" = "false" ] && [ "$need_openssl" = "false" ]; then
        nginx_bin=$(find_nginx_binary)
        echo "  [OK] nginx $("$nginx_bin" -v 2>&1 | awk '{print $3}')"
        echo "  [OK] openssl $(openssl version 2>/dev/null | awk '{print $2}')"
        return 0
    fi

    local distro
    distro=$(detect_distro)

    if [ "$distro" = "unknown" ]; then
        echo "  [ERROR] Cannot detect Linux distribution to install nginx."
        echo "          Please install nginx and openssl manually."
        exit 1
    fi

    if [ "$(id -u)" -ne 0 ] && ! command -v sudo >/dev/null 2>&1; then
        echo "  [ERROR] sudo is required but not available."
        echo "          Please install nginx and openssl manually."
        exit 1
    fi

    if [ "$distro" = "debian" ]; then
        echo "  [INFO] Installing nginx and openssl via apt..."
        run_sudo apt-get update -qq 2>/dev/null || true
        run_sudo apt-get install -y -qq nginx openssl 2>/dev/null || true
    elif [ "$distro" = "centos" ]; then
        local pkg_mgr=""
        if command -v dnf >/dev/null 2>&1; then
            pkg_mgr="dnf"
        elif command -v yum >/dev/null 2>&1; then
            pkg_mgr="yum"
        else
            echo "  [ERROR] Neither dnf nor yum found."
            echo "          Please install nginx and openssl manually."
            exit 1
        fi
        echo "  [INFO] Installing nginx and openssl via $pkg_mgr..."
        # Install EPEL for nginx on CentOS/RHEL
        run_sudo "$pkg_mgr" install -y epel-release 2>/dev/null || true
        run_sudo "$pkg_mgr" install -y nginx openssl 2>/dev/null || true
    fi

    # Verify installation
    if ! find_nginx_binary >/dev/null 2>&1; then
        echo "  [ERROR] nginx installation failed."
        echo "          Please install nginx manually."
        exit 1
    fi
    nginx_bin=$(find_nginx_binary)
    echo "  [OK] nginx $("$nginx_bin" -v 2>&1 | awk '{print $3}')"

    if ! command -v openssl >/dev/null 2>&1; then
        echo "  [WARN] openssl not found: it is required for the public entry certificate, for HTTPS backends and for every certificate SAN check."
    else
        echo "  [OK] openssl $(openssl version 2>/dev/null | awk '{print $2}')"
    fi
}

# =============================================================================
# Step 0.7: Internal/external PostgreSQL 15 or MySQL 8.4 resolution
# =============================================================================
DB_DATA_EXISTED=false
DB_DATA_DIR=""
DB_PID=""
DB_MANAGED_BY=""            # systemd:<unit> | pg_ctl:<data dir> | mysqld_safe:<pid file>; recorded for uninstall.sh
DB_LOCATION="external ${DB_HOST}:${DB_PORT}"
SELINUX_ADJUSTED=false
# What this run created on the host and would otherwise leave behind when it
# fails: the bundled database (data directory, packages, package repositories).
DB_CREATED_THIS_RUN=false
DB_PACKAGES_PREEXISTING=true
DB_REPOSITORIES_CREATED=""

require_database_root() {
    if [ "$(id -u)" -ne 0 ] && ! command -v sudo >/dev/null 2>&1; then
        echo "[ERROR] sudo/root is required for internal DB packages or the SELinux precheck." >&2
        echo "        Install PostgreSQL 15/MySQL 8.4 manually, use DATABASE_INTERNAL=false, or grant sudo." >&2
        exit 1
    fi
}

prepare_selinux() {
    local distro="$1"
    [ "$distro" = "centos" ] || return 0
    if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; then
        require_database_root
        if ! run_sudo setsebool -P httpd_can_network_connect on; then
            echo "[ERROR] SELinux is Enforcing; run: sudo setsebool -P httpd_can_network_connect on" >&2
            exit 1
        fi
        SELINUX_ADJUSTED=true
        echo "  [OK] SELinux httpd_can_network_connect=on (persistent)."
    fi
}

directory_nonempty() {
    [ -d "$1" ] && [ -n "$(run_sudo find "$1" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]
}

run_as_postgres() {
    if [ "$(id -u)" -eq 0 ]; then
        runuser -u postgres --preserve-environment -- "$@"
    else
        sudo -E -u postgres "$@"
    fi
}

snapshot_database_directory() {
    local distro="$1" candidate
    DB_DATA_EXISTED=false
    if [ "$DATABASE_TYPE" = "postgresql" ]; then
        DB_DATA_DIR="/var/lib/postgresql/15/main"
        [ "$distro" = "centos" ] && DB_DATA_DIR="/var/lib/pgsql/15/data"
        for candidate in /var/lib/postgresql/15/main /var/lib/pgsql/15/data; do
            if directory_nonempty "$candidate"; then DB_DATA_DIR="$candidate"; DB_DATA_EXISTED=true; break; fi
        done
    else
        DB_DATA_DIR="/var/lib/mysql"
        if directory_nonempty "$DB_DATA_DIR"; then DB_DATA_EXISTED=true; fi
    fi
    # This snapshot intentionally precedes every package installation. Package
    # scripts may initialize a data directory and must not change reuse semantics.
    if [ "$DB_DATA_EXISTED" = "false" ] && port_in_use "$DB_PORT"; then
        echo "[ERROR] Fresh ${DATABASE_TYPE} data directory but DB_PORT ${DB_PORT} is occupied." >&2
        echo "        Occupying PID(s): $(find_pids_on_port "$DB_PORT")" >&2
        exit 1
    fi
    echo "  [DB] Data snapshot: ${DB_DATA_DIR} (existing=${DB_DATA_EXISTED})."
}

setup_pgdg_apt() {
    local codename
    . /etc/os-release
    codename="${VERSION_CODENAME:-noble}"
    if [ ! -e /etc/apt/sources.list.d/pgdg.list ] && [ ! -e /usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg ]; then
        DB_REPOSITORIES_CREATED="${DB_REPOSITORIES_CREATED} pgdg"
    fi
    # Only brings the indexes for the tools up to date; a source left by an
    # earlier failed attempt must not stop the installer before it is repaired.
    run_sudo apt-get update -qq 2>/dev/null || true
    run_sudo apt-get install -y -qq curl ca-certificates gnupg
    run_sudo install -d -m 0755 /usr/share/postgresql-common/pgdg
    fetch https://www.postgresql.org/media/keys/ACCC4CF8.asc | run_sudo gpg --batch --yes --dearmor -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg
    # gpg --dearmor creates the keyring 0600; apt reads it as the unprivileged
    # _apt user and reports NO_PUBKEY for a key it cannot read.
    run_sudo chmod 0644 /usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg
    echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg] https://apt.postgresql.org/pub/repos/apt ${codename}-pgdg main" | run_sudo tee /etc/apt/sources.list.d/pgdg.list >/dev/null
    run_sudo apt-get update -qq
}

install_postgresql15() {
    local distro="$1" pm=""
    if command -v psql >/dev/null 2>&1 && psql --version 2>/dev/null | grep -qE 'psql \(PostgreSQL\) 15\.' && [ "$DB_DATA_EXISTED" = "true" ]; then
        echo "  [OK] Reusing existing PostgreSQL 15 installation."
        return 0
    fi
    if [ "$distro" = "debian" ]; then
        . /etc/os-release
        if [ "${ID:-}" = "ubuntu" ]; then
            setup_pgdg_apt
            run_sudo apt-get install -y postgresql-15 postgresql-client-15
        else
            if ! run_sudo apt-get install -y postgresql-15 postgresql-client-15; then
                setup_pgdg_apt
                run_sudo apt-get install -y postgresql-15 postgresql-client-15
            fi
        fi
    elif [ "$distro" = "centos" ]; then
        if command -v dnf >/dev/null 2>&1; then pm="dnf"; elif command -v yum >/dev/null 2>&1; then pm="yum"; fi
        [ -n "$pm" ] || { echo "[ERROR] dnf/yum is required for PostgreSQL 15." >&2; exit 1; }
        if ! run_sudo "$pm" module enable -y postgresql:15 || ! run_sudo "$pm" install -y postgresql-server postgresql; then
            local el_major arch
            el_major="$(. /etc/os-release; echo "${VERSION_ID%%.*}")"
            arch="$(uname -m)"
            run_sudo "$pm" install -y "https://download.postgresql.org/pub/repos/yum/reporpms/EL-${el_major}-${arch}/pgdg-redhat-repo-latest.noarch.rpm"
            run_sudo "$pm" -qy module disable postgresql || true
            run_sudo "$pm" install -y postgresql15-server postgresql15
        fi
        [ -d /usr/pgsql-15/bin ] && export PATH="/usr/pgsql-15/bin:${PATH}"
    else
        echo "[ERROR] Unsupported distribution for PostgreSQL 15." >&2
        exit 1
    fi
    if ! command -v psql >/dev/null 2>&1 || ! psql --version 2>/dev/null | grep -qE 'psql \(PostgreSQL\) 15\.'; then
        echo "[ERROR] PostgreSQL client version must be 15.x; found: $(psql --version 2>/dev/null || echo missing)." >&2
        exit 1
    fi
}

install_mysql84() {
    local distro="$1" pm=""
    if command -v mysqld >/dev/null 2>&1 && mysqld --version 2>/dev/null | grep -q 'Ver 8\.4\.' && [ "$DB_DATA_EXISTED" = "true" ]; then
        echo "  [OK] Reusing existing MySQL 8.4 installation."
        return 0
    fi
    if [ "$distro" = "debian" ]; then
        . /etc/os-release
        if [ ! -e /etc/apt/sources.list.d/mysql.list ] && [ ! -e /usr/share/keyrings/mysql.gpg ]; then
            DB_REPOSITORIES_CREATED="${DB_REPOSITORIES_CREATED} mysql"
        fi
        # This first refresh only brings the indexes for the tools up to date. It
        # may fail when an earlier attempt left a MySQL source behind that apt
        # cannot verify yet; the source is written again below and the second
        # refresh must then succeed.
        run_sudo apt-get update -qq 2>/dev/null || true
        run_sudo apt-get install -y -qq curl ca-certificates gnupg lsb-release
        # RPM-GPG-KEY-mysql-2025 is the repository key with its validity extended
        # to 2027; the 2023 file is the same key after it expired and apt rejects
        # signatures of an expired key.
        fetch https://repo.mysql.com/RPM-GPG-KEY-mysql-2025 | run_sudo gpg --batch --yes --dearmor -o /usr/share/keyrings/mysql.gpg
        # gpg --dearmor creates the keyring 0600; apt reads it as the unprivileged
        # _apt user and reports NO_PUBKEY for a key it cannot read.
        run_sudo chmod 0644 /usr/share/keyrings/mysql.gpg
        echo "deb [signed-by=/usr/share/keyrings/mysql.gpg] https://repo.mysql.com/apt/${ID}/ ${VERSION_CODENAME} mysql-8.4-lts mysql-tools" | run_sudo tee /etc/apt/sources.list.d/mysql.list >/dev/null
        run_sudo apt-get update -qq
        run_sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y mysql-server mysql-client
    elif [ "$distro" = "centos" ]; then
        if command -v dnf >/dev/null 2>&1; then pm="dnf"; elif command -v yum >/dev/null 2>&1; then pm="yum"; fi
        [ -n "$pm" ] || { echo "[ERROR] dnf/yum is required for MySQL 8.4." >&2; exit 1; }
        # Always select the LTS stream explicitly; installing a default 8.0 stream
        # first and rejecting it afterwards would be a wasteful, unsafe fallback.
        run_sudo "$pm" module enable -y mysql:8.4
        run_sudo "$pm" install -y mysql-server
    else
        echo "[ERROR] Unsupported distribution for MySQL 8.4." >&2
        exit 1
    fi
    if ! command -v mysqld >/dev/null 2>&1 && [ -x /usr/sbin/mysqld ]; then export PATH="/usr/sbin:${PATH}"; fi
    if ! command -v mysqld >/dev/null 2>&1 || ! mysqld --version 2>/dev/null | grep -q 'Ver 8\.4\.' || mysqld --version 2>/dev/null | grep -qi MariaDB; then
        echo "[ERROR] Oracle MySQL server 8.4.x is required (MariaDB is not accepted)." >&2
        echo "        Found: $(mysqld --version 2>/dev/null || echo missing)." >&2
        exit 1
    fi
}

start_postgresql15() {
    local pg_bin="" pg_conf="" started=false unit
    for candidate in /usr/lib/postgresql/15/bin /usr/pgsql-15/bin; do [ -x "$candidate/pg_ctl" ] && pg_bin="$candidate"; done
    # The data directory is 0700 and owned by postgres: as the installing user
    # the file tests below cannot look inside it, so they run through sudo.
    # On Debian/Ubuntu the postgresql-15 package has already created and
    # started 15/main when the fresh install returns; the test must see it.
    if [ "$DB_DATA_EXISTED" = "false" ] && ! run_sudo test -s "$DB_DATA_DIR/PG_VERSION"; then
        if command -v pg_createcluster >/dev/null 2>&1; then
            run_sudo pg_createcluster 15 main
        elif command -v postgresql-setup >/dev/null 2>&1; then
            run_sudo postgresql-setup --initdb
        elif [ -x /usr/pgsql-15/bin/postgresql-15-setup ]; then
            run_sudo /usr/pgsql-15/bin/postgresql-15-setup initdb
        else
            run_as_postgres "$pg_bin/initdb" -D "$DB_DATA_DIR"
        fi
    fi
    if [ "$DB_DATA_EXISTED" = "false" ] && [ "$DB_PORT" != "5432" ]; then
        if [ -f /etc/postgresql/15/main/postgresql.conf ]; then pg_conf="/etc/postgresql/15/main/postgresql.conf"; else pg_conf="$DB_DATA_DIR/postgresql.conf"; fi
        printf '\n# OpenAN selected port\nport = %s\n' "$DB_PORT" | run_sudo tee -a "$pg_conf" >/dev/null
    fi
    if command -v systemctl >/dev/null 2>&1 && systemctl --version >/dev/null 2>&1; then
        for unit in postgresql postgresql@15-main postgresql-15; do
            if run_sudo systemctl enable --now "$unit" >/dev/null 2>&1; then
                if [ "$DB_DATA_EXISTED" = "false" ] && [ "$DB_PORT" != "5432" ]; then
                    run_sudo systemctl restart "$unit"
                fi
                DB_LOCATION="systemd:${unit} ${DB_HOST}:${DB_PORT}"
                DB_MANAGED_BY="systemd:${unit}"
                started=true
                break
            fi
        done
    fi
    if [ "$started" = "false" ]; then
        [ -n "$pg_bin" ] || { echo "[ERROR] pg_ctl not found for non-systemd PostgreSQL startup." >&2; exit 1; }
        if ! port_in_use "$DB_PORT"; then
            run_as_postgres "$pg_bin/pg_ctl" -w -D "$DB_DATA_DIR" -l "$DB_DATA_DIR/openan-postgresql.log" -o "-p ${DB_PORT}" start
        fi
        if run_sudo test -f "$DB_DATA_DIR/postmaster.pid"; then DB_PID="$(run_sudo head -n 1 "$DB_DATA_DIR/postmaster.pid")"; fi
        DB_LOCATION="pg_ctl ${DB_HOST}:${DB_PORT}"
        DB_MANAGED_BY="pg_ctl:${DB_DATA_DIR}"
    fi
}

start_mysql84() {
    local started=false unit mysqld_safe_bin
    if [ "$DB_DATA_EXISTED" = "false" ] && ! run_sudo test -d "$DB_DATA_DIR/mysql"; then
        run_sudo mkdir -p "$DB_DATA_DIR"
        run_sudo chown mysql:mysql "$DB_DATA_DIR"
        run_sudo mysqld --initialize-insecure --user=mysql --datadir="$DB_DATA_DIR"
    fi
    if [ "$DB_DATA_EXISTED" = "false" ] && [ "$DB_PORT" != "3306" ]; then
        local port_tmp
        port_tmp="$(mktemp)"
        printf '[mysqld]\nport=%s\n' "$DB_PORT" > "$port_tmp"
        if [ -d /etc/my.cnf.d ]; then
            run_sudo install -m 0600 "$port_tmp" /etc/my.cnf.d/openan-port.cnf
        else
            run_sudo mkdir -p /etc/mysql/conf.d
            run_sudo install -m 0600 "$port_tmp" /etc/mysql/conf.d/openan-port.cnf
        fi
        rm -f "$port_tmp"
    fi
    if command -v systemctl >/dev/null 2>&1 && systemctl --version >/dev/null 2>&1; then
        for unit in mysqld mysql; do
            if run_sudo systemctl enable --now "$unit" >/dev/null 2>&1; then
                if [ "$DB_DATA_EXISTED" = "false" ] && [ "$DB_PORT" != "3306" ]; then
                    run_sudo systemctl restart "$unit"
                fi
                DB_LOCATION="systemd:${unit} ${DB_HOST}:${DB_PORT}"
                DB_MANAGED_BY="systemd:${unit}"
                started=true
                break
            fi
        done
    fi
    if [ "$started" = "false" ]; then
        mysqld_safe_bin="$(command -v mysqld_safe || true)"
        [ -n "$mysqld_safe_bin" ] || { echo "[ERROR] mysqld_safe not found for non-systemd MySQL startup." >&2; exit 1; }
        run_sudo mkdir -p /var/run/mysqld
        run_sudo chown mysql:mysql /var/run/mysqld
        if ! port_in_use "$DB_PORT"; then
            run_sudo rm -f /var/run/mysqld/openan.pid
            run_sudo "$mysqld_safe_bin" --user=mysql --datadir="$DB_DATA_DIR" --port="$DB_PORT" --pid-file=/var/run/mysqld/openan.pid >/var/log/openan-mysqld_safe.log 2>&1 &
            DB_PID=""
            for attempt in $(seq 1 60); do
                if run_sudo test -s /var/run/mysqld/openan.pid; then
                    candidate="$(run_sudo head -n 1 /var/run/mysqld/openan.pid)"
                    if [[ "${candidate}" =~ ^[0-9]+$ ]] && run_sudo test -d "/proc/${candidate}" \
                        && run_sudo ps -p "${candidate}" -o args= 2>/dev/null | grep -q mysqld; then
                        DB_PID="${candidate}"
                        break
                    fi
                fi
                sleep 2
            done
            if [ -z "${DB_PID}" ]; then
                echo "[ERROR] MySQL did not provide a live numeric PID at /var/run/mysqld/openan.pid." >&2
                echo "        Check log: /var/log/openan-mysqld_safe.log" >&2
                exit 1
            fi
        fi
        DB_LOCATION="mysqld_safe ${DB_HOST}:${DB_PORT}"
        DB_MANAGED_BY="mysqld_safe:/var/run/mysqld/openan.pid"
    fi
}

create_postgresql_account() {
    local db_name="$1" db_user="$2" db_password="$3"
    APP_DB_NAME="${db_name}" APP_DB_USERNAME="${db_user}" APP_DB_PASSWORD="${db_password}" \
        run_as_postgres psql --username postgres -p "$DB_PORT" --dbname postgres --set=ON_ERROR_STOP=1 <<'EOSQL'
\getenv app_db APP_DB_NAME
\getenv app_user APP_DB_USERNAME
\getenv app_password APP_DB_PASSWORD
SELECT 'CREATE USER ' || quote_ident(:'app_user') || ' WITH PASSWORD ' || quote_literal(:'app_password')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'app_user') \gexec
SELECT 'CREATE DATABASE ' || quote_ident(:'app_db') || ' OWNER ' || quote_ident(:'app_user')
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'app_db') \gexec
GRANT ALL PRIVILEGES ON DATABASE :"app_db" TO :"app_user";
EOSQL
}

initialize_postgresql_accounts() {
    local attempt
    export POSTGRES_PASSWORD REGISTRY_DB_PASSWORD ORCH_DB_PASSWORD
    for attempt in $(seq 1 60); do
        if run_as_postgres pg_isready -p "$DB_PORT" >/dev/null 2>&1; then break; fi
        sleep 2
        [ "$attempt" -eq 60 ] && { echo "[ERROR] PostgreSQL did not become ready." >&2; exit 1; }
    done
    if [ "$DB_DATA_EXISTED" = "false" ]; then
        run_as_postgres psql --username postgres -p "$DB_PORT" --set=ON_ERROR_STOP=1 <<EOSQL
\getenv root_password POSTGRES_PASSWORD
ALTER USER postgres WITH PASSWORD :'root_password';
EOSQL
    fi
    # Missing selected-service objects are ensured on every run; an existing
    # role/database is never altered and its password is never rotated.
    if [ "$INSTALL_REGISTRY" = "true" ]; then
        create_postgresql_account "$REGISTRY_DB_NAME" "$REGISTRY_DB_USERNAME" "$REGISTRY_DB_PASSWORD"
    fi
    if [ "$INSTALL_ORCHESTRATION" = "true" ]; then
        create_postgresql_account "$ORCH_DB_NAME" "$ORCH_DB_USERNAME" "$ORCH_DB_PASSWORD"
    fi
    unset POSTGRES_PASSWORD
    export -n REGISTRY_DB_PASSWORD ORCH_DB_PASSWORD
}

create_mysql_account() {
    local db_name="$1" db_user="$2" db_password="$3" escaped_password
    escaped_password="${db_password//\'/\'}"
    # NO_BACKSLASH_ESCAPES + doubled quotes preserves password literals.
    MYSQL_PWD="$MYSQL_ROOT_PASSWORD" run_sudo -E mysql --protocol=socket -u root <<EOSQL
SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
CREATE DATABASE IF NOT EXISTS \`${db_name}\` CHARACTER SET utf8mb4;
CREATE USER IF NOT EXISTS '${db_user}'@'%' IDENTIFIED BY '${escaped_password}';
GRANT ALL PRIVILEGES ON \`${db_name}\`.* TO '${db_user}'@'%';
EOSQL
}

initialize_mysql_accounts() {
    local attempt
    export MYSQL_ROOT_PASSWORD REGISTRY_DB_PASSWORD ORCH_DB_PASSWORD
    for attempt in $(seq 1 60); do
        if [ "$DB_DATA_EXISTED" = "true" ]; then
            export MYSQL_PWD="$MYSQL_ROOT_PASSWORD"
        else
            unset MYSQL_PWD
        fi
        if run_sudo -E mysqladmin --protocol=socket -u root ping >/dev/null 2>&1; then break; fi
        sleep 2
        [ "$attempt" -eq 60 ] && { echo "[ERROR] MySQL socket did not become ready." >&2; exit 1; }
    done
    if [ "$DB_DATA_EXISTED" = "false" ]; then
        run_sudo mysql --protocol=socket -u root <<EOSQL
ALTER USER 'root'@'localhost' IDENTIFIED BY '${MYSQL_ROOT_PASSWORD}';
EOSQL
        export MYSQL_PWD="$MYSQL_ROOT_PASSWORD"
        rc_password="${REGISTRY_DB_PASSWORD//\'/\'\'}"
        oc_password="${ORCH_DB_PASSWORD//\'/\'\'}"
        # NO_BACKSLASH_ESCAPES + doubled quotes preserves password literals.
        run_sudo -E mysql --protocol=socket -u root <<EOSQL
SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
$(if [ "$INSTALL_REGISTRY" = "true" ]; then printf 'CREATE DATABASE IF NOT EXISTS `%s` CHARACTER SET utf8mb4;\n' "$REGISTRY_DB_NAME"; printf "CREATE USER IF NOT EXISTS '%s'@'%%' IDENTIFIED BY '%s';\n" "$REGISTRY_DB_USERNAME" "$rc_password"; printf 'GRANT ALL PRIVILEGES ON `%s`.* TO '"'"'%s'"'"'@'"'"'%%'"'"';\n' "$REGISTRY_DB_NAME" "$REGISTRY_DB_USERNAME"; fi)
$(if [ "$INSTALL_ORCHESTRATION" = "true" ]; then printf 'CREATE DATABASE IF NOT EXISTS `%s` CHARACTER SET utf8mb4;\n' "$ORCH_DB_NAME"; printf "CREATE USER IF NOT EXISTS '%s'@'%%' IDENTIFIED BY '%s';\n" "$ORCH_DB_USERNAME" "$oc_password"; printf 'GRANT ALL PRIVILEGES ON `%s`.* TO '"'"'%s'"'"'@'"'"'%%'"'"';\n' "$ORCH_DB_NAME" "$ORCH_DB_USERNAME"; fi)
EOSQL
    fi
    if [ "$DB_DATA_EXISTED" = "true" ]; then
        # Reused instances still gain missing selected-service objects. Existing
        # accounts are left untouched; IF NOT EXISTS never rotates a password.
        if [ "$INSTALL_REGISTRY" = "true" ]; then
            create_mysql_account "$REGISTRY_DB_NAME" "$REGISTRY_DB_USERNAME" "$REGISTRY_DB_PASSWORD"
        fi
        if [ "$INSTALL_ORCHESTRATION" = "true" ]; then
            create_mysql_account "$ORCH_DB_NAME" "$ORCH_DB_USERNAME" "$ORCH_DB_PASSWORD"
        fi
    fi
    unset MYSQL_PWD MYSQL_ROOT_PASSWORD
    export -n REGISTRY_DB_PASSWORD ORCH_DB_PASSWORD
}

resolve_database() {
    local distro
    distro="$(detect_distro)"
    prepare_selinux "$distro"
    if [ "$DATABASE_INTERNAL" = "false" ]; then
        echo "  [DB] External ${DATABASE_TYPE} at ${DB_HOST}:${DB_PORT}; databases/users must be precreated."
        return 0
    fi
    require_database_root
    snapshot_database_directory "$distro"
    if [ "$DATABASE_TYPE" = "postgresql" ]; then
        if command -v psql >/dev/null 2>&1 || { command -v dpkg >/dev/null 2>&1 && dpkg -s postgresql-15 2>/dev/null | grep -q 'Status: install ok installed'; }; then
            DB_PACKAGES_PREEXISTING=true
        else
            DB_PACKAGES_PREEXISTING=false
        fi
        install_postgresql15 "$distro"
        start_postgresql15
        # From here on the data directory exists because of this run: a later
        # failure removes it again (rollback_failed_install).
        [ "$DB_DATA_EXISTED" = "false" ] && DB_CREATED_THIS_RUN=true
        initialize_postgresql_accounts
    else
        if command -v mysqld >/dev/null 2>&1 || [ -x /usr/sbin/mysqld ]; then
            DB_PACKAGES_PREEXISTING=true
        else
            DB_PACKAGES_PREEXISTING=false
        fi
        install_mysql84 "$distro"
        start_mysql84
        [ "$DB_DATA_EXISTED" = "false" ] && DB_CREATED_THIS_RUN=true
        initialize_mysql_accounts
    fi
}

# Application credentials probe each service's own database. This is deliberately
# not a root SELECT 1; independent post-start information_schema acceptance follows.
wait_for_application_database() {
    local python_bin="$1" label="$2" db_name="$3" db_user="$4" db_password="$5"
    DB_LABEL="$label" DB_KIND="$DATABASE_TYPE" DB_HOST="$DB_HOST" DB_PORT="$DB_PORT" \
        DB_NAME="$db_name" DB_USERNAME="$db_user" DB_PASSWORD="$db_password" \
        DATABASE_INTERNAL="$DATABASE_INTERNAL" DB_DATA_PREEXISTED="${DB_DATA_EXISTED}" "$python_bin" - <<'PY'
import os
import sys
import time

label = os.environ["DB_LABEL"]
kind = os.environ["DB_KIND"]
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
        print(f"  [OK] {label} application database connection is ready.")
        break
    except Exception as exc:  # driver-specific errors are intentionally normalized
        last_error = exc
        time.sleep(2)
else:
    print(f"[ERROR] Timed out connecting {label} to its {kind} database: {last_error}", file=sys.stderr)
    if os.environ["DATABASE_INTERNAL"] == "false":
        print("        Ask the DBA to precreate the separate database/user and grant access.", file=sys.stderr)
    elif os.environ.get("DB_DATA_PREEXISTED") == "true":
        # One bundled database belongs to one installation directory: a second
        # directory generates its own passwords and cannot match the kept accounts.
        print("        The bundled database existed before this installation directory was used, so its")
        print("        accounts keep the passwords of the installation that created them. Reinstall into")
        print("        that directory with its original config.env, or remove the database first with")
        print("        that installation's uninstall.sh --purge.", file=sys.stderr)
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
    # Driver/configuration exception text can contain connection details.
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
            echo "  [OK] ${label} schema/migration acceptance passed."
            return 0
        fi
        last_output="${output}"
        sleep 2
    done
    printf '%s\n' "${last_output}" >&2
    echo "[ERROR] ${label} schema/migration acceptance timed out." >&2
    return 1
}

wait_for_registry_ready() {
    local registry_url="$1" attempt
    for attempt in $(seq 1 60); do
        if [ "${INSTALL_REGISTRY}" = "true" ]; then
            if (cd "$REGISTRY_DIR" && run_with_runtime_env "${REGISTRY_DIR}/etc/conf/openan-runtime.env" "${REGISTRY_DIR}/venv/bin/python" -m agent_registry.healthcheck >/dev/null 2>&1); then
                echo "  [OK] registry-center /health is ready."
                return 0
            fi
        elif registry_health_ok "${registry_url}"; then
            echo "  [OK] Remote registry-center /health is ready."
            return 0
        fi
        sleep 2
    done
    echo "[ERROR] registry-center did not become healthy within the startup timeout." >&2
    echo "        /health is independent of DB connectivity and schema acceptance." >&2
    return 1
}

# =============================================================================
# Step 0.5: Check nginx (auto-install if not found)
# =============================================================================
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
echo "=========================================="
echo " Step 0.5: Checking nginx"
echo "=========================================="
setup_nginx
echo ""
else
    echo "=========================================="
    echo " Step 0.5: Checking nginx"
    echo "=========================================="
    echo "  [SKIP] nginx check skipped (not needed for registry-only install)."
    echo ""
fi

echo "=========================================="
echo " Step 0.7: Resolving ${DATABASE_TYPE} (${DATABASE_INTERNAL} internal)"
echo "=========================================="
resolve_database
write_install_state || echo "[WARN] Could not write ${INSTALL_STATE_FILE}; uninstall.sh then falls back to its default paths."
echo ""

# =============================================================================
# Step 1: Prepare repositories
# =============================================================================
# A fresh registry-center tree (fetched in this run) may clean what the
# release ships under data/; an existing tree keeps it (design section 1.11).
REGISTRY_FRESH_INSTALL=false
echo "=========================================="
echo " Step 1: Fetching repositories"
echo "=========================================="

if [ "${INSTALL_REGISTRY}" = "true" ]; then
if [ -d "${REGISTRY_DIR}" ] && [ -n "$(ls -A "${REGISTRY_DIR}" 2>/dev/null)" ]; then
    if ! source_tree_present "${REGISTRY_DIR}"; then
        # Only the retained runtime directories of a default uninstall remain.
        refetch_release_tree registry-center "${REGISTRY_DIR}" "${REGISTRY_VERSION}" "${REGISTRY_SOURCE_URL}"
    elif [ -f "${REGISTRY_DIR}/.source-version" ]; then
        INSTALLED_REG_TAG="$(cat "${REGISTRY_DIR}/.source-version")"
        if [ "${INSTALLED_REG_TAG}" != "${REGISTRY_VERSION}" ]; then
            echo "[WARN] registry-center on disk is ${INSTALLED_REG_TAG}, but ${REGISTRY_VERSION} was requested."
            echo "       Download skipped. To switch to ${REGISTRY_VERSION}: back up data, run ./uninstall.sh --purge and re-run."
        else
            echo "[SKIP] registry-center ${REGISTRY_VERSION} already exists, skipping download..."
        fi
    else
        echo "[SKIP] registry-center already exists, skipping download (version unknown, no .source-version marker)."
        echo "       To install ${REGISTRY_VERSION}: back up data, run ./uninstall.sh --purge and re-run."
    fi
else
    REGISTRY_FRESH_INSTALL=true
    fetch_release_tree registry-center "${REGISTRY_DIR}" "${REGISTRY_VERSION}" "${REGISTRY_SOURCE_URL}"
fi
else
    echo "[SKIP] registry-center download skipped (--orc only, no --reg)."
fi

if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
if [ -d "${ORCHESTRATION_DIR}" ] && [ -n "$(ls -A "${ORCHESTRATION_DIR}" 2>/dev/null)" ]; then
    if ! source_tree_present "${ORCHESTRATION_DIR}"; then
        # Only the retained runtime directories of a default uninstall remain.
        refetch_release_tree orchestration-center "${ORCHESTRATION_DIR}" "${ORCHESTRATION_VERSION}" "${ORCHESTRATION_SOURCE_URL}"
    elif [ -f "${ORCHESTRATION_DIR}/.source-version" ]; then
        INSTALLED_ORC_TAG="$(cat "${ORCHESTRATION_DIR}/.source-version")"
        if [ "${INSTALLED_ORC_TAG}" != "${ORCHESTRATION_VERSION}" ]; then
            echo "[WARN] orchestration-center on disk is ${INSTALLED_ORC_TAG}, but ${ORCHESTRATION_VERSION} was requested."
            echo "       Download skipped. To switch to ${ORCHESTRATION_VERSION}: back up data, run ./uninstall.sh --purge and re-run."
        else
            echo "[SKIP] orchestration-center ${ORCHESTRATION_VERSION} already exists, skipping download..."
        fi
    else
        echo "[SKIP] orchestration-center already exists, skipping download (version unknown, no .source-version marker)."
        echo "       To install ${ORCHESTRATION_VERSION}: back up data, run ./uninstall.sh --purge and re-run."
    fi
else
    fetch_release_tree orchestration-center "${ORCHESTRATION_DIR}" "${ORCHESTRATION_VERSION}" "${ORCHESTRATION_SOURCE_URL}"
fi
else
    echo "[SKIP] orchestration-center download skipped (--reg only, no --orc)."
fi

# =============================================================================
# Step 2: Setup registry-center
# =============================================================================
if [ "${INSTALL_REGISTRY}" = "true" ]; then
echo ""
echo "=========================================="
echo " Step 2: Setting up registry-center"
echo "=========================================="

cd "${REGISTRY_DIR}"

# Create venv. An existing venv is kept, never rebuilt: the same behaviour as
# before the two-level uninstall and a guard against regressions (design
# section 1.11, review fix 41-2). A default uninstall removes it with the
# source tree, so a fresh one is created only for a fresh tree.
if [ ! -d "venv" ]; then
    echo "[VENV] Creating virtual environment..."
    ${PYTHON_CMD} -m venv venv
fi
source venv/bin/activate

# Install dependencies
echo "[PIP] Installing registry-center dependencies..."
pip install --timeout 60 --retries 5 --upgrade pip -q
pip install --timeout 60 --retries 5 -r requirements.txt -q

# TLS material of the registry-center listener (etc/ssl). With HTTPS off
# nothing is generated. REGISTRY_TLS_DIR names an operator bundle; otherwise the
# installer generates its development-only self-signed bundle with the dynamic
# SAN set, and with REGISTRY_VERIFY_CLIENT=true the probe-client pair of the
# local health probe. CERT_PASSWORD keys a newly generated private key and is
# passed through the process environment only (ADR-023). Existing raw,
# deployment and client files are never overwritten.
echo "[TLS] Preparing registry-center TLS material..."
prepare_tls_bundle REGISTRY "${REGISTRY_DIR}" registry-center REGISTRY_TLS_SOURCE
REGISTRY_TLS_CRL="${TLS_CRL}"
if [ "${REGISTRY_SCHEME}" = "https" ]; then
    # Compose sets the probe host and identity only for a secure listener
    # (configure.py:309-313).
    REGISTRY_MANAGED[REGISTRY_HEALTHCHECK_HOST]="${CONFIG_VALUES[REGISTRY_HEALTHCHECK_HOST]}"
    if [ "${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]}" = "true" ]; then
        REGISTRY_MANAGED[REGISTRY_HEALTHCHECK_CLIENT_CERT]="${REGISTRY_DIR}/etc/ssl/probe-client.cer"
        REGISTRY_MANAGED[REGISTRY_HEALTHCHECK_CLIENT_KEY]="${REGISTRY_DIR}/etc/ssl/probe-client.key"
    fi
fi

# data/ is runtime state of the service. Only a fresh installation cleans
# what the release ships there; the stale agent-card data of an earlier
# --sample run (ADR-009) belongs to that case. An existing tree keeps data/
# across re-installs and default uninstalls (design section 1.11): the former
# unconditional removal destroyed the data a default uninstall preserves.
if [ "${REGISTRY_FRESH_INSTALL}" = "true" ]; then
    if [ -d "${REGISTRY_DIR}/data" ]; then
        rm -rf "${REGISTRY_DIR}/data"
        echo "  [CLEAN] Removed the release data/ directory of the fresh tree."
    fi
else
    echo "  [KEEP] Existing ${REGISTRY_DIR}/data kept (re-installation over an existing installation)."
fi

echo "[FILES] Installing registry-center model file, signing material and credentials..."
install_models_file "${REGISTRY_DIR}" REGISTRY_MODELS_FILE registry-center
prepare_signing_bundle
prepare_registry_credentials

# Render the effective configuration directly instead of answering the dynamic
# init wizard. server.properties remains the policy layer; reject overlaps so
# it cannot silently replace deployment values. The exact same managed runtime
# environment drives non-interactive validation, the independent signer and
# authentication checks, and service startup in Step 4.
echo "[CONFIG] Rendering registry-center configuration..."
carry_forward_model_keys "${REGISTRY_RUNTIME_ENV}" REGISTRY_PRIVATE
write_runtime_env "${REGISTRY_RUNTIME_ENV}" REGISTRY_PRIVATE REGISTRY_MANAGED
validate_sql_profile "${REGISTRY_DIR}" "${REGISTRY_DIR}/venv/bin/python"
assert_auth_red_line "${REGISTRY_RUNTIME_ENV}" REGISTRY
REGISTRY_ROOT="${REGISTRY_DIR}" REGISTRY_DATABASE_TYPE="${DATABASE_TYPE}" \
REGISTRY_SIGN_ENABLED="${REGISTRY_SIGN_ENABLED}" REGISTRY_AUTH_MODE="${REGISTRY_AUTH_MODE}" \
REGISTRY_PUBLIC_BASE_URL="${REGISTRY_PUBLIC_BASE_URL}" \
REGISTRY_ENABLE_HTTPS="${CONFIG_VALUES[REGISTRY_ENABLE_HTTPS]}" \
REGISTRY_VERIFY_CLIENT="${CONFIG_VALUES[REGISTRY_VERIFY_CLIENT]}" \
REGISTRY_TLS_CRL="${REGISTRY_TLS_CRL}" "${REGISTRY_DIR}/venv/bin/python" - <<'PY'
import os
import tempfile
from pathlib import Path

root = Path(os.environ["REGISTRY_ROOT"])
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


persistence_values = {"persistence.mode": os.environ["REGISTRY_DATABASE_TYPE"]}
managed_keys = set(server_values) | set(appended_values) | set(persistence_values)
overrides = active_keys(conf_dir / "server.properties") & managed_keys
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
    "persistence.conf": render(conf_dir / "persistence.conf", persistence_values),
}
for name, content in rendered.items():
    atomic_write_private(conf_dir / name, content)
PY

# This is a bounded static/TLS validation, not a DB, signer or readiness check.
echo "[CHECK] Validating registry-center configuration (non-interactive)..."
(cd "${REGISTRY_DIR}" && run_with_runtime_env "${REGISTRY_RUNTIME_ENV}" \
    "${REGISTRY_DIR}/venv/bin/python" -m agent_registry.init --non-interactive)
# Independent acceptance: the non-interactive entry instantiates neither the
# signer nor the token provider, and a missing file makes the service skip its
# signer at runtime, so both are exercised here before anything is started.
verify_registry_auth_readiness
verify_registry_signer
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    if [ "${REGISTRY_AUTH_MODE}" = "static_bearer" ]; then
        echo "[CHECK] Verifying that REGISTRY_ACCESS_TOKEN is provisioned for registry-center..."
        credential_file_tool check "${REGISTRY_DIR}/venv/bin/python" "${REGISTRY_CREDENTIAL_SOURCE}" \
            "${REGISTRY_HMAC_KEY}" "${REGISTRY_ACCESS_TOKEN_VALUE}"
    fi
elif [ "${REGISTRY_AUTH_MODE}" = "static_bearer" ] && [ -n "${REGISTRY_ACCESS_TOKEN_VALUE}" ]; then
    # Registry-only: no orchestration-center starts now, so a mismatch is reported, not fatal.
    credential_file_tool check "${REGISTRY_DIR}/venv/bin/python" "${REGISTRY_CREDENTIAL_SOURCE}" \
        "${REGISTRY_HMAC_KEY}" "${REGISTRY_ACCESS_TOKEN_VALUE}" \
        || echo "  [WARN] A later --orc installation will be refused until this token is provisioned in ${REGISTRY_CREDENTIAL_SOURCE}."
fi
apply_permission_baseline "${REGISTRY_DIR}"
# The tree now carries valid runtime state (design section 1.11).
mark_installed "${REGISTRY_DIR}" "$(source_version_of "${REGISTRY_DIR}" "${REGISTRY_VERSION}")"
wait_for_application_database "${REGISTRY_DIR}/venv/bin/python" registry-center \
    "${REGISTRY_DB_NAME}" "${REGISTRY_DB_USERNAME}" "${REGISTRY_DB_PASSWORD}"

echo "[DONE] registry-center initialized."
else
    echo ""
    echo "=========================================="
    echo " Step 2: Setting up registry-center"
    echo "=========================================="
    echo "  [SKIP] registry-center setup skipped (--orc only, no --reg)."
    echo ""
fi

# =============================================================================
# Step 3: Setup orchestration-center
# =============================================================================
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
echo ""
echo "=========================================="
echo " Step 3: Setting up orchestration-center"
echo "=========================================="

cd "${ORCHESTRATION_DIR}"

# Create venv. An existing venv is kept, never rebuilt (design section 1.11,
# review fix 41-2); a default uninstall removes it with the source tree.
if [ ! -d "venv" ]; then
    echo "[VENV] Creating virtual environment..."
    ${PYTHON_CMD} -m venv venv
fi
source venv/bin/activate

# Install backend dependencies
echo "[PIP] Installing orchestration-center backend dependencies..."
pip install --timeout 60 --retries 5 --upgrade pip -q
if [ -f "requirements.txt" ]; then
    pip install --timeout 60 --retries 5 -r requirements.txt -q
fi

# TLS material of the orchestration-center listener (etc/ssl): operator bundle
# (ORCH_TLS_DIR) or the installer's self-signed bundle with the dynamic SAN set
# and, with ORCH_VERIFY_CLIENT=true, the probe-client pair of the local health
# probe. With HTTPS off nothing is generated.
echo "[TLS] Preparing orchestration-center TLS material..."
prepare_tls_bundle ORCH "${ORCHESTRATION_DIR}" orchestration-center ORCH_TLS_SOURCE
ORCH_TLS_CRL="${TLS_CRL}"

# Web entry (deployment contract L20, L189): the workflow-designer build by
# default, or the openan-portal release when that is selected.
echo "[FRONTEND] Selecting the web entry (FRONTEND_TYPE=${CONFIG_VALUES[FRONTEND_TYPE]})..."
resolve_portal_media
if [ "${FRONTEND_TYPE_EFFECTIVE}" = "portal" ]; then
    echo "[DEPLOY] Deploying the openan-portal ${PORTAL_VERSION} release to ${NGINX_WEBROOT}/..."
    deploy_webroot "${PORTAL_DIST_ROOT}"
    rm -rf "${PORTAL_DIST_DIR}"
    FRONTEND_DEPLOYED="openan-portal ${PORTAL_VERSION} (dist SHA256 ${PORTAL_VERSION_PIN})"
    echo "  [SKIP] workflow-designer build skipped: the portal is the web entry."
else
    FRONTEND_DEPLOYED="workflow-designer (built from the orchestration-center source)"
    # Install frontend dependencies and build static assets
    # npm run build produces dist/ which nginx serves directly (see ADR-014)
    echo "[NPM] Installing orchestration-center frontend dependencies..."
    cd "${ORCHESTRATION_DIR}/workflow-designer"
    npm install --force

    echo "[BUILD] Building frontend static assets..."
    npm run build > "${ORCHESTRATION_DIR}/frontend-build.log" 2>&1
    echo "  [OK] Frontend built to dist/"

    # Deploy static assets to the system web directory (see ADR-014): nginx
    # (www-data) cannot traverse a user home directory.
    echo "[DEPLOY] Deploying workflow-designer static assets to ${NGINX_WEBROOT}/..."
    deploy_webroot "${ORCHESTRATION_DIR}/workflow-designer/dist"
    cd "${ORCHESTRATION_DIR}"
fi

# The managed LLM_CONFIG_FILE target; configure_llm.sh in Step 3.5 fills the chat entry.
echo "[FILES] Installing orchestration-center model file..."
install_models_file "${ORCHESTRATION_DIR}" ORCH_MODELS_FILE orchestration-center
else
    echo ""
    echo "=========================================="
    echo " Step 3: Setting up orchestration-center"
    echo "=========================================="
    echo "  [SKIP] orchestration-center setup skipped (--reg only, no --orc)."
    echo ""
fi

# =============================================================================
# Step 3.5: Configure registry URL, managed OC environment & LLM
# =============================================================================
echo ""
echo "=========================================="
echo " Step 3.5: Configuring registry URL, OC environment & LLM"
echo "=========================================="

render_oc_registry_url() {
    ORCHESTRATION_ROOT="${ORCHESTRATION_DIR}" AGENT_REGISTRY_URL="$1" \
        "${ORCHESTRATION_DIR}/venv/bin/python" - <<'PY'
import os
import tempfile
from pathlib import Path

conf_dir = Path(os.environ["ORCHESTRATION_ROOT"]) / "etc" / "conf"
server = conf_dir / "server.conf"
properties = conf_dir / "server.properties"
url = os.environ["AGENT_REGISTRY_URL"]
if not properties.is_file():
    raise SystemExit("Missing orchestration server.properties")
seen = False
output = []
for line in server.read_text(encoding="utf-8").splitlines():
    stripped = line.strip()
    if stripped and not stripped.startswith("#") and "=" in stripped:
        key = stripped.split("=", 1)[0].strip()
        if key.lower() == "agent_registry_url":
            if seen:
                raise SystemExit("Duplicate agent_registry_url in server.conf")
            seen = True
            line = f"{key}={url}"
    output.append(line)
if not seen:
    raise SystemExit("Missing agent_registry_url in server.conf")
for line in properties.read_text(encoding="utf-8").splitlines():
    stripped = line.strip()
    if stripped and not stripped.startswith("#") and "=" in stripped:
        if stripped.split("=", 1)[0].strip().lower() == "agent_registry_url":
            raise SystemExit("agent_registry_url must not also live in server.properties")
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
}

# --- Configure agent_registry_url and the managed OC environment ---
# The registry URL is one computed value shared by the OC managed env,
# server.conf and nginx: a locally installed RC follows the scheme the
# installer renders for it, while an external RC URL comes from literal config
# input or the interactive prompt and is never scheme-rewritten. It is resolved
# before the LLM step because configure_llm.sh writes into the OC runtime env.
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
SERVER_CONF="${ORCHESTRATION_DIR}/etc/conf/server.conf"
if [ -f "${SERVER_CONF}" ]; then
    if [ "${INSTALL_REGISTRY}" = "false" ]; then
        # Config supplies the explicit noninteractive external-RC channel;
        # the historical loopback value remains the zero-config TTY default.
        DEFAULT_REGISTRY_URL="${CONFIG_VALUES[AGENT_REGISTRY_URL]:-https://127.0.0.1:5000}"
        echo ""
        echo "[INPUT] Orchestration-center needs to connect to a running registry-center."
        # Issue #40: validate the URL format and re-prompt (up to 3 attempts,
        # then skip-or-abort) instead of accepting any value silently.
        if [ "${NON_INTERACTIVE}" = "true" ]; then
            USER_REGISTRY_URL="${DEFAULT_REGISTRY_URL}"
            validate_registry_url || { echo "[ERROR] Invalid AGENT_REGISTRY_URL in config.env." >&2; exit 1; }
        else
            USER_REGISTRY_URL="${DEFAULT_REGISTRY_URL}"
            reprompt_registry_url
            ask_with_retry "registry center URL" validate_registry_url reprompt_registry_url
        fi
        echo "  [OK] Registry URL set to: ${USER_REGISTRY_URL}"
        OC_REGISTRY_URL="${USER_REGISTRY_URL}"
        # The probe below uses the TLS options of orchestration-center's client.
        prepare_registry_client_bundle "${OC_REGISTRY_URL}"
        # Review fix 27: fail now, not after OC is installed, when the external
        # registry cannot be reached or does not know the OC credential.
        probe_external_registry "${OC_REGISTRY_URL}"
        if [ "${REGISTRY_AUTH_MODE}" = "static_bearer" ]; then
            echo "[CHECK] Verifying that REGISTRY_ACCESS_TOKEN is provisioned on the external registry-center..."
            credential_file_tool check "${ORCHESTRATION_DIR}/venv/bin/python" "${REGISTRY_CREDENTIAL_SOURCE}" \
                "${REGISTRY_HMAC_KEY}" "${REGISTRY_ACCESS_TOKEN_VALUE}"
        fi
    else
        # The locally installed RC endpoint follows the rendered backend scheme.
        OC_REGISTRY_URL="${REGISTRY_SCHEME}://127.0.0.1:5000"
        prepare_registry_client_bundle "${OC_REGISTRY_URL}"
    fi
    # Set agent_registry_url through private atomic replacement.
    echo "[CONFIG] Setting agent_registry_url in server.conf..."
    render_oc_registry_url "${OC_REGISTRY_URL}"
    echo "  [OK] server.conf agent_registry_url set to ${OC_REGISTRY_URL}."
else
    echo "[ERROR] server.conf not found at ${SERVER_CONF}; cannot render the managed registry URL." >&2
    exit 1
fi
# Managed OC keys (configure.py:258-265, 289-291). auth=user is explicit even
# without mTLS (deployment contract L185); the public scheme follows the
# rendered nginx entry; LLM_CONFIG_FILE is the managed models.yaml.
ORCH_MANAGED[PERSISTENCE_MODE]="${DATABASE_TYPE}"
ORCH_MANAGED[ORCH_PERSISTENCE_MODE]="${DATABASE_TYPE}"
ORCH_MANAGED[DB_HOST]="${DB_HOST}"
ORCH_MANAGED[DB_PORT]="${DB_PORT}"
ORCH_MANAGED[DB_NAME]="${ORCH_DB_NAME}"
ORCH_MANAGED[DB_USERNAME]="${ORCH_DB_USERNAME}"
ORCH_MANAGED[DB_PASSWORD]="${ORCH_DB_PASSWORD}"
ORCH_MANAGED[ORCH_IP]="127.0.0.1"
ORCH_MANAGED[ORCH_PORT]="5001"
ORCH_MANAGED[ORCH_ENABLE_HTTPS]="${CONFIG_VALUES[ORCH_ENABLE_HTTPS]}"
ORCH_MANAGED[ORCH_VERIFY_CLIENT]="${CONFIG_VALUES[ORCH_VERIFY_CLIENT]}"
ORCH_MANAGED[ORCH_FORWARDED_ALLOW_IPS]="127.0.0.1"
ORCH_MANAGED[AGENT_REGISTRY_URL]="${OC_REGISTRY_URL}"
ORCH_MANAGED[ORCH_EXTERNAL_AUTH_MODE]="user"
ORCH_MANAGED[ORCH_PUBLIC_SCHEME]="${PUBLIC_SCHEME}"
# Peer verification of OC's own client never widens authentication: with the CA
# absent (verification off) the managed REGISTRY_CLIENT_CERT/KEY identity is
# still injected when registry-center verifies clients (deployment contract L86).
ORCH_MANAGED[ORCH_CLIENT_VERIFY_SERVER]="${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}"
if [ "${ORCH_SCHEME}" = "https" ]; then
    # Probe host and identity exist only for a secure listener (configure.py:309-313).
    ORCH_MANAGED[ORCH_HEALTHCHECK_HOST]="${CONFIG_VALUES[ORCH_HEALTHCHECK_HOST]}"
    if [ "${CONFIG_VALUES[ORCH_VERIFY_CLIENT]}" = "true" ]; then
        ORCH_MANAGED[ORCH_HEALTHCHECK_CLIENT_CERT]="${ORCHESTRATION_DIR}/etc/ssl/probe-client.cer"
        ORCH_MANAGED[ORCH_HEALTHCHECK_CLIENT_KEY]="${ORCHESTRATION_DIR}/etc/ssl/probe-client.key"
    fi
    if [ -n "${ORCH_TLS_CRL}" ]; then ORCH_MANAGED[ORCH_SSL_CRL_FILE]="${ORCH_TLS_CRL}"; fi
fi
# REGISTRY_CA_FILE is injected only while OC verifies registry-center's
# certificate; closing verification never injects the CA (deployment contract L86).
if [ -n "${REGISTRY_CA_FILE}" ]; then ORCH_MANAGED[REGISTRY_CA_FILE]="${REGISTRY_CA_FILE}"; fi
if [ -n "${REGISTRY_CLIENT_CERT}" ]; then
    ORCH_MANAGED[REGISTRY_CLIENT_CERT]="${REGISTRY_CLIENT_CERT}"
    ORCH_MANAGED[REGISTRY_CLIENT_KEY]="${REGISTRY_CLIENT_KEY}"
fi
ORCH_MANAGED[LLM_CONFIG_FILE]="${ORCHESTRATION_DIR}/etc/config/models.yaml"
echo "[CONFIG] Rendering orchestration-center runtime environment..."
carry_forward_model_keys "${ORCH_RUNTIME_ENV}" ORCH_PRIVATE
write_runtime_env "${ORCH_RUNTIME_ENV}" ORCH_PRIVATE ORCH_MANAGED
assert_auth_red_line "${ORCH_RUNTIME_ENV}" ORCH
validate_sql_profile "${ORCHESTRATION_DIR}" "${ORCHESTRATION_DIR}/venv/bin/python"
if [ "${ORCH_SCHEME}" = "https" ]; then verify_orchestration_tls; fi
# The tree now carries valid runtime state (design section 1.11).
mark_installed "${ORCHESTRATION_DIR}" "$(source_version_of "${ORCHESTRATION_DIR}" "${ORCHESTRATION_VERSION}")"
fi

# --- LLM Configuration ---
# Delegate to configure_llm.sh which handles interactive input, validation,
# and writing. The install flags map directly to configure_llm.sh flags:
#   --reg --orc  → --reg --orc  (interactive split-asking with reuse option)
#   --reg        → --reg        (interactive, registry only)
#   --orc        → --orc        (interactive, orchestration only)

# Build LLM_FLAGS from install targets
LLM_FLAGS=""
[ "${INSTALL_REGISTRY}" = "true" ] && LLM_FLAGS="--reg"
[ "${INSTALL_ORCHESTRATION}" = "true" ] && LLM_FLAGS="${LLM_FLAGS} --orc"
LLM_FLAGS="${LLM_FLAGS# }"

echo "[INPUT] LLM configuration is required for the chat model."
echo ""
echo "  You can skip this step and run configure_llm.sh later."
echo ""
LLM_SKIPPED=false
if [ "${NON_INTERACTIVE}" = "true" ]; then
    LLM_SKIPPED=true
    echo "  [SKIP] Non-interactive mode: LLM configuration is explicitly skipped."
    echo "         Run configure_llm.sh later to configure."
else
    read -r -p "        Skip LLM configuration and configure manually? [y/N]: " SKIP_LLM_INPUT < /dev/tty || SKIP_LLM_INPUT=""
    case "${SKIP_LLM_INPUT}" in
        [yY]|[yY][eE][sS])
            LLM_SKIPPED=true
            echo "  [SKIP] LLM configuration skipped."
            echo "         Run configure_llm.sh later to configure."
            ;;
    esac
fi

if [ "${LLM_SKIPPED}" = "false" ]; then
    echo "[CONFIG] Starting interactive LLM configuration via configure_llm.sh..."
    echo ""
    bash "${SCRIPT_DIR}/configure_llm.sh" ${LLM_FLAGS}
else
    echo "  [INFO] LLM configuration skipped. Default values will be used."
    echo "         Run configure_llm.sh later to configure."
fi

# ---------------------------------------------------------------------------
# Always print configure_llm.sh usage so the user can reconfigure LLM later,
# regardless of whether they completed interactive config or skipped it.
# ---------------------------------------------------------------------------
echo ""
echo "[INFO] To reconfigure LLM at any time, run configure_llm.sh:"
echo ""
echo "  # Non-interactive (same config for both projects):"
echo "  ./configure_llm.sh --model <model> --url <url> --api-key <key>"
echo ""
echo "  # Interactive (configure each project separately):"
echo "  ./configure_llm.sh --reg --orc"
echo ""
echo "  # Or set LLM_API_KEY env var (avoids key in shell history):"
echo "  LLM_API_KEY=your-key ./configure_llm.sh --model <model> --url <url>"
echo ""
echo "  Options:"
echo "    --reg                Configure registry-center"
echo "    --orc                Configure orchestration-center"
echo "                         (default: both if neither specified)"
echo "    --model <name>       LLM model name"
echo "    --url <url>          LLM API URL"
echo "    --api-key <key>      API key (or LLM_API_KEY env var)"
echo "    --validate           Validate API connection (default)"
echo "    --no-validate        Skip validation"
echo "    -h, --help           Show help"
echo ""

# =============================================================================
# Step 3.7: Configure Nginx (the public entry and the backend routes)
# =============================================================================
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
echo ""
echo "=========================================="
echo " Step 3.7: Configuring Nginx"
echo "=========================================="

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
    echo "[SKIP] PUBLIC_ENABLE_HTTPS=false: the public entry is plain HTTP; no certificate is generated or loaded."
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
    install_nginx_proxy_bundle REGISTRY "${REGISTRY_DIR}" registry-center "${REGISTRY_TLS_SOURCE}" REGISTRY_PROXY_TLS_SOURCE REGISTRY_PROXY_TLS_BLOCK
else
    REGISTRY_URL="${OC_REGISTRY_URL%/}"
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
        echo "  [INFO] External registry-center is reached under the base path ${REGISTRY_BASE} (${REGISTRY_ORIGIN})."
        ;;
esac
install_nginx_proxy_bundle ORCH "${ORCHESTRATION_DIR}" orchestration-center "${ORCH_TLS_SOURCE}" ORCH_PROXY_TLS_SOURCE ORCH_PROXY_TLS_BLOCK

# Generate nginx configuration file
echo "[CONFIG] Generating nginx configuration (frontend: ${FRONTEND_TYPE_EFFECTIVE}; entry: ${PUBLIC_SCHEME}://${PUBLIC_BIND}:${PUBLIC_PORT})..."
NGINX_CONF_LOCAL="${WORK_DIR}/openan-nginx.conf"
(umask 077; render_nginx_conf > "${NGINX_CONF_LOCAL}")
chmod 600 "${NGINX_CONF_LOCAL}"

# Deploy configuration to nginx conf.d
NGINX_CONF_DEST="/etc/nginx/conf.d/openan.conf"
run_sudo cp "${NGINX_CONF_LOCAL}" "${NGINX_CONF_DEST}"
echo "  [OK] Configuration deployed to ${NGINX_CONF_DEST}"

# Debian/Ubuntu ship a default site; it is backed up, not deleted (review fix 44).
backup_nginx_default_site

# Test nginx configuration
echo "[TEST] Validating nginx configuration..."
if run_sudo nginx -t 2>&1; then
    echo "  [OK] nginx configuration is valid."
else
    echo "  [ERROR] nginx configuration test failed."
    exit 1
fi
else
    echo ""
    echo "=========================================="
    echo " Step 3.7: Configuring Nginx"
    echo "=========================================="
    echo "  [SKIP] nginx configuration skipped (--reg only, no --orc)."
    echo ""
fi

# =============================================================================
# Step 4: Start all services
# =============================================================================
echo ""
echo "=========================================="
echo " Step 4: Starting all services"
echo "=========================================="

# Initialize PIDs for dynamic summary
REGISTRY_PID=""
OC_BACKEND_PID=""
AGENTS_PID=""
NGINX_PID=""
REGISTRY_STARTED=false
OC_STARTED=false
REGISTRY_VIA=""
OC_VIA=""

# systemd units when available, nohup otherwise (see render_service_unit).
resolve_service_manager

# Clean all sample agent ports (defensive — residual samples.start_agents_server
# processes from a previous --sample run can cause 404 on orchestration API routes).
# samples.start_agents_server is a single process listening on 12 ports
# (8080 + 11 agent ports). See ADR-009 for the full port architecture.
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    for sap in 8899 8900 8901 8902 8903 8904 8905 8906 8907 26335 26336 8080; do
        cleanup_sample_port "${sap}"
    done
    if [ "${START_SAMPLE}" = "true" ]; then
        for sap in 8899 8900 8901 8902 8903 8904 8905 8906 8907 26335 26336 8080; do
            require_service_port "${sap}" "sample agents"
        done
    fi
fi

# Start registry-center (port 5000), then require /health, the published JWKS
# and schema acceptance. The model file is checked against the final runtime
# env because configure_llm.sh may just have added LLM_CHAT_API_KEY.
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    validate_models_file "${REGISTRY_DIR}/venv/bin/python" "${REGISTRY_RUNTIME_ENV}" "${REGISTRY_DIR}" registry registry-center
    config_state_report "registry-center" "${REGISTRY_DIR}" \
        "models.yaml=${REGISTRY_DIR}/etc/config/models.yaml" "runtime.env=${REGISTRY_RUNTIME_ENV}" \
        "sign.cer=${REGISTRY_DIR}/etc/sign_cert/sign.cer" "sign_key.pem=${REGISTRY_DIR}/etc/sign_cert/sign_key.pem"
    start_service "openan-registry-center.service" "${REGISTRY_DIR}" "agent_registry.start" "${REGISTRY_RUNTIME_ENV}" \
        "${REGISTRY_DIR}/registry-center.log" 5000 "registry-center" "${DB_SYSTEMD_UNIT}"
    REGISTRY_PID="${SERVICE_PID}"
    REGISTRY_VIA="${STARTED_VIA}"
    wait_for_registry_ready "" || fail_service "openan-registry-center.service" "${REGISTRY_DIR}/registry-center.log"
    verify_registry_jwks || fail_service "openan-registry-center.service" "${REGISTRY_DIR}/registry-center.log"
    wait_for_application_schema "${REGISTRY_DIR}/venv/bin/python" "${REGISTRY_RUNTIME_ENV}" registry registry-center \
        || fail_service "openan-registry-center.service" "${REGISTRY_DIR}/registry-center.log"
    config_state_record "${REGISTRY_DIR}" \
        "models.yaml=${REGISTRY_DIR}/etc/config/models.yaml" "runtime.env=${REGISTRY_RUNTIME_ENV}" \
        "sign.cer=${REGISTRY_DIR}/etc/sign_cert/sign.cer" "sign_key.pem=${REGISTRY_DIR}/etc/sign_cert/sign_key.pem"
    REGISTRY_STARTED=true
fi

# Start orchestration-center only after the selected local or remote RC is ready.
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    if [ "${INSTALL_REGISTRY}" = "false" ]; then
        wait_for_registry_ready "${OC_REGISTRY_URL}" || {
            echo "[ERROR] External registry-center at ${OC_REGISTRY_URL} did not become healthy; orchestration-center was not started." >&2
            exit 1
        }
    fi
    if [ "${INSTALL_REGISTRY}" = "true" ] && [ "${REGISTRY_SCHEME}" = "https" ]; then
        # Acceptance of the OC -> registry-center cell with the managed client
        # material: the certificate verifies against REGISTRY_CA_FILE with the
        # host name 127.0.0.1 (or verification is explicitly off) and an mTLS
        # registry accepts the client identity. Failure stops the started registry.
        echo "[CHECK] Verifying orchestration-center -> registry-center TLS (server verification=${CONFIG_VALUES[ORCH_CLIENT_VERIFY_SERVER]}, client certificate=${REGISTRY_CLIENT_CERT:-none})..."
        if ! registry_tls_probe "${OC_REGISTRY_URL}" 10; then
            echo "[ERROR] orchestration-center cannot reach registry-center with its TLS options; refusing to start it and stopping registry-center." >&2
            fail_service "openan-registry-center.service" "${REGISTRY_DIR}/registry-center.log"
        fi
        echo "  [OK] registry-center accepted the TLS options of orchestration-center."
    fi
    wait_for_application_database "${ORCHESTRATION_DIR}/venv/bin/python" orchestration-center \
        "${ORCH_DB_NAME}" "${ORCH_DB_USERNAME}" "${ORCH_DB_PASSWORD}"
    validate_models_file "${ORCHESTRATION_DIR}/venv/bin/python" "${ORCH_RUNTIME_ENV}" "${ORCHESTRATION_DIR}" orchestration orchestration-center
    config_state_report "orchestration-center" "${ORCHESTRATION_DIR}" \
        "models.yaml=${ORCHESTRATION_DIR}/etc/config/models.yaml" "runtime.env=${ORCH_RUNTIME_ENV}"
    apply_permission_baseline "${ORCHESTRATION_DIR}"
    start_service "openan-orchestration-center.service" "${ORCHESTRATION_DIR}" "orchestrate.start" "${ORCH_RUNTIME_ENV}" \
        "${ORCHESTRATION_DIR}/backend.log" 5001 "orchestration-center" "${DB_SYSTEMD_UNIT}"
    OC_BACKEND_PID="${SERVICE_PID}"
    OC_VIA="${STARTED_VIA}"
    if [ "${ORCH_SCHEME}" = "https" ]; then
        wait_for_orchestration_https_ready || fail_service "openan-orchestration-center.service" "${ORCHESTRATION_DIR}/backend.log"
    fi
    wait_for_application_schema "${ORCHESTRATION_DIR}/venv/bin/python" "${ORCH_RUNTIME_ENV}" orchestration orchestration-center \
        || fail_service "openan-orchestration-center.service" "${ORCHESTRATION_DIR}/backend.log"
    config_state_record "${ORCHESTRATION_DIR}" \
        "models.yaml=${ORCHESTRATION_DIR}/etc/config/models.yaml" "runtime.env=${ORCH_RUNTIME_ENV}"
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
    # "|| true": the installer runs with pipefail, so a pgrep without a match
    # would make an assignment from this function fail and end the script;
    # "no process yet" is the normal state of the first polling attempt.
    { pgrep -u "$(id -u)" -f "^${ORCHESTRATION_DIR}/venv/bin/python -m samples.start_agents_server$" 2>/dev/null || true; } | head -n 1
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
echo "[START] agents examples server (the addresses are those of the sample agent cards)..."
cd "${ORCHESTRATION_DIR}"
# The examples register their cards in registry-center and therefore need the
# managed environment of orchestration-center (AGENT_REGISTRY_URL, the
# integration token). Started without it every call fails authentication and
# registry-center bans this host for its cooldown, which also cuts off
# orchestration-center and the nginx entry.
run_with_runtime_env "${ORCH_RUNTIME_ENV}" \
    nohup "${ORCHESTRATION_DIR}/venv/bin/python" -m samples.start_agents_server > "${ORCHESTRATION_DIR}/agents-server.log" 2>&1 &
AGENTS_PID=""
# The examples count as running only when their process listens and none of
# the sample agents failed to initialize: an executor without its chat model
# settings does not stop the whole server (the host agent keeps running), but
# the examples are not usable then.
for attempt in $(seq 1 30); do
    # set -e with pipefail: no process found must not end the installation here.
    AGENTS_PID="$(examples_pid || true)"
    [ -n "${AGENTS_PID}" ] || break
    examples_listening "${AGENTS_PID}" && break
    sleep 1
done
examples_failed="$(grep -c 'Failed to initialize agent' "${ORCHESTRATION_DIR}/agents-server.log" 2>/dev/null || true)"
if [ -z "${AGENTS_PID}" ] || ! examples_listening "${AGENTS_PID}"; then
    # the installer runs with set -e: the command may fail once the server is gone
    [ -z "${AGENTS_PID}" ] || stop_examples "${AGENTS_PID}" || true
    AGENTS_PID=""
    echo "  [WARN] The agents examples server did not start: it stopped again before any of its servers listened." >&2
    echo "         Last lines of ${ORCHESTRATION_DIR}/agents-server.log:" >&2
    { tail -n 5 "${ORCHESTRATION_DIR}/agents-server.log" 2>/dev/null || true; } | cut -c1-200 >&2
elif [ "${examples_failed}" != "0" ]; then
    stop_examples "${AGENTS_PID}" || true
    AGENTS_PID=""
    echo "  [WARN] ${examples_failed} sample agent(s) failed to initialize, so the examples are not usable; the server was stopped again." >&2
    echo "         From ${ORCHESTRATION_DIR}/agents-server.log:" >&2
    { grep 'Failed to initialize agent' "${ORCHESTRATION_DIR}/agents-server.log" 2>/dev/null | head -n 3 || true; } | cut -c1-200 >&2
fi
echo "  PID: ${AGENTS_PID:-none}"
elif [ "${INSTALL_ORCHESTRATION}" = "true" ] && [ "${START_SAMPLE}" = "false" ]; then
echo "[SKIP] agents examples server skipped (use --sample to enable)."
fi

# Start nginx (the public entry on PUBLIC_BIND:PUBLIC_PORT)
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
require_nginx_port "${PUBLIC_PORT}"
echo "[START] nginx (${PUBLIC_SCHEME}://localhost:${PUBLIC_PORT})..."
if command -v systemctl >/dev/null 2>&1 && systemctl is-active nginx >/dev/null 2>&1; then
    echo "  [INFO] nginx is already running, reloading configuration..."
    run_sudo nginx -s reload 2>/dev/null || true
elif command -v systemctl >/dev/null 2>&1; then
    run_sudo systemctl start nginx 2>/dev/null || run_sudo nginx
else
    run_sudo nginx 2>/dev/null || true
fi
sleep 1
NGINX_PID="$(pgrep -f 'nginx: master' 2>/dev/null | head -1)" || NGINX_PID=""
if [ -n "${NGINX_PID}" ]; then
    echo "  [OK] nginx started (PID: ${NGINX_PID})"
else
    echo "  [WARN] Could not determine nginx master PID."
fi
verify_nginx_entry
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    verify_public_jwks
fi
fi

# =============================================================================
# Detect VPS IP for remote access display in summary. The advertised entry
# carries the port unless it is the default of the public scheme.
# =============================================================================
VPS_IP="$(hostname -I 2>/dev/null | awk '{print $1}')" || VPS_IP=""
[ -z "${VPS_IP}" ] && VPS_IP="localhost"
PUBLIC_ENTRY_URL="${PUBLIC_SCHEME}://${VPS_IP}"
case "${PUBLIC_SCHEME}:${PUBLIC_PORT}" in
    https:443|http:80) ;;
    *) PUBLIC_ENTRY_URL="${PUBLIC_ENTRY_URL}:${PUBLIC_PORT}" ;;
esac

# =============================================================================
# Summary (dynamic — only lists services that were actually started)
# =============================================================================
echo ""
echo "=========================================="
echo " All services started!"
echo "=========================================="

STOP_PIDS=""
if [ "${REGISTRY_STARTED}" = "true" ]; then
    if [ "${REGISTRY_VIA}" = "systemd" ]; then
        echo " registry-center:        ${REGISTRY_SCHEME}://127.0.0.1:5000  (systemd: openan-registry-center.service)"
    else
        echo " registry-center:        ${REGISTRY_SCHEME}://127.0.0.1:5000  (PID: ${REGISTRY_PID})"
        STOP_PIDS="${REGISTRY_PID}"
    fi
fi
if [ "${OC_STARTED}" = "true" ]; then
    if [ "${OC_VIA}" = "systemd" ]; then
        echo " orchestration backend:  ${ORCH_SCHEME}://127.0.0.1:5001  (systemd: openan-orchestration-center.service)"
    else
        echo " orchestration backend:  ${ORCH_SCHEME}://127.0.0.1:5001  (PID: ${OC_BACKEND_PID})"
        STOP_PIDS="${STOP_PIDS} ${OC_BACKEND_PID}"
    fi
fi
if [ -n "${AGENTS_PID}" ]; then
    echo " agents examples server: running (PID: ${AGENTS_PID}; addresses: the sample agent cards under orchestration-center/samples/agentcard)"
    STOP_PIDS="${STOP_PIDS} ${AGENTS_PID}"
fi
if [ -n "${NGINX_PID}" ]; then
    echo " nginx (public entry):   ${PUBLIC_ENTRY_URL}  (PID: ${NGINX_PID})"
fi

echo ""
echo " Configuration and database:"
echo "   input source:          ${CONFIG_INPUT_SOURCE} (flag > config.env > built-in default)"
echo "   private config:        ${CONFIG_FILE} (0600 when installer-generated)"
echo "   retained data:        reinstall over kept data=${REINSTALL_DETECTED} (true = etc/, data/ and log/ of the existing trees were reused)"
echo "   database:              ${DATABASE_TYPE}; internal=${DATABASE_INTERNAL}; location=${DB_LOCATION}"
if [ "${DATABASE_INTERNAL}" = "true" ]; then
    echo "   data directory:        ${DB_DATA_DIR} (pre-install data existed=${DB_DATA_EXISTED})"
    echo "   data retention:        existing data is preserved; selected users/databases are ensured without password rotation"
    [ -n "${DB_PID}" ] && echo "   database PID:          ${DB_PID}"
fi
if [ "${SELINUX_ADJUSTED}" = "true" ]; then
    echo "   SELinux:               httpd_can_network_connect=on (persistent)"
fi
echo "   schema/migration:      independently verified for each selected service after startup"
echo " Versions (flag > config.env > built-in default):"
if [ "${INSTALL_REGISTRY}" = "true" ]; then
    echo "   registry-center:       $(source_version_of "${REGISTRY_DIR}" "${REGISTRY_VERSION}") (requested ${REGISTRY_VERSION}, ${REGISTRY_VERSION_SOURCE}); tag pin + .source-version, GitHub archive tarballs have no stable SHA256"
fi
if [ "${INSTALL_ORCHESTRATION}" = "true" ]; then
    echo "   orchestration-center:  $(source_version_of "${ORCHESTRATION_DIR}" "${ORCHESTRATION_VERSION}") (requested ${ORCHESTRATION_VERSION}, ${ORCHESTRATION_VERSION_SOURCE})"
    echo "   web entry:             ${FRONTEND_DEPLOYED}"
fi
echo " Authentication and signing:"
if [ "${REGISTRY_STARTED}" = "true" ]; then
    echo "   registry identity:     token (owner.identity.mode=token, startup.strict.identity=true); provider=${REGISTRY_AUTH_MODE}"
    if [ "${REGISTRY_SIGN_ENABLED}" = "true" ]; then
        echo "   AgentCard signing:     enabled; ${SIGNING_SOURCE}; kid=${REGISTRY_SIGN_KID}"
        if [ -n "${REGISTRY_PUBLIC_BASE_URL}" ]; then
            echo "   JWKS (jku in signatures): ${REGISTRY_PUBLIC_BASE_URL%/}/rest/v1/registry-center/keys"
        else
            echo "   JWKS:                  /registry/rest/v1/registry-center/keys through nginx; REGISTRY_PUBLIC_BASE_URL is empty,"
            echo "                          so signatures carry no jku and consumers must pre-provision the trusted key"
        fi
    else
        echo "   AgentCard signing:     disabled (REGISTRY_SIGN_ENABLED=false); the JWKS endpoint answers 503 by design"
    fi
fi
if [ "${OC_STARTED}" = "true" ]; then
    echo "   OC accounts:           external.auth.mode=user. The initial 'admin' is created only on an empty user store"
    echo "                          and must change its password at the first web login; only after that does"
    echo "                          POST /api/orchestrate/api/v1/auth/token issue a Bearer token (403 before)."
fi
tls_summary
echo " Secrets (masked; full values exist only in the 0600 private files):"
for key in POSTGRES_PASSWORD MYSQL_ROOT_PASSWORD REGISTRY_DB_PASSWORD ORCH_DB_PASSWORD OC_ADMIN_INITIAL_PASSWORD REGISTRY_ACCESS_TOKEN INTEGRATION_TOKEN_HMAC_KEY INTEGRATION_FINGERPRINT_KEY; do
    if [ "${SECRET_VALUES[$key]+present}" = "present" ]; then
        echo "   ${key}=$(mask_secret "${SECRET_VALUES[$key]}") (source: ${SECRET_ORIGINS[$key]:-config})"
    fi
done
echo "   CERT_PASSWORD=$(mask_secret "${CERT_PASSWORD}") (source: ${CERT_PASSWORD_SOURCE}; keys the TLS private keys generated in this run)"

echo ""
echo " Service manager:"
if [ "${REGISTRY_VIA:-}" = "systemd" ] || [ "${OC_VIA:-}" = "systemd" ]; then
    echo "   systemd units (enabled at boot, Restart=always, managed env via EnvironmentFile=):"
    if [ "${REGISTRY_VIA:-}" = "systemd" ]; then echo "     openan-registry-center.service"; fi
    if [ "${OC_VIA:-}" = "systemd" ]; then echo "     openan-orchestration-center.service"; fi
    echo "     manage: sudo systemctl {status,restart,stop} <unit>    logs: journalctl -u <unit> -f"
else
    echo "   no systemd: services were started with nohup and do not survive a reboot."
    echo "               After a reboot re-run ./install.sh; it reuses config.env, credentials and data."
fi
if [ "${#RESTART_HINTS[@]}" -gt 0 ]; then
    echo ""
    echo " Configuration changed since the last installer start (never hot-reloaded):"
    for hint in "${RESTART_HINTS[@]}"; do
        echo "   ${hint}"
    done
    echo "   The restart in this run loaded them. Later manual edits of models.yaml, openan-runtime.env"
    echo "   or etc/sign_cert take effect only after the service is restarted."
fi

echo ""
echo " Logs:"
if [ "${REGISTRY_STARTED}" = "true" ]; then
    echo "   ${REGISTRY_DIR}/registry-center.log"
fi
if [ "${OC_STARTED}" = "true" ]; then
    echo "   ${ORCHESTRATION_DIR}/backend.log"
fi
if [ -n "${AGENTS_PID}" ]; then
    echo "   ${ORCHESTRATION_DIR}/agents-server.log"
fi

echo ""
# Trim leading/trailing whitespace from STOP_PIDS
STOP_PIDS="$(echo ${STOP_PIDS})"
if [ -n "${STOP_PIDS}" ]; then
    echo " To stop all: kill ${STOP_PIDS}"
fi
if [ -n "${SYSTEMD_UNITS_STARTED}" ]; then
    echo " To stop all: sudo systemctl stop${SYSTEMD_UNITS_STARTED}"
fi
if [ -n "${NGINX_PID}" ]; then
    echo "           nginx: sudo systemctl stop nginx  (or: sudo nginx -s stop)"
fi
echo ""
echo " Web entry and data lifecycle:"
if [ -n "${NGINX_PID}" ]; then
    echo "   entry:                 ${PUBLIC_ENTRY_URL} (/ -> web entry; /api/orchestrate/ -> orchestration-center; /registry/ -> registry-center)"
fi
echo "   ./uninstall.sh          removes the application, the nginx entry and the webroot; keeps SQL data, PKI,"
echo "                           config, <service>/data and <service>/log, the database packages and .python3.12/.node"
echo "   ./uninstall.sh --purge  also removes all of that after typing 'purge'; system nginx/Python/Node stay"
echo "   re-running ./install.sh reuses etc/, data/ and log/ of an existing installation (deploy only, no upgrade)"
echo "=========================================="
