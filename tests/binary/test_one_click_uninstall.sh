#!/usr/bin/env bash
# =============================================================================
# binary/one-click/uninstall.sh — two-level uninstall.
#
# Every case runs the real script in a sandbox copy with a controlled PATH:
# port discovery (ss/lsof/fuser), systemd, nginx, dpkg/apt and the installation
# record are all stubs or fixtures, so no host state is involved.
# =============================================================================
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/harness.sh"

SCRIPT="one-click/uninstall.sh"
WORK="one-click"
STATE_FILE=""
SPAWNED_PID=""

# -----------------------------------------------------------------------------
# fixtures
# -----------------------------------------------------------------------------

work_path() { sandbox_path "${WORK}/$1"; }

state_write() {
    STATE_FILE="$(work_path .openan-install-state)"
    : > "${STATE_FILE}"
    local line
    for line in "$@"; do
        printf '%s\n' "${line}" >> "${STATE_FILE}"
    done
}

# make_service_dir <name> — a service directory with the runtime directories
# the default level keeps and products it removes.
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

# spawn_named <cmdline> — start a detached process whose /proc cmdline is
# exactly <cmdline>; its parent reaps it, so kill -0 sees it disappear.
spawn_named() {
    local cmdline="$1" i
    rm -f "${CASE_DIR}/spawn.pid"
    (
        bash -c 'exec -a "$1" sleep 60' _ "${cmdline}" &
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
    [ -n "${SPAWNED_PID}" ] && [ -d "/proc/${SPAWNED_PID}" ]
}

stub_systemctl_ok() {
    stub systemctl <<'EOF'
if [ "${1:-}" = "is-active" ]; then
    exit 0
fi
exit 0
EOF
}

stub_systemctl_absent() {
    sysbin_hide systemctl
}

stub_nginx_ok() {
    stub nginx <<'EOF'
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
    assert_output_contains "Usage: uninstall.sh [OPTIONS]"
    assert_output_contains "--purge"
}

test_unknown_option_is_rejected() {
    run_script "${SCRIPT}" --bogus
    assert_exit 1
    assert_output_contains "[ERROR] Unknown option: --bogus"
    assert_output_contains "Usage: uninstall.sh [OPTIONS]"
}

test_short_help_flag() {
    run_script "${SCRIPT}" -h
    assert_exit 0
    assert_output_contains "Show this help message and exit"
}

# -----------------------------------------------------------------------------
# confirmation handling
# -----------------------------------------------------------------------------

test_default_level_without_terminal_cancels() {
    no_listeners
    stub_pgrep_nothing
    run_script "${SCRIPT}"
    assert_exit 0
    assert_output_contains "OpenAN Uninstallation Plan"
    assert_output_contains "Processes to kill: (none detected)"
    assert_output_contains "[CANCEL] Uninstallation aborted."
}

test_purge_without_terminal_cancels_with_failure_status() {
    no_listeners
    stub_pgrep_nothing
    run_script "${SCRIPT}" --purge
    assert_exit 1
    assert_output_contains "[CANCEL] Uninstallation aborted."
}

test_default_level_confirmation_accepted_on_terminal() {
    no_listeners
    stub_pgrep_nothing
    tty_input $'y\n'
    run_script "${SCRIPT}"
    assert_exit 0
    assert_output_contains "Uninstallation complete!"
}

test_default_level_confirmation_declined_on_terminal() {
    no_listeners
    stub_pgrep_nothing
    tty_input $'n\n'
    run_script "${SCRIPT}"
    assert_exit 0
    assert_output_contains "[CANCEL] Uninstallation aborted."
}

test_purge_second_confirmation_declined_removes_nothing() {
    no_listeners
    stub_pgrep_nothing
    make_service_dir registry-center
    tty_input $'y\nno\n'
    run_script "${SCRIPT}" --purge
    assert_exit 1
    assert_output_contains "[CANCEL] Purge was not confirmed."
    assert_file_exists "$(work_path registry-center/src/main.py)"
}

test_purge_without_force_and_declined_first_confirmation() {
    no_listeners
    stub_pgrep_nothing
    make_service_dir registry-center
    tty_input $'n\n'
    run_script "${SCRIPT}" --purge
    assert_exit 1
    assert_output_contains "[CANCEL] Uninstallation aborted."
    assert_file_exists "$(work_path registry-center/etc/conf/server.conf)"
}

# -----------------------------------------------------------------------------
# default level on a clean host
# -----------------------------------------------------------------------------

test_force_on_clean_host_skips_everything() {
    no_listeners
    stub_pgrep_nothing
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[SKIP] Port 5000 (registry-center) — no process listening."
    assert_output_contains "[SKIP] /etc/nginx/conf.d/openan.conf — not found."
    assert_output_contains "[SKIP] /var/www/openan — not found."
    assert_output_contains "[SKIP] nginx is not running; it is left as it is."
    assert_output_contains "[SKIP] No installation record of a bundled database"
    assert_output_contains "Uninstallation complete!"
}

test_default_level_keeps_etc_data_and_log() {
    no_listeners
    stub_pgrep_nothing
    make_service_dir registry-center
    make_service_dir orchestration-center
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_file_exists "$(work_path registry-center/etc/conf/server.conf)"
    assert_file_exists "$(work_path registry-center/data/state.db)"
    assert_file_exists "$(work_path registry-center/log/service.log)"
    assert_file_absent "$(work_path registry-center/src)"
    assert_file_absent "$(work_path registry-center/venv)"
    assert_file_exists "$(work_path orchestration-center/etc/conf/server.conf)"
    assert_output_contains "[KEEP] registry-center: kept etc/ data/ log/"
}

test_default_level_reports_nothing_to_keep() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p "$(work_path registry-center/src)"
    echo x > "$(work_path registry-center/src/main.py)"
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[OK]   registry-center: nothing to keep"
    assert_file_exists "$(work_path registry-center)"
    assert_file_absent "$(work_path registry-center/src)"
}

