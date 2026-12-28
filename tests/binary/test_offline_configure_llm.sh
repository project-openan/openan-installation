#!/usr/bin/env bash
# =============================================================================
# binary/offline-install/configure_llm.sh — chat LLM configuration for the
# offline pack (registry-center-<version>/ and orchestration-center-<version>/).
#
# Every case runs the real script in a sandbox copy with a controlled PATH:
#   * the managed files (etc/config/models.yaml, etc/conf/openan-runtime.env)
#     are fixtures inside the sandbox, so no host state is involved;
#   * curl is a stub (or absent) so validation never touches the network;
#   * python3 is the real interpreter with PyYAML, so the YAML rewrite is
#     exercised for real and the assertions check the resulting files;
#   * interactive mode runs on a pseudo terminal because the script reads every
#     answer from /dev/tty and masks the API key. The answers are written by the
#     pty driver generated below *after* the prompt appeared: bash discards
#     terminal input that is already buffered when a second masked
#     (non-canonical) read starts, so feeding the whole answer file up front
#     loses every answer after the first masked read.
# =============================================================================
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/harness.sh"

SCRIPT="offline-install/configure_llm.sh"
REG_NAME="registry-center-1.0.0-linux"
ORC_NAME="orchestration-center-1.0.0-linux"

# -----------------------------------------------------------------------------
# fixtures
# -----------------------------------------------------------------------------

work_path() { sandbox_path "offline-install/$1"; }
reg_dir() { work_path "${REG_NAME}"; }
orc_dir() { work_path "${ORC_NAME}"; }
reg_yaml() { work_path "${REG_NAME}/etc/config/models.yaml"; }
reg_env() { work_path "${REG_NAME}/etc/conf/openan-runtime.env"; }
orc_yaml() { work_path "${ORC_NAME}/etc/config/models.yaml"; }
orc_env() { work_path "${ORC_NAME}/etc/conf/openan-runtime.env"; }

# write_models_yaml <path> [variant]
write_models_yaml() {
    local path="$1" variant="${2:-block}"
    case "${variant}" in
        block)
            cat > "${path}" <<'EOF'
# Rendered by install.sh from config.env — do not edit by hand.
models:
  chat:                       # the chat model
    provider: openai_compatible
    model: "old-model"
    url: "https://old.example.com/v1"
    api_key_env: LLM_CHAT_API_KEY
  embedding:
    provider: openai_compatible
    model: "old-embedding"
    url: "https://old.example.com/v1"
    api_key_env: LLM_CHAT_API_KEY
EOF
            ;;
        no-chat)
            cat > "${path}" <<'EOF'
models:
  embedding:
    provider: openai_compatible
    model: "old-embedding"
    url: "https://old.example.com/v1"
    api_key_env: LLM_CHAT_API_KEY
EOF
            ;;
        empty-models)
            cat > "${path}" <<'EOF'
models:
#  chat:
#    model: "commented-out"
EOF
            ;;
        flow)
            cat > "${path}" <<'EOF'
# flow style, comments are lost on rewrite
models: {chat: {provider: openai_compatible, model: "old-model", url: "https://old.example.com/v1", api_key_env: LLM_CHAT_API_KEY}}
EOF
            ;;
        chat-scalar)
            cat > "${path}" <<'EOF'
models:
  chat: "not-a-mapping"
EOF
            ;;
        models-list)
            cat > "${path}" <<'EOF'
models: [1, 2]
EOF
            ;;
        extra-top-level)
            cat > "${path}" <<'EOF'
models:
  chat:
    model: "old-model"
legacy: true
EOF
            ;;
        invalid)
            cat > "${path}" <<'EOF'
models:
  chat: [unclosed
EOF
            ;;
        *)
            echo "unknown models.yaml variant: ${variant}" >&2
            return 1
            ;;
    esac
}

# write_runtime_env <path> [variant]
write_runtime_env() {
    local path="$1" variant="${2:-default}"
    case "${variant}" in
        default)
            cat > "${path}" <<'EOF'
OPENAN_LOG_LEVEL=INFO
OPENAN_DATA_DIR=/var/lib/openan
LLM_CHAT_API_KEY=old-key-value
EOF
            ;;
        no-key)
            cat > "${path}" <<'EOF'
OPENAN_LOG_LEVEL=INFO
OPENAN_DATA_DIR=/var/lib/openan
EOF
            ;;
        duplicate-key)
            cat > "${path}" <<'EOF'
LLM_CHAT_API_KEY=first
LLM_CHAT_API_KEY=second
EOF
            ;;
        *)
            echo "unknown runtime env variant: ${variant}" >&2
            return 1
            ;;
    esac
}

# setup_project <dir-name> [yaml-variant] [env-variant]
setup_project() {
    local name="$1" yaml="${2:-block}" envv="${3:-default}"
    local dir
    dir="$(work_path "${name}")"
    mkdir -p "${dir}/etc/config" "${dir}/etc/conf"
    write_models_yaml "${dir}/etc/config/models.yaml" "${yaml}"
    write_runtime_env "${dir}/etc/conf/openan-runtime.env" "${envv}"
}

install_registry() { setup_project "${REG_NAME}" "${1:-block}" "${2:-default}"; }
install_orchestration() { setup_project "${ORC_NAME}" "${1:-block}" "${2:-default}"; }
install_both() {
    install_registry "${1:-block}" "${2:-default}"
    install_orchestration "${1:-block}" "${2:-default}"
}

# make_venv_python <dir-name> [ok|fail]
make_venv_python() {
    local name="$1" mode="${2:-ok}"
    local dir
    dir="$(work_path "${name}")"
    mkdir -p "${dir}/venv/bin"
    if [ "${mode}" = "ok" ]; then
        cat > "${dir}/venv/bin/python" <<'EOF'
#!/usr/bin/env bash
exec python3 "$@"
EOF
    else
        cat > "${dir}/venv/bin/python" <<'EOF'
#!/usr/bin/env bash
echo "ModuleNotFoundError: No module named 'yaml'" >&2
exit 1
EOF
    fi
    chmod +x "${dir}/venv/bin/python"
}

make_systemd_unit() {
    local unit="$1"
    mkdir -p /etc/systemd/system
    printf '[Unit]\nDescription=%s\n' "${unit}" > "/etc/systemd/system/${unit}"
}

# -----------------------------------------------------------------------------
# curl stub
# -----------------------------------------------------------------------------

# stub_curl <code[|body]>... — a curl stub that answers a sequence of HTTP
# codes (the last entry repeats). The body is written to the -o file.
stub_curl() {
    : > "${CASE_DIR}/curl-seq"
    local entry
    for entry in "$@"; do
        printf '%s\n' "${entry}" >> "${CASE_DIR}/curl-seq"
    done
    rm -f "${CASE_DIR}/curl-count"
    stub curl <<EOF
out=""
prev=""
for arg in "\$@"; do
    case "\${prev}" in
        -o) out="\${arg}" ;;
    esac
    prev="\${arg}"
done
n=0
if [ -f "${CASE_DIR}/curl-count" ]; then
    n="\$(cat "${CASE_DIR}/curl-count")"
fi
n=\$((n + 1))
printf '%s' "\${n}" > "${CASE_DIR}/curl-count"
entry="\$(sed -n "\${n}p" "${CASE_DIR}/curl-seq")"
if [ -z "\${entry}" ]; then
    entry="\$(tail -n 1 "${CASE_DIR}/curl-seq")"
