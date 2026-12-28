#!/usr/bin/env bash
# =============================================================================
# binary/offline-install/uninstall.sh — two-level offline uninstall.
#
# Every case runs the real script in a sandbox copy with a controlled PATH:
# port discovery (ss/lsof/fuser), systemd, nginx, the bundled offline database
# under .openan/ and the installation record are all stubs or fixtures, so no
# host state is involved.
#
# The offline variant colourises nearly every message with `echo -e`, so the
# assertions below strip the ANSI sequences first (assert_plain_contains).
# =============================================================================
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/harness.sh"

SCRIPT="offline-install/uninstall.sh"
WORK="offline-install"
STATE_FILE=""
SPAWNED_PID=""
REAL_RM=""
REAL_MV=""
ESC="$(printf '\033')"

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
# fixtures
# -----------------------------------------------------------------------------

work_path() { sandbox_path "${WORK}/$1"; }

db_root() { work_path .openan; }

state_write() {
    STATE_FILE="$(work_path .openan-install-state)"
    : > "${STATE_FILE}"
    local line
    for line in "$@"; do
        printf '%s\n' "${line}" >> "${STATE_FILE}"
    done
}

# make_service_dir <name> — a service directory with the runtime directories
# the default level keeps and the products it removes.
make_service_dir() {
    local dir
    dir="$(work_path "$1")"
    mkdir -p "${dir}/etc/conf" "${dir}/data" "${dir}/log" "${dir}/src" "${dir}/venv"
    echo "config" > "${dir}/etc/conf/server.conf"
    echo "data" > "${dir}/data/state.db"
    echo "log" > "${dir}/log/service.log"
    echo "source" > "${dir}/src/main.py"
    echo "venv" > "${dir}/venv/pyvenv.cfg"
}

# make_offline_db <flavor> — the bundled database data directory of .openan/.
make_offline_db() {
    local flavor="$1"
    mkdir -p "$(db_root)/db/data/${flavor}" "$(db_root)/run"
    echo data > "$(db_root)/db/data/${flavor}/PG_VERSION"
}

# db_pid_file <flavor> — where the offline database records its PID.
db_pid_file() {
    if [ "$1" = "postgresql" ]; then
        printf '%s\n' "$(db_root)/db/data/postgresql/postmaster.pid"
    else
        printf '%s\n' "$(db_root)/run/$1.pid"
    fi
}

make_systemd_unit() {
    local unit="$1"
    mkdir -p /etc/systemd/system
    printf '[Unit]\nDescription=%s\n' "${unit}" > "/etc/systemd/system/${unit}"
}

make_nginx_entry() {
    mkdir -p /etc/nginx/conf.d /var/www/openan
    echo "server { }" > /etc/nginx/conf.d/openan.conf
    echo "<html>" > /var/www/openan/index.html
}

make_nginx_pki() {
    mkdir -p /etc/nginx/ssl /etc/nginx/pki/registry /etc/nginx/pki/orch
    echo cert > /etc/nginx/ssl/cert.pem
    echo key > /etc/nginx/ssl/key.pem
    echo pwd > /etc/nginx/ssl/cert_pwd
    echo bundle > /etc/nginx/pki/registry/ca.pem
    echo bundle > /etc/nginx/pki/orch/ca.pem
}

no_listeners() {
    sysbin_hide ss lsof fuser
}

# stub_ss_port <pid> <port> — ss reports one listener on <port>.
stub_ss_port() {
    printf 'LISTEN 0 4096 127.0.0.1:%s 0.0.0.0:* users:(("app",pid=%s,fd=7))\n' \
        "$2" "$1" > "${CASE_DIR}/ss.txt"
    stub ss <<EOF
cat "${CASE_DIR}/ss.txt"
EOF
}

_wait_for_spawn() {
    local i
    for i in $(seq 1 150); do
        [ -s "${CASE_DIR}/spawn.pid" ] && break
        sleep 0.1
    done
    SPAWNED_PID="$(cat "${CASE_DIR}/spawn.pid" 2>/dev/null || true)"
    for i in $(seq 1 150); do
        [ -r "/proc/${SPAWNED_PID}/cmdline" ] && break
        sleep 0.1
    done
}

# spawn_named <cmdline> — start a detached process whose /proc cmdline starts
# with <cmdline>; its parent reaps it, so kill -0 sees it disappear.
spawn_named() {
    local cmdline="$1"
    rm -f "${CASE_DIR}/spawn.pid"
    (
        bash -c 'exec -a "$1" sleep 120' _ "${cmdline}" &
        echo $! > "${CASE_DIR}/spawn.pid"
        wait
    ) &
    _wait_for_spawn
}

# spawn_named_ignoring_term <cmdline> — the same, but SIGTERM is ignored.
spawn_named_ignoring_term() {
    local cmdline="$1"
    rm -f "${CASE_DIR}/spawn.pid"
    (
        bash -c 'trap "" TERM; exec -a "$1" sleep 120' _ "${cmdline}" &
        echo $! > "${CASE_DIR}/spawn.pid"
        wait
    ) &
    _wait_for_spawn
}

