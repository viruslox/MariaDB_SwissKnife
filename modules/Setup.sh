#!/usr/bin/env bash
set -euo pipefail

_mod_src="${BASH_SOURCE[0]}"
command -v readlink >/dev/null 2>&1 && _mod_res="$(readlink -f "$_mod_src" 2>/dev/null || true)" && [[ -n "$_mod_res" ]] && _mod_src="$_mod_res"
SCRIPT_DIR="$(cd -P -- "$(dirname -- "$_mod_src")" && pwd)"
unset _mod_src _mod_res
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Interactive setup wizard to configure MariaDB/MySQL credentials and suite settings.
Existing custom settings (binary paths, retention, paths, thresholds, CLIENT_CNF) are preserved.

Options:
  -h, --help    Show this help message

Environment variables:
  MARIADB_SWISSKNIFE_CONF   Override configuration file path
  VLX_CONF_HOME             Base hidden config directory (default: ~/.VLX_SwissTools)
  VLX_DATA_HOME             Base visible data directory (default: ~/VLX_SwissTools)
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        *)
            log_err "Unknown option '$1'."
            usage >&2
            exit 1
            ;;
    esac
done

init_suite
migrate_legacy_config

# Preserve existing custom settings when re-running Setup.sh
EXISTING_DATABASE=""
EXISTING_MYSQLCONNECT=""
EXISTING_MYSQLDUMP=""
EXISTING_MYSQLCHECK=""
EXISTING_BACKUP_DIR="${VLX_DATA_DIR}/backups"
EXISTING_AUDIT_DIR="${VLX_DATA_DIR}/audits"
EXISTING_LOG_DIR="${VLX_DATA_DIR}/logs"
EXISTING_DB_DUMP_MIN="5"
EXISTING_DB_DUMP_EXPIRE="30"
EXISTING_BACKUP_INCLUDE_MYSQL_DB="false"
EXISTING_FRAG_RATIO="0.2"
EXISTING_MIN_DATA_FREE="104857600"
EXISTING_OPTIMIZE_LOCAL="false"
EXISTING_CLIENT_CNF="$DEFAULT_CLIENT_CNF"

EXISTING_USER=""
EXISTING_HOST="localhost"
EXISTING_PORT="3306"
EXISTING_SOCKET=""

if [[ -f "$CONFIG_FILE" ]]; then
    check_file_security "$CONFIG_FILE" false
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
    EXISTING_DATABASE="${DATABASE:-}"
    EXISTING_MYSQLCONNECT="${MYSQLCONNECT:-}"
    EXISTING_MYSQLDUMP="${MYSQLDUMP:-}"
    EXISTING_MYSQLCHECK="${MYSQLCHECK:-}"
    EXISTING_BACKUP_DIR="${BACKUP_DIR:-$EXISTING_BACKUP_DIR}"
    EXISTING_AUDIT_DIR="${AUDIT_DIR:-$EXISTING_AUDIT_DIR}"
    EXISTING_LOG_DIR="${LOG_DIR:-$EXISTING_LOG_DIR}"
    EXISTING_DB_DUMP_MIN="${DB_DUMP_MIN:-$EXISTING_DB_DUMP_MIN}"
    EXISTING_DB_DUMP_EXPIRE="${DB_DUMP_EXPIRE:-$EXISTING_DB_DUMP_EXPIRE}"
    EXISTING_BACKUP_INCLUDE_MYSQL_DB="${BACKUP_INCLUDE_MYSQL_DB:-$EXISTING_BACKUP_INCLUDE_MYSQL_DB}"
    EXISTING_FRAG_RATIO="${FRAG_RATIO:-$EXISTING_FRAG_RATIO}"
    EXISTING_MIN_DATA_FREE="${MIN_DATA_FREE:-$EXISTING_MIN_DATA_FREE}"
    EXISTING_OPTIMIZE_LOCAL="${OPTIMIZE_LOCAL:-$EXISTING_OPTIMIZE_LOCAL}"
    EXISTING_CLIENT_CNF="${CLIENT_CNF:-$DEFAULT_CLIENT_CNF}"

    if [[ -f "$EXISTING_CLIENT_CNF" ]]; then
        check_file_security "$EXISTING_CLIENT_CNF" true
        EXISTING_USER="$(read_cnf_value "$EXISTING_CLIENT_CNF" user || true)"
        _cnf_host="$(read_cnf_value "$EXISTING_CLIENT_CNF" host || true)"
        _cnf_port="$(read_cnf_value "$EXISTING_CLIENT_CNF" port || true)"
        EXISTING_HOST="${_cnf_host:-localhost}"
        EXISTING_PORT="${_cnf_port:-3306}"
        EXISTING_SOCKET="$(read_cnf_value "$EXISTING_CLIENT_CNF" socket || true)"
        unset _cnf_host _cnf_port
    fi
