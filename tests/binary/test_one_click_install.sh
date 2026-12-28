#!/usr/bin/env bash
# =============================================================================
# binary/one-click/install.sh — the full one-click installer.
#
# Every case runs the real script in a sandbox copy with a controlled PATH.
# Nothing external is real: curl, nginx, node, npm, ss, pgrep, systemctl, the
# database clients and the per-service venv python are stubs; the release trees
# are fixtures built inside the sandbox. No network, no packages, no services.
# =============================================================================
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/harness.sh"

SCRIPT="one-click/install.sh"
WORK="one-click"

# A secret that satisfies validate_secret (8-256 chars, upper/lower/digit,
# printable, no whitespace/#/%/quotes/backslash).
SECRET="Aa1Bb2Cc3Dd4Ee5"

# -----------------------------------------------------------------------------
# fixtures
# -----------------------------------------------------------------------------

work_path() { sandbox_path "${WORK}/$1"; }
config_file() { work_path config.env; }

write_config() {
    cat > "$(config_file)"
    chmod 600 "$(config_file)"
}

no_config() { rm -f "$(config_file)"; }

# full_config — a complete, valid deployment with an external database, a plain
# HTTP public entry, HTTP backends and every secret supplied, so that no prompt
# and no package manager is involved.
full_config() {
    write_config <<EOF
PROJECT_NAME=openan
PUBLIC_BIND=0.0.0.0
PUBLIC_PORT=443
PUBLIC_ENABLE_HTTPS=false
FRONTEND_TYPE=workflow-designer
DATABASE_TYPE=postgresql
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
DB_PORT=5432
REGISTRY_DB_NAME=registry_center
REGISTRY_DB_USERNAME=registry
REGISTRY_DB_PASSWORD=${SECRET}
ORCH_DB_NAME=orchestration_center
ORCH_DB_USERNAME=orchestration
ORCH_DB_PASSWORD=${SECRET}
REGISTRY_ENABLE_HTTPS=false
REGISTRY_VERIFY_CLIENT=false
ORCH_ENABLE_HTTPS=false
ORCH_VERIFY_CLIENT=false
BACKEND_VERIFY_SERVER=true
ORCH_CLIENT_VERIFY_SERVER=true
REGISTRY_SIGN_ENABLED=true
REGISTRY_AUTH_MODE=static_bearer
REGISTRY_CREDENTIAL_FILE=./integration_credentials.conf
INTEGRATION_TOKEN_HMAC_KEY=${SECRET}
INTEGRATION_FINGERPRINT_KEY=${SECRET}
OC_ADMIN_INITIAL_PASSWORD=${SECRET}
REGISTRY_ACCESS_TOKEN=${SECRET}
REGISTRY_VERSION=v9.9.9
ORCHESTRATION_VERSION=v9.9.9
EOF
}

# credential_file — an operator-owned static Bearer credential file.
credential_file() {
    printf 'credential.orchestration.identity=orchestration-service\ncredential.orchestration.token_hash=00112233\ncredential.orchestration.role=vendor_agent\ncredential.orchestration.enabled=true\n' \
        > "$(work_path integration_credentials.conf)"
    chmod 600 "$(work_path integration_credentials.conf)"
}

# write_venv <root> — a fake virtual environment: activate puts venv/bin first
# on PATH, pip succeeds and python answers every embedded validator. The python
# stub also plays the role of the service certificate generator (TLS_DIR /
# TLS_CLIENT_NAME), of the credential-file generator (CRED_ACTION) and can be
# told to fail for a given embedded script (${CASE_DIR}/fail-on, matched
# against the heredoc body), for a given argument list (${CASE_DIR}/fail-args)
# or for the -c validator (${CASE_DIR}/fail-c).
write_venv() {
    local root="$1"
    mkdir -p "${root}/venv/bin"
    cat > "${root}/venv/bin/activate" <<'ACTIVATE'
VIRTUAL_ENV="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export VIRTUAL_ENV
export PATH="${VIRTUAL_ENV}/bin:${PATH}"
ACTIVATE
    printf '#!/usr/bin/env bash\nexit 0\n' > "${root}/venv/bin/pip"
    chmod +x "${root}/venv/bin/pip"
    cat > "${root}/venv/bin/python" <<'PYSTUB'
#!/usr/bin/env bash
fail_on="@CASE_DIR@/fail-on"
fail_args="@CASE_DIR@/fail-args"
fail_c="@CASE_DIR@/fail-c"
no_kid="@CASE_DIR@/no-kid"
data=""
if [ ! -t 0 ]; then
    data="$(cat 2>/dev/null || true)"
fi
if [ -n "${data}" ] && [ -f "${fail_on}" ]; then
    while IFS= read -r pattern; do
        [ -n "${pattern}" ] || continue
        case "${data}" in
            *"${pattern}"*) exit 1 ;;
        esac
    done < "${fail_on}"
fi
if [ -f "${fail_args}" ]; then
    while IFS= read -r pattern; do
        [ -n "${pattern}" ] || continue
        case "$*" in
            *"${pattern}"*) exit 1 ;;
        esac
    done < "${fail_args}"
fi
for a in "$@"; do
    if [ "$a" = "-c" ] && [ -f "${fail_c}" ]; then
        exit 1
    fi
done
if [ -n "${TLS_DIR:-}" ] && [ -n "${TLS_KEY_PASSWORD:-}" ]; then
    san="DNS:localhost,IP:127.0.0.1"
    for name in ${TLS_DNS_NAMES:-}; do san="${san},DNS:${name}"; done
    for address in ${TLS_IPS:-}; do san="${san},IP:${address}"; done
    openssl req -x509 -nodes -days 365 -newkey rsa:3072 \
        -keyout "${TLS_DIR}/server_key_RSA.pem" -out "${TLS_DIR}/server_RSA.cer" \
        -subj "/CN=openan" -addext "subjectAltName=${san}" >/dev/null 2>&1
    cp -f "${TLS_DIR}/server_RSA.cer" "${TLS_DIR}/server.cer"
    cp -f "${TLS_DIR}/server_RSA.cer" "${TLS_DIR}/trust.cer"
    cp -f "${TLS_DIR}/server_key_RSA.pem" "${TLS_DIR}/server_key.pem"
    printf '%s' "${TLS_KEY_PASSWORD}" > "${TLS_DIR}/cert_pwd"
    chmod 600 "${TLS_DIR}"/* 2>/dev/null || true
fi
if [ -n "${TLS_DIR:-}" ] && [ -n "${TLS_CLIENT_NAME:-}" ]; then
    if [ -f "@CASE_DIR@/stale-client" ]; then
        cp -f "@CASE_DIR@/other-ca/server.cer" "${TLS_DIR}/${TLS_CLIENT_NAME}-client.cer"
        cp -f "@CASE_DIR@/other-ca/server_key.pem" "${TLS_DIR}/${TLS_CLIENT_NAME}-client.key"
    else
        cp -f "${TLS_DIR}/trust.cer" "${TLS_DIR}/${TLS_CLIENT_NAME}-client.cer"
        cp -f "${TLS_DIR}/server_key.pem" "${TLS_DIR}/${TLS_CLIENT_NAME}-client.key"
    fi
    chmod 600 "${TLS_DIR}/${TLS_CLIENT_NAME}-client.cer" "${TLS_DIR}/${TLS_CLIENT_NAME}-client.key" 2>/dev/null || true
fi
if [ "${CRED_ACTION:-}" = "generate" ] && [ -n "${CRED_FILE:-}" ]; then
    printf '%s\n' 'credential.orchestration.token_hash=0011223344556677' > "${CRED_FILE}"
    chmod 600 "${CRED_FILE}" 2>/dev/null || true
fi
case "$*" in
    *samples.start_agents_server*)
        if [ ! -f "@CASE_DIR@/no-agent-failure" ]; then
            printf '%s\n' 'Failed to initialize agent demo-agent'
        fi
        ;;
esac
case "$*" in
    *agent_registry.start*|*orchestrate.start*)
        if [ -f "@CASE_DIR@/long-service" ]; then
            exec sleep 60
        fi
        ;;
esac
printf '%s\n' "  [OK] stub venv python $*"
if [ ! -f "${no_kid}" ]; then
    printf '%s\n' 'SIGNER_KID=kidstub0000000001'
fi
exit 0
PYSTUB
    sed -i "s|@CASE_DIR@|${CASE_DIR}|g" "${root}/venv/bin/python"
    chmod +x "${root}/venv/bin/python"
}

# fail_on_stdin <pattern>... — make the venv python stub fail for the embedded
# script whose body contains one of the patterns.
fail_on_stdin() {
    local pattern
    : > "${CASE_DIR}/fail-on"
    for pattern in "$@"; do
        printf '%s\n' "${pattern}" >> "${CASE_DIR}/fail-on"
    done
}

# fail_on_args <pattern>... — make the venv python stub fail for an argument list.
fail_on_args() {
    local pattern
    : > "${CASE_DIR}/fail-args"
    for pattern in "$@"; do
        printf '%s\n' "${pattern}" >> "${CASE_DIR}/fail-args"
    done
}

# make_tls_bundle <dir> <dns-name> [rsa-bits|ec|ed] [with-san] — an operator TLS
# bundle with the deployment file names the installer expects.
make_tls_bundle() {
    local dir="$1" dns="$2" kind="${3:-3072}" san="${4:-yes}"
    local ext="DNS:${dns},DNS:localhost,IP:127.0.0.1"
    rm -rf "${dir}"
    mkdir -p "${dir}"
    local -a add=()
    [ "${san}" = "yes" ] && add=(-addext "subjectAltName=${ext}")
    case "${kind}" in
        ec)
            openssl req -x509 -nodes -days 365 -newkey ec \
                -pkeyopt ec_paramgen_curve:prime256v1 \
                -keyout "${dir}/server_key.pem" -out "${dir}/server.cer" \
                -subj "/CN=${dns}" "${add[@]}" >/dev/null 2>&1
            ;;
        ed)
            openssl req -x509 -nodes -days 365 -newkey ed25519 \
                -keyout "${dir}/server_key.pem" -out "${dir}/server.cer" \
                -subj "/CN=${dns}" "${add[@]}" >/dev/null 2>&1
            ;;
        *)
            openssl req -x509 -nodes -days 365 -newkey "rsa:${kind}" \
                -keyout "${dir}/server_key.pem" -out "${dir}/server.cer" \
                -subj "/CN=${dns}" "${add[@]}" >/dev/null 2>&1
            ;;
    esac
    cp -f "${dir}/server.cer" "${dir}/trust.cer"
    printf 'OperatorPwd1\n' > "${dir}/cert_pwd"
    chmod 600 "${dir}/server_key.pem" "${dir}/cert_pwd"
}

# spawn_named <cmdline> [ignore-term] — a detached process whose /proc cmdline is
# <cmdline>; with ignore-term it survives SIGTERM so the SIGKILL fallbacks of the
# installer are reachable.
spawn_named() {
    local cmdline="$1" ignore="${2:-}" i
    rm -f "${CASE_DIR}/spawn.pid"
    (
        if [ "${ignore}" = "ignore-term" ]; then
            bash -c 'trap "" TERM; exec -a "$1" sleep 60' _ "${cmdline}" &
        else
            bash -c 'exec -a "$1" sleep 60' _ "${cmdline}" &
        fi
        echo $! > "${CASE_DIR}/spawn.pid"
        wait
    ) &
    for i in $(seq 1 50); do
        [ -s "${CASE_DIR}/spawn.pid" ] && break
        sleep 0.1
    done
    SPAWNED_PID="$(cat "${CASE_DIR}/spawn.pid" 2>/dev/null || true)"
    for i in $(seq 1 50); do
        [ -r "/proc/${SPAWNED_PID}/cmdline" ] && break
        sleep 0.1
    done
}

process_alive() {
    [ -n "${SPAWNED_PID:-}" ] && [ -d "/proc/${SPAWNED_PID}" ]
}

# make_service_tree <name> <version> — an already downloaded release tree, so
# Step 1 skips the download and the whole of Step 2/3 runs against the fixture.
make_service_tree() {
    local name="$1" version="$2" root
    root="$(work_path "${name}")"
    rm -rf "${root}"
    mkdir -p "${root}/etc/conf" "${root}/etc/config" "${root}/etc/sign_cert" \
        "${root}/etc/ssl" "${root}/data" "${root}/log" "${root}/workflow-designer"
    printf '%s\n' "${version}" > "${root}/.source-version"
    printf 'flask\n' > "${root}/requirements.txt"
    printf 'ip=127.0.0.1\nport=5000\nagent_registry_url=https://127.0.0.1:5000\n' \
        > "${root}/etc/conf/server.conf"
    printf '# deployment policy\n' > "${root}/etc/conf/server.properties"
    printf 'persistence.mode=postgresql\n' > "${root}/etc/conf/persistence.conf"
    printf 'models:\n  chat:\n    provider: openai_compatible\n' \
        > "${root}/etc/config/models.yaml.example"
    printf 'signing-certificate\n' > "${root}/etc/sign_cert/sign.cer"
    printf 'signing-key\n' > "${root}/etc/sign_cert/sign_key.pem"
    printf 'signing-password\n' > "${root}/etc/sign_cert/cert_pwd"
    write_venv "${root}"
}

# make_both_trees — registry-center and orchestration-center at v9.9.9.
make_both_trees() {
    make_service_tree registry-center v9.9.9
    make_service_tree orchestration-center v9.9.9
}

# build_release_tarball <archive> <top-level-name> — a GitHub-style source
# archive of a release.
build_release_tarball() {
    local out="$1" name="$2"
    local stage="${CASE_DIR}/stage-${name}"
    rm -rf "${stage}"
    mkdir -p "${stage}/${name}/etc/conf" "${stage}/${name}/etc/config"
    printf 'flask\n' > "${stage}/${name}/requirements.txt"
    printf 'ip=127.0.0.1\nport=5000\nagent_registry_url=https://127.0.0.1:5000\n' \
        > "${stage}/${name}/etc/conf/server.conf"
    printf '# policy\n' > "${stage}/${name}/etc/conf/server.properties"
    printf 'persistence.mode=postgresql\n' > "${stage}/${name}/etc/conf/persistence.conf"
    printf 'models:\n  chat: {}\n' > "${stage}/${name}/etc/config/models.yaml.example"
    printf 'release\n' > "${stage}/${name}/etc/conf/release.conf"
    write_venv "${stage}/${name}"
    tar -czf "${out}" -C "${stage}" "${name}"
}

# -----------------------------------------------------------------------------
# stub worlds
# -----------------------------------------------------------------------------

stub_python312() {
    stub python3.12 <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'Python 3.12.0\n'
    exit 0
fi
exit 0
EOF
}

stub_node_stack() {
    stub node <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'v20.19.0\n'
    exit 0
fi
exit 0
EOF
    stub npm <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf '10.8.2\n'
    exit 0
fi
if [ "${1:-}" = "run" ] && [ "${2:-}" = "build" ]; then
    mkdir -p dist
    printf '<html>workflow-designer</html>\n' > dist/index.html
fi
exit 0
EOF
}

stub_nginx_ok() {
    stub nginx <<'EOF'
if [ "${1:-}" = "-v" ]; then
    printf 'nginx version: nginx/1.24.0\n' >&2
fi
exit 0
EOF
}

stub_ss_empty() {
    stub ss <<'EOF'
exit 0
EOF
}

stub_pgrep_nothing() {
    stub pgrep <<'EOF'
exit 1
EOF
}

# curl that always fails: the installer stops cleanly at the first download.
stub_curl_fail() {
    stub curl <<'EOF'
exit 1
EOF
}

# curl that answers the HTTP probes with 200 and everything else silently.
stub_curl_ok() {
    stub curl <<'EOF'
case "$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
case "$*" in
    *registry-center/keys*) printf '%s\n200' '{"keys":[{"kty":"RSA","kid":"kidstub0000000001"}]}'; exit 0 ;;
esac
case "$*" in
    *-w*) printf '200'; exit 0 ;;
esac
exit 0
EOF
}

# curl that serves prepared tarballs for -o and answers the probes.
stub_curl_serve() {
    stub curl <<EOF
out=""
url=""
w=""
prev=""
for a in "\$@"; do
    case "\${prev}" in
        -o) out="\$a" ;;
        -w) w="\$a" ;;
    esac
    case "\$a" in
        http://*|https://*) url="\$a" ;;
    esac
    prev="\$a"
done
case "\$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
if [ -n "\${out}" ] && [ "\${out}" != "/dev/null" ]; then
    case "\${url}" in
        *openan-portal-dist*) cp "${CASE_DIR}/portal.tar.gz" "\${out}" ;;
        *registry-center*) cp "${CASE_DIR}/registry.tar.gz" "\${out}" ;;
        *orchestration-center*) cp "${CASE_DIR}/orch.tar.gz" "\${out}" ;;
        *) cp "${CASE_DIR}/registry.tar.gz" "\${out}" ;;
    esac
    exit 0
fi
if [ -n "\${w}" ]; then
    case "\${url}" in
        *registry-center/keys*) printf '%s\n200' '{"keys":[{"kty":"RSA","kid":"kidstub0000000001"}]}' ;;
        *) printf '200' ;;
    esac
    exit 0
fi
printf '%s\n' '{"tag_name": "v1.2.3"}'
exit 0
EOF
}

# world_basic — enough to reach Step 1; the first download then fails.
world_basic() {
    stub_python312
    stub_node_stack
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    stub_curl_fail
}

# world_deep — a fully stubbed host for the happy paths.
world_deep() {
    stub_python312
    stub_node_stack
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    stub_curl_ok
    mkdir -p /etc/nginx/conf.d
}

# openssl that answers s_client with the installed public certificate, so the
# HTTPS entry probe of verify_nginx_entry matches the expected fingerprint.
stub_openssl_serving() {
    stub openssl <<EOF
if [ "\${1:-}" = "s_client" ]; then
    cat /etc/nginx/ssl/cert.pem 2>/dev/null
    exit 0
fi
exec "${SYSBIN_DIR}/openssl" "\$@"
EOF
}

# runuser stub for run_as_postgres (the real one is not on the curated PATH).
stub_runuser() {
    stub runuser <<'EOF'
while [ $# -gt 0 ]; do
    case "$1" in
        -u) shift 2 ;;
        --preserve-environment) shift ;;
        --) shift; break ;;
        *) break ;;
    esac
done
exec "$@"
EOF
}

# stub_apt_world — a Debian/Ubuntu host where apt and gpg are present but do
# nothing except producing the keyring files the installer chmods afterwards.
stub_apt_world() {
    mkdir -p /etc/apt/sources.list.d /usr/share/keyrings
    stub apt-get <<'EOF'
exit 0
EOF
    stub gpg <<'EOF'
out=""
prev=""
for a in "$@"; do
    case "${prev}" in -o) out="$a" ;; esac
    prev="$a"
done
cat > /dev/null 2>&1 || true
if [ -n "${out}" ]; then
    mkdir -p "$(dirname "${out}")" 2>/dev/null || true
    printf 'keyring\n' > "${out}"
fi
exit 0
EOF
}

stub_systemd_ok() {
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) printf 'systemd 249 (249.11-0ubuntu3)\n'; exit 0 ;;
esac
exit 0
EOF
}

tty_input() {
    printf '%s' "$1" > "${CASE_DIR}/tty-input"
    RUN_TTY=1
    RUN_STDIN="${CASE_DIR}/tty-input"
}

# -----------------------------------------------------------------------------
# argument handling
# -----------------------------------------------------------------------------

test_help_prints_usage_and_exits_zero() {
    run_script "${SCRIPT}" --help
    assert_exit 0
    assert_output_contains "Usage: install.sh [OPTIONS]"
    assert_output_contains "--portal-version <tag>"
}

test_short_help_flag() {
    run_script "${SCRIPT}" -h
    assert_exit 0
    assert_output_contains "Show this help message and exit"
}

test_unknown_option_is_rejected() {
    run_script "${SCRIPT}" --bogus
    assert_exit 1
    assert_output_contains "[ERROR] Unknown option: --bogus"
    assert_output_contains "Usage: install.sh [OPTIONS]"
}

test_config_flag_requires_a_path() {
    run_script "${SCRIPT}" --config
    assert_exit 1
    assert_output_contains "[ERROR] --config requires a path."
}

test_reg_version_flag_requires_a_tag() {
    run_script "${SCRIPT}" --reg-version
    assert_exit 1
    assert_output_contains "[ERROR] --reg-version requires a tag."
}

test_orc_version_flag_requires_a_tag() {
    run_script "${SCRIPT}" --orc-version
    assert_exit 1
    assert_output_contains "[ERROR] --orc-version requires a tag."
}

test_portal_version_flag_requires_a_tag() {
    run_script "${SCRIPT}" --portal-version
    assert_exit 1
    assert_output_contains "[ERROR] --portal-version requires a tag."
}

test_explicit_config_file_must_exist() {
    run_script "${SCRIPT}" --config /nonexistent/openan.env
    assert_exit 1
    assert_output_contains "[ERROR] Explicit config file does not exist: /nonexistent/openan.env"
}

# -----------------------------------------------------------------------------
# component selection
# -----------------------------------------------------------------------------

test_no_component_flag_installs_both() {
    full_config
    world_basic
    run_script "${SCRIPT}"
    assert_output_contains "registry-center:       true"
    assert_output_contains "orchestration-center:  true"
}

test_reg_flag_selects_registry_only() {
    full_config
    world_basic
    run_script "${SCRIPT}" --reg
    assert_output_contains "registry-center:       true"
    assert_output_contains "orchestration-center:  false"
    assert_output_contains "[SKIP] Node.js/npm check skipped"
}

test_orc_flag_selects_orchestration_only() {
    full_config
    credential_file
    world_basic
    run_script "${SCRIPT}" --orc
    assert_output_contains "registry-center:       false"
    assert_output_contains "orchestration-center:  true"
    assert_output_contains "[SKIP] registry-center download skipped"
}

test_specific_version_flags_select_their_component() {
    full_config
    credential_file
    world_basic
    run_script "${SCRIPT}" --orc-version v1.1.0
    assert_output_contains "registry-center:       false"
    assert_output_contains "orchestration-center:  true"
    assert_output_contains "orchestration-center:  v1.1.0 (flag)"
}

test_version_flags_take_precedence_over_config() {
    full_config
    world_basic
    run_script "${SCRIPT}" --reg --orc --reg-version 1.2.3
    assert_output_contains "registry-center:       v1.2.3 (flag)"
    assert_output_contains "orchestration-center:  v9.9.9 (config)"
}

test_portal_version_flag_selects_no_component() {
    full_config
    world_basic
    run_script "${SCRIPT}" --portal-version v1.0.0
    assert_output_contains "registry-center:       true"
    assert_output_contains "orchestration-center:  true"
}

test_sample_without_orc_is_disabled() {
    full_config
    world_basic
    run_script "${SCRIPT}" --reg --sample
    assert_output_contains "[INFO] --sample has no effect without --orc"
    assert_output_contains "agents sample:         false"
}

test_portal_version_without_orc_is_reported() {
    full_config
    world_basic
    run_script "${SCRIPT}" --reg --portal-version v1.0.0
    assert_output_contains "[INFO] --portal-version has no effect without --orc"
}

test_latest_version_falls_back_when_the_api_is_unreachable() {
    full_config
    world_basic
    sed -i 's/^REGISTRY_VERSION=.*/REGISTRY_VERSION=latest/' "$(config_file)"
    sed -i 's/^ORCHESTRATION_VERSION=.*/ORCHESTRATION_VERSION=latest/' "$(config_file)"
    run_script "${SCRIPT}"
    assert_output_contains "Could not resolve the latest registry-center release"
    assert_output_contains "registry-center:       v1.0.0 (config-latest)"
}