# spawn_fake_database <prog> <data-dir> [ignore-term] — a process whose
# /proc cmdline contains <prog> and <data-dir>, which is what
# pid_is_database() requires of the bundled offline database.
spawn_fake_database() {
    local prog="$1" datadir="$2" ignore="${3:-no}"
    local fake="${CASE_DIR}/${prog}-fake"
    cat > "${fake}" <<'EOS'
#!/usr/bin/env bash
sleep 120
EOS
    chmod +x "${fake}"
    rm -f "${CASE_DIR}/spawn.pid"
    (
        if [ "${ignore}" = "yes" ]; then
            bash -c 'trap "" TERM; exec -a "$1" "$2" -D "$3"' \
                _ "${prog}" "${fake}" "${datadir}" &
        else
            bash -c 'exec -a "$1" "$2" -D "$3"' \
                _ "${prog}" "${fake}" "${datadir}" &
        fi
        echo $! > "${CASE_DIR}/spawn.pid"
        wait
    ) &
    _wait_for_spawn
}

process_alive() {
    [ -n "${SPAWNED_PID}" ] && [ -d "/proc/${SPAWNED_PID}" ]
}

# spawn_unreaped <cmdline> — a process whose parent never waits for it, so it
# stays a zombie after SIGTERM and SIGKILL and `kill -0` keeps succeeding.
spawn_unreaped() {
    local cmdline="$1"
    cat > "${CASE_DIR}/unreaped-parent.py" <<'EOS'
import os
import sys
import time

pid = os.fork()
if pid == 0:
    os.execv("/bin/sleep", [sys.argv[1], "120"])
with open(sys.argv[2], "w") as stream:
    stream.write(str(pid))
time.sleep(100)
EOS
    rm -f "${CASE_DIR}/spawn.pid"
    python3 "${CASE_DIR}/unreaped-parent.py" "${cmdline}" "${CASE_DIR}/spawn.pid" &
    _wait_for_spawn
}

reap_spawned() {
    [ -n "${SPAWNED_PID}" ] || return 0
    kill -9 "${SPAWNED_PID}" 2>/dev/null || true
    SPAWNED_PID=""
}

stub_systemctl_ok() {
    stub systemctl <<'EOF'
exit 0
EOF
}

stub_pgrep_nginx_running() {
    stub pgrep <<'EOF'
exit 0
EOF
}

stub_pgrep_nothing() {
    stub pgrep <<'EOF'
exit 1
EOF
}

stub_nginx_ok() {
    stub nginx <<'EOF'
exit 0
EOF
}

# make_pg_ctl <data-dir> <exit-code> — an executable pg_ctl inside .openan/ that
# records its invocation and signals the recorded PID.
make_pg_ctl() {
    local data_dir="$1" code="$2"
    mkdir -p "$(db_root)/db/postgresql/bin"
    cat > "$(db_root)/db/postgresql/bin/pg_ctl" <<EOF
#!/usr/bin/env bash
printf '%s %s\n' pg_ctl "\$*" >> "${STUB_LOG}"
pid="\$(head -n 1 "${data_dir}/postmaster.pid" 2>/dev/null || true)"
if [ -n "\$pid" ]; then
    kill "\$pid" 2>/dev/null || true
fi
exit ${code}
EOF
    chmod +x "$(db_root)/db/postgresql/bin/pg_ctl"
}

# install_fake_nginx <path> — a fake nginx binary outside PATH.
install_fake_nginx() {
    local path="$1"
    mkdir -p "$(dirname -- "${path}")"
    cat > "${path}" <<'EOS'
#!/usr/bin/env bash
case "${1:-}" in
    -t) exit 0 ;;
    -s) exit 0 ;;
esac
exit 0
EOS
    chmod +x "${path}"
}

tty_input() {
    printf '%s' "$1" > "${CASE_DIR}/tty-input"
    RUN_TTY=1
    RUN_STDIN="${CASE_DIR}/tty-input"
}

# -----------------------------------------------------------------------------
# argument handling
# -----------------------------------------------------------------------------

test_offline_help_prints_usage_and_exits_zero() {
    run_script "${SCRIPT}" --help
    assert_exit 0
    assert_output_contains "Usage: uninstall.sh [OPTIONS]"
    assert_output_contains "--purge"
}

test_offline_short_help_flag() {
    run_script "${SCRIPT}" -h
    assert_exit 0
    assert_output_contains "Show this help message and exit"
}

test_offline_unknown_option_is_rejected() {
    run_script "${SCRIPT}" --bogus
    assert_exit 1
    assert_plain_contains "Error: Unknown option: --bogus"
    assert_output_contains "Usage: uninstall.sh [OPTIONS]"
}

# -----------------------------------------------------------------------------
# confirmation handling
# -----------------------------------------------------------------------------

test_offline_default_level_without_terminal_cancels() {
    no_listeners
    stub_pgrep_nothing
    run_script "${SCRIPT}"
    assert_exit 0
    assert_plain_contains "OpenAN Uninstallation Plan"
    assert_plain_contains "Processes to kill: (none detected)"
    assert_plain_contains "Nginx to clean: (none detected)"
    assert_plain_contains "Project directories: (none detected)"
    assert_plain_contains "Level: default"
    assert_plain_contains "[CANCEL] Uninstallation aborted."
}

test_offline_purge_without_terminal_cancels_with_failure_status() {
    no_listeners
    stub_pgrep_nothing
    run_script "${SCRIPT}" --purge
    assert_exit 1
    assert_plain_contains "[CANCEL] Uninstallation aborted."
}

test_offline_default_level_confirmation_accepted_on_terminal() {
    no_listeners
    stub_pgrep_nothing
    tty_input $'y\n'
    run_script "${SCRIPT}"
    assert_exit 0
    assert_plain_contains "Uninstallation complete!"
}

