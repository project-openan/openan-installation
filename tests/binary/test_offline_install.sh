#!/usr/bin/env bash
# =============================================================================
# binary/offline-install/install.sh — air-gapped installer.
#
# Every case runs the real script in a sandbox copy with a controlled PATH and
# an empty environment. The reference container has no ss/lsof/fuser, no
# Node.js, no nginx and only Python 3.10, so a case decides per command whether
# it is a stub, the real tool or absent. The Python that the installer calls
# through <service>/venv/bin/python is a single scripted interpreter (fakepy)
# that answers each embedded heredoc validator by its content; the offline
# bundle (dist/*.tar.gz + SHA256 sidecars) is built inside the sandbox.
# =============================================================================
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/harness.sh"

SCRIPT="offline-install/install.sh"
WORK="offline-install"

work_path() { sandbox_path "${WORK}/$1"; }

# -----------------------------------------------------------------------------
# process / system state cleanup
# -----------------------------------------------------------------------------

cleanup_procs() {
    local pid file
    for file in "${CASE_DIR}/spawned.pids" "${CASE_DIR}/db.pids"; do
        [ -f "${file}" ] || continue
        while IFS= read -r pid; do
            [ -n "${pid}" ] && kill "${pid}" 2>/dev/null
        done < "${file}"
    done
    if [ -f "${CASE_DIR}/made-systemd" ]; then
        rm -rf /run/systemd/system
    fi
    return 0
}

# -----------------------------------------------------------------------------
# stubs
# -----------------------------------------------------------------------------

# The container has no listener-discovery tool at all; every case needs one.
# `ss -ltnp` (the examples-server listener probe) reads ss-listen.txt, the
# fail-closed port checks (`ss -tlnp` / `ss -tln`) read ss-port.txt.
stub_ss() {
    stub ss <<EOF
case "\$*" in
    *-ltnp*)
        if [ -s "${CASE_DIR}/ss-listen.txt" ]; then cat "${CASE_DIR}/ss-listen.txt"; fi ;;
    *-tlnp*)
        if [ -s "${CASE_DIR}/ss-pids.txt" ]; then cat "${CASE_DIR}/ss-pids.txt"; fi ;;
    *)
        if [ -s "${CASE_DIR}/ss-port.txt" ]; then cat "${CASE_DIR}/ss-port.txt"; fi ;;
esac
exit 0
EOF
}

# spawn_named <cmdline> — start a detached process whose /proc cmdline is
# exactly <cmdline>; it belongs to the test shell, never to the traced run.
spawn_named() {
    local cmdline="$1" i
    rm -f "${CASE_DIR}/spawn.pid"
    (
        bash -c 'exec -a "$1" sleep 600' _ "${cmdline}" &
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
    printf '%s\n' "${SPAWNED_PID}" >> "${CASE_DIR}/spawned.pids"
}

# spawn_stubborn <cmdline> — like spawn_named, but the process ignores SIGTERM.
spawn_stubborn() {
    local cmdline="$1"
    bash -c 'trap "" TERM; exec -a "$1" sleep 600' _ "${cmdline}" &
    SPAWNED_PID=$!
    printf '%s\n' "${SPAWNED_PID}" >> "${CASE_DIR}/spawned.pids"
}

# spawn_dummy_agents — a process that stands for the examples server: the
# installer only asks pgrep for its PID and ss for its listening socket.
spawn_dummy_agents() {
    sleep 600 &
    local pid=$!
    printf '%s\n' "${pid}" > "${CASE_DIR}/agents.pid"
    printf 'LISTEN 0 4096 127.0.0.1:8080 0.0.0.0:* users:(("python",pid=%s,fd=7))\n' \
        "${pid}" > "${CASE_DIR}/ss-listen.txt"
    printf '%s\n' "${pid}" >> "${CASE_DIR}/spawned.pids"
}

stub_uname_x86_64() {
    stub uname <<'EOF'
echo x86_64
EOF
}

base_stubs() {
    stub_ss
    stub_uname_x86_64
}

stub_nonroot() {
    local real_id
    real_id="$(command -v id)"
    stub id <<EOF
case "\${1:-}" in
    -u|-G) echo 1000 ;;
    -un) echo tester ;;
    -g) echo 1000 ;;
    -gn) echo tester ;;
    *) exec "${real_id}" "\$@" ;;
esac
EOF
}

# openssl that answers s_client with the installed public certificate, so the
# HTTPS entry check of verify_nginx_entry can succeed without a real listener.
stub_openssl_with_s_client() {
    local real_openssl
    real_openssl="$(command -v openssl)"
    stub openssl <<EOF
if [ "\${1:-}" = "s_client" ]; then
    if [ -e "${CASE_DIR}/fail-entry-tls" ]; then exit 0; fi
    cat /etc/nginx/ssl/cert.pem 2>/dev/null
    exit 0
fi
if [ "\${1:-}" = "req" ] && [ -e "${CASE_DIR}/fail-public-req" ]; then
    exit 1
fi
exec "${real_openssl}" "\$@"
EOF
}

# mv that refuses to move the Debian/Ubuntu default nginx site away.
stub_mv_refuses_the_nginx_default_site() {
    local real_mv
    real_mv="$(command -v mv)"
    stub mv <<EOF
case "\$*" in
    *"/etc/nginx/sites-enabled/default"*) exit 1 ;;
esac
exec "${real_mv}" "\$@"
EOF
}

stub_node_npm_nginx() {
    stub node <<'EOF'
echo v20.19.0
EOF
    stub npm <<EOF
case "\${1:-}" in
    --version) echo 10.5.0; exit 0 ;;
    install)
        if [ -e "${CASE_DIR}/fail-npm-install" ]; then exit 1; fi
        exit 0 ;;
    run)
        if [ -e "${CASE_DIR}/fail-npm-build" ]; then exit 1; fi
        mkdir -p dist
        if [ ! -e "${CASE_DIR}/fail-npm-index" ]; then
            printf '<html>openan</html>\n' > dist/index.html
        fi
        exit 0 ;;
esac
exit 0
EOF
    stub nginx <<EOF
case "\${1:-}" in
    -v) echo "nginx version: nginx/1.24.0" >&2; exit 0 ;;
    -t)
        if [ -e "${CASE_DIR}/fail-nginx-t" ]; then
            echo "nginx: [emerg] invalid configuration" >&2
            exit 1
        fi
        exit 0 ;;
    -s) exit 0 ;;
esac
exit 0
EOF
}

# A no-op sleep: the installer's bounded retry loops become instantaneous, which
# is what makes the "did not become ready" paths cheap enough to test.
stub_fast_sleep() {
    stub sleep <<'EOF'
exit 0
EOF
}

# pgrep decides the examples-server and nginx master PIDs of the summary. The
# examples lookup waits for the fake server to publish its PID so the installer
# never observes the "not started yet" state by accident.
stub_pgrep() {
    stub pgrep <<EOF
case "\$*" in
    *"nginx: master"*)
        if [ -s "${CASE_DIR}/nginx.pid" ]; then cat "${CASE_DIR}/nginx.pid"; fi
        exit 0 ;;
    *"-x nginx"*) exit 1 ;;
    *"start_agents_server"*)
        i=0
        while [ ! -e "${CASE_DIR}/agents-started" ] && [ "\${i}" -lt 50 ]; do
            sleep 0.1
            i=\$((i + 1))
        done
        if [ -s "${CASE_DIR}/agents.pid" ]; then cat "${CASE_DIR}/agents.pid"; fi
        exit 0 ;;
    *) exit 1 ;;
esac
EOF
}

# The single scripted interpreter behind <service>/venv/bin/python.
write_fakepy() {
    local path="$1"
    {
        printf '#!/usr/bin/env bash\n'
        printf 'CASE_DIR=%s\n' "${CASE_DIR}"
        printf 'SS_FILE=%s\n' "${CASE_DIR}/ss-listen.txt"
        cat <<'FAKEPY'
printf '%s %s\n' "fakepy" "$*" >> "${CASE_DIR}/fakepy.log" 2>/dev/null || true

if [ "${1:-}" = "-c" ]; then
    exit 0
fi

if [ "${1:-}" = "-m" ]; then
    mod="${2:-}"
    case "${mod}" in
        agent_registry.init) exit 0 ;;
        agent_registry.healthcheck)
            if [ -e "${CASE_DIR}/fail-healthcheck" ]; then exit 1; fi
            exit 0 ;;
        orchestrate.server.healthcheck)
            if [ -e "${CASE_DIR}/fail-orch-healthcheck" ]; then exit 1; fi
            exit 0 ;;
        agent_registry.start|orchestrate.start)
            exit 0 ;;
        samples.start_agents_server)
            if [ -e "${CASE_DIR}/agents-exit" ]; then exit 0; fi
            if [ -e "${CASE_DIR}/fail-agent-init" ]; then
                echo "Failed to initialize agent demo-agent"
            fi
            : > "${CASE_DIR}/agents-started"
            exit 0 ;;
        *) exit 0 ;;
    esac
fi

