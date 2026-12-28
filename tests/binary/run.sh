#!/usr/bin/env bash
# =============================================================================
# Run the binary installer test suite under kcov.
#
#   tests/binary/run.sh [--filter <test-name-substring>] [--files <glob>]
#                       [--no-cov] [--min <percent>] [--list]
#
# Environment:
#   OPENAN_BINARY_TEST_WORK  work directory (default /tmp/openan-binary-tests)
#   OPENAN_USE_KCOV=0        run the cases without kcov (fast iteration)
#   OPENAN_SANDBOX_ID        sandbox id, use a distinct value for parallel runs
#
# kcov only supports Linux/macOS; on Windows run this through WSL or a
# container. See tests/binary/README.md.
# =============================================================================
set -uo pipefail

BINARY_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_ROOT="${OPENAN_BINARY_TEST_WORK:-${TMPDIR:-/tmp}/openan-binary-tests}"
COV_ROOT="${WORK_ROOT}/coverage"

FILTER=""
FILES="${BINARY_TEST_DIR}/test_*.sh"
MIN_PERCENT=""
MIN_RAW_PERCENT=""
UNCOVERED=""
USE_KCOV="${OPENAN_USE_KCOV:-1}"
LIST_ONLY=false

while [ $# -gt 0 ]; do
    case "$1" in
        --filter) FILTER="${2:-}"; shift 2 ;;
        --files) FILES="${2:-}"; shift 2 ;;
        --min) MIN_PERCENT="${2:-}"; shift 2 ;;
        --min-raw) MIN_RAW_PERCENT="${2:-}"; shift 2 ;;
        --uncovered) UNCOVERED="${2:-}"; shift 2 ;;
        --no-cov) USE_KCOV=0; shift ;;
        --list) LIST_ONLY=true; shift ;;
        -h|--help)
            sed -n '2,18p' "${BASH_SOURCE[0]}"
            exit 0
            ;;
        *)
            echo "[ERROR] Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

export OPENAN_USE_KCOV="${USE_KCOV}"

# The scripts under test create and delete system paths (/etc/nginx,
# /var/www/openan, /var/lib/postgresql, systemd unit files, ...), so the suite
# only runs inside a container unless the operator explicitly opts out.
in_container() {
    [ -f /.dockerenv ] && return 0
    [ -f /run/.containerenv ] && return 0
    grep -qaE '(docker|kubepods|containerd|lxc)' /proc/1/cgroup 2>/dev/null
}

if [ "${OPENAN_ALLOW_HOST:-0}" != "1" ] && ! in_container; then
    echo "[ERROR] Refusing to run outside a container: the installers under test" >&2
    echo "        remove system paths such as /etc/nginx/conf.d/openan.conf and" >&2
    echo "        /var/www/openan. Use tests/binary/docker-run.sh, or set" >&2
    echo "        OPENAN_ALLOW_HOST=1 on a disposable machine." >&2
    exit 2
fi

if [ "${LIST_ONLY}" = "true" ]; then
    for file in ${FILES}; do
        [ -f "${file}" ] || continue
        echo "# ${file}"
        grep -E '^test_[A-Za-z0-9_]*\(\)' "${file}" | sed 's/() {*//'
    done
    exit 0
fi

if [ "${USE_KCOV}" = "1" ] && ! command -v "${KCOV:-kcov}" >/dev/null 2>&1; then
    echo "[ERROR] kcov is not installed; install it or pass --no-cov." >&2
    exit 2
fi

rm -rf "${COV_ROOT}"
mkdir -p "${COV_ROOT}"

failed_files=0
ran_files=0
for file in ${FILES}; do
    [ -f "${file}" ] || continue
    ran_files=$((ran_files + 1))
    echo "=== $(basename "${file}")"
    if ! bash "${file}" ${FILTER:+"${FILTER}"}; then
        failed_files=$((failed_files + 1))
    fi
done

echo
echo "=== ${ran_files} test files, ${failed_files} failed"

if [ "${USE_KCOV}" = "1" ]; then
    echo
    coverage_args=()
    [ -n "${MIN_PERCENT}" ] && coverage_args+=(--min "${MIN_PERCENT}")
    [ -n "${MIN_RAW_PERCENT}" ] && coverage_args+=(--min-raw "${MIN_RAW_PERCENT}")
    [ -n "${UNCOVERED}" ] && coverage_args+=(--uncovered "${UNCOVERED}")
    bash "${BINARY_TEST_DIR}/coverage.sh" "${coverage_args[@]}" || failed_files=$((failed_files + 1))
fi

[ "${failed_files}" -eq 0 ]