test_offline_default_level_confirmation_accepted_with_yes_on_terminal() {
    no_listeners
    stub_pgrep_nothing
    tty_input $'Yes\n'
    run_script "${SCRIPT}"
    assert_exit 0
    assert_plain_contains "Uninstallation complete!"
}

test_offline_default_level_confirmation_declined_on_terminal() {
    no_listeners
    stub_pgrep_nothing
    tty_input $'n\n'
    run_script "${SCRIPT}"
    assert_exit 0
    assert_plain_contains "[CANCEL] Uninstallation aborted."
}

test_offline_purge_first_confirmation_declined_removes_nothing() {
    no_listeners
    stub_pgrep_nothing
    make_service_dir registry-center-1.0.0-linux
    tty_input $'n\n'
    run_script "${SCRIPT}" --purge
    assert_exit 1
    assert_plain_contains "[CANCEL] Uninstallation aborted."
    assert_file_exists "$(work_path registry-center-1.0.0-linux/etc/conf/server.conf)"
}

test_offline_purge_second_confirmation_declined_removes_nothing() {
    no_listeners
    stub_pgrep_nothing
    make_service_dir registry-center-1.0.0-linux
    tty_input $'y\nno\n'
    run_script "${SCRIPT}" --purge
    assert_exit 1
    assert_plain_contains "[CANCEL] Purge was not confirmed."
    assert_file_exists "$(work_path registry-center-1.0.0-linux/src/main.py)"
}

test_offline_purge_without_targets_reports_nothing_present() {
    no_listeners
    stub_pgrep_nothing
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_plain_contains "--purge: nothing of the second level is present in this directory."
    assert_plain_contains "Uninstallation complete!"
}

test_offline_plan_lists_processes_units_database_nginx_and_directories() {
    no_listeners
    stub_pgrep_nginx_running
    spawn_named "python -m agent_registry.server"
    stub_ss_port "${SPAWNED_PID}" 5000
    make_systemd_unit openan-registry-center.service
    make_offline_db postgresql
    make_nginx_entry
    make_nginx_pki
    mkdir -p /etc/nginx/sites-available
    echo backup > /etc/nginx/sites-available/default.openan-bak
    make_service_dir registry-center-1.0.0-linux
    run_script "${SCRIPT}"
    assert_exit 0
    assert_plain_contains "Processes to kill:"
    assert_plain_contains "kill PID ${SPAWNED_PID} (port 5000, registry-center)"
    assert_plain_contains "Systemd units to disable/stop:"
    assert_plain_contains "disable and stop openan-registry-center.service"
    assert_plain_contains "Database:"
    assert_plain_contains "stop the bundled offline database"
    assert_plain_contains "Nginx to clean:"
    assert_plain_contains "reload nginx"
    assert_plain_contains "delete /etc/nginx/conf.d/openan.conf"
    assert_plain_contains "delete /var/www/openan/ (static web entry)"
    assert_plain_contains "restore the nginx default site"
    assert_plain_contains "keep /etc/nginx/ssl/ certificates"
    assert_plain_contains "Project directories:"
    assert_plain_contains "delete everything except etc/, data/ and log/"
    assert_plain_contains "Environment tools (Python, Node.js, npm, nginx) will be PRESERVED."
    assert_plain_contains "[CANCEL] Uninstallation aborted."
    reap_spawned
}

test_offline_purge_plan_lists_the_second_level_targets() {
    no_listeners
    stub_pgrep_nothing
    make_service_dir registry-center-1.0.0-linux
    make_offline_db postgresql
    make_nginx_pki
    make_systemd_unit openan-registry-center.service
    echo "PROJECT_NAME=openan" > "$(work_path config.env)"
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_plain_contains "PURGE — the following will be deleted permanently"
    assert_plain_contains "public entry certificate"
    assert_plain_contains "nginx -> registry-center proxy bundle"
    assert_plain_contains "systemd unit"
    assert_plain_contains "offline database: SQL data and runtime"
    assert_plain_contains "config.env (secrets)"
    assert_plain_contains "installation record"
    assert_plain_contains "WARNING: SQL data, PKI, configuration, data/ and log/ cannot be recovered"
}

# -----------------------------------------------------------------------------
# default level on a clean host
# -----------------------------------------------------------------------------

test_offline_force_on_clean_host_skips_everything() {
    no_listeners
    stub_pgrep_nothing
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "Port 5000 (registry-center) — no process listening."
    assert_plain_contains "Port 8080 (agents examples server (management port)) — no process listening."
    assert_plain_contains "/etc/nginx/conf.d/openan.conf — not found."
    assert_plain_contains "/var/www/openan — not found."
    assert_plain_contains "nginx is not running; it is left as it is."
    assert_plain_contains "No registry-center-* or orchestration-center-* directory found."
    assert_plain_contains "Uninstallation complete!"
    assert_plain_contains "systemd units disabled and stopped"
    assert_plain_contains "bundled offline database stopped; SQL data kept under"
    assert_plain_contains "external SQL: never touched"
}

