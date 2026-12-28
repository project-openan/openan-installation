#!/usr/bin/env bash
# =============================================================================
# Test harness for the OpenAN binary installers (binary/*).
#
# Design goals
#   * every case runs the *real* script, copied into a throw-away sandbox, so
#     nothing on the host is touched (no /etc/nginx, no systemd, no services);
#   * the environment of the script under test is fully controlled: an empty
#     environment (env -i), a PATH made of a per-case stub directory plus a
#     curated "sysbin" of symlinks to real tools, so a case can make any
#     external command present, absent or misbehaving;
#   * each run is executed under kcov (bash DEBUG-trap engine), which is the
#     only kcov bash engine that records hits on this platform, into a
#     per-case coverage directory that coverage.sh aggregates afterwards;
#   * plain bash, no external test framework.
#
# A test file sources this library, defines test_* functions and calls
# run_tests. See tests/binary/README.md.
# =============================================================================
set -uo pipefail

HARNESS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BINARY_TEST_DIR="$(cd "${HARNESS_LIB_DIR}/.." && pwd)"
REPO_ROOT="${OPENAN_REPO_ROOT:-$(cd "${BINARY_TEST_DIR}/../.." && pwd)}"
BINARY_SRC_DIR="${REPO_ROOT}/binary"

WORK_ROOT="${OPENAN_BINARY_TEST_WORK:-${TMPDIR:-/tmp}/openan-binary-tests}"
SANDBOX_ROOT="${WORK_ROOT}/sandbox"
COV_ROOT="${WORK_ROOT}/coverage"
CASE_ROOT="${WORK_ROOT}/cases"

KCOV_BIN="${KCOV:-kcov}"
USE_KCOV="${OPENAN_USE_KCOV:-1}"
SANDBOX_ID="${OPENAN_SANDBOX_ID:-default}"
CASE_TIMEOUT="${OPENAN_TEST_TIMEOUT:-180}"

# The test file that sourced this library. Case directories and kcov output
# directories are prefixed with it, so two test files that happen to define the
# same test_* function cannot overwrite each other's coverage or stubs.
HARNESS_TEST_FILE="$(basename "${BASH_SOURCE[1]:-unknown}" .sh)"

# case_id <test-function-name> — the identifier used on disk for one case.
case_id() {
    printf '%s__%s\n' "${HARNESS_TEST_FILE}" "$1"
}

# Per-case state (set by harness_setup_case).
CASE_NAME=""
CASE_DIR=""
STUB_DIR=""
SYSBIN_DIR=""
STUB_LOG=""
OUTPUT_LOG=""
SANDBOX=""
RUN_EXIT=0
RUN_ENV=()
RUN_STDIN="/dev/null"
RUN_CWD=""
RUN_TTY=0

# shellcheck source=lib/stubs.sh
. "${HARNESS_LIB_DIR}/stubs.sh"

# -----------------------------------------------------------------------------
# sandbox
# -----------------------------------------------------------------------------

# sandbox_reset — copy the whole binary/ tree into a fresh sandbox.
# The path is stable across cases (SANDBOX_ID) so kcov reports of different
# cases describe the same files and can be aggregated.
sandbox_reset() {
    SANDBOX="${SANDBOX_ROOT}/${SANDBOX_ID}/binary"
    rm -rf "${SANDBOX}"
    mkdir -p "${SANDBOX}"
    cp -a "${BINARY_SRC_DIR}/." "${SANDBOX}/"
    find "${SANDBOX}" -name '*.sh' -exec chmod +x {} +
}

# sandbox_path <relative-path-under-binary>
sandbox_path() {
    printf '%s/%s\n' "${SANDBOX}" "$1"
}

# reset_system_paths — remove every system path the installers create or delete,
# so each case starts from a known host state. Only safe inside a container,
# which run.sh enforces.
reset_system_paths() {
    local path
    for path in \
        /etc/nginx/conf.d/openan.conf \
        /etc/nginx/sites-enabled/default \
        /etc/nginx/sites-available/default.openan-bak \
        /etc/nginx/ssl \
        /etc/nginx/pki \
        /var/www/openan \
        /etc/systemd/system/openan-registry-center.service \
        /etc/systemd/system/openan-orchestration-center.service \
        /var/lib/postgresql \
        /var/lib/pgsql \
        /var/lib/mysql \
        /var/run/mysqld/openan.pid \
        /etc/apt/sources.list.d/pgdg.list \
        /etc/apt/sources.list.d/mysql.list \
        /usr/share/keyrings/mysql.gpg \
        /usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg \
        /etc/postgresql \
        /var/log/postgresql \
        /etc/mysql \
        /var/log/mysql
    do
        rm -rf -- "${path}"
    done
}

# -----------------------------------------------------------------------------
# running the script under test
# -----------------------------------------------------------------------------