if [ "${1:-}" = "-" ]; then
    script="$(cat)"
    if [ -n "${CRED_ACTION:-}" ]; then
        if [ "${CRED_ACTION}" = "generate" ]; then
            {
                printf '# Generated by the OpenAN binary installer.\n'
                printf 'credential.orchestration.identity=orchestration-service\n'
                printf 'credential.orchestration.token_hash=0123456789abcdef\n'
                printf 'credential.orchestration.role=vendor_agent\n'
                printf 'credential.orchestration.enabled=true\n'
            } > "${CRED_FILE}"
            chmod 600 "${CRED_FILE}"
            echo "  [OK] Static Bearer credential file generated at ${CRED_FILE} (0600, digest only)."
            exit 0
        fi
        if [ -e "${CASE_DIR}/fail-credential-check" ]; then
            echo "REGISTRY_ACCESS_TOKEN has no enabled matching identity in credential file" >&2
            exit 1
        fi
        echo "  [OK] REGISTRY_ACCESS_TOKEN matches an enabled identity in the credential file."
        exit 0
    fi
    case "${script}" in
        *load_model_configs*)
            if [ -e "${CASE_DIR}/fail-models" ]; then
                echo "  [ERROR] models.yaml: invalid or unreadable YAML (ScannerError)" >&2
                exit 1
            fi
            echo "  [OK] models.yaml accepted by the service model loader."
            exit 0 ;;
        *PUBLIC_JWKS_URL*)
            if [ -e "${CASE_DIR}/fail-public-jwks" ]; then
                echo "wrong key"
                exit 1
            fi
            if [ -e "${CASE_DIR}/fail-public-jwks-unreachable" ]; then
                echo "URLError: <urlopen error [Errno 111] Connection refused>"
                exit 1
            fi
            exit 0 ;;
        *PUBLIC_ENTRY_URL*)
            if [ -e "${CASE_DIR}/fail-entry" ]; then exit 1; fi
            echo 200
            exit 0 ;;
        *REGISTRY_EXPECTED_KID*)
            if [ -e "${CASE_DIR}/fail-jwks" ]; then
                echo "the published JWKS does not contain the active RSA signing key" >&2
                exit 1
            fi
            echo "  [OK] registry-center publishes its signing key at /rest/v1/registry-center/keys (kid deadbeef)."
            exit 0 ;;
        *AgentCardSigner*)
            if [ -e "${CASE_DIR}/fail-signer" ]; then
                echo "signing material missing: jwk_cert_path" >&2
                exit 1
            fi
            echo "  [OK] The signer signed a sample AgentCard and its RS256 JWS verified with sign.cer."
            echo "  [OK] kid=deadbeef"
            echo "  [OK] jku=(omitted: consumers must pre-provision the trusted key)"
            if [ ! -e "${CASE_DIR}/fail-signer-kid" ]; then
                echo "SIGNER_KID=deadbeef"
            fi
            exit 0 ;;
        *ThirdPartyAuthnHandler*)
            if [ -e "${CASE_DIR}/fail-authn" ]; then
                echo "owner.identity.mode is not 'token' in the effective configuration" >&2
                exit 1
            fi
            echo "  [OK] Token identity provider 'static_bearer' accepted the effective configuration."
            exit 0 ;;
        *issue_client_cert*)
            tls_dir="${TLS_DIR:-}"
            cname="${TLS_CLIENT_NAME:-client}"
            if [ -e "${CASE_DIR}/fail-client-cert" ]; then
                echo "issuing the client certificate failed" >&2
                exit 1
            fi
            openssl req -nodes -newkey rsa:2048 -keyout "${tls_dir}/${cname}-client.key" \
                -out "${tls_dir}/.client.csr" -subj "/CN=${cname}" >/dev/null 2>&1
            openssl x509 -req -in "${tls_dir}/.client.csr" -CA "${tls_dir}/server_RSA.cer" \
                -CAkey "${tls_dir}/server_key_RSA.pem" -CAcreateserial -days 365 \
                -out "${tls_dir}/${cname}-client.cer" >/dev/null 2>&1
            rm -f "${tls_dir}/.client.csr"
            echo "  [OK] Client certificate ${cname}-client.cer issued from the existing serverAuth CA (unencrypted key, 0600)."
            exit 0 ;;
        *CertificateGenerator*)
            if [ -n "${TLS_DIR:-}" ]; then
                if [ -e "${CASE_DIR}/fail-tls-generate" ]; then
                    echo "serverAuth certificate generation failed" >&2
                    exit 1
                fi
                san=""
                for n in ${TLS_DNS_NAMES:-}; do san="${san}DNS:${n},"; done
                for a in ${TLS_IPS:-}; do san="${san}IP:${a},"; done
                san="${san%,}"
                openssl req -x509 -nodes -days 365 -newkey rsa:3072 \
                    -keyout "${TLS_DIR}/server_key_RSA.pem" -out "${TLS_DIR}/server_RSA.cer" \
                    -subj "/CN=openan" \
                    -addext "basicConstraints=critical,CA:TRUE" \
                    -addext "subjectAltName=${san}" >/dev/null 2>&1
                cp "${TLS_DIR}/server_RSA.cer" "${TLS_DIR}/server.cer"
                cp "${TLS_DIR}/server_RSA.cer" "${TLS_DIR}/trust.cer"
                cp "${TLS_DIR}/server_key_RSA.pem" "${TLS_DIR}/server_key.pem"
                printf '%s' "${TLS_KEY_PASSWORD:-}" > "${TLS_DIR}/cert_pwd"
                chmod 600 "${TLS_DIR}"/* 2>/dev/null || true
                echo "  [OK] Self-signed serverAuth bundle generated in ${TLS_DIR} (server.cer, trust.cer, server_key.pem, cert_pwd; 0600)."
                exit 0
            fi
            echo "  [OK] certificate bundle generated (0600)."
            exit 0 ;;
        *atomic_write_private*)
            exit 0 ;;
        *CertValidator*)
            if [ -e "${CASE_DIR}/fail-orch-tls" ]; then
                echo "certificate does not match its private key" >&2
                exit 1
            fi
            echo "  [OK] orchestration-center accepted etc/ssl (certificate, encrypted key, password, trust chain)."
            exit 0 ;;
        *agent_registry_url*)
            exit 0 ;;
        *PROBE_REGISTRY_URL*)
            if [ -e "${CASE_DIR}/fail-registry-probe" ]; then
                echo "Error: orchestration-center's TLS options were not accepted by registry-center" >&2
                exit 1
            fi
            if [ -e "${CASE_DIR}/fail-registry-health" ] && [ "${PROBE_TIMEOUT:-}" = "5" ]; then
                echo "Error: registry-center did not answer" >&2
                exit 1
            fi
            exit 0 ;;
        *socket.getaddrinfo*)
            if [ -e "${CASE_DIR}/fail-healthcheck-host" ]; then
                echo "  [ERROR] does not resolve on this host" >&2
                exit 1
            fi
            exit 0 ;;
        *MISSING_SCHEMA*)
            if [ "${2:-}" = "orchestration" ]; then
                if [ -e "${CASE_DIR}/fail-schema-orch" ]; then
                    echo "MISSING_SCHEMA table psop"
                    exit 1
                fi
            fi
            if [ -e "${CASE_DIR}/fail-schema" ]; then
                echo "MISSING_SCHEMA table agent_card"
                exit 1
            fi
            echo SCHEMA_OK
            exit 0 ;;
        *"Application database connection is ready"*)
            if [ -e "${CASE_DIR}/fail-db-connect" ]; then
                echo "Error: timed out connecting to its database" >&2
                exit 1
            fi
            echo "  Application database connection is ready for probe."
            echo "  Connectivity is ready; independent schema acceptance follows service startup."
            exit 0 ;;
        *profile_path*)
            exit 0 ;;
        *)
            exit 0 ;;
    esac
fi
exit 0
FAKEPY
    } > "${path}"
    chmod +x "${path}"
}

# python3.13 that reports 3.12 and creates a venv made of fakepy + a pip stub.
stub_python() {
    local fakepy="${CASE_DIR}/fakepy"
    write_fakepy "${fakepy}"
    stub python3.13 <<EOF
if [ "\${1:-}" = "-c" ]; then
    echo 3.12
    exit 0
fi
if [ "\${1:-}" = "-m" ] && [ "\${2:-}" = "venv" ]; then
    dir="\$3"
    mkdir -p "\$dir/bin"
    cp "${fakepy}" "\$dir/bin/python"
    chmod +x "\$dir/bin/python"
    {
        printf '#!/usr/bin/env bash\n'
        printf 'if [ -e "%s/fail-pip" ]; then echo "pip: simulated failure" >&2; exit 1; fi\n' "${CASE_DIR}"
        printf 'exit 0\n'
    } > "\$dir/bin/pip"
    chmod +x "\$dir/bin/pip"
    exit 0
fi
exit 0
EOF
}

# -----------------------------------------------------------------------------
# fixtures: offline media
# -----------------------------------------------------------------------------

# make_media <component> [version] — a minimal pack.sh artifact in dist/ with
# its SHA256 sidecar. An empty version produces a name without a version part.
make_media() {
    local name="$1" version="${2-1.0.2}"
    local top stage tarball
    if [ -n "${version}" ]; then top="${name}-${version}-linux"; else top="${name}--linux"; fi
    stage="${CASE_DIR}/stage-${name}"
    rm -rf "${stage}"
    mkdir -p "${stage}/${top}/etc/conf" "${stage}/${top}/etc/config" \
        "${stage}/${top}/vendor/wheels" "${stage}/${top}/log" \
        "${stage}/${top}/data" "${stage}/${top}/run"
    printf 'flask\n' > "${stage}/${top}/requirements.txt"
    : > "${stage}/${top}/vendor/wheels/pkg-1.0-cp312-cp312-linux_x86_64.whl"
    printf 'ip=127.0.0.1\nport=5000\n' > "${stage}/${top}/etc/conf/server.conf"
    printf 'other=1\n' > "${stage}/${top}/etc/conf/server.properties"
    printf 'persistence.mode=postgresql\n' > "${stage}/${top}/etc/conf/persistence.conf"
    printf 'openssl_conf = default_conf\n' > "${stage}/${top}/etc/conf/custom_openssl.cnf"
    printf 'models:\n  chat:\n    provider: openai_compatible\n' \
        > "${stage}/${top}/etc/config/models.yaml.example"
    if [ "${name}" = "orchestration-center" ]; then
        mkdir -p "${stage}/${top}/workflow-designer" \
            "${stage}/${top}/vendor/npm-cache" "${stage}/${top}/samples"
        printf '{}\n' > "${stage}/${top}/workflow-designer/package.json"
        printf 'ip=127.0.0.1\nport=5001\nagent_registry_url=http://127.0.0.1:5000\n' \
            > "${stage}/${top}/etc/conf/server.conf"
    fi
    mkdir -p "$(work_path dist)"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" "${top}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    printf '%s\n' "${tarball}"
}

# make_portal_media — an openan-portal release payload (index.html, assets/,
# plugins/) in one top-level directory.
make_portal_media() {
    local stage tarball top="openan-portal-dist-1.0.0-linux"
    stage="${CASE_DIR}/stage-portal"
    rm -rf "${stage}"
    mkdir -p "${stage}/${top}/assets" "${stage}/${top}/plugins"
    printf '<html>portal</html>\n' > "${stage}/${top}/index.html"
    printf 'x\n' > "${stage}/${top}/assets/app-12345678.js"
    printf 'y\n' > "${stage}/${top}/plugins/registry-center.js"
    mkdir -p "$(work_path dist)"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" "${top}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    printf '%s\n' "${tarball}"
}

# make_db_media <component> — a transport archive for the offline database.
make_db_media() {
    local name="$1" stage tarball top="${1}-1.0.0-linux"
    stage="${CASE_DIR}/stage-${name}"
    rm -rf "${stage}"
    mkdir -p "${stage}/${top}/placeholder"
    mkdir -p "$(work_path dist)"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" "${top}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    printf '%s\n' "${tarball}"
}

# make_postgresql_runtime — an already unpacked PostgreSQL runtime in
# .openan/db/postgresql, which extract_db_media reuses as it is.
make_postgresql_runtime() {
    local dir="${1:-$(work_path .openan/db/postgresql)}"
    mkdir -p "${dir}/bin" "${dir}/lib"
    printf '2.35\n' > "${dir}/.openan-glibc-baseline"
    cat > "${dir}/bin/postgres" <<'EOF'
#!/usr/bin/env bash
echo "postgres (PostgreSQL) 15.4"
exit 0
EOF
    cat > "${dir}/bin/initdb" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    cat > "${dir}/bin/psql" <<'EOF'
#!/usr/bin/env bash
cat > /dev/null
exit 0
EOF
    cat > "${dir}/bin/pg_ctl" <<'EOF'
#!/usr/bin/env bash
data=""
prev=""
for arg in "$@"; do
    if [ "${prev}" = "-D" ]; then data="${arg}"; fi
    prev="${arg}"
done
case " $* " in
    *" start"*)
        mkdir -p "${data}"
        printf '%s\n' "$$" > "${data}/postmaster.pid"
        ;;
esac
exit 0
EOF
    chmod +x "${dir}/bin/postgres" "${dir}/bin/initdb" "${dir}/bin/psql" "${dir}/bin/pg_ctl"
}

make_mysql_runtime() {
    local dir="${1:-$(work_path .openan/db/mysql)}"
    mkdir -p "${dir}/bin" "${dir}/lib"
    cat > "${dir}/bin/mysqld" <<EOF
#!/usr/bin/env bash
case " \$* " in
    *--version*)
        echo "mysqld  Ver 8.4.0 for Linux on x86_64 (MySQL Community Server - GPL)"
        exit 0 ;;
    *--daemonize*)
        here="\$(cd "\$(dirname "\$0")" && pwd)"
        run_dir="\${here}/../../../run"
        mkdir -p "\${run_dir}"
        cp "${CASE_DIR}/db.pid" "\${run_dir}/mysql.pid"
        sleep 1
        exit 0 ;;
esac
exit 0
EOF
    cat > "${dir}/bin/mysqladmin" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    cat > "${dir}/bin/mysql" <<'EOF'
#!/usr/bin/env bash
cat > /dev/null
exit 0
EOF
    chmod +x "${dir}/bin/mysqld" "${dir}/bin/mysqladmin" "${dir}/bin/mysql"
}

# spawn_mysqld — the process the fake mysqld records as its daemon PID. It is
# started by the test, never by the traced run, so kcov is not kept alive.
spawn_mysqld() {
    bash -c 'exec -a mysqld sleep 600' &
    local pid=$!
    printf '%s\n' "${pid}" > "${CASE_DIR}/db.pid"
    printf '%s\n' "${pid}" >> "${CASE_DIR}/db.pids"
}

stub_ldd() {
    stub ldd <<'EOF'
case "${1:-}" in
    --version) echo "ldd (Ubuntu GLIBC 2.35-0ubuntu3) 2.35"; exit 0 ;;
esac
echo "not a dynamic executable"
exit 1
EOF
}

# make_tls_bundle <dir> <dns-name> [extra-ip] — a 3072-bit RSA bundle with the
# SANs the installer requires for an operator TLS directory.
make_tls_bundle() {
    local dir="$1" dns="$2" ip="${3:-}"
    local san="DNS:${dns},DNS:localhost,IP:127.0.0.1"
    [ -n "${ip}" ] && san="${san},IP:${ip}"
    mkdir -p "${dir}"
    openssl req -x509 -nodes -days 365 -newkey rsa:3072 \
        -keyout "${dir}/server_key.pem" -out "${dir}/server.cer" \
        -subj "/CN=${dns}" -addext "subjectAltName=${san}" >/dev/null 2>&1
    cp "${dir}/server.cer" "${dir}/trust.cer"
    printf 'BundlePass123\n' > "${dir}/cert_pwd"
    chmod 600 "${dir}/server_key.pem" "${dir}/cert_pwd"
}

# make_client_certificate <bundle-dir> <name> — a client certificate issued by
# the bundle's own key, which openssl verify against trust.cer accepts.
make_client_certificate() {
    local dir="$1" name="$2"
    openssl req -nodes -newkey rsa:2048 -keyout "${dir}/${name}.key" \
        -out "${dir}/${name}.csr" -subj "/CN=${name}" >/dev/null 2>&1
    openssl x509 -req -in "${dir}/${name}.csr" -CA "${dir}/server.cer" \
        -CAkey "${dir}/server_key.pem" -CAcreateserial -days 365 \
        -out "${dir}/${name}.cer" >/dev/null 2>&1
    rm -f "${dir}/${name}.csr" "${dir}/server.srl"
}

# -----------------------------------------------------------------------------
# fixtures: configuration
# -----------------------------------------------------------------------------

write_config() {
    local file
    file="$(work_path config.env)"
    cat > "${file}"
    chmod 600 "${file}"
}

# external_sql_config — everything the installer needs when it must not create
# a database and must not mint a secret it cannot store.
external_sql_config() {
    write_config <<'EOF'
PROJECT_NAME=openan
PUBLIC_BIND=0.0.0.0
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
FRONTEND_TYPE=workflow-designer
DATABASE_TYPE=postgresql
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
DB_PORT=5432
REGISTRY_DB_PASSWORD=RegDbPass123
ORCH_DB_PASSWORD=OrcDbPass123
INTEGRATION_TOKEN_HMAC_KEY=IntegrationHmac123
INTEGRATION_FINGERPRINT_KEY=IntegrationFp123
OC_ADMIN_INITIAL_PASSWORD=OcAdminPass123
REGISTRY_ACCESS_TOKEN=RegistryToken123
EOF
}

# cheap — everything a validation-only case needs to reach the literal
# configuration parser: a listener-discovery tool and one verified artifact.
cheap() {
    base_stubs
    make_media registry-center 1.0.2 > /dev/null
}

# orc_cheap — the orchestration-only counterpart. An --orc run without a local
# registry-center needs the external registry's HMAC key and credential file.
orc_cheap() {
    base_stubs
    make_media orchestration-center 1.0.2 > /dev/null
    write_config <<'EOF'
INTEGRATION_TOKEN_HMAC_KEY=ExternalHmac123
REGISTRY_CREDENTIAL_FILE=external_credentials.conf
EOF
    printf 'credential.orchestration.token_hash=0123456789abcdef\n' \
        > "$(work_path external_credentials.conf)"
}

# deep_world — the fully stubbed host of a complete installation run.
deep_world() {
    base_stubs
    stub_python
    stub_node_npm_nginx
    stub_pgrep
    make_media registry-center 1.0.2 > /dev/null
    make_media orchestration-center 1.0.2 > /dev/null
    mkdir -p /etc/nginx/conf.d /etc/nginx/sites-available /etc/nginx/sites-enabled
}

# fast_world — deep_world plus a no-op sleep, for the bounded retry loops.
fast_world() {
    deep_world
    stub_fast_sleep
}

# orc_world — the --orc-only counterpart of deep_world.
orc_world() {
    base_stubs
    stub_python
    stub_node_npm_nginx
    stub_pgrep
    make_media orchestration-center 1.0.2 > /dev/null
    mkdir -p /etc/nginx/conf.d /etc/nginx/sites-available /etc/nginx/sites-enabled
}

# orc_external_config — an --orc-only run against an external registry-center.
orc_external_config() {
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
ORCH_DB_PASSWORD=OrcDbPass123
OC_ADMIN_INITIAL_PASSWORD=OcAdminPass123
REGISTRY_ACCESS_TOKEN=RegistryToken123
INTEGRATION_TOKEN_HMAC_KEY=ExternalHmac123
REGISTRY_CREDENTIAL_FILE=external_credentials.conf
AGENT_REGISTRY_URL=http://127.0.0.1:5000
EOF
    printf 'credential.orchestration.token_hash=0123456789abcdef\n' \
        > "$(work_path external_credentials.conf)"
}

# pre_extract <component> — unpack the artifact now, so the installer finds an
# existing tree and keeps it instead of extracting.
pre_extract() {
    local name="$1"
    tar -xzf "$(work_path "dist/${name}-1.0.2-linux.tar.gz")" -C "$(work_path .)"
}

tty_input() {
    printf '%s' "$1" > "${CASE_DIR}/tty-input"
    RUN_TTY=1
    RUN_STDIN="${CASE_DIR}/tty-input"
}

# =============================================================================
# argument handling
# =============================================================================

test_help_exits_zero() {
    base_stubs
    run_script "${SCRIPT}" --help
    assert_exit 0
    assert_output_contains "Usage: install.sh [OPTIONS]"
    assert_output_contains "--reg-version <tag>"
}

test_short_help_flag() {
    base_stubs
    run_script "${SCRIPT}" -h
    assert_exit 0
    assert_output_contains "Show this help message and exit"
}

test_unknown_option_is_rejected() {
    base_stubs
    run_script "${SCRIPT}" --bogus
    assert_exit 1
    assert_output_contains "Error: Unknown option: --bogus"
    assert_output_contains "Usage: install.sh [OPTIONS]"
}

test_all_flag_has_been_removed() {
    base_stubs
    run_script "${SCRIPT}" --all
    assert_exit 1
    assert_output_contains "--all has been removed"
}

test_config_without_a_path_is_rejected() {
    base_stubs
    run_script "${SCRIPT}" --config
    assert_exit 1
    assert_output_contains "--config requires a path"
}

test_reg_version_without_a_tag_is_rejected() {
    base_stubs
    run_script "${SCRIPT}" --reg-version
    assert_exit 1
    assert_output_contains "--reg-version requires a source tag"
}

test_orc_version_without_a_tag_is_rejected() {
    base_stubs
    run_script "${SCRIPT}" --orc-version
    assert_exit 1
    assert_output_contains "--orc-version requires a source tag"
}

# =============================================================================
# Step 1: media discovery
# =============================================================================

test_reg_without_media_is_refused() {
    base_stubs
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Error: No registry-center tarball found."
}

test_orc_without_media_is_refused() {
    base_stubs
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "Error: No orchestration-center tarball found."
}

test_auto_detect_without_media_is_refused() {
    base_stubs
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "Error: No offline packages found."
    assert_output_contains "(no --reg/--orc specified)"
}

test_auto_detect_finds_the_registry_only() {
    base_stubs
    make_media registry-center 1.0.2 > /dev/null
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "orchestration-center tarball not found"
    assert_output_contains "registry-center:       true"
}

test_auto_detect_finds_the_orchestration_only() {
    base_stubs
    make_media orchestration-center 1.0.2 > /dev/null
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "registry-center tarball not found"
    assert_output_contains "orchestration-center:  true"
}

test_auto_detect_finds_both_packages() {
    base_stubs
    make_media registry-center 1.0.2 > /dev/null
    make_media orchestration-center 1.0.2 > /dev/null
    run_script "${SCRIPT}"
    assert_exit 1
    assert_output_contains "Auto-detect result:"
    assert_output_contains "Error: Python 3.12+ not found."
}

test_media_beside_the_script_is_found() {
    base_stubs
    local tarball
    tarball="$(make_media registry-center 1.0.2)"
    mv "${tarball}" "$(work_path registry-center-1.0.2-linux.tar.gz)"
    mv "${tarball}.sha256" "$(work_path registry-center-1.0.2-linux.tar.gz.sha256)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Found: $(work_path registry-center-1.0.2-linux.tar.gz)"
}

test_sample_without_orchestration_is_disabled() {
    cheap
    run_script "${SCRIPT}" --reg --sample
    assert_exit 1
    assert_output_contains "--sample has no effect without --orc"
}

test_reg_version_flag_has_nothing_to_compare() {
    base_stubs
    make_media orchestration-center 1.0.2 > /dev/null
    run_script "${SCRIPT}" --orc --reg-version v1.0.2
    assert_exit 1
    assert_output_contains "--reg-version has nothing to compare in this run"
}

test_orc_version_flag_has_nothing_to_compare() {
    cheap
    run_script "${SCRIPT}" --reg --orc-version v1.0.2
    assert_exit 1
    assert_output_contains "--orc-version has nothing to compare in this run"
}

test_missing_portal_dist_is_reported() {
    base_stubs
    make_media orchestration-center 1.0.2 > /dev/null
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "openan-portal dist not found"
}

test_portal_dist_is_found() {
    base_stubs
    make_media orchestration-center 1.0.2 > /dev/null
    make_portal_media > /dev/null
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "Found: $(work_path dist/openan-portal-dist-1.0.0-linux.tar.gz)"
}

test_without_a_listener_discovery_tool() {
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "a listener-discovery tool (ss, lsof, or fuser) is required"
}

# =============================================================================
# media checksums
# =============================================================================

test_media_without_a_checksum_is_refused() {
    cheap
    rm -f "$(work_path dist/registry-center-1.0.2-linux.tar.gz.sha256)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "required checksum is missing"
}

test_media_checksum_mismatch_is_refused() {
    cheap
    printf '%s\n' "0000000000000000000000000000000000000000000000000000000000000000" \
        > "$(work_path dist/registry-center-1.0.2-linux.tar.gz.sha256)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "media checksum mismatch"
}

test_media_checksum_sidecar_is_verified() {
    cheap
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "registry-center media SHA256 verified"
}

test_media_checksum_from_sums_beside_the_artifact() {
    cheap
    local tarball digest
    tarball="$(work_path dist/registry-center-1.0.2-linux.tar.gz)"
    digest="$(sha256sum "${tarball}" | awk '{print $1}')"
    rm -f "${tarball}.sha256"
    printf '%s  %s\n' "${digest}" "$(basename "${tarball}")" \
        > "$(work_path dist/SHA256SUMS)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "registry-center media SHA256 verified"
}

test_media_checksum_from_sums_in_the_script_directory() {
    cheap
    local tarball digest
    tarball="$(work_path dist/registry-center-1.0.2-linux.tar.gz)"
    digest="$(sha256sum "${tarball}" | awk '{print $1}')"
    rm -f "${tarball}.sha256"
    printf '%s  %s\n' "${digest}" "$(basename "${tarball}")" \
        > "$(work_path SHA256SUMS)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "registry-center media SHA256 verified"
}

test_media_checksum_from_sums_in_dist() {
    cheap
    local tarball digest
    tarball="$(work_path dist/registry-center-1.0.2-linux.tar.gz)"
    digest="$(sha256sum "${tarball}" | awk '{print $1}')"
    printf '%s  %s\n' "${digest}" "$(basename "${tarball}")" \
        > "$(work_path dist/SHA256SUMS)"
    printf 'not-a-digest\n' > "${tarball}.sha256"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "registry-center media SHA256 verified"
}

test_media_checksum_binary_mode_sums_entry() {
    cheap
    local tarball digest
    tarball="$(work_path dist/registry-center-1.0.2-linux.tar.gz)"
    digest="$(sha256sum "${tarball}" | awk '{print $1}')"
    rm -f "${tarball}.sha256"
    printf '%s *%s\n' "${digest}" "$(basename "${tarball}")" \
        > "$(work_path dist/SHA256SUMS)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "registry-center media SHA256 verified"
}

test_media_checksum_invalid_sidecar_without_sums_is_refused() {
    cheap
    printf 'garbage\n' > "$(work_path dist/registry-center-1.0.2-linux.tar.gz.sha256)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "required checksum is missing"
}

test_media_checksum_requires_sha256sum() {
    cheap
    sysbin_hide sha256sum
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "sha256sum is required to verify"
}

# =============================================================================
# media versions
# =============================================================================

test_reg_version_flag_matches() {
    cheap
    run_script "${SCRIPT}" --reg --reg-version v1.0.2
    assert_exit 1
    assert_output_contains "registry-center media version matches the requested v1.0.2"
}

test_reg_version_flag_without_v_matches() {
    cheap
    run_script "${SCRIPT}" --reg --reg-version 1.0.2
    assert_exit 1
    assert_output_contains "media version matches the requested 1.0.2"
}

test_reg_version_flag_mismatch_is_refused() {
    cheap
    run_script "${SCRIPT}" --reg --reg-version v9.9.9
    assert_exit 1
    assert_output_contains "media version mismatch"
    assert_output_contains "Offline installation never downloads another version"
}

test_reg_version_latest_is_refused() {
    cheap
    run_script "${SCRIPT}" --reg --reg-version latest
    assert_exit 1
    assert_output_contains "cannot be checked offline"
}

test_media_without_a_version_in_its_name_warns() {
    base_stubs
    make_media registry-center "" > /dev/null
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "carries no version in its name"
}

test_media_without_a_version_and_a_flag_is_refused() {
    base_stubs
    make_media registry-center "" > /dev/null
    run_script "${SCRIPT}" --reg --reg-version v1.0.2
    assert_exit 1
    assert_output_contains "media version mismatch"
}

test_media_version_from_config_is_asserted() {
    cheap
    write_config <<'EOF'
REGISTRY_VERSION=v1.0.2
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "registry-center media version matches the requested v1.0.2"
}

test_media_version_from_config_mismatch_is_refused() {
    cheap
    write_config <<'EOF'
REGISTRY_VERSION=v2.0.0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "media version mismatch"
}

test_media_version_with_minimal_suffix() {
    base_stubs
    make_media registry-center 1.0.2 > /dev/null
    mv "$(work_path dist/registry-center-1.0.2-linux.tar.gz)" \
        "$(work_path dist/registry-center-1.0.2-linux-minimal.tar.gz)"
    mv "$(work_path dist/registry-center-1.0.2-linux.tar.gz.sha256)" \
        "$(work_path dist/registry-center-1.0.2-linux-minimal.tar.gz.sha256)"
    run_script "${SCRIPT}" --reg --reg-version v1.0.2
    assert_exit 1
    assert_output_contains "media version matches the requested v1.0.2"
}

test_orc_version_flag_mismatch_is_refused() {
    base_stubs
    make_media orchestration-center 1.0.2 > /dev/null
    run_script "${SCRIPT}" --orc --orc-version v3.0.0
    assert_exit 1
    assert_output_contains "orchestration-center media version mismatch"
}

test_portal_version_from_config_is_asserted() {
    base_stubs
    make_media orchestration-center 1.0.2 > /dev/null
    make_portal_media > /dev/null
    write_config <<'EOF'
FRONTEND_TYPE=portal
PORTAL_VERSION=v1.0.0
EOF
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "openan-portal dist media version matches the requested v1.0.0"
}

# =============================================================================
# literal configuration parsing
# =============================================================================

test_defaults_are_used_without_a_config_file() {
    cheap
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "No config.env and no TTY: using defaults"
    assert_output_contains "Error: Python 3.12+ not found."
    assert_file_exists "$(work_path config.env)"
    assert_file_mode "$(work_path config.env)" 600
    assert_file_contains "$(work_path config.env)" "REGISTRY_DB_PASSWORD="
}

test_explicit_config_that_does_not_exist() {
    cheap
    run_script "${SCRIPT}" --reg --config "$(work_path missing.env)"
    assert_exit 1
    assert_output_contains "explicit config file does not exist"
}

test_unknown_deployment_key_is_refused() {
    cheap
    write_config <<'EOF'
SOMETHING_ELSE=1
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "unknown deployment key: SOMETHING_ELSE"
}

test_invalid_key_syntax_is_refused() {
    cheap
    write_config <<'EOF'
lowercase=1
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "invalid key in"
}

test_duplicate_key_is_refused() {
    cheap
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_PORT=9443
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "duplicate key PUBLIC_PORT"
}

test_inline_comment_is_refused() {
    cheap
    write_config <<'EOF'
PUBLIC_PORT=8443 # the public port
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "inline comments are unsupported"
}

test_unterminated_quote_is_refused() {
    cheap
    write_config <<'EOF'
PUBLIC_TLS_DIR="unterminated
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "unterminated quote or escape"
}

test_escaped_whitespace_in_an_unquoted_value_is_refused() {
    cheap
    write_config <<'EOF'
PROJECT_NAME=open\ an
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "whitespace and # in values must be quoted"
}

test_escaped_hash_in_a_double_quoted_value_is_kept() {
    cheap
    write_config <<'EOF'
PROJECT_NAME="open\#an"
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Error: invalid PROJECT_NAME."
}

test_quoted_values_are_accepted() {
    cheap
    write_config <<'EOF'
# a comment line

PROJECT_NAME='openan'
PUBLIC_BIND="0.0.0.0"
PUBLIC_PORT=8443
REGISTRY_MODELS_FILE=''
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Error: Python 3.12+ not found."
}

test_crlf_line_endings_are_accepted() {
    cheap
    printf 'PUBLIC_PORT=8443\r\nPROJECT_NAME=openan\r\n' > "$(work_path config.env)"
    chmod 600 "$(work_path config.env)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Error: Python 3.12+ not found."
}

test_group_readable_config_warns() {
    cheap
    write_config <<'EOF'
PUBLIC_PORT=8443
EOF
    chmod 644 "$(work_path config.env)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "is group/other accessible; chmod 600 is recommended"
}

# =============================================================================
# configuration validation
# =============================================================================

test_public_enable_https_must_be_boolean() {
    cheap
    write_config <<'EOF'
PUBLIC_ENABLE_HTTPS=maybe
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "PUBLIC_ENABLE_HTTPS must be true or false"
}

test_frontend_type_is_validated() {
    cheap
    write_config <<'EOF'
FRONTEND_TYPE=wordpress
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "FRONTEND_TYPE supports portal/workflow-designer"
}

test_public_bind_must_be_an_ipv4_literal() {
    cheap
    write_config <<'EOF'
PUBLIC_BIND=example.com
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "PUBLIC_BIND must be an IPv4 address"
}

test_public_bind_octet_out_of_range() {
    cheap
    write_config <<'EOF'
PUBLIC_BIND=999.1.1.1
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "PUBLIC_BIND must be an IPv4 address"
}

test_public_port_zero_is_refused() {
    cheap
    write_config <<'EOF'
PUBLIC_PORT=0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Invalid PUBLIC_PORT"
}

test_public_port_above_the_range_is_refused() {
    cheap
    write_config <<'EOF'
PUBLIC_PORT=70000
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Invalid PUBLIC_PORT"
}

test_public_port_must_be_numeric() {
    cheap
    write_config <<'EOF'
PUBLIC_PORT=https
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Invalid PUBLIC_PORT"
}

test_portal_frontend_is_unavailable_for_registry_only() {
    cheap
    write_config <<'EOF'
FRONTEND_TYPE=portal
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "FRONTEND_TYPE=portal is unavailable for registry-only installation"
}

test_database_type_is_validated() {
    cheap
    write_config <<'EOF'
DATABASE_TYPE=oracle
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "DATABASE_TYPE supports mysql/postgresql"
}

test_database_internal_must_be_boolean() {
    cheap
    write_config <<'EOF'
DATABASE_INTERNAL=maybe
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "DATABASE_INTERNAL must be true or false"
}

test_project_name_is_validated() {
    cheap
    write_config <<'EOF'
PROJECT_NAME=OpenAN
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Error: invalid PROJECT_NAME."
}

test_db_port_is_validated() {
    cheap
    write_config <<'EOF'
DB_PORT=0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Error: invalid DB_PORT."
}

test_external_sql_requires_db_host() {
    cheap
    write_config <<'EOF'
DATABASE_INTERNAL=false
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "external SQL requires DB_HOST"
}

test_invalid_sql_identifier_is_refused() {
    cheap
    write_config <<'EOF'
REGISTRY_DB_NAME=registry-center
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "invalid SQL identifier in REGISTRY_DB_NAME"
}

test_registry_and_orchestration_need_distinct_databases() {
    base_stubs
    make_media registry-center 1.0.2 > /dev/null
    make_media orchestration-center 1.0.2 > /dev/null
    write_config <<'EOF'
ORCH_DB_NAME=registry_center
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "registry and orchestration require distinct databases"
}

test_internal_sql_requires_distinct_users() {
    base_stubs
    make_media registry-center 1.0.2 > /dev/null
    make_media orchestration-center 1.0.2 > /dev/null
    write_config <<'EOF'
ORCH_DB_USERNAME=registry
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "internal SQL requires distinct application users"
}

test_registry_sign_enabled_must_be_boolean() {
    cheap
    write_config <<'EOF'
REGISTRY_SIGN_ENABLED=maybe
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "REGISTRY_SIGN_ENABLED must be true or false"
}

test_registry_auth_mode_is_validated() {
    cheap
    write_config <<'EOF'
REGISTRY_AUTH_MODE=basic
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "REGISTRY_AUTH_MODE must be a built-in Bearer authentication mode"
}

test_orch_client_verify_server_must_be_boolean() {
    cheap
    write_config <<'EOF'
ORCH_CLIENT_VERIFY_SERVER=maybe
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "ORCH_CLIENT_VERIFY_SERVER must be true or false"
}

test_public_base_url_with_credentials_is_refused() {
    cheap
    write_config <<'EOF'
REGISTRY_PUBLIC_BASE_URL=https://user:pw@example.com/registry
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "REGISTRY_PUBLIC_BASE_URL must be a public http:// or https:// base URL"
}

test_public_base_url_over_http_warns() {
    cheap
    write_config <<'EOF'
REGISTRY_PUBLIC_BASE_URL=http://example.com/registry
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "registry-center omits the jku header for an HTTP base"
}

test_public_base_url_without_a_path_informs() {
    cheap
    write_config <<'EOF'
REGISTRY_PUBLIC_BASE_URL=https://example.com
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "This installer publishes the JWKS through nginx under the /registry/ prefix"
}

test_tls_boolean_is_validated() {
    cheap
    write_config <<'EOF'
REGISTRY_ENABLE_HTTPS=maybe
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "REGISTRY_ENABLE_HTTPS must be true or false"
}

test_verify_client_requires_https() {
    cheap
    write_config <<'EOF'
REGISTRY_VERIFY_CLIENT=true
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "REGISTRY_VERIFY_CLIENT requires HTTPS"
}

test_healthcheck_host_must_be_loopback() {
    cheap
    write_config <<'EOF'
REGISTRY_HEALTHCHECK_HOST=10.0.0.5
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "REGISTRY_HEALTHCHECK_HOST must be 127.0.0.1"
}

test_healthcheck_host_must_be_a_dns_name() {
    cheap
    write_config <<'EOF'
REGISTRY_HEALTHCHECK_HOST=not_a_host!
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "must be 127.0.0.1 or a DNS name that resolves to 127.0.0.1"
}

test_public_http_warns() {
    cheap
    write_config <<'EOF'
PUBLIC_ENABLE_HTTPS=false
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "the public entry is plain HTTP"
}

test_sample_turns_on_the_orchestration_https() {
    base_stubs
    make_media orchestration-center 1.0.2 > /dev/null
    write_config <<'EOF'
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
ORCH_DB_PASSWORD=OrcDbPass123
OC_ADMIN_INITIAL_PASSWORD=OcAdminPass123
REGISTRY_ACCESS_TOKEN=RegistryToken123
EOF
    run_script "${SCRIPT}" --orc --sample
    assert_exit 1
    assert_output_contains "ORCH_ENABLE_HTTPS is turned on for the orchestration-center backend"
}

# =============================================================================
# private runtime env files
# =============================================================================

test_missing_private_env_file_is_refused() {
    cheap
    write_config <<'EOF'
REGISTRY_RUNTIME_ENV_FILE=missing.env
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "REGISTRY private env file not found"
}

test_private_env_cannot_override_a_managed_db_key() {
    cheap
    write_config <<'EOF'
REGISTRY_RUNTIME_ENV_FILE=private.env
EOF
    printf 'DB_HOST=10.0.0.9\n' > "$(work_path private.env)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "REGISTRY runtime env overrides managed key: DB_HOST"
}

test_private_env_cannot_override_a_managed_registry_key() {
    cheap
    write_config <<'EOF'
REGISTRY_RUNTIME_ENV_FILE=private.env
EOF
    printf 'REGISTRY_PORT=6000\n' > "$(work_path private.env)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "REGISTRY runtime env overrides managed key: REGISTRY_PORT"
}

test_private_env_cannot_override_a_managed_orch_key() {
    base_stubs
    make_media orchestration-center 1.0.2 > /dev/null
    write_config <<'EOF'
ORCH_RUNTIME_ENV_FILE=private.env
EOF
    printf 'ORCH_IP=0.0.0.0\n' > "$(work_path private.env)"
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "ORCH runtime env overrides managed key: ORCH_IP"
}

test_private_env_value_outside_the_safe_subset() {
    cheap
    write_config <<'EOF'
REGISTRY_RUNTIME_ENV_FILE=private.env
EOF
    printf 'MY_FLAG="a b"\n' > "$(work_path private.env)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "is outside the runtime safe subset"
}

test_private_env_is_accepted() {
    cheap
    write_config <<'EOF'
REGISTRY_RUNTIME_ENV_FILE=private.env
EOF
    printf 'LLM_CHAT_API_KEY=sk-test\n' > "$(work_path private.env)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Error: Python 3.12+ not found."
}

# =============================================================================
# secrets
# =============================================================================

test_external_sql_requires_the_db_password() {
    cheap
    write_config <<'EOF'
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "REGISTRY_DB_PASSWORD is required. External SQL credentials must be supplied"
}

test_secret_shorter_than_eight_characters_is_refused() {
    cheap
    write_config <<'EOF'
REGISTRY_DB_PASSWORD=Ab1
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "must be 8-256 characters and contain uppercase, lowercase, and digits"
}

test_secret_without_an_uppercase_letter_is_refused() {
    cheap
    write_config <<'EOF'
REGISTRY_DB_PASSWORD=abcdefg123
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "must be 8-256 characters"
}

test_secret_longer_than_256_characters_is_refused() {
    cheap
    local long
    long="$(printf 'Ab1%.0s' $(seq 1 90))"
    write_config <<EOF
REGISTRY_DB_PASSWORD=${long}
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "must be 8-256 characters"
}

test_secret_with_whitespace_is_refused() {
    cheap
    write_config <<'EOF'
REGISTRY_DB_PASSWORD="Abcd 1234"
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "is outside the runtime safe subset"
}

test_private_env_secret_differs_from_the_config_value() {
    cheap
    write_config <<'EOF'
INTEGRATION_TOKEN_HMAC_KEY=ConfigHmac123
REGISTRY_RUNTIME_ENV_FILE=private.env
EOF
    printf 'INTEGRATION_TOKEN_HMAC_KEY=PrivateHmac123\n' > "$(work_path private.env)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "INTEGRATION_TOKEN_HMAC_KEY differs between config.env and private env"
}

test_private_env_secret_is_accepted_and_persisted() {
    cheap
    write_config <<'EOF'
REGISTRY_RUNTIME_ENV_FILE=private.env
EOF
    printf 'INTEGRATION_TOKEN_HMAC_KEY=PrivateHmac123\n' > "$(work_path private.env)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Error: Python 3.12+ not found."
    assert_file_contains "$(work_path config.env)" "INTEGRATION_TOKEN_HMAC_KEY=PrivateHmac123"
}

test_external_sql_requires_the_integration_key() {
    cheap
    write_config <<'EOF'
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
REGISTRY_DB_PASSWORD=RegDbPass123
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "INTEGRATION_TOKEN_HMAC_KEY is required in config.env or the service private env file"
}

test_cert_password_from_the_environment() {
    cheap
    write_config <<'EOF'
REGISTRY_DB_PASSWORD=RegDbPass123
EOF
    RUN_ENV=("CERT_PASSWORD=EnvCertPass123")
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Error: Python 3.12+ not found."
}

test_cert_password_from_the_environment_is_validated() {
    cheap
    write_config <<'EOF'
REGISTRY_DB_PASSWORD=RegDbPass123
EOF
    RUN_ENV=("CERT_PASSWORD=short")
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "CERT_PASSWORD must be 8-256 characters"
}

# =============================================================================
# pairing token / credential file preconditions
# =============================================================================

test_orchestration_against_an_external_registry_requires_its_key() {
    base_stubs
    make_media orchestration-center 1.0.2 > /dev/null
    write_config <<'EOF'
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
ORCH_DB_PASSWORD=OrcDbPass123
OC_ADMIN_INITIAL_PASSWORD=OcAdminPass123
REGISTRY_ACCESS_TOKEN=RegistryToken123
EOF
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "static_bearer mode requires that registry's INTEGRATION_TOKEN_HMAC_KEY"
}

test_registry_only_external_sql_requires_a_token() {
    cheap
    write_config <<'EOF'
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
REGISTRY_DB_PASSWORD=RegDbPass123
INTEGRATION_TOKEN_HMAC_KEY=IntegrationHmac123
INTEGRATION_FINGERPRINT_KEY=IntegrationFp123
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "registry-only installation without"
}

test_registry_only_token_from_the_config_is_validated() {
    cheap
    write_config <<'EOF'
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
REGISTRY_DB_PASSWORD=RegDbPass123
INTEGRATION_TOKEN_HMAC_KEY=IntegrationHmac123
INTEGRATION_FINGERPRINT_KEY=IntegrationFp123
REGISTRY_ACCESS_TOKEN=short
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "REGISTRY_ACCESS_TOKEN must be 8-256 characters"
}

test_registry_only_token_from_the_config_is_accepted() {
    cheap
    write_config <<'EOF'
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
REGISTRY_DB_PASSWORD=RegDbPass123
INTEGRATION_TOKEN_HMAC_KEY=IntegrationHmac123
INTEGRATION_FINGERPRINT_KEY=IntegrationFp123
REGISTRY_ACCESS_TOKEN=RegistryToken123
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Error: Python 3.12+ not found."
}

# =============================================================================
# Step 2: extraction
# =============================================================================

test_tarball_with_two_top_level_directories_is_refused() {
    base_stubs
    local stage tarball
    stage="${CASE_DIR}/stage-multi"
    mkdir -p "${stage}/one" "${stage}/two"
    printf 'x\n' > "${stage}/one/a"
    printf 'y\n' > "${stage}/two/b"
    mkdir -p "$(work_path dist)"
    tarball="$(work_path dist/registry-center-1.0.2-linux.tar.gz)"
    tar -czf "${tarball}" -C "${stage}" one two
    sha256sum "${tarball}" > "${tarball}.sha256"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Expected tarball to contain exactly ONE top-level directory"
}

test_existing_empty_directory_is_extracted_afresh() {
    cheap
    mkdir -p "$(work_path registry-center-1.0.2-linux)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Extracted to:"
    assert_file_exists "$(work_path registry-center-1.0.2-linux/requirements.txt)"
}

test_retained_runtime_directories_are_restored() {
    cheap
    local root
    root="$(work_path registry-center-1.0.2-linux)"
    mkdir -p "${root}/etc/conf" "${root}/data" "${root}/log"
    printf 'kept\n' > "${root}/etc/conf/server.conf"
    printf 'state\n' > "${root}/data/state.db"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "the release is restored around them"
    assert_output_contains "Release files restored; existing runtime files were not overwritten."
    assert_file_contains "${root}/etc/conf/server.conf" "kept"
    assert_file_exists "${root}/requirements.txt"
}

test_retained_data_of_another_version_is_refused() {
    cheap
    local root
    root="$(work_path registry-center-1.0.2-linux)"
    mkdir -p "${root}/etc/conf" "${root}/data" "${root}/log"
    printf 'version=9.9.9\n' > "${root}/etc/conf/.openan-installed"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "it does not upgrade retained data"
}

test_existing_tree_is_kept_in_non_interactive_mode() {
    cheap
    local root
    root="$(work_path registry-center-1.0.2-linux)"
    mkdir -p "${root}/etc/conf"
    printf 'flask\n' > "${root}/requirements.txt"
    printf 'marker\n' > "${root}/etc/conf/keep"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Non-interactive mode: using the existing directory."
    assert_file_contains "${root}/etc/conf/keep" "marker"
}

test_existing_tree_refresh_is_accepted_on_a_terminal() {
    cheap
    local root
    root="$(work_path registry-center-1.0.2-linux)"
    mkdir -p "${root}/etc/conf"
    printf 'flask\n' > "${root}/requirements.txt"
    printf 'kept\n' > "${root}/etc/conf/server.conf"
    write_config <<'EOF'
REGISTRY_DB_PASSWORD=RegDbPass123
POSTGRES_PASSWORD=PostgresPass123
INTEGRATION_TOKEN_HMAC_KEY=IntegrationHmac123
INTEGRATION_FINGERPRINT_KEY=IntegrationFp123
REGISTRY_ACCESS_TOKEN=RegistryToken123
EOF
    tty_input $'y\n'
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Release files refreshed; existing runtime files were kept."
    assert_file_contains "${root}/etc/conf/server.conf" "kept"
}

test_existing_tree_refresh_is_declined_on_a_terminal() {
    cheap
    local root
    root="$(work_path registry-center-1.0.2-linux)"
    mkdir -p "${root}/etc/conf"
    printf 'flask\n' > "${root}/requirements.txt"
    printf 'marker\n' > "${root}/etc/conf/keep"
    write_config <<'EOF'
REGISTRY_DB_PASSWORD=RegDbPass123
POSTGRES_PASSWORD=PostgresPass123
INTEGRATION_TOKEN_HMAC_KEY=IntegrationHmac123
INTEGRATION_FINGERPRINT_KEY=IntegrationFp123
REGISTRY_ACCESS_TOKEN=RegistryToken123
EOF
    tty_input $'n\n'
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Using existing directory."
    assert_file_contains "${root}/etc/conf/keep" "marker"
}

test_reinstall_with_the_original_config_is_reported() {
    cheap
    local root
    root="$(work_path registry-center-1.0.2-linux)"
    mkdir -p "${root}/etc/conf"
    printf 'flask\n' > "${root}/requirements.txt"
    printf 'version=1.0.2\n' > "${root}/etc/conf/.openan-installed"
    write_config <<'EOF'
REGISTRY_DB_PASSWORD=RegDbPass123
INTEGRATION_TOKEN_HMAC_KEY=IntegrationHmac123
INTEGRATION_FINGERPRINT_KEY=IntegrationFp123
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "registry-center: retained runtime state found"
    assert_output_contains "this installer deploys, it does not upgrade"
}

test_non_interactive_reinstall_without_the_config_is_refused() {
    cheap
    local root
    root="$(work_path registry-center-1.0.2-linux)"
    mkdir -p "${root}/etc/conf"
    printf 'flask\n' > "${root}/requirements.txt"
    printf 'version=1.0.2\n' > "${root}/etc/conf/.openan-installed"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "non-interactive reinstall over retained data requires the original config.env"
    assert_file_absent "$(work_path config.env)"
}

# =============================================================================
# Step 3: architecture and wheels
# =============================================================================

test_unsupported_architecture_is_refused() {
    cheap
    stub uname <<'EOF'
echo riscv64
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Unsupported architecture 'riscv64'"
}

test_missing_wheels_directory_is_refused() {
    base_stubs
    local tarball stage top="registry-center-1.0.2-linux"
    stage="${CASE_DIR}/stage-nowheels"
    mkdir -p "${stage}/${top}"
    printf 'flask\n' > "${stage}/${top}/requirements.txt"
    mkdir -p "$(work_path dist)"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" "${top}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Wheels directory not found"
}

# BUG (install.sh:1613 and :1627): the "No wheels found for architecture"
# branch is unreachable. The assignment
#   REG_ARCH_WHEELS=$(find ... | grep -i "$NORMALIZED_ARCH" | head -1)
# inherits the failing grep under `set -euo pipefail`, so the script dies with
# status 1 and no message instead of printing its intended error. The cases
# below pin that observable behaviour.
test_wheels_without_the_host_architecture_die_without_a_message() {
    base_stubs
    local tarball stage top="registry-center-1.0.2-linux"
    stage="${CASE_DIR}/stage-otherarch"
    mkdir -p "${stage}/${top}/vendor/wheels"
    printf 'flask\n' > "${stage}/${top}/requirements.txt"
    : > "${stage}/${top}/vendor/wheels/pkg-1.0-cp312-cp312-linux_aarch64.whl"
    mkdir -p "$(work_path dist)"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" "${top}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Detected: x86_64"
    assert_output_not_contains "No wheels found for architecture"
}

test_orchestration_wheels_without_the_host_architecture_die_without_a_message() {
    base_stubs
    local tarball stage top="orchestration-center-1.0.2-linux"
    stage="${CASE_DIR}/stage-orcotherarch"
    mkdir -p "${stage}/${top}/vendor/wheels"
    printf 'flask\n' > "${stage}/${top}/requirements.txt"
    : > "${stage}/${top}/vendor/wheels/pkg-1.0-cp312-cp312-linux_aarch64.whl"
    mkdir -p "$(work_path dist)"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" "${top}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_not_contains "No wheels found for architecture"
}

test_legacy_wheels_directory_is_accepted() {
    base_stubs
    local tarball stage top="registry-center-1.0.2-linux"
    stage="${CASE_DIR}/stage-legacywheels"
    mkdir -p "${stage}/${top}/wheels"
    printf 'flask\n' > "${stage}/${top}/requirements.txt"
    : > "${stage}/${top}/wheels/pkg-1.0-cp312-cp312-linux_x86_64.whl"
    mkdir -p "$(work_path dist)"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" "${top}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "registry-center: 1 wheels (x86_64 confirmed)"
}

test_orchestration_wheels_directory_is_required() {
    orc_cheap
    local tarball stage top="orchestration-center-1.0.2-linux"
    stage="${CASE_DIR}/stage-orcnowheels"
    rm -rf "${stage}"
    mkdir -p "${stage}/${top}"
    printf 'flask\n' > "${stage}/${top}/requirements.txt"
    rm -f "$(work_path "dist/${top}.tar.gz")" "$(work_path "dist/${top}.tar.gz.sha256")"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" "${top}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "Wheels directory not found"
}

test_missing_npm_cache_warns() {
    orc_cheap
    local tarball stage top="orchestration-center-1.0.2-linux"
    stage="${CASE_DIR}/stage-nonpm"
    rm -rf "${stage}"
    mkdir -p "${stage}/${top}/vendor/wheels" "${stage}/${top}/workflow-designer"
    printf 'flask\n' > "${stage}/${top}/requirements.txt"
    : > "${stage}/${top}/vendor/wheels/pkg-1.0-cp312-cp312-linux_x86_64.whl"
    rm -f "$(work_path "dist/${top}.tar.gz")" "$(work_path "dist/${top}.tar.gz.sha256")"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" "${top}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "npm cache not found, frontend will not be available"
}

test_npm_cache_is_reported() {
    orc_cheap
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "npm cache found"
}

# =============================================================================
# Step 4: prerequisites
# =============================================================================

test_python_312_is_required() {
    cheap
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Error: Python 3.12+ not found."
    assert_output_contains "Searched: python3.13, python3.12, python3"
}

test_node_is_required_for_orchestration() {
    orc_cheap
    stub_python
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "Error: Node.js not found."
}

test_node_version_is_checked() {
    orc_cheap
    stub_python
    stub node <<'EOF'
echo v18.20.0
EOF
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "Node.js 20.19+ required, found v18.20.0"
}

test_npm_is_required_for_orchestration() {
    orc_cheap
    stub_python
    stub node <<'EOF'
echo v20.19.0
EOF
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "Error: npm not found."
}

test_nginx_is_required_for_orchestration() {
    orc_cheap
    stub_python
    stub node <<'EOF'
echo v20.19.0
EOF
    stub npm <<'EOF'
echo 10.5.0
EOF
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "Error: nginx not found."
}

test_missing_openssl_warns() {
    orc_cheap
    stub_python
    stub_node_npm_nginx
    sysbin_hide openssl
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "openssl not found: it is required for the public entry certificate"
}

test_registry_only_skips_the_node_checks() {
    cheap
    stub_python
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Node.js/npm/nginx check skipped (not needed for registry-only install)"
}

# =============================================================================
# Step 4.5: the selected database
# =============================================================================

test_external_database_is_never_created() {
    cheap
    stub_python
    write_config <<'EOF'
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
REGISTRY_DB_PASSWORD=RegDbPass123
INTEGRATION_TOKEN_HMAC_KEY=IntegrationHmac123
INTEGRATION_FINGERPRINT_KEY=IntegrationFp123
REGISTRY_ACCESS_TOKEN=RegistryToken123
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 0
    assert_output_contains "External postgresql at 127.0.0.1:5432"
    assert_output_contains "External SQL data:      untouched"
    assert_file_contains "$(work_path .openan-install-state)" "DATABASE_INTERNAL=false"
}

test_internal_database_media_is_required() {
    cheap
    stub_python
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "internal postgresql media not found"
}

test_internal_database_checksum_is_required() {
    cheap
    stub_python
    make_db_media openan-db-postgresql15 > /dev/null
    rm -f "$(work_path dist/openan-db-postgresql15-1.0.0-linux.tar.gz.sha256)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "required DB checksum is missing"
}

test_internal_database_checksum_mismatch() {
    cheap
    stub_python
    make_db_media openan-db-postgresql15 > /dev/null
    printf '%s\n' "0000000000000000000000000000000000000000000000000000000000000000" \
        > "$(work_path dist/openan-db-postgresql15-1.0.0-linux.tar.gz.sha256)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "DB media checksum mismatch"
}

test_internal_database_checksum_file_is_validated() {
    cheap
    stub_python
    make_db_media openan-db-postgresql15 > /dev/null
    printf 'nonsense\n' \
        > "$(work_path dist/openan-db-postgresql15-1.0.0-linux.tar.gz.sha256)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "invalid DB checksum file"
}

test_db_media_architecture_mismatch() {
    cheap
    stub_python
    make_db_media openan-db-postgresql15 > /dev/null
    mv "$(work_path dist/openan-db-postgresql15-1.0.0-linux.tar.gz)" \
        "$(work_path dist/openan-db-postgresql15-1.0.0-linux-aarch64.tar.gz)"
    mv "$(work_path dist/openan-db-postgresql15-1.0.0-linux.tar.gz.sha256)" \
        "$(work_path dist/openan-db-postgresql15-1.0.0-linux-aarch64.tar.gz.sha256)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "DB media architecture mismatch"
}

test_unsafe_path_in_the_db_media_is_refused() {
    cheap
    stub_python
    local stage tarball
    stage="${CASE_DIR}/stage-unsafe"
    mkdir -p "${stage}"
    printf 'x\n' > "${stage}/evil"
    mkdir -p "$(work_path dist)"
    tarball="$(work_path dist/openan-db-postgresql15-1.0.0-linux.tar.gz)"
    tar -czf "${tarball}" -C "${stage}" --transform 's|^evil$|../evil|' evil
    sha256sum "${tarball}" > "${tarball}.sha256"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "unsafe path in DB media"
}

test_incomplete_existing_db_runtime_is_refused() {
    cheap
    stub_python
    make_db_media openan-db-postgresql15 > /dev/null
    mkdir -p "$(work_path .openan/db/postgresql)"
    printf 'stray\n' > "$(work_path .openan/db/postgresql/stray)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "incomplete existing DB runtime"
}

test_db_media_of_another_architecture_is_refused() {
    cheap
    stub_python
    local stage tarball top="openan-db-postgresql15-1.0.0-linux"
    stage="${CASE_DIR}/stage-otherarchdb"
    mkdir -p "${stage}/${top}/postgresql/aarch64/bin"
    printf 'x\n' > "${stage}/${top}/postgresql/aarch64/bin/postgres"
    mkdir -p "$(work_path dist)"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" "${top}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "DB media does not contain architecture x86_64"
}

test_db_media_without_server_binaries_is_refused() {
    cheap
    stub_python
    make_db_media openan-db-postgresql15 > /dev/null
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "selected DB media has no x86_64 server binaries"
}

test_postgresql_glibc_metadata_is_required() {
    cheap
    stub_python
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    rm -f "$(work_path .openan/db/postgresql/.openan-glibc-baseline)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "PostgreSQL media lacks its per-architecture glibc baseline"
}

test_postgresql_glibc_metadata_is_validated() {
    cheap
    stub_python
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    printf 'not-a-version\n' > "$(work_path .openan/db/postgresql/.openan-glibc-baseline)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "invalid PostgreSQL glibc baseline metadata"
}

test_glibc_baseline_above_the_host_is_refused() {
    cheap
    stub_python
    stub_ldd
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    printf '99.0\n' > "$(work_path .openan/db/postgresql/.openan-glibc-baseline)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "DB media requires glibc >= 99.0; host has 2.35"
}

test_db_shared_library_precheck_failure() {
    cheap
    stub_python
    stub ldd <<'EOF'
case "${1:-}" in
    --version) echo "ldd (Ubuntu GLIBC 2.35-0ubuntu3) 2.35"; exit 0 ;;
esac
echo "libfoo.so => not found"
exit 1
EOF
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "DB shared-library/glibc precheck failed"
}

test_postgresql_version_is_checked() {
    cheap
    stub_python
    stub_ldd
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    cat > "$(work_path .openan/db/postgresql/bin/postgres)" <<'EOF'
#!/usr/bin/env bash
echo "postgres (PostgreSQL) 14.9"
exit 0
EOF
    chmod +x "$(work_path .openan/db/postgresql/bin/postgres)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "offline PostgreSQL 15.x is required"
}

test_mysql_version_is_checked() {
    cheap
    stub_python
    stub_ldd
    write_config <<'EOF'
DATABASE_TYPE=mysql
EOF
    make_db_media openan-db-mysql8.4 > /dev/null
    make_mysql_runtime
    sed -i 's/Ver 8.4.0/Ver 8.0.36/' "$(work_path .openan/db/mysql/bin/mysqld)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Oracle MySQL 8.4.x is required"
}

test_offline_postgresql_refuses_root() {
    cheap
    stub_python
    stub_ldd
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "offline PostgreSQL must be initialized and run as a non-root installation user"
}

# =============================================================================
# complete installation runs
# =============================================================================

test_full_install_of_both_services() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "OpenAN installed and started!"
    assert_output_contains "registry-center media SHA256 verified"
    assert_output_contains "orchestration-center media SHA256 verified"
    assert_output_contains "Static Bearer credential file installed"
    assert_output_contains "Configuration deployed to /etc/nginx/conf.d/openan.conf"
    assert_output_contains "registry-center /health is ready"
    assert_output_contains "orchestration-center schema/migration acceptance passed"
    assert_file_exists /etc/nginx/conf.d/openan.conf
    assert_file_exists /var/www/openan/index.html
    assert_file_exists "$(work_path .openan-install-state)"
    assert_file_mode "$(work_path registry-center-1.0.2-linux/etc/conf/openan-runtime.env)" 600
    assert_file_mode "$(work_path orchestration-center-1.0.2-linux/etc/conf/openan-runtime.env)" 600
    assert_file_contains "$(work_path registry-center-1.0.2-linux/etc/conf/openan-runtime.env)" \
        "REGISTRY_OWNER_IDENTITY_MODE=token"
    assert_file_contains "$(work_path orchestration-center-1.0.2-linux/etc/conf/openan-runtime.env)" \
        "ORCH_EXTERNAL_AUTH_MODE=user"
    assert_file_contains "$(work_path registry-center-1.0.2-linux/etc/conf/.openan-installed)" \
        "version=v1.0.2"
}

test_full_install_of_the_registry_only() {
    trap cleanup_procs EXIT
    deep_world
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
REGISTRY_DB_PASSWORD=RegDbPass123
INTEGRATION_TOKEN_HMAC_KEY=IntegrationHmac123
INTEGRATION_FINGERPRINT_KEY=IntegrationFp123
REGISTRY_ACCESS_TOKEN=RegistryToken123
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 0
    assert_output_contains "OpenAN installed and started!"
    assert_output_contains "Skipped (--reg only, no --orc)."
    assert_output_not_contains "Configuration deployed to /etc/nginx/conf.d/openan.conf"
    assert_file_absent /etc/nginx/conf.d/openan.conf
}

test_full_install_of_the_orchestration_only() {
    trap cleanup_procs EXIT
    deep_world
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
ORCH_DB_PASSWORD=OrcDbPass123
OC_ADMIN_INITIAL_PASSWORD=OcAdminPass123
REGISTRY_ACCESS_TOKEN=RegistryToken123
INTEGRATION_TOKEN_HMAC_KEY=ExternalHmac123
REGISTRY_CREDENTIAL_FILE=external_credentials.conf
AGENT_REGISTRY_URL=http://127.0.0.1:5000
EOF
    printf 'credential.orchestration.token_hash=0123456789abcdef\n' \
        > "$(work_path external_credentials.conf)"
    run_script "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "OpenAN installed and started!"
    assert_output_contains "External registry-center answered /health"
    assert_output_contains "external registry-center /health is ready"
}

test_full_install_with_an_internal_postgresql() {
    trap cleanup_procs EXIT
    deep_world
    stub_nonroot
    stub_ldd
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_INTERNAL=true
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "DB media SHA256 verified"
    assert_output_contains "glibc 2.35 satisfies media baseline 2.35"
    assert_output_contains "DB shared-library/glibc precheck passed"
    assert_output_contains "offline pg_ctl 127.0.0.1:5432"
    assert_output_contains "Database data existed:  false"
}

test_full_install_with_an_internal_mysql() {
    trap cleanup_procs EXIT
    deep_world
    stub_ldd
    spawn_mysqld
    make_db_media openan-db-mysql8.4 > /dev/null
    make_mysql_runtime
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_TYPE=mysql
DATABASE_INTERNAL=true
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "offline mysqld 127.0.0.1:3306"
    assert_output_contains "DB shared-library/glibc precheck passed"
}

test_full_install_with_the_portal_frontend() {
    trap cleanup_procs EXIT
    deep_world
    make_portal_media > /dev/null
    external_sql_config
    sed -i 's/^FRONTEND_TYPE=.*/FRONTEND_TYPE=portal/' "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Deploying the openan-portal release"
    assert_output_contains "workflow-designer build skipped: the portal is the web entry"
    assert_file_contains /etc/nginx/conf.d/openan.conf "location ~ ^/api/registry-center"
    assert_file_contains /etc/nginx/conf.d/openan.conf "location = /registry {"
    assert_file_contains /var/www/openan/index.html "portal"
}