test_offline_default_level_keeps_etc_data_and_log() {
    no_listeners
    stub_pgrep_nothing
    make_service_dir registry-center-1.0.0-linux
    make_service_dir orchestration-center-1.0.0-linux
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_file_exists "$(work_path registry-center-1.0.0-linux/etc/conf/server.conf)"
    assert_file_exists "$(work_path registry-center-1.0.0-linux/data/state.db)"
    assert_file_exists "$(work_path registry-center-1.0.0-linux/log/service.log)"
    assert_file_absent "$(work_path registry-center-1.0.0-linux/src)"
    assert_file_absent "$(work_path registry-center-1.0.0-linux/venv)"
    assert_file_exists "$(work_path orchestration-center-1.0.0-linux/etc/conf/server.conf)"
    assert_plain_contains "registry-center $(work_path registry-center-1.0.0-linux): kept etc/ data/ log/ (configuration, PKI, data and logs); everything else removed."
    assert_plain_contains "in $(work_path registry-center-1.0.0-linux)/: everything except etc/, data/ and log/"
}

test_offline_default_level_reports_nothing_to_keep() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p "$(work_path registry-center-1.0.0-linux/src)"
    echo x > "$(work_path registry-center-1.0.0-linux/src/main.py)"
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "registry-center $(work_path registry-center-1.0.0-linux): nothing to keep."
    assert_file_exists "$(work_path registry-center-1.0.0-linux)"
    assert_file_absent "$(work_path registry-center-1.0.0-linux/src)"
}

test_offline_versioned_and_unversioned_directories_are_all_handled() {
    no_listeners
    stub_pgrep_nothing
    make_service_dir registry-center-1.0.0-linux
    make_service_dir registry-center-2.0.0-linux
    make_service_dir registry-center
    make_service_dir orchestration-center
    make_service_dir orchestration-center-1.1.0-linux
    run_script "${SCRIPT}" --force
    assert_exit 0
    local dir
    for dir in registry-center-1.0.0-linux registry-center-2.0.0-linux registry-center \
               orchestration-center orchestration-center-1.1.0-linux; do
        assert_file_exists "$(work_path "${dir}/etc/conf/server.conf")"
        assert_file_absent "$(work_path "${dir}/src")"
    done
    assert_plain_contains "orchestration-center $(work_path orchestration-center): kept etc/ data/ log/"
}

test_offline_service_directory_that_disappears_is_reported() {
    no_listeners
    stub pgrep <<EOF
rm -rf "$(work_path registry-center-1.0.0-linux)"
exit 1
EOF
    make_service_dir registry-center-1.0.0-linux
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "$(work_path registry-center-1.0.0-linux) — not found."
}

# -----------------------------------------------------------------------------
# port sweep
# -----------------------------------------------------------------------------

test_offline_port_sweep_kills_matching_openan_process() {
    no_listeners
    stub_pgrep_nothing
    spawn_named "python -m agent_registry.server"
    stub_ss_port "${SPAWNED_PID}" 5000
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "[KILL] registry-center (port 5000) (PID: ${SPAWNED_PID})"
    assert_plain_contains "PID ${SPAWNED_PID} terminated."
    if process_alive; then
        fail "the OpenAN process on port 5000 was not killed"
    fi
}

test_offline_port_sweep_kills_a_sample_agent() {
    no_listeners
    stub_pgrep_nothing
    spawn_named "python -m samples.start_agents_server"
    stub_ss_port "${SPAWNED_PID}" 8907
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "[KILL] sample agent"
    assert_plain_contains "(port 8907) (PID: ${SPAWNED_PID})"
    if process_alive; then
        fail "the sample agent on port 8907 was not killed"
    fi
}

test_offline_port_sweep_keeps_foreign_process() {
    no_listeners
    stub_pgrep_nothing
    spawn_named "some-other-daemon --serve"
    stub_ss_port "${SPAWNED_PID}" 5001
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "Port 5001 (PID: ${SPAWNED_PID}) — cmdline does not match any OpenAN pattern."
    assert_plain_contains "Skipping to avoid killing non-OpenAN process."
    if ! process_alive; then
        fail "a non-OpenAN process was killed"
    fi
    reap_spawned
}

test_offline_port_sweep_falls_back_to_lsof() {
    sysbin_hide ss fuser
    stub_pgrep_nothing
    spawn_named "python -m orchestrate.server"
    stub lsof <<EOF
case "\$*" in
    *-i:5001*) echo "${SPAWNED_PID}" ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "[KILL] orchestration backend (port 5001)"
    if process_alive; then
        fail "the process found through lsof was not killed"
    fi
}

test_offline_port_sweep_falls_back_to_fuser() {
    sysbin_hide ss lsof
    stub_pgrep_nothing
    spawn_named "python -m samples.start_agents_server"
    stub fuser <<EOF
case "\$*" in
    *8080/tcp*) echo "${SPAWNED_PID}" ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "[KILL] agents examples server (management port) (port 8080)"
    if process_alive; then
        fail "the process found through fuser was not killed"
    fi
}

test_offline_port_sweep_without_any_discovery_tool() {
    no_listeners
    stub_pgrep_nothing
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "Port 8080 (agents examples server (management port)) — no process listening."
}

# stub_ss_dead_pid — ss reports a listener whose PID no longer exists.
stub_ss_dead_pid() {
    printf 'LISTEN 0 4096 127.0.0.1:5000 0.0.0.0:* users:(("app",pid=999999,fd=7))\n' \
        > "${CASE_DIR}/ss.txt"
    stub ss <<EOF
cat "${CASE_DIR}/ss.txt"
EOF
    stub ps <<'EOF'
echo "python -m agent_registry.server"
exit 0
EOF
}