# run_script <relative-script> [args...]
#
# The script under test is *sourced* by a generated wrapper instead of being
# executed directly. Two reasons:
#   * kcov redirects the stdout of the program it traces to /dev/null, so the
#     wrapper sends the script's output to OPENAN_TEST_OUTPUT_LOG (or back to
#     the controlling terminal in RUN_TTY mode) and the harness can assert on
#     it;
#   * sourcing keeps the script in the shell kcov instruments, so its lines are
#     reported (a child `bash script.sh` would not be traced at all).
# The scripts only use BASH_SOURCE[0], never $0, so sourcing is transparent.
#
# Environment knobs (reset by harness_setup_case):
#   RUN_ENV    array of KEY=VALUE entries added to the empty environment
#   RUN_STDIN  file redirected to the script's stdin (default /dev/null, which
#              makes the scripts take their non-interactive path)
#   RUN_CWD    working directory (default: the script's own directory)
#   RUN_TTY    1 to run the script on a pseudo terminal (lib/pty_run.py), so
#              that `[ -t 0 ]` is true and `read ... < /dev/tty` prompts work;
#              RUN_STDIN is then fed to the terminal
run_script() {
    local rel="$1"
    shift
    local target="${SANDBOX}/${rel}"
    if [ ! -f "${target}" ]; then
        echo "harness: script not found in sandbox: ${target}" >&2
        return 99
    fi
    local dir
    dir="$(dirname "${target}")"
    local cwd="${RUN_CWD:-${dir}}"

    local wrapper="${CASE_DIR}/run-target.sh"
    cat > "${wrapper}" <<EOF
#!/usr/bin/env bash
# generated by tests/binary/lib/harness.sh
if [ -n "\${OPENAN_TEST_OUTPUT_LOG:-}" ]; then
    exec > "\${OPENAN_TEST_OUTPUT_LOG}" 2>&1
elif [ -n "\${OPENAN_TEST_OUTPUT_TTY:-}" ]; then
    exec > /dev/tty 2>&1
fi
source "${target}" "\$@"
EOF
    chmod +x "${wrapper}"

    local -a env_args=(
        "PATH=${STUB_DIR}:${SYSBIN_DIR}"
        "HOME=${CASE_DIR}/home"
        "LANG=C.UTF-8"
        "LC_ALL=C.UTF-8"
        "TERM=dumb"
        "OPENAN_BINARY_TEST=1"
    )
    if [ "${RUN_TTY}" = "1" ]; then
        env_args+=("OPENAN_TEST_OUTPUT_TTY=1")
    else
        env_args+=("OPENAN_TEST_OUTPUT_LOG=${OUTPUT_LOG}")
    fi
    env_args+=("${RUN_ENV[@]}")

    local -a runner=()
    local timeout_bin kcov_path
    timeout_bin="$(command -v timeout 2>/dev/null || true)"
    if [ -n "${timeout_bin}" ]; then
        runner+=("${timeout_bin}" "${CASE_TIMEOUT}")
    fi
    kcov_path="$(command -v "${KCOV_BIN}" 2>/dev/null || true)"

    local -a command_line=()
    if [ "${USE_KCOV}" = "1" ] && [ -n "${kcov_path}" ]; then
        rm -rf "${COV_ROOT}/${CASE_NAME}"
        mkdir -p "${COV_ROOT}"
        command_line=(
            "${kcov_path}"
            --bash-method=DEBUG
            "--include-path=${SANDBOX}"
            "${COV_ROOT}/${CASE_NAME}"
            "${wrapper}" "$@"
        )
    else
        command_line=("${wrapper}" "$@")
    fi

    local rc=0
    if [ "${RUN_TTY}" = "1" ]; then
        local python_bin pty_runner
        python_bin="$(command -v python3 2>/dev/null || true)"
        pty_runner="${HARNESS_LIB_DIR}/pty_run.py"
        if [ -z "${python_bin}" ] || [ ! -f "${pty_runner}" ]; then
            echo "harness: RUN_TTY=1 needs python3 and ${pty_runner}" >&2
            return 99
        fi
        "${python_bin}" "${pty_runner}" \
            --cwd "${cwd}" \
            --input "${RUN_STDIN}" \
            -- env -i "${env_args[@]}" "${runner[@]}" "${command_line[@]}" \
            > "${OUTPUT_LOG}" 2>&1 || rc=$?
    else
        (
            cd "${cwd}" || exit 99
            env -i "${env_args[@]}" "${runner[@]}" "${command_line[@]}"
        ) < "${RUN_STDIN}" > "${CASE_DIR}/runner.log" 2>&1 || rc=$?
    fi
    RUN_EXIT="${rc}"
    return 0
}

# -----------------------------------------------------------------------------
# assertions
# -----------------------------------------------------------------------------
TEST_FAILED=0

fail() {
    echo "    FAIL: $*" >&2
    TEST_FAILED=1
    return 1
}

output() { cat "${OUTPUT_LOG}"; }

assert_exit() {
    local expected="$1"
    [ "${RUN_EXIT}" = "${expected}" ] || fail "expected exit ${expected}, got ${RUN_EXIT}"
}

assert_exit_nonzero() {
    [ "${RUN_EXIT}" -ne 0 ] || fail "expected a non-zero exit, got ${RUN_EXIT}"
}