test_default_level_reports_missing_service_directory() {
    no_listeners
    stub_pgrep_nothing
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[SKIP] $(work_path registry-center) — not found."
}

# -----------------------------------------------------------------------------
# port sweep
# -----------------------------------------------------------------------------

test_port_sweep_kills_matching_openan_process() {
    no_listeners
    stub_pgrep_nothing
    spawn_named "python -m agent_registry.server"
    stub_ss_port "${SPAWNED_PID}" 5000
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[KILL] registry-center (port 5000) (PID: ${SPAWNED_PID})"
    assert_output_contains "[OK]   PID ${SPAWNED_PID} terminated."
    if process_alive; then
        fail "the OpenAN process on port 5000 was not killed"
    fi
}

test_port_sweep_keeps_foreign_process() {
    no_listeners
    stub_pgrep_nothing
    spawn_named "some-other-daemon --serve"
    stub_ss_port "${SPAWNED_PID}" 5001
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "cmdline does not match any OpenAN pattern"
    assert_output_contains "Skipping to avoid killing non-OpenAN process."
    if ! process_alive; then
        fail "a non-OpenAN process was killed"
    fi
    kill "${SPAWNED_PID}" 2>/dev/null || true
}

test_port_sweep_falls_back_to_lsof() {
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
    assert_output_contains "[KILL] orchestration backend (port 5001)"
    if process_alive; then
        fail "the process found through lsof was not killed"
    fi
}

test_port_sweep_falls_back_to_fuser() {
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
    assert_output_contains "[KILL] agents examples server (management port) (port 8080)"
    if process_alive; then
        fail "the process found through fuser was not killed"
    fi
}

test_port_sweep_without_any_discovery_tool() {
    no_listeners
    stub_pgrep_nothing
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[SKIP] Port 8080 (agents examples server (management port)) — no process listening."
}

# -----------------------------------------------------------------------------
# systemd units
# -----------------------------------------------------------------------------

test_systemd_units_are_disabled_and_stopped() {
    no_listeners
    stub_pgrep_nothing
    make_systemd_unit openan-registry-center.service
    make_systemd_unit openan-orchestration-center.service
    stub systemctl <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[UNIT] Disabling and stopping openan-registry-center.service"
    assert_output_contains "[UNIT] Disabling and stopping openan-orchestration-center.service"
    assert_stub_called systemctl "disable --now openan-registry-center.service"
    assert_file_exists /etc/systemd/system/openan-registry-center.service
}

test_systemd_unit_disable_failure_is_a_warning() {
    no_listeners
    stub_pgrep_nothing
    make_systemd_unit openan-registry-center.service
    stub systemctl <<'EOF'
exit 1
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[WARN] Could not disable openan-registry-center.service"
}

test_systemd_units_are_kept_at_the_default_level() {
    no_listeners
    stub_pgrep_nothing
    make_systemd_unit openan-registry-center.service
    stub systemctl <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_file_exists /etc/systemd/system/openan-registry-center.service
    assert_output_contains "systemd units disabled and stopped"
}