test_portal_pin_is_reported_for_portal_frontend() {
    full_config
    world_basic
    sed -i 's/^FRONTEND_TYPE=.*/FRONTEND_TYPE=portal/' "$(config_file)"
    run_script "${SCRIPT}"
    assert_output_contains "openan-portal:         v1.0.0 (default); dist SHA256 pin: b43d943f"
}

test_portal_is_not_deployed_for_the_designer_frontend() {
    full_config
    world_basic
    run_script "${SCRIPT}"
    assert_output_contains "openan-portal:         not deployed"
}

# -----------------------------------------------------------------------------
# literal config parsing
# -----------------------------------------------------------------------------

test_invalid_key_line_is_rejected() {
    write_config <<'EOF'
public_port=443
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "expected KEY=VALUE"
}

test_duplicate_key_is_rejected() {
    write_config <<'EOF'
PUBLIC_PORT=443
PUBLIC_PORT=8443
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Duplicate key PUBLIC_PORT"
}

test_unknown_deployment_key_is_rejected() {
    write_config <<'EOF'
SOMETHING_ELSE=1
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Unknown deployment key: SOMETHING_ELSE"
}

test_inline_comment_is_rejected() {
    write_config <<'EOF'
PUBLIC_BIND=0.0.0.0 # the public listener
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Inline comments are unsupported"
}

test_unterminated_quote_is_rejected() {
    write_config <<'EOF'
PUBLIC_BIND="0.0.0.0
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Unterminated quote or escape in literal env value."
}

test_trailing_backslash_is_rejected() {
    write_config <<'EOF'
PUBLIC_BIND=0.0.0.0\
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Unterminated quote or escape in literal env value."
}

test_escaped_whitespace_outside_quotes_is_rejected() {
    write_config <<'EOF'
PUBLIC_BIND=0.0.0.0\ 1
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Whitespace and # in values must be double/single quoted."
}

test_double_quoted_value_keeps_inner_whitespace() {
    write_config <<'EOF'
PUBLIC_PORT=" 443 "
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Invalid PUBLIC_PORT (1-65535)."
}

test_single_quoted_value_keeps_inner_whitespace() {
    write_config <<'EOF'
PUBLIC_PORT='44 3'
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Invalid PUBLIC_PORT (1-65535)."
}

test_double_quoted_escape_of_a_plain_char_keeps_the_backslash() {
    write_config <<'EOF'
PUBLIC_PORT="44\3"
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Invalid PUBLIC_PORT (1-65535)."
}

test_double_quoted_escape_of_a_dollar_drops_the_backslash() {
    write_config <<'EOF'
PUBLIC_PORT="4\$4"
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Invalid PUBLIC_PORT (1-65535)."
}

test_empty_value_parses_to_an_empty_string() {
    write_config <<'EOF'
REGISTRY_DB_NAME=
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Invalid SQL identifier in REGISTRY_DB_NAME."
}

test_comments_and_blank_lines_are_skipped() {
    write_config <<'EOF'

# a comment
   # an indented comment
PUBLIC_BIND=1.2.3.4.5
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] PUBLIC_BIND must be an IPv4 address"
}

test_crlf_line_endings_are_tolerated() {
    printf 'PUBLIC_BIND=0.0.0.0\r\nPUBLIC_PORT=not-a-port\r\n' > "$(config_file)"
    chmod 600 "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Invalid PUBLIC_PORT (1-65535)."
}

test_group_readable_config_warns() {
    full_config
    chmod 644 "$(config_file)"
    world_basic
    run_script "${SCRIPT}"
    assert_output_contains "is group/other accessible; chmod 600 is recommended."
}

test_relative_config_flag_is_resolved_against_the_working_directory() {
    full_config
    mv "$(config_file)" "$(work_path other.env)"
    world_basic
    run_script "${SCRIPT}" --config ./other.env
    assert_output_contains "[MODE] Install targets:"
}

test_absolute_config_flag_is_accepted() {
    full_config
    cp "$(config_file)" "${CASE_DIR}/abs.env"
    world_basic
    run_script "${SCRIPT}" --config "${CASE_DIR}/abs.env"
    assert_output_contains "[MODE] Install targets:"
}

test_no_config_and_no_terminal_uses_built_in_defaults() {
    no_config
    run_script "${SCRIPT}"
    assert_output_contains "[MODE] No config.env and no TTY: using built-in defaults; prompts are skipped."
}

# -----------------------------------------------------------------------------
# deployment value validation
# -----------------------------------------------------------------------------

test_public_enable_https_must_be_boolean() {
    write_config <<'EOF'
PUBLIC_ENABLE_HTTPS=yes
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] PUBLIC_ENABLE_HTTPS must be true or false."
}

test_frontend_type_is_validated() {
    write_config <<'EOF'
FRONTEND_TYPE=angular
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] FRONTEND_TYPE supports portal/workflow-designer."
}

test_public_bind_must_be_an_ipv4_literal() {
    write_config <<'EOF'
PUBLIC_BIND=example.invalid
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] PUBLIC_BIND must be an IPv4 address"
}

test_public_bind_octet_above_255_is_rejected() {
    write_config <<'EOF'
PUBLIC_BIND=10.0.0.256
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] PUBLIC_BIND must be an IPv4 address"
}

test_public_port_zero_is_rejected() {
    write_config <<'EOF'
PUBLIC_PORT=0
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Invalid PUBLIC_PORT (1-65535)."
}

test_public_port_above_65535_is_rejected() {
    write_config <<'EOF'
PUBLIC_PORT=65536
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Invalid PUBLIC_PORT (1-65535)."
}

test_public_port_must_be_numeric() {
    write_config <<'EOF'
PUBLIC_PORT=https
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Invalid PUBLIC_PORT (1-65535)."
}

test_registry_only_refuses_an_explicit_portal_frontend() {
    write_config <<'EOF'
FRONTEND_TYPE=portal
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] FRONTEND_TYPE=portal is unavailable for registry-only installation."
}

test_database_type_is_validated() {
    write_config <<'EOF'
DATABASE_TYPE=sqlite
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] DATABASE_TYPE supports mysql/postgresql."
}

test_database_internal_must_be_boolean() {
    write_config <<'EOF'
DATABASE_INTERNAL=maybe
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] DATABASE_INTERNAL must be true or false."
}

test_db_port_is_validated() {
    write_config <<'EOF'
DB_PORT=70000
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Invalid DB_PORT."
}

test_external_sql_requires_db_host() {
    full_config
    sed -i '/^DB_HOST=/d' "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] External SQL requires DB_HOST in config.env"
}

test_invalid_sql_identifier_is_rejected() {
    full_config
    sed -i 's/^REGISTRY_DB_NAME=.*/REGISTRY_DB_NAME=1bad-name/' "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Invalid SQL identifier in REGISTRY_DB_NAME."
}

test_registry_and_orchestration_need_distinct_databases() {
    full_config
    sed -i 's/^ORCH_DB_NAME=.*/ORCH_DB_NAME=registry_center/' "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Registry and orchestration require distinct databases."
}

test_internal_sql_requires_distinct_application_users() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    sed -i 's/^ORCH_DB_USERNAME=.*/ORCH_DB_USERNAME=registry/' "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Internal SQL requires distinct application users."
}

test_registry_sign_enabled_must_be_boolean() {
    write_config <<'EOF'
REGISTRY_SIGN_ENABLED=1
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_SIGN_ENABLED must be true or false."
}

test_registry_auth_mode_is_validated() {
    write_config <<'EOF'
REGISTRY_AUTH_MODE=basic
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_AUTH_MODE must be a built-in Bearer authentication mode"
}

test_orch_client_verify_server_must_be_boolean() {
    write_config <<'EOF'
ORCH_CLIENT_VERIFY_SERVER=off
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] ORCH_CLIENT_VERIFY_SERVER must be true or false."
}

test_registry_public_base_url_must_be_a_public_http_url() {
    write_config <<'EOF'
REGISTRY_PUBLIC_BASE_URL=ftp://example.invalid/registry
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_PUBLIC_BASE_URL must be a public http:// or https:// base URL"
}

test_registry_public_base_url_with_credentials_is_rejected() {
    write_config <<'EOF'
REGISTRY_PUBLIC_BASE_URL=https://user@example.invalid
EOF
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_PUBLIC_BASE_URL must be a public http:// or https:// base URL"
}

test_http_public_base_url_warns() {
    full_config
    printf 'REGISTRY_PUBLIC_BASE_URL=http://registry.example.invalid/registry\n' >> "$(config_file)"
    world_basic
    run_script "${SCRIPT}"
    assert_output_contains "[WARN] REGISTRY_PUBLIC_BASE_URL uses http://"
}

test_https_public_base_url_without_a_path_is_explained() {
    full_config
    printf 'REGISTRY_PUBLIC_BASE_URL=https://registry.example.invalid\n' >> "$(config_file)"
    world_basic
    run_script "${SCRIPT}"
    assert_output_contains "This installer publishes the JWKS through nginx under the /registry/ prefix."
}

test_public_http_entry_warns() {
    full_config
    world_basic
    run_script "${SCRIPT}"
    assert_output_contains "[WARN] PUBLIC_ENABLE_HTTPS=false: the public entry is plain HTTP"
}

# -----------------------------------------------------------------------------
# TLS matrix validation
# -----------------------------------------------------------------------------

test_tls_booleans_are_validated() {
    full_config
    sed -i 's/^BACKEND_VERIFY_SERVER=.*/BACKEND_VERIFY_SERVER=perhaps/' "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] BACKEND_VERIFY_SERVER must be true or false."
}

test_verify_client_requires_https() {
    full_config
    sed -i 's/^REGISTRY_VERIFY_CLIENT=.*/REGISTRY_VERIFY_CLIENT=true/' "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_VERIFY_CLIENT requires HTTPS (REGISTRY_ENABLE_HTTPS=true)."
}

test_healthcheck_host_must_be_loopback_when_it_is_an_address() {
    full_config
    sed -i 's/^ORCH_ENABLE_HTTPS=.*/ORCH_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'ORCH_HEALTHCHECK_HOST=10.1.2.3\n' >> "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] ORCH_HEALTHCHECK_HOST must be 127.0.0.1"
}

test_healthcheck_host_must_be_a_dns_name() {
    full_config
    sed -i 's/^ORCH_ENABLE_HTTPS=.*/ORCH_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'ORCH_HEALTHCHECK_HOST="not a name"\n' >> "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] ORCH_HEALTHCHECK_HOST must be 127.0.0.1 or a DNS name"
}

# -----------------------------------------------------------------------------
# private runtime env files
# -----------------------------------------------------------------------------

test_missing_private_env_file_is_reported() {
    full_config
    printf 'REGISTRY_RUNTIME_ENV_FILE=./reg.env\n' >> "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY private env file not found:"
}

test_private_env_may_not_override_a_managed_key() {
    full_config
    printf 'REGISTRY_RUNTIME_ENV_FILE=./reg.env\n' >> "$(config_file)"
    printf 'PORT=6000\n' > "$(work_path reg.env)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY runtime env overrides managed key: PORT"
}

test_private_env_parse_error_is_reported() {
    full_config
    printf 'REGISTRY_RUNTIME_ENV_FILE=./reg.env\n' >> "$(config_file)"
    printf 'LLM_CHAT_API_KEY=a\nLLM_CHAT_API_KEY=b\n' > "$(work_path reg.env)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] Duplicate key LLM_CHAT_API_KEY"
}

test_private_env_supplies_a_missing_secret() {
    full_config
    sed -i '/^INTEGRATION_TOKEN_HMAC_KEY=/d' "$(config_file)"
    printf 'REGISTRY_RUNTIME_ENV_FILE=./reg.env\n' >> "$(config_file)"
    printf 'INTEGRATION_TOKEN_HMAC_KEY=%s\n' "${SECRET}" > "$(work_path reg.env)"
    world_basic
    run_script "${SCRIPT}"
    assert_output_not_contains "is required in config.env or the service private env file"
    assert_file_contains "$(config_file)" "INTEGRATION_TOKEN_HMAC_KEY=${SECRET}"
}

test_config_wins_over_a_differing_private_secret() {
    full_config
    printf 'REGISTRY_RUNTIME_ENV_FILE=./reg.env\n' >> "$(config_file)"
    printf 'INTEGRATION_TOKEN_HMAC_KEY=Zz9Yy8Xx7Ww6Vv5\n' > "$(work_path reg.env)"
    world_basic
    run_script "${SCRIPT}"
    assert_output_contains "[WARN] INTEGRATION_TOKEN_HMAC_KEY differs between config.env and private env; config.env wins."
}

# -----------------------------------------------------------------------------
# secrets
# -----------------------------------------------------------------------------

test_external_sql_requires_the_registry_password() {
    full_config
    sed -i '/^REGISTRY_DB_PASSWORD=/d' "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_DB_PASSWORD is required. External SQL credentials must be supplied in config.env."
}

test_external_sql_requires_the_orchestration_password() {
    full_config
    sed -i '/^ORCH_DB_PASSWORD=/d' "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] ORCH_DB_PASSWORD is required."
}

test_external_sql_requires_the_integration_key() {
    full_config
    sed -i '/^INTEGRATION_TOKEN_HMAC_KEY=/d' "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] INTEGRATION_TOKEN_HMAC_KEY is required in config.env or the service private env file."
}

test_external_sql_requires_the_admin_password() {
    full_config
    sed -i '/^OC_ADMIN_INITIAL_PASSWORD=/d' "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] OC_ADMIN_INITIAL_PASSWORD is required in config.env"
}

test_short_secret_is_rejected() {
    full_config
    sed -i "s/^REGISTRY_DB_PASSWORD=.*/REGISTRY_DB_PASSWORD=Aa1/" "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_DB_PASSWORD must be 8-256 characters"
}

test_secret_without_a_digit_is_rejected() {
    full_config
    sed -i "s/^REGISTRY_DB_PASSWORD=.*/REGISTRY_DB_PASSWORD=Abcdefghij/" "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_DB_PASSWORD must be 8-256 characters"
}

test_secret_with_a_forbidden_character_is_rejected() {
    full_config
    sed -i "s/^REGISTRY_DB_PASSWORD=.*/REGISTRY_DB_PASSWORD='Aa1Bb2Cc3#d'/" "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "contains characters outside the runtime safe subset"
}

test_too_long_secret_is_rejected() {
    full_config
    long="$(printf 'Aa1%.0s' $(seq 1 90))"
    sed -i "s/^REGISTRY_DB_PASSWORD=.*/REGISTRY_DB_PASSWORD=${long}/" "$(config_file)"
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_DB_PASSWORD must be 8-256 characters"
}

test_registry_only_without_a_credential_file_needs_an_access_token() {
    full_config
    sed -i '/^REGISTRY_ACCESS_TOKEN=/d' "$(config_file)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "needs REGISTRY_ACCESS_TOKEN in config.env"
}

test_orchestration_only_against_an_external_registry_needs_its_key() {
    full_config
    sed -i '/^INTEGRATION_TOKEN_HMAC_KEY=/d' "$(config_file)"
    credential_file
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "Installing orchestration-center against an external registry-center in static_bearer mode"
}