fi

print_header "MariaDB SwissKnife - Setup & Configuration"
echo "This wizard creates (or updates) configuration files for your MariaDB/MySQL service."
echo "Existing custom settings (binary paths, retention, directories, thresholds) are preserved."
echo "Press Ctrl-C or Ctrl-D at any prompt to cancel."
echo ""

# Preserve valid custom binary paths if configured; otherwise detect from PATH (prefers mariadb* over mysql*)
if [[ -n "$EXISTING_MYSQLCONNECT" && -f "$EXISTING_MYSQLCONNECT" && -x "$EXISTING_MYSQLCONNECT" ]]; then
    MYSQLCONNECT="$EXISTING_MYSQLCONNECT"
else
    MYSQLCONNECT="$(find_binary mariadb mysql || true)"
fi
if [[ -z "$MYSQLCONNECT" ]]; then
    log_err "Neither 'mariadb' nor 'mysql' client binary was found in PATH. Aborting."
    exit 1
fi

if [[ -n "$EXISTING_MYSQLDUMP" && -f "$EXISTING_MYSQLDUMP" && -x "$EXISTING_MYSQLDUMP" ]]; then
    MYSQLDUMP="$EXISTING_MYSQLDUMP"
else
    MYSQLDUMP="$(find_binary mariadb-dump mysqldump || true)"
fi
if [[ -z "$MYSQLDUMP" ]]; then
    log_warn "Neither 'mariadb-dump' nor 'mysqldump' was found. Backup and storage engine modules will require it."
fi

if [[ -n "$EXISTING_MYSQLCHECK" && -f "$EXISTING_MYSQLCHECK" && -x "$EXISTING_MYSQLCHECK" ]]; then
    MYSQLCHECK="$EXISTING_MYSQLCHECK"
else
    MYSQLCHECK="$(find_binary mariadb-check mysqlcheck || true)"
fi
if [[ -z "$MYSQLCHECK" ]]; then
    log_warn "Neither 'mariadb-check' nor 'mysqlcheck' was found. Post-migration table analysis will be skipped."
fi

TMP_CNF=""
cleanup() {
    if [[ -n "$TMP_CNF" && -f "$TMP_CNF" ]]; then
        rm -f "$TMP_CNF"
    fi
}
install_cleanup_trap cleanup