# -----------------------------------------------------------------------------
# nginx
# -----------------------------------------------------------------------------

test_nginx_entry_and_webroot_are_removed() {
    no_listeners
    stub_pgrep_nothing
    make_nginx_entry
    echo "server { }" > "$(work_path openan-nginx.conf)"
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_file_absent /etc/nginx/conf.d/openan.conf
    assert_file_absent /var/www/openan
    assert_file_absent "$(work_path openan-nginx.conf)"
    assert_output_contains "[OK] Static assets removed."
}

test_nginx_default_site_is_restored_from_backup() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
    echo "default site" > /etc/nginx/sites-available/default.openan-bak
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_file_exists /etc/nginx/sites-enabled/default
    assert_file_absent /etc/nginx/sites-available/default.openan-bak
    assert_output_contains "[OK] Restored the nginx default site"
}

test_nginx_default_site_backup_is_kept_when_site_exists() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
    echo "backup" > /etc/nginx/sites-available/default.openan-bak
    echo "current" > /etc/nginx/sites-enabled/default
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[SKIP] /etc/nginx/sites-enabled/default exists; the backup"
    assert_file_exists /etc/nginx/sites-available/default.openan-bak
}

test_nginx_pki_is_kept_at_the_default_level() {
    no_listeners
    stub_pgrep_nothing
    make_nginx_pki
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_file_exists /etc/nginx/ssl/cert.pem
    assert_file_exists /etc/nginx/pki/registry/ca.pem
    assert_output_contains "[KEEP] /etc/nginx/ssl/ certificates"
}

test_running_nginx_is_reloaded_through_systemd() {
    no_listeners
    stub_pgrep_nginx_running
    stub_nginx_ok
    stub systemctl <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[OK] nginx is running; it is reloaded once the OpenAN entry is removed."
    assert_output_contains "[OK] nginx reloaded"
    assert_stub_called systemctl "reload nginx"
}

test_running_nginx_is_reloaded_with_its_own_signal() {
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
    assert_output_contains "[OK] nginx reloaded"
}

test_running_nginx_reload_failure_is_reported() {
    no_listeners
    stub_pgrep_nginx_running
    stub nginx <<'EOF'
if [ "${1:-}" = "-t" ]; then
    exit 0
fi
exit 1
EOF
    stub systemctl <<'EOF'
exit 1
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[WARN] Could not reload nginx"
}

test_invalid_nginx_configuration_prevents_reload() {
    no_listeners
    stub_pgrep_nginx_running
    stub nginx <<'EOF'
echo "nginx: [emerg] invalid configuration" >&2
exit 1
EOF
    stub systemctl <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "does not pass validation; nginx was not reloaded"
}

test_nginx_binary_lookup_without_nginx_in_path() {
    no_listeners
    stub_pgrep_nginx_running
    sysbin_hide nginx
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "does not pass validation; nginx was not reloaded"
}

# -----------------------------------------------------------------------------
# installation record and database handling
# -----------------------------------------------------------------------------

test_external_database_is_never_touched() {
    no_listeners
    stub_pgrep_nothing
    state_write "DATABASE_TYPE=postgresql" "DATABASE_INTERNAL=false"
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[SKIP] External postgresql: never touched by this script."
    assert_output_contains "external postgresql: never touched"
}

test_preexisting_cluster_is_kept() {
    no_listeners
    stub_pgrep_nothing
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=true"
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "existed before this"
    assert_output_contains "is not owned by this installation and was not touched"
}

test_owned_database_is_stopped_through_systemd() {
    no_listeners
    stub_pgrep_nothing
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:postgresql@15-main"
    stub systemctl <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[OK]   Stopped postgresql@15-main."
    assert_stub_called systemctl "stop postgresql@15-main"
    assert_output_contains "bundled postgresql database stopped"
}

test_owned_database_without_systemctl_warns() {
    no_listeners
    stub_pgrep_nothing
    state_write \
        "DATABASE_TYPE=mysql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/mysql" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:mysql.service"
    stub_systemctl_absent
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[WARN] systemctl is not available; stop mysql.service manually."
}

test_owned_database_stop_failure_warns() {
    no_listeners
    stub_pgrep_nothing
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:postgresql@15-main"
    stub systemctl <<'EOF'
exit 1
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[WARN] Could not stop postgresql@15-main"
}