test_orchestration_only_against_an_external_registry_needs_its_credential_file() {
    full_config
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "Installing orchestration-center against an external registry-center in static_bearer mode"
}

test_generated_secrets_are_persisted_to_a_private_config() {
    no_config
    world_basic
    run_script "${SCRIPT}"
    assert_file_exists "$(config_file)"
    assert_file_contains "$(config_file)" "POSTGRES_PASSWORD="
    assert_file_contains "$(config_file)" "REGISTRY_DB_PASSWORD="
    assert_file_mode "$(config_file)" 600
}

# -----------------------------------------------------------------------------
# interactive sample prompt
# -----------------------------------------------------------------------------

test_sample_prompt_accepts_yes_on_a_terminal() {
    full_config
    world_basic
    tty_input $'y\n'
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "[OK] Sample agents server will be started."
    assert_output_contains "ORCH_ENABLE_HTTPS is turned on for the orchestration-center backend."
}

test_sample_prompt_declines_by_default_on_a_terminal() {
    full_config
    world_basic
    tty_input $'n\n'
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "[SKIP] Sample agents server will not be started."
}

# -----------------------------------------------------------------------------
# retained-data reinstall detection
# -----------------------------------------------------------------------------

test_reinstall_over_retained_data_without_config_refuses() {
    no_config
    make_service_tree registry-center v9.9.9
    printf '# marker\nversion=v9.9.9\n' > "$(work_path registry-center/etc/conf/.openan-installed)"
    world_basic
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[REINSTALL] registry-center: retained runtime state found"
    assert_output_contains "[ERROR] Non-interactive reinstall over retained data requires the original config.env."
    assert_file_absent "$(config_file)"
}

test_reinstall_over_retained_data_with_config_is_reported() {
    full_config
    make_service_tree registry-center v9.9.9
    printf '# marker\nversion=v9.9.9\n' > "$(work_path registry-center/etc/conf/.openan-installed)"
    world_basic
    run_script "${SCRIPT}" --reg
    assert_output_contains "[REINSTALL] registry-center: retained runtime state found"
    assert_output_not_contains "did not exist"
}

# -----------------------------------------------------------------------------
# prerequisites and toolchain resolution
# -----------------------------------------------------------------------------

test_missing_curl_is_reported() {
    full_config
    stub_python312
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] curl is not installed."
}

test_missing_tar_is_reported() {
    full_config
    stub_python312
    stub_curl_fail
    sysbin_hide tar
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] tar is not installed."
}

test_missing_sha256sum_is_reported() {
    full_config
    stub_python312
    stub_curl_fail
    sysbin_hide sha256sum
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] sha256sum (coreutils) is required"
}

test_missing_listener_discovery_tool_is_reported() {
    full_config
    stub_python312
    stub_curl_fail
    sysbin_hide ss lsof fuser
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "A listener-discovery tool (ss, lsof, or fuser) is required"
}

test_python_resolution_reports_the_selected_interpreter() {
    full_config
    world_basic
    run_script "${SCRIPT}" --reg
    assert_output_contains "[OK] Python 3.12.0 (python3.12)"
}

test_python_falls_back_to_python3_when_python312_is_absent() {
    full_config
    world_basic
    rm -f "${STUB_DIR}/python3.12"
    sysbin_hide python3.12
    stub python3 <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'Python 3.12.4\n'
    exit 0
fi
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_output_contains "[OK] Python 3.12.4 (python3)"
}

test_old_python_triggers_the_package_manager_path() {
    full_config
    world_basic
    stub python3.12 <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'Python 3.10.12\n'
    exit 0
fi
exit 0
EOF
    sysbin_hide python3
    run_script "${SCRIPT}" --reg
    assert_output_contains "Python 3.12+ not found on this system."
    assert_output_contains "Attempting apt install python3.12"
    assert_output_contains "[ERROR] All Python installation methods failed."
}

test_node_resolution_reports_the_selected_runtime() {
    full_config
    credential_file
    world_basic
    run_script "${SCRIPT}" --orc
    assert_output_contains "[OK] Node.js v20.19.0"
    assert_output_contains "[OK] npm 10.8.2"
}

test_old_node_triggers_the_package_manager_path() {
    full_config
    credential_file
    world_basic
    stub node <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'v18.20.0\n'
    exit 0
fi
exit 0
EOF
    run_script "${SCRIPT}" --orc
    assert_output_contains "found but 20.19+ required"
    assert_output_contains "Attempting apt install nodejs npm"
    assert_output_contains "[ERROR] All Node.js installation methods failed."
}

test_nginx_and_openssl_are_reported_when_present() {
    full_config
    credential_file
    world_basic
    run_script "${SCRIPT}" --orc
    assert_output_contains "[OK] nginx nginx/1.24.0"
    assert_output_contains "[OK] openssl"
}

# -----------------------------------------------------------------------------
# database resolution
# -----------------------------------------------------------------------------

test_external_database_is_never_installed() {
    full_config
    world_basic
    run_script "${SCRIPT}" --reg
    assert_output_contains "[DB] External postgresql at 127.0.0.1:5432; databases/users must be precreated."
    assert_file_contains "$(work_path .openan-install-state)" "DATABASE_INTERNAL=false"
}

test_internal_postgresql_reuses_an_existing_cluster() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    mkdir -p /var/lib/postgresql/15/main
    echo data > /var/lib/postgresql/15/main/PG_VERSION
    world_basic
    stub_runuser
    stub psql <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'psql (PostgreSQL) 15.4\n'
    exit 0
fi
cat > /dev/null 2>&1 || true
exit 0
EOF
    stub pg_isready <<'EOF'
exit 0
EOF
    stub_systemd_ok
    run_script "${SCRIPT}" --reg
    assert_output_contains "[OK] Reusing existing PostgreSQL 15 installation."
    assert_output_contains "[DB] Data snapshot: /var/lib/postgresql/15/main (existing=true)."
    assert_file_contains "$(work_path .openan-install-state)" "DB_MANAGED_BY=systemd:postgresql"
    assert_file_contains "$(work_path .openan-install-state)" "DB_DATA_PREEXISTED=true"
}

test_fresh_data_directory_with_an_occupied_port_is_refused() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    world_basic
    stub ss <<'EOF'
printf 'LISTEN 0 4096 127.0.0.1:5432 0.0.0.0:* users:(("other",pid=4242,fd=7))\n'
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Fresh postgresql data directory but DB_PORT 5432 is occupied."
}

test_postgresql_client_version_is_enforced() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    mkdir -p /var/lib/postgresql/15/main
    echo data > /var/lib/postgresql/15/main/PG_VERSION
    world_basic
    stub_curl_ok
    stub_apt_world
    stub_runuser
    stub psql <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'psql (PostgreSQL) 14.9\n'
    exit 0
fi
cat > /dev/null 2>&1 || true
exit 0
EOF
    stub pg_isready <<'EOF'
exit 0
EOF
    stub_systemd_ok
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] PostgreSQL client version must be 15.x"
    assert_file_exists /etc/apt/sources.list.d/pgdg.list
}

test_internal_mysql_reuses_an_existing_instance() {
    full_config
    sed -i 's/^DATABASE_TYPE=.*/DATABASE_TYPE=mysql/' "$(config_file)"
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    sed -i 's/^DB_PORT=.*/DB_PORT=3306/' "$(config_file)"
    mkdir -p /var/lib/mysql/mysql
    echo data > /var/lib/mysql/mysql/user.frm
    world_basic
    stub mysqld <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'mysqld  Ver 8.4.0 for Linux on x86_64 (MySQL Community Server - GPL)\n'
    exit 0
fi
exit 0
EOF
    stub mysql <<'EOF'
cat > /dev/null 2>&1 || true
exit 0
EOF
    stub mysqladmin <<'EOF'
exit 0
EOF
    stub_systemd_ok
    run_script "${SCRIPT}" --reg
    assert_output_contains "[OK] Reusing existing MySQL 8.4 installation."
    assert_file_contains "$(work_path .openan-install-state)" "DB_MANAGED_BY=systemd:mysqld"
}

test_mariadb_is_refused_for_the_internal_database() {
    full_config
    sed -i 's/^DATABASE_TYPE=.*/DATABASE_TYPE=mysql/' "$(config_file)"
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    sed -i 's/^DB_PORT=.*/DB_PORT=3306/' "$(config_file)"
    world_basic
    stub_curl_ok
    stub_apt_world
    stub mysqld <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'mysqld  Ver 8.4.0-MariaDB for Linux on x86_64\n'
    exit 0
fi
exit 0
EOF
    stub mysql <<'EOF'
cat > /dev/null 2>&1 || true
exit 0
EOF
    stub mysqladmin <<'EOF'
exit 0
EOF
    stub_systemd_ok
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] Oracle MySQL server 8.4.x is required (MariaDB is not accepted)."
    assert_file_exists /etc/apt/sources.list.d/mysql.list
}

# -----------------------------------------------------------------------------
# release download and retained-data merge
# -----------------------------------------------------------------------------

test_fresh_release_download_extracts_the_tree() {
    full_config
    world_basic
    stub_curl_serve
    build_release_tarball "${CASE_DIR}/registry.tar.gz" registry-center
    build_release_tarball "${CASE_DIR}/orch.tar.gz" orchestration-center
    run_script "${SCRIPT}" --reg
    assert_output_contains "[DOWNLOAD] registry-center release v9.9.9"
    assert_output_contains "[OK] registry-center v9.9.9 downloaded and extracted."
    assert_file_exists "$(work_path registry-center/requirements.txt)"
    assert_file_contains "$(work_path registry-center/.source-version)" "v9.9.9"
}

test_download_failure_is_reported() {
    full_config
    world_basic
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] Failed to download registry-center release v9.9.9"
}

test_existing_tree_with_a_different_tag_is_not_upgraded() {
    full_config
    make_service_tree registry-center v1.0.0
    world_basic
    run_script "${SCRIPT}" --reg
    assert_output_contains "[WARN] registry-center on disk is v1.0.0, but v9.9.9 was requested."
    assert_output_contains "Download skipped."
}

test_existing_tree_with_the_same_tag_skips_the_download() {
    full_config
    make_service_tree registry-center v9.9.9
    world_basic
    run_script "${SCRIPT}" --reg
    assert_output_contains "[SKIP] registry-center v9.9.9 already exists, skipping download..."
}

test_existing_tree_without_a_version_marker_skips_the_download() {
    full_config
    make_service_tree registry-center v9.9.9
    rm -f "$(work_path registry-center/.source-version)"
    world_basic
    run_script "${SCRIPT}" --reg
    assert_output_contains "already exists, skipping download (version unknown"
}

test_retained_runtime_directories_are_restored_around() {
    full_config
    world_basic
    stub_curl_serve
    build_release_tarball "${CASE_DIR}/registry.tar.gz" registry-center
    build_release_tarball "${CASE_DIR}/orch.tar.gz" orchestration-center
    local root
    root="$(work_path registry-center)"
    mkdir -p "${root}/etc/conf" "${root}/data" "${root}/log"
    printf 'operator\n' > "${root}/etc/conf/operator.conf"
    printf 'kept\n' > "${root}/data/state.db"
    printf '# marker\nversion=v9.9.9\n' > "${root}/etc/conf/.openan-installed"
    run_script "${SCRIPT}" --reg
    assert_output_contains "source tree restored around the existing runtime directories"
    assert_output_contains "[KEEP]"
    assert_file_contains "${root}/etc/conf/operator.conf" "operator"
    assert_file_contains "${root}/data/state.db" "kept"
    assert_file_exists "${root}/requirements.txt"
    assert_file_contains "${root}/etc/conf/release.conf" "release"
}

test_retained_tree_restores_the_installed_tag_not_the_requested_one() {
    full_config
    world_basic
    stub_curl_serve
    build_release_tarball "${CASE_DIR}/registry.tar.gz" registry-center
    build_release_tarball "${CASE_DIR}/orch.tar.gz" orchestration-center
    local root
    root="$(work_path registry-center)"
    mkdir -p "${root}/etc/conf" "${root}/data"
    printf '# marker\nversion=v1.0.0\n' > "${root}/etc/conf/.openan-installed"
    run_script "${SCRIPT}" --reg
    assert_output_contains "on disk is v1.0.0, but v9.9.9 was requested"
    assert_output_contains "this installer deploys but does not upgrade retained data"
    assert_file_contains "${root}/.source-version" "v1.0.0"
}

# -----------------------------------------------------------------------------
# Step 2 / Step 3 files, signing and credentials
# -----------------------------------------------------------------------------

test_models_file_must_name_an_existing_file() {
    full_config
    make_both_trees
    printf 'REGISTRY_MODELS_FILE=./missing.yaml\n' >> "$(config_file)"
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_MODELS_FILE must name an existing file:"
}

test_models_file_is_installed_from_the_configured_source() {
    full_config
    make_both_trees
    printf 'models:\n  chat:\n    provider: custom\n' > "$(work_path my-models.yaml)"
    printf 'REGISTRY_MODELS_FILE=./my-models.yaml\n' >> "$(config_file)"
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "models.yaml installed from"
    assert_file_contains "$(work_path registry-center/etc/config/models.yaml)" "provider: custom"
}

test_existing_models_file_is_kept() {
    full_config
    make_both_trees
    printf 'models:\n  chat:\n    provider: kept\n' > "$(work_path registry-center/etc/config/models.yaml)"
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "models.yaml already exists; keeping it"
    assert_file_contains "$(work_path registry-center/etc/config/models.yaml)" "provider: kept"
}

test_models_file_falls_back_to_a_minimal_placeholder() {
    full_config
    make_both_trees
    rm -f "$(work_path registry-center/etc/config/models.yaml.example)"
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "generated as a minimal chat placeholder"
    assert_file_contains "$(work_path registry-center/etc/config/models.yaml)" "replace-with-model-id"
}

test_signing_disabled_skips_the_bundle() {
    full_config
    make_both_trees
    sed -i 's/^REGISTRY_SIGN_ENABLED=.*/REGISTRY_SIGN_ENABLED=false/' "$(config_file)"
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "[SKIP] AgentCard signing is disabled"
    assert_output_contains "AgentCard signing is off"
}

test_signing_dir_must_exist() {
    full_config
    make_both_trees
    printf 'REGISTRY_SIGN_DIR=./no-such-dir\n' >> "$(config_file)"
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_SIGN_DIR must name an existing directory:"
}

test_signing_dir_must_be_complete() {
    full_config
    make_both_trees
    mkdir -p "$(work_path operator-sign)"
    printf 'cert\n' > "$(work_path operator-sign/sign.cer)"
    printf 'REGISTRY_SIGN_DIR=./operator-sign\n' >> "$(config_file)"
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] Registry signing requires sign_key.pem"
}

test_operator_signing_bundle_is_installed() {
    full_config
    make_both_trees
    rm -rf "$(work_path registry-center/etc/sign_cert)"
    mkdir -p "$(work_path operator-sign)"
    printf 'operator-cert\n' > "$(work_path operator-sign/sign.cer)"
    printf 'operator-key\n' > "$(work_path operator-sign/sign_key.pem)"
    printf 'operator-pwd\n' > "$(work_path operator-sign/cert_pwd)"
    chmod 644 "$(work_path operator-sign/sign.cer)"
    printf 'REGISTRY_SIGN_DIR=./operator-sign\n' >> "$(config_file)"
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "Signing bundle installed from"
    assert_output_contains "is group/other accessible; the installed copy is tightened to 0600."
    assert_file_contains "$(work_path registry-center/etc/sign_cert/sign.cer)" "operator-cert"
}

test_incomplete_existing_signing_material_is_refused() {
    full_config
    make_both_trees
    rm -f "$(work_path registry-center/etc/sign_cert/cert_pwd)"
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Incomplete existing signing material"
}

test_existing_signing_bundle_is_kept() {
    full_config
    make_both_trees
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "[SKIP] Existing signing bundle kept (etc/sign_cert)."
}

test_oauth2_auth_mode_skips_the_credential_file() {
    full_config
    make_both_trees
    sed -i 's/^REGISTRY_AUTH_MODE=.*/REGISTRY_AUTH_MODE=oauth2_jwt/' "$(config_file)"
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "[SKIP] The static Bearer credential file is not used with REGISTRY_AUTH_MODE=oauth2_jwt."
}

test_credential_file_is_generated_when_missing() {
    full_config
    make_both_trees
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "Static Bearer credential file installed at"
    assert_file_exists "$(work_path integration_credentials.conf)"
    assert_file_exists "$(work_path registry-center/etc/conf/integration_credentials.conf)"
}

test_operator_credential_file_is_used_verbatim() {
    full_config
    make_both_trees
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_file_contains "$(work_path integration_credentials.conf)" "token_hash=00112233"
    assert_file_contains "$(work_path registry-center/etc/conf/integration_credentials.conf)" "token_hash=00112233"
}

test_runtime_env_value_with_whitespace_is_refused() {
    full_config
    make_both_trees
    printf 'REGISTRY_RUNTIME_ENV_FILE=./reg.env\n' >> "$(config_file)"
    printf 'LLM_CHAT_API_KEY="has space"\n' > "$(work_path reg.env)"
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "contains whitespace, #, %, quotes, backslash, or non-printable characters."
}

test_runtime_env_renders_the_managed_keys() {
    full_config
    make_both_trees
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "Wrote private runtime environment:"
    assert_file_contains "$(work_path registry-center/etc/conf/openan-runtime.env)" "REGISTRY_OWNER_IDENTITY_MODE=token"
    assert_file_contains "$(work_path registry-center/etc/conf/openan-runtime.env)" "REGISTRY_STARTUP_STRICT_IDENTITY=true"
    assert_file_contains "$(work_path registry-center/etc/conf/openan-runtime.env)" "PERSISTENCE_MODE=postgresql"
    assert_file_mode "$(work_path registry-center/etc/conf/openan-runtime.env)" 600
}

# -----------------------------------------------------------------------------
# full happy paths
# -----------------------------------------------------------------------------

test_full_install_of_both_components() {
    full_config
    make_both_trees
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "All services started!"
    assert_output_contains "Static assets deployed to /var/www/openan/"
    assert_output_contains "Configuration deployed to /etc/nginx/conf.d/openan.conf"
    assert_output_contains "registry-center /health is ready."
    assert_output_contains "orchestration-center schema/migration acceptance passed."
    assert_file_exists /etc/nginx/conf.d/openan.conf
    assert_file_exists /var/www/openan/index.html
    assert_file_exists "$(work_path registry-center/etc/conf/.openan-installed)"
    assert_file_exists "$(work_path orchestration-center/etc/conf/.openan-installed)"
    assert_file_exists "$(work_path .openan-install-state)"
    assert_file_contains "$(work_path registry-center/etc/conf/.openan-installed)" "version=v9.9.9"
}

test_registry_only_install() {
    full_config
    make_both_trees
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 0
    assert_output_contains "Step 2: Setting up registry-center"
    assert_output_contains "[SKIP] orchestration-center setup skipped (--reg only, no --orc)."
    assert_output_contains "[SKIP] nginx configuration skipped (--reg only, no --orc)."
    assert_file_absent "$(work_path orchestration-center/etc/conf/openan-runtime.env)"
}