fi
code="\${entry%%|*}"
body="\${entry#*|}"
if [ "\${body}" = "\${entry}" ]; then
    body=""
fi
if [ -n "\${out}" ]; then
    printf '%s' "\${body}" > "\${out}" 2>/dev/null || true
fi
printf '%s' "\${code}"
exit 0
EOF
}

# -----------------------------------------------------------------------------
# interactive runs: a prompt-driven pseudo terminal
# -----------------------------------------------------------------------------

# write_pty_driver — generate the pty driver used by run_script_tty.
write_pty_driver() {
    cat > "${CASE_DIR}/pty_drive.py" <<'PYDRIVE'
#!/usr/bin/env python3
"""Run a command on a pseudo terminal, answering prompts as they appear.

usage: pty_drive.py STEPS CWD -- COMMAND [ARG...]

STEPS holds pairs of lines:
    W <text that must appear on the terminal before the answer is written>
    S <answer; \\n \\b \\t \\r \\\\ are unescaped>
"""
import fcntl
import os
import pty
import select
import signal
import sys
import termios
import time


def unescape(text):
    out = []
    index = 0
    while index < len(text):
        char = text[index]
        if char == "\\" and index + 1 < len(text):
            nxt = text[index + 1]
            if nxt == "n":
                out.append("\n")
            elif nxt == "b":
                out.append("\b")
            elif nxt == "t":
                out.append("\t")
            elif nxt == "r":
                out.append("\r")
            elif nxt == "\\":
                out.append("\\")
            else:
                out.append(nxt)
            index += 2
            continue
        out.append(char)
        index += 1
    return "".join(out)


def load_steps(path):
    with open(path, encoding="utf-8") as stream:
        lines = [line.rstrip("\n") for line in stream if line.strip()]
    steps = []
    for index in range(0, len(lines) - 1, 2):
        steps.append((lines[index][2:], unescape(lines[index + 1][2:]).encode()))
    return steps


def main():
    steps_path, cwd = sys.argv[1], sys.argv[2]
    command = sys.argv[3:]
    if command and command[0] == "--":
        command = command[1:]
    if not command:
        print("pty_drive.py: no command given", file=sys.stderr)
        return 2
    steps = load_steps(steps_path)

    master, slave = pty.openpty()
    pid = os.fork()
    if pid == 0:
        try:
            os.setsid()
            try:
                fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
            except OSError:
                pass
            os.dup2(slave, 0)
            os.dup2(slave, 1)
            os.dup2(slave, 2)
            if slave > 2:
                os.close(slave)
            os.close(master)
            if cwd:
                os.chdir(cwd)
            os.execvp(command[0], command)
        except BaseException as exc:  # noqa: BLE001
            try:
                os.write(2, ("pty_drive: %s\n" % exc).encode())
            except OSError:
                pass
        os._exit(127)

    os.close(slave)
    out = sys.stdout.buffer
    buf = ""
    status = None
    deadline = time.time() + 90.0

    while True:
        if steps and steps[0][0] in buf:
            time.sleep(0.3)
            os.write(master, steps[0][1])
            steps.pop(0)
            buf = ""
        try:
            readable, _, _ = select.select([master], [], [], 0.1)
        except InterruptedError:
            continue
        if readable:
            try:
                chunk = os.read(master, 65536)
            except OSError:
                chunk = b""
            if chunk:
                out.write(chunk)
                out.flush()
                buf += chunk.decode("utf-8", "replace")
                continue
        if status is None:
            try:
                waited, raw = os.waitpid(pid, os.WNOHANG)
            except ChildProcessError:
                break
            if waited == pid:
                status = raw
        else:
            try:
                readable, _, _ = select.select([master], [], [], 0.2)
            except InterruptedError:
                continue
            if not readable:
                break
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            out.write(chunk)
            out.flush()
        if time.time() > deadline:
            try:
                os.killpg(pid, signal.SIGKILL)
            except OSError:
                try:
                    os.kill(pid, signal.SIGKILL)
                except OSError:
                    pass
            try:
                _, status = os.waitpid(pid, 0)
            except ChildProcessError:
                status = 0
            out.write(b"\npty_drive: TIMEOUT\n")
            out.flush()
            break

    if status is None:
        try:
            _, status = os.waitpid(pid, 0)
        except ChildProcessError:
            status = 0
    try:
        os.close(master)
    except OSError:
        pass
    if os.WIFSIGNALED(status):
        return 128 + os.WTERMSIG(status)
    return os.WEXITSTATUS(status)


if __name__ == "__main__":
    sys.exit(main())
PYDRIVE
}

# tty_steps <wait> <answer> [<wait> <answer> ...] — record, in order, which
# answer is written to the terminal once the given prompt text appeared.
tty_steps() {
    write_pty_driver
    : > "${CASE_DIR}/tty-steps"
    while [ $# -gt 1 ]; do
        printf 'W %s\n' "$1" >> "${CASE_DIR}/tty-steps"
        printf 'S %s\n' "$2" >> "${CASE_DIR}/tty-steps"
        shift 2
    done
}

# run_script_tty <relative-script> [args...] — run the sandbox copy on a pseudo
# terminal driven by the steps recorded with tty_steps. Mirrors run_script:
# the script is sourced by a wrapper (so kcov traces it) and its output goes to
# the terminal, which the driver copies to OUTPUT_LOG.
run_script_tty() {
    local rel="$1"
    shift
    local target="${SANDBOX}/${rel}"
    if [ ! -f "${target}" ]; then
        echo "harness: script not found in sandbox: ${target}" >&2
        return 99
    fi
    local dir cwd
    dir="$(dirname "${target}")"
    cwd="${RUN_CWD:-${dir}}"

    local wrapper="${CASE_DIR}/run-target-tty.sh"
    cat > "${wrapper}" <<EOF
#!/usr/bin/env bash
# generated by tests/binary/test_offline_configure_llm.sh
exec > /dev/tty 2>&1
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
        "OPENAN_TEST_OUTPUT_TTY=1"
    )
    env_args+=("${RUN_ENV[@]}")

    local -a command_line=()
    local kcov_path
    kcov_path="$(command -v "${KCOV_BIN}" 2>/dev/null || true)"
    if [ "${USE_KCOV}" = "1" ] && [ -n "${kcov_path}" ]; then
        mkdir -p "${COV_ROOT}"
        rm -rf "${COV_ROOT}/${CASE_NAME}-tty"
        command_line=(
            "${kcov_path}"
            --bash-method=DEBUG
            "--include-path=${SANDBOX}"
            "${COV_ROOT}/${CASE_NAME}-tty"
            "${wrapper}" "$@"
        )
    else
        command_line=("${wrapper}" "$@")
    fi

    local -a runner=()
    local timeout_bin
    timeout_bin="$(command -v timeout 2>/dev/null || true)"
    if [ -n "${timeout_bin}" ]; then
        runner+=("${timeout_bin}" "${CASE_TIMEOUT}")
    fi

    local rc=0
    python3 "${CASE_DIR}/pty_drive.py" "${CASE_DIR}/tty-steps" "${cwd}" \
        -- env -i "${env_args[@]}" "${runner[@]}" "${command_line[@]}" \
        > "${OUTPUT_LOG}" 2>&1 || rc=$?
    RUN_EXIT="${rc}"
    return 0
}