test_offline_scan_reports_a_pid_that_no_longer_exists() {
    no_listeners
    stub_pgrep_nothing
    stub_ss_dead_pid
    run_script "${SCRIPT}"
    assert_exit 0
    assert_plain_contains "kill PID 999999 (port 5000, registry-center)"
    assert_plain_contains "[CANCEL] Uninstallation aborted."
}

test_offline_port_sweep_skips_a_pid_that_no_longer_exists() {
    no_listeners
    stub_pgrep_nothing
    stub_ss_dead_pid
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_not_contains "[KILL]"
    assert_plain_contains "Uninstallation complete!"
}

test_offline_port_sweep_sigkills_a_process_that_ignores_sigterm() {
    no_listeners
    stub_pgrep_nothing
    spawn_named_ignoring_term "python -m agent_registry.server"
    stub_ss_port "${SPAWNED_PID}" 5000
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "PID ${SPAWNED_PID} did not respond to SIGTERM, sending SIGKILL..."
    assert_plain_contains "PID ${SPAWNED_PID} killed."
    if process_alive; then
        fail "the process that ignored SIGTERM was not killed"
    fi
}

test_offline_port_sweep_reports_a_process_it_cannot_kill() {
    no_listeners
    stub_pgrep_nothing
    spawn_unreaped "python -m agent_registry.server"
    stub_ss_port "${SPAWNED_PID}" 5000
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "PID ${SPAWNED_PID} did not respond to SIGTERM, sending SIGKILL..."
    assert_plain_contains "Error: Failed to kill PID ${SPAWNED_PID}."
    assert_plain_contains "Uninstallation complete!"
}

# -----------------------------------------------------------------------------
# systemd units
# -----------------------------------------------------------------------------

test_offline_systemd_units_are_disabled_and_stopped() {
    no_listeners
    stub_pgrep_nothing
    make_systemd_unit openan-registry-center.service
    make_systemd_unit openan-orchestration-center.service
    stub_systemctl_ok
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "Disabling and stopping openan-registry-center.service..."
    assert_plain_contains "Disabling and stopping openan-orchestration-center.service..."
    assert_stub_called systemctl "disable --now openan-registry-center.service"
    assert_stub_called systemctl "disable --now openan-orchestration-center.service"
    assert_file_exists /etc/systemd/system/openan-registry-center.service
    assert_file_exists /etc/systemd/system/openan-orchestration-center.service
}

test_offline_systemd_unit_disable_failure_is_a_warning() {
    no_listeners
    stub_pgrep_nothing
    make_systemd_unit openan-registry-center.service
    stub systemctl <<'EOF'
exit 1
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "Could not disable openan-registry-center.service; do it manually"
}

test_offline_absent_systemd_units_are_not_touched() {
    no_listeners
    stub_pgrep_nothing
    stub_systemctl_ok
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_not_contains "Disabling and stopping"
    assert_stub_not_called systemctl
}

# -----------------------------------------------------------------------------
# the bundled offline database
# -----------------------------------------------------------------------------

test_offline_bundled_database_directory_without_pid_file_is_not_running() {
    no_listeners
    stub_pgrep_nothing
    make_offline_db postgresql
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "Bundled postgresql is not running."
}

test_offline_bundled_postgresql_is_stopped_through_pg_ctl() {
    no_listeners
    stub_pgrep_nothing
    make_offline_db postgresql
    local data_dir
    data_dir="$(db_root)/db/data/postgresql"
    spawn_fake_database postgres "${data_dir}"
    printf '%s\n' "${SPAWNED_PID}" > "$(db_pid_file postgresql)"
    make_pg_ctl "${data_dir}" 0
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "Stopping the bundled postgresql database (PID ${SPAWNED_PID})..."
    assert_stub_called pg_ctl "-D ${data_dir} stop -m fast"
    assert_plain_contains "Bundled postgresql stopped; its data in ${data_dir} is kept."
    if process_alive; then
        fail "the bundled database was not stopped by pg_ctl"
    fi
}

test_offline_bundled_postgresql_is_signalled_when_pg_ctl_fails() {
    no_listeners
    stub_pgrep_nothing
    make_offline_db postgresql
    local data_dir
    data_dir="$(db_root)/db/data/postgresql"
    spawn_fake_database postgres "${data_dir}"
    printf '%s\n' "${SPAWNED_PID}" > "$(db_pid_file postgresql)"
    make_pg_ctl "${data_dir}" 1
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_stub_called pg_ctl "-D ${data_dir} stop -m fast"
    assert_plain_contains "Bundled postgresql stopped; its data in ${data_dir} is kept."
    if process_alive; then
        fail "the bundled database was not stopped after pg_ctl failed"
    fi
}

test_offline_bundled_mysql_is_stopped_with_sigterm() {
    no_listeners
    stub_pgrep_nothing
    make_offline_db mysql
    local data_dir
    data_dir="$(db_root)/db/data/mysql"
    spawn_fake_database mysqld "${data_dir}"
    printf '%s\n' "${SPAWNED_PID}" > "$(db_pid_file mysql)"
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "Stopping the bundled mysql database (PID ${SPAWNED_PID})..."
    assert_plain_contains "Bundled mysql stopped; its data in ${data_dir} is kept."
    if process_alive; then
        fail "the bundled MySQL was not stopped"
    fi
}