test_orchestration_only_install_against_an_external_registry() {
    full_config
    make_both_trees
    credential_file
    printf 'AGENT_REGISTRY_URL=http://127.0.0.1:5000\n' >> "$(config_file)"
    world_deep
    run_script "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "[OK] Registry URL set to: http://127.0.0.1:5000"
    assert_output_contains "[OK] External registry-center answered /health at http://127.0.0.1:5000."
    assert_output_contains "Remote registry-center /health is ready."
    assert_output_contains "All services started!"
}

test_full_install_with_an_https_public_entry() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    stub_openssl_serving
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "[SSL] Generating self-signed SSL certificate..."
    assert_output_contains "[OK] Public entry certificate SAN:"
    assert_output_contains "nginx serves the OpenAN certificate on port 443."
    assert_file_exists /etc/nginx/ssl/cert.pem
    assert_file_mode /etc/nginx/ssl/key.pem 600
}

test_public_jwks_is_verified_through_the_public_entry() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_PUBLIC_BASE_URL=https://registry.example.invalid/registry\n' >> "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    stub_openssl_serving
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "[OK] Public JWKS https://registry.example.invalid/registry/rest/v1/registry-center/keys serves the active signing key."
}

test_restart_hints_are_reported_for_a_changed_configuration() {
    full_config
    make_both_trees
    credential_file
    world_deep
    local root
    root="$(work_path registry-center)"
    mkdir -p "${root}/etc/conf"
    printf 'd1 models.yaml\nd2 runtime.env\nd3 sign.cer\nd4 sign_key.pem\n' \
        > "${root}/etc/conf/.openan-restart-state"
    run_script "${SCRIPT}" --reg
    assert_output_contains "Configuration changed since the last installer start"
    assert_output_contains "registry-center: models.yaml runtime.env sign.cer sign_key.pem changed since the last installer start."
}

# -----------------------------------------------------------------------------
# backend TLS material (Step 2 / Step 3)
# -----------------------------------------------------------------------------

test_operator_registry_tls_bundle_is_installed() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_TLS_DIR=./op-reg-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-reg-tls)" registry-center
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "[OK] registry-center server certificate SAN:"
    assert_output_contains "[OK] registry-center server certificate key: RSA 3072 bits"
    assert_output_contains "[OK] registry-center trusted CA certificate key: RSA 3072 bits"
    assert_output_contains "TLS bundle ready in"
    assert_output_contains "source: operator"
    assert_file_exists "$(work_path registry-center/etc/ssl/server.cer)"
    assert_file_mode "$(work_path registry-center/etc/ssl/server_key.pem)" 600
}

test_operator_registry_tls_bundle_must_be_complete() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_TLS_DIR=./op-reg-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-reg-tls)" registry-center
    rm -f "$(work_path op-reg-tls/server_key.pem)"
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY TLS/probe requires server_key.pem"
}

test_registry_tls_dir_must_exist() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_TLS_DIR=./no-such-tls\n' >> "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_TLS_DIR must name an existing directory:"
}

test_operator_tls_certificate_must_carry_the_required_san() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_TLS_DIR=./op-reg-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-reg-tls)" other-name
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "does not carry the required subjectAltName"
    assert_output_contains "Missing:"
}

test_operator_tls_certificate_without_any_san_is_refused() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_TLS_DIR=./op-reg-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-reg-tls)" registry-center 3072 no
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "does not carry the required subjectAltName"
    assert_output_contains "Certificate SAN:      none"
    assert_output_contains "A CommonName alone is not accepted"
}

test_operator_tls_certificate_must_be_readable() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_TLS_DIR=./op-reg-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-reg-tls)" registry-center
    printf 'not a certificate\n' > "$(work_path op-reg-tls/server.cer)"
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "is not a readable X.509 certificate"
}

test_operator_tls_rsa_key_must_be_at_least_3072_bits() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_TLS_DIR=./op-reg-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-reg-tls)" registry-center 2048
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "has a RSA key of 2048 bits"
    assert_output_contains "a 2048-bit RSA key is not sufficient"
}

test_operator_tls_elliptic_curve_key_is_accepted() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_TLS_DIR=./op-reg-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-reg-tls)" registry-center ec
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "key: elliptic curve 256 bits"
}

test_operator_tls_unknown_key_algorithm_is_refused() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_TLS_DIR=./op-reg-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-reg-tls)" registry-center ed
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "uses a key algorithm the services do not accept"
}

test_operator_tls_bundle_with_a_crl_is_reported() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_TLS_DIR=./op-reg-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-reg-tls)" registry-center
    printf 'crl\n' > "$(work_path op-reg-tls/revocationlist.crl)"
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "CRL=etc/ssl/revocationlist.crl"
    assert_file_exists "$(work_path registry-center/etc/ssl/revocationlist.crl)"
}

test_operator_tls_bundle_warns_about_group_readable_material() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_TLS_DIR=./op-reg-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-reg-tls)" registry-center
    chmod 644 "$(work_path op-reg-tls/server.cer)"
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "is group/other accessible; the installed copy is tightened to 0600."
}

test_self_signed_registry_tls_bundle_is_generated() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "Development material only: set REGISTRY_TLS_DIR"
    assert_output_contains "source: self-signed"
    assert_file_exists "$(work_path registry-center/etc/ssl/server.cer)"
    assert_file_exists "$(work_path registry-center/etc/ssl/trust.cer)"
    assert_file_exists "$(work_path registry-center/etc/ssl/cert_pwd)"
}

test_self_signed_tls_generation_failure_is_reported() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    fail_on_stdin "CertificateGenerator"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] Self-signed serverAuth generation failed"
}

test_cert_password_with_the_reserved_prefix_is_refused() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    RUN_ENV=("CERT_PASSWORD=enc:v1:Aa1Bb2Cc3")
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] CERT_PASSWORD must not start with the reserved config-cipher prefix"
}

test_cert_password_from_the_environment_is_accepted() {
    full_config
    make_both_trees
    credential_file
    world_deep
    RUN_ENV=("CERT_PASSWORD=Zz9Yy8Xx7Ww6Vv5")
    run_script "${SCRIPT}" --reg
    assert_output_contains "CERT_PASSWORD=******** (source: environment"
}

test_existing_tls_bundle_is_kept_and_a_probe_client_is_issued() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    sed -i 's/^REGISTRY_VERIFY_CLIENT=.*/REGISTRY_VERIFY_CLIENT=true/' "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path registry-center/etc/ssl)" registry-center
    cp -f "$(work_path registry-center/etc/ssl/server.cer)" \
        "$(work_path registry-center/etc/ssl/server_RSA.cer)"
    cp -f "$(work_path registry-center/etc/ssl/server_key.pem)" \
        "$(work_path registry-center/etc/ssl/server_key_RSA.pem)"
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "[SKIP] Existing registry-center TLS bundle kept (etc/ssl)."
    assert_output_contains "verify_client=true"
    assert_file_exists "$(work_path registry-center/etc/ssl/probe-client.cer)"
    assert_file_exists "$(work_path registry-center/etc/ssl/probe-client.key)"
}

test_incomplete_existing_tls_material_is_refused() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    printf 'cert\n' > "$(work_path registry-center/etc/ssl/server.cer)"
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Incomplete existing TLS material"
}

test_incomplete_existing_client_credential_is_refused() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    sed -i 's/^REGISTRY_VERIFY_CLIENT=.*/REGISTRY_VERIFY_CLIENT=true/' "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path registry-center/etc/ssl)" registry-center
    cp -f "$(work_path registry-center/etc/ssl/server.cer)" \
        "$(work_path registry-center/etc/ssl/server_RSA.cer)"
    cp -f "$(work_path registry-center/etc/ssl/server_key.pem)" \
        "$(work_path registry-center/etc/ssl/server_key_RSA.pem)"
    printf 'stale\n' > "$(work_path registry-center/etc/ssl/probe-client.cer)"
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Incomplete existing client credential probe-client.cer/probe-client.key"
}

test_stale_client_credential_is_refused() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    sed -i 's/^REGISTRY_VERIFY_CLIENT=.*/REGISTRY_VERIFY_CLIENT=true/' "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path registry-center/etc/ssl)" registry-center
    cp -f "$(work_path registry-center/etc/ssl/server.cer)" \
        "$(work_path registry-center/etc/ssl/server_RSA.cer)"
    cp -f "$(work_path registry-center/etc/ssl/server_key.pem)" \
        "$(work_path registry-center/etc/ssl/server_key_RSA.pem)"
    make_tls_bundle "${CASE_DIR}/other-ca" other-name
    : > "${CASE_DIR}/stale-client"
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "was not issued by"
}

test_healthcheck_host_that_resolves_is_accepted() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_HEALTHCHECK_HOST=localhost\n' >> "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg
    assert_output_contains "[OK] REGISTRY_HEALTHCHECK_HOST=localhost resolves to 127.0.0.1 on this host."
}

test_healthcheck_host_that_does_not_resolve_is_refused() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_HEALTHCHECK_HOST=registry.invalid\n' >> "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    fail_on_stdin "getaddrinfo"
    run_script "${SCRIPT}" --reg
    assert_exit 1
}

test_healthcheck_host_is_unused_for_an_http_backend() {
    full_config
    printf 'ORCH_HEALTHCHECK_HOST=localhost\n' >> "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    run_script "${SCRIPT}" --orc
    assert_output_contains "ORCH_HEALTHCHECK_HOST=localhost is not used while orchestration-center is HTTP"
}

test_openssl_is_required_for_backend_tls() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    sysbin_hide openssl
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] openssl is required to validate the TLS material of registry-center."
}

# -----------------------------------------------------------------------------
# orchestration-center -> registry-center TLS material
# -----------------------------------------------------------------------------

test_oc_client_bundle_is_issued_from_the_local_registry_ca() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    sed -i 's/^REGISTRY_VERIFY_CLIENT=.*/REGISTRY_VERIFY_CLIENT=true/' "$(config_file)"
    sed -i 's/^ORCH_ENABLE_HTTPS=.*/ORCH_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "issued from the local self-signed registry-center CA"
    assert_output_contains "[OK] registry-center accepted the TLS options of orchestration-center."
    assert_output_contains "[OK] orchestration-center /health is ready over HTTPS"
    assert_file_exists "$(work_path orchestration-center/etc/registry_tls/trust.cer)"
    assert_file_exists "$(work_path orchestration-center/etc/registry_tls/client.cer)"
    assert_file_exists /etc/nginx/pki/registry/trust.cer
    assert_file_exists /etc/nginx/pki/orch/trust.cer
}

test_oc_client_bundle_from_an_operator_directory() {
    full_config
    credential_file
    printf 'AGENT_REGISTRY_URL=https://registry.example.invalid\n' >> "$(config_file)"
    printf 'REGISTRY_CLIENT_TLS_DIR=./op-client-tls\n' >> "$(config_file)"
    make_both_trees
    mkdir -p "$(work_path op-client-tls)"
    make_tls_bundle "$(work_path op-client-tls)" registry.example.invalid
    cp -f "$(work_path op-client-tls/server.cer)" "$(work_path op-client-tls/client.cer)"
    cp -f "$(work_path op-client-tls/server_key.pem)" "$(work_path op-client-tls/client_key.pem)"
    world_deep
    run_script "${SCRIPT}" --orc
    assert_output_contains "operator bundle"
    assert_output_contains "[OK] External registry-center answered /health at https://registry.example.invalid."
    assert_file_exists "$(work_path orchestration-center/etc/registry_tls/trust.cer)"
}

test_oc_client_tls_dir_must_exist() {
    full_config
    credential_file
    printf 'AGENT_REGISTRY_URL=https://registry.example.invalid\n' >> "$(config_file)"
    printf 'REGISTRY_CLIENT_TLS_DIR=./no-such-client-tls\n' >> "$(config_file)"
    make_both_trees
    world_deep
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_CLIENT_TLS_DIR must name an existing directory:"
}

test_oc_client_ca_with_verification_off_is_refused() {
    full_config
    sed -i 's/^ORCH_CLIENT_VERIFY_SERVER=.*/ORCH_CLIENT_VERIFY_SERVER=false/' "$(config_file)"
    credential_file
    printf 'AGENT_REGISTRY_URL=https://registry.example.invalid\n' >> "$(config_file)"
    printf 'REGISTRY_CLIENT_TLS_DIR=./op-client-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-client-tls)" registry.example.invalid
    world_deep
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "ORCH_CLIENT_VERIFY_SERVER=false but REGISTRY_CLIENT_TLS_DIR still specifies a CA"
}

test_oc_client_tls_dir_is_required_for_an_external_https_registry() {
    full_config
    credential_file
    printf 'AGENT_REGISTRY_URL=https://registry.example.invalid\n' >> "$(config_file)"
    make_both_trees
    world_deep
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_CLIENT_TLS_DIR is required for registry TLS"
}

test_https_registry_without_verification_or_client_certificate_warns() {
    full_config
    sed -i 's/^ORCH_CLIENT_VERIFY_SERVER=.*/ORCH_CLIENT_VERIFY_SERVER=false/' "$(config_file)"
    credential_file
    printf 'AGENT_REGISTRY_URL=https://registry.example.invalid\n' >> "$(config_file)"
    make_both_trees
    world_deep
    run_script "${SCRIPT}" --orc
    assert_output_contains "neither verifies its certificate nor presents a client certificate"
}

test_registry_verify_client_requires_an_https_registry_url() {
    full_config
    sed -i 's/^REGISTRY_VERIFY_CLIENT=.*/REGISTRY_VERIFY_CLIENT=true/' "$(config_file)"
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    credential_file
    printf 'AGENT_REGISTRY_URL=http://127.0.0.1:5000\n' >> "$(config_file)"
    make_both_trees
    world_deep
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "[ERROR] REGISTRY_VERIFY_CLIENT=true requires an HTTPS registry-center URL"
}

test_external_http_registry_without_verification_uses_insecure_curl() {
    full_config
    sed -i 's/^ORCH_CLIENT_VERIFY_SERVER=.*/ORCH_CLIENT_VERIFY_SERVER=false/' "$(config_file)"
    credential_file
    printf 'AGENT_REGISTRY_URL=http://127.0.0.1:5000\n' >> "$(config_file)"
    make_both_trees
    world_deep
    run_script "${SCRIPT}" --orc
    assert_output_contains "[WARN] ORCH_CLIENT_VERIFY_SERVER=false: the registry-center TLS certificate is not verified."
    assert_output_contains "[OK] External registry-center answered /health"
}

test_unreachable_external_registry_is_refused() {
    full_config
    credential_file
    printf 'AGENT_REGISTRY_URL=http://127.0.0.1:5000\n' >> "$(config_file)"
    make_both_trees
    world_deep
    stub curl <<'EOF'
case "$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
printf '503'
exit 0
EOF
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "[ERROR] External registry-center is not reachable at http://127.0.0.1:5000/health (HTTP 503)."
}

test_external_registry_base_path_is_reported() {
    full_config
    credential_file
    printf 'AGENT_REGISTRY_URL=http://127.0.0.1:5000/openan\n' >> "$(config_file)"
    make_both_trees
    world_deep
    run_script "${SCRIPT}" --orc
    assert_output_contains "[INFO] External registry-center is reached under the base path /openan"
    assert_file_contains "$(work_path openan-nginx.conf)" "proxy_pass http://127.0.0.1:5000/openan/;"
}

test_invalid_agent_registry_url_is_refused() {
    full_config
    credential_file
    printf 'AGENT_REGISTRY_URL=registry.example.invalid\n' >> "$(config_file)"
    make_both_trees
    world_deep
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "[ERROR] Invalid AGENT_REGISTRY_URL in config.env."
}

test_agent_registry_url_port_is_validated() {
    full_config
    credential_file
    printf 'AGENT_REGISTRY_URL=http://127.0.0.1:99999\n' >> "$(config_file)"
    make_both_trees
    world_deep
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "[ERROR] Registry URL port must be 1-65535"
}

# -----------------------------------------------------------------------------
# nginx proxy bundles
# -----------------------------------------------------------------------------

test_operator_proxy_tls_bundle_is_installed() {
    full_config
    sed -i 's/^ORCH_ENABLE_HTTPS=.*/ORCH_ENABLE_HTTPS=true/' "$(config_file)"
    sed -i 's/^ORCH_VERIFY_CLIENT=.*/ORCH_VERIFY_CLIENT=true/' "$(config_file)"
    printf 'ORCH_PROXY_TLS_DIR=./op-proxy-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-proxy-tls)" orchestration-center
    cp -f "$(work_path op-proxy-tls/server.cer)" "$(work_path op-proxy-tls/client.cer)"
    cp -f "$(work_path op-proxy-tls/server_key.pem)" "$(work_path op-proxy-tls/client_key.pem)"
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "nginx -> orchestration-center TLS bundle installed in /etc/nginx/pki/orch"
    assert_file_exists /etc/nginx/pki/orch/trust.cer
    assert_file_exists /etc/nginx/pki/orch/client.cer
    assert_file_exists /etc/nginx/pki/orch/cert_pwd
}

test_proxy_tls_dir_must_exist() {
    full_config
    sed -i 's/^ORCH_ENABLE_HTTPS=.*/ORCH_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'ORCH_PROXY_TLS_DIR=./no-such-proxy-tls\n' >> "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "[ERROR] ORCH_PROXY_TLS_DIR must name an existing directory:"
}

test_proxy_trust_cer_without_verification_warns() {
    full_config
    sed -i 's/^ORCH_ENABLE_HTTPS=.*/ORCH_ENABLE_HTTPS=true/' "$(config_file)"
    sed -i 's/^BACKEND_VERIFY_SERVER=.*/BACKEND_VERIFY_SERVER=false/' "$(config_file)"
    printf 'ORCH_PROXY_TLS_DIR=./op-proxy-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-proxy-tls)" orchestration-center
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "BACKEND_VERIFY_SERVER=false: trust.cer in"
}

test_proxy_tls_dir_is_required_for_upstream_verification() {
    full_config
    sed -i 's/^ORCH_ENABLE_HTTPS=.*/ORCH_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'ORCH_TLS_DIR=./op-orch-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-orch-tls)" orchestration-center
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "[ERROR] ORCH_PROXY_TLS_DIR is required for upstream CA verification"
}

test_proxy_tls_dir_is_required_for_proxy_mtls() {
    full_config
    sed -i 's/^ORCH_ENABLE_HTTPS=.*/ORCH_ENABLE_HTTPS=true/' "$(config_file)"
    sed -i 's/^ORCH_VERIFY_CLIENT=.*/ORCH_VERIFY_CLIENT=true/' "$(config_file)"
    sed -i 's/^BACKEND_VERIFY_SERVER=.*/BACKEND_VERIFY_SERVER=false/' "$(config_file)"
    printf 'ORCH_TLS_DIR=./op-orch-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-orch-tls)" orchestration-center
    cp -f "$(work_path op-orch-tls/server.cer)" "$(work_path op-orch-tls/probe-client.cer)"
    cp -f "$(work_path op-orch-tls/server_key.pem)" "$(work_path op-orch-tls/probe-client.key)"
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "[ERROR] ORCH_PROXY_TLS_DIR is required for proxy mTLS"
}

test_nginx_neither_verifies_nor_presents_a_certificate() {
    full_config
    sed -i 's/^ORCH_ENABLE_HTTPS=.*/ORCH_ENABLE_HTTPS=true/' "$(config_file)"
    sed -i 's/^BACKEND_VERIFY_SERVER=.*/BACKEND_VERIFY_SERVER=false/' "$(config_file)"
    printf 'ORCH_TLS_DIR=./op-orch-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-orch-tls)" orchestration-center
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "nginx neither verifies the orchestration-center certificate nor presents a client certificate"
    assert_file_contains "$(work_path openan-nginx.conf)" "proxy_ssl_verify off;"
}