test_owned_database_pid_file_is_honoured() {
    no_listeners
    stub_pgrep_nothing
    spawn_named "postgres -D /var/lib/postgresql/15/main"
    mkdir -p /var/lib/postgresql/15/main
    printf '%s\n' "${SPAWNED_PID}" > /var/lib/postgresql/15/main/postmaster.pid
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=pg_ctl:/var/lib/postgresql/15/main"
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[STOP] postgresql (PID ${SPAWNED_PID})"
    assert_output_contains "[OK]   PID ${SPAWNED_PID} terminated."
    if process_alive; then
        fail "the bundled database process was not stopped"
    fi
}

test_stale_database_pid_file_is_ignored() {
    no_listeners
    stub_pgrep_nothing
    spawn_named "not-a-database --serve"
    mkdir -p /var/lib/postgresql/15/main
    printf '%s\n' "${SPAWNED_PID}" > /var/lib/postgresql/15/main/postmaster.pid
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=pg_ctl:/var/lib/postgresql/15/main"
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[SKIP] The bundled postgresql database is not running."
    kill "${SPAWNED_PID}" 2>/dev/null || true
}

test_unknown_database_manager_is_skipped() {
    no_listeners
    stub_pgrep_nothing
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=manual"
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[SKIP] No recorded way to stop the bundled database"
}

test_data_directory_outside_the_installer_layout_is_not_owned() {
    no_listeners
    stub_pgrep_nothing
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/srv/postgres/data" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:postgresql@15-main"
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "existed before this"
}

# -----------------------------------------------------------------------------
# --purge
# -----------------------------------------------------------------------------

test_purge_on_clean_host_reports_nothing_to_do() {
    no_listeners
    stub_pgrep_nothing
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_output_contains "[INFO] --purge: nothing of the second level is present on this host."
}

test_purge_removes_the_whole_installation() {
    no_listeners
    stub_pgrep_nothing
    make_service_dir registry-center
    make_service_dir orchestration-center
    mkdir -p "$(work_path .python3.12/bin)" "$(work_path .node/bin)" "$(work_path vendor/portal)"
    echo py > "$(work_path .python3.12/bin/python3)"
    echo node > "$(work_path .node/bin/node)"
    echo portal > "$(work_path vendor/portal/index.html)"
    echo "PROJECT_NAME=openan" > "$(work_path config.env)"
    echo "token-digest" > "$(work_path integration_credentials.conf)"
    state_write "DATABASE_TYPE=postgresql" "DATABASE_INTERNAL=false"
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_file_absent "$(work_path registry-center)"
    assert_file_absent "$(work_path orchestration-center)"
    assert_file_absent "$(work_path .python3.12)"
    assert_file_absent "$(work_path .node)"
    assert_file_absent "$(work_path vendor)"
    assert_file_absent "$(work_path config.env)"
    assert_file_absent "$(work_path integration_credentials.conf)"
    assert_file_absent "$(work_path .openan-install-state)"
    assert_output_contains "PURGE — the following will be deleted permanently"
    assert_output_contains "Uninstallation complete!"
}

test_purge_removes_pki_and_systemd_units() {
    no_listeners
    stub_pgrep_nothing
    make_nginx_pki
    make_systemd_unit openan-registry-center.service
    make_systemd_unit openan-orchestration-center.service
    stub systemctl <<'EOF'
exit 0
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_file_absent /etc/nginx/ssl/cert.pem
    assert_file_absent /etc/nginx/ssl/key.pem
    assert_file_absent /etc/nginx/pki/registry
    assert_file_absent /etc/nginx/pki/orch
    assert_file_absent /etc/systemd/system/openan-registry-center.service
    assert_file_absent /etc/systemd/system/openan-orchestration-center.service
    assert_stub_called systemctl "daemon-reload"
}

test_purge_removes_owned_sql_data_and_repository_files() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /var/lib/postgresql/15/main
    echo data > /var/lib/postgresql/15/main/PG_VERSION
    mkdir -p /etc/apt/sources.list.d /usr/share/postgresql-common/pgdg /var/run/mysqld
    echo pgdg > /etc/apt/sources.list.d/pgdg.list
    echo key > /usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg
    echo pid > /var/run/mysqld/openan.pid
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:postgresql@15-main" \
        "DB_REPOSITORIES_CREATED=pgdg"
    stub systemctl <<'EOF'
exit 1
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_file_absent /var/lib/postgresql/15/main
    assert_file_absent /etc/apt/sources.list.d/pgdg.list
    assert_file_absent /usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg
    assert_file_absent /var/run/mysqld/openan.pid
    assert_output_contains "[DEL]  /var/lib/postgresql/15/main"
}

