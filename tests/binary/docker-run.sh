#!/usr/bin/env bash
# =============================================================================
# Run the binary installer test suite inside a throw-away container.
#
#   tests/binary/docker-run.sh [run.sh options...]
#
# The scripts under test delete system paths, so the suite refuses to run on a
# host unless OPENAN_ALLOW_HOST=1 is set. This wrapper builds (once) and runs
# the image of tests/binary/Dockerfile with the repository mounted read-write.
# =============================================================================
set -uo pipefail

BINARY_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${OPENAN_REPO_ROOT:-$(cd "${BINARY_TEST_DIR}/../.." && pwd)}"
IMAGE="${OPENAN_KCOV_IMAGE:-openan-binary-kcov:latest}"

if ! command -v docker >/dev/null 2>&1; then
    echo "[ERROR] docker is required; install it or run the suite inside a container yourself." >&2
    exit 2
fi

if ! docker image inspect "${IMAGE}" >/dev/null 2>&1; then
    echo "=== building ${IMAGE}"
    docker build -t "${IMAGE}" -f "${BINARY_TEST_DIR}/Dockerfile" "${BINARY_TEST_DIR}" || exit 1
fi

exec docker run --rm \
    -v "${REPO_ROOT}:/work" \
    -w /work \
    -e OPENAN_BINARY_TEST_WORK=/tmp/openan-binary-tests \
    "${IMAGE}" \
    bash tests/binary/run.sh "$@"