# -----------------------------------------------------------------------------
# assertions on the managed files
# -----------------------------------------------------------------------------

# assert_chat_entry <models.yaml> <model> <url> — block-style result.
assert_chat_entry() {
    local yaml="$1" model="$2" url="$3"
    assert_file_contains "${yaml}" "model: \"${model}\""
    assert_file_contains "${yaml}" "url: \"${url}\""
    assert_file_contains "${yaml}" 'api_key_env: "LLM_CHAT_API_KEY"'
}

# assert_runtime_key <runtime env> <api key>
assert_runtime_key() {
    local env_file="$1" key="$2"
    assert_file_contains "${env_file}" "LLM_CHAT_API_KEY=${key}"
    assert_file_mode "${env_file}" 600
}

# assert_configured <service dir> <model> <url> <key>
assert_configured() {
    local dir="$1" model="$2" url="$3" key="$4"
    assert_chat_entry "${dir}/etc/config/models.yaml" "${model}" "${url}"
    assert_runtime_key "${dir}/etc/conf/openan-runtime.env" "${key}"
    assert_file_not_contains "${dir}/etc/config/models.yaml" "${key}"
    assert_file_mode "${dir}/etc/config/models.yaml" 600
}

# -----------------------------------------------------------------------------
# argument handling
# -----------------------------------------------------------------------------

test_offline_llm_help_prints_usage_and_exits_zero() {
    run_script "${SCRIPT}" --help
    assert_exit 0
    assert_output_contains "Usage: configure_llm.sh [OPTIONS]"
    assert_output_contains "--api-key <key>"
    assert_output_contains "LLM_API_KEY=your-key"
}

test_offline_llm_short_help_flag() {
    run_script "${SCRIPT}" -h
    assert_exit 0
    assert_output_contains "Show this help message and exit"
}

test_offline_llm_unknown_option_is_rejected() {
    run_script "${SCRIPT}" --bogus
    assert_exit 1
    assert_output_contains "[ERROR] Unknown option: --bogus"
    assert_output_contains "Usage: configure_llm.sh [OPTIONS]"
}

test_offline_llm_project_option_has_been_removed() {
    run_script "${SCRIPT}" --project registry
    assert_exit 1
    assert_output_contains "[ERROR] --project has been removed. Use --reg and/or --orc instead."
    assert_output_contains "See: ./configure_llm.sh --help"
}

test_offline_llm_option_without_value_is_rejected() {
    install_registry
    run_script "${SCRIPT}" --reg --model
    assert_exit_nonzero
    assert_output_matches "unbound variable"
}

# -----------------------------------------------------------------------------
# step 0 — glob based pre-check of the managed files
# -----------------------------------------------------------------------------

test_offline_llm_no_target_installation_found() {
    run_script "${SCRIPT}" --model m --url https://u/v1 --api-key k --no-validate
    assert_exit 1
    assert_output_contains "[WARN] registry-center-*/etc/config/models.yaml (or its openan-runtime.env) not found, skipping."
    assert_output_contains "[WARN] orchestration-center-*/etc/config/models.yaml (or its openan-runtime.env) not found, skipping."
    assert_output_contains "[ERROR] No target installation found."
    assert_output_contains "Install the projects first"
}

test_offline_llm_registry_skipped_when_models_yaml_is_missing() {
    install_orchestration
    mkdir -p "$(reg_dir)/etc/config" "$(reg_dir)/etc/conf"
    write_runtime_env "$(reg_env)"
    run_script "${SCRIPT}" --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "[WARN] registry-center-*/etc/config/models.yaml (or its openan-runtime.env) not found, skipping."
    assert_output_contains "(Is the corresponding project installed?"
    assert_output_contains "targets:  orchestration"
    assert_configured "$(orc_dir)" m https://u/v1 key-abcdefgh
    assert_file_absent "$(reg_yaml)"
}

test_offline_llm_registry_skipped_when_runtime_env_is_missing() {
    install_orchestration
    mkdir -p "$(reg_dir)/etc/config"
    write_models_yaml "$(reg_yaml)"
    run_script "${SCRIPT}" --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "not found, skipping."
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
    assert_configured "$(orc_dir)" m https://u/v1 key-abcdefgh
}

test_offline_llm_orchestration_skipped_when_models_yaml_is_missing() {
    install_registry
    mkdir -p "$(orc_dir)/etc/config" "$(orc_dir)/etc/conf"
    write_runtime_env "$(orc_env)"
    run_script "${SCRIPT}" --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "[WARN] orchestration-center-*/etc/config/models.yaml (or its openan-runtime.env) not found, skipping."
    assert_output_contains "targets:  registry"
    assert_configured "$(reg_dir)" m https://u/v1 key-abcdefgh
}

test_offline_llm_orchestration_skipped_when_runtime_env_is_missing() {
    install_registry
    mkdir -p "$(orc_dir)/etc/config"
    write_models_yaml "$(orc_yaml)"
    run_script "${SCRIPT}" --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "not found, skipping."
    assert_file_contains "$(orc_yaml)" 'model: "old-model"'
    assert_configured "$(reg_dir)" m https://u/v1 key-abcdefgh
}

test_offline_llm_both_targets_skipped_reports_no_installation() {
    mkdir -p "$(reg_dir)/etc/config" "$(orc_dir)/etc/conf"
    run_script "${SCRIPT}" --reg --orc --model m --url https://u/v1 --api-key k --no-validate
    assert_exit 1
    assert_output_contains "[ERROR] No target installation found."
}

test_offline_llm_first_versioned_directory_wins() {
    install_registry
    setup_project registry-center-2.0.0-linux
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_configured "$(reg_dir)" m https://u/v1 key-abcdefgh
    assert_file_contains "$(work_path registry-center-2.0.0-linux/etc/config/models.yaml)" 'model: "old-model"'
}

test_offline_llm_versioned_directory_without_models_yaml_is_skipped() {
    install_registry
    mkdir -p "$(work_path registry-center-0.9.0-linux/etc/config)"
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_configured "$(reg_dir)" m https://u/v1 key-abcdefgh
    assert_file_absent "$(work_path registry-center-0.9.0-linux/etc/config/models.yaml)"
}

test_offline_llm_unversioned_directory_is_not_matched() {
    setup_project registry-center
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 1
    assert_output_contains "[WARN] registry-center-*/etc/config/models.yaml"
    assert_output_contains "[ERROR] No target installation found."
    assert_file_contains "$(work_path registry-center/etc/config/models.yaml)" 'model: "old-model"'
}

# -----------------------------------------------------------------------------
# step 1 — python resolution
# -----------------------------------------------------------------------------

test_offline_llm_system_python3_is_used_without_venvs() {
    install_registry
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "[PYTHON] Using: python3"
}

test_offline_llm_registry_venv_python_is_preferred() {
    install_registry
    make_venv_python "${REG_NAME}"
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "[PYTHON] Using: $(reg_dir)/venv/bin/python"
    assert_configured "$(reg_dir)" m https://u/v1 key-abcdefgh
}

test_offline_llm_orchestration_venv_python_is_used_without_registry_venv() {
    install_both
    make_venv_python "${ORC_NAME}"
    run_script "${SCRIPT}" --reg --orc --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "[PYTHON] Using: $(orc_dir)/venv/bin/python"
    assert_configured "$(reg_dir)" m https://u/v1 key-abcdefgh
    assert_configured "$(orc_dir)" m https://u/v1 key-abcdefgh
}