test_purge_refuses_sql_data_while_the_database_runs() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /var/lib/postgresql/15/main
    echo data > /var/lib/postgresql/15/main/PG_VERSION
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:postgresql@15-main"
    stub systemctl <<'EOF'
# stop succeeds, but the unit is still reported active afterwards
case "${1:-}" in
    stop) exit 0 ;;
    is-active) exit 0 ;;
    *) exit 0 ;;
esac
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_output_contains "database is still running; its data directory is NOT removed."
    assert_file_exists /var/lib/postgresql/15/main/PG_VERSION
}

test_purge_removes_database_packages_with_apt() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /var/lib/postgresql/15/main
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:postgresql@15-main"
    stub systemctl <<'EOF'
case "${1:-}" in
    is-active) exit 1 ;;
    *) exit 0 ;;
esac
EOF
    stub dpkg <<'EOF'
if [ "${1:-}" = "-s" ]; then
    case "${2:-}" in
        postgresql-15|postgresql-common) echo "Status: install ok installed"; exit 0 ;;
    esac
    exit 1
fi
if [ "${1:-}" = "-l" ]; then
    exit 0
fi
exit 1
EOF
    stub dpkg-query <<'EOF'
exit 1
EOF
    stub apt-get <<'EOF'
if [ "${1:-}" = "-s" ]; then
    echo "The following packages will be REMOVED:"
    echo "  postgresql-15"
    echo "0 upgraded, 0 newly installed, 1 to remove"
    exit 0
fi
exit 0
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_output_contains "Database packages to remove: postgresql-15"
    assert_stub_called apt-get "purge -y postgresql-15"
    assert_output_contains "[OK]   Removed package postgresql-15."
}

test_purge_keeps_packages_that_would_remove_others() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /var/lib/postgresql/15/main
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:postgresql@15-main"
    stub systemctl <<'EOF'
case "${1:-}" in
    is-active) exit 1 ;;
    *) exit 0 ;;
esac
EOF
    stub dpkg <<'EOF'
if [ "${1:-}" = "-s" ]; then
    case "${2:-}" in
        postgresql-15) echo "Status: install ok installed"; exit 0 ;;
    esac
    exit 1
fi
exit 0
EOF
    stub dpkg-query <<'EOF'
exit 1
EOF
    stub apt-get <<'EOF'
if [ "${1:-}" = "-s" ]; then
    echo "The following packages will be REMOVED:"
    echo "  postgresql-15"
    echo "  some-other-app"
    echo "0 upgraded, 0 newly installed, 2 to remove"
    exit 0
fi
exit 0
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_output_contains "[WARN] Kept package postgresql-15: removing it would also remove some-other-app"
}

test_purge_without_package_manager_warns() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /var/lib/mysql
    state_write \
        "DATABASE_TYPE=mysql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/mysql" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:mysql.service"
    stub systemctl <<'EOF'
case "${1:-}" in
    is-active) exit 1 ;;
    *) exit 0 ;;
esac
EOF
    stub dpkg <<'EOF'
if [ "${1:-}" = "-s" ]; then
    case "${2:-}" in
        mysql-server) echo "Status: install ok installed"; exit 0 ;;
    esac
    exit 1
fi
exit 0
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_output_contains "[WARN] No supported package manager; remove manually: mysql-server"
}

test_purge_refuses_paths_outside_the_whitelist() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /srv/operator-data
    echo keep > /srv/operator-data/file
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/srv/operator-data" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:postgresql@15-main" \
        "CONFIG_FILE=/srv/operator-data/config.env" \
        "REGISTRY_CREDENTIAL_FILE=/srv/operator-data/credentials.conf"
    echo secrets > /srv/operator-data/config.env
    echo digest > /srv/operator-data/credentials.conf
    stub systemctl <<'EOF'
exit 0
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_output_contains "is outside the purge whitelist; it is not removed."
    assert_file_exists /srv/operator-data/config.env
    assert_file_exists /srv/operator-data/credentials.conf
    rm -rf /srv/operator-data
}

test_purge_reports_credential_file_with_dot_components() {
    no_listeners
    stub_pgrep_nothing
    echo digest > "$(work_path integration_credentials.conf)"
    state_write "REGISTRY_CREDENTIAL_FILE=$(work_path .)/integration_credentials.conf"
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_file_absent "$(work_path integration_credentials.conf)"
}