test_offline_stale_database_pid_file_is_ignored() {
    no_listeners
    stub_pgrep_nothing
    make_offline_db postgresql
    spawn_named "not-a-database --serve"
    printf '%s\n' "${SPAWNED_PID}" > "$(db_pid_file postgresql)"
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "Bundled postgresql is not running."
    reap_spawned
}

test_offline_database_pid_file_with_a_non_numeric_pid_is_ignored() {
    no_listeners
    stub_pgrep_nothing
    make_offline_db mysql
    printf 'not-a-pid\n' > "$(db_pid_file mysql)"
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "Bundled mysql is not running."
}

test_offline_database_that_ignores_sigterm_is_not_killed() {
    no_listeners
    stub_pgrep_nothing
    make_offline_db postgresql
    make_service_dir registry-center-1.0.0-linux
    local data_dir
    data_dir="$(db_root)/db/data/postgresql"
    spawn_fake_database postgres "${data_dir}" yes
    printf '%s\n' "${SPAWNED_PID}" > "$(db_pid_file postgresql)"
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_plain_contains "Bundled postgresql (PID ${SPAWNED_PID}) did not stop within 60 seconds; it is not killed."
    assert_plain_contains "Its data directory must not be removed while it runs."
    assert_plain_contains "Error: a bundled database is still running; $(db_root) is NOT removed."
    assert_file_exists "${data_dir}/PG_VERSION"
    reap_spawned
}

# -----------------------------------------------------------------------------
# nginx: step 2 and step 3
# -----------------------------------------------------------------------------

test_offline_nginx_entry_and_webroot_are_removed() {
    no_listeners
    stub_pgrep_nothing
    make_nginx_entry
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_file_absent /etc/nginx/conf.d/openan.conf
    assert_file_absent /var/www/openan
    assert_plain_contains "[DEL] /etc/nginx/conf.d/openan.conf"
    assert_plain_contains "Static assets removed."
}

test_offline_nginx_entry_removal_failure_is_reported() {
    no_listeners
    stub_pgrep_nothing
    make_nginx_entry
    REAL_RM="$(command -v rm)"
    stub rm <<EOF
for a in "\$@"; do
    case "\$a" in
        /etc/nginx/conf.d/openan.conf) exit 1 ;;
    esac
done
exec "${REAL_RM}" "\$@"
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_file_exists /etc/nginx/conf.d/openan.conf
    assert_plain_contains "Failed to remove. Please delete manually: sudo rm -f /etc/nginx/conf.d/openan.conf"
}

test_offline_nginx_webroot_removal_failure_is_reported() {
    no_listeners
    stub_pgrep_nothing
    make_nginx_entry
    REAL_RM="$(command -v rm)"
    stub rm <<EOF
for a in "\$@"; do
    case "\$a" in
        /var/www/openan) exit 1 ;;
    esac
done
exec "${REAL_RM}" "\$@"
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_file_exists /var/www/openan
    assert_plain_contains "Failed to remove. Please delete manually: sudo rm -rf /var/www/openan"
}

test_offline_nginx_default_site_is_restored_from_backup() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
    echo "default site" > /etc/nginx/sites-available/default.openan-bak
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_file_exists /etc/nginx/sites-enabled/default
    assert_file_absent /etc/nginx/sites-available/default.openan-bak
    assert_plain_contains "Restored the nginx default site from /etc/nginx/sites-available/default.openan-bak."
}

test_offline_nginx_default_site_backup_is_kept_when_site_exists() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
    echo "backup" > /etc/nginx/sites-available/default.openan-bak
    echo "current" > /etc/nginx/sites-enabled/default
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "/etc/nginx/sites-enabled/default exists; the backup /etc/nginx/sites-available/default.openan-bak is left in place."
    assert_file_exists /etc/nginx/sites-available/default.openan-bak
}

test_offline_nginx_default_site_restore_failure_is_reported() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
    echo "default site" > /etc/nginx/sites-available/default.openan-bak
    REAL_MV="$(command -v mv)"
    stub mv <<EOF
for a in "\$@"; do
    case "\$a" in
        /etc/nginx/sites-available/default.openan-bak) exit 1 ;;
    esac
done
exec "${REAL_MV}" "\$@"
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_file_exists /etc/nginx/sites-available/default.openan-bak
    assert_plain_contains "Could not restore /etc/nginx/sites-enabled/default; restore it manually from /etc/nginx/sites-available/default.openan-bak."
}

test_offline_nginx_pki_is_kept_at_the_default_level() {
    no_listeners
    stub_pgrep_nothing
    make_nginx_pki
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_file_exists /etc/nginx/ssl/cert.pem
    assert_file_exists /etc/nginx/pki/registry/ca.pem
    assert_plain_contains "Kept /etc/nginx/ssl/ certificates and /etc/nginx/pki/{registry,orch} (PKI; --purge removes them)."
}

test_offline_running_nginx_is_reloaded_through_systemd() {
    no_listeners
    stub_pgrep_nginx_running
    stub_nginx_ok
    stub_systemctl_ok
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "nginx is running; it is reloaded once the OpenAN entry is removed."
    assert_plain_contains "nginx reloaded: the OpenAN entry is gone and the other sites of this host are still served."
    assert_stub_called systemctl "reload nginx"
    assert_plain_contains "the OpenAN entry of nginx (reloaded; the other sites of this host keep being served)"
}