test_offline_llm_missing_python_exits_with_an_error() {
    install_registry
    sysbin_hide python3 python python3.12
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 1
    assert_output_contains "[ERROR] Python 3 is required but not found."
    assert_output_contains "No venv found in registry-center-*/ or orchestration-center-*/,"
    assert_output_contains "and python3 is not available in PATH."
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
}

test_offline_llm_system_python_without_pyyaml_exits_with_an_error() {
    install_registry
    stub python3 <<'EOF'
echo "ModuleNotFoundError: No module named 'yaml'" >&2
exit 1
EOF
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 1
    assert_output_contains "[ERROR] python3 cannot import PyYAML"
    assert_output_contains "Use a registry-center or orchestration-center venv python."
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
}

test_offline_llm_venv_python_without_pyyaml_exits_with_an_error() {
    install_registry
    make_venv_python "${REG_NAME}" fail
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 1
    assert_output_contains "cannot import PyYAML"
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
}

# -----------------------------------------------------------------------------
# non-interactive mode — happy paths
# -----------------------------------------------------------------------------

test_offline_llm_noninteractive_writes_both_targets() {
    install_both
    run_script "${SCRIPT}" --model gpt-4o-mini --url https://llm.example.com/v1 \
        --api-key sk-live-0123456789 --no-validate
    assert_exit 0
    assert_output_contains "targets:  registry + orchestration"
    assert_output_contains "validate: false"
    assert_output_contains "[SKIP] LLM validation skipped (--no-validate)."
    assert_output_contains "Updated: 2 file(s)"
    assert_output_contains "Stop the running services and re-run ./install.sh"
    assert_configured "$(reg_dir)" gpt-4o-mini https://llm.example.com/v1 sk-live-0123456789
    assert_configured "$(orc_dir)" gpt-4o-mini https://llm.example.com/v1 sk-live-0123456789
    assert_stub_not_called curl
}

test_offline_llm_noninteractive_keeps_comments_and_other_models() {
    install_both
    run_script "${SCRIPT}" --model gpt-4o-mini --url https://llm.example.com/v1 \
        --api-key sk-live-0123456789 --no-validate
    assert_exit 0
    assert_file_contains "$(reg_yaml)" "# Rendered by install.sh"
    assert_file_contains "$(reg_yaml)" 'model: "old-embedding"'
    assert_file_contains "$(reg_yaml)" "provider: openai_compatible"
    assert_file_contains "$(reg_env)" "OPENAN_LOG_LEVEL=INFO"
    assert_file_contains "$(reg_env)" "OPENAN_DATA_DIR=/var/lib/openan"
}

test_offline_llm_noninteractive_registry_only() {
    install_both
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "targets:  registry"
    assert_output_contains "Updated: 1 file(s)"
    assert_configured "$(reg_dir)" m https://u/v1 key-abcdefgh
    assert_file_contains "$(orc_yaml)" 'model: "old-model"'
}

test_offline_llm_noninteractive_orchestration_only() {
    install_both
    run_script "${SCRIPT}" --orc --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "targets:  orchestration"
    assert_output_contains "Updated: 1 file(s)"
    assert_configured "$(orc_dir)" m https://u/v1 key-abcdefgh
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
}

test_offline_llm_api_key_from_environment_variable() {
    install_registry
    RUN_ENV=("LLM_API_KEY=env-key-0123456789")
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --no-validate
    assert_exit 0
    assert_output_contains "api_key:  env-...6789 (length=18)"
    assert_configured "$(reg_dir)" m https://u/v1 env-key-0123456789
}

test_offline_llm_api_key_flag_overrides_environment_variable() {
    install_registry
    RUN_ENV=("LLM_API_KEY=env-key-0123456789")
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key flag-key-9876543 --no-validate
    assert_exit 0
    assert_runtime_key "$(reg_env)" flag-key-9876543
    assert_file_not_contains "$(reg_env)" "env-key-0123456789"
}

test_offline_llm_short_api_key_is_masked_as_stars() {
    install_registry
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key abcd1234 --no-validate
    assert_exit 0
    assert_output_contains "api_key:  *** (length=8)"
    assert_output_contains "  API Key: ***"
    assert_runtime_key "$(reg_env)" abcd1234
}

test_offline_llm_long_api_key_is_masked_with_first_and_last_four() {
    install_registry
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key sk-live-0123456789 --no-validate
    assert_exit 0
    assert_output_contains "api_key:  sk-l...6789 (length=18)"
    assert_output_contains "  API Key: sk-l...6789"
    assert_output_not_contains "sk-live-0123456789"
}

test_offline_llm_runtime_env_without_existing_key_gets_one_appended() {
    install_registry block no-key
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_runtime_key "$(reg_env)" key-abcdefgh
    assert_file_contains "$(reg_env)" "OPENAN_LOG_LEVEL=INFO"
}

test_offline_llm_chat_entry_is_inserted_when_models_yaml_has_none() {
    install_registry no-chat
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_chat_entry "$(reg_yaml)" m https://u/v1
    assert_file_contains "$(reg_yaml)" 'model: "old-embedding"'
}

test_offline_llm_chat_entry_is_created_when_models_is_empty() {
    install_registry empty-models
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_chat_entry "$(reg_yaml)" m https://u/v1
}

test_offline_llm_flow_style_models_yaml_is_rewritten_without_comments() {
    install_registry flow
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "models.yaml is not block style; rewritten without comments."
    assert_file_contains "$(reg_yaml)" "model: m"
    assert_file_contains "$(reg_yaml)" "url: https://u/v1"
    assert_file_contains "$(reg_yaml)" "api_key_env: LLM_CHAT_API_KEY"
    assert_runtime_key "$(reg_env)" key-abcdefgh
}

test_offline_llm_orchestration_dotenv_is_kept_in_step() {
    install_orchestration
    printf 'EXISTING=1\nA2AT_LLM_MODEL=old\n' > "$(orc_dir)/.env"
    run_script "${SCRIPT}" --orc --model gpt-4o-mini --url https://llm.example.com/v1 \
        --api-key sk-live-0123456789 --no-validate
    assert_exit 0
    assert_output_contains "A2AT_LLM_*"
    assert_file_contains "$(orc_dir)/.env" "EXISTING=1"
    assert_file_contains "$(orc_dir)/.env" "A2AT_LLM_PROVIDER=openai"
    assert_file_contains "$(orc_dir)/.env" "A2AT_LLM_MODEL=gpt-4o-mini"
    assert_file_contains "$(orc_dir)/.env" "A2AT_LLM_API_KEY=sk-live-0123456789"
    assert_file_contains "$(orc_dir)/.env" "A2AT_LLM_BASE_URL=https://llm.example.com/v1"
}

test_offline_llm_orchestration_dotenv_base_url_drops_the_chat_completions_suffix() {
    install_orchestration
    run_script "${SCRIPT}" --orc --model m --url https://llm.example.com/v1/chat/completions \
        --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_file_contains "$(orc_dir)/.env" "A2AT_LLM_BASE_URL=https://llm.example.com/v1"
}