test_full_install_with_a_public_https_entry() {
    trap cleanup_procs EXIT
    deep_world
    stub_openssl_with_s_client
    external_sql_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(work_path config.env)"
    sed -i 's/^PUBLIC_PORT=.*/PUBLIC_PORT=443/' "$(work_path config.env)"
    printf '4242\n' > "${CASE_DIR}/nginx.pid"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Generating self-signed SSL certificate..."
    assert_output_contains "nginx serves the OpenAN certificate on port 443"
    assert_file_exists /etc/nginx/ssl/cert.pem
    assert_file_mode /etc/nginx/ssl/key.pem 600
    assert_file_mode /etc/nginx/ssl/cert.pem 644
    assert_file_contains /etc/nginx/conf.d/openan.conf "ssl_certificate /etc/nginx/ssl/cert.pem"
    assert_output_contains "nginx (public entry):   https://"
}

test_full_install_with_operator_backend_tls_bundles() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path reg-tls)" registry-center
    make_tls_bundle "$(work_path orc-tls)" orchestration-center
    make_tls_bundle "$(work_path reg-client-tls)" registry-center
    make_tls_bundle "$(work_path reg-proxy-tls)" registry-center
    make_tls_bundle "$(work_path orc-proxy-tls)" orchestration-center
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
ORCH_ENABLE_HTTPS=true
REGISTRY_TLS_DIR=reg-tls
ORCH_TLS_DIR=orc-tls
REGISTRY_CLIENT_TLS_DIR=reg-client-tls
REGISTRY_PROXY_TLS_DIR=reg-proxy-tls
ORCH_PROXY_TLS_DIR=orc-proxy-tls
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "registry-center server certificate SAN:"
    assert_output_contains "orchestration-center server certificate SAN:"
    assert_output_contains "key: RSA 3072 bits"
    assert_output_contains "registry-center TLS bundle ready"
    assert_output_contains "nginx -> registry-center TLS bundle installed"
    assert_output_contains "registry-center accepted the TLS options of orchestration-center"
    assert_file_contains /etc/nginx/conf.d/openan.conf "proxy_ssl_name registry-center"
    assert_file_contains /etc/nginx/conf.d/openan.conf \
        "proxy_ssl_trusted_certificate /etc/nginx/pki/registry/trust.cer"
}