test_purge_reports_database_still_running_for_pid_managed_database() {
    no_listeners
    stub_pgrep_nothing
    spawn_named "mysqld --datadir=/var/lib/mysql"
    mkdir -p /var/lib/mysql
    printf '%s\n' "${SPAWNED_PID}" > "$(work_path mysqld.pid)"
    state_write \
        "DATABASE_TYPE=mysql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/mysql" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=mysqld_safe:$(work_path mysqld.pid)"
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_output_contains "[STOP] mysql (PID ${SPAWNED_PID})"
}

# -----------------------------------------------------------------------------
# installation record edge cases
# -----------------------------------------------------------------------------

test_state_record_without_the_queried_keys() {
    no_listeners
    stub_pgrep_nothing
    state_write "SOME_UNRELATED_KEY=value"
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[SKIP] No installation record of a bundled database"
}

test_relative_data_directory_is_not_owned() {
    no_listeners
    stub_pgrep_nothing
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=relative/data" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:postgresql@15-main"
    stub systemctl <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "existed before this"
}

test_data_directory_with_trailing_slash_is_not_owned() {
    no_listeners
    stub_pgrep_nothing
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main/" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:postgresql@15-main"
    stub systemctl <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "existed before this"
}

# -----------------------------------------------------------------------------
# process discovery and killing
# -----------------------------------------------------------------------------

# spawn_ignoring_term <name> — a detached process whose /proc cmdline contains
# <name> and which ignores SIGTERM, so kill_pid has to escalate to SIGKILL.
spawn_ignoring_term() {
    local name="$1" script="${CASE_DIR}/$1" i
    printf '#!/bin/bash\ntrap "" TERM\nwhile true; do sleep 1; done\n' > "${script}"
    chmod +x "${script}"
    rm -f "${CASE_DIR}/spawn.pid"
    (
        bash "${script}" &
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

test_port_sweep_uses_ps_when_proc_entry_is_missing() {
    no_listeners
    stub_pgrep_nothing
    stub_ss_port 999999 5000
    stub ps <<'EOF'
echo "python -m agent_registry.server"
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_stub_called ps "-p 999999"
}

test_port_sweep_escalates_to_sigkill() {
    no_listeners
    stub_pgrep_nothing
    spawn_ignoring_term agent_registry
    stub_ss_port "${SPAWNED_PID}" 5000
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[WARN] PID ${SPAWNED_PID} did not respond to SIGTERM, sending SIGKILL..."
    assert_output_contains "[OK]   PID ${SPAWNED_PID} killed."
    if process_alive; then
        fail "the process ignoring SIGTERM was not killed"
    fi
}

test_uninstall_plan_lists_everything_it_detected() {
    no_listeners
    stub_pgrep_nothing
    spawn_named "python -m agent_registry.server"
    stub_ss_port "${SPAWNED_PID}" 5000
    make_systemd_unit openan-registry-center.service
    make_nginx_entry
    make_nginx_pki
    mkdir -p /etc/nginx/sites-available
    echo backup > /etc/nginx/sites-available/default.openan-bak
    echo "server { }" > "$(work_path openan-nginx.conf)"
    make_service_dir registry-center
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:postgresql@15-main"
    run_script "${SCRIPT}"
    assert_exit 0
    assert_output_contains "Processes to kill:"
    assert_output_contains "kill PID ${SPAWNED_PID} (port 5000"
    assert_output_contains "Systemd units to disable/stop:"
    assert_output_contains "disable and stop openan-registry-center.service"
    assert_output_contains "Database:"
    assert_output_contains "stop the bundled postgresql database that this installation created"
    assert_output_contains "Nginx to clean:"
    assert_output_contains "delete /etc/nginx/conf.d/openan.conf"
    assert_output_contains "restore the nginx default site"
    assert_output_contains "Project directories:"
    assert_output_contains "[CANCEL] Uninstallation aborted."
    kill "${SPAWNED_PID}" 2>/dev/null || true
}

# -----------------------------------------------------------------------------
# nginx binary lookup and default site restore
# -----------------------------------------------------------------------------

test_nginx_binary_found_in_usr_sbin() {
    no_listeners
    stub_pgrep_nginx_running
    sysbin_hide nginx
    mkdir -p /usr/sbin
    printf '#!/bin/sh\nexit 0\n' > /usr/sbin/nginx
    chmod +x /usr/sbin/nginx
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[OK] nginx reloaded"
    rm -f /usr/sbin/nginx
}

test_nginx_binary_found_in_sbin() {
    no_listeners
    stub_pgrep_nginx_running
    sysbin_hide nginx
    rm -f /usr/sbin/nginx
    mkdir -p /sbin
    printf '#!/bin/sh\nexit 0\n' > /sbin/nginx
    chmod +x /sbin/nginx
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[OK] nginx reloaded"
    rm -f /sbin/nginx
}

test_nginx_default_site_restore_failure_is_reported() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
    echo "default site" > /etc/nginx/sites-available/default.openan-bak
    stub mv <<'EOF'
echo "mv: simulated failure" >&2
exit 1
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[WARN] Could not restore /etc/nginx/sites-enabled/default"
    assert_file_exists /etc/nginx/sites-available/default.openan-bak
}

# -----------------------------------------------------------------------------
# bundled database that refuses to stop
# -----------------------------------------------------------------------------

# Slow on purpose: the script waits 60 seconds before it gives up.
test_bundled_database_does_not_stop_within_the_timeout() {
    no_listeners
    stub_pgrep_nothing
    spawn_ignoring_term postgres
    mkdir -p /var/lib/postgresql/15/main
    printf '%s\n' "${SPAWNED_PID}" > /var/lib/postgresql/15/main/postmaster.pid
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=pg_ctl:/var/lib/postgresql/15/main"
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_output_contains "[WARN] PID ${SPAWNED_PID} did not stop within 60 seconds; it is not killed."
    assert_output_contains "The data directory must not be removed while the database runs."
    kill -9 "${SPAWNED_PID}" 2>/dev/null || true
}

# -----------------------------------------------------------------------------
# --purge: repositories, package directories, package managers, failures
# -----------------------------------------------------------------------------

test_purge_removes_mysql_repository_files() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /var/lib/mysql /etc/apt/sources.list.d /usr/share/keyrings
    echo data > /var/lib/mysql/ibdata1
    echo src > /etc/apt/sources.list.d/mysql.list
    echo key > /usr/share/keyrings/mysql.gpg
    state_write \
        "DATABASE_TYPE=mysql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/mysql" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:mysql.service" \
        "DB_REPOSITORIES_CREATED=mysql"
    stub systemctl <<'EOF'
case "${1:-}" in
    is-active) exit 1 ;;
    *) exit 0 ;;