assert_output_contains() {
    local needle="$1"
    grep -Fq -- "${needle}" "${OUTPUT_LOG}" || fail "output does not contain: ${needle}"
}

assert_output_not_contains() {
    local needle="$1"
    if grep -Fq -- "${needle}" "${OUTPUT_LOG}"; then
        fail "output unexpectedly contains: ${needle}"
    fi
}

assert_output_matches() {
    local regex="$1"
    grep -Eq -- "${regex}" "${OUTPUT_LOG}" || fail "output does not match: ${regex}"
}

assert_file_exists() {
    local path="$1"
    [ -e "${path}" ] || fail "expected path to exist: ${path}"
}

assert_file_absent() {
    local path="$1"
    [ ! -e "${path}" ] || fail "expected path to be absent: ${path}"
}

assert_file_contains() {
    local path="$1" needle="$2"
    if [ ! -f "${path}" ]; then
        fail "expected file to exist: ${path}"
        return 1
    fi
    grep -Fq -- "${needle}" "${path}" || fail "${path} does not contain: ${needle}"
}

assert_file_not_contains() {
    local path="$1" needle="$2"
    if [ -f "${path}" ] && grep -Fq -- "${needle}" "${path}"; then
        fail "${path} unexpectedly contains: ${needle}"
    fi
}

assert_file_mode() {
    local path="$1" expected="$2" actual
    if [ ! -e "${path}" ]; then
        fail "expected path to exist for mode check: ${path}"
        return 1
    fi
    actual="$(stat -c '%a' "${path}" 2>/dev/null || echo "?")"
    [ "${actual}" = "${expected}" ] || fail "expected mode ${expected} on ${path}, got ${actual}"
}

assert_stub_called() {
    local command_name="$1" needle="${2:-}"
    if [ -n "${needle}" ]; then
        grep -Fq -- "${command_name} " "${STUB_LOG}" && grep -Fq -- "${needle}" "${STUB_LOG}" \
            || fail "stub ${command_name} was not called with: ${needle}"
    else
        grep -Fq -- "${command_name} " "${STUB_LOG}" \
            || fail "stub ${command_name} was never called"
    fi
}

assert_stub_not_called() {
    local command_name="$1"
    if grep -Fq -- "${command_name} " "${STUB_LOG}"; then
        fail "stub ${command_name} was unexpectedly called"
    fi
}

# -----------------------------------------------------------------------------
# case lifecycle and runner
# -----------------------------------------------------------------------------

# harness_setup_case <test-function-name>
harness_setup_case() {
    CASE_NAME="$(case_id "$1")"
    CASE_DIR="${CASE_ROOT}/${CASE_NAME}"
    rm -rf "${CASE_DIR}"
    mkdir -p "${CASE_DIR}/home" "${CASE_DIR}/bin" "${CASE_DIR}/sysbin"
    STUB_DIR="${CASE_DIR}/bin"
    SYSBIN_DIR="${CASE_DIR}/sysbin"
    STUB_LOG="${CASE_DIR}/stub-calls.log"
    OUTPUT_LOG="${CASE_DIR}/output.log"
    : > "${STUB_LOG}"
    : > "${OUTPUT_LOG}"
    RUN_ENV=()
    RUN_STDIN="/dev/null"
    RUN_CWD=""
    RUN_TTY=0
    RUN_EXIT=0
    TEST_FAILED=0
    sysbin_init
    reset_system_paths
    sandbox_reset
}

# run_tests [name-filter]
run_tests() {
    local filter="${1:-}"
    local -a names=()
    local name
    while IFS= read -r name; do
        names+=("${name}")
    done < <(declare -F | awk '{print $3}' | grep '^test_' | sort)

    local total=0 failed=0 status log id
    mkdir -p "${CASE_ROOT}/logs"
    for name in "${names[@]}"; do
        if [ -n "${filter}" ] && [[ "${name}" != *"${filter}"* ]]; then
            continue
        fi
        total=$((total + 1))
        id="$(case_id "${name}")"
        log="${CASE_ROOT}/logs/${id}.log"
        if (
            set -uo pipefail
            harness_setup_case "${name}"
            "${name}"
            [ "${TEST_FAILED}" -eq 0 ]
        ) > "${log}" 2>&1; then
            status="PASS"
        else
            status="FAIL"
            failed=$((failed + 1))
        fi
        printf '%-72s %s\n' "${name}" "${status}"
        if [ "${status}" = "FAIL" ]; then
            sed 's/^/    | /' "${log}" | tail -n 40
            if [ -s "${CASE_ROOT}/${id}/runner.log" ]; then
                echo "    --- last 20 lines of the runner log (kcov/harness)"
                tail -n 20 "${CASE_ROOT}/${id}/runner.log" | sed 's/^/    ! /'
            fi
            echo "    --- last 40 lines of the script output"
            tail -n 40 "${CASE_ROOT}/${id}/output.log" 2>/dev/null | sed 's/^/    > /'
        fi
    done
    echo "== ${#names[@]} defined, ${total} run, $((total - failed)) passed, ${failed} failed"
    [ "${failed}" -eq 0 ]
}
