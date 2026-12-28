#!/usr/bin/env bash
# =============================================================================
# binary/build/pack.sh — the offline packager.
#
# Every case runs the real script in a sandbox copy with a controlled PATH.
# The "internet" is a curl stub that serves fixture tarballs, the toolchain
# (make, readelf, compilers, xz, rsync, node, npm, python) is stubbed, and the
# pinned SHA256 values are honoured by a sha256sum stub with per-case
# overrides — no network, no real builds, no host state.
#
# pack.sh colourises its output with `echo -e`, so the assertions strip the
# ANSI sequences first (assert_plain_contains).
# =============================================================================
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/harness.sh"

SCRIPT="build/pack.sh"
WORK="build"
ESC="$(printf '\033')"

PORTAL_PIN="b43d943f45328ba8008dcb4d60d105e9e934e5737d040a6d8634986c0e04f9f5"
PG_PIN="9f47c08bb886abf66cdaf3ec871252793cf35083a6b0150e63776c5eb0ca005a"
MYSQL_X86_PIN="d466dd5cf4aea59965b9514b8eecda24cc550a765d43f8c9410868d53bf4aa93"
MYSQL_ARM_PIN="3f24752a314feec73666944423d20dc741085efb34521c47ed7a79f5e983c953"

REG_TAG="v1.2.3"
ORC_TAG="v4.5.6"

# -----------------------------------------------------------------------------
# assertions that ignore the ANSI colours of the script
# -----------------------------------------------------------------------------

strip_colors() {
    # Written to a file instead of piped: `sed | grep -q` makes grep exit on the
    # first match, sed then dies of SIGPIPE and `pipefail` turns a *found*
    # needle into a failed assertion for large output logs.
    sed -e "s/${ESC}\[[0-9;]*m//g" "${OUTPUT_LOG}" > "${CASE_DIR}/output.plain"
}

assert_plain_contains() {
    local needle="$1"
    strip_colors
    grep -Fq -- "${needle}" "${CASE_DIR}/output.plain" \
        || fail "output (colours stripped) does not contain: ${needle}"
}

assert_plain_not_contains() {
    local needle="$1"
    strip_colors
    if grep -Fq -- "${needle}" "${CASE_DIR}/output.plain"; then
        fail "output (colours stripped) unexpectedly contains: ${needle}"
    fi
}

# -----------------------------------------------------------------------------
# paths
# -----------------------------------------------------------------------------

work_path() { sandbox_path "${WORK}/$1"; }
dist_path() { work_path "dist/$1"; }

# -----------------------------------------------------------------------------
# fixtures: fake source trees, fake release archives, fake database media
# -----------------------------------------------------------------------------

make_fixtures() {
    local fx="${CASE_DIR}/fixtures"
    local src="${CASE_DIR}/fxsrc"
    rm -rf "${fx}" "${src}"
    mkdir -p "${fx}" "${src}"

    # --- registry-center source tree -------------------------------------
    local reg="${src}/registry-center-1.2.3"
    mkdir -p "${reg}/agent_registry" "${reg}/common" "${reg}/etc/conf" \
             "${reg}/bin" "${reg}/__pycache__"
    echo "flask==3.0.0" > "${reg}/requirements.txt"
    echo "# registry" > "${reg}/agent_registry/__init__.py"
    echo "# common" > "${reg}/common/config.py"
    echo "port=5000" > "${reg}/etc/conf/server.conf"
    echo "#!/bin/sh" > "${reg}/bin/package_offline.sh"
    echo "#!/bin/sh" > "${reg}/bin/start.sh"
    chmod +x "${reg}/bin/start.sh"
    echo junk > "${reg}/__pycache__/server.cpython-312.pyc"
    echo junk > "${reg}/stale.pyc"
    tar -czf "${fx}/registry-source.tar.gz" -C "${src}" registry-center-1.2.3

    # --- orchestration-center source tree --------------------------------
    local orc="${src}/orchestration-center-4.5.6"
    mkdir -p "${orc}/bin" "${orc}/etc/conf" "${orc}/workflow-designer" \
             "${orc}/.git" "${orc}/__pycache__" "${orc}/node_modules/x" \
             "${orc}/.venv" "${orc}/venv" "${orc}/.pytest_cache" \
             "${orc}/.ruff_cache" "${orc}/.mypy_cache" "${orc}/log" "${orc}/run"
    echo "flask==3.0.0" > "${orc}/requirements.txt"
    echo "#!/bin/sh" > "${orc}/bin/start.sh"
    echo "#!/bin/sh" > "${orc}/bin/stop.sh"
    chmod +x "${orc}/bin/start.sh" "${orc}/bin/stop.sh"
    echo "port=5001" > "${orc}/etc/conf/server.conf"
    echo '{"name":"workflow-designer"}' > "${orc}/workflow-designer/package.json"
    echo "ref: refs/heads/main" > "${orc}/.git/config"
    echo junk > "${orc}/__pycache__/app.cpython-312.pyc"
    echo junk > "${orc}/app.pyc"
    echo "module.exports={}" > "${orc}/node_modules/x/index.js"
    echo "home = /usr" > "${orc}/.venv/pyvenv.cfg"
    echo "home = /usr" > "${orc}/venv/pyvenv.cfg"
    echo cache > "${orc}/.pytest_cache/CACHEDIR.TAG"
    echo cache > "${orc}/.ruff_cache/CACHEDIR.TAG"
    echo cache > "${orc}/.mypy_cache/CACHEDIR.TAG"
    echo old > "${orc}/log/old.log"
    echo 123 > "${orc}/run/old.pid"
    echo old > "${orc}/some.log"
    tar -czf "${fx}/orchestration-source.tar.gz" -C "${src}" orchestration-center-4.5.6

    # --- openan-portal release archives ---------------------------------
    mkdir -p "${src}/portal/assets" "${src}/portal/plugins"
    echo "<html>" > "${src}/portal/index.html"
    echo js > "${src}/portal/assets/app.js"
    echo "{}" > "${src}/portal/plugins/plugin.json"
    tar -czf "${fx}/portal-release.tar.gz" -C "${src}/portal" index.html assets plugins

    mkdir -p "${src}/portal-noindex/assets" "${src}/portal-noindex/plugins"
    echo js > "${src}/portal-noindex/assets/app.js"
    echo "{}" > "${src}/portal-noindex/plugins/plugin.json"
    tar -czf "${fx}/portal-noindex.tar.gz" -C "${src}/portal-noindex" assets plugins

    mkdir -p "${src}/portal-noplugins/assets"
    echo "<html>" > "${src}/portal-noplugins/index.html"
    echo js > "${src}/portal-noplugins/assets/app.js"
    tar -czf "${fx}/portal-noplugins.tar.gz" -C "${src}/portal-noplugins" index.html assets

    mkdir -p "${src}/portal-noassets/plugins"
    echo "<html>" > "${src}/portal-noassets/index.html"
    echo "{}" > "${src}/portal-noassets/plugins/plugin.json"
    tar -czf "${fx}/portal-noassets.tar.gz" -C "${src}/portal-noassets" index.html plugins

    # --- PostgreSQL source archive --------------------------------------
    local pg="${src}/postgresql-15.20"
    mkdir -p "${pg}/src/timezone"
    cat > "${pg}/configure" <<'EOS'
#!/usr/bin/env bash
for a in "$@"; do
    case "$a" in
        --prefix=*) printf '%s\n' "${a#--prefix=}" > ./.prefix ;;
    esac