test_full_install_with_the_sample_agents() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path orc-tls)" orchestration-center
    make_tls_bundle "$(work_path orc-proxy-tls)" orchestration-center
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
ORCH_TLS_DIR=orc-tls
ORCH_PROXY_TLS_DIR=orc-proxy-tls
EOF
    spawn_dummy_agents
    run_script "${SCRIPT}" --reg --orc --sample
    assert_exit 0
    assert_output_contains "Starting agents examples server"
    assert_output_contains "agents examples server: running"
}

test_sample_agent_initialization_failure_stops_the_server() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path orc-tls)" orchestration-center
    make_tls_bundle "$(work_path orc-proxy-tls)" orchestration-center
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
ORCH_TLS_DIR=orc-tls
ORCH_PROXY_TLS_DIR=orc-proxy-tls
EOF
    spawn_dummy_agents
    : > "${CASE_DIR}/fail-agent-init"
    run_script "${SCRIPT}" --reg --orc --sample
    assert_exit 0
    assert_output_contains "sample agent(s) failed to initialize, so the examples are not usable"
    assert_output_not_contains "agents examples server: running"
}

test_sample_agents_that_never_listen_are_reported() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path orc-tls)" orchestration-center
    make_tls_bundle "$(work_path orc-proxy-tls)" orchestration-center
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
ORCH_TLS_DIR=orc-tls
ORCH_PROXY_TLS_DIR=orc-proxy-tls
EOF
    : > "${CASE_DIR}/agents-exit"
    run_script "${SCRIPT}" --reg --orc --sample
    assert_exit 0
    assert_output_contains "The agents examples server did not start"
}