test_offline_running_nginx_is_reloaded_with_its_own_signal() {
    no_listeners
    stub_pgrep_nginx_running
    stub_nginx_ok
    stub systemctl <<'EOF'
# is-active fails, so the script signals nginx itself
exit 1
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_stub_called nginx "-s reload"
    assert_plain_contains "nginx reloaded"
}

test_offline_running_nginx_reload_failure_is_reported() {
    no_listeners
    stub_pgrep_nginx_running
    stub_nginx_ok
    stub systemctl <<'EOF'
case "${1:-}" in
    is-active) exit 0 ;;
    reload) exit 1 ;;
esac
exit 0
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "Could not reload nginx; it still serves the removed entry until it is reloaded."
    assert_plain_contains "Reload it manually: sudo nginx -t && sudo systemctl reload nginx"
}

test_offline_running_nginx_without_systemctl_or_pgrep_cannot_be_reloaded() {
    no_listeners
    sysbin_hide systemctl
    stub pgrep <<EOF
n=0
if [ -f "${CASE_DIR}/pgrep.count" ]; then
    n=\$(cat "${CASE_DIR}/pgrep.count")
fi
n=\$((n + 1))
echo "\$n" > "${CASE_DIR}/pgrep.count"
# 1 = the pre-uninstall scan, 2 = step 2; the reload probe must fail
if [ "\$n" -le 2 ]; then
    exit 0
fi
exit 1
EOF
    stub_nginx_ok
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "Could not reload nginx; it still serves the removed entry until it is reloaded."
}

test_offline_invalid_nginx_configuration_prevents_reload() {
    no_listeners
    stub_pgrep_nginx_running
    stub nginx <<'EOF'
echo "nginx: [emerg] invalid configuration" >&2
exit 1
EOF
    stub_systemctl_ok
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "The nginx configuration that remains does not pass validation; nginx was not reloaded and keeps its loaded configuration."
    assert_plain_contains "nginx: [emerg] invalid configuration"
    assert_plain_contains "nginx still serves the other sites of this host, but it will not start again until the configuration is repaired."
}

test_offline_nginx_binary_lookup_without_nginx_in_path() {
    no_listeners
    stub_pgrep_nginx_running
    sysbin_hide nginx
    rm -f /usr/sbin/nginx /sbin/nginx
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "The nginx configuration that remains does not pass validation; nginx was not reloaded and keeps its loaded configuration."
    assert_plain_contains "nginx still serves the other sites of this host, but it will not start again until the configuration is repaired."
    assert_plain_not_contains "nginx: [emerg]"
}

test_offline_nginx_binary_lookup_falls_back_to_usr_sbin() {
    no_listeners
    stub_pgrep_nginx_running
    sysbin_hide nginx
    rm -f /usr/sbin/nginx /sbin/nginx
    install_fake_nginx /usr/sbin/nginx
    stub_systemctl_ok
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "nginx reloaded"
    assert_file_exists /usr/sbin/nginx
    rm -f /usr/sbin/nginx
}

test_offline_nginx_binary_lookup_falls_back_to_sbin() {
    no_listeners
    stub_pgrep_nginx_running
    sysbin_hide nginx
    rm -f /usr/sbin/nginx /sbin/nginx
    # /sbin is a symlink to usr/sbin on this image, so the /sbin/nginx fallback
    # is only reachable when /sbin is a directory of its own for this case.
    local sbin_target="" restore_sbin=0
    if [ -L /sbin ] && rm -f /sbin 2>/dev/null; then
        sbin_target="$(readlink /sbin 2>/dev/null || true)"
        mkdir -p /sbin
        restore_sbin=1
    fi
    install_fake_nginx /sbin/nginx
    stub systemctl <<'EOF'
exit 1
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_plain_contains "nginx reloaded"
    rm -f /sbin/nginx
    if [ "${restore_sbin}" = "1" ]; then
        rmdir /sbin 2>/dev/null || true
        ln -s "${sbin_target:-usr/sbin}" /sbin
    fi
}

# -----------------------------------------------------------------------------
# --purge
# -----------------------------------------------------------------------------

test_offline_purge_removes_the_whole_installation() {
    no_listeners
    stub_pgrep_nothing
    make_service_dir registry-center-1.0.0-linux
    make_service_dir orchestration-center-1.0.0-linux
    make_offline_db postgresql
    echo "PROJECT_NAME=openan" > "$(work_path config.env)"
    echo "token-digest" > "$(work_path integration_credentials.conf)"
    state_write "DATABASE_TYPE=postgresql" "DATABASE_INTERNAL=true"
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_file_absent "$(work_path registry-center-1.0.0-linux)"
    assert_file_absent "$(work_path orchestration-center-1.0.0-linux)"
    assert_file_absent "$(db_root)"
    assert_file_absent "$(work_path config.env)"
    assert_file_absent "$(work_path integration_credentials.conf)"
    assert_file_absent "$(work_path .openan-install-state)"
    assert_plain_contains "Uninstallation complete!"
    assert_plain_contains "systemd units disabled, stopped and deleted"
    assert_plain_contains "External SQL was never touched."
    assert_plain_contains "The offline media (tarballs, .sha256 sidecars, SHA256SUMS) stay in place"
}