test_offline_llm_orchestration_dotenv_is_not_written_for_unusable_values() {
    install_orchestration
    run_script "${SCRIPT}" --orc --model "gpt 4o mini" --url https://llm.example.com/v1 \
        --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "not updated: a value cannot be written as a .env line"
    assert_file_absent "$(orc_dir)/.env"
    assert_file_contains "$(orc_yaml)" 'model: "gpt 4o mini"'
}

test_offline_llm_registry_dotenv_is_never_touched() {
    install_registry
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_file_absent "$(reg_dir)/.env"
}

# -----------------------------------------------------------------------------
# non-interactive mode — validation
# -----------------------------------------------------------------------------

test_offline_llm_validation_success_http_200() {
    install_both
    stub_curl "200"
    run_script "${SCRIPT}" --model m --url https://llm.example.com/v1 --api-key key-abcdefgh --validate
    assert_exit 0
    assert_output_contains "  [TEST] Validating LLM connection..."
    assert_output_contains "URL:   https://llm.example.com/v1/chat/completions"
    assert_output_contains "[OK] LLM API validation successful (HTTP 200)."
    assert_output_contains "validate: true"
    assert_stub_called curl "-X POST https://llm.example.com/v1/chat/completions"
    assert_stub_called curl "Authorization: Bearer key-abcdefgh"
    assert_configured "$(reg_dir)" m https://llm.example.com/v1 key-abcdefgh
    assert_configured "$(orc_dir)" m https://llm.example.com/v1 key-abcdefgh
}

test_offline_llm_validation_success_http_201() {
    install_registry
    stub_curl "201"
    run_script "${SCRIPT}" --reg --model m --url https://llm.example.com/v1 --api-key key-abcdefgh
    assert_exit 0
    assert_output_contains "[OK] LLM API validation successful (HTTP 201)."
    assert_configured "$(reg_dir)" m https://llm.example.com/v1 key-abcdefgh
}

test_offline_llm_validation_url_already_ends_with_chat_completions() {
    install_registry
    stub_curl "200"
    run_script "${SCRIPT}" --reg --model m --url https://llm.example.com/v1/chat/completions \
        --api-key key-abcdefgh
    assert_exit 0
    assert_output_contains "URL:   https://llm.example.com/v1/chat/completions"
    assert_output_not_contains "/chat/completions/chat/completions"
    assert_stub_called curl "-X POST https://llm.example.com/v1/chat/completions -H"
}

test_offline_llm_validation_url_with_trailing_slash() {
    install_registry
    stub_curl "200"
    run_script "${SCRIPT}" --reg --model m --url https://llm.example.com/v1/ --api-key key-abcdefgh
    assert_exit 0
    assert_output_contains "URL:   https://llm.example.com/v1/chat/completions"
}

test_offline_llm_validation_authentication_failure_http_401() {
    install_registry
    stub_curl '401|{"error":"invalid api key"}'
    run_script "${SCRIPT}" --reg --model m --url https://llm.example.com/v1 --api-key key-abcdefgh
    assert_exit 1
    assert_output_contains "[ERROR] Authentication failed (HTTP 401)"
    assert_output_contains 'Response: {"error":"invalid api key"}'
    assert_output_contains "[ERROR] LLM validation failed. Configuration was NOT written."
    assert_output_contains "Use --no-validate to skip validation."
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
    assert_file_contains "$(reg_env)" "LLM_CHAT_API_KEY=old-key-value"
}

test_offline_llm_validation_authentication_failure_http_403() {
    install_registry
    stub_curl "403"
    run_script "${SCRIPT}" --reg --model m --url https://llm.example.com/v1 --api-key key-abcdefgh
    assert_exit 1
    assert_output_contains "[ERROR] Authentication failed (HTTP 403)"
    assert_output_not_contains "Response:"
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
}

test_offline_llm_validation_endpoint_not_found_http_404() {
    install_registry
    stub_curl '404|not found'
    run_script "${SCRIPT}" --reg --model m --url https://llm.example.com/v1 --api-key key-abcdefgh
    assert_exit 1
    assert_output_contains "[ERROR] Endpoint not found (HTTP 404)"
    assert_output_contains "Tried: https://llm.example.com/v1/chat/completions"
    assert_output_contains "Response: not found"
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
}

test_offline_llm_validation_without_curl_is_unreachable() {
    install_registry
    sysbin_hide curl
    run_script "${SCRIPT}" --reg --model m --url https://llm.example.com/v1 --api-key key-abcdefgh
    assert_exit 1
    assert_output_contains "[ERROR] Cannot connect to https://llm.example.com/v1/chat/completions."
    assert_output_contains "Please check the URL and your network connection."
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
}

test_offline_llm_validation_curl_failure_is_unreachable() {
    install_registry
    stub_fail 7 curl
    run_script "${SCRIPT}" --reg --model m --url https://llm.example.com/v1 --api-key key-abcdefgh
    assert_exit 1
    assert_output_contains "[ERROR] Cannot connect to"
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
}

test_offline_llm_validation_unexpected_http_status() {
    install_registry
    stub_curl '500|{"error":"boom"}'
    run_script "${SCRIPT}" --reg --model m --url https://llm.example.com/v1 --api-key key-abcdefgh
    assert_exit 1
    assert_output_contains "[ERROR] Validation failed (HTTP 500)."
    assert_output_contains 'Response: {"error":"boom"}'
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
}

# -----------------------------------------------------------------------------
# non-interactive mode — rejected input and write failures
# -----------------------------------------------------------------------------

test_offline_llm_url_without_scheme_is_rejected() {
    install_registry
    run_script "${SCRIPT}" --reg --model m --url llm.example.com/v1 --api-key key-abcdefgh --no-validate
    assert_exit 1
    assert_output_contains "url must be an http:// or https:// URL without embedded credentials"
    assert_output_contains "[ERROR] Failed to update"
    assert_output_contains "  Failed:  1 file(s)"
    assert_output_contains "[ERROR] No files were updated. Please check the warnings above."
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
}

test_offline_llm_url_with_embedded_credentials_is_rejected() {
    install_registry
    run_script "${SCRIPT}" --reg --model m --url https://user:secret@llm.example.com/v1 \
        --api-key key-abcdefgh --no-validate
    assert_exit 1
    assert_output_contains "without embedded credentials"
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
}

test_offline_llm_blank_model_is_rejected() {
    install_registry
    run_script "${SCRIPT}" --reg --model "   " --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 1
    assert_output_contains "model must be a non-empty string"
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
}

test_offline_llm_api_key_with_a_hash_is_rejected() {
    install_registry
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key 'key#abcdefgh' --no-validate
    assert_exit 1
    assert_output_contains "cannot be stored in openan-runtime.env"
    assert_file_contains "$(reg_env)" "LLM_CHAT_API_KEY=old-key-value"
}

test_offline_llm_invalid_models_yaml_is_reported() {
    install_registry invalid
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 1
    assert_output_contains "is not valid YAML"
    assert_output_contains "[ERROR] Failed to update"
}

test_offline_llm_models_yaml_with_an_extra_top_level_key_is_reported() {
    install_registry extra-top-level
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 1
    assert_output_contains "expected a single top-level 'models' mapping"
}

test_offline_llm_models_must_be_a_mapping() {
    install_registry models-list
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 1
    assert_output_contains "'models' must be a mapping"
}

test_offline_llm_chat_must_be_a_mapping() {
    install_registry chat-scalar
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 1
    assert_output_contains "'chat' must be a mapping"
}