test_sample_agents_are_killed_when_they_ignore_sigterm() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path orc-tls)" orchestration-center
    make_tls_bundle "$(work_path orc-proxy-tls)" orchestration-center
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
ORCH_TLS_DIR=orc-tls
ORCH_PROXY_TLS_DIR=orc-proxy-tls
EOF
    spawn_stubborn "python -m samples.start_agents_server"
    printf '%s\n' "${SPAWNED_PID}" > "${CASE_DIR}/agents.pid"
    printf 'LISTEN 0 4096 127.0.0.1:8080 0.0.0.0:* users:(("python",pid=%s,fd=7))\n' \
        "${SPAWNED_PID}" > "${CASE_DIR}/ss-listen.txt"
    : > "${CASE_DIR}/fail-agent-init"
    run_script "${SCRIPT}" --reg --orc --sample
    assert_exit 0
    assert_output_contains "sample agent(s) failed to initialize"
}

test_full_install_with_systemd_units() {
    trap cleanup_procs EXIT
    deep_world
    mkdir -p /run/systemd/system
    : > "${CASE_DIR}/made-systemd"
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) echo "systemd 249 (249.11)"; exit 0 ;;
    is-active) exit 1 ;;
    show) echo 4242; exit 0 ;;
    *) exit 0 ;;
esac
EOF
    external_sql_config
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "[START] registry-center (systemd unit openan-registry-center.service)"
    assert_output_contains "systemd units (enabled at boot, Restart=always"
    assert_stub_called systemctl "enable --now openan-registry-center.service"
    assert_file_exists /etc/systemd/system/openan-registry-center.service
    assert_file_contains /etc/systemd/system/openan-registry-center.service \
        "EnvironmentFile=$(work_path registry-center-1.0.2-linux/etc/conf/openan-runtime.env)"
}

test_restart_hints_are_reported() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    local root
    root="$(work_path registry-center-1.0.2-linux)"
    mkdir -p "${root}/etc/conf" "${root}/etc/config" "${root}/vendor/wheels"
    printf 'flask\n' > "${root}/requirements.txt"
    : > "${root}/vendor/wheels/pkg-1.0-cp312-cp312-linux_x86_64.whl"
    printf 'models:\n  chat: {}\n' > "${root}/etc/config/models.yaml"
    printf 'digest models.yaml\ndigest runtime.env\ndigest sign.cer\ndigest sign_key.pem\n' \
        > "${root}/etc/conf/.openan-restart-state"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Configuration changed since the last installer start"
    assert_output_contains "registry-center: models.yaml"
}

test_signing_disabled_skips_the_signer() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'REGISTRY_SIGN_ENABLED=false\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "AgentCard signing is disabled"
    assert_output_contains "AgentCard signing is off (REGISTRY_SIGN_ENABLED=false)"
    assert_output_contains "The JWKS endpoint is unavailable by design while signing is disabled."
}

test_signing_bundle_from_an_operator_directory() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    mkdir -p "$(work_path sign)"
    printf 'cert\n' > "$(work_path sign/sign.cer)"
    printf 'key\n' > "$(work_path sign/sign_key.pem)"
    printf 'pwd\n' > "$(work_path sign/cert_pwd)"
    chmod 644 "$(work_path sign/sign.cer)"
    printf 'REGISTRY_SIGN_DIR=sign\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Signing bundle installed from"
    assert_output_contains "is group/other accessible; the installed copy is tightened to 0600"
    assert_file_mode "$(work_path registry-center-1.0.2-linux/etc/sign_cert/sign.cer)" 600
}

test_signing_bundle_requires_a_complete_operator_directory() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    mkdir -p "$(work_path sign)"
    printf 'cert\n' > "$(work_path sign/sign.cer)"
    printf 'REGISTRY_SIGN_DIR=sign\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Registry signing requires sign_key.pem"
}

test_signing_bundle_directory_must_exist() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'REGISTRY_SIGN_DIR=missing-sign\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "REGISTRY_SIGN_DIR must name an existing directory"
}

test_incomplete_existing_signing_material_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    local sign
    sign="$(work_path registry-center-1.0.2-linux/etc/sign_cert)"
    mkdir -p "${sign}"
    printf 'cert\n' > "${sign}/sign.cer"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Incomplete existing signing material"
}

test_existing_signing_bundle_is_kept() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    local sign
    sign="$(work_path registry-center-1.0.2-linux/etc/sign_cert)"
    mkdir -p "${sign}"
    printf 'cert\n' > "${sign}/sign.cer"
    printf 'key\n' > "${sign}/sign_key.pem"
    printf 'pwd\n' > "${sign}/cert_pwd"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Existing signing bundle kept (etc/sign_cert)"
}

test_models_file_from_the_config_is_installed() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'models:\n  chat:\n    provider: openai_compatible\n' > "${CASE_DIR}/models.yaml"
    printf 'REGISTRY_MODELS_FILE=%s\n' "${CASE_DIR}/models.yaml" >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "registry-center models.yaml installed from"
    assert_file_mode "$(work_path registry-center-1.0.2-linux/etc/config/models.yaml)" 600
}

test_models_file_source_must_exist() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'REGISTRY_MODELS_FILE=missing-models.yaml\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "REGISTRY_MODELS_FILE must name an existing file"
}

test_existing_models_file_is_kept() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    local target
    target="$(work_path registry-center-1.0.2-linux/etc/config/models.yaml)"
    mkdir -p "$(dirname "${target}")"
    printf 'models:\n  chat: {}\n' > "${target}"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "models.yaml already exists; keeping it"
}

test_oauth2_auth_mode_skips_the_credential_file() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'REGISTRY_AUTH_MODE=oauth2_jwt\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "The static Bearer credential file is not used with REGISTRY_AUTH_MODE=oauth2_jwt"
}

test_public_jwks_is_verified_through_the_entry() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'REGISTRY_PUBLIC_BASE_URL=http://127.0.0.1:8443/registry\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Public JWKS http://127.0.0.1:8443/registry/rest/v1/registry-center/keys serves the active signing key"
}

# =============================================================================
# failure paths of a complete run
# =============================================================================

test_pip_install_failure_stops_the_run() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    : > "${CASE_DIR}/fail-pip"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Error: Failed to install dependencies."
}

test_models_yaml_validation_failure() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    : > "${CASE_DIR}/fail-models"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "models.yaml validation failed; refusing to start with a broken model file"
}

test_registry_authentication_readiness_failure() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    : > "${CASE_DIR}/fail-authn"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "registry-center authentication is not ready; refusing to start it"
}

test_registry_signer_verification_failure() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    : > "${CASE_DIR}/fail-signer"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "the real registry-center signer could not be verified"
}

test_access_token_not_provisioned_in_the_credential_file() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    : > "${CASE_DIR}/fail-credential-check"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "has no enabled matching identity in credential file"
}

test_nginx_configuration_test_failure() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    : > "${CASE_DIR}/fail-nginx-t"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Error: nginx configuration test failed."
}

test_registry_jwks_is_not_published() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    : > "${CASE_DIR}/fail-jwks"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "registry-center does not publish its signing key"
}

test_schema_acceptance_failure_stops_the_registry() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    : > "${CASE_DIR}/fail-schema"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "registry-center schema/migration acceptance timed out"
    assert_output_contains "did not pass acceptance; stopping it."
}

test_public_entry_does_not_serve_the_document() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    : > "${CASE_DIR}/fail-entry"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "does not serve the OpenAN entry document"
}

test_public_jwks_serves_another_key() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'REGISTRY_PUBLIC_BASE_URL=http://127.0.0.1:8443/registry\n' >> "$(work_path config.env)"
    : > "${CASE_DIR}/fail-public-jwks"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "does not serve the registry-center signing key"
}

test_unreachable_external_registry_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
ORCH_DB_PASSWORD=OrcDbPass123
OC_ADMIN_INITIAL_PASSWORD=OcAdminPass123
REGISTRY_ACCESS_TOKEN=RegistryToken123
INTEGRATION_TOKEN_HMAC_KEY=ExternalHmac123
REGISTRY_CREDENTIAL_FILE=external_credentials.conf
AGENT_REGISTRY_URL=http://127.0.0.1:5000
EOF
    printf 'credential.orchestration.token_hash=0123456789abcdef\n' \
        > "$(work_path external_credentials.conf)"
    : > "${CASE_DIR}/fail-registry-probe"
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "External registry-center is not reachable with the TLS options of orchestration-center"
}

test_rollback_stops_the_started_services() {
    trap cleanup_procs EXIT
    fast_world
    external_sql_config
    : > "${CASE_DIR}/fail-schema"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "[ROLLBACK] The installation failed"
    assert_output_contains "Correct the cause and run ./install.sh again."
}

test_portal_media_layout_is_validated() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    local stage tarball top="openan-portal-dist-1.0.0-linux"
    stage="${CASE_DIR}/stage-badportal"
    mkdir -p "${stage}/${top}"
    printf '<html>portal</html>\n' > "${stage}/${top}/index.html"
    mkdir -p "$(work_path dist)"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" "${top}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    sed -i 's/^FRONTEND_TYPE=.*/FRONTEND_TYPE=portal/' "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "the release has no plugins/ or assets/ directory next to index.html"
}

test_explicit_portal_frontend_without_media_is_refused() {
    base_stubs
    make_media orchestration-center 1.0.2 > /dev/null
    write_config <<'EOF'
FRONTEND_TYPE=portal
EOF
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "the offline bundle has no portal dist"
}

test_nginx_port_occupied_by_a_foreign_listener_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'LISTEN 0 4096 0.0.0.0:8443 0.0.0.0:* users:(("other",pid=1,fd=7))\n' \
        > "${CASE_DIR}/ss-pids.txt"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "nginx port 8443 is occupied; refusing to kill its listener"
}

test_service_port_occupied_by_a_foreign_listener_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'LISTEN 0 4096 127.0.0.1:5000 0.0.0.0:* users:(("other",pid=1,fd=7))\n' \
        > "${CASE_DIR}/ss-pids.txt"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "registry-center port 5000 is occupied; refusing to kill its listener"
}

test_port_without_pid_visibility_is_still_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'LISTEN 0 4096 127.0.0.1:5000 0.0.0.0:*\n' > "${CASE_DIR}/ss-port.txt"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "registry-center port 5000 is occupied; refusing to kill its listener"
}

# =============================================================================
# listener discovery fallbacks
# =============================================================================

test_lsof_reports_the_occupied_database_port() {
    cheap
    stub_python
    sysbin_hide ss
    stub lsof <<'EOF'
case "$*" in
    *-i:5432*) echo 4242 ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "fresh postgresql data directory but DB_PORT 5432 is occupied"
    assert_output_contains "Occupying PID(s): 4242"
}

test_fuser_reports_the_occupied_database_port() {
    cheap
    stub_python
    sysbin_hide ss lsof
    stub fuser <<'EOF'
case "$*" in
    *5432/tcp*) echo 4242 ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "fresh postgresql data directory but DB_PORT 5432 is occupied"
}

# =============================================================================
# nginx and the sample ports
# =============================================================================

test_nginx_already_listening_is_reloaded() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    spawn_named "nginx: master process /usr/sbin/nginx"
    printf 'LISTEN 0 4096 0.0.0.0:8443 0.0.0.0:* users:(("nginx",pid=%s,fd=7))\n' \
        "${SPAWNED_PID}" > "${CASE_DIR}/ss-pids.txt"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "nginx already listens on 8443"
}

test_residual_sample_port_is_stopped() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    spawn_named "python -m samples.start_agents_server"
    printf 'LISTEN 0 4096 127.0.0.1:8899 0.0.0.0:* users:(("python",pid=%s,fd=7))\n' \
        "${SPAWNED_PID}" > "${CASE_DIR}/ss-pids.txt"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Stopping residual OpenAN sample PID ${SPAWNED_PID} on port 8899"
}

test_foreign_sample_port_listener_is_left_alone() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    spawn_named "some-other-daemon --serve"
    printf 'LISTEN 0 4096 127.0.0.1:8900 0.0.0.0:* users:(("other",pid=%s,fd=7))\n' \
        "${SPAWNED_PID}" > "${CASE_DIR}/ss-pids.txt"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "is not an OpenAN sample; leaving it untouched"
    if [ ! -d "/proc/${SPAWNED_PID}" ]; then
        fail "a non-OpenAN process was killed"
    fi
}

test_nginx_is_reloaded_when_it_is_already_running() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    stub systemctl <<'EOF'
case "${1:-}" in
    is-active) exit 0 ;;
    *) exit 0 ;;
esac
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "nginx is already running, reloading configuration"
    assert_stub_called nginx "-s reload"
}

test_nginx_default_site_is_backed_up() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    mkdir -p /etc/nginx/sites-enabled /etc/nginx/sites-available
    printf 'default site\n' > /etc/nginx/sites-enabled/default
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "nginx default site moved to"
    assert_file_absent /etc/nginx/sites-enabled/default
    assert_file_exists /etc/nginx/sites-available/default.openan-bak
}

test_nginx_default_site_backup_is_not_overwritten() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    mkdir -p /etc/nginx/sites-enabled /etc/nginx/sites-available
    printf 'backup\n' > /etc/nginx/sites-available/default.openan-bak
    printf 'current\n' > /etc/nginx/sites-enabled/default
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "is left in place and is not backed up again"
    assert_file_exists /etc/nginx/sites-enabled/default
}

# =============================================================================
# backend TLS material
# =============================================================================

test_self_signed_backend_tls_is_generated() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
ORCH_ENABLE_HTTPS=true
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Development material only: set REGISTRY_TLS_DIR"
    assert_output_contains "registry-center TLS bundle ready"
    assert_output_contains "orchestration-center TLS bundle ready"
    assert_file_exists "$(work_path registry-center-1.0.2-linux/etc/ssl/server.cer)"
    assert_file_mode "$(work_path registry-center-1.0.2-linux/etc/ssl/server_key.pem)" 600
    assert_file_exists /etc/nginx/pki/registry/trust.cer
    assert_file_contains /etc/nginx/conf.d/openan.conf "proxy_ssl_name registry-center"
}

test_mutual_tls_is_issued_from_the_local_ca() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_VERIFY_CLIENT=true
ORCH_ENABLE_HTTPS=true
ORCH_VERIFY_CLIENT=true
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Client certificate probe-client.cer issued"
    assert_output_contains "Client certificate orchestration-client.cer issued"
    assert_output_contains "Client certificate nginx-client.cer issued"
    assert_file_exists "$(work_path registry-center-1.0.2-linux/etc/ssl/probe-client.cer)"
    assert_file_exists "$(work_path orchestration-center-1.0.2-linux/etc/registry_tls/client.cer)"
    assert_file_contains /etc/nginx/conf.d/openan.conf \
        "proxy_ssl_certificate /etc/nginx/pki/registry/client.cer"
}

test_healthcheck_host_dns_name_is_resolved() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_HEALTHCHECK_HOST=localhost
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "REGISTRY_HEALTHCHECK_HOST=localhost resolves to 127.0.0.1 on this host"
}

test_healthcheck_host_that_does_not_resolve_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_HEALTHCHECK_HOST=localhost
EOF
    : > "${CASE_DIR}/fail-healthcheck-host"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "does not resolve on this host"
}

