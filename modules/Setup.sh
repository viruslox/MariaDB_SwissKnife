#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

init_suite
migrate_legacy_config

echo "This script creates (or re-creates) the configuration files for your MariaDB/MySQL service."
echo "If you already have a configuration file, press Ctrl-C before answering the prompts."
echo ""

# Detect database client binaries (prefers mariadb* over deprecated mysql*)
MYSQLCONNECT="$(find_binary mariadb mysql || true)"
if [[ -z "$MYSQLCONNECT" ]]; then
    log_err "Neither 'mariadb' nor 'mysql' client binary was found in PATH. Aborting."
    exit 1
fi

MYSQLDUMP="$(find_binary mariadb-dump mysqldump || true)"
if [[ -z "$MYSQLDUMP" ]]; then
    log_warn "Neither 'mariadb-dump' nor 'mysqldump' was found. Backup and storage engine modules will require it."
fi

MYSQLCHECK="$(find_binary mariadb-check mysqlcheck || true)"
if [[ -z "$MYSQLCHECK" ]]; then
    log_warn "Neither 'mariadb-check' nor 'mysqlcheck' was found. Post-migration table analysis will be skipped."
fi

TMP_CNF=""
cleanup() {
    if [[ -n "$TMP_CNF" && -f "$TMP_CNF" ]]; then
        rm -f "$TMP_CNF"
    fi
}
trap cleanup EXIT

get_credentials() {
    while true; do
        printf 'Database User: '
        IFS= read -r MYSQL_USER
        if [[ -n "$MYSQL_USER" ]]; then
            break
        fi
        log_warn "Database user cannot be empty."
    done

    printf 'Database Password for %s: ' "$MYSQL_USER"
    IFS= read -r -s MYSQL_PASSWORD
    printf '\n'

    printf 'Default Database Name (leave empty for server-wide operations only): '
    IFS= read -r DATABASE

    printf 'Database Host (press Enter for localhost): '
    IFS= read -r MYSQL_HOST
    MYSQL_HOST="${MYSQL_HOST:-localhost}"

    while true; do
        printf 'Database Port (press Enter for 3306): '
        IFS= read -r MYSQL_PORT
        MYSQL_PORT="${MYSQL_PORT:-3306}"
        if [[ "$MYSQL_PORT" =~ ^[0-9]+$ ]] && (( MYSQL_PORT >= 1 && MYSQL_PORT <= 65535 )); then
            break
        fi
        log_warn "Invalid port '$MYSQL_PORT'. Enter a number between 1 and 65535."
    done
}

save_configuration() {
    local client_cnf="$DEFAULT_CLIENT_CNF"
    write_client_cnf "$client_cnf" "$MYSQL_USER" "$MYSQL_PASSWORD" "$MYSQL_HOST" "$MYSQL_PORT"

    (
        umask 077
        mkdir -p "$(dirname "$CONFIG_FILE")"
        {
            printf '# MariaDB SwissKnife Configuration\n'
            printf '# Updated on %s\n\n' "$(date)"
            printf '# Client credentials option file (read via --defaults-extra-file)\n'
            printf 'CLIENT_CNF=%q\n' "$client_cnf"
            printf 'DATABASE=%q\n\n' "$DATABASE"
            printf '# Binaries Paths\n'
            printf 'MYSQLCONNECT=%q\n' "$MYSQLCONNECT"
            printf 'MYSQLDUMP=%q\n' "$MYSQLDUMP"
            printf 'MYSQLCHECK=%q\n\n' "$MYSQLCHECK"
            printf '# Backup Settings\n'
            printf 'BACKUP_DIR=%q\n' "${SUITE_DIR}/backups"
            printf '# Minimum number of backups to keep per database\n'
            printf 'DB_DUMP_MIN=5\n'
            printf '# Days after which backups beyond DB_DUMP_MIN expire\n'
            printf 'DB_DUMP_EXPIRE=30\n\n'
            printf '# Maintenance Settings\n'
            printf '# Minimum fragmentation ratio (0.2 = 20%%) and data_free in bytes (100MB)\n'
            printf 'FRAG_RATIO=0.2\n'
            printf 'MIN_DATA_FREE=104857600\n\n'
            printf '# Security Audit & Logs Settings\n'
            printf 'AUDIT_DIR=%q\n' "${SUITE_DIR}/audits"
            printf 'LOG_DIR=%q\n' "${SUITE_DIR}/logs"
        } > "$CONFIG_FILE"
        chmod 600 "$CONFIG_FILE"
    )

    log_info "Configuration saved in: $CONFIG_FILE"
    log_info "Credentials saved (chmod 600) in: $client_cnf"
}

# Main loop
while true; do
    get_credentials

    TMP_CNF="$(mktemp "${SUITE_DIR}/config/.mariadb-test.XXXXXX")"
    write_client_cnf "$TMP_CNF" "$MYSQL_USER" "$MYSQL_PASSWORD" "$MYSQL_HOST" "$MYSQL_PORT"

    CONN_OK=1
    if ! ERR_MSG="$("$MYSQLCONNECT" --defaults-extra-file="$TMP_CNF" -e "SELECT 1" 2>&1 >/dev/null)"; then
        CONN_OK=0
        log_warn "Connection failed: $ERR_MSG"
    elif [[ -n "$DATABASE" ]]; then
        if ! ERR_MSG="$("$MYSQLCONNECT" --defaults-extra-file="$TMP_CNF" -A -D "$DATABASE" -e "SELECT 1" 2>&1 >/dev/null)"; then
            CONN_OK=0
            log_warn "Connected to server, but cannot access database '$DATABASE': $ERR_MSG"
        fi
    fi

    rm -f "$TMP_CNF"
    TMP_CNF=""

    if [[ "$CONN_OK" -eq 1 ]]; then
        log_ok "Credentials verified: Connected."
        if [[ -z "$DATABASE" ]]; then
            log_warn "No default database configured. modules/Maintenance.sh and modules/StorageEngine.sh require DATABASE to be set."
        fi
        save_configuration
        break
    else
        printf 'Do you want to retry? [Y/n]: '
        IFS= read -r REPLY
        if [[ "$REPLY" =~ ^[Nn]$ ]]; then
            log_info "Setup aborted by user."
            exit 1
        fi
    fi
done

exit 0