test_offline_llm_duplicate_runtime_key_is_reported() {
    install_registry block duplicate-key
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 1
    assert_output_contains "duplicate LLM_CHAT_API_KEY"
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
}

test_offline_llm_partial_failure_reports_both_counts() {
    install_registry
    install_orchestration invalid
    run_script "${SCRIPT}" --reg --orc --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "  Updated: 1 file(s)"
    assert_output_contains "  Failed:  1 file(s)"
    assert_configured "$(reg_dir)" m https://u/v1 key-abcdefgh
    assert_output_not_contains "[ERROR] No files were updated."
}

# The Step 0 pre-check already guarantees that both managed files exist, so the
# checks inside write_config are only reachable when a file disappears between
# the pre-check and the write. The curl stub (run during validation, i.e. after
# the pre-check) removes it to simulate exactly that.
test_offline_llm_write_config_detects_a_models_yaml_that_vanished() {
    install_registry
    stub curl <<EOF
rm -f "$(reg_yaml)"
printf '200'
exit 0
EOF
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh
    assert_exit 1
    assert_output_contains "[OK] LLM API validation successful (HTTP 200)."
    assert_output_contains "[WARN] $(reg_yaml) not found, skipping."
    assert_output_contains "(Is the corresponding project installed?)"
    assert_output_contains "  Failed:  1 file(s)"
    assert_output_contains "[ERROR] No files were updated. Please check the warnings above."
}

test_offline_llm_write_config_detects_a_runtime_env_that_vanished() {
    install_registry
    stub curl <<EOF
rm -f "$(reg_env)"
printf '200'
exit 0
EOF
    run_script "${SCRIPT}" --reg --model m --url https://u/v1 --api-key key-abcdefgh
    assert_exit 1
    assert_output_contains "is missing; re-run install.sh to render the private runtime env."
    assert_output_contains "  Failed:  1 file(s)"
    assert_output_contains "[ERROR] No files were updated. Please check the warnings above."
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
}

# -----------------------------------------------------------------------------
# restart hints
# -----------------------------------------------------------------------------

test_offline_llm_restart_hint_lists_both_services() {
    install_both
    make_systemd_unit openan-registry-center.service
    make_systemd_unit openan-orchestration-center.service
    run_script "${SCRIPT}" --reg --orc --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "[RESTART] The services read models.yaml"
    assert_output_contains "sudo systemctl restart openan-registry-center"
    assert_output_contains "sudo systemctl restart openan-orchestration-center"
}

test_offline_llm_restart_hint_lists_only_the_registry_service() {
    install_both
    make_systemd_unit openan-registry-center.service
    run_script "${SCRIPT}" --reg --orc --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "sudo systemctl restart openan-registry-center"
    assert_output_not_contains "sudo systemctl restart openan-orchestration-center"
}

test_offline_llm_restart_hint_lists_only_the_orchestration_service() {
    install_both
    make_systemd_unit openan-orchestration-center.service
    run_script "${SCRIPT}" --reg --orc --model m --url https://u/v1 --api-key key-abcdefgh --no-validate
    assert_exit 0
    assert_output_contains "sudo systemctl restart openan-orchestration-center"
    assert_output_not_contains "sudo systemctl restart openan-registry-center"
}

# -----------------------------------------------------------------------------
# interactive mode — registry
# -----------------------------------------------------------------------------

test_offline_llm_interactive_registry_only() {
    install_registry
    stub_curl "200"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-registry-0123456789\n'
    run_script_tty "${SCRIPT}" --reg
    assert_exit 0
    assert_output_contains "[CONFIG] === Registry Center LLM Configuration ==="
    assert_output_contains "[OK] Registry config -> model=gpt-4o-mini, url=https://llm.example.com/v1, key=sk-r...6789"
    assert_output_contains "  Registry:        model=gpt-4o-mini, key=sk-r...6789"
    assert_output_contains "  Updated: 1 file(s)"
    assert_output_not_contains "sk-registry-0123456789"
    assert_configured "$(reg_dir)" gpt-4o-mini https://llm.example.com/v1 sk-registry-0123456789
}

test_offline_llm_interactive_registry_retry_then_success() {
    install_registry
    stub_curl "401" "200"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-bad-000000000000\n' \
        "Model [" 'gpt-4o\n' \
        "API URL [" 'https://llm2.example.com/v1\n' \
        "API key [***]" 'sk-good-111111111111\n'
    run_script_tty "${SCRIPT}" --reg
    assert_exit 0
    assert_output_contains "[ERROR] Authentication failed (HTTP 401)"
    assert_output_contains "[RETRY] Please re-enter LLM configuration."
    assert_output_contains "(Type 'skip' at any prompt to bypass validation)"
    assert_output_contains "[OK] LLM API validation successful (HTTP 200)."
    assert_configured "$(reg_dir)" gpt-4o https://llm2.example.com/v1 sk-good-111111111111
}

test_offline_llm_interactive_registry_retry_keeps_the_previous_values() {
    install_registry
    stub_curl "404" "200"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-bad-000000000000\n' \
        "Model [" '\n' \
        "API URL [" '\n' \
        "API key [***]" 'sk-good-111111111111\n'
    run_script_tty "${SCRIPT}" --reg
    assert_exit 0
    assert_output_contains "[ERROR] Endpoint not found (HTTP 404)"
    assert_output_contains "[OK] LLM API validation successful (HTTP 200)."
    assert_configured "$(reg_dir)" gpt-4o-mini https://llm.example.com/v1 sk-good-111111111111
}

test_offline_llm_interactive_skip_at_the_model_prompt() {
    install_registry
    stub_curl "401"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-bad-000000000000\n' \
        "Model [" 'skip\n'
    run_script_tty "${SCRIPT}" --reg
    assert_exit 0
    assert_output_contains "[WARN] Validation skipped. The configuration may not work correctly."
    assert_configured "$(reg_dir)" gpt-4o-mini https://llm.example.com/v1 sk-bad-000000000000
}

test_offline_llm_interactive_skip_at_the_url_prompt() {
    install_registry
    stub_curl "500"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-bad-000000000000\n' \
        "Model [" '\n' \
        "API URL [" 'skip\n'
    run_script_tty "${SCRIPT}" --reg
    assert_exit 0
    assert_output_contains "[WARN] Validation skipped. The configuration may not work correctly."
    assert_configured "$(reg_dir)" gpt-4o-mini https://llm.example.com/v1 sk-bad-000000000000
}

test_offline_llm_interactive_skip_at_the_key_prompt() {
    install_registry
    stub_curl "404"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-bad-000000000000\n' \
        "Model [" '\n' \
        "API URL [" '\n' \
        "API key [***]" 'skip\n'
    run_script_tty "${SCRIPT}" --reg
    assert_exit 0
    assert_output_contains "[WARN] Validation skipped. The configuration may not work correctly."
    assert_configured "$(reg_dir)" gpt-4o-mini https://llm.example.com/v1 sk-bad-000000000000
}