test_offline_purge_removes_pki_and_systemd_units() {
    no_listeners
    stub_pgrep_nothing
    make_nginx_pki
    make_systemd_unit openan-registry-center.service
    make_systemd_unit openan-orchestration-center.service
    stub_systemctl_ok
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_file_absent /etc/nginx/ssl/cert.pem
    assert_file_absent /etc/nginx/ssl/key.pem
    assert_file_absent /etc/nginx/ssl/cert_pwd
    assert_file_absent /etc/nginx/pki/registry
    assert_file_absent /etc/nginx/pki/orch
    assert_file_absent /etc/systemd/system/openan-registry-center.service
    assert_file_absent /etc/systemd/system/openan-orchestration-center.service
    assert_stub_called systemctl "daemon-reload"
}

test_offline_purge_removes_the_pki_parent_directory_when_it_is_empty() {
    no_listeners
    stub_pgrep_nothing
    make_nginx_pki
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_file_absent /etc/nginx/pki
}

test_offline_purge_keeps_the_pki_parent_directory_when_it_is_not_empty() {
    no_listeners
    stub_pgrep_nothing
    make_nginx_pki
    echo foreign > /etc/nginx/pki/operator-bundle.pem
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_file_exists /etc/nginx/pki/operator-bundle.pem
    assert_file_absent /etc/nginx/pki/registry
}

test_offline_purge_removes_the_offline_database_runtime() {
    no_listeners
    stub_pgrep_nothing
    make_offline_db postgresql
    make_offline_db mysql
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_file_absent "$(db_root)"
    assert_plain_contains "[DEL] $(db_root) (offline database: SQL data and runtime)"
}

test_offline_purge_removes_system_paths_through_sudo_when_not_root() {
    no_listeners
    stub_pgrep_nothing
    stub_systemctl_ok
    stub id <<'EOF'
printf '1\n'
EOF
    stub sudo <<'EOF'
exec "$@"
EOF
    make_nginx_pki
    chown nobody /etc/nginx/ssl /etc/nginx/pki
    make_service_dir registry-center-1.0.0-linux
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_file_absent /etc/nginx/ssl/cert.pem
    assert_file_absent /etc/nginx/pki/registry
    assert_file_absent /etc/nginx/pki
    assert_stub_called sudo "rm -rf -- /etc/nginx/ssl/cert.pem"
    assert_stub_called sudo "rmdir /etc/nginx/pki"
    assert_file_absent "$(work_path registry-center-1.0.0-linux)"
}

test_offline_purge_refuses_paths_outside_the_whitelist() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /srv/operator-data
    echo keep > /srv/operator-data/file
    echo secrets > /srv/operator-data/config.env
    echo digest > /srv/operator-data/credentials.conf
    state_write \
        "CONFIG_FILE=/srv/operator-data/config.env" \
        "REGISTRY_CREDENTIAL_FILE=/srv/operator-data/credentials.conf"
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_plain_contains "Refused: /srv/operator-data/config.env (config.env (secrets)) is outside the purge whitelist; it is not removed."
    assert_file_exists /srv/operator-data/config.env
    assert_file_exists /srv/operator-data/credentials.conf
    rm -rf /srv/operator-data
}

test_offline_purge_refuses_a_relative_recorded_path() {
    no_listeners
    stub_pgrep_nothing
    echo secrets > "$(work_path relative-config.env)"
    state_write "CONFIG_FILE=relative-config.env"
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_plain_contains "Refused: relative-config.env (config.env (secrets)) is outside the purge whitelist; it is not removed."
    assert_file_exists "$(work_path relative-config.env)"
}

test_offline_purge_refuses_a_recorded_path_with_dotdot_components() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p "$(work_path sub)"
    echo secrets > "$(work_path config.env)"
    state_write "CONFIG_FILE=$(work_path sub)/../config.env"
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_plain_contains "is outside the purge whitelist; it is not removed."
    assert_file_exists "$(work_path config.env)"
}

test_offline_purge_refuses_a_recorded_path_with_a_trailing_slash() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p "$(work_path operator-dir)"
    echo keep > "$(work_path operator-dir/file)"
    state_write "CONFIG_FILE=$(work_path operator-dir)//"
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_plain_contains "is outside the purge whitelist; it is not removed."
    assert_file_exists "$(work_path operator-dir/file)"
}

test_offline_purge_refuses_a_recorded_path_with_an_empty_component() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p "$(work_path operator-dir)"
    echo keep > "$(work_path operator-dir/file)"
    local workdir
    workdir="$(sandbox_path "${WORK}")"
    state_write "CONFIG_FILE=${workdir}//operator-dir"
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_plain_contains "is outside the purge whitelist; it is not removed."
    assert_file_exists "$(work_path operator-dir/file)"
}

test_offline_purge_reports_credential_file_with_dot_components() {
    no_listeners
    stub_pgrep_nothing
    echo digest > "$(work_path integration_credentials.conf)"
    state_write "REGISTRY_CREDENTIAL_FILE=$(work_path .)/integration_credentials.conf"
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_file_absent "$(work_path integration_credentials.conf)"
    assert_plain_contains "[DEL] $(work_path integration_credentials.conf) (integration credentials (token digests))"
}

test_offline_purge_reports_a_failed_removal() {
    no_listeners
    stub_pgrep_nothing
    state_write "DATABASE_TYPE=postgresql"
    REAL_RM="$(command -v rm)"
    stub rm <<EOF
for a in "\$@"; do
    case "\$a" in
        *.openan-install-state) exit 1 ;;
    esac
done
exec "${REAL_RM}" "\$@"
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_file_exists "$(work_path .openan-install-state)"
    assert_plain_contains "Failed to remove $(work_path .openan-install-state). Delete it manually."
}

run_tests "$@"