test_existing_tls_bundle_is_kept() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
EOF
    local ssl
    ssl="$(work_path registry-center-1.0.2-linux/etc/ssl)"
    mkdir -p "${ssl}"
    openssl req -x509 -nodes -days 365 -newkey rsa:3072 \
        -keyout "${ssl}/server_key_RSA.pem" -out "${ssl}/server_RSA.cer" \
        -subj "/CN=registry-center" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "subjectAltName=DNS:registry-center,DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1
    cp "${ssl}/server_RSA.cer" "${ssl}/server.cer"
    cp "${ssl}/server_RSA.cer" "${ssl}/trust.cer"
    cp "${ssl}/server_key_RSA.pem" "${ssl}/server_key.pem"
    printf 'ExistingPass123\n' > "${ssl}/cert_pwd"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Existing registry-center TLS bundle kept (etc/ssl)"
}

test_incomplete_existing_tls_bundle_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
EOF
    local ssl
    ssl="$(work_path registry-center-1.0.2-linux/etc/ssl)"
    mkdir -p "${ssl}"
    printf 'cert\n' > "${ssl}/server.cer"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Incomplete existing TLS material"
}

test_operator_tls_directory_must_exist() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'REGISTRY_ENABLE_HTTPS=true\nREGISTRY_TLS_DIR=missing-tls\n' \
        >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "REGISTRY_TLS_DIR must name an existing directory"
}

test_operator_tls_bundle_must_be_complete() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    mkdir -p "$(work_path reg-tls)"
    printf 'cert\n' > "$(work_path reg-tls/server.cer)"
    printf 'REGISTRY_ENABLE_HTTPS=true\nREGISTRY_TLS_DIR=reg-tls\n' \
        >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "REGISTRY TLS/probe requires server_key.pem"
}

test_operator_certificate_without_the_required_san_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    mkdir -p "$(work_path reg-tls)"
    openssl req -x509 -nodes -days 365 -newkey rsa:3072 \
        -keyout "$(work_path reg-tls/server_key.pem)" -out "$(work_path reg-tls/server.cer)" \
        -subj "/CN=registry-center" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "subjectAltName=DNS:other.example,IP:127.0.0.1" >/dev/null 2>&1
    cp "$(work_path reg-tls/server.cer)" "$(work_path reg-tls/trust.cer)"
    printf 'BundlePass123\n' > "$(work_path reg-tls/cert_pwd)"
    printf 'REGISTRY_ENABLE_HTTPS=true\nREGISTRY_TLS_DIR=reg-tls\n' \
        >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "does not carry the required subjectAltName"
    assert_output_contains "Missing:"
}

test_operator_certificate_with_a_short_key_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    mkdir -p "$(work_path reg-tls)"
    openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
        -keyout "$(work_path reg-tls/server_key.pem)" -out "$(work_path reg-tls/server.cer)" \
        -subj "/CN=registry-center" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "subjectAltName=DNS:registry-center,DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1
    cp "$(work_path reg-tls/server.cer)" "$(work_path reg-tls/trust.cer)"
    printf 'BundlePass123\n' > "$(work_path reg-tls/cert_pwd)"
    printf 'REGISTRY_ENABLE_HTTPS=true\nREGISTRY_TLS_DIR=reg-tls\n' \
        >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "has a RSA key of 2048 bits"
    assert_output_contains "a 2048-bit RSA key is not sufficient"
}

test_proxy_tls_directory_is_required_for_verification() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path reg-tls)" registry-center
    make_tls_bundle "$(work_path reg-client-tls)" registry-center
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_TLS_DIR=reg-tls
REGISTRY_CLIENT_TLS_DIR=reg-client-tls
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "REGISTRY_PROXY_TLS_DIR is required for upstream CA verification"
}

test_registry_client_tls_directory_is_required() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path reg-tls)" registry-center
    external_sql_config
    printf 'REGISTRY_ENABLE_HTTPS=true\nREGISTRY_TLS_DIR=reg-tls\n' \
        >> "$(work_path config.env)"
    printf 'REGISTRY_PROXY_TLS_DIR=reg-tls\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "REGISTRY_CLIENT_TLS_DIR is required for registry TLS"
}

test_verify_client_requires_an_https_registry_url() {
    trap cleanup_procs EXIT
    orc_world
    orc_external_config
    printf 'REGISTRY_VERIFY_CLIENT=true\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "REGISTRY_VERIFY_CLIENT=true requires an HTTPS registry-center URL"
}

# =============================================================================
# public entry certificate
# =============================================================================

test_operator_public_tls_bundle_is_installed() {
    trap cleanup_procs EXIT
    deep_world
    stub_openssl_with_s_client
    make_tls_bundle "$(work_path public-tls)" localhost
    external_sql_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(work_path config.env)"
    printf 'PUBLIC_TLS_DIR=public-tls\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "operator bundle"
    assert_file_exists /etc/nginx/ssl/cert.pem
    assert_file_contains /etc/nginx/conf.d/openan.conf "ssl_password_file /etc/nginx/ssl/cert_pwd"
}

test_operator_public_tls_directory_must_exist() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(work_path config.env)"
    printf 'PUBLIC_TLS_DIR=missing-public\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "PUBLIC_TLS_DIR must name an existing directory"
}

test_existing_public_certificate_is_kept() {
    trap cleanup_procs EXIT
    deep_world
    stub_openssl_with_s_client
    external_sql_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(work_path config.env)"
    mkdir -p /etc/nginx/ssl
    openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
        -keyout /etc/nginx/ssl/key.pem -out /etc/nginx/ssl/cert.pem \
        -subj "/CN=localhost" \
        -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "SSL certificate already exists at /etc/nginx/ssl"
}

test_existing_public_certificate_without_san_warns() {
    trap cleanup_procs EXIT
    deep_world
    stub_openssl_with_s_client
    external_sql_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(work_path config.env)"
    mkdir -p /etc/nginx/ssl
    openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
        -keyout /etc/nginx/ssl/key.pem -out /etc/nginx/ssl/cert.pem \
        -subj "/CN=localhost" >/dev/null 2>&1
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "has no subjectAltName; current browsers reject it"
}

test_existing_public_certificate_missing_its_key_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(work_path config.env)"
    mkdir -p /etc/nginx/ssl
    printf 'cert\n' > /etc/nginx/ssl/cert.pem
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Incomplete existing public certificate"
}

test_existing_public_certificate_does_not_name_the_base_url_host() {
    trap cleanup_procs EXIT
    deep_world
    stub_openssl_with_s_client
    external_sql_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(work_path config.env)"
    printf 'REGISTRY_PUBLIC_BASE_URL=https://example.com/registry\n' >> "$(work_path config.env)"
    mkdir -p /etc/nginx/ssl
    openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
        -keyout /etc/nginx/ssl/key.pem -out /etc/nginx/ssl/cert.pem \
        -subj "/CN=localhost" \
        -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "does not name example.com"
}

# =============================================================================
# frontend and web entry
# =============================================================================

test_npm_install_failure_stops_the_run() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    : > "${CASE_DIR}/fail-npm-install"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Error: npm install failed."
}

test_frontend_build_failure_stops_the_run() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    : > "${CASE_DIR}/fail-npm-build"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Error: Frontend build failed."
}

test_frontend_without_an_entry_document_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    : > "${CASE_DIR}/fail-npm-index"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "has no index.html; refusing to deploy an incomplete frontend"
}

test_frontend_is_not_available_without_the_npm_cache() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    rm -rf "$(work_path orchestration-center-1.0.2-linux)"
    pre_extract orchestration-center
    rm -rf "$(work_path orchestration-center-1.0.2-linux/vendor/npm-cache)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Frontend not available (no npm cache or no frontend dir)"
}

test_portal_dist_with_the_payload_at_the_archive_root() {
    trap cleanup_procs EXIT
    deep_world
    local stage tarball
    stage="${CASE_DIR}/stage-portal-root"
    mkdir -p "${stage}/assets" "${stage}/plugins"
    printf '<html>portal</html>\n' > "${stage}/index.html"
    printf 'x\n' > "${stage}/assets/app-12345678.js"
    printf 'y\n' > "${stage}/plugins/registry-center.js"
    tarball="$(work_path dist/openan-portal-dist-1.0.0-linux.tar.gz)"
    tar -czf "${tarball}" -C "${stage}" .
    sha256sum "${tarball}" > "${tarball}.sha256"
    external_sql_config
    sed -i 's/^FRONTEND_TYPE=.*/FRONTEND_TYPE=portal/' "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Deploying the openan-portal release"
    assert_file_contains /var/www/openan/index.html "portal"
}

test_portal_dist_with_two_top_level_directories_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    local stage tarball
    stage="${CASE_DIR}/stage-portal-two"
    mkdir -p "${stage}/one/assets" "${stage}/one/plugins" "${stage}/two"
    printf '<html>portal</html>\n' > "${stage}/one/index.html"
    printf 'x\n' > "${stage}/two/other"
    tarball="$(work_path dist/openan-portal-dist-1.0.0-linux.tar.gz)"
    tar -czf "${tarball}" -C "${stage}" one two
    sha256sum "${tarball}" > "${tarball}.sha256"
    external_sql_config
    sed -i 's/^FRONTEND_TYPE=.*/FRONTEND_TYPE=portal/' "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "the release must contain index.html, assets/ and plugins/ at its root"
}

test_portal_dist_that_cannot_be_unpacked_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    local tarball
    tarball="$(work_path dist/openan-portal-dist-1.0.0-linux.tar.gz)"
    printf 'this is not a gzip stream\n' > "${tarball}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    external_sql_config
    sed -i 's/^FRONTEND_TYPE=.*/FRONTEND_TYPE=portal/' "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "the release archive cannot be unpacked"
}

# =============================================================================
# re-installation products
# =============================================================================

test_existing_venv_is_kept() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    pre_extract registry-center
    local venv
    venv="$(work_path registry-center-1.0.2-linux/venv)"
    mkdir -p "${venv}/bin"
    cp "${CASE_DIR}/fakepy" "${venv}/bin/python"
    chmod +x "${venv}/bin/python"
    printf '#!/usr/bin/env bash\nexit 0\n' > "${venv}/bin/pip"
    chmod +x "${venv}/bin/pip"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Existing venv kept at"
}

test_unusable_venv_is_recreated() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    pre_extract registry-center
    local venv
    venv="$(work_path registry-center-1.0.2-linux/venv)"
    mkdir -p "${venv}/bin"
    printf '#!/usr/bin/env bash\nexit 1\n' > "${venv}/bin/python"
    chmod +x "${venv}/bin/python"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "has no usable Python 3.12+ interpreter; it is recreated"
}

test_model_keys_are_carried_forward() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    pre_extract registry-center
    mkdir -p "$(work_path registry-center-1.0.2-linux/etc/conf)"
    printf 'LLM_CHAT_API_KEY=sk-old\n' \
        > "$(work_path registry-center-1.0.2-linux/etc/conf/openan-runtime.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_file_contains \
        "$(work_path registry-center-1.0.2-linux/etc/conf/openan-runtime.env)" \
        "LLM_CHAT_API_KEY=sk-old"
}

test_models_yaml_is_generated_minimally_without_a_template() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    pre_extract registry-center
    rm -f "$(work_path registry-center-1.0.2-linux/etc/config/models.yaml.example)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "generated as a minimal chat placeholder"
}

# =============================================================================
# the bundled database
# =============================================================================

test_db_media_in_tar_xz_requires_xz() {
    cheap
    stub_python
    local tarball
    tarball="$(work_path dist/openan-db-postgresql15-1.0.0-linux.tar.xz)"
    printf 'not an archive\n' > "${tarball}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "xz is required to unpack"
}

test_db_media_without_a_recognised_layout_is_refused() {
    cheap
    stub_python
    local stage tarball top="openan-db-postgresql15-1.0.0-linux"
    stage="${CASE_DIR}/stage-dbmulti"
    mkdir -p "${stage}/one" "${stage}/two"
    printf 'x\n' > "${stage}/one/a"
    printf 'y\n' > "${stage}/two/b"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" one two
    sha256sum "${tarball}" > "${tarball}.sha256"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "DB media lacks postgresql/x86_64/ or one official top-level directory"
}

test_db_media_with_an_architecture_prefix_is_extracted() {
    cheap
    stub_python
    stub_ldd
    stub_nonroot
    local stage tarball top="openan-db-postgresql15-1.0.0-linux"
    stage="${CASE_DIR}/stage-dbprefix"
    mkdir -p "${stage}/${top}/postgresql/x86_64"
    make_postgresql_runtime "${stage}/${top}/postgresql/x86_64"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" "${top}/postgresql"
    sha256sum "${tarball}" > "${tarball}.sha256"
    run_script "${SCRIPT}" --reg
    assert_exit 0
    assert_output_contains "postgres (PostgreSQL) 15.4"
    assert_output_contains "offline pg_ctl 127.0.0.1:5432"
}

test_db_executable_missing_is_refused() {
    cheap
    stub_python
    stub_ldd
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    rm -f "$(work_path .openan/db/postgresql/bin/initdb)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "required DB executable is missing"
}

test_ldd_failure_is_reported() {
    cheap
    stub_python
    stub ldd <<'EOF'
case "${1:-}" in
    --version) echo "ldd (Ubuntu GLIBC 2.35-0ubuntu3) 2.35"; exit 0 ;;
esac
echo "some unexpected failure"
exit 3
EOF
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "DB shared-library/glibc precheck failed"
    assert_output_contains "ldd exited 3"
}

test_mysql_mariadb_is_rejected() {
    cheap
    stub_python
    stub_ldd
    write_config <<'EOF'
DATABASE_TYPE=mysql
EOF
    make_db_media openan-db-mysql8.4 > /dev/null
    make_mysql_runtime
    sed -i 's/Ver 8.4.0/Ver 8.4.0-MariaDB/' "$(work_path .openan/db/mysql/bin/mysqld)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Oracle MySQL 8.4.x is required"
}

test_mysql_inner_media_requires_xz() {
    cheap
    stub_python
    stub_ldd
    write_config <<'EOF'
DATABASE_TYPE=mysql
EOF
    make_db_media openan-db-mysql8.4 > /dev/null
    make_mysql_runtime
    : > "$(work_path .openan/db/mysql/mysql-8.4.0-linux-glibc2.28-x86_64-minimal.tar.xz)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "xz is required to verify/unpack the official MySQL archive"
}

test_multiple_mysql_inner_archives_are_refused() {
    cheap
    stub_python
    stub_ldd
    write_config <<'EOF'
DATABASE_TYPE=mysql
EOF
    make_db_media openan-db-mysql8.4 > /dev/null
    make_mysql_runtime
    : > "$(work_path .openan/db/mysql/mysql-8.4.0-linux-glibc2.28-x86_64-minimal.tar.xz)"
    : > "$(work_path .openan/db/mysql/mysql-8.4.1-linux-glibc2.28-x86_64-minimal.tar.xz)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "multiple official MySQL archives found"
}

test_mysql_inner_media_without_a_glibc_baseline_in_its_name() {
    cheap
    stub_python
    stub_ldd
    stub xz <<'EOF'
exit 0
EOF
    write_config <<'EOF'
DATABASE_TYPE=mysql
EOF
    make_db_media openan-db-mysql8.4 > /dev/null
    make_mysql_runtime
    local inner
    inner="$(work_path .openan/db/mysql/mysql-8.4.0-linux-glibcX-x86_64-minimal.tar.xz)"
    printf 'not an archive\n' > "${inner}"
    sha256sum "${inner}" > "${inner}.sha256"
    run_script "${SCRIPT}" --reg
    assert_exit_nonzero
    assert_output_contains "glibc 2.35 detected (media filename declares no separate baseline)"
}

test_glibc_baseline_requires_ldd() {
    cheap
    stub_python
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    sysbin_hide ldd
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "ldd is required for DB glibc/shared-library prechecks"
}

test_non_glibc_host_is_refused() {
    cheap
    stub_python
    stub ldd <<'EOF'
case "${1:-}" in
    --version) echo "musl libc (x86_64)"; exit 0 ;;
esac
echo "not a dynamic executable"
exit 1
EOF
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "offline DB media requires a glibc host"
}

test_unknown_glibc_version_is_refused() {
    cheap
    stub_python
    stub ldd <<'EOF'
case "${1:-}" in
    --version) echo "ldd (GNU C Library) no version here"; exit 0 ;;
esac
echo "not a dynamic executable"
exit 1
EOF
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "unable to determine host glibc version"
}

test_db_checksum_requires_sha256sum() {
    cheap
    stub_python
    make_db_media openan-db-postgresql15 > /dev/null
    sysbin_hide sha256sum
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "sha256sum is required to verify"
}

test_fresh_database_with_an_occupied_port_is_refused() {
    cheap
    stub_python
    printf 'LISTEN 0 4096 127.0.0.1:5432 0.0.0.0:* users:(("other",pid=1,fd=7))\n' \
        > "${CASE_DIR}/ss-pids.txt"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "fresh postgresql data directory but DB_PORT 5432 is occupied"
}

test_retained_database_without_a_pid_file_is_refused() {
    cheap
    stub_python
    stub_ldd
    stub_nonroot
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    mkdir -p "$(work_path .openan/db/data/postgresql)"
    printf 'retained\n' > "$(work_path .openan/db/data/postgresql/PG_VERSION)"
    printf 'LISTEN 0 4096 127.0.0.1:5432 0.0.0.0:* users:(("other",pid=1,fd=7))\n' \
        > "${CASE_DIR}/ss-pids.txt"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "has no live-instance PID file"
}

test_postgresql_pid_file_is_required() {
    cheap
    stub_python
    stub_ldd
    stub_nonroot
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    printf '#!/usr/bin/env bash\nexit 0\n' > "$(work_path .openan/db/postgresql/bin/pg_ctl)"
    chmod +x "$(work_path .openan/db/postgresql/bin/pg_ctl)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "PostgreSQL PID file was not created"
}

test_nested_database_runtime_layout_is_found() {
    trap cleanup_procs EXIT
    deep_world
    stub_nonroot
    stub_ldd
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime "$(work_path .openan/db/postgresql/postgresql/x86_64)"
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_INTERNAL=true
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "postgres (PostgreSQL) 15.4"
    assert_output_contains "offline pg_ctl 127.0.0.1:5432"
}

# =============================================================================
# SELinux
# =============================================================================

test_selinux_boolean_is_enabled() {
    cheap
    stub_python
    stub_noop dnf
    stub getenforce <<'EOF'
echo Enforcing
EOF
    stub setsebool <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "SELinux httpd_can_network_connect=on (persistent)"
}

test_selinux_failure_is_refused() {
    cheap
    stub_python
    stub_noop dnf
    stub getenforce <<'EOF'
echo Enforcing
EOF
    stub setsebool <<'EOF'
exit 1
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "failed to enable SELinux httpd_can_network_connect"
}

test_selinux_without_sudo_is_refused() {
    cheap
    stub_python
    stub_nonroot
    sysbin_hide sudo
    stub_noop dnf
    stub getenforce <<'EOF'
echo Enforcing
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "SELinux is Enforcing and sudo is unavailable"
}

# =============================================================================
# service manager
# =============================================================================