test_offline_llm_interactive_without_api_key_skips_validation_and_write() {
    install_registry
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" '\n'
    run_script_tty "${SCRIPT}" --reg
    assert_exit 0
    assert_output_contains "[WARN] No API key provided. Skipping validation."
    assert_output_contains "[WARN] No API key set for registry."
    assert_output_contains "[WARN] No API key for registry-center. Skipping the models.yaml and runtime env update."
    assert_output_contains "Run configure_llm.sh --reg later after obtaining an API key."
    assert_output_contains " LLM configuration skipped"
    assert_output_contains "[SKIP] LLM configuration skipped. No files were updated."
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
    assert_file_contains "$(reg_env)" "LLM_CHAT_API_KEY=old-key-value"
}

test_offline_llm_interactive_empty_answers_skip_everything() {
    install_both
    tty_steps "Enter LLM model name" '\n' \
        "Enter LLM API URL" '\n' \
        "Enter your API key" '\n' \
        "Registry validation failed" '\n'
    run_script_tty "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "[WARN] No API key for registry-center."
    assert_output_contains "[SKIP] Orchestration configuration skipped."
    assert_output_contains "  Updated: 0 file(s)"
    assert_output_contains "[SKIP] LLM configuration skipped. No files were updated."
    assert_file_contains "$(orc_yaml)" 'model: "old-model"'
}

test_offline_llm_interactive_write_failure_is_reported() {
    install_registry
    tty_steps "Enter LLM model name" '\n' \
        "Enter LLM API URL" '\n' \
        "Enter your API key" 'key-abcdefgh\n'
    run_script_tty "${SCRIPT}" --reg --no-validate
    assert_exit 1
    assert_output_contains "model must be a non-empty string"
    assert_output_contains "  Failed:  1 file(s)"
    assert_output_contains "[ERROR] No files were updated. Please check the warnings above."
}

test_offline_llm_interactive_defaults_come_from_the_flags() {
    install_registry
    stub_curl "200"
    tty_steps "Enter LLM model name" '\n' \
        "Enter LLM API URL" '\n' \
        "Enter your API key" 'sk-flag-0123456789\n'
    run_script_tty "${SCRIPT}" --reg --model gpt-default --url https://default.example.com/v1
    assert_exit 0
    assert_output_contains "Enter LLM model name [gpt-default]"
    assert_output_contains "Enter LLM API URL [https://default.example.com/v1]"
    assert_configured "$(reg_dir)" gpt-default https://default.example.com/v1 sk-flag-0123456789
}

test_offline_llm_interactive_key_prompt_falls_back_to_the_environment_key() {
    install_registry
    stub_curl "200"
    RUN_ENV=("LLM_API_KEY=env-key-0123456789")
    tty_steps "Enter LLM model name" '\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter API key [***]" '\n'
    run_script_tty "${SCRIPT}" --reg --model gpt-default
    assert_exit 0
    assert_output_contains "Enter API key [***]"
    assert_runtime_key "$(reg_env)" env-key-0123456789
}

test_offline_llm_interactive_masked_key_supports_backspace() {
    install_registry
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-abcdefg\bX\n'
    run_script_tty "${SCRIPT}" --reg --no-validate
    assert_exit 0
    assert_runtime_key "$(reg_env)" sk-abcdefX
    assert_output_contains "key=sk-a...defX"
}

test_offline_llm_interactive_masked_key_backspace_on_empty_value() {
    install_registry
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" '\bAB\n'
    run_script_tty "${SCRIPT}" --reg --no-validate
    assert_exit 0
    assert_runtime_key "$(reg_env)" AB
    assert_output_contains "key=***"
}

test_offline_llm_interactive_no_validate_skips_curl() {
    install_registry
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-registry-0123456789\n'
    run_script_tty "${SCRIPT}" --reg --no-validate
    assert_exit 0
    assert_output_contains "[SKIP] Validation skipped (--no-validate)."
    assert_stub_not_called curl
    assert_configured "$(reg_dir)" gpt-4o-mini https://llm.example.com/v1 sk-registry-0123456789
}

# -----------------------------------------------------------------------------
# interactive mode — both projects
# -----------------------------------------------------------------------------

test_offline_llm_interactive_both_reuses_the_registry_config() {
    install_both
    stub_curl "200" "200"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-shared-0123456789\n' \
        "Use same LLM config for orchestration?" 'y\n'
    run_script_tty "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "[CONFIG] === Orchestration Center LLM Configuration ==="
    assert_output_contains "[OK] Using same config: model=gpt-4o-mini, url=https://llm.example.com/v1, key=sk-s...6789"
    assert_output_contains "  Orchestration:   (same as registry)"
    assert_output_contains "  Updated: 2 file(s)"
    assert_configured "$(reg_dir)" gpt-4o-mini https://llm.example.com/v1 sk-shared-0123456789
    assert_configured "$(orc_dir)" gpt-4o-mini https://llm.example.com/v1 sk-shared-0123456789
}

test_offline_llm_interactive_reuse_is_the_default_answer() {
    install_both
    stub_curl "200" "200"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-shared-0123456789\n' \
        "Use same LLM config for orchestration?" '\n'
    run_script_tty "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "[OK] Using same config"
    assert_output_contains "  Orchestration:   (same as registry)"
}

test_offline_llm_interactive_reuse_declined_configures_orchestration_separately() {
    install_both
    stub_curl "200" "200"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-registry-0123456789\n' \
        "Use same LLM config for orchestration?" 'n\n' \
        "Enter LLM model name" 'claude-3\n' \
        "Enter LLM API URL" 'https://orc.example.com/v1\n' \
        "Enter your API key" 'sk-orch-9876543210\n'
    run_script_tty "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "  Orchestration:   model=claude-3, key=sk-o...3210"
    assert_configured "$(reg_dir)" gpt-4o-mini https://llm.example.com/v1 sk-registry-0123456789
    assert_configured "$(orc_dir)" claude-3 https://orc.example.com/v1 sk-orch-9876543210
}

test_offline_llm_interactive_reused_config_validation_failure_still_writes() {
    install_both
    stub_curl "200" "401"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-shared-0123456789\n' \
        "Use same LLM config for orchestration?" 'y\n'
    run_script_tty "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "[WARN] Validation failed for reused config."
    assert_output_contains "Config will still be written. You may reconfigure later."
    assert_output_contains "  Updated: 2 file(s)"
    assert_configured "$(orc_dir)" gpt-4o-mini https://llm.example.com/v1 sk-shared-0123456789
}

test_offline_llm_interactive_reuse_without_validation() {
    install_both
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-shared-0123456789\n' \
        "Use same LLM config for orchestration?" 'y\n'
    run_script_tty "${SCRIPT}" --reg --orc --no-validate
    assert_exit 0
    assert_output_contains "[OK] Using same config"
    assert_stub_not_called curl
    assert_configured "$(orc_dir)" gpt-4o-mini https://llm.example.com/v1 sk-shared-0123456789
}

test_offline_llm_interactive_orchestration_only() {
    install_orchestration
    stub_curl "200"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-orch-9876543210\n'
    run_script_tty "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "[CONFIG] === Orchestration Center LLM Configuration ==="
    assert_output_not_contains "Registry Center LLM Configuration"
    assert_output_not_contains "Use same LLM config for orchestration?"
    assert_output_contains "  Orchestration:   model=gpt-4o-mini, key=sk-o...3210"
    assert_configured "$(orc_dir)" gpt-4o-mini https://llm.example.com/v1 sk-orch-9876543210
}