done
exit 0
EOS
    chmod +x "${pg}/configure"
    printf '#!/bin/sh\nexit 0\n' > "${pg}/src/timezone/zic"
    chmod +x "${pg}/src/timezone/zic"
    echo "PostgreSQL 15.20" > "${pg}/README"
    tar -czf "${fx}/pg-source.tar.gz" -C "${src}" postgresql-15.20

    # --- official MySQL minimal archives (plain tar; the xz stub is a
    #     pass-through, see make_xz_stub) --------------------------------
    local arch top
    for arch in x86_64 aarch64; do
        top="mysql-8.4.0-linux-glibc2.17-${arch}-minimal"
        mkdir -p "${src}/${top}/bin" "${src}/${top}/lib"
        printf '#!/bin/sh\nexit 0\n' > "${src}/${top}/bin/mysqld"
        printf '#!/bin/sh\nexit 0\n' > "${src}/${top}/bin/mysql"
        printf '#!/bin/sh\nexit 0\n' > "${src}/${top}/bin/mysqladmin"
        chmod +x "${src}/${top}/bin/mysqld" "${src}/${top}/bin/mysql" \
                 "${src}/${top}/bin/mysqladmin"
        echo lib > "${src}/${top}/lib/libmysqlclient.so.21"
        tar -cf "${fx}/mysql-${arch}.tar" -C "${src}" "${top}"
    done

    mkdir -p "${src}/mysql-partial/bin"
    printf '#!/bin/sh\nexit 0\n' > "${src}/mysql-partial/bin/mysqld"
    printf '#!/bin/sh\nexit 0\n' > "${src}/mysql-partial/bin/mysql"
    chmod +x "${src}/mysql-partial/bin/mysqld" "${src}/mysql-partial/bin/mysql"
    tar -cf "${fx}/mysql-x86_64-partial.tar" -C "${src}" mysql-partial

    # --- npm cache ------------------------------------------------------
    mkdir -p "${CASE_DIR}/npm-cache/_cacache"
    echo "{}" > "${CASE_DIR}/npm-cache/_cacache/index.json"
}

# -----------------------------------------------------------------------------
# stubs
# -----------------------------------------------------------------------------

# build_curl_stub [portal-fixture] [mysql-x86-fixture] — the whole "internet".
build_curl_stub() {
    local portal_fixture="${1:-portal-release.tar.gz}"
    local mysql_x86_fixture="${2:-mysql-x86_64.tar}"
    {
        printf 'FIXTURES=%s\n' "${CASE_DIR}/fixtures"
        printf 'PRE=%s\n' "${CASE_DIR}/curl-pre.sh"
        printf 'PORTAL_FIXTURE=%s\n' "${portal_fixture}"
        printf 'MYSQL_X86_FIXTURE=%s\n' "${mysql_x86_fixture}"
        printf 'REG_TAG=%s\n' "${REG_TAG}"
        printf 'ORC_TAG=%s\n' "${ORC_TAG}"
        cat <<'EOS'
url=""
out=""
while [ $# -gt 0 ]; do
    case "$1" in
        --help)
            printf '    --retry-all-errors\n'
            exit 0
            ;;
        -o)
            out="$2"
            shift 2
            ;;
        --retry|--retry-delay|--retry-max-time|--connect-timeout|--max-time)
            shift 2
            ;;
        -*)
            shift
            ;;
        *)
            url="$1"
            shift
            ;;
    esac
done
[ -n "${url}" ] || exit 22
if [ -f "${PRE}" ]; then
    . "${PRE}"