get_credentials() {
    print_section "Connection & Storage Settings"
    while true; do
        if [[ -n "$EXISTING_USER" ]]; then
            read_prompt "Database User (press Enter for '${EXISTING_USER}'): " MYSQL_USER
            MYSQL_USER="${MYSQL_USER:-$EXISTING_USER}"
        else
            read_prompt "Database User: " MYSQL_USER
        fi
        if [[ -n "$MYSQL_USER" ]]; then
            break
        fi
        log_warn "Database user cannot be empty."
    done

    read_prompt "Database Password for ${MYSQL_USER} (leave empty for socket/no password): " MYSQL_PASSWORD true

    if [[ -n "$EXISTING_DATABASE" ]]; then
        read_prompt "Default Database Name (press Enter for '${EXISTING_DATABASE}', '-' to clear): " DATABASE
        if [[ "$DATABASE" == "-" ]]; then
            DATABASE=""
        else
            DATABASE="${DATABASE:-$EXISTING_DATABASE}"
        fi
    else
        read_prompt "Default Database Name (leave empty for server-wide operations only): " DATABASE
    fi

    read_prompt "Database Host (press Enter for '${EXISTING_HOST}'): " MYSQL_HOST
    MYSQL_HOST="${MYSQL_HOST:-$EXISTING_HOST}"

    while true; do
        read_prompt "Database Port (press Enter for '${EXISTING_PORT}'): " MYSQL_PORT
        MYSQL_PORT="${MYSQL_PORT:-$EXISTING_PORT}"
        if [[ "$MYSQL_PORT" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$MYSQL_PORT >= 1 && 10#$MYSQL_PORT <= 65535 )); then
            MYSQL_PORT=$((10#$MYSQL_PORT))
            break
        fi
        log_warn "Invalid port '$MYSQL_PORT'. Enter a number between 1 and 65535."
    done

    if [[ -n "$EXISTING_SOCKET" ]]; then
        read_prompt "Unix Socket Path (press Enter for '${EXISTING_SOCKET}', '-' for default): " MYSQL_SOCKET
        if [[ "$MYSQL_SOCKET" == "-" ]]; then
            MYSQL_SOCKET=""
        else
            MYSQL_SOCKET="${MYSQL_SOCKET:-$EXISTING_SOCKET}"
        fi
    else
        read_prompt "Unix Socket Path (optional, press Enter for client default): " MYSQL_SOCKET
    fi

    if [[ "$MYSQL_HOST" == "localhost" && "$MYSQL_PORT" != "3306" && -z "$MYSQL_SOCKET" ]]; then
        log_warn "Note: MariaDB/MySQL clients ignore port '${MYSQL_PORT}' when host is 'localhost' (Unix socket is used). Use '127.0.0.1' for TCP."
    fi

    if [[ -z "$MYSQL_PASSWORD" && "$MYSQL_HOST" != "localhost" && -z "$MYSQL_SOCKET" ]]; then
        log_warn "Empty password specified for non-local host '${MYSQL_HOST}:${MYSQL_PORT}'. Ensure the remote server intentionally permits passwordless/plugin authentication."
    fi

    local cur_data_base new_data_base="" norm_new=""
    cur_data_base="$(_canonicalize_path "$(dirname -- "$EXISTING_BACKUP_DIR")")"
    read_prompt "Data Directory for backups/audits/logs (press Enter to keep '${cur_data_base}'): " new_data_base
    new_data_base="$(_trim_ws "$new_data_base")"
    if [[ -n "$new_data_base" ]]; then
        norm_new="$(_canonicalize_path "$new_data_base")"
        if [[ "$norm_new" == "/" ]]; then
            log_warn "Ignoring '/' as Data Directory; keeping '${cur_data_base}'."
        elif [[ "$norm_new" != "$cur_data_base" ]]; then
            EXISTING_BACKUP_DIR="${norm_new}/backups"
            EXISTING_AUDIT_DIR="${norm_new}/audits"
            EXISTING_LOG_DIR="${norm_new}/logs"
        fi
    fi
}

save_configuration() {
    local client_cnf="${EXISTING_CLIENT_CNF:-$DEFAULT_CLIENT_CNF}"
    local had_cnf="false" had_conf="false"
    [[ -f "$client_cnf" ]] && had_cnf="true"
    [[ -f "$CONFIG_FILE" ]] && had_conf="true"

    if [[ "$had_conf" == "true" || "$had_cnf" == "true" ]]; then
        local confirm_overwrite=""
        log_warn "Existing configuration/credentials detected:"
        [[ "$had_conf" == "true" ]] && log_detail "Config:      $CONFIG_FILE"
        [[ "$had_cnf" == "true" ]]  && log_detail "Credentials: $client_cnf"
        read_prompt "Overwrite existing configuration/credentials? (timestamped .bak backups will be created) [y/N]: " confirm_overwrite false \
            "Non-interactive mode: cannot confirm overwriting existing configuration/credentials."
        if [[ ! "$confirm_overwrite" =~ ^[Yy]([Ee][Ss])?$ ]]; then
            log_info "Overwrite cancelled. Existing configuration and credentials were left untouched."
            return 1
        fi
    fi

    # Stage CONFIG_FILE first so both files stay consistent on disk errors
    local cfg_dir tmp_conf="" conf_bak="" cnf_bak=""
    cfg_dir="$(dirname -- "$CONFIG_FILE")"
    ensure_private_dir "$cfg_dir"
    tmp_conf="$(umask 077 && mktemp "${cfg_dir}/.mariadb-conf.XXXXXX")"
    (
        umask 077
        {
            printf '# MariaDB SwissKnife Configuration\n'
            printf '# Updated on %s\n\n' "$(date)"
            printf '# Client credentials option file (read via --defaults-file)\n'
            printf 'CLIENT_CNF=%q\n' "$client_cnf"
            printf 'DATABASE=%q\n\n' "$DATABASE"
            printf '# Binaries Paths\n'
            printf 'MYSQLCONNECT=%q\n' "$MYSQLCONNECT"
            printf 'MYSQLDUMP=%q\n' "$MYSQLDUMP"
            printf 'MYSQLCHECK=%q\n\n' "$MYSQLCHECK"
            printf '# Backup Settings\n'
            printf 'BACKUP_DIR=%q\n' "$EXISTING_BACKUP_DIR"
            printf '# Minimum number of backups to keep per database\n'
            printf 'DB_DUMP_MIN=%q\n' "$EXISTING_DB_DUMP_MIN"
            printf '# Days after which backups beyond DB_DUMP_MIN expire\n'
            printf 'DB_DUMP_EXPIRE=%q\n' "$EXISTING_DB_DUMP_EXPIRE"
            printf '# Set to true to include the system mysql schema in logical dumps\n'
            printf 'BACKUP_INCLUDE_MYSQL_DB=%q\n\n' "$EXISTING_BACKUP_INCLUDE_MYSQL_DB"
            printf '# Maintenance Settings\n'
            printf '# Minimum fragmentation ratio (0.2 = 20%%) and data_free in bytes (100MB)\n'
            printf 'FRAG_RATIO=%q\n' "$EXISTING_FRAG_RATIO"
            printf 'MIN_DATA_FREE=%q\n' "$EXISTING_MIN_DATA_FREE"
            printf '# Set to true to run OPTIMIZE LOCAL TABLE (skip binlog replication)\n'
            printf 'OPTIMIZE_LOCAL=%q\n\n' "$EXISTING_OPTIMIZE_LOCAL"
            printf '# Security Audit & Logs Settings\n'
            printf 'AUDIT_DIR=%q\n' "$EXISTING_AUDIT_DIR"
            printf 'LOG_DIR=%q\n' "$EXISTING_LOG_DIR"
        } > "$tmp_conf" || exit 1
        chmod 600 "$tmp_conf" || exit 1
    ) || {
        rm -f "$tmp_conf"
        log_err "Failed to stage configuration file '$CONFIG_FILE'."
        exit 1
    }

    write_client_cnf "$client_cnf" "$MYSQL_USER" "$MYSQL_PASSWORD" "$MYSQL_HOST" "$MYSQL_PORT" "$MYSQL_SOCKET" "true" || {
        rm -f "$tmp_conf"
        log_err "Failed to write credentials file '$client_cnf'."
        exit 1
    }
    cnf_bak="${_LAST_CNF_BACKUP:-}"

    if [[ "$had_conf" == "true" ]]; then
        backup_file_private "$CONFIG_FILE" conf_bak || {
            rm -f "$tmp_conf"
            log_err "Failed to back up existing configuration file '$CONFIG_FILE'."
            exit 1
        }
    fi
    mv -f "$tmp_conf" "$CONFIG_FILE"

    # Initialize module log inside the final configured LOG_DIR (avoids polluting default dir on external profiles)
    LOG_DIR="$EXISTING_LOG_DIR"
    init_module_log "setup"

    if [[ -n "$conf_bak" ]]; then
        log_info "Previous configuration backed up (chmod 600) to: ${conf_bak}"
    fi
    if [[ -n "$cnf_bak" ]]; then
        log_info "Previous credentials backed up (chmod 600) to: ${cnf_bak}"
    fi
    log_info "Configuration saved in: $CONFIG_FILE"
    log_info "Credentials saved (chmod 600) in: $client_cnf"
}

# Create temporary credentials file in config dir (or /tmp if config dir not yet writable)
make_temp_cnf() {
    local cfg_dir
    cfg_dir="$(dirname -- "$CONFIG_FILE")"
    ( umask 077; mkdir -p "$cfg_dir" ) 2>/dev/null || true
    if [[ -w "$cfg_dir" ]]; then
        ( umask 077; mktemp "${cfg_dir}/.mariadb-test.XXXXXX" )
    else
        ( umask 077; mktemp "${TMPDIR:-/tmp}/.mariadb-test.XXXXXX" )
    fi
}

# Main loop
while true; do
    get_credentials

    # Remember entered values so retries don't force retyping everything on a typo
    EXISTING_USER="$MYSQL_USER"
    EXISTING_DATABASE="$DATABASE"
    EXISTING_HOST="$MYSQL_HOST"
    EXISTING_PORT="$MYSQL_PORT"
    EXISTING_SOCKET="$MYSQL_SOCKET"

    TMP_CNF="$(make_temp_cnf)"
    write_client_cnf "$TMP_CNF" "$MYSQL_USER" "$MYSQL_PASSWORD" "$MYSQL_HOST" "$MYSQL_PORT" "$MYSQL_SOCKET"

    CONN_OK=1
    if ! ERR_MSG="$("$MYSQLCONNECT" --defaults-file="$TMP_CNF" -e "SELECT 1" 2>&1 >/dev/null)"; then
        CONN_OK=0
        log_warn "Connection failed: $ERR_MSG"
    elif [[ -n "$DATABASE" ]]; then
        if ! ERR_MSG="$("$MYSQLCONNECT" --defaults-file="$TMP_CNF" -A -D "$DATABASE" -e "SELECT 1" 2>&1 >/dev/null)"; then
            CONN_OK=0
            log_warn "Connected to server, but cannot access database '$DATABASE': $ERR_MSG"
        fi
    fi

    rm -f "$TMP_CNF"
    TMP_CNF=""

    if [[ "$CONN_OK" -eq 1 ]]; then
        log_ok "Credentials verified: Connected."
        if [[ -z "$DATABASE" ]]; then
            log_warn "No default database configured. modules/Maintenance.sh and modules/StorageEngine.sh require DATABASE (or --db)."
        fi
        if save_configuration; then
            log_success "Setup completed."
        fi
        break
    else
        read_prompt "Do you want to retry? [Y/n]: " REPLY
        if [[ "$REPLY" =~ ^[Nn]([Oo])?$ ]]; then
            log_info "Setup aborted by user."
            exit 1
        fi
    fi
done

exit 0