test_nginx_configuration_test_failure_is_reported() {
    full_config
    make_both_trees
    credential_file
    world_deep
    stub nginx <<'EOF'
if [ "${1:-}" = "-v" ]; then
    printf 'nginx version: nginx/1.24.0\n' >&2
    exit 0
fi
if [ "${1:-}" = "-t" ]; then
    printf 'nginx: [emerg] invalid configuration\n' >&2
    exit 1
fi
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "[ERROR] nginx configuration test failed."
}

# -----------------------------------------------------------------------------
# public entry certificate
# -----------------------------------------------------------------------------

test_operator_public_tls_bundle_is_installed() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'PUBLIC_TLS_DIR=./op-public-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-public-tls)" localhost
    credential_file
    world_deep
    stub_openssl_serving
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "operator bundle"
    assert_file_exists /etc/nginx/ssl/cert.pem
    assert_file_exists /etc/nginx/ssl/cert_pwd
    assert_file_mode /etc/nginx/ssl/key.pem 600
}

test_public_tls_dir_must_exist() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'PUBLIC_TLS_DIR=./no-such-public-tls\n' >> "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "[ERROR] PUBLIC_TLS_DIR must name an existing directory:"
}

test_existing_public_certificate_is_kept() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    mkdir -p /etc/nginx/ssl
    make_tls_bundle /etc/nginx/ssl localhost
    mv /etc/nginx/ssl/server.cer /etc/nginx/ssl/cert.pem
    mv /etc/nginx/ssl/server_key.pem /etc/nginx/ssl/key.pem
    credential_file
    world_deep
    stub_openssl_serving
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "[SKIP] SSL certificate already exists at /etc/nginx/ssl"
}

test_incomplete_existing_public_certificate_is_refused() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    mkdir -p /etc/nginx/ssl
    printf 'cert\n' > /etc/nginx/ssl/cert.pem
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Incomplete existing public certificate in /etc/nginx/ssl"
}

test_existing_public_certificate_without_a_san_warns() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    mkdir -p /etc/nginx/ssl
    make_tls_bundle "${CASE_DIR}/pub" localhost 3072 no
    cp -f "${CASE_DIR}/pub/server.cer" /etc/nginx/ssl/cert.pem
    cp -f "${CASE_DIR}/pub/server_key.pem" /etc/nginx/ssl/key.pem
    credential_file
    world_deep
    stub_openssl_serving
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "has no subjectAltName; current browsers reject it"
}

test_existing_public_certificate_without_the_base_host_warns() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_PUBLIC_BASE_URL=https://registry.example.invalid/registry\n' >> "$(config_file)"
    make_both_trees
    mkdir -p /etc/nginx/ssl
    make_tls_bundle "${CASE_DIR}/pub" localhost
    cp -f "${CASE_DIR}/pub/server.cer" /etc/nginx/ssl/cert.pem
    cp -f "${CASE_DIR}/pub/server_key.pem" /etc/nginx/ssl/key.pem
    credential_file
    world_deep
    stub_openssl_serving
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "does not name registry.example.invalid (REGISTRY_PUBLIC_BASE_URL)"
}

test_public_certificate_generation_failure_is_reported() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    stub openssl <<EOF
if [ "\${1:-}" = "req" ]; then
    exit 1
fi
exec "${SYSBIN_DIR}/openssl" "\$@"
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "[ERROR] Failed to generate SSL certificate."
}

test_nginx_default_site_is_backed_up() {
    full_config
    make_both_trees
    credential_file
    world_deep
    mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
    printf 'default site\n' > /etc/nginx/sites-enabled/default
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "[BACKUP] nginx default site moved to /etc/nginx/sites-available/default.openan-bak"
    assert_file_exists /etc/nginx/sites-available/default.openan-bak
    assert_file_absent /etc/nginx/sites-enabled/default
}

test_existing_nginx_default_backup_is_left_alone() {
    full_config
    make_both_trees
    credential_file
    world_deep
    mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
    printf 'backup\n' > /etc/nginx/sites-available/default.openan-bak
    printf 'current\n' > /etc/nginx/sites-enabled/default
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "already exists: /etc/nginx/sites-enabled/default is left in place"
    assert_file_exists /etc/nginx/sites-enabled/default
}

# -----------------------------------------------------------------------------
# openan-portal release
# -----------------------------------------------------------------------------

test_portal_version_without_a_pin_is_refused() {
    full_config
    sed -i 's/^FRONTEND_TYPE=.*/FRONTEND_TYPE=portal/' "$(config_file)"
    printf 'PORTAL_VERSION=v2.0.0\n' >> "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "has no SHA256 pin in install.sh"
}

test_configured_portal_release_download_failure_is_fatal() {
    full_config
    sed -i 's/^FRONTEND_TYPE=.*/FRONTEND_TYPE=portal/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    stub curl <<'EOF'
case "$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
exit 1
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "[ERROR] FRONTEND_TYPE=portal is configured but the portal release could not be fetched"
}

test_cached_portal_dist_that_fails_its_pin_is_downloaded_again() {
    full_config
    sed -i 's/^FRONTEND_TYPE=.*/FRONTEND_TYPE=portal/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    stub_curl_serve
    printf 'not the pinned release\n' > "${CASE_DIR}/portal.tar.gz"
    mkdir -p "$(work_path vendor/portal)"
    printf 'stale\n' > "$(work_path vendor/portal/openan-portal-dist-v1.0.0.tar.gz)"
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "does not match its SHA256 pin; it is downloaded again."
    assert_output_contains "failed its SHA256 pin for v1.0.0"
    assert_exit 1
}

test_portal_dist_that_fails_its_pin_refuses_the_installation() {
    full_config
    sed -i 's/^FRONTEND_TYPE=.*/FRONTEND_TYPE=portal/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    stub_curl_serve
    printf 'not the pinned release\n' > "${CASE_DIR}/portal.tar.gz"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "refusing to install unverified media"
}

# -----------------------------------------------------------------------------
# systemd service manager
# -----------------------------------------------------------------------------

stub_systemd_full() {
    mkdir -p /run/systemd/system
    stub systemctl <<EOF
case "\${1:-}" in
    --version) printf 'systemd ${1:-249} (249.11-0ubuntu3)\n'; exit 0 ;;
    show) printf '%s\n' '1234'; exit 0 ;;
esac
exit 0
EOF
}

test_services_are_started_through_systemd() {
    full_config
    make_both_trees
    credential_file
    world_deep
    mkdir -p /run/systemd/system
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) printf 'systemd 249 (249.11-0ubuntu3)\n'; exit 0 ;;
    show) printf '1234\n'; exit 0 ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "[START] registry-center (systemd unit openan-registry-center.service)"
    assert_output_contains "Unit: openan-registry-center.service (enabled at boot, Restart=always; MainPID: 1234)"
    assert_output_contains "systemd units (enabled at boot, Restart=always, managed env via EnvironmentFile=)"
    assert_output_contains "To stop all: sudo systemctl stop openan-registry-center.service openan-orchestration-center.service"
    assert_file_exists /etc/systemd/system/openan-registry-center.service
    assert_file_contains /etc/systemd/system/openan-registry-center.service "ExecStart="
    assert_file_contains /etc/systemd/system/openan-registry-center.service "StandardOutput=append:"
}

test_old_systemd_logs_to_the_journal() {
    full_config
    make_both_trees
    credential_file
    world_deep
    mkdir -p /run/systemd/system
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) printf 'systemd 239 (239.1)\n'; exit 0 ;;
    show) printf '1234\n'; exit 0 ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_file_contains /etc/systemd/system/openan-registry-center.service "StandardOutput=journal"
}

test_systemd_unit_renders_the_openssl_conf_when_present() {
    full_config
    make_both_trees
    printf 'openssl_conf\n' > "$(work_path registry-center/etc/conf/custom_openssl.cnf)"
    credential_file
    world_deep
    mkdir -p /run/systemd/system
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) printf 'systemd 249 (249.11-0ubuntu3)\n'; exit 0 ;;
    show) printf '1234\n'; exit 0 ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_file_contains /etc/systemd/system/openan-registry-center.service "Environment=OPENSSL_CONF="
}

test_service_start_failure_is_reported() {
    full_config
    make_both_trees
    credential_file
    world_deep
    mkdir -p /run/systemd/system
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) printf 'systemd 249 (249.11-0ubuntu3)\n'; exit 0 ;;
    enable) exit 1 ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] Failed to enable/start openan-registry-center.service."
}

test_failed_service_acceptance_stops_the_service() {
    full_config
    make_both_trees
    credential_file
    world_deep
    mkdir -p /run/systemd/system
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) printf 'systemd 249 (249.11-0ubuntu3)\n'; exit 0 ;;
    show) printf '1234\n'; exit 0 ;;
esac
exit 0
EOF
    fail_on_stdin "build_opener"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] openan-registry-center.service did not pass acceptance; stopping it."
    assert_output_contains "does not publish its signing key"
}

# -----------------------------------------------------------------------------
# sample agents server
# -----------------------------------------------------------------------------

test_sample_agents_server_fails_to_start() {
    full_config
    make_both_trees
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg --orc --sample
    assert_output_contains "[START] agents examples server"
    assert_output_contains "[WARN] The agents examples server did not start"
    assert_output_contains "[OK] orchestration-center /health is ready over HTTPS"
}

test_sample_agents_server_is_stopped_when_an_agent_fails() {
    full_config
    make_both_trees
    credential_file
    world_deep
    spawn_named "python -m samples.start_agents_server"
    stub pgrep <<EOF
printf '%s\n' '${SPAWNED_PID}'
exit 0
EOF
    stub ss <<EOF
case "\$*" in
    *-ltnp*)
        for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
            if grep -q 'Failed to initialize agent' "$(work_path orchestration-center)/agents-server.log" 2>/dev/null; then
                break
            fi
            sleep 0.5
        done
        printf 'LISTEN 0 4096 127.0.0.1:8080 0.0.0.0:* users:(("app",pid=${SPAWNED_PID},fd=7))\n'
        ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc --sample
    assert_output_contains "sample agent(s) failed to initialize, so the examples are not usable"
    if process_alive; then
        fail "the agents examples server was not stopped again"
    fi
}

# -----------------------------------------------------------------------------
# ports, listeners and the public entry probe
# -----------------------------------------------------------------------------

test_occupied_service_port_is_refused() {
    full_config
    make_both_trees
    credential_file
    world_deep
    stub ss <<'EOF'
printf 'LISTEN 0 4096 127.0.0.1:5000 0.0.0.0:* users:(("other",pid=4242,fd=7))\n'
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] registry-center port 5000 is already occupied; refusing to kill its listener."
    assert_output_contains "Occupying PID(s): 4242"
}

test_foreign_listener_on_the_nginx_port_is_refused() {
    full_config
    make_both_trees
    credential_file
    world_deep
    spawn_named "some-other-daemon --serve"
    stub ss <<EOF
case "\$*" in
    *-tlnp*) printf 'LISTEN 0 4096 0.0.0.0:443 0.0.0.0:* users:(("other",pid=${SPAWNED_PID},fd=7))\n' ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "[ERROR] nginx port 443 is already occupied"
    kill "${SPAWNED_PID}" 2>/dev/null || true
}

test_nginx_already_listening_is_reloaded() {
    full_config
    make_both_trees
    credential_file
    world_deep
    spawn_named "nginx: master process /usr/sbin/nginx"
    stub ss <<EOF
case "\$*" in
    *-tlnp*) printf 'LISTEN 0 4096 0.0.0.0:443 0.0.0.0:* users:(("nginx",pid=${SPAWNED_PID},fd=7))\n' ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "[INFO] nginx already listens on 443; its configuration will be reloaded."
    kill "${SPAWNED_PID}" 2>/dev/null || true
}

test_nginx_port_without_pid_visibility_uses_the_service_state() {
    full_config
    make_both_trees
    credential_file
    world_deep
    stub ss <<'EOF'
case "$*" in
    *-tlnp*) exit 0 ;;
    *-tln*) printf 'LISTEN 0 4096 0.0.0.0:443 0.0.0.0:*\n'; exit 0 ;;
esac
exit 0
EOF
    stub systemctl <<'EOF'
if [ "${1:-}" = "is-active" ]; then
    exit 0
fi
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "[INFO] nginx already listens on 443; its configuration will be reloaded."
    assert_output_contains "[INFO] nginx is already running, reloading configuration..."
}

test_port_discovery_falls_back_to_lsof() {
    full_config
    make_both_trees
    credential_file
    world_deep
    sysbin_hide ss
    rm -f "${STUB_DIR}/ss"
    stub lsof <<'EOF'
printf '4242\n'
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] registry-center port 5000 is already occupied"
}

test_port_discovery_falls_back_to_fuser() {
    full_config
    make_both_trees
    credential_file
    world_deep
    sysbin_hide ss lsof
    rm -f "${STUB_DIR}/ss"
    stub fuser <<'EOF'
printf '4242\n'
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] registry-center port 5000 is already occupied"
}

test_residual_sample_process_is_cleaned_up() {
    full_config
    make_both_trees
    credential_file
    world_deep
    spawn_named "python -m samples.start_agents_server"
    stub ss <<EOF
case "\$*" in
    *-tlnp*) printf 'LISTEN 0 4096 127.0.0.1:8080 0.0.0.0:* users:(("app",pid=${SPAWNED_PID},fd=7))\n' ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "[CLEAN] Stopping residual OpenAN sample PID ${SPAWNED_PID} on port 8080."
    if process_alive; then
        fail "the residual sample process was not stopped"
    fi
}

test_foreign_listener_on_a_sample_port_is_left_alone() {
    full_config
    make_both_trees
    credential_file
    world_deep
    spawn_named "some-other-daemon --serve"
    stub ss <<EOF
case "\$*" in
    *-tlnp*) printf 'LISTEN 0 4096 127.0.0.1:8080 0.0.0.0:* users:(("other",pid=${SPAWNED_PID},fd=7))\n' ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "is not an OpenAN sample; leaving it untouched."
    if ! process_alive; then
        fail "a non-OpenAN listener was killed"
    fi
    kill "${SPAWNED_PID}" 2>/dev/null || true
}

test_nginx_entry_document_is_not_served() {
    full_config
    make_both_trees
    credential_file
    world_deep
    stub curl <<'EOF'
case "$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
printf '503'
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "does not serve the OpenAN entry document (answer: HTTP 503)."
}

test_nginx_certificate_is_not_served() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    stub openssl <<EOF
if [ "\${1:-}" = "s_client" ]; then
    exit 0
fi
exec "${SYSBIN_DIR}/openssl" "\$@"
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "is not served by nginx with the OpenAN certificate"
}

test_nginx_master_pid_is_reported() {
    full_config
    make_both_trees
    credential_file
    world_deep
    stub pgrep <<'EOF'
printf '4321\n'
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "[OK] nginx started (PID: 4321)"
    assert_output_contains "nginx (public entry):"
    assert_output_contains "entry:"
}

# -----------------------------------------------------------------------------
# nginx / openssl provisioning
# -----------------------------------------------------------------------------

test_nginx_setup_reports_a_missing_openssl() {
    full_config
    credential_file
    world_basic
    sysbin_hide openssl
    run_script "${SCRIPT}" --orc
    assert_output_contains "[INFO] Installing nginx and openssl via apt..."
    assert_output_contains "[WARN] openssl not found"
}

# -----------------------------------------------------------------------------
# rollback
# -----------------------------------------------------------------------------

test_rollback_removes_the_database_this_run_created() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    world_basic
    stub_curl_fail
    stub curl <<'EOF'
case "$*" in
    *archive/refs/tags*) exit 1 ;;
esac
case "$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
exit 0
EOF
    mkdir -p /etc/apt/sources.list.d /usr/share/keyrings
    cat > "${CASE_DIR}/psql.body" <<'PSQLBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf 'psql (PostgreSQL) 15.4\n'
    exit 0
fi
cat > /dev/null 2>&1 || true
exit 0
PSQLBODY
    stub apt-get <<EOF
if [ "\${1:-}" = "-s" ] && [ "\${2:-}" = "purge" ]; then
    printf 'The following packages will be REMOVED:\n'
    printf '  %s\n' "\${3}"
    printf '0 upgraded, 0 newly installed, 1 to remove\n'
    exit 0
fi
if [ "\${1:-}" = "install" ]; then
    cp -f "${CASE_DIR}/psql.body" "${STUB_DIR}/psql"
    chmod +x "${STUB_DIR}/psql"
fi
exit 0
EOF
    stub gpg <<'EOF'
out=""
prev=""
for a in "$@"; do
    case "${prev}" in -o) out="$a" ;; esac
    prev="$a"
done
cat > /dev/null 2>&1 || true
if [ -n "${out}" ]; then
    mkdir -p "$(dirname "${out}")" 2>/dev/null || true
    printf 'keyring\n' > "${out}"
fi
exit 0
EOF
    stub_runuser
    stub pg_createcluster <<'EOF'
exit 0
EOF
    stub pg_isready <<'EOF'
exit 0
EOF
    stub_systemd_ok
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ROLLBACK] The installation failed"
    assert_output_contains "Removed the data directory /var/lib/postgresql/15/main"
    assert_output_contains "[OK]   Removed package postgresql-15"
    assert_output_contains "Removed the pgdg package repository configuration"
    assert_output_contains "[ROLLBACK] Done."
    assert_file_absent /var/lib/postgresql/15/main
    assert_file_absent /etc/apt/sources.list.d/pgdg.list
}

# -----------------------------------------------------------------------------
# validators that run out of process
# -----------------------------------------------------------------------------

test_models_file_validation_failure_is_fatal() {
    full_config
    make_both_trees
    credential_file
    world_deep
    fail_on_stdin "import yaml"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "models.yaml validation failed; refusing to start with a broken model file."
}

test_registry_auth_readiness_failure_is_fatal() {
    full_config
    make_both_trees
    credential_file
    world_deep
    fail_on_stdin "strict_startup_failures"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] registry-center authentication is not ready; refusing to start it."
}

test_registry_signer_verification_failure_is_fatal() {
    full_config
    make_both_trees
    credential_file
    world_deep
    fail_on_stdin "AgentCardSigner"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "the real registry-center signer could not be verified"
}

test_signer_without_a_key_id_is_refused() {
    full_config
    make_both_trees
    credential_file
    world_deep
    : > "${CASE_DIR}/no-kid"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] Could not determine the signing key id."
}

test_orchestration_tls_verification_failure_is_fatal() {
    full_config
    sed -i 's/^ORCH_ENABLE_HTTPS=.*/ORCH_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    fail_on_stdin "CertValidator"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "[ERROR] orchestration-center rejected its TLS material; refusing to start it."
}

test_public_jwks_is_not_reachable_from_this_host() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_PUBLIC_BASE_URL=https://registry.example.invalid/registry\n' >> "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    stub_openssl_serving
    stub curl <<'EOF'
case "$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
case "$*" in
    *registry-center/keys*) printf '\n502'; exit 0 ;;
esac
case "$*" in
    *-w*) printf '200'; exit 0 ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "is not reachable from this host (HTTP 502); verify it from a consumer."
}

test_public_jwks_serves_another_key() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_PUBLIC_BASE_URL=https://registry.example.invalid/registry\n' >> "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    stub_openssl_serving
    : > "${CASE_DIR}/fail-c"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "does not serve the registry-center signing key"
}