esac
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_file_absent /etc/apt/sources.list.d/mysql.list
    assert_file_absent /usr/share/keyrings/mysql.gpg
    assert_output_contains "MySQL repository source of this installation"
}

test_purge_removes_both_repository_families() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /var/lib/postgresql/15/main /etc/apt/sources.list.d \
        /usr/share/postgresql-common/pgdg /usr/share/keyrings
    echo data > /var/lib/postgresql/15/main/PG_VERSION
    echo pgdg > /etc/apt/sources.list.d/pgdg.list
    echo pgkey > /usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg
    echo mysql > /etc/apt/sources.list.d/mysql.list
    echo mykey > /usr/share/keyrings/mysql.gpg
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:postgresql@15-main" \
        "DB_REPOSITORIES_CREATED=pgdg mysql"
    stub systemctl <<'EOF'
case "${1:-}" in
    is-active) exit 1 ;;
    *) exit 0 ;;
esac
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_file_absent /etc/apt/sources.list.d/pgdg.list
    assert_file_absent /usr/share/postgresql-common/pgdg/apt.postgresql.org.gpg
    assert_file_absent /etc/apt/sources.list.d/mysql.list
    assert_file_absent /usr/share/keyrings/mysql.gpg
}

test_purge_removes_directories_of_removed_packages() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /var/lib/postgresql/15/main /etc/postgresql /var/log/postgresql
    echo conf > /etc/postgresql/15.conf
    echo log > /var/log/postgresql/postgresql.log
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:postgresql@15-main"
    stub systemctl <<'EOF'
case "${1:-}" in
    is-active) exit 1 ;;
    *) exit 0 ;;
esac
EOF
    stub dpkg <<'EOF'
# no package of this installation is installed, and none is left afterwards
exit 1
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_output_contains "[SKIP] No database package of this installation is present."
    assert_file_absent /etc/postgresql
    assert_file_absent /var/log/postgresql
    assert_output_contains "[DEL]  /etc/postgresql"
}

test_purge_removes_packages_with_dnf() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /var/lib/mysql
    state_write \
        "DATABASE_TYPE=mysql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/mysql" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:mysql.service"
    stub systemctl <<'EOF'