fi
case "${url}" in
    *api.github.com/repos/project-openan/registry-center/releases/latest)
        printf '{"tag_name": "%s"}\n' "${REG_TAG}"
        ;;
    *api.github.com/repos/project-openan/orchestration-center/releases/latest)
        printf '{"tag_name": "%s"}\n' "${ORC_TAG}"
        ;;
    *registry-center/archive/refs/tags/*)
        [ -n "${out}" ] || exit 22
        cp "${FIXTURES}/registry-source.tar.gz" "${out}"
        ;;
    *orchestration-center/archive/refs/tags/*)
        [ -n "${out}" ] || exit 22
        cp "${FIXTURES}/orchestration-source.tar.gz" "${out}"
        ;;
    *openan-portal/releases/download/*)
        [ -n "${out}" ] || exit 22
        cp "${FIXTURES}/${PORTAL_FIXTURE}" "${out}"
        ;;
    *ftp.postgresql.org/pub/source/*)
        [ -n "${out}" ] || exit 22
        cp "${FIXTURES}/pg-source.tar.gz" "${out}"
        ;;
    *cdn.mysql.com/Downloads/MySQL-8.4/*x86_64*)
        [ -n "${out}" ] || exit 22
        cp "${FIXTURES}/${MYSQL_X86_FIXTURE}" "${out}"
        ;;
    *cdn.mysql.com/Downloads/MySQL-8.4/*aarch64*)
        [ -n "${out}" ] || exit 22
        cp "${FIXTURES}/mysql-aarch64.tar" "${out}"
        ;;
    *)
        echo "curl-stub: unknown url ${url}" >&2
        exit 22
        ;;
esac
exit 0
EOS
    } > "${CASE_DIR}/curl.body"
    stub curl < "${CASE_DIR}/curl.body"
}

# curl_pre <case-pattern> <exit-code> — make matching downloads misbehave.
curl_pre() {
    {
        printf 'case "${url}" in\n'
        printf '    %s) echo "curl: simulated failure" >&2; exit %s ;;\n' "$1" "$2"
        printf 'esac\n'
    } > "${CASE_DIR}/curl-pre.sh"
}

# curl_pre_ok_silently <case-pattern> — a download that reports success but
# writes nothing, so verify_sha256 finds no media.
curl_pre_ok_silently() {
    {
        printf 'case "${url}" in\n'
        printf '    %s) exit 0 ;;\n' "$1"
        printf 'esac\n'
    } > "${CASE_DIR}/curl-pre.sh"
}

# sha_override <path-pattern> <digest|FAIL>
sha_override() {
    printf '%s|%s\n' "$1" "$2" >> "${CASE_DIR}/sha-overrides"
}

build_sha_stub() {
    local real
    real="$(command -v sha256sum)"
    {
        printf 'OVERRIDES=%s\n' "${CASE_DIR}/sha-overrides"
        printf 'REAL_SHA=%s\n' "${real}"
        cat <<'EOS'
file=""
for a in "$@"; do
    case "$a" in
        -*) ;;
        *) file="$a" ;;
    esac
done
if [ -f "${OVERRIDES}" ]; then
    while IFS='|' read -r pattern digest; do
        [ -n "${pattern:-}" ] || continue
        case "${file}" in
            *"${pattern}"*)
                if [ "${digest}" = "FAIL" ]; then
                    echo "sha256sum: simulated failure" >&2
                    exit 1
                fi
                printf '%s  %s\n' "${digest}" "${file}"
                exit 0
                ;;
        esac
    done < "${OVERRIDES}"
fi
exec "${REAL_SHA}" "$@"
EOS
    } > "${CASE_DIR}/sha.body"
    stub sha256sum < "${CASE_DIR}/sha.body"
}

# make_pip_stub [ok|no-wheels|fail-download]
make_pip_stub() {
    local mode="${1:-ok}"
    cat > "${CASE_DIR}/pip-stub" <<EOF
#!/usr/bin/env bash
MODE="${mode}"
dest=""
prev=""
for a in "\$@"; do
    case "\$a" in
        --dest) prev="dest" ;;
        -*) prev="" ;;
        *)
            if [ "\$prev" = "dest" ]; then
                dest="\$a"
                prev=""
            fi
            ;;
    esac
done
case "\${1:-}" in
    install)
        exit 0
        ;;
    download)
        if [ "\$MODE" = "fail-download" ]; then
            echo "pip: simulated download failure" >&2
            exit 1
        fi
        [ -n "\$dest" ] || exit 1
        mkdir -p "\$dest"
        if [ "\$MODE" = "no-wheels" ]; then
            echo "pip: simulated empty download"
            exit 0
        fi
        printf 'wheel\n' > "\$dest/flake8-7.0-py3-none-any.whl"
        printf 'wheel\n' > "\$dest/numpy-1.26-cp312-cp312-manylinux_2_17_x86_64.whl"
        printf 'wheel\n' > "\$dest/numpy-1.26-cp312-cp312-manylinux_2_17_aarch64.whl"
        echo "pip download: simulated"
        exit 0
        ;;
esac
exit 0
EOF
    chmod +x "${CASE_DIR}/pip-stub"
}

# make_python_stub <name> <version>
make_python_stub() {
    local name="$1" version="$2"
    stub "${name}" <<EOF
case "\${1:-}" in
    -c) printf '%s\n' "${version}" ;;
    --version) printf 'Python ${version}\n' ;;
    -m)
        if [ "\${2:-}" = "venv" ]; then
            mkdir -p "\$3/bin"
            cp "${CASE_DIR}/pip-stub" "\$3/bin/pip"
            chmod +x "\$3/bin/pip"
        fi
        ;;
esac
exit 0
EOF
}

make_node_stub() {
    stub node <<'EOS'
case "${1:-}" in
    --version) printf 'v20.19.0\n' ;;
esac
exit 0
EOS
}

# make_npm_stub <cache-dir>
make_npm_stub() {
    local cache="$1"
    stub npm <<EOF
case "\${1:-}" in
    --version) printf '10.8.2\n' ;;
    install) exit 0 ;;
    cache) exit 0 ;;
    config) printf '%s\n' "${cache}" ;;
esac
exit 0
EOF
}

stub_rsync() {
    stub rsync <<'EOS'
src=""
dst=""
for a in "$@"; do
    case "$a" in
        -*) ;;
        *)
            if [ -z "${src}" ]; then src="$a"; else dst="$a"; fi
            ;;
    esac
done
[ -n "${src}" ] && [ -n "${dst}" ] || exit 1
mkdir -p "${dst}"
cp -a "${src%/}/." "${dst}/" 2>/dev/null || true
exit 0
EOS
}

# make_xz_stub [ok|test-fail] — a pass-through "xz": -t always succeeds (or
# fails on request) and compression/decompression is a plain copy, so the
# fixtures can be uncompressed tar files.
make_xz_stub() {
    local mode="${1:-ok}"
    stub xz <<EOF
MODE="${mode}"
file=""
for a in "\$@"; do
    case "\$a" in
        -t|--test)
            if [ "\$MODE" = "test-fail" ]; then
                echo "xz: simulated corruption" >&2
                exit 1
            fi
            exit 0
            ;;
        --version) printf 'xz (XZ Utils) 5.2.5\n'; exit 0 ;;
        -*) ;;
        *) file="\$a" ;;
    esac
done
if [ -n "\$file" ]; then cat "\$file"; else cat; fi
EOF
}

# make_make_stub [ok|bsd|skip-psql]
make_make_stub() {
    local mode="${1:-ok}"
    stub make <<EOF
MODE="${mode}"
if [ "\${1:-}" = "--version" ]; then
    if [ "\$MODE" = "bsd" ]; then
        printf 'BSD Make 1.0\n'
        exit 0
    fi
    printf 'GNU Make 4.3\n'
    exit 0
fi
if [ "\${1:-}" = "install" ]; then
    pfx="\$(cat ./.prefix 2>/dev/null || true)"
    [ -n "\$pfx" ] || exit 1
    mkdir -p "\$pfx/bin" "\$pfx/lib"
    for b in postgres initdb pg_ctl psql; do
        if [ "\$MODE" = "skip-psql" ] && [ "\$b" = "psql" ]; then
            continue
        fi
        printf '#!/bin/sh\nexit 0\n' > "\$pfx/bin/\$b"
        chmod +x "\$pfx/bin/\$b"
    done
    printf 'lib\n' > "\$pfx/lib/libpg.so.1"
    exit 0
fi
exit 0
EOF
}

# make_readelf_stub [ok|header-fail|unknown-machine|no-symbols]
make_readelf_stub() {
    local mode="${1:-ok}"
    stub readelf <<EOF
MODE="${mode}"
if [ "\${1:-}" = "-h" ]; then
    if [ "\$MODE" = "header-fail" ]; then
        echo "readelf: simulated failure" >&2
        exit 1
    fi
    if [ "\$MODE" = "unknown-machine" ]; then
        printf '  Machine:                           Unknown\n'
        exit 0
    fi
    case "\${2:-}" in
        *x86_64*) printf '  Machine:                           Advanced Micro Devices X86-64\n' ;;
        *aarch64*) printf '  Machine:                           AArch64\n' ;;
        *) printf '  Machine:                           Unknown\n' ;;
    esac
    exit 0
fi
if [ "\${1:-}" = "--version-info" ]; then
    if [ "\$MODE" = "no-symbols" ]; then
        exit 0
    fi
    printf '  Version needs: GLIBC_2.17\n'
    printf '  Version needs: GLIBC_2.34\n'
    exit 0
fi
exit 0
EOF
}

# make_compiler_stub <name> <triplet> [fail]
make_compiler_stub() {
    local name="$1" triplet="$2" fail="${3:-no}"
    stub "${name}" <<EOF
if [ "\${1:-}" = "-dumpmachine" ]; then
    if [ "${fail}" = "yes" ]; then
        echo "${name}: simulated failure" >&2
        exit 1
    fi
    printf '%s\n' "${triplet}"
    exit 0
fi
exit 0
EOF
}

# make_uname_stub <arch>
make_uname_stub() {
    local arch="$1"
    local real
    real="$(command -v uname)"
    stub uname <<EOF
if [ "\${1:-}" = "-m" ]; then
    printf '%s\n' "${arch}"
    exit 0
fi
exec "${real}" "\$@"
EOF
}

# stub_mktemp_fail <case-pattern>
stub_mktemp_fail() {
    local pattern="$1"
    local real
    real="$(command -v mktemp)"
    stub mktemp <<EOF
for a in "\$@"; do
    case "\$a" in
        ${pattern})
            echo "mktemp: simulated failure" >&2
            exit 1
            ;;
    esac
done
exec "${real}" "\$@"
EOF
}

stub_tar_fail_on_incomplete() {
    local real
    real="$(command -v tar)"
    stub tar <<EOF
for a in "\$@"; do
    case "\$a" in
        *.incomplete.*)
            echo "tar: simulated failure" >&2
            exit 1
            ;;
    esac
done
exec "${real}" "\$@"
EOF
}

stub_tar_empty_on_create() {
    local real
    real="$(command -v tar)"
    stub tar <<EOF
mode=""
for a in "\$@"; do
    case "\$a" in
        -cz|-cJ) mode="create" ;;
    esac
done
if [ "\$mode" = "create" ]; then
    for a in "\$@"; do
        case "\$a" in
            *.incomplete.*) : > "\$a"; exit 0 ;;
        esac
    done
fi
exec "${real}" "\$@"
EOF
}

stub_find_fail_on_printf() {
    local real
    real="$(command -v find)"
    stub find <<EOF
for a in "\$@"; do
    case "\$a" in
        -printf)
            echo "find: simulated failure" >&2
            exit 1
            ;;
    esac
done
exec "${real}" "\$@"
EOF
}

# -----------------------------------------------------------------------------
# composite setups
# -----------------------------------------------------------------------------

# setup_base — fixtures, the curl "internet" and the sha256sum overrides.
setup_base() {
    make_fixtures
    build_curl_stub
    build_sha_stub
}

# hide_command <name> — make a command unavailable, stub *and* sysbin link.
hide_command() {
    rm -f "${STUB_DIR}/$1"
    sysbin_hide "$1"
}

# setup_python_stack [pip-mode] — a usable Python 3.12 with a packaging venv.
setup_python_stack() {
    make_pip_stub "${1:-ok}"
    make_python_stub python3.12 3.12
}

# setup_node_stack [cache-dir]
setup_node_stack() {
    make_node_stub
    make_npm_stub "${1:-${CASE_DIR}/npm-cache}"
}

# setup_pg_stack [make-mode] [readelf-mode] — the dual-architecture toolchain
# for the aarch64 CI host the reference container runs on.
setup_pg_stack() {
    make_make_stub "${1:-ok}"
    make_readelf_stub "${2:-ok}"
    make_compiler_stub cc aarch64-linux-gnu
    make_compiler_stub x86_64-linux-gnu-gcc x86_64-linux-gnu
    sha_override "postgresql-15.20.tar.gz" "${PG_PIN}"
}

setup_mysql_stack() {
    make_xz_stub "${1:-ok}"
    sha_override "x86_64-minimal.tar.xz" "${MYSQL_X86_PIN}"
    sha_override "aarch64-minimal.tar.xz" "${MYSQL_ARM_PIN}"
}

setup_portal_stack() {
    sha_override "openan-portal-dist-1.0.0.release.tar.gz" "${PORTAL_PIN}"
}

# -----------------------------------------------------------------------------
# argument handling and component selection
# -----------------------------------------------------------------------------

test_buildpack_help_prints_usage_and_exits_zero() {
    setup_base
    run_script "${SCRIPT}" --help
    assert_exit 0
    assert_output_contains "Usage: pack.sh [OPTIONS]"
    assert_output_contains "--reg-version <tag>"
}

test_buildpack_short_help_flag() {
    setup_base
    run_script "${SCRIPT}" -h
    assert_exit 0
    assert_output_contains "Show this help message and exit"
}

test_buildpack_unknown_option_is_rejected() {
    setup_base
    run_script "${SCRIPT}" --bogus
    assert_exit 1
    assert_plain_contains "Error: Unknown option: --bogus"
    assert_output_contains "Usage: pack.sh [OPTIONS]"
}

test_buildpack_reg_version_requires_a_tag() {
    setup_base
    run_script "${SCRIPT}" --reg-version
    assert_exit 1
    assert_plain_contains "Error: --reg-version requires a source tag."
}

test_buildpack_orc_version_requires_a_tag() {
    setup_base
    run_script "${SCRIPT}" --orc-version
    assert_exit 1
    assert_plain_contains "Error: --orc-version requires a source tag."
}

test_buildpack_portal_version_requires_a_tag() {
    setup_base
    run_script "${SCRIPT}" --portal-version
    assert_exit 1
    assert_plain_contains "Error: --portal-version requires a release tag."
}

test_buildpack_db_requires_a_flavor() {
    setup_base
    run_script "${SCRIPT}" --db
    assert_exit 1
    assert_plain_contains "Error: --db requires postgresql, mysql or both."
}

test_buildpack_invalid_db_flavor_is_rejected() {
    setup_base
    run_script "${SCRIPT}" --db oracle
    assert_exit 1
    assert_plain_contains "Error: Invalid --db flavor: oracle (expected postgresql, mysql or both)."
}

# The component selection is only observable through the mode banner, so these
# cases stop at the first prerequisite that is deliberately missing.

test_buildpack_no_flags_selects_every_component() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}"
    assert_exit 1
    assert_plain_contains "registry-center:       true"
    assert_plain_contains "orchestration-center:  true"
    assert_plain_contains "portal:                true"
    assert_plain_contains "postgresql:            true"
    assert_plain_contains "mysql:                 true"
}

test_buildpack_reg_flag_selects_registry_only() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_plain_contains "registry-center:       true"
    assert_plain_contains "orchestration-center:  false"
    assert_plain_contains "portal:                false"
    assert_plain_contains "postgresql:            false"
    assert_plain_contains "mysql:                 false"
}

test_buildpack_orc_flag_selects_orchestration_and_portal() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_plain_contains "registry-center:       false"
    assert_plain_contains "orchestration-center:  true"
    assert_plain_contains "portal:                true"
    assert_plain_contains "postgresql:            false"
}

test_buildpack_portal_flag_selects_portal_only() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "registry-center:       false"
    assert_plain_contains "orchestration-center:  false"
    assert_plain_contains "portal:                true"
    assert_plain_contains "postgresql:            false"
    assert_plain_contains "mysql:                 false"
}

test_buildpack_db_postgresql_selects_postgresql_only() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "postgresql:            true"
    assert_plain_contains "mysql:                 false"
    assert_plain_contains "registry-center:       false"
}

test_buildpack_db_mysql_selects_mysql_only() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}" --db mysql
    assert_exit 1
    assert_plain_contains "postgresql:            false"
    assert_plain_contains "mysql:                 true"
}

test_buildpack_db_both_selects_both_flavors() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}" --db both
    assert_exit 1
    assert_plain_contains "postgresql:            true"
    assert_plain_contains "mysql:                 true"
}

test_buildpack_reg_and_db_mysql_combination() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}" --reg --db mysql
    assert_exit 1
    assert_plain_contains "registry-center:       true"
    assert_plain_contains "orchestration-center:  false"
    assert_plain_contains "postgresql:            false"
    assert_plain_contains "mysql:                 true"
}

test_buildpack_reg_version_flag_selects_registry() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}" --reg-version v9.9.9
    assert_exit 1
    assert_plain_contains "registry-center:       true"
    assert_plain_contains "registry-center:       v9.9.9 (flag)"
    assert_plain_contains "orchestration-center:  false"
}

test_buildpack_orc_version_flag_selects_orchestration_and_portal() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}" --orc-version v1.1.0
    assert_exit 1
    assert_plain_contains "orchestration-center:  true"
    assert_plain_contains "orchestration-center:  v1.1.0 (flag)"
    assert_plain_contains "portal:                true"
    assert_plain_contains "registry-center:       false"
}

test_buildpack_portal_version_flag_selects_portal() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}" --portal-version v1.0.0
    assert_exit 1
    assert_plain_contains "portal:                true"
    assert_plain_contains "portal:                v1.0.0 (flag)"
    assert_plain_contains "registry-center:       false"
}

test_buildpack_plain_numeric_tag_gets_a_v_prefix() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}" --reg-version 1.2.3
    assert_exit 1
    assert_plain_contains "registry-center:       v1.2.3 (flag)"
}

test_buildpack_custom_tag_is_passed_through() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}" --orc-version nightly
    assert_exit 1
    assert_plain_contains "orchestration-center:  nightly (flag)"
}

test_buildpack_latest_tag_is_resolved_through_the_github_api() {
    setup_base
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_plain_contains "registry-center:       ${REG_TAG} (default-latest)"
    assert_plain_contains "orchestration-center:  ${ORC_TAG} (default-latest)"
}

test_buildpack_latest_tag_falls_back_when_the_api_is_unreachable() {
    setup_base
    curl_pre '*api.github.com*' 22
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_plain_contains "[WARN] Could not resolve the latest registry-center release (GitHub API unreachable); falling back to v1.0.0"
    assert_plain_contains "registry-center:       v1.0.0 (default-latest)"
}

test_buildpack_portal_tag_without_a_pin_is_refused() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}" --portal-version v2.0.0
    assert_exit 1
    assert_plain_contains "dist SHA256 pin: none: a tag without a pin is refused"
}

# -----------------------------------------------------------------------------
# prerequisites
# -----------------------------------------------------------------------------

test_buildpack_missing_curl_is_reported() {
    setup_base
    hide_command curl
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: curl not found. Required to download source code and database media."
}

test_buildpack_missing_tar_is_reported() {
    setup_base
    sysbin_hide tar
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: tar not found. Required to extract and create packages."
}

test_buildpack_missing_sha256sum_is_reported() {
    make_fixtures
    build_curl_stub
    sysbin_hide sha256sum
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: sha256sum not found. Required to verify media and checksum artifacts."
}

test_buildpack_missing_awk_is_reported() {
    setup_base
    sysbin_hide awk
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: awk not found. Required to inspect build outputs."
}

test_buildpack_missing_xz_is_reported() {
    setup_base
    run_script "${SCRIPT}" --db mysql
    assert_exit 1
    assert_plain_contains "Error: xz not found. Required to verify official MySQL archives and create the outer package."
}

test_buildpack_python_3_13_is_selected() {
    setup_base
    setup_python_stack
    make_python_stub python3.13 3.13
    run_script "${SCRIPT}" --reg
    assert_exit 0
    assert_plain_contains "Python 3.13 (python3.13)"
}

test_buildpack_python_older_than_3_12_is_rejected() {
    setup_base
    make_pip_stub
    make_python_stub python3.11 3.11
    sysbin_hide python3
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_plain_contains "Error: Python 3.12+ not found."
    assert_plain_contains "Searched: python3.13, python3.12, python3.11, python3"
}

test_buildpack_python_version_probe_failure_aborts() {
    setup_base
    make_pip_stub
    stub python3.13 <<'EOS'
case "${1:-}" in
    -c) exit 1 ;;
esac
exit 0
EOS
    run_script "${SCRIPT}" --reg
    assert_exit_nonzero
}

test_buildpack_python_check_is_skipped_for_database_only() {
    setup_base
    setup_mysql_stack
    run_script "${SCRIPT}" --db mysql
    assert_exit 0
    assert_plain_contains "Python check skipped (RC/OC not selected)."
}

test_buildpack_missing_node_is_reported() {
    setup_base
    setup_python_stack
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_plain_contains "Error: node not found. Need Node.js 20.19+."
}

test_buildpack_missing_npm_is_reported() {
    setup_base
    setup_python_stack
    make_node_stub
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_plain_contains "Error: npm not found."
}

test_buildpack_node_check_is_skipped_without_orchestration() {
    setup_base
    setup_python_stack
    run_script "${SCRIPT}" --reg
    assert_exit 0
    assert_plain_contains "Node.js/npm check skipped (orchestration-center not selected)."
}

# -----------------------------------------------------------------------------
# PostgreSQL toolchain detection
# -----------------------------------------------------------------------------

test_buildpack_missing_make_is_reported() {
    setup_base
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: make not found. Required to compile PostgreSQL."
}

test_buildpack_missing_readelf_is_reported() {
    setup_base
    make_make_stub
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: readelf not found. Required to verify PostgreSQL target architectures and glibc symbols."
}

test_buildpack_non_gnu_make_is_rejected() {
    setup_base
    make_make_stub bsd
    make_readelf_stub
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: GNU make is required to compile PostgreSQL."
}

test_buildpack_invalid_pg_jobs_is_rejected() {
    setup_base
    make_make_stub
    make_readelf_stub
    RUN_ENV=("PG_JOBS=abc")
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: PG_JOBS must be a positive integer."
}

test_buildpack_unsupported_host_architecture_is_rejected() {
    setup_base
    make_make_stub
    make_readelf_stub
    make_uname_stub riscv64
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: PostgreSQL dual-architecture builds require an x86_64 or aarch64 CI host."
}

test_buildpack_missing_compiler_is_reported() {
    setup_base
    make_make_stub
    make_readelf_stub
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: cc not found. Required to compile PostgreSQL for aarch64; install the CI toolchain or set PG_CC_AARCH64"
}

test_buildpack_compiler_dumpmachine_failure_is_reported() {
    setup_base
    make_make_stub
    make_readelf_stub
    make_compiler_stub cc aarch64-linux-gnu yes
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: Unable to determine the aarch64 compiler target with: cc -dumpmachine"
}

test_buildpack_compiler_without_a_triplet_is_reported() {
    setup_base
    make_make_stub
    make_readelf_stub
    make_compiler_stub cc ""
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: Unable to determine the aarch64 compiler target with: cc -dumpmachine"
}

test_buildpack_x86_64_compiler_target_mismatch_is_rejected() {
    setup_base
    make_make_stub
    make_readelf_stub
    make_compiler_stub cc aarch64-linux-gnu
    make_compiler_stub x86_64-linux-gnu-gcc aarch64-linux-gnu
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: PG_CC_X86_64 targets aarch64-linux-gnu, not x86_64."
}

test_buildpack_aarch64_compiler_target_mismatch_is_rejected() {
    setup_base
    make_make_stub
    make_readelf_stub
    make_uname_stub x86_64
    make_compiler_stub cc x86_64-linux-gnu
    make_compiler_stub aarch64-linux-gnu-gcc x86_64-linux-gnu
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: PG_CC_AARCH64 targets x86_64-linux-gnu, not aarch64."
}

test_buildpack_compiler_override_from_the_environment_is_used() {
    setup_base
    make_make_stub
    make_readelf_stub
    make_compiler_stub my-cross-gcc aarch64-linux-gnu
    make_compiler_stub x86_64-linux-gnu-gcc x86_64-linux-gnu
    sha_override "postgresql-15.20.tar.gz" "${PG_PIN}"
    RUN_ENV=("PG_CC_AARCH64=my-cross-gcc" "PG_CFLAGS_AARCH64=-O2")
    run_script "${SCRIPT}" --db postgresql
    assert_exit 0
    assert_plain_contains "PostgreSQL aarch64 compiler: my-cross-gcc (aarch64-linux-gnu)"
}

test_buildpack_x86_64_native_host_builds_both_architectures() {
    setup_base
    make_make_stub
    make_readelf_stub
    make_uname_stub x86_64
    make_compiler_stub cc x86_64-linux-gnu
    make_compiler_stub aarch64-linux-gnu-gcc aarch64-linux-gnu
    sha_override "postgresql-15.20.tar.gz" "${PG_PIN}"
    run_script "${SCRIPT}" --db postgresql
    assert_exit 0
    assert_plain_contains "PostgreSQL x86_64 compiler: cc (x86_64-linux-gnu)"
    assert_plain_contains "PostgreSQL aarch64 compiler: aarch64-linux-gnu-gcc (aarch64-linux-gnu)"
    assert_plain_contains "PostgreSQL x86_64 built; detected glibc floor: 2.34"
}

# -----------------------------------------------------------------------------
# packing registry-center
# -----------------------------------------------------------------------------

test_buildpack_pack_registry_builds_the_tarball() {
    setup_base
    setup_python_stack
    run_script "${SCRIPT}" --reg
    assert_exit 0
    assert_plain_contains "--- Packing registry-center ---"
    assert_plain_contains "Source downloaded and extracted"
    assert_plain_contains "Downloaded 3 wheel packages (x86_64: 1, aarch64: 1)"
    assert_plain_contains "README generated"
    assert_plain_contains "Tarball created: $(dist_path "registry-center-1.2.3-linux.tar.gz")"
    assert_file_exists "$(dist_path registry-center-1.2.3-linux.tar.gz)"
    assert_file_exists "$(dist_path registry-center-1.2.3-linux.tar.gz.sha256)"
    assert_file_exists "$(dist_path SHA256SUMS)"
    assert_plain_contains "Refreshed checksums for 1 retained delivery artifact(s)."
    assert_plain_contains "Package(s) built successfully!"
}

test_buildpack_registry_source_download_failure_aborts() {
    setup_base
    setup_python_stack
    curl_pre '*registry-center/archive/refs/tags/*' 22
    run_script "${SCRIPT}" --reg
    assert_exit 1
    assert_plain_contains "Error: Failed to download registry-center source ${REG_TAG} from:"
    assert_plain_contains "https://github.com/project-openan/registry-center/archive/refs/tags/${REG_TAG}.tar.gz"
}

# The intended "No wheel packages downloaded" diagnostic is unreachable: with
# `set -euo pipefail` the x86_count/aarch64_count pipelines (pack.sh:546-547 and
# 717-718) abort the run through `grep` before the check at 548/719 is reached.
test_buildpack_registry_without_wheels_aborts_without_a_diagnostic() {
    setup_base
    setup_python_stack no-wheels
    run_script "${SCRIPT}" --reg
    assert_exit_nonzero
    assert_plain_contains "pip: simulated empty download"
    assert_plain_not_contains "No wheel packages downloaded"
}

test_buildpack_registry_pip_download_failure_aborts() {
    setup_base
    setup_python_stack fail-download
    run_script "${SCRIPT}" --reg
    assert_exit_nonzero
    assert_plain_contains "pip: simulated download failure"
}

# -----------------------------------------------------------------------------
# packing orchestration-center
# -----------------------------------------------------------------------------

test_buildpack_pack_orchestration_with_rsync() {
    setup_base
    setup_python_stack
    setup_node_stack
    setup_portal_stack
    stub_rsync
    run_script "${SCRIPT}" --orc
    assert_exit 0
    assert_plain_contains "--- Packing orchestration-center ---"
    assert_plain_contains "Source downloaded and copied"
    assert_plain_contains "Wheels downloaded: 3 total (x86_64: 1, aarch64: 1)"
    assert_plain_contains "npm install completed (cache populated)"
    assert_plain_contains "npm cache copied to vendor/npm-cache/"
    assert_plain_contains "Scripts are executable"
    assert_plain_contains "Manifest created"
    assert_plain_contains "Tarball created: $(dist_path "orchestration-center-4.5.6-linux.tar.gz")"
    assert_plain_contains "--- Packing openan-portal v1.0.0 release ---"
    assert_file_exists "$(dist_path orchestration-center-4.5.6-linux.tar.gz)"
    assert_file_exists "$(dist_path openan-portal-dist-1.0.0.tar.gz)"
    assert_file_exists "$(dist_path SHA256SUMS)"
    assert_plain_contains "Refreshed checksums for 2 retained delivery artifact(s)."
}

test_buildpack_pack_orchestration_without_rsync() {
    setup_base
    setup_python_stack
    setup_node_stack
    setup_portal_stack
    run_script "${SCRIPT}" --orc
    assert_exit 0
    assert_plain_contains "Source downloaded and copied"
    assert_plain_contains "Tarball created: $(dist_path "orchestration-center-4.5.6-linux.tar.gz")"
    assert_file_exists "$(dist_path orchestration-center-4.5.6-linux.tar.gz)"
}

test_buildpack_pack_orchestration_without_npm_cache() {
    setup_base
    setup_python_stack
    setup_node_stack "${CASE_DIR}/no-such-npm-cache"
    setup_portal_stack
    run_script "${SCRIPT}" --orc
    assert_exit 0
    assert_plain_contains "npm cache not found, frontend offline build may fail"
}

test_buildpack_orchestration_source_download_failure_aborts() {
    setup_base
    setup_python_stack
    setup_node_stack
    curl_pre '*orchestration-center/archive/refs/tags/*' 22
    run_script "${SCRIPT}" --orc
    assert_exit 1
    assert_plain_contains "Error: Failed to download orchestration-center source ${ORC_TAG} from:"
    assert_plain_contains "https://github.com/project-openan/orchestration-center/archive/refs/tags/${ORC_TAG}.tar.gz"
}

test_buildpack_orchestration_without_wheels_aborts_without_a_diagnostic() {
    setup_base
    setup_python_stack no-wheels
    setup_node_stack
    run_script "${SCRIPT}" --orc
    assert_exit_nonzero
    assert_plain_contains "pip: simulated empty download"
    assert_plain_not_contains "No wheel packages downloaded"
}

# -----------------------------------------------------------------------------
# packing openan-portal
# -----------------------------------------------------------------------------

test_buildpack_pack_portal_builds_the_tarball() {
    setup_base
    setup_portal_stack
    run_script "${SCRIPT}" --portal
    assert_exit 0
    assert_plain_contains "--- Packing openan-portal v1.0.0 release ---"
    assert_plain_contains "SHA256 verified: openan-portal v1.0.0 dist"
    assert_plain_contains "Tarball created: $(dist_path openan-portal-dist-1.0.0.tar.gz)"
    assert_file_exists "$(dist_path openan-portal-dist-1.0.0.tar.gz)"
    assert_file_exists "$(dist_path openan-portal-dist-1.0.0.tar.gz.sha256)"
    assert_plain_contains "portal:                $(dist_path openan-portal-dist-1.0.0.tar.gz)"
    assert_plain_contains "release v1.0.0, SHA256 pin ${PORTAL_PIN}"
}

test_buildpack_portal_release_without_index_html_is_refused() {
    make_fixtures
    build_curl_stub portal-noindex.tar.gz
    build_sha_stub
    setup_portal_stack
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: openan-portal v1.0.0 release has no index.html."
}

test_buildpack_portal_release_without_plugins_is_refused() {
    make_fixtures
    build_curl_stub portal-noplugins.tar.gz
    build_sha_stub
    setup_portal_stack
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: openan-portal v1.0.0 release has no plugins/."
}

test_buildpack_portal_release_without_assets_is_refused() {
    make_fixtures
    build_curl_stub portal-noassets.tar.gz
    build_sha_stub
    setup_portal_stack
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: openan-portal v1.0.0 release has no assets/."
}

test_buildpack_portal_download_failure_aborts() {
    setup_base
    setup_portal_stack
    curl_pre '*openan-portal/releases/download/*' 22
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: Failed to download openan-portal v1.0.0 dist from"
}

test_buildpack_portal_sha256_mismatch_aborts() {
    setup_base
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: SHA256 mismatch for openan-portal v1.0.0 dist. Expected ${PORTAL_PIN}"
}

test_buildpack_portal_missing_media_is_reported() {
    setup_base
    setup_portal_stack
    curl_pre_ok_silently '*openan-portal/releases/download/*'
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: Missing downloaded media:"
}

# -----------------------------------------------------------------------------
# packing PostgreSQL
# -----------------------------------------------------------------------------

test_buildpack_pack_postgresql_builds_both_architectures() {
    setup_base
    setup_pg_stack
    run_script "${SCRIPT}" --db postgresql
    assert_exit 0
    assert_plain_contains "--- Packing PostgreSQL 15.20 from official source ---"
    assert_plain_contains "SHA256 verified: PostgreSQL 15.20 source"
    assert_plain_contains "PostgreSQL aarch64 built; detected glibc floor: 2.34"
    assert_plain_contains "PostgreSQL x86_64 built; detected glibc floor: 2.34"
    assert_plain_contains "Tarball created: $(dist_path openan-db-postgresql15-15.20-linux.tar.gz)"
    assert_file_exists "$(dist_path openan-db-postgresql15-15.20-linux.tar.gz)"
    assert_plain_contains "aarch64: built from official 15.20 source; detected glibc floor 2.34"
    assert_plain_contains "x86_64: built from official 15.20 source; detected glibc floor 2.34"
}

test_buildpack_postgresql_source_download_failure_aborts() {
    setup_base
    setup_pg_stack
    curl_pre '*ftp.postgresql.org/pub/source/*' 22
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: Failed to download PostgreSQL 15.20 source from"
}

test_buildpack_postgresql_build_without_binaries_is_refused() {
    setup_base
    setup_pg_stack skip-psql
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: PostgreSQL aarch64 build did not install bin/psql."
}

test_buildpack_postgresql_architecture_mismatch_is_refused() {
    setup_base
    setup_pg_stack ok unknown-machine
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: PostgreSQL architecture mismatch for aarch64: readelf reports 'Unknown'."
}

test_buildpack_postgresql_readelf_failure_is_reported() {
    setup_base
    setup_pg_stack ok header-fail
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: Unable to inspect the compiled PostgreSQL binary:"
}

test_buildpack_postgresql_glibc_baseline_is_required() {
    setup_base
    setup_pg_stack ok no-symbols
    run_script "${SCRIPT}" --db postgresql
    assert_exit 1
    assert_plain_contains "Error: Could not determine the PostgreSQL glibc baseline from"
}

# -----------------------------------------------------------------------------
# packing MySQL
# -----------------------------------------------------------------------------

test_buildpack_pack_mysql_builds_the_outer_tarball() {
    setup_base
    setup_mysql_stack
    run_script "${SCRIPT}" --db mysql
    assert_exit 0
    assert_plain_contains "--- Packing official MySQL 8.4.0 minimal media ---"
    assert_plain_contains "SHA256 verified: MySQL 8.4.0 x86_64 minimal"
    assert_plain_contains "SHA256 verified: MySQL 8.4.0 aarch64 minimal"
    assert_plain_contains "SHA256 verified: Staged official MySQL x86_64 archive"
    assert_plain_contains "Outer dual-architecture tarball created: $(dist_path openan-db-mysql8.4-8.4.0-linux-minimal.tar.xz)"
    assert_plain_contains "Inner official archives unchanged; minimum glibc: 2.17"
    assert_file_exists "$(dist_path openan-db-mysql8.4-8.4.0-linux-minimal.tar.xz)"
    assert_file_exists "$(dist_path openan-db-mysql8.4-8.4.0-linux-minimal.tar.xz.sha256)"
}

test_buildpack_mysql_archive_test_failure_aborts() {
    setup_base
    setup_mysql_stack test-fail
    run_script "${SCRIPT}" --db mysql
    assert_exit_nonzero
    assert_plain_contains "xz: simulated corruption"
}

test_buildpack_mysql_archive_without_binaries_is_refused() {
    make_fixtures
    build_curl_stub portal-release.tar.gz mysql-x86_64-partial.tar
    build_sha_stub
    setup_mysql_stack
    run_script "${SCRIPT}" --db mysql
    assert_exit 1
    assert_plain_contains "Error: Official MySQL x86_64 archive did not provide bin/mysqladmin."
}

test_buildpack_mysql_staged_checksum_mismatch_aborts() {
    setup_base
    sha_override "mysql/x86_64/" "0000000000000000000000000000000000000000000000000000000000000000"
    setup_mysql_stack
    run_script "${SCRIPT}" --db mysql
    assert_exit 1
    assert_plain_contains "Error: SHA256 mismatch for Staged official MySQL x86_64 archive."
}

# -----------------------------------------------------------------------------
# archives, sidecars and the aggregate checksum inventory
# -----------------------------------------------------------------------------

test_buildpack_create_archive_mktemp_failure_aborts() {
    setup_base
    setup_portal_stack
    stub_mktemp_fail '*.incomplete.*'
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "mktemp: simulated failure"
}

test_buildpack_create_archive_tar_failure_aborts() {
    setup_base
    setup_portal_stack
    stub_tar_fail_on_incomplete
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "tar: simulated failure"
    assert_file_absent "$(dist_path openan-portal-dist-1.0.0.tar.gz)"
}

test_buildpack_record_artifact_refuses_an_empty_artifact() {
    setup_base
    setup_portal_stack
    stub_tar_empty_on_create
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: Refusing to checksum missing or empty artifact: $(dist_path openan-portal-dist-1.0.0.tar.gz)"
}

test_buildpack_record_artifact_checksum_failure_is_reported() {
    setup_base
    setup_portal_stack
    sha_override "openan-portal-dist-1.0.0.tar.gz" "FAIL"
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: Unable to checksum artifact: $(dist_path openan-portal-dist-1.0.0.tar.gz)"
    assert_file_absent "$(dist_path openan-portal-dist-1.0.0.tar.gz.sha256.incomplete)"
}

test_buildpack_regenerate_refuses_an_empty_retained_artifact() {
    setup_base
    setup_portal_stack
    mkdir -p "$(work_path dist)"
    : > "$(dist_path stale.tar.gz)"
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: Refusing to checksum missing or empty retained artifact: stale.tar.gz"
}

test_buildpack_regenerate_checksum_failure_is_reported() {
    setup_base
    setup_portal_stack
    mkdir -p "$(work_path dist)"
    echo retained > "$(dist_path stale.tar.gz)"
    sha_override "stale.tar.gz" "FAIL"
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: Unable to checksum retained artifact: stale.tar.gz"
}

test_buildpack_regenerate_enumeration_failure_is_reported() {
    setup_base
    setup_portal_stack
    stub_find_fail_on_printf
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "Error: Unable to enumerate retained delivery artifacts in $(work_path dist)."
}

test_buildpack_regenerate_manifest_mktemp_failure_aborts() {
    setup_base
    setup_portal_stack
    stub_mktemp_fail '*.SHA256SUMS.*'
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "mktemp: simulated failure"
}

test_buildpack_regenerate_inventory_mktemp_failure_aborts() {
    setup_base
    setup_portal_stack
    stub_mktemp_fail '*.checksum-inventory.*'
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "mktemp: simulated failure"
}

test_buildpack_regenerate_sidecar_mktemp_failure_aborts() {
    setup_base
    setup_portal_stack
    stub_mktemp_fail '*.sidecar.*'
    run_script "${SCRIPT}" --portal
    assert_exit 1
    assert_plain_contains "mktemp: simulated failure"
}

# -----------------------------------------------------------------------------
# the default full run
# -----------------------------------------------------------------------------

test_buildpack_pack_everything_by_default() {
    setup_base
    setup_python_stack
    setup_node_stack
    setup_portal_stack
    setup_pg_stack
    setup_mysql_stack
    stub_rsync
    run_script "${SCRIPT}"
    assert_exit 0
    assert_plain_contains "registry-center:       true"
    assert_plain_contains "orchestration-center:  true"
    assert_plain_contains "portal:                true"
    assert_plain_contains "postgresql:            true"
    assert_plain_contains "mysql:                 true"
    assert_file_exists "$(dist_path registry-center-1.2.3-linux.tar.gz)"
    assert_file_exists "$(dist_path orchestration-center-4.5.6-linux.tar.gz)"
    assert_file_exists "$(dist_path openan-portal-dist-1.0.0.tar.gz)"
    assert_file_exists "$(dist_path openan-db-postgresql15-15.20-linux.tar.gz)"
    assert_file_exists "$(dist_path openan-db-mysql8.4-8.4.0-linux-minimal.tar.xz)"
    assert_file_exists "$(dist_path SHA256SUMS)"
    assert_plain_contains "Refreshed checksums for 5 retained delivery artifact(s)."
    assert_plain_contains "Package(s) built successfully!"
    assert_plain_contains "official glibc2.17 minimal archives, unchanged inside the outer package"
    assert_plain_contains "runtime minimum:      glibc 2.17"
    assert_plain_contains "Per-artifact checksums: <artifact>.sha256"
    assert_plain_contains "Aggregate checksums:    $(work_path dist)/SHA256SUMS"
}

run_tests "$@"