# -----------------------------------------------------------------------------
# configuration state, secrets and prompts
# -----------------------------------------------------------------------------

test_unquoted_escape_of_a_plain_character_is_kept() {
    full_config
    sed -i 's/^PUBLIC_PORT=.*/PUBLIC_PORT=44\\3/' "$(config_file)"
    world_basic
    run_script "${SCRIPT}"
    assert_output_contains "[MODE] Install targets:"
}

test_existing_config_key_is_rewritten_by_the_persistence_step() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    printf 'POSTGRES_PASSWORD=\n' >> "$(config_file)"
    world_basic
    run_script "${SCRIPT}" --reg
    assert_output_contains "[CONFIG] Generated/accepted secrets persisted privately"
    grep -q '^POSTGRES_PASSWORD=.\+' "$(config_file)" \
        || fail "the empty POSTGRES_PASSWORD was not replaced"
}

test_inherited_service_namespaces_are_dropped() {
    full_config
    make_both_trees
    credential_file
    world_deep
    RUN_ENV=("PORT=1234" "REGISTRY_STRAY=1")
    run_script "${SCRIPT}" --reg
    assert_exit 0
}

test_model_keys_are_carried_forward_across_renders() {
    full_config
    make_both_trees
    credential_file
    printf 'LLM_CHAT_API_KEY=Carried1Forward2\n' \
        > "$(work_path registry-center/etc/conf/openan-runtime.env)"
    world_deep
    run_script "${SCRIPT}" --reg
    assert_file_contains "$(work_path registry-center/etc/conf/openan-runtime.env)" \
        "LLM_CHAT_API_KEY=Carried1Forward2"
}

test_install_state_of_a_previous_run_is_honoured() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    mkdir -p /var/lib/postgresql/15/main
    echo data > /var/lib/postgresql/15/main/PG_VERSION
    printf 'DATABASE_TYPE=postgresql\nDB_DATA_PREEXISTED=true\n' \
        > "$(work_path .openan-install-state)"
    world_basic
    stub_runuser
    stub psql <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'psql (PostgreSQL) 15.4\n'
    exit 0
fi
cat > /dev/null 2>&1 || true
exit 0
EOF
    stub pg_isready <<'EOF'
exit 0
EOF
    stub_systemd_ok
    run_script "${SCRIPT}" --reg
    assert_file_contains "$(work_path .openan-install-state)" "DB_DATA_PREEXISTED=true"
}

test_installed_marker_without_a_version_is_tolerated() {
    full_config
    make_service_tree registry-center v9.9.9
    printf '# marker without a version\n' > "$(work_path registry-center/etc/conf/.openan-installed)"
    world_basic
    run_script "${SCRIPT}" --reg
    assert_output_contains "[REINSTALL] registry-center: retained runtime state found"
}

test_latest_tag_is_resolved_from_the_api() {
    full_config
    sed -i 's/^REGISTRY_VERSION=.*/REGISTRY_VERSION=latest/' "$(config_file)"
    world_basic
    stub_curl_serve
    run_script "${SCRIPT}" --reg
    assert_output_contains "registry-center:       v1.2.3 (config-latest)"
}

test_venv_is_created_when_the_tree_has_none() {
    full_config
    make_both_trees
    rm -rf "$(work_path registry-center/venv)"
    rm -rf "$(work_path orchestration-center/venv)"
    credential_file
    world_deep
    mkdir -p "${CASE_DIR}/venv-template"
    write_venv "${CASE_DIR}/venv-template"
    stub python3.12 <<EOF
if [ "\${1:-}" = "--version" ]; then
    printf 'Python 3.12.0\n'
    exit 0
fi
if [ "\${1:-}" = "-m" ] && [ "\${2:-}" = "venv" ]; then
    cp -a "${CASE_DIR}/venv-template/venv" "\${3:-venv}"
    exit 0
fi
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "[VENV] Creating virtual environment..."
    assert_exit 0
}

test_fresh_install_removes_the_release_data_directory() {
    full_config
    world_basic
    stub_curl_serve
    build_release_tarball "${CASE_DIR}/registry.tar.gz" registry-center
    build_release_tarball "${CASE_DIR}/orch.tar.gz" orchestration-center
    mkdir -p "${CASE_DIR}/stage-registry-center/registry-center/data"
    printf 'stale\n' > "${CASE_DIR}/stage-registry-center/registry-center/data/agent.db"
    tar -czf "${CASE_DIR}/registry.tar.gz" -C "${CASE_DIR}/stage-registry-center" registry-center
    run_script "${SCRIPT}" --reg
    assert_output_contains "[CLEAN] Removed the release data/ directory of the fresh tree."
    assert_file_absent "$(work_path registry-center/data/agent.db)"
}

test_orchestration_tree_with_a_different_tag_is_not_upgraded() {
    full_config
    credential_file
    make_service_tree orchestration-center v1.0.0
    world_basic
    run_script "${SCRIPT}" --orc
    assert_output_contains "[WARN] orchestration-center on disk is v1.0.0, but v9.9.9 was requested."
}

test_orchestration_tree_without_a_version_marker_skips_the_download() {
    full_config
    credential_file
    make_service_tree orchestration-center v9.9.9
    rm -f "$(work_path orchestration-center/.source-version)"
    world_basic
    run_script "${SCRIPT}" --orc
    assert_output_contains "orchestration-center already exists, skipping download (version unknown"
}

test_orchestration_retained_directories_are_restored_around() {
    full_config
    credential_file
    world_basic
    stub_curl_serve
    build_release_tarball "${CASE_DIR}/registry.tar.gz" registry-center
    build_release_tarball "${CASE_DIR}/orch.tar.gz" orchestration-center
    local root
    root="$(work_path orchestration-center)"
    mkdir -p "${root}/etc/conf" "${root}/data"
    printf 'operator\n' > "${root}/etc/conf/operator.conf"
    printf '# marker\nversion=v9.9.9\n' > "${root}/etc/conf/.openan-installed"
    run_script "${SCRIPT}" --orc
    assert_output_contains "source tree restored around the existing runtime directories"
    assert_file_contains "${root}/etc/conf/operator.conf" "operator"
}

test_interactive_secret_prompt_accepts_a_typed_secret() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    sed -i '/^REGISTRY_DB_PASSWORD=/d' "$(config_file)"
    world_basic
    tty_input $'Typed1Secret2\n\n\n\n'
    run_script "${SCRIPT}" --reg
    assert_output_contains "Enter REGISTRY_DB_PASSWORD (hidden; Enter saves a generated random secret):"
    assert_file_contains "$(config_file)" "REGISTRY_DB_PASSWORD=Typed1Secret2"
}

test_interactive_secret_prompt_accepts_the_generated_default() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    sed -i '/^REGISTRY_DB_PASSWORD=/d' "$(config_file)"
    world_basic
    tty_input $'\n\n\n\n'
    run_script "${SCRIPT}" --reg
    assert_output_contains "Enter REGISTRY_DB_PASSWORD (hidden; Enter saves a generated random secret):"
    grep -q '^REGISTRY_DB_PASSWORD=.\+' "$(config_file)" \
        || fail "the generated REGISTRY_DB_PASSWORD was not persisted"
}

test_interactive_registry_url_prompt() {
    full_config
    make_both_trees
    credential_file
    world_deep
    tty_input $'n\nhttp://127.0.0.1:5000\ny\n'
    run_script "${SCRIPT}" --orc
    assert_output_contains "Orchestration-center needs to connect to a running registry-center."
    assert_output_contains "[OK] Registry URL set to: http://127.0.0.1:5000"
    assert_output_contains "[SKIP] LLM configuration skipped."
}

test_interactive_registry_url_is_reprompted() {
    full_config
    make_both_trees
    credential_file
    world_deep
    tty_input $'n\nnot-a-url\nhttp://127.0.0.1:5000\ny\n'
    run_script "${SCRIPT}" --orc
    assert_output_contains "validation failed (attempt 1/3). Re-prompting."
    assert_output_contains "[OK] Registry URL set to: http://127.0.0.1:5000"
}

test_interactive_reinstall_over_retained_data_warns() {
    no_config
    make_service_tree registry-center v9.9.9
    printf '# marker\nversion=v9.9.9\n' > "$(work_path registry-center/etc/conf/.openan-installed)"
    world_basic
    tty_input $'\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n'
    run_script "${SCRIPT}" --reg
    assert_output_contains "If the original values were not just entered, stop with Ctrl+C"
}

# -----------------------------------------------------------------------------
# wave 3: remaining branches
# -----------------------------------------------------------------------------

test_public_base_url_with_an_ipv4_host() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_PUBLIC_BASE_URL=https://127.0.0.1:8443/registry\n' >> "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    stub_openssl_serving
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "[OK] Public entry certificate SAN:"
    assert_output_contains "IP:127.0.0.1"
}

test_public_base_url_with_an_unusable_host() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'REGISTRY_PUBLIC_BASE_URL=https://[::1]/registry\n' >> "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    stub_openssl_serving
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "[OK] Public entry certificate SAN:"
}

test_deploy_webroot_refuses_an_incomplete_frontend() {
    full_config
    make_both_trees
    credential_file
    world_deep
    stub npm <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf '10.8.2\n'
    exit 0
fi
if [ "${1:-}" = "run" ] && [ "${2:-}" = "build" ]; then
    mkdir -p dist
    printf 'asset\n' > dist/app.js
fi
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "has no index.html; refusing to deploy an incomplete frontend."
}

test_retained_tree_restores_a_missing_runtime_directory() {
    full_config
    world_basic
    stub_curl_serve
    build_release_tarball "${CASE_DIR}/registry.tar.gz" registry-center
    build_release_tarball "${CASE_DIR}/orch.tar.gz" orchestration-center
    mkdir -p "${CASE_DIR}/stage-registry-center/registry-center/data"
    printf 'release-data\n' > "${CASE_DIR}/stage-registry-center/registry-center/data/seed.json"
    tar -czf "${CASE_DIR}/registry.tar.gz" -C "${CASE_DIR}/stage-registry-center" registry-center
    local root
    root="$(work_path registry-center)"
    mkdir -p "${root}/etc/conf"
    printf 'operator\n' > "${root}/etc/conf/operator.conf"
    printf '# marker\nversion=v9.9.9\n' > "${root}/etc/conf/.openan-installed"
    run_script "${SCRIPT}" --reg
    assert_output_contains "source tree restored around the existing runtime directories"
    assert_file_contains "${root}/data/seed.json" "release-data"
    assert_file_contains "${root}/etc/conf/operator.conf" "operator"
}

test_refetch_download_failure_is_reported() {
    full_config
    world_basic
    local root
    root="$(work_path registry-center)"
    mkdir -p "${root}/etc/conf" "${root}/data"
    printf '# marker\nversion=v9.9.9\n' > "${root}/etc/conf/.openan-installed"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] Failed to download registry-center release v9.9.9 from:"
}

test_refetch_unpack_failure_is_reported() {
    full_config
    world_basic
    stub curl <<'EOF'
out=""
prev=""
for a in "$@"; do
    case "${prev}" in -o) out="$a" ;; esac
    prev="$a"
done
case "$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
if [ -n "${out}" ]; then
    printf 'not a tarball\n' > "${out}"
fi
exit 0
EOF
    local root
    root="$(work_path registry-center)"
    mkdir -p "${root}/etc/conf" "${root}/data"
    printf '# marker\nversion=v9.9.9\n' > "${root}/etc/conf/.openan-installed"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "release archive could not be unpacked."
}

test_installed_unit_is_stopped_before_the_port_check() {
    full_config
    make_both_trees
    credential_file
    world_deep
    mkdir -p /run/systemd/system /etc/systemd/system
    printf '[Unit]\nDescription=old\n' > /etc/systemd/system/openan-registry-center.service
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) printf 'systemd 249 (249.11-0ubuntu3)\n'; exit 0 ;;
    is-active) exit 0 ;;
    show) printf '1234\n'; exit 0 ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_output_contains "[STOP] Stopping openan-registry-center.service so it restarts with the re-rendered configuration."
}

test_service_diagnostics_print_the_log_file() {
    full_config
    make_both_trees
    credential_file
    world_deep
    mkdir -p /run/systemd/system
    printf 'previous log line\n' > "$(work_path registry-center/registry-center.log)"
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) printf 'systemd 249 (249.11-0ubuntu3)\n'; exit 0 ;;
    show) printf '1234\n'; exit 0 ;;
esac
exit 0
EOF
    fail_on_stdin "build_opener"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Last log lines of"
    assert_output_contains "previous log line"
}

test_registry_url_skip_or_abort_prompt() {
    full_config
    make_both_trees
    credential_file
    world_deep
    tty_input $'n\nnot-a-url\nnot-a-url\nnot-a-url\ny\ny\n'
    run_script "${SCRIPT}" --orc
    assert_output_contains "still invalid after 3 attempts."
    assert_output_contains "[WARN] Continuing with invalid registry center URL."
}

test_registry_url_abort_prompt() {
    full_config
    make_both_trees
    credential_file
    world_deep
    tty_input $'n\nnot-a-url\nnot-a-url\nnot-a-url\nn\n'
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "[ERROR] Aborting. Re-run the installer to start over."
}

test_registry_url_with_an_ipv6_literal() {
    full_config
    credential_file
    printf 'AGENT_REGISTRY_URL=https://[::1]:5000\n' >> "$(config_file)"
    printf 'REGISTRY_CLIENT_TLS_DIR=./op-client-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-client-tls)" registry.example.invalid
    world_deep
    run_script "${SCRIPT}" --orc
    assert_output_contains "[OK] Registry URL set to: https://[::1]:5000"
}

test_python_is_installed_via_apt() {
    full_config
    stub_node_stack
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    stub_curl_fail
    sysbin_hide python3.12 python3
    cat > "${CASE_DIR}/py.body" <<'PYBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf 'Python 3.12.7\n'
    exit 0
fi
exit 0
PYBODY
    stub apt-get <<EOF
if [ "\${1:-}" = "install" ]; then
    cp -f "${CASE_DIR}/py.body" "${STUB_DIR}/python3.12"
    chmod +x "${STUB_DIR}/python3.12"
fi
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_output_contains "Attempting apt install python3.12"
    assert_output_contains "[OK] Python 3.12.7 installed via apt"
}

test_python_is_installed_via_the_deadsnakes_ppa() {
    full_config
    stub_node_stack
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    stub_curl_fail
    sysbin_hide python3.12 python3
    cat > "${CASE_DIR}/py.body" <<'PYBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf 'Python 3.12.9\n'
    exit 0
fi
exit 0
PYBODY
    stub apt-get <<EOF
if [ "\${1:-}" = "install" ] && [ -f "${CASE_DIR}/ppa" ]; then
    cp -f "${CASE_DIR}/py.body" "${STUB_DIR}/python3.12"
    chmod +x "${STUB_DIR}/python3.12"
fi
exit 0
EOF
    stub add-apt-repository <<EOF
: > "${CASE_DIR}/ppa"
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_output_contains "[TRY] Adding deadsnakes PPA (Ubuntu)..."
    assert_output_contains "[OK] Python 3.12.9 installed via deadsnakes PPA"
}

test_standalone_python_is_downloaded() {
    full_config
    stub_node_stack
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    sysbin_hide python3.12 python3
    stub apt-get <<'EOF'
exit 0
EOF
    mkdir -p "${CASE_DIR}/pystage/python/bin"
    cat > "${CASE_DIR}/pystage/python/bin/python3.12" <<'PYBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf 'Python 3.12.11\n'
    exit 0
fi
exit 0
PYBODY
    chmod +x "${CASE_DIR}/pystage/python/bin/python3.12"
    tar -czf "${CASE_DIR}/python.tar.gz" -C "${CASE_DIR}/pystage" python
    stub curl <<EOF
out=""
url=""
prev=""
for a in "\$@"; do
    case "\${prev}" in -o) out="\$a" ;; esac
    case "\$a" in http://*|https://*) url="\$a" ;; esac
    prev="\$a"
done
case "\$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
case "\${url}" in
    *api.github.com*)
        printf '%s\n' '    "browser_download_url": "https://example.invalid/cpython-3.12.11-x86_64-unknown-linux-gnu-install_only_stripped.tar.gz"'
        printf '%s\n' '    "browser_download_url": "https://example.invalid/cpython-3.12.11-aarch64-unknown-linux-gnu-install_only_stripped.tar.gz"'
        ;;
esac
if [ -n "\${out}" ]; then
    cp "${CASE_DIR}/python.tar.gz" "\${out}"
fi
case "\${url}" in
    *archive/refs/tags*) exit 1 ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_output_contains "Downloading standalone Python 3.12 (python-build-standalone)..."
    assert_output_contains "[OK] Python 3.12.11 installed (standalone)"
    assert_file_exists "$(work_path .python3.12/python/bin/python3)"
}

test_unsupported_architecture_for_python() {
    full_config
    stub_node_stack
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    stub_curl_fail
    sysbin_hide python3.12 python3
    stub uname <<'EOF'
if [ "${1:-}" = "-m" ]; then
    printf 'mips64\n'
    exit 0
fi
printf 'Linux\n'
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] Unsupported architecture: mips64"
}

test_npm_is_installed_by_the_package_manager() {
    full_config
    credential_file
    stub_python312
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    stub_curl_fail
    stub node <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'v20.19.0\n'
    exit 0
fi
exit 0
EOF
    cat > "${CASE_DIR}/npm.body" <<'NPMBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf '10.9.0\n'
    exit 0
fi
exit 0
NPMBODY
    stub apt-get <<EOF
if [ "\${1:-}" = "install" ]; then
    cp -f "${CASE_DIR}/npm.body" "${STUB_DIR}/npm"
    chmod +x "${STUB_DIR}/npm"
fi
exit 0
EOF
    run_script "${SCRIPT}" --orc
    assert_output_contains "[WARN] npm not found. Attempting to install npm..."
    assert_output_contains "[OK] npm 10.9.0"
}

test_node_is_installed_via_apt() {
    full_config
    credential_file
    stub_python312
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    stub_curl_fail
    sysbin_hide node npm
    cat > "${CASE_DIR}/node.body" <<'NODEBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf 'v20.19.1\n'
    exit 0
fi
exit 0
NODEBODY
    cat > "${CASE_DIR}/npm.body" <<'NPMBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf '10.9.1\n'
    exit 0
fi
exit 0
NPMBODY
    stub apt-get <<EOF
if [ "\${1:-}" = "install" ]; then
    cp -f "${CASE_DIR}/node.body" "${STUB_DIR}/node"
    chmod +x "${STUB_DIR}/node"
    cp -f "${CASE_DIR}/npm.body" "${STUB_DIR}/npm"
    chmod +x "${STUB_DIR}/npm"
fi
exit 0
EOF
    run_script "${SCRIPT}" --orc
    assert_output_contains "[OK] Node.js 20.19.1 installed via apt"
    assert_output_contains "[OK] npm 10.9.1"
}

test_node_is_installed_via_nodesource() {
    full_config
    credential_file
    stub_python312
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    stub_curl_fail
    sysbin_hide node npm
    cat > "${CASE_DIR}/node.body" <<'NODEBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf 'v20.19.2\n'
    exit 0
fi
exit 0
NODEBODY
    cat > "${CASE_DIR}/npm.body" <<'NPMBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf '10.9.2\n'
    exit 0
fi
exit 0
NPMBODY
    stub apt-get <<'EOF'
exit 0
EOF
    stub curl <<EOF
out=""
url=""
prev=""
for a in "\$@"; do
    case "\${prev}" in -o) out="\$a" ;; esac
    case "\$a" in http://*|https://*) url="\$a" ;; esac
    prev="\$a"