case "${1:-}" in
    is-active) exit 1 ;;
    *) exit 0 ;;
esac
EOF
    stub rpm <<'EOF'
if [ "${1:-}" = "-q" ]; then
    case "${2:-}" in
        mysql-community-server) exit 0 ;;
    esac
fi
exit 1
EOF
    stub dnf <<'EOF'
exit 0
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_output_contains "[OK]   Removed package mysql-community-server."
    assert_stub_called dnf "remove -y mysql-community-server"
}

test_purge_reports_dnf_removal_failure() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /var/lib/mysql
    state_write \
        "DATABASE_TYPE=mysql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/mysql" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:mysql.service"
    stub systemctl <<'EOF'
case "${1:-}" in
    is-active) exit 1 ;;
    *) exit 0 ;;
esac
EOF
    stub rpm <<'EOF'
if [ "${1:-}" = "-q" ] && [ "${2:-}" = "mysql-community-server" ]; then
    exit 0
fi
exit 1
EOF
    stub dnf <<'EOF'
echo "dnf: simulated failure" >&2
exit 1
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_output_contains "[WARN] Could not remove package mysql-community-server"
}

test_purge_reports_apt_removal_failure() {
    no_listeners
    stub_pgrep_nothing
    mkdir -p /var/lib/postgresql/15/main
    state_write \
        "DATABASE_TYPE=postgresql" \
        "DATABASE_INTERNAL=true" \
        "DB_DATA_DIR=/var/lib/postgresql/15/main" \
        "DB_DATA_PREEXISTED=false" \
        "DB_MANAGED_BY=systemd:postgresql@15-main"
    stub systemctl <<'EOF'
case "${1:-}" in
    is-active) exit 1 ;;
    *) exit 0 ;;
esac
EOF
    stub dpkg <<'EOF'
if [ "${1:-}" = "-s" ] && [ "${2:-}" = "postgresql-15" ]; then
    echo "Status: install ok installed"
    exit 0
fi
exit 1
EOF
    stub dpkg-query <<'EOF'
exit 1
EOF
    stub apt-get <<'EOF'
if [ "${1:-}" = "-s" ]; then
    echo "The following packages will be REMOVED:"
    echo "  postgresql-15"
    echo "0 upgraded, 0 newly installed, 1 to remove"
    exit 0
fi
echo "apt-get: simulated failure" >&2
exit 1
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_output_contains "[WARN] Could not remove package postgresql-15"
}

test_purge_reports_path_removal_failure() {
    no_listeners
    stub_pgrep_nothing
    make_nginx_pki
    local real_rm
    real_rm="$(command -v rm)"
    stub rm <<EOF
for arg in "\$@"; do
    case "\$arg" in
        *cert.pem)
            echo "rm: simulated failure" >&2
            exit 1
            ;;
    esac
done
exec "${real_rm}" "\$@"
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_output_contains "[WARN]  Failed to remove /etc/nginx/ssl/cert.pem"
    assert_file_exists /etc/nginx/ssl/cert.pem
}

test_uninstall_uses_sudo_when_not_root() {
    no_listeners
    stub_pgrep_nothing
    make_systemd_unit openan-registry-center.service
    local real_id
    real_id="$(command -v id)"
    stub id <<EOF
if [ "\${1:-}" = "-u" ]; then
    echo 1000
    exit 0
fi
exec "${real_id}" "\$@"
EOF
    stub sudo <<'EOF'
exec "$@"
EOF
    stub systemctl <<'EOF'
exit 0
EOF
    run_script "${SCRIPT}" --force
    assert_exit 0
    assert_stub_called sudo "systemctl disable --now openan-registry-center.service"
}

test_purge_removes_through_sudo_when_the_path_is_not_owned() {
    no_listeners
    stub_pgrep_nothing
    make_nginx_pki
    chown 1000:1000 /etc/nginx/ssl
    local real_id
    real_id="$(command -v id)"
    stub id <<EOF
if [ "\${1:-}" = "-u" ]; then
    echo 1000
    exit 0
fi
exec "${real_id}" "\$@"
EOF
    stub sudo <<'EOF'
exec "$@"
EOF
    tty_input $'purge\n'
    run_script "${SCRIPT}" --force --purge
    assert_exit 0
    assert_output_contains "[DEL]  /etc/nginx/ssl/cert.pem"
    assert_file_absent /etc/nginx/ssl/cert.pem
    assert_stub_called sudo "rm -rf -- /etc/nginx/ssl/cert.pem"
}

run_tests "$@"
