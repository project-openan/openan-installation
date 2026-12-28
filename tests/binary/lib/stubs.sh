#!/usr/bin/env bash
# =============================================================================
# Stub and PATH helpers for the binary installer tests.
#
# The script under test runs with an empty environment and
#   PATH=<case stub dir>:<case sysbin dir>
# so a case decides, per command, whether it is
#   * a stub with scripted behaviour   -> stub / stub_noop / stub_fail / ...
#   * the real tool                    -> sysbin_link (done by default)
#   * missing entirely                 -> sysbin_hide
# which is what makes the "command not available" branches of the installers
# reachable without touching the host.
# =============================================================================

# Real tools linked into the per-case sysbin by default. Everything that can
# change the host (systemctl, nginx, apt-get, databases, curl, ...) is
# deliberately absent: a case must stub it explicitly.
DEFAULT_SYSBIN_COMMANDS="bash sh env printenv cat cp mv rm rmdir mkdir chmod chown ln ls find sed awk gawk grep egrep fgrep sort uniq tr head tail wc cut paste date sleep mktemp dirname basename readlink realpath stat tee touch id uname hostname tar gzip gunzip bzip2 xz sha256sum sha512sum md5sum shasum openssl python3 python python3.12 node npm git jq ps kill pkill pgrep ss netstat lsof fuser flock nohup setsid getent dig host nslookup ip ifconfig mount umount df du free nproc arch logger pip3 seq xargs which comm diff cmp install od dd base64 expr nl rev timeout stty"


sysbin_init() {
    local command_name
    for command_name in ${DEFAULT_SYSBIN_COMMANDS}; do
        sysbin_link "${command_name}"
    done
    # The suite runs as root in CI and in the reference container, so sudo is
    # a transparent wrapper; a case that needs different behaviour stubs it.
    sysbin_add sudo <<'EOF'
exec "$@"
EOF
}

# sysbin_link <command>... — expose the real tool on the sandbox PATH.
sysbin_link() {
    local command_name src
    for command_name in "$@"; do
        src="$(command -v "${command_name}" 2>/dev/null || true)"
        if [ -n "${src}" ]; then
            ln -sf "${src}" "${SYSBIN_DIR}/${command_name}"
        fi
    done
}

# sysbin_hide <command>... — make the tool unavailable (command -v fails).
sysbin_hide() {
    local command_name
    for command_name in "$@"; do
        rm -f "${SYSBIN_DIR}/${command_name}"
    done
}

# sysbin_add <name> — add a custom executable (body on stdin) to the sysbin.
sysbin_add() {
    local name="$1"
    {
        echo '#!/usr/bin/env bash'
        cat
    } > "${SYSBIN_DIR}/${name}"
    chmod +x "${SYSBIN_DIR}/${name}"
}

# -----------------------------------------------------------------------------
# stubs (take precedence over sysbin, shadowing the real tool)
# -----------------------------------------------------------------------------

# stub <name> — write a stub whose body is read from stdin.
# Every stub appends "<name> <args>" to the case stub log first.
stub() {
    local name="$1"
    {
        echo '#!/usr/bin/env bash'
        printf 'printf "%%s %%s\\n" "%s" "$*" >> "%s"\n' "${name}" "${STUB_LOG}"
        cat
    } > "${STUB_DIR}/${name}"
    chmod +x "${STUB_DIR}/${name}"
}

# stub_noop <command>... — succeed silently.
stub_noop() {
    local name
    for name in "$@"; do
        stub "${name}" <<'EOF'
exit 0
EOF
    done
}

# stub_fail <exit-code> <command>... — fail with the given status.
stub_fail() {
    local code="$1"
    shift
    local name
    for name in "$@"; do
        stub "${name}" <<EOF
echo "${name}: simulated failure" >&2
exit ${code}
EOF
    done
}

# stub_echo <text> <command>... — print text on stdout and succeed.
stub_echo() {
    local text="$1"
    shift
    local name
    for name in "$@"; do
        stub "${name}" <<EOF
printf '%s\n' "${text}"
exit 0
EOF
    done
}

# stub_file <file> <command>... — print the contents of a file and succeed.
stub_file() {
    local file="$1"
    shift
    local name
    for name in "$@"; do
        stub "${name}" <<EOF
cat "${file}"
exit 0
EOF
    done
}

# stub_calls — the recorded stub invocations, one per line.
stub_calls() {
    cat "${STUB_LOG}"
}