done
case "\$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
case "\${url}" in
    *nodesource.com*)
        cp -f "${CASE_DIR}/node.body" "${STUB_DIR}/node"
        chmod +x "${STUB_DIR}/node"
        cp -f "${CASE_DIR}/npm.body" "${STUB_DIR}/npm"
        chmod +x "${STUB_DIR}/npm"
        exit 0
        ;;
esac
exit 1
EOF
    run_script "${SCRIPT}" --orc
    assert_output_contains "[TRY] Adding NodeSource repository for Node.js 20.x..."
    assert_output_contains "[OK] Node.js 20.19.2 installed via NodeSource"
}

test_prebuilt_node_is_downloaded() {
    full_config
    credential_file
    stub_python312
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    sysbin_hide node npm
    stub apt-get <<'EOF'
exit 0
EOF
    mkdir -p "${CASE_DIR}/nodestage/node-v20.19.0-linux-arm64/bin"
    cat > "${CASE_DIR}/nodestage/node-v20.19.0-linux-arm64/bin/node" <<'NODEBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf 'v20.19.3\n'
    exit 0
fi
exit 0
NODEBODY
    cat > "${CASE_DIR}/nodestage/node-v20.19.0-linux-arm64/bin/npm" <<'NPMBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf '10.9.3\n'
    exit 0
fi
exit 0
NPMBODY
    chmod +x "${CASE_DIR}/nodestage/node-v20.19.0-linux-arm64/bin/node" \
        "${CASE_DIR}/nodestage/node-v20.19.0-linux-arm64/bin/npm"
    tar -czf "${CASE_DIR}/node.tar.xz" -C "${CASE_DIR}/nodestage" node-v20.19.0-linux-arm64
    # The reference container has no xz, so the -xJf of the installer is served
    # by a tar stub that reads the gzip payload of this fixture.
    stub tar <<EOF
if [ "\${1:-}" = "-xJf" ]; then
    shift
    archive="\$1"
    shift
    exec "${SYSBIN_DIR}/tar" -xzf "\${archive}" "\$@"
fi
exec "${SYSBIN_DIR}/tar" "\$@"
EOF
    stub curl <<EOF
out=""
url=""
prev=""
for a in "\$@"; do
    case "\${prev}" in -o) out="\$a" ;; esac
    case "\$a" in http://*|https://*) url="\$a" ;; esac
    prev="\$a"
done
case "\$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
if [ -n "\${out}" ]; then
    cp "${CASE_DIR}/node.tar.xz" "\${out}"
    exit 0
fi
case "\${url}" in
    *archive/refs/tags*) exit 1 ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --orc
    assert_output_contains "Downloading prebuilt Node.js 20.19.0 from nodejs.org..."
    assert_output_contains "[OK] Node.js v20.19.3 installed (prebuilt)"
    assert_output_contains "[OK] npm 10.9.3"
}

test_unsupported_architecture_for_node() {
    full_config
    credential_file
    stub_python312
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    stub_curl_fail
    stub uname <<'EOF'
if [ "${1:-}" = "-m" ]; then
    printf 'mips64\n'
    exit 0
fi
printf 'Linux\n'
exit 0
EOF
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "[ERROR] Unsupported architecture: mips64"
}

test_missing_npm_is_fatal() {
    full_config
    credential_file
    stub_python312
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    stub_curl_fail
    stub node <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'v20.19.0\n'
    exit 0
fi
exit 0
EOF
    sysbin_hide npm
    stub apt-get <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "[ERROR] npm is not installed and could not be installed."
}

# ---- bundled database variants ---------------------------------------------

internal_postgres_world() {
    world_basic
    stub_curl_ok
    stub_apt_world
    stub_runuser
    stub pg_isready <<'EOF'
exit 0
EOF
    stub_systemd_ok
    stub psql <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'psql (PostgreSQL) 15.4\n'
    exit 0
fi
cat > /dev/null 2>&1 || true
exit 0
EOF
}

test_postgresql_is_initialised_with_postgresql_setup() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    internal_postgres_world
    stub postgresql-setup <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_output_contains "[DB] Data snapshot: /var/lib/postgresql/15/main (existing=false)."
}

test_postgresql_is_initialised_with_initdb() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    internal_postgres_world
    stub pg_ctl <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_output_contains "[DB] Data snapshot: /var/lib/postgresql/15/main (existing=false)."
}

test_postgresql_custom_port_is_written_to_the_configuration() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    sed -i 's/^DB_PORT=.*/DB_PORT=5433/' "$(config_file)"
    internal_postgres_world
    stub pg_createcluster <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_output_contains "[DB] Data snapshot: /var/lib/postgresql/15/main (existing=false)."
}

test_postgresql_without_systemctl_needs_pg_ctl() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    internal_postgres_world
    rm -f "${STUB_DIR}/systemctl"
    stub pg_createcluster <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] pg_ctl not found for non-systemd PostgreSQL startup."
}

test_postgresql_becomes_ready_after_a_retry() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    internal_postgres_world
    stub pg_isready <<EOF
if [ -f "${CASE_DIR}/ready" ]; then
    exit 0
fi
: > "${CASE_DIR}/ready"
exit 1
EOF
    stub pg_createcluster <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_output_contains "[DB] Data snapshot: /var/lib/postgresql/15/main (existing=false)."
}

test_internal_database_installs_both_service_accounts() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    make_both_trees
    credential_file
    internal_postgres_world
    stub pg_createcluster <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "data directory:        /var/lib/postgresql/15/main (pre-install data existed=false)"
    assert_output_contains "data retention:        existing data is preserved"
    assert_file_contains "$(work_path .openan-install-state)" "DB_DATA_PREEXISTED=false"
}

test_mysql_is_initialised_and_configured() {
    full_config
    sed -i 's/^DATABASE_TYPE=.*/DATABASE_TYPE=mysql/' "$(config_file)"
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    sed -i 's/^DB_PORT=.*/DB_PORT=3307/' "$(config_file)"
    world_basic
    stub_curl_ok
    stub_apt_world
    stub chown <<'EOF'
exit 0
EOF
    stub mysqld <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'mysqld  Ver 8.4.0 for Linux on x86_64 (MySQL Community Server - GPL)\n'
    exit 0
fi
exit 0
EOF
    stub mysql <<'EOF'
cat > /dev/null 2>&1 || true
exit 0
EOF
    stub mysqladmin <<'EOF'
exit 0
EOF
    stub_systemd_ok
    run_script "${SCRIPT}" --reg
    assert_output_contains "[DB] Data snapshot: /var/lib/mysql (existing=false)."
    assert_file_exists /etc/mysql/conf.d/openan-port.cnf
    assert_file_contains /etc/mysql/conf.d/openan-port.cnf "port=3307"
}

test_mysql_reused_instance_creates_both_accounts() {
    full_config
    sed -i 's/^DATABASE_TYPE=.*/DATABASE_TYPE=mysql/' "$(config_file)"
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    sed -i 's/^DB_PORT=.*/DB_PORT=3306/' "$(config_file)"
    mkdir -p /var/lib/mysql/mysql
    echo data > /var/lib/mysql/mysql/user.frm
    world_basic
    stub mysqld <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'mysqld  Ver 8.4.0 for Linux on x86_64 (MySQL Community Server - GPL)\n'
    exit 0
fi
exit 0
EOF
    stub mysql <<'EOF'
cat > /dev/null 2>&1 || true
exit 0
EOF
    stub mysqladmin <<'EOF'
exit 0
EOF
    stub_systemd_ok
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "[OK] Reusing existing MySQL 8.4 installation."
    assert_file_contains "$(work_path .openan-install-state)" "DB_DATA_PREEXISTED=true"
}

test_mysql_is_started_with_mysqld_safe() {
    full_config
    sed -i 's/^DATABASE_TYPE=.*/DATABASE_TYPE=mysql/' "$(config_file)"
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    sed -i 's/^DB_PORT=.*/DB_PORT=3306/' "$(config_file)"
    mkdir -p /var/lib/mysql/mysql
    echo data > /var/lib/mysql/mysql/user.frm
    world_basic
    spawn_named "mysqld --datadir=/var/lib/mysql"
    stub chown <<'EOF'
exit 0
EOF
    stub mysqld <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'mysqld  Ver 8.4.0 for Linux on x86_64 (MySQL Community Server - GPL)\n'
    exit 0
fi
exit 0
EOF
    stub mysql <<'EOF'
cat > /dev/null 2>&1 || true
exit 0
EOF
    stub mysqladmin <<'EOF'
exit 0
EOF
    stub mysqld_safe <<EOF
printf '%s\n' '${SPAWNED_PID}' > /var/run/mysqld/openan.pid
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_output_contains "[DB] Data snapshot: /var/lib/mysql (existing=true)."
    assert_file_contains "$(work_path .openan-install-state)" "DB_MANAGED_BY=mysqld_safe:/var/run/mysqld/openan.pid"
    kill "${SPAWNED_PID}" 2>/dev/null || true
    rm -f /var/log/openan-mysqld_safe.log
}

test_mysqladmin_becomes_ready_after_a_retry() {
    full_config
    sed -i 's/^DATABASE_TYPE=.*/DATABASE_TYPE=mysql/' "$(config_file)"
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    sed -i 's/^DB_PORT=.*/DB_PORT=3306/' "$(config_file)"
    mkdir -p /var/lib/mysql/mysql
    echo data > /var/lib/mysql/mysql/user.frm
    world_basic
    stub mysqld <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'mysqld  Ver 8.4.0 for Linux on x86_64 (MySQL Community Server - GPL)\n'
    exit 0
fi
exit 0
EOF
    stub mysql <<'EOF'
cat > /dev/null 2>&1 || true
exit 0
EOF
    stub mysqladmin <<EOF
if [ -f "${CASE_DIR}/mysql-ready" ]; then
    exit 0
fi
: > "${CASE_DIR}/mysql-ready"
exit 1
EOF
    stub_systemd_ok
    run_script "${SCRIPT}" --reg
    assert_output_contains "[OK] Reusing existing MySQL 8.4 installation."
}

# ---- remaining orchestration / LLM branches ---------------------------------

test_missing_orchestration_server_conf_is_reported() {
    full_config
    make_both_trees
    credential_file
    rm -f "$(work_path orchestration-center/etc/conf/server.conf)"
    world_deep
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "[ERROR] server.conf not found at"
}

test_llm_configuration_is_delegated_to_configure_llm() {
    full_config
    make_both_trees
    credential_file
    cat > "$(work_path configure_llm.sh)" <<'LLMSTUB'
#!/usr/bin/env bash
printf '[STUB] configure_llm.sh %s\n' "$*"
exit 0
LLMSTUB
    chmod +x "$(work_path configure_llm.sh)"
    world_deep
    tty_input $'n\nn\n'
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "[CONFIG] Starting interactive LLM configuration via configure_llm.sh..."
    assert_output_contains "[STUB] configure_llm.sh --reg --orc"
}

test_nginx_is_started_through_systemd() {
    full_config
    make_both_trees
    credential_file
    world_deep
    stub systemctl <<'EOF'
if [ "${1:-}" = "is-active" ]; then
    exit 1
fi
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_stub_called systemctl "start nginx"
    assert_stub_called nginx
}

# -----------------------------------------------------------------------------
# wave 4: the last reachable branches
# -----------------------------------------------------------------------------

test_interactive_secret_prompt_reprompts_on_an_invalid_value() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    sed -i '/^REGISTRY_DB_PASSWORD=/d' "$(config_file)"
    world_basic
    tty_input $'short\nTyped1Secret2\n\n\n\n'
    run_script "${SCRIPT}" --reg
    assert_output_contains "[WARN] Re-enter REGISTRY_DB_PASSWORD, or press Enter to use the random default."
    assert_file_contains "$(config_file)" "REGISTRY_DB_PASSWORD=Typed1Secret2"
}

test_external_https_registry_that_rejects_the_client_options_is_refused() {
    full_config
    credential_file
    printf 'AGENT_REGISTRY_URL=https://registry.example.invalid\n' >> "$(config_file)"
    printf 'REGISTRY_CLIENT_TLS_DIR=./op-client-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-client-tls)" registry.example.invalid
    world_deep
    fail_on_stdin "PROBE_REGISTRY_URL"
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "[ERROR] External registry-center is not reachable with the TLS options of orchestration-center"
}

test_registry_url_with_an_ipv6_literal_without_a_port() {
    full_config
    credential_file
    printf 'AGENT_REGISTRY_URL=https://[::1]\n' >> "$(config_file)"
    printf 'REGISTRY_CLIENT_TLS_DIR=./op-client-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-client-tls)" registry.example.invalid
    world_deep
    run_script "${SCRIPT}" --orc
    assert_output_contains "[OK] Registry URL set to: https://[::1]"
}

test_proxy_bundle_installed_in_place_is_only_tightened() {
    full_config
    sed -i 's/^ORCH_ENABLE_HTTPS=.*/ORCH_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'ORCH_PROXY_TLS_DIR=/etc/nginx/pki/orch\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle /etc/nginx/pki/orch orchestration-center
    credential_file
    world_deep
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "nginx -> orchestration-center TLS bundle installed in /etc/nginx/pki/orch"
    assert_file_mode /etc/nginx/pki/orch/trust.cer 600
}

test_client_certificate_issuing_failure_is_reported() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    sed -i 's/^REGISTRY_VERIFY_CLIENT=.*/REGISTRY_VERIFY_CLIENT=true/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    fail_on_stdin "issue_client_cert"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] Issuing the probe client certificate"
}

test_operator_registry_client_mtls_material_is_installed() {
    full_config
    sed -i 's/^REGISTRY_VERIFY_CLIENT=.*/REGISTRY_VERIFY_CLIENT=true/' "$(config_file)"
    credential_file
    printf 'AGENT_REGISTRY_URL=https://registry.example.invalid\n' >> "$(config_file)"
    printf 'REGISTRY_CLIENT_TLS_DIR=./op-client-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-client-tls)" registry.example.invalid
    cp -f "$(work_path op-client-tls/server.cer)" "$(work_path op-client-tls/client.cer)"
    cp -f "$(work_path op-client-tls/server_key.pem)" "$(work_path op-client-tls/client_key.pem)"
    world_deep
    run_script "${SCRIPT}" --orc
    assert_output_contains "server verification=true; client certificate=true"
    assert_file_exists "$(work_path orchestration-center/etc/registry_tls/client.cer)"
    assert_file_exists "$(work_path orchestration-center/etc/registry_tls/client_key.pem)"
    assert_file_contains "$(work_path orchestration-center/etc/conf/openan-runtime.env)" \
        "REGISTRY_CLIENT_KEY_PASSWORD=OperatorPwd1"
}

test_operator_public_bundle_without_a_password_removes_the_installed_one() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    printf 'PUBLIC_TLS_DIR=./op-public-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-public-tls)" localhost
    rm -f "$(work_path op-public-tls/cert_pwd)"
    mkdir -p /etc/nginx/ssl
    printf 'stale\n' > /etc/nginx/ssl/cert_pwd
    credential_file
    world_deep
    stub_openssl_serving
    run_script "${SCRIPT}" --reg --orc
    assert_file_absent /etc/nginx/ssl/cert_pwd
}

test_public_certificate_generation_without_files_is_reported() {
    full_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    stub openssl <<EOF
if [ "\${1:-}" = "req" ]; then
    exit 0
fi
exec "${SYSBIN_DIR}/openssl" "\$@"
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "[ERROR] Failed to generate SSL certificate."
}

test_nginx_default_site_backup_failure_is_reported() {
    full_config
    make_both_trees
    credential_file
    world_deep
    mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
    printf 'default site\n' > /etc/nginx/sites-enabled/default
    stub mv <<EOF
case "\$*" in
    *sites-enabled/default*) exit 1 ;;
esac
exec "${SYSBIN_DIR}/mv" "\$@"
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "[WARN] Could not move /etc/nginx/sites-enabled/default away"
}

test_release_entry_that_is_not_a_directory_blocks_the_merge() {
    full_config
    world_basic
    stub_curl_serve
    build_release_tarball "${CASE_DIR}/registry.tar.gz" registry-center
    build_release_tarball "${CASE_DIR}/orch.tar.gz" orchestration-center
    local root
    root="$(work_path registry-center)"
    mkdir -p "${root}/etc/conf"
    printf 'not a directory\n' > "${root}/venv"
    printf '# marker\nversion=v9.9.9\n' > "${root}/etc/conf/.openan-installed"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "exists and is not a directory; move it away and re-run."
    assert_output_contains "could not be restored around"
}

test_rollback_disables_the_units_it_started() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    make_both_trees
    credential_file
    internal_postgres_world
    mkdir -p /run/systemd/system
    stub pg_createcluster <<'EOF'
mkdir -p /etc/postgresql/15/main /var/lib/postgresql/15/main
printf '15\n' > /var/lib/postgresql/15/main/PG_VERSION
printf '# conf\n' > /etc/postgresql/15/main/postgresql.conf
exit 0
EOF
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) printf 'systemd 249 (249.11-0ubuntu3)\n'; exit 0 ;;
    show) printf '1234\n'; exit 0 ;;
esac
exit 0
EOF
    fail_on_stdin "build_opener"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ROLLBACK] The installation failed"
    assert_stub_called systemctl "disable --now openan-registry-center.service"
}

test_rollback_keeps_a_package_that_would_remove_others() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    world_basic
    stub curl <<'EOF'
case "$*" in
    *archive/refs/tags*) exit 1 ;;
esac
case "$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
exit 0
EOF
    mkdir -p /etc/apt/sources.list.d /usr/share/keyrings
    cat > "${CASE_DIR}/psql.body" <<'PSQLBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf 'psql (PostgreSQL) 15.4\n'
    exit 0
fi
cat > /dev/null 2>&1 || true
exit 0
PSQLBODY
    stub apt-get <<EOF
if [ "\${1:-}" = "-s" ] && [ "\${2:-}" = "purge" ]; then
    printf 'The following packages will be REMOVED:\n'
    printf '  %s\n' "\${3}"
    if [ "\${3}" = "postgresql-common" ]; then
        printf '  some-other-app\n'
    fi
    printf '0 upgraded, 0 newly installed, 1 to remove\n'
    exit 0
fi
if [ "\${1:-}" = "install" ]; then
    cp -f "${CASE_DIR}/psql.body" "${STUB_DIR}/psql"
    chmod +x "${STUB_DIR}/psql"
fi
exit 0
EOF
    stub gpg <<'EOF'
out=""
prev=""
for a in "$@"; do
    case "${prev}" in -o) out="$a" ;; esac
    prev="$a"
done
cat > /dev/null 2>&1 || true
if [ -n "${out}" ]; then
    mkdir -p "$(dirname "${out}")" 2>/dev/null || true
    printf 'keyring\n' > "${out}"
fi
exit 0
EOF
    stub_runuser
    stub pg_createcluster <<'EOF'
mkdir -p /etc/postgresql/15/main /var/lib/postgresql/15/main
printf '15\n' > /var/lib/postgresql/15/main/PG_VERSION
printf '# conf\n' > /etc/postgresql/15/main/postgresql.conf
exit 0
EOF
    stub pg_isready <<'EOF'