test_systemd_unit_start_failure() {
    trap cleanup_procs EXIT
    deep_world
    mkdir -p /run/systemd/system
    : > "${CASE_DIR}/made-systemd"
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) echo "systemd 249 (249.11)"; exit 0 ;;
    is-active) exit 1 ;;
    show) echo 4242; exit 0 ;;
    enable) echo "Failed to start unit" >&2; exit 1 ;;
    *) exit 0 ;;
esac
EOF
    external_sql_config
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Failed to enable/start openan-registry-center.service"
}

test_systemd_without_file_logging_uses_the_journal() {
    trap cleanup_procs EXIT
    deep_world
    mkdir -p /run/systemd/system
    : > "${CASE_DIR}/made-systemd"
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) echo "systemd 239"; exit 0 ;;
    is-active) exit 1 ;;
    show) echo 4242; exit 0 ;;
    *) exit 0 ;;
esac
EOF
    external_sql_config
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_file_contains /etc/systemd/system/openan-registry-center.service \
        "StandardOutput=journal"
}

test_nonroot_systemd_unit_names_the_user() {
    trap cleanup_procs EXIT
    deep_world
    stub_nonroot
    mkdir -p /run/systemd/system
    : > "${CASE_DIR}/made-systemd"
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) echo "systemd 249 (249.11)"; exit 0 ;;
    is-active) exit 1 ;;
    show) echo 4242; exit 0 ;;
    *) exit 0 ;;
esac
EOF
    external_sql_config
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_file_contains /etc/systemd/system/openan-registry-center.service "User=tester"
    assert_file_contains /etc/systemd/system/openan-registry-center.service "Group=tester"
}

test_systemd_stops_the_previous_instance() {
    trap cleanup_procs EXIT
    fast_world
    mkdir -p /run/systemd/system /etc/systemd/system
    : > "${CASE_DIR}/made-systemd"
    printf '[Unit]\n' > /etc/systemd/system/openan-registry-center.service
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) echo "systemd 249 (249.11)"; exit 0 ;;
    is-active) exit 0 ;;
    show) echo 4242; exit 0 ;;
    *) exit 0 ;;
esac
EOF
    external_sql_config
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "[STOP] Stopping openan-registry-center.service"
}

test_systemd_service_diagnostics_and_rollback() {
    trap cleanup_procs EXIT
    fast_world
    mkdir -p /run/systemd/system
    : > "${CASE_DIR}/made-systemd"
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) echo "systemd 249 (249.11)"; exit 0 ;;
    is-active) exit 1 ;;
    show) echo 4242; exit 0 ;;
    *) exit 0 ;;
esac
EOF
    external_sql_config
    : > "${CASE_DIR}/fail-schema"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "did not pass acceptance; stopping it."
    assert_output_contains "[ROLLBACK] The installation failed"
    assert_output_contains "Stopped and disabled openan-registry-center.service"
}

# =============================================================================
# acceptance failures of a complete run
# =============================================================================

test_registry_never_becomes_healthy() {
    trap cleanup_procs EXIT
    fast_world
    external_sql_config
    : > "${CASE_DIR}/fail-healthcheck"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "registry-center did not become healthy within the startup timeout"
}

test_application_database_never_connects() {
    trap cleanup_procs EXIT
    fast_world
    external_sql_config
    : > "${CASE_DIR}/fail-db-connect"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "timed out connecting"
}

test_orchestration_schema_acceptance_failure() {
    trap cleanup_procs EXIT
    fast_world
    external_sql_config
    : > "${CASE_DIR}/fail-schema-orch"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "orchestration-center schema/migration acceptance timed out"
}

test_orchestration_tls_material_is_rejected() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'ORCH_ENABLE_HTTPS=true\n' >> "$(work_path config.env)"
    : > "${CASE_DIR}/fail-orch-tls"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "orchestration-center rejected its TLS material"
}

test_orchestration_https_never_becomes_ready() {
    trap cleanup_procs EXIT
    fast_world
    external_sql_config
    printf 'ORCH_ENABLE_HTTPS=true\n' >> "$(work_path config.env)"
    : > "${CASE_DIR}/fail-orch-healthcheck"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "did not answer /health over HTTPS within the startup timeout"
}

test_registry_tls_probe_from_orchestration_fails() {
    trap cleanup_procs EXIT
    fast_world
    external_sql_config
    printf 'REGISTRY_ENABLE_HTTPS=true\n' >> "$(work_path config.env)"
    : > "${CASE_DIR}/fail-registry-probe"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "orchestration-center cannot reach registry-center with its TLS options"
}

test_registry_only_token_mismatch_is_only_a_warning() {
    trap cleanup_procs EXIT
    deep_world
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
REGISTRY_DB_PASSWORD=RegDbPass123
INTEGRATION_TOKEN_HMAC_KEY=IntegrationHmac123
INTEGRATION_FINGERPRINT_KEY=IntegrationFp123
REGISTRY_ACCESS_TOKEN=RegistryToken123
EOF
    : > "${CASE_DIR}/fail-credential-check"
    run_script "${SCRIPT}" --reg
    assert_exit 0
    assert_output_contains "A later --orc installation will be refused until this token is provisioned"
}

test_public_jwks_is_unreachable_from_this_host() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'REGISTRY_PUBLIC_BASE_URL=http://127.0.0.1:8443/registry\n' >> "$(work_path config.env)"
    : > "${CASE_DIR}/fail-public-jwks-unreachable"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "is not reachable from this host; verify it from a consumer"
}

# =============================================================================
# the external registry-center of an --orc-only run
# =============================================================================

test_invalid_external_registry_url_is_refused() {
    trap cleanup_procs EXIT
    orc_world
    orc_external_config
    sed -i 's|^AGENT_REGISTRY_URL=.*|AGENT_REGISTRY_URL=https://user:pw@127.0.0.1:5000|' \
        "$(work_path config.env)"
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "AGENT_REGISTRY_URL must be http(s)://host[:port][/base/path]"
}

test_external_registry_url_port_out_of_range_is_refused() {
    trap cleanup_procs EXIT
    orc_world
    orc_external_config
    sed -i 's|^AGENT_REGISTRY_URL=.*|AGENT_REGISTRY_URL=http://127.0.0.1:70000|' \
        "$(work_path config.env)"
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "AGENT_REGISTRY_URL must be http(s)://host[:port][/base/path]"
}

test_external_registry_base_path_is_rendered() {
    trap cleanup_procs EXIT
    orc_world
    orc_external_config
    sed -i 's|^AGENT_REGISTRY_URL=.*|AGENT_REGISTRY_URL=http://127.0.0.1:5000/base|' \
        "$(work_path config.env)"
    run_script "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "External registry-center is reached under the base path /base"
    assert_file_contains /etc/nginx/conf.d/openan.conf "http://127.0.0.1:5000/base/"
}

test_external_registry_verification_can_be_disabled() {
    trap cleanup_procs EXIT
    orc_world
    orc_external_config
    printf 'ORCH_CLIENT_VERIFY_SERVER=false\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "ORCH_CLIENT_VERIFY_SERVER=false: the registry-center TLS certificate is not verified."
}

test_external_registry_never_becomes_healthy() {
    trap cleanup_procs EXIT
    orc_world
    stub_fast_sleep
    orc_external_config
    : > "${CASE_DIR}/fail-registry-health"
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "did not become healthy; orchestration-center was not started"
}

test_oc_server_conf_is_required() {
    trap cleanup_procs EXIT
    orc_world
    orc_external_config
    pre_extract orchestration-center
    rm -f "$(work_path orchestration-center-1.0.2-linux/etc/conf/server.conf)"
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "OC server.conf/server.properties are required for managed URL rendering"
}

# =============================================================================
# interactive prompts
# =============================================================================

test_interactive_prompts_on_a_terminal() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    tty_input $'n\ny\n'
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Sample agents server will not be started."
    assert_output_contains "LLM configuration skipped."
}

test_interactive_secret_prompts_on_a_terminal() {
    cheap
    write_config <<'EOF'
PUBLIC_PORT=8443
EOF
    tty_input $'short\nAbcdefg1\n\n\n\n\n'
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Enter REGISTRY_DB_PASSWORD (hidden; Enter saves a generated random secret)"
    assert_output_contains "Re-enter REGISTRY_DB_PASSWORD, or press Enter to use the random default."
    assert_output_contains "Error: Python 3.12+ not found."
}

test_interactive_sample_prompt_is_accepted() {
    trap cleanup_procs EXIT
    orc_world
    make_tls_bundle "$(work_path orc-tls)" orchestration-center
    make_tls_bundle "$(work_path orc-proxy-tls)" orchestration-center
    orc_external_config
    cat >> "$(work_path config.env)" <<'EOF'
ORCH_TLS_DIR=orc-tls
ORCH_PROXY_TLS_DIR=orc-proxy-tls
EOF
    tty_input $'y\nhttp://127.0.0.1:5000\ny\n'
    run_script "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "Sample agents server will be started."
    assert_output_contains "Orchestration-center needs to connect to a running registry-center."
}

test_interactive_reinstall_without_the_config_warns() {
    cheap
    local root
    root="$(work_path registry-center-1.0.2-linux)"
    mkdir -p "${root}/etc/conf" "${root}/vendor/wheels"
    printf 'flask\n' > "${root}/requirements.txt"
    : > "${root}/vendor/wheels/pkg-1.0-cp312-cp312-linux_x86_64.whl"
    printf 'version=1.0.2\n' > "${root}/etc/conf/.openan-installed"
    tty_input $'\n\n\n\n\nn\n'
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "the retained data cannot be reused with generated secrets"
}

# =============================================================================
# literal values and secret persistence
# =============================================================================

test_escaped_characters_in_literal_values() {
    cheap
    write_config <<'EOF'
PROJECT_NAME=open\an
PUBLIC_TLS_DIR="a\"b"
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Error: Python 3.12+ not found."
}

test_generated_secret_replaces_an_empty_configured_key() {
    cheap
    write_config <<'EOF'
PUBLIC_PORT=8443
REGISTRY_DB_PASSWORD=
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_file_contains "$(work_path config.env)" "REGISTRY_DB_PASSWORD="
    if [ "$(grep -c '^REGISTRY_DB_PASSWORD=' "$(work_path config.env)")" != "1" ]; then
        fail "REGISTRY_DB_PASSWORD was written twice"
    fi
}

test_checksum_sums_file_without_a_matching_entry() {
    cheap
    local tarball
    tarball="$(work_path dist/registry-center-1.0.2-linux.tar.gz)"
    printf 'garbage\n' > "${tarball}.sha256"
    printf '%s  %s\n' "0000000000000000000000000000000000000000000000000000000000000000" \
        "other-artifact.tar.gz" > "$(work_path dist/SHA256SUMS)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "required checksum is missing"
}

test_aarch64_media_is_accepted() {
    base_stubs
    stub uname <<'EOF'
echo aarch64
EOF
    local tarball stage top="registry-center-1.0.2-linux"
    stage="${CASE_DIR}/stage-arm64"
    mkdir -p "${stage}/${top}/vendor/wheels"
    printf 'flask\n' > "${stage}/${top}/requirements.txt"
    : > "${stage}/${top}/vendor/wheels/pkg-1.0-cp312-cp312-linux_aarch64.whl"
    mkdir -p "$(work_path dist)"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" "${top}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "Detected: aarch64"
    assert_output_contains "registry-center: 1 wheels (aarch64 confirmed)"
}

test_inherited_service_namespaces_are_dropped() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    RUN_ENV=("PORT=1234" "REGISTRY_PORT=9999")
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "OpenAN installed and started!"
}

# =============================================================================
# deeper TLS and proxy matrix cells
# =============================================================================

test_signing_key_id_cannot_be_determined() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    : > "${CASE_DIR}/fail-signer-kid"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Could not determine the signing key id"
}

test_self_signed_generation_failure_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'REGISTRY_ENABLE_HTTPS=true\n' >> "$(work_path config.env)"
    : > "${CASE_DIR}/fail-tls-generate"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Self-signed serverAuth generation failed"
}

test_operator_bundle_with_an_unreadable_certificate() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    mkdir -p "$(work_path reg-tls)"
    printf 'not a certificate\n' > "$(work_path reg-tls/server.cer)"
    printf 'key\n' > "$(work_path reg-tls/server_key.pem)"
    printf 'pwd\n' > "$(work_path reg-tls/cert_pwd)"
    printf 'not a certificate\n' > "$(work_path reg-tls/trust.cer)"
    printf 'REGISTRY_ENABLE_HTTPS=true\nREGISTRY_TLS_DIR=reg-tls\n' \
        >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "is not a readable X.509 certificate"
}

test_operator_bundle_with_an_elliptic_curve_key() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    mkdir -p "$(work_path reg-tls)"
    openssl ecparam -name prime256v1 -genkey -noout \
        -out "$(work_path reg-tls/server_key.pem)" >/dev/null 2>&1
    openssl req -x509 -nodes -days 365 \
        -key "$(work_path reg-tls/server_key.pem)" \
        -out "$(work_path reg-tls/server.cer)" \
        -subj "/CN=registry-center" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "subjectAltName=DNS:registry-center,DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1
    cp "$(work_path reg-tls/server.cer)" "$(work_path reg-tls/trust.cer)"
    printf 'BundlePass123\n' > "$(work_path reg-tls/cert_pwd)"
    printf 'REGISTRY_ENABLE_HTTPS=true\nREGISTRY_TLS_DIR=reg-tls\n' \
        >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "key: elliptic curve 256 bits"
}

test_incomplete_existing_client_credential_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_VERIFY_CLIENT=true
EOF
    local ssl
    ssl="$(work_path registry-center-1.0.2-linux/etc/ssl)"
    mkdir -p "${ssl}"
    openssl req -x509 -nodes -days 365 -newkey rsa:3072 \
        -keyout "${ssl}/server_key_RSA.pem" -out "${ssl}/server_RSA.cer" \
        -subj "/CN=registry-center" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "subjectAltName=DNS:registry-center,DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1
    cp "${ssl}/server_RSA.cer" "${ssl}/server.cer"
    cp "${ssl}/server_RSA.cer" "${ssl}/trust.cer"
    cp "${ssl}/server_key_RSA.pem" "${ssl}/server_key.pem"
    printf 'ExistingPass123\n' > "${ssl}/cert_pwd"
    printf 'stale\n' > "${ssl}/probe-client.cer"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Incomplete existing client credential"
}

test_existing_client_credential_is_kept_and_verified() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_VERIFY_CLIENT=true
EOF
    local ssl
    ssl="$(work_path registry-center-1.0.2-linux/etc/ssl)"
    mkdir -p "${ssl}"
    openssl req -x509 -nodes -days 365 -newkey rsa:3072 \
        -keyout "${ssl}/server_key_RSA.pem" -out "${ssl}/server_RSA.cer" \
        -subj "/CN=registry-center" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "subjectAltName=DNS:registry-center,DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1
    cp "${ssl}/server_RSA.cer" "${ssl}/server.cer"
    cp "${ssl}/server_RSA.cer" "${ssl}/trust.cer"
    cp "${ssl}/server_key_RSA.pem" "${ssl}/server_key.pem"
    printf 'ExistingPass123\n' > "${ssl}/cert_pwd"
    make_client_certificate "${ssl}" probe-client
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Existing registry-center TLS bundle kept (etc/ssl)"
    assert_output_contains "Client certificate orchestration-client.cer issued"
}

test_stale_client_credential_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_VERIFY_CLIENT=true
EOF
    local ssl
    ssl="$(work_path registry-center-1.0.2-linux/etc/ssl)"
    mkdir -p "${ssl}"
    openssl req -x509 -nodes -days 365 -newkey rsa:3072 \
        -keyout "${ssl}/server_key_RSA.pem" -out "${ssl}/server_RSA.cer" \
        -subj "/CN=registry-center" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "subjectAltName=DNS:registry-center,DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1
    cp "${ssl}/server_RSA.cer" "${ssl}/server.cer"
    cp "${ssl}/server_RSA.cer" "${ssl}/trust.cer"
    cp "${ssl}/server_key_RSA.pem" "${ssl}/server_key.pem"
    printf 'ExistingPass123\n' > "${ssl}/cert_pwd"
    make_client_certificate "${ssl}" probe-client
    openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
        -keyout "${ssl}/orchestration-client.key" -out "${ssl}/orchestration-client.cer" \
        -subj "/CN=orchestration" >/dev/null 2>&1
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "was not issued by"
}

test_client_certificate_issuance_failure_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_VERIFY_CLIENT=true
EOF
    : > "${CASE_DIR}/fail-client-cert"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Issuing the probe client certificate"
}

test_healthcheck_host_is_unused_while_the_backend_is_http() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'REGISTRY_HEALTHCHECK_HOST=localhost\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "REGISTRY_HEALTHCHECK_HOST=localhost is not used while registry-center is HTTP"
}

test_reserved_config_cipher_prefix_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'REGISTRY_ENABLE_HTTPS=true\n' >> "$(work_path config.env)"
    RUN_ENV=("CERT_PASSWORD=enc:v1:Abcdefg1")
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "must not start with the reserved config-cipher prefix enc:v1:"
}

test_registry_client_tls_directory_must_exist() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path reg-tls)" registry-center
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_TLS_DIR=reg-tls
REGISTRY_CLIENT_TLS_DIR=missing-client-tls
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "REGISTRY_CLIENT_TLS_DIR must name an existing directory"
}

test_client_ca_with_disabled_verification_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path reg-tls)" registry-center
    make_tls_bundle "$(work_path reg-client-tls)" registry-center
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_TLS_DIR=reg-tls
REGISTRY_CLIENT_TLS_DIR=reg-client-tls
ORCH_CLIENT_VERIFY_SERVER=false
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Disabling server verification and specifying a CA is not a valid combination"
}

test_operator_registry_client_material_is_installed() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path reg-tls)" registry-center
    make_client_certificate "$(work_path reg-tls)" probe-client
    make_tls_bundle "$(work_path reg-client-tls)" registry-center
    make_client_certificate "$(work_path reg-client-tls)" client
    cp "$(work_path reg-client-tls)/client.key" "$(work_path reg-client-tls)/client_key.pem"
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_VERIFY_CLIENT=true
REGISTRY_TLS_DIR=reg-tls
REGISTRY_CLIENT_TLS_DIR=reg-client-tls
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "orchestration-center -> registry-center TLS material ready"
    assert_output_contains "REGISTRY_PROXY_TLS_DIR is required for upstream CA verification"
}

test_https_registry_without_any_verification_injects_nothing() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path reg-tls)" registry-center
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_TLS_DIR=reg-tls
ORCH_CLIENT_VERIFY_SERVER=false
BACKEND_VERIFY_SERVER=false
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "neither verifies its certificate nor presents a client certificate"
    assert_file_contains /etc/nginx/conf.d/openan.conf "proxy_ssl_verify off"
}