test_offline_llm_interactive_orchestration_retry_then_success() {
    install_orchestration
    stub_curl "500" "200"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-bad-000000000000\n' \
        "Model [" 'gpt-4o\n' \
        "API URL [" 'https://llm2.example.com/v1\n' \
        "API key [***]" 'sk-good-111111111111\n'
    run_script_tty "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "[RETRY] Please re-enter LLM configuration."
    assert_output_contains "[OK] LLM API validation successful (HTTP 200)."
    assert_configured "$(orc_dir)" gpt-4o https://llm2.example.com/v1 sk-good-111111111111
}

test_offline_llm_interactive_orchestration_retry_keeps_the_previous_values() {
    install_orchestration
    stub_curl "403" "200"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-bad-000000000000\n' \
        "Model [" '\n' \
        "API URL [" '\n' \
        "API key [***]" 'sk-good-111111111111\n'
    run_script_tty "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "[ERROR] Authentication failed (HTTP 403)"
    assert_configured "$(orc_dir)" gpt-4o-mini https://llm.example.com/v1 sk-good-111111111111
}

test_offline_llm_interactive_orchestration_skip_at_the_model_prompt() {
    install_orchestration
    stub_curl "401"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-bad-000000000000\n' \
        "Model [" 'skip\n'
    run_script_tty "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "[WARN] Validation skipped."
    assert_configured "$(orc_dir)" gpt-4o-mini https://llm.example.com/v1 sk-bad-000000000000
}

test_offline_llm_interactive_orchestration_skip_at_the_url_prompt() {
    install_orchestration
    stub_curl "401"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-bad-000000000000\n' \
        "Model [" '\n' \
        "API URL [" 'skip\n'
    run_script_tty "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "[WARN] Validation skipped."
    assert_configured "$(orc_dir)" gpt-4o-mini https://llm.example.com/v1 sk-bad-000000000000
}

test_offline_llm_interactive_orchestration_skip_at_the_key_prompt() {
    install_orchestration
    stub_curl "401"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-bad-000000000000\n' \
        "Model [" '\n' \
        "API URL [" '\n' \
        "API key [***]" 'skip\n'
    run_script_tty "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "[WARN] Validation skipped."
    assert_configured "$(orc_dir)" gpt-4o-mini https://llm.example.com/v1 sk-bad-000000000000
}

test_offline_llm_interactive_orchestration_without_api_key() {
    install_orchestration
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" '\n'
    run_script_tty "${SCRIPT}" --orc
    assert_exit 0
    assert_output_contains "[WARN] No API key provided. Skipping validation."
    assert_output_contains "[WARN] No API key set for orchestration."
    assert_output_contains "[WARN] No API key for orchestration-center."
    assert_output_contains "Run configure_llm.sh --orc later after obtaining an API key."
    assert_output_contains "[SKIP] LLM configuration skipped. No files were updated."
}

test_offline_llm_interactive_orchestration_key_prompt_falls_back_to_the_environment_key() {
    install_orchestration
    stub_curl "200"
    RUN_ENV=("LLM_API_KEY=env-key-0123456789")
    tty_steps "Enter LLM model name" '\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter API key [***]" '\n'
    run_script_tty "${SCRIPT}" --orc --model gpt-default
    assert_exit 0
    assert_output_contains "Enter API key [***]"
    assert_runtime_key "$(orc_env)" env-key-0123456789
}

test_offline_llm_interactive_orchestration_no_validate_skips_curl() {
    install_orchestration
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-orch-9876543210\n'
    run_script_tty "${SCRIPT}" --orc --no-validate
    assert_exit 0
    assert_output_contains "[SKIP] Validation skipped (--no-validate)."
    assert_stub_not_called curl
    assert_configured "$(orc_dir)" gpt-4o-mini https://llm.example.com/v1 sk-orch-9876543210
}

# -----------------------------------------------------------------------------
# interactive mode — registry validation failed
# -----------------------------------------------------------------------------

test_offline_llm_interactive_continues_to_orchestration_after_failed_validation() {
    install_both
    stub_curl "200"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" '\n' \
        "Registry validation failed" 'y\n' \
        "Enter LLM model name" 'claude-3\n' \
        "Enter LLM API URL" 'https://orc.example.com/v1\n' \
        "Enter your API key" 'sk-orch-9876543210\n'
    run_script_tty "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Registry validation failed. Continue to orchestration?"
    assert_output_contains "[OK] Continuing to orchestration configuration."
    assert_output_contains "  Updated: 1 file(s)"
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
    assert_configured "$(orc_dir)" claude-3 https://orc.example.com/v1 sk-orch-9876543210
}

test_offline_llm_interactive_declines_orchestration_after_failed_validation() {
    install_both
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" '\n' \
        "Registry validation failed" 'n\n'
    run_script_tty "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "Registry validation failed. Continue to orchestration?"
    assert_output_contains "[SKIP] Orchestration configuration skipped."
    assert_output_contains " LLM configuration skipped"
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
    assert_file_contains "$(orc_yaml)" 'model: "old-model"'
}

test_offline_llm_interactive_yes_word_continues_to_orchestration() {
    install_both
    stub_curl "200"
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" '\n' \
        "Registry validation failed" 'YES\n' \
        "Enter LLM model name" 'claude-3\n' \
        "Enter LLM API URL" 'https://orc.example.com/v1\n' \
        "Enter your API key" 'sk-orch-9876543210\n'
    run_script_tty "${SCRIPT}" --reg --orc
    assert_exit 0
    assert_output_contains "[OK] Continuing to orchestration configuration."
    assert_configured "$(orc_dir)" claude-3 https://orc.example.com/v1 sk-orch-9876543210
}

test_offline_llm_interactive_registry_write_failure_with_orchestration_success() {
    install_registry invalid
    install_orchestration
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-registry-0123456789\n' \
        "Use same LLM config for orchestration?" 'y\n'
    run_script_tty "${SCRIPT}" --reg --orc --no-validate
    assert_exit 0
    assert_output_contains "is not valid YAML"
    assert_output_contains "  Updated: 1 file(s)"
    assert_output_contains "  Failed:  1 file(s)"
    assert_configured "$(orc_dir)" gpt-4o-mini https://llm.example.com/v1 sk-registry-0123456789
}

test_offline_llm_interactive_orchestration_write_failure_is_reported() {
    install_orchestration invalid
    tty_steps "Enter LLM model name" 'gpt-4o-mini\n' \
        "Enter LLM API URL" 'https://llm.example.com/v1\n' \
        "Enter your API key" 'sk-orch-9876543210\n'
    run_script_tty "${SCRIPT}" --orc --no-validate
    assert_exit 1
    assert_output_contains "is not valid YAML"
    assert_output_contains "[ERROR] Failed to update"
    assert_output_contains "  Failed:  1 file(s)"
    assert_output_contains "[ERROR] No files were updated. Please check the warnings above."
}

# -----------------------------------------------------------------------------
# interactive mode without a terminal
# -----------------------------------------------------------------------------

test_offline_llm_interactive_without_a_terminal_cannot_read_the_answers() {
    install_registry
    run_script "${SCRIPT}" --reg
    assert_exit_nonzero
    assert_output_contains "=== Registry Center LLM Configuration ==="
    assert_output_contains "/dev/tty"
    assert_file_contains "$(reg_yaml)" 'model: "old-model"'
    assert_file_contains "$(reg_env)" "LLM_CHAT_API_KEY=old-key-value"
}

run_tests "$@"