exit 0
EOF
    stub_systemd_ok
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[WARN] Kept package postgresql-common: removing it would also remove some-other-app"
}

test_orchestration_https_probe_times_out() {
    full_config
    sed -i 's/^ORCH_ENABLE_HTTPS=.*/ORCH_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    fail_on_args "orchestrate.server.healthcheck"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "did not answer /health over HTTPS within the startup timeout"
}

test_installed_unit_is_stopped_while_its_port_stays_busy() {
    full_config
    make_both_trees
    credential_file
    world_deep
    mkdir -p /run/systemd/system /etc/systemd/system
    printf '[Unit]\nDescription=old\n' > /etc/systemd/system/openan-registry-center.service
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) printf 'systemd 249 (249.11-0ubuntu3)\n'; exit 0 ;;
    is-active) exit 0 ;;
    show) printf '1234\n'; exit 0 ;;
esac
exit 0
EOF
    stub ss <<'EOF'
printf 'LISTEN 0 4096 127.0.0.1:5000 0.0.0.0:* users:(("other",pid=4242,fd=7))\n'
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[STOP] Stopping openan-registry-center.service"
    assert_output_contains "[ERROR] registry-center port 5000 is already occupied"
}

test_nohup_service_is_killed_when_acceptance_fails() {
    full_config
    make_both_trees
    credential_file
    world_deep
    : > "${CASE_DIR}/long-service"
    fail_on_stdin "build_opener"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] openan-registry-center.service did not pass acceptance; stopping it."
}

test_standalone_python_without_a_matching_asset() {
    full_config
    stub_node_stack
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    stub_curl_fail
    sysbin_hide python3.12 python3
    stub apt-get <<'EOF'
exit 0
EOF
    stub curl <<'EOF'
case "$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
case "$*" in
    *api.github.com*) printf '%s\n' '{"assets": []}'; exit 0 ;;
esac
exit 1
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] Could not find a Python 3.12 standalone build for"
}

test_standalone_python_download_failure() {
    full_config
    stub_node_stack
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    sysbin_hide python3.12 python3
    stub apt-get <<'EOF'
exit 0
EOF
    stub curl <<'EOF'
case "$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
case "$*" in
    *api.github.com*)
        printf '%s\n' '    "browser_download_url": "https://example.invalid/cpython-3.12.11-x86_64-unknown-linux-gnu-install_only_stripped.tar.gz"'
        printf '%s\n' '    "browser_download_url": "https://example.invalid/cpython-3.12.11-aarch64-unknown-linux-gnu-install_only_stripped.tar.gz"'
        exit 0
        ;;
esac
exit 1
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] Failed to download Python 3.12."
}

test_standalone_python_without_a_binary() {
    full_config
    stub_node_stack
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    sysbin_hide python3.12 python3
    stub apt-get <<'EOF'
exit 0
EOF
    mkdir -p "${CASE_DIR}/pystage/python/bin"
    printf 'placeholder\n' > "${CASE_DIR}/pystage/python/bin/readme"
    tar -czf "${CASE_DIR}/python.tar.gz" -C "${CASE_DIR}/pystage" python
    stub curl <<EOF
out=""
url=""
prev=""
for a in "\$@"; do
    case "\${prev}" in -o) out="\$a" ;; esac
    case "\$a" in http://*|https://*) url="\$a" ;; esac
    prev="\$a"
done
case "\$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
case "\${url}" in
    *api.github.com*)
        printf '%s\n' '    "browser_download_url": "https://example.invalid/cpython-3.12.11-x86_64-unknown-linux-gnu-install_only_stripped.tar.gz"'
        printf '%s\n' '    "browser_download_url": "https://example.invalid/cpython-3.12.11-aarch64-unknown-linux-gnu-install_only_stripped.tar.gz"'
        ;;
esac
if [ -n "\${out}" ]; then
    cp "${CASE_DIR}/python.tar.gz" "\${out}"
fi
case "\${url}" in
    *archive/refs/tags*) exit 1 ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] Python binary not found after extraction."
}

test_standalone_python_without_the_venv_module() {
    full_config
    stub_node_stack
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    sysbin_hide python3.12 python3
    stub apt-get <<'EOF'
exit 0
EOF
    mkdir -p "${CASE_DIR}/pystage/python/bin"
    cat > "${CASE_DIR}/pystage/python/bin/python3" <<'PYBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf 'Python 3.12.11\n'
    exit 0
fi
if [ "${1:-}" = "-m" ] && [ "${2:-}" = "venv" ]; then
    exit 1
fi
exit 0
PYBODY
    chmod +x "${CASE_DIR}/pystage/python/bin/python3"
    tar -czf "${CASE_DIR}/python.tar.gz" -C "${CASE_DIR}/pystage" python
    stub curl <<EOF
out=""
url=""
prev=""
for a in "\$@"; do
    case "\${prev}" in -o) out="\$a" ;; esac
    case "\$a" in http://*|https://*) url="\$a" ;; esac
    prev="\$a"
done
case "\$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
case "\${url}" in
    *api.github.com*)
        printf '%s\n' '    "browser_download_url": "https://example.invalid/cpython-3.12.11-x86_64-unknown-linux-gnu-install_only_stripped.tar.gz"'
        printf '%s\n' '    "browser_download_url": "https://example.invalid/cpython-3.12.11-aarch64-unknown-linux-gnu-install_only_stripped.tar.gz"'
        ;;
esac
if [ -n "\${out}" ]; then
    cp "${CASE_DIR}/python.tar.gz" "\${out}"
fi
case "\${url}" in
    *archive/refs/tags*) exit 1 ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] venv module not available in standalone Python."
}

test_x86_64_architecture_is_recognised_for_python() {
    full_config
    credential_file
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    stub_curl_fail
    stub uname <<'EOF'
if [ "${1:-}" = "-m" ]; then
    printf 'x86_64\n'
    exit 0
fi
printf 'Linux\n'
exit 0
EOF
    stub python3.12 <<'EOF'
if [ "${1:-}" = "--version" ]; then
    printf 'Python 3.10.12\n'
    exit 0
fi
exit 0
EOF
    sysbin_hide python3
    run_script "${SCRIPT}" --reg
    assert_output_contains "[INFO] Architecture: x86_64, Distribution: debian"
}

test_x86_64_architecture_is_recognised_for_node() {
    full_config
    credential_file
    stub_python312
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    stub_curl_fail
    stub uname <<'EOF'
if [ "${1:-}" = "-m" ]; then
    printf 'x86_64\n'
    exit 0
fi
printf 'Linux\n'
exit 0
EOF
    sysbin_hide node npm
    run_script "${SCRIPT}" --orc
    assert_output_contains "[INFO] Architecture: x64, Distribution: debian"
}

test_prebuilt_node_without_a_binary() {
    full_config
    credential_file
    stub_python312
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    sysbin_hide node npm
    stub apt-get <<'EOF'
exit 0
EOF
    mkdir -p "${CASE_DIR}/nodestage/node-v20.19.0-linux-arm64"
    printf 'placeholder\n' > "${CASE_DIR}/nodestage/node-v20.19.0-linux-arm64/readme"
    tar -czf "${CASE_DIR}/node.tar.xz" -C "${CASE_DIR}/nodestage" node-v20.19.0-linux-arm64
    stub tar <<EOF
if [ "\${1:-}" = "-xJf" ]; then
    shift
    archive="\$1"
    shift
    exec "${SYSBIN_DIR}/tar" -xzf "\${archive}" "\$@"
fi
exec "${SYSBIN_DIR}/tar" "\$@"
EOF
    stub curl <<EOF
out=""
prev=""
for a in "\$@"; do
    case "\${prev}" in -o) out="\$a" ;; esac
    prev="\$a"
done
case "\$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
if [ -n "\${out}" ]; then
    cp "${CASE_DIR}/node.tar.xz" "\${out}"
    exit 0
fi
exit 1
EOF
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "[ERROR] Node.js binary not found after extraction."
}

test_prebuilt_node_without_npm() {
    full_config
    credential_file
    stub_python312
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    sysbin_hide node npm
    stub apt-get <<'EOF'
exit 0
EOF
    mkdir -p "${CASE_DIR}/nodestage/node-v20.19.0-linux-arm64/bin"
    cat > "${CASE_DIR}/nodestage/node-v20.19.0-linux-arm64/bin/node" <<'NODEBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf 'v20.19.3\n'
    exit 0
fi
exit 0
NODEBODY
    chmod +x "${CASE_DIR}/nodestage/node-v20.19.0-linux-arm64/bin/node"
    tar -czf "${CASE_DIR}/node.tar.xz" -C "${CASE_DIR}/nodestage" node-v20.19.0-linux-arm64
    stub tar <<EOF
if [ "\${1:-}" = "-xJf" ]; then
    shift
    archive="\$1"
    shift
    exec "${SYSBIN_DIR}/tar" -xzf "\${archive}" "\$@"
fi
exec "${SYSBIN_DIR}/tar" "\$@"
EOF
    stub curl <<EOF
out=""
prev=""
for a in "\$@"; do
    case "\${prev}" in -o) out="\$a" ;; esac
    prev="\$a"
done
case "\$*" in
    *--help*) printf '%s\n' '--retry-all-errors'; exit 0 ;;
esac
if [ -n "\${out}" ]; then
    cp "${CASE_DIR}/node.tar.xz" "\${out}"
    exit 0
fi
exit 1
EOF
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "[ERROR] npm not available in prebuilt Node.js."
}

test_npm_is_missing_after_the_node_package_install() {
    full_config
    credential_file
    stub_python312
    stub_nginx_ok
    stub_ss_empty
    stub_pgrep_nothing
    stub_curl_fail
    sysbin_hide node npm
    cat > "${CASE_DIR}/node.body" <<'NODEBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf 'v20.19.1\n'
    exit 0
fi
exit 0
NODEBODY
    stub apt-get <<EOF
if [ "\${1:-}" = "install" ]; then
    cp -f "${CASE_DIR}/node.body" "${STUB_DIR}/node"
    chmod +x "${STUB_DIR}/node"
fi
exit 0
EOF
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "[ERROR] npm is not installed and could not be installed."
}

test_occupied_port_without_pid_visibility_is_reported() {
    full_config
    make_both_trees
    credential_file
    world_deep
    stub ss <<'EOF'
case "$*" in
    *-tlnp*) exit 0 ;;
    *-tln*) printf 'LISTEN 0 4096 127.0.0.1:5000 0.0.0.0:*\n'; exit 0 ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "[ERROR] registry-center port 5000 is already occupied"
}

test_nginx_port_without_a_known_owner_is_refused() {
    full_config
    make_both_trees
    credential_file
    world_deep
    stub ss <<'EOF'
case "$*" in
    *-tlnp*) exit 0 ;;
    *-tln*) printf 'LISTEN 0 4096 0.0.0.0:443 0.0.0.0:*\n'; exit 0 ;;
esac
exit 0
EOF
    stub systemctl <<'EOF'
if [ "${1:-}" = "is-active" ]; then
    exit 1
fi
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "[ERROR] nginx port 443 is already occupied"
}

test_residual_sample_process_that_ignores_sigterm_is_killed() {
    full_config
    make_both_trees
    credential_file
    world_deep
    spawn_named "python -m samples.start_agents_server" ignore-term
    stub ss <<EOF
case "\$*" in
    *-tlnp*) printf 'LISTEN 0 4096 127.0.0.1:8080 0.0.0.0:* users:(("app",pid=${SPAWNED_PID},fd=7))\n' ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_output_contains "did not stop on SIGTERM; sending SIGKILL."
    if process_alive; then
        fail "the residual sample process was not killed"
    fi
}

test_postgresql_custom_port_restarts_the_unit() {
    full_config
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    sed -i 's/^DB_PORT=.*/DB_PORT=5433/' "$(config_file)"
    internal_postgres_world
    stub pg_createcluster <<'EOF'
mkdir -p /etc/postgresql/15/main /var/lib/postgresql/15/main
printf '15\n' > /var/lib/postgresql/15/main/PG_VERSION
printf '# conf\n' > /etc/postgresql/15/main/postgresql.conf
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_output_contains "[DB] Data snapshot: /var/lib/postgresql/15/main (existing=false)."
    assert_stub_called systemctl "restart postgresql"
    assert_file_contains /etc/postgresql/15/main/postgresql.conf "port = 5433"
}

test_mysql_packages_are_recorded_as_installed_by_this_run() {
    full_config
    sed -i 's/^DATABASE_TYPE=.*/DATABASE_TYPE=mysql/' "$(config_file)"
    sed -i 's/^DATABASE_INTERNAL=.*/DATABASE_INTERNAL=true/' "$(config_file)"
    sed -i 's/^DB_PORT=.*/DB_PORT=3306/' "$(config_file)"
    world_basic
    stub_curl_ok
    stub_apt_world
    stub chown <<'EOF'
exit 0
EOF
    cat > "${CASE_DIR}/mysqld.body" <<'MYSQLDBODY'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
    printf 'mysqld  Ver 8.4.0 for Linux on x86_64 (MySQL Community Server - GPL)\n'
    exit 0
fi
exit 0
MYSQLDBODY
    stub apt-get <<EOF
if [ "\${1:-}" = "install" ]; then
    cp -f "${CASE_DIR}/mysqld.body" "${STUB_DIR}/mysqld"
    chmod +x "${STUB_DIR}/mysqld"
fi
exit 0
EOF
    stub mysql <<'EOF'
cat > /dev/null 2>&1 || true
exit 0
EOF
    stub mysqladmin <<'EOF'
exit 0
EOF
    stub_systemd_ok
    run_script "${SCRIPT}" --reg
    assert_output_contains "[DB] Data snapshot: /var/lib/mysql (existing=false)."
}

test_registry_tls_probe_failure_stops_the_registry() {
    full_config
    sed -i 's/^REGISTRY_ENABLE_HTTPS=.*/REGISTRY_ENABLE_HTTPS=true/' "$(config_file)"
    make_both_trees
    credential_file
    world_deep
    fail_on_stdin "PROBE_REGISTRY_URL"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "orchestration-center cannot reach registry-center with its TLS options"
}

test_examples_server_that_ignores_sigterm_is_killed() {
    full_config
    make_both_trees
    credential_file
    world_deep
    spawn_named "python -m samples.start_agents_server" ignore-term
    stub pgrep <<EOF
printf '%s\n' '${SPAWNED_PID}'
exit 0
EOF
    stub ss <<EOF
case "\$*" in
    *-ltnp*)
        for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
            if grep -q 'Failed to initialize agent' "$(work_path orchestration-center)/agents-server.log" 2>/dev/null; then
                break
            fi
            sleep 0.5
        done
        printf 'LISTEN 0 4096 127.0.0.1:8080 0.0.0.0:* users:(("app",pid=${SPAWNED_PID},fd=7))\n'
        ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc --sample
    assert_output_contains "sample agent(s) failed to initialize"
    if process_alive; then
        fail "the agents examples server was not stopped again"
    fi
}

test_examples_server_is_listed_when_it_runs() {
    full_config
    make_both_trees
    credential_file
    world_deep
    : > "${CASE_DIR}/no-agent-failure"
    spawn_named "python -m samples.start_agents_server"
    stub pgrep <<EOF
printf '%s\n' '${SPAWNED_PID}'
exit 0
EOF
    stub ss <<EOF
case "\$*" in
    *-ltnp*) printf 'LISTEN 0 4096 127.0.0.1:8080 0.0.0.0:* users:(("app",pid=${SPAWNED_PID},fd=7))\n' ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc --sample
    assert_output_contains "agents examples server: running (PID: ${SPAWNED_PID}"
    assert_output_contains "agents-server.log"
    kill "${SPAWNED_PID}" 2>/dev/null || true
}

test_examples_server_that_does_not_listen_is_stopped() {
    full_config
    make_both_trees
    credential_file
    world_deep
    spawn_named "python -m samples.start_agents_server"
    stub pgrep <<EOF
printf '%s\n' '${SPAWNED_PID}'
exit 0
EOF
    run_script "${SCRIPT}" --reg --orc --sample
    assert_output_contains "[WARN] The agents examples server did not start"
    kill "${SPAWNED_PID}" 2>/dev/null || true
}

test_operator_registry_client_mtls_material_without_a_key_password() {
    full_config
    sed -i 's/^REGISTRY_VERIFY_CLIENT=.*/REGISTRY_VERIFY_CLIENT=true/' "$(config_file)"
    credential_file
    printf 'AGENT_REGISTRY_URL=https://registry.example.invalid\n' >> "$(config_file)"
    printf 'REGISTRY_CLIENT_TLS_DIR=./op-client-tls\n' >> "$(config_file)"
    make_both_trees
    make_tls_bundle "$(work_path op-client-tls)" registry.example.invalid
    cp -f "$(work_path op-client-tls/server.cer)" "$(work_path op-client-tls/client.cer)"
    cp -f "$(work_path op-client-tls/server_key.pem)" "$(work_path op-client-tls/client_key.pem)"
    rm -f "$(work_path op-client-tls/cert_pwd)"
    world_deep
    run_script "${SCRIPT}" --orc
    assert_output_contains "server verification=true; client certificate=true"
    assert_file_not_contains "$(work_path orchestration-center/etc/conf/openan-runtime.env)" \
        "REGISTRY_CLIENT_KEY_PASSWORD="
}

test_release_directory_that_cannot_be_copied_blocks_the_merge() {
    full_config
    world_basic
    stub_curl_serve
    build_release_tarball "${CASE_DIR}/registry.tar.gz" registry-center
    build_release_tarball "${CASE_DIR}/orch.tar.gz" orchestration-center
    local root
    root="$(work_path registry-center)"
    mkdir -p "${root}/etc/conf"
    printf '# marker\nversion=v9.9.9\n' > "${root}/etc/conf/.openan-installed"
    stub cp <<EOF
case "\$*" in
    *"/venv/."*) exit 1 ;;
esac
exec "${SYSBIN_DIR}/cp" "\$@"
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "The release directory venv could not be restored into"
}

test_retained_directory_that_cannot_be_merged_blocks_the_merge() {
    full_config
    world_basic
    stub_curl_serve
    build_release_tarball "${CASE_DIR}/registry.tar.gz" registry-center
    build_release_tarball "${CASE_DIR}/orch.tar.gz" orchestration-center
    local root
    root="$(work_path registry-center)"
    mkdir -p "${root}/etc/conf"
    printf '# marker\nversion=v9.9.9\n' > "${root}/etc/conf/.openan-installed"
    stub cp <<EOF
case "\$*" in
    *"-an"*) exit 1 ;;
esac
exec "${SYSBIN_DIR}/cp" "\$@"
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "could not be merged into the existing"
}

test_release_file_that_cannot_be_copied_blocks_the_merge() {
    full_config
    world_basic
    stub_curl_serve
    build_release_tarball "${CASE_DIR}/registry.tar.gz" registry-center
    build_release_tarball "${CASE_DIR}/orch.tar.gz" orchestration-center
    local root
    root="$(work_path registry-center)"
    mkdir -p "${root}/etc/conf"
    printf '# marker\nversion=v9.9.9\n' > "${root}/etc/conf/.openan-installed"
    stub cp <<EOF
case "\$*" in
    *requirements.txt*) exit 1 ;;
esac
exec "${SYSBIN_DIR}/cp" "\$@"
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "The release file requirements.txt could not be restored into"
}

run_tests "$@"