test_proxy_tls_directory_must_exist() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path reg-tls)" registry-center
    make_tls_bundle "$(work_path reg-client-tls)" registry-center
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_TLS_DIR=reg-tls
REGISTRY_CLIENT_TLS_DIR=reg-client-tls
REGISTRY_PROXY_TLS_DIR=missing-proxy-tls
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "REGISTRY_PROXY_TLS_DIR must name an existing directory"
}

test_proxy_tls_directory_is_required_for_mtls() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path reg-tls)" registry-center
    make_client_certificate "$(work_path reg-tls)" probe-client
    make_tls_bundle "$(work_path reg-client-tls)" registry-center
    make_client_certificate "$(work_path reg-client-tls)" client
    cp "$(work_path reg-client-tls)/client.key" "$(work_path reg-client-tls)/client_key.pem"
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_VERIFY_CLIENT=true
REGISTRY_TLS_DIR=reg-tls
REGISTRY_CLIENT_TLS_DIR=reg-client-tls
BACKEND_VERIFY_SERVER=false
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "REGISTRY_PROXY_TLS_DIR is required for proxy mTLS"
}

test_proxy_bundle_without_server_verification() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path reg-tls)" registry-center
    make_tls_bundle "$(work_path reg-client-tls)" registry-center
    make_tls_bundle "$(work_path reg-proxy-tls)" registry-center
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_TLS_DIR=reg-tls
REGISTRY_CLIENT_TLS_DIR=reg-client-tls
REGISTRY_PROXY_TLS_DIR=reg-proxy-tls
BACKEND_VERIFY_SERVER=false
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "trust.cer in"
    assert_output_contains "is not used; nginx does not verify the registry-center certificate"
}

test_proxy_client_certificate_is_installed() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path reg-tls)" registry-center
    make_client_certificate "$(work_path reg-tls)" probe-client
    make_tls_bundle "$(work_path reg-client-tls)" registry-center
    make_client_certificate "$(work_path reg-client-tls)" client
    cp "$(work_path reg-client-tls)/client.key" "$(work_path reg-client-tls)/client_key.pem"
    make_tls_bundle "$(work_path reg-proxy-tls)" registry-center
    make_client_certificate "$(work_path reg-proxy-tls)" client
    cp "$(work_path reg-proxy-tls)/client.key" "$(work_path reg-proxy-tls)/client_key.pem"
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_VERIFY_CLIENT=true
REGISTRY_TLS_DIR=reg-tls
REGISTRY_CLIENT_TLS_DIR=reg-client-tls
REGISTRY_PROXY_TLS_DIR=reg-proxy-tls
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_file_contains /etc/nginx/conf.d/openan.conf \
        "proxy_ssl_certificate /etc/nginx/pki/registry/client.cer"
    assert_file_contains /etc/nginx/conf.d/openan.conf \
        "proxy_ssl_password_file /etc/nginx/pki/registry/cert_pwd"
    assert_file_exists /etc/nginx/pki/registry/client_key.pem
}

# =============================================================================
# public entry certificate details
# =============================================================================

test_public_base_url_with_an_ip_host_adds_an_ip_san() {
    trap cleanup_procs EXIT
    deep_world
    stub_openssl_with_s_client
    external_sql_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(work_path config.env)"
    printf 'REGISTRY_PUBLIC_BASE_URL=https://127.0.0.1:8443/registry\n' \
        >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Public entry certificate SAN:"
}

test_operator_public_bundle_without_a_password_file() {
    trap cleanup_procs EXIT
    deep_world
    stub_openssl_with_s_client
    make_tls_bundle "$(work_path public-tls)" localhost
    rm -f "$(work_path public-tls/cert_pwd)"
    external_sql_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(work_path config.env)"
    printf 'PUBLIC_TLS_DIR=public-tls\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_file_absent /etc/nginx/ssl/cert_pwd
}

test_existing_public_certificate_keeps_its_password_file() {
    trap cleanup_procs EXIT
    deep_world
    stub_openssl_with_s_client
    external_sql_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(work_path config.env)"
    mkdir -p /etc/nginx/ssl
    openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
        -keyout /etc/nginx/ssl/key.pem -out /etc/nginx/ssl/cert.pem \
        -subj "/CN=localhost" \
        -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1
    printf 'BundlePass123\n' > /etc/nginx/ssl/cert_pwd
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_file_contains /etc/nginx/conf.d/openan.conf "ssl_password_file /etc/nginx/ssl/cert_pwd"
}

test_public_certificate_generation_failure_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    stub_openssl_with_s_client
    external_sql_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(work_path config.env)"
    : > "${CASE_DIR}/fail-public-req"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Error: Failed to generate SSL certificate."
}

test_https_entry_that_serves_another_certificate_is_refused() {
    trap cleanup_procs EXIT
    fast_world
    stub_openssl_with_s_client
    external_sql_config
    sed -i 's/^PUBLIC_ENABLE_HTTPS=.*/PUBLIC_ENABLE_HTTPS=true/' "$(work_path config.env)"
    : > "${CASE_DIR}/fail-entry-tls"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "is not served by nginx with the OpenAN certificate"
}

test_nginx_default_site_cannot_be_moved_away() {
    trap cleanup_procs EXIT
    deep_world
    stub_mv_refuses_the_nginx_default_site
    external_sql_config
    mkdir -p /etc/nginx/sites-enabled /etc/nginx/sites-available
    printf 'default site\n' > /etc/nginx/sites-enabled/default
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "remove it manually if it conflicts with the OpenAN entry"
    assert_file_exists /etc/nginx/sites-enabled/default
}

test_nginx_binary_outside_the_path_is_found() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    rm -f "${STUB_DIR}/nginx"
    mkdir -p /usr/sbin
    printf '#!/usr/bin/env bash\ncase "${1:-}" in\n  -v) echo "nginx version: nginx/1.24.0" >&2 ;;\nesac\nexit 0\n' \
        > /usr/sbin/nginx
    chmod +x /usr/sbin/nginx
    run_script "${SCRIPT}" --reg --orc
    rm -f /usr/sbin/nginx
    assert_exit 0
    assert_output_contains "nginx nginx/1.24.0"
}

test_nginx_port_is_owned_by_the_nginx_service() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'LISTEN 0 4096 0.0.0.0:8443 0.0.0.0:*\n' > "${CASE_DIR}/ss-port.txt"
    stub pgrep <<'EOF'
case "$*" in
    *"-x nginx"*) exit 0 ;;
    *) exit 1 ;;
esac
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "nginx already listens on 8443"
}

test_nginx_port_without_any_owner_is_refused() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    printf 'LISTEN 0 4096 0.0.0.0:8443 0.0.0.0:*\n' > "${CASE_DIR}/ss-port.txt"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "nginx port 8443 is occupied; refusing to kill its listener"
}

test_residual_sample_that_ignores_sigterm_is_killed() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    spawn_stubborn "python -m samples.start_agents_server"
    printf 'LISTEN 0 4096 127.0.0.1:8899 0.0.0.0:* users:(("python",pid=%s,fd=7))\n' \
        "${SPAWNED_PID}" > "${CASE_DIR}/ss-pids.txt"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "did not stop on SIGTERM; sending SIGKILL"
}

# =============================================================================
# more database and service-manager details
# =============================================================================

test_db_media_of_the_host_architecture_is_refused_on_another_host() {
    base_stubs
    stub_python
    stub uname <<'EOF'
echo aarch64
EOF
    local stage tarball top="registry-center-1.0.2-linux"
    stage="${CASE_DIR}/stage-arm64db"
    mkdir -p "${stage}/${top}/vendor/wheels"
    printf 'flask\n' > "${stage}/${top}/requirements.txt"
    : > "${stage}/${top}/vendor/wheels/pkg-1.0-cp312-cp312-linux_aarch64.whl"
    mkdir -p "$(work_path dist)"
    tarball="$(work_path "dist/${top}.tar.gz")"
    tar -czf "${tarball}" -C "${stage}" "${top}"
    sha256sum "${tarball}" > "${tarball}.sha256"
    make_db_media openan-db-postgresql15 > /dev/null
    mv "$(work_path dist/openan-db-postgresql15-1.0.0-linux.tar.gz)" \
        "$(work_path dist/openan-db-postgresql15-1.0.0-linux-x86_64.tar.gz)"
    mv "$(work_path dist/openan-db-postgresql15-1.0.0-linux.tar.gz.sha256)" \
        "$(work_path dist/openan-db-postgresql15-1.0.0-linux-x86_64.tar.gz.sha256)"
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "DB media architecture mismatch"
}

test_ldd_success_is_recorded() {
    cheap
    stub_python
    stub ldd <<'EOF'
case "${1:-}" in
    --version) echo "ldd (Ubuntu GLIBC 2.35-0ubuntu3) 2.35"; exit 0 ;;
esac
echo "linux-vdso.so.1 => (0x00007ffd)"
exit 0
EOF
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_output_contains "DB shared-library/glibc precheck passed"
}

test_mysql_inner_archive_is_extracted() {
    trap cleanup_procs EXIT
    deep_world
    stub_ldd
    spawn_mysqld
    local stage inner_name="mysql-8.4.0-linux-glibc2.28-x86_64-minimal"
    stage="${CASE_DIR}/stage-inner"
    rm -rf "${stage}"
    mkdir -p "${stage}/outer"
    make_mysql_runtime "${stage}/inner/${inner_name}"
    mkdir -p "${stage}/outer"
    tar -czf "${stage}/outer/${inner_name}.tar.xz" -C "${stage}/inner" "${inner_name}"
    ( cd "${stage}/outer" && sha256sum "${inner_name}.tar.xz" > "${inner_name}.tar.xz.sha256" )
    tar -czf "$(work_path dist/openan-db-mysql8.4-1.0.0-linux.tar.gz)" \
        -C "${stage}/outer" .
    sha256sum "$(work_path dist/openan-db-mysql8.4-1.0.0-linux.tar.gz)" \
        > "$(work_path dist/openan-db-mysql8.4-1.0.0-linux.tar.gz.sha256)"
    stub xz <<'EOF'
exit 0
EOF
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_TYPE=mysql
DATABASE_INTERNAL=true
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "glibc 2.35 satisfies media baseline 2.28"
    assert_output_contains "Extracted verified official MySQL runtime"
    assert_output_contains "offline mysqld 127.0.0.1:3306"
}

test_mysql_socket_never_becomes_ready() {
    trap cleanup_procs EXIT
    fast_world
    stub_ldd
    spawn_mysqld
    make_db_media openan-db-mysql8.4 > /dev/null
    make_mysql_runtime
    printf '#!/usr/bin/env bash\nexit 1\n' > "$(work_path .openan/db/mysql/bin/mysqladmin)"
    chmod +x "$(work_path .openan/db/mysql/bin/mysqladmin)"
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_TYPE=mysql
DATABASE_INTERNAL=true
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "MySQL socket did not become ready"
}

test_mysql_never_provides_a_live_pid() {
    trap cleanup_procs EXIT
    fast_world
    stub_ldd
    spawn_mysqld
    make_db_media openan-db-mysql8.4 > /dev/null
    make_mysql_runtime
    cat > "$(work_path .openan/db/mysql/bin/mysqld)" <<'EOF'
#!/usr/bin/env bash
case " $* " in
    *--version*)
        echo "mysqld  Ver 8.4.0 for Linux on x86_64 (MySQL Community Server - GPL)"
        exit 0 ;;
esac
exit 0
EOF
    chmod +x "$(work_path .openan/db/mysql/bin/mysqld)"
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_TYPE=mysql
DATABASE_INTERNAL=true
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "MySQL did not provide a live numeric PID"
}

test_retained_mysql_data_reuses_the_root_password() {
    trap cleanup_procs EXIT
    fast_world
    stub_ldd
    spawn_mysqld
    make_db_media openan-db-mysql8.4 > /dev/null
    make_mysql_runtime
    mkdir -p "$(work_path .openan/db/data/mysql)"
    printf 'retained\n' > "$(work_path .openan/db/data/mysql/ibdata1)"
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_TYPE=mysql
DATABASE_INTERNAL=true
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Database data existed:  true"
}

test_rollback_stops_the_bundled_database() {
    trap cleanup_procs EXIT
    fast_world
    stub_nonroot
    stub_ldd
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_INTERNAL=true
EOF
    : > "${CASE_DIR}/fail-schema"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "Stopped the bundled postgresql database"
    assert_output_contains "Removed the data directory"
}

test_rollback_keeps_a_retained_data_directory() {
    trap cleanup_procs EXIT
    fast_world
    stub_nonroot
    stub_ldd
    make_db_media openan-db-postgresql15 > /dev/null
    make_postgresql_runtime
    mkdir -p "$(work_path .openan/db/data/postgresql)"
    printf 'retained\n' > "$(work_path .openan/db/data/postgresql/PG_VERSION)"
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_INTERNAL=true
EOF
    : > "${CASE_DIR}/fail-schema"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "it existed before this run"
}

test_systemd_units_need_root_and_sudo() {
    trap cleanup_procs EXIT
    deep_world
    stub_nonroot
    sysbin_hide sudo
    mkdir -p /run/systemd/system
    : > "${CASE_DIR}/made-systemd"
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) echo "systemd 249 (249.11)"; exit 0 ;;
    is-active) exit 1 ;;
    show) echo 4242; exit 0 ;;
    *) exit 0 ;;
esac
EOF
    write_config <<'EOF'
PUBLIC_PORT=8443
PUBLIC_ENABLE_HTTPS=false
DATABASE_INTERNAL=false
DB_HOST=127.0.0.1
REGISTRY_DB_PASSWORD=RegDbPass123
INTEGRATION_TOKEN_HMAC_KEY=IntegrationHmac123
INTEGRATION_FINGERPRINT_KEY=IntegrationFp123
REGISTRY_ACCESS_TOKEN=RegistryToken123
EOF
    run_script "${SCRIPT}" --reg
    assert_exit 0
    assert_output_contains "Installing systemd units needs root and sudo is unavailable"
}

test_systemd_unit_waits_for_a_busy_port() {
    trap cleanup_procs EXIT
    fast_world
    mkdir -p /run/systemd/system /etc/systemd/system
    : > "${CASE_DIR}/made-systemd"
    printf '[Unit]\n' > /etc/systemd/system/openan-registry-center.service
    stub systemctl <<'EOF'
case "${1:-}" in
    --version) echo "systemd 249 (249.11)"; exit 0 ;;
    is-active) exit 0 ;;
    show) echo 4242; exit 0 ;;
    *) exit 0 ;;
esac
EOF
    external_sql_config
    printf 'LISTEN 0 4096 127.0.0.1:5000 0.0.0.0:* users:(("openan",pid=1,fd=7))\n' \
        > "${CASE_DIR}/ss-pids.txt"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "[STOP] Stopping openan-registry-center.service"
    assert_output_contains "registry-center port 5000 is occupied"
}

test_orchestration_pip_failure_stops_the_run() {
    trap cleanup_procs EXIT
    orc_world
    orc_external_config
    : > "${CASE_DIR}/fail-pip"
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_output_contains "Error: Failed to install dependencies."
}

test_orchestration_private_env_is_rendered() {
    trap cleanup_procs EXIT
    orc_world
    orc_external_config
    printf 'RETRIEVAL_VECTOR_ENABLED=true\n' > "$(work_path private.env)"
    printf 'ORCH_RUNTIME_ENV_FILE=private.env\n' >> "$(work_path config.env)"
    run_script "${SCRIPT}" --orc
    assert_exit 0
    assert_file_contains \
        "$(work_path orchestration-center-1.0.2-linux/etc/conf/openan-runtime.env)" \
        "RETRIEVAL_VECTOR_ENABLED=true"
}

test_selinux_summary_is_printed() {
    trap cleanup_procs EXIT
    deep_world
    stub_noop dnf
    stub getenforce <<'EOF'
echo Enforcing
EOF
    stub setsebool <<'EOF'
exit 0
EOF
    external_sql_config
    run_script "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "SELinux:                httpd_can_network_connect=on (persistent)"
}

test_external_registry_url_without_a_port() {
    trap cleanup_procs EXIT
    orc_world
    orc_external_config
    sed -i 's|^AGENT_REGISTRY_URL=.*|AGENT_REGISTRY_URL=http://127.0.0.1|' \
        "$(work_path config.env)"
    run_script "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "External registry-center answered /health"
}

test_external_registry_url_with_an_ipv6_literal() {
    trap cleanup_procs EXIT
    orc_world
    orc_external_config
    sed -i 's|^AGENT_REGISTRY_URL=.*|AGENT_REGISTRY_URL=http://[::1]:5000|' \
        "$(work_path config.env)"
    run_script "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "External registry-center answered /health"
}

test_external_registry_url_with_a_bare_ipv6_literal() {
    trap cleanup_procs EXIT
    orc_world
    orc_external_config
    sed -i 's|^AGENT_REGISTRY_URL=.*|AGENT_REGISTRY_URL=http://[::1]|' \
        "$(work_path config.env)"
    run_script "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "External registry-center answered /health"
}

test_operator_certificate_with_an_unsupported_key_algorithm() {
    trap cleanup_procs EXIT
    deep_world
    external_sql_config
    mkdir -p "$(work_path reg-tls)"
    openssl genpkey -algorithm ED25519 -out "$(work_path reg-tls/server_key.pem)" >/dev/null 2>&1
    openssl req -x509 -days 365 \
        -key "$(work_path reg-tls/server_key.pem)" \
        -out "$(work_path reg-tls/server.cer)" \
        -subj "/CN=registry-center" \
        -addext "subjectAltName=DNS:registry-center,DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1
    cp "$(work_path reg-tls/server.cer)" "$(work_path reg-tls/trust.cer)"
    printf 'BundlePass123\n' > "$(work_path reg-tls/cert_pwd)"
    printf 'REGISTRY_ENABLE_HTTPS=true\nREGISTRY_TLS_DIR=reg-tls\n' \
        >> "$(work_path config.env)"
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "uses a key algorithm the services do not accept"
}

test_operator_registry_client_material_without_a_password_file() {
    trap cleanup_procs EXIT
    deep_world
    make_tls_bundle "$(work_path reg-tls)" registry-center
    make_client_certificate "$(work_path reg-tls)" probe-client
    make_tls_bundle "$(work_path reg-client-tls)" registry-center
    make_client_certificate "$(work_path reg-client-tls)" client
    cp "$(work_path reg-client-tls)/client.key" "$(work_path reg-client-tls)/client_key.pem"
    rm -f "$(work_path reg-client-tls)/cert_pwd"
    external_sql_config
    cat >> "$(work_path config.env)" <<'EOF'
REGISTRY_ENABLE_HTTPS=true
REGISTRY_VERIFY_CLIENT=true
REGISTRY_TLS_DIR=reg-tls
REGISTRY_CLIENT_TLS_DIR=reg-client-tls
EOF
    run_script "${SCRIPT}" --reg --orc
    assert_exit 1
    assert_output_contains "orchestration-center -> registry-center TLS material ready"
}

run_tests "$@"
