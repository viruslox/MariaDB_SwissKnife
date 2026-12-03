#!/bin/bash
# Shared helpers for MariaDB SwissKnife scripts.

# Guard against multiple sourcing
if [[ -n "${_MARIADB_SWISSKNIFE_COMMON_LOADED:-}" ]]; then
    return 0
fi
_MARIADB_SWISSKNIFE_COMMON_LOADED=1

# Resolve repository root directory regardless of current working directory (e.g. cron)
SWISSKNIFE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="${MARIADB_SWISSKNIFE_CONF:-${SWISSKNIFE_ROOT}/mariadb.conf}"
DEFAULT_CLIENT_CNF="${SWISSKNIFE_ROOT}/.mariadb-client.cnf"

# Logging helpers
log_info()    { printf '[INFO]: %s\n' "$*"; }
log_ok()      { printf '[OK]: %s\n' "$*"; }
log_success() { printf '[SUCCESS]: %s\n' "$*"; }
log_warn()    { printf '[WARN]: %s\n' "$*" >&2; }
log_err()     { printf '[ERR]: %s\n' "$*" >&2; }

# Find first available executable among candidate names (prefers mariadb* over deprecated mysql*)
find_binary() {
    local candidate path
    for candidate in "$@"; do
        if path="$(command -v "$candidate" 2>/dev/null)" && [[ -x "$path" ]]; then
            printf '%s\n' "$path"
            return 0
        fi
    done
    return 1
}

# Escape a string for safe inclusion inside double quotes in a MariaDB/MySQL .cnf option file
escape_cnf_value() {
    local val="$1"
    val="${val//\\/\\\\}"
    val="${val//\"/\\\"}"
    printf '%s' "$val"
}

# Write a [client] option file safely (umask 077 prevents world-readable race condition)
write_client_cnf() {
    local target="$1"
    local user="$2"
    local password="$3"
    local host="$4"
    local port="$5"

    (
        umask 077
        {
            printf '# MariaDB SwissKnife client credentials (auto-generated)\n'
            printf '[client]\n'
            printf 'user="%s"\n' "$(escape_cnf_value "$user")"
            printf 'password="%s"\n' "$(escape_cnf_value "$password")"
            printf 'host="%s"\n' "$(escape_cnf_value "$host")"
            printf 'port="%s"\n' "$(escape_cnf_value "$port")"
        } > "$target"
        chmod 600 "$target"
    )
}

# Load configuration and validate client option file
load_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        log_err "Configuration file '$CONFIG_FILE' not found. Run ${SWISSKNIFE_ROOT}/setup.sh first."
        exit 1
    fi

    # shellcheck disable=SC1090
    source "$CONFIG_FILE"

    CLIENT_CNF="${CLIENT_CNF:-$DEFAULT_CLIENT_CNF}"
    if [[ ! -f "$CLIENT_CNF" ]]; then
        log_err "Client credentials file '$CLIENT_CNF' not found. Run ${SWISSKNIFE_ROOT}/setup.sh first."
        exit 1
    fi

    # Warn if credential file has overly permissive permissions
    local perms
    perms="$(stat -c '%a' "$CLIENT_CNF" 2>/dev/null || true)"
    if [[ -n "$perms" && "$perms" != "600" && "$perms" != "400" ]]; then
        log_warn "Credentials file '$CLIENT_CNF' has permissions $perms (recommended: 600). Tightening..."
        chmod 600 "$CLIENT_CNF" || log_warn "Could not change permissions on '$CLIENT_CNF'."
    fi

    # Apply safe defaults for optional parameters
    DATABASE="${DATABASE:-}"
    BACKUP_DIR="${BACKUP_DIR:-${HOME}/db_backups}"
    AUDIT_DIR="${AUDIT_DIR:-${HOME}/db_audits}"
    DB_DUMP_MIN="${DB_DUMP_MIN:-5}"
    DB_DUMP_EXPIRE="${DB_DUMP_EXPIRE:-30}"
    FRAG_RATIO="${FRAG_RATIO:-0.2}"
    MIN_DATA_FREE="${MIN_DATA_FREE:-104857600}"
}

# Verify that required binary variables are non-empty and point to executables
require_binaries() {
    local var_name bin_path missing=0
    for var_name in "$@"; do
        bin_path="${!var_name:-}"
        if [[ -z "$bin_path" || ! -x "$bin_path" ]]; then
            log_err "Required binary '$var_name' is missing or not executable (${bin_path:-unset})."
            missing=1
        fi
    done

    if [[ "$missing" -ne 0 ]]; then
        log_err "Install the MariaDB/MySQL client package for your distribution and re-run setup.sh."
        exit 1
    fi
}

# Validate that a value is a non-negative integer
is_non_negative_int() {
    [[ "$1" =~ ^[0-9]+$ ]]
}

# Escape a string literal for SQL single-quoted contexts
escape_sql_literal() {
    local val="$1"
    val="${val//\\/\\\\}"
    val="${val//\'/\'\'}"
    printf '%s' "$val"
}

# Escape a SQL identifier for backtick-quoted contexts
escape_sql_ident() {
    local val="$1"
    val="${val//\`/\`\`}"
    printf '%s' "$val"
}

# Execute mariadb/mysql client using --defaults-extra-file (never exposes password on CLI)
db_exec() {
    "$MYSQLCONNECT" --defaults-extra-file="$CLIENT_CNF" "$@"
}

# Verify database connectivity (optionally checking target database access)
check_db_connection() {
    local target_db="${1:-}"
    local err_out
    if [[ -n "$target_db" ]]; then
        if ! err_out="$(db_exec -A -D "$target_db" -e "SELECT 1" 2>&1 >/dev/null)"; then
            log_err "Failed to connect to database '$target_db': $err_out"
            return 1
        fi
    else
        if ! err_out="$(db_exec -e "SELECT 1" 2>&1 >/dev/null)"; then
            log_err "Failed to connect to database server: $err_out"
            return 1
        fi
    fi
    return 0
}
