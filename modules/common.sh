#!/usr/bin/env bash
# Common initialization and shared helpers for MariaDB SwissKnife modules.

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "[ERR]: common.sh is a library and must be sourced, not executed directly." >&2
    exit 1
fi

# Guard against multiple sourcing
if [[ -n "${_MARIADB_SWISSKNIFE_COMMON_LOADED:-}" ]]; then
    return 0
fi
_MARIADB_SWISSKNIFE_COMMON_LOADED=1

# Resolve real directory of a script path (follows symlinks when possible)
_resolve_script_dir() {
    local src="$1"
    local resolved=""
    if command -v readlink >/dev/null 2>&1; then
        resolved="$(readlink -f "$src" 2>/dev/null || true)"
    fi
    if [[ -n "$resolved" ]]; then
        dirname -- "$resolved"
    else
        (cd -P -- "$(dirname -- "$src")" && pwd)
    fi
}

# Canonicalize a file path (even if the file does not exist yet) for reliable comparisons & lock scoping
_canonicalize_path() {
    local target="$1"
    local dir base real_dir
    dir="$(dirname -- "$target")"
    base="$(basename -- "$target")"
    if real_dir="$(cd -P -- "$dir" 2>/dev/null && pwd)"; then
        printf '%s/%s' "$real_dir" "$base"
    else
        printf '%s' "$target"
    fi
}

# Resolve suite root directory regardless of current working directory (e.g. cron) or symlinks
COMMON_DIR="$(_resolve_script_dir "${BASH_SOURCE[0]}")"
SUITE_DIR="${SUITE_DIR:-$(cd -P -- "${COMMON_DIR}/.." && pwd)}"

# Standardized VLX_SwissTools paths:
# - Hidden config dir:  ~/.VLX_SwissTools/MariaDB_SwissKnife (mode 0700)
# - Visible data dir:   ~/VLX_SwissTools/MariaDB_SwissKnife  (configurable in .conf)
VLX_CONF_HOME="${VLX_CONF_HOME:-${HOME}/.VLX_SwissTools}"
VLX_DATA_HOME="${VLX_DATA_HOME:-${HOME}/VLX_SwissTools}"
VLX_CONF_DIR="${VLX_CONF_HOME}/MariaDB_SwissKnife"
VLX_DATA_DIR="${VLX_DATA_HOME}/MariaDB_SwissKnife"

DEFAULT_CONFIG_FILE="$(_canonicalize_path "${VLX_CONF_DIR}/MariaDB_SwissKnife.conf")"
CONFIG_FILE="$(_canonicalize_path "${MARIADB_SWISSKNIFE_CONF:-${CONFIG_FILE:-${DEFAULT_CONFIG_FILE}}}")"

# Derive default client credentials file adjacent to CONFIG_FILE so external profiles stay isolated
if [[ "$CONFIG_FILE" == "$DEFAULT_CONFIG_FILE" ]]; then
    DEFAULT_CLIENT_CNF="${VLX_CONF_DIR}/.mariadb-client.cnf"
else
    _cfg_dir="$(dirname -- "$CONFIG_FILE")"
    _cfg_base="$(basename -- "$CONFIG_FILE" .conf)"
    _cfg_base="${_cfg_base#.}"
    DEFAULT_CLIENT_CNF="${_cfg_dir}/.${_cfg_base}.cnf"
    unset _cfg_dir _cfg_base
fi

MODULE_LOG_FILE=""
_LOCK_FD=""
_LOCK_FILE=""

_write_log_line() {
    local level="$1"
    shift
    if [[ -n "${MODULE_LOG_FILE:-}" ]]; then
        if [[ ! -f "$MODULE_LOG_FILE" ]]; then
            ( umask 077; printf '[%s] [%s]: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$*" >> "$MODULE_LOG_FILE" ) 2>/dev/null || true
        else
            printf '[%s] [%s]: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$*" >> "$MODULE_LOG_FILE" 2>/dev/null || true
        fi
    fi
}

# Standardized SwissKnife logging & formatting helpers
log_info()    { printf '[INFO]: %s\n' "$*"; _write_log_line "INFO" "$*"; }
log_ok()      { printf '[OK]: %s\n' "$*"; _write_log_line "OK" "$*"; }
log_success() { printf '[SUCCESS]: %s\n' "$*"; _write_log_line "SUCCESS" "$*"; }
log_warn()    { printf '[WARN]: %s\n' "$*" >&2; _write_log_line "WARN" "$*"; }
log_err()     { printf '[ERR]: %s\n' "$*" >&2; _write_log_line "ERR" "$*"; }

print_header() {
    echo ""
    echo "================================================"
    echo "  $*"
    echo "================================================"
}

print_section() {
    echo "--- $* ---"
}

# Register cleanup trap safely for EXIT, INT, and TERM (avoids leaked temp files on Ctrl-C/kill)
install_cleanup_trap() {
    local cleanup_fn="$1"
    trap "$cleanup_fn" EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

# Log an indented detail line both to stdout and to the active module log file
log_detail() {
    printf '  %s\n' "$*"
    _write_log_line "DETAIL" "$*"
}

# Log every line from an error file to stderr and to the active module log file
log_err_file() {
    local err_file="$1"
    [[ -s "$err_file" ]] || return 0
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        printf '  %s\n' "$line" >&2
        _write_log_line "ERR" "  $line"
    done < "$err_file"
}

# Uniform boolean helper for config values and environment flags
is_true() {
    local val="${1:-}"
    [[ "${val,,}" == "true" || "$val" == "1" || "${val,,}" == "yes" ]]
}

# Shared self-update via git pull --ff-only
self_update() {
    local from_menu="${1:-false}"
    log_info "Updating MariaDB SwissKnife..."
    if ! command -v git >/dev/null 2>&1; then
        log_err "'git' is not installed. Please install git."
        return 1
    fi
    if ! git -C "$SUITE_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        log_err "'${SUITE_DIR}' is not a git repository. Cannot auto-update."
        return 1
    fi
    local head_before head_after
    head_before="$(git -C "$SUITE_DIR" rev-parse HEAD 2>/dev/null || true)"
    if git -C "$SUITE_DIR" pull --ff-only; then
        head_after="$(git -C "$SUITE_DIR" rev-parse HEAD 2>/dev/null || true)"
        log_success "Update completed successfully."
        if [[ "$from_menu" == "true" && -n "$head_before" && "$head_before" != "$head_after" ]]; then
            log_info "Update applied (${head_before:0:7} -> ${head_after:0:7}). Exiting so the updated scripts can be reloaded cleanly."
            exit 0
        fi
        return 0
    else
        log_err "Update failed (check connectivity, local modifications, or git configuration)."
        return 1
    fi
}

# Ensure essential runtime directories exist with restricted permissions (skipped on external custom configs)
init_suite() {
    local force="${1:-false}"
    if [[ "$force" != "true" && "$CONFIG_FILE" != "$DEFAULT_CONFIG_FILE" ]]; then
        return 0
    fi
    (
        umask 077
        mkdir -p "${VLX_CONF_DIR}"
        chmod 700 "${VLX_CONF_DIR}" 2>/dev/null || true
    )
    mkdir -p "${VLX_DATA_DIR}"
    (
        umask 077
        mkdir -p "${VLX_DATA_DIR}/backups"
        mkdir -p "${VLX_DATA_DIR}/audits"
        mkdir -p "${VLX_DATA_DIR}/logs"
    )
}

# Initialize persistent module log inside LOG_DIR (chmod 600)
init_module_log() {
    local module_name="$1"
    local log_dir="${LOG_DIR:-${VLX_DATA_DIR}/logs}"
    if ( umask 077; mkdir -p "$log_dir" ) 2>/dev/null && [[ -w "$log_dir" ]]; then
        MODULE_LOG_FILE="${log_dir}/${module_name}.log"
        if [[ ! -f "$MODULE_LOG_FILE" ]]; then
            ( umask 077; : > "$MODULE_LOG_FILE"; chmod 600 "$MODULE_LOG_FILE" ) 2>/dev/null || MODULE_LOG_FILE=""
        else
            chmod 600 "$MODULE_LOG_FILE" 2>/dev/null || true
            if [[ ! -w "$MODULE_LOG_FILE" ]]; then
                MODULE_LOG_FILE=""
            fi
        fi
    else
        MODULE_LOG_FILE=""
    fi
}

# Acquire a non-blocking exclusive flock scoped per user and per configuration file
acquire_lock() {
    local lock_name="$1"
    if ! command -v flock >/dev/null 2>&1; then
        log_warn "'flock' not found; skipping concurrency lock for '${lock_name}'."
        return 0
    fi

    local lock_dir="${LOG_DIR:-${VLX_DATA_DIR}/logs}"
    if ! ( umask 077; mkdir -p "$lock_dir" ) 2>/dev/null || [[ ! -w "$lock_dir" ]]; then
        local uid
        uid="$(id -u)"
        lock_dir="${TMPDIR:-/tmp}/mariadb-swissknife-${uid}"
        ( umask 077; mkdir -p "$lock_dir" ) 2>/dev/null || true
        if [[ ! -d "$lock_dir" || ! -O "$lock_dir" || ! -w "$lock_dir" ]]; then
            log_err "Could not create a secure user-owned lock directory at '$lock_dir'."
            exit 1
        fi
    fi

    # Scope lock by canonical CONFIG_FILE checksum + UID so independent profiles/users do not collide
    local cfg_tag
    cfg_tag="$(printf '%s' "$CONFIG_FILE" | cksum | awk '{print $1}')"
    _LOCK_FILE="${lock_dir}/.mariadb_swissknife_${lock_name}_$(id -u)_${cfg_tag}.lock"

    if ! (
        umask 077
        : >> "$_LOCK_FILE"
        chmod 600 "$_LOCK_FILE" 2>/dev/null || true
    ) 2>/dev/null; then
        log_err "Unable to open lock file '$_LOCK_FILE'."
        exit 1
    fi

    if ! exec {_LOCK_FD}>"$_LOCK_FILE"; then
        log_err "Unable to acquire file descriptor for lock file '$_LOCK_FILE'."
        exit 1
    fi
    if ! flock -n "$_LOCK_FD"; then
        log_err "Another '${lock_name}' instance is already running for this configuration (lock: $_LOCK_FILE). Aborting."
        exit 1
    fi
}

# Safe interactive prompt reader that handles EOF (Ctrl-D / cron / non-TTY) by exiting non-zero
read_prompt() {
    local _rp_prompt="$1"
    local _rp_var_name="$2"
    local _rp_secret="${3:-false}"
    local _rp_input=""

    printf '%s' "$_rp_prompt"
    if [[ "$_rp_secret" == "true" ]]; then
        if ! IFS= read -r -s _rp_input; then
            printf '\n'
            log_err "Input cancelled (EOF / non-interactive stdin)."
            exit 1
        fi
        printf '\n'
    else
        if ! IFS= read -r _rp_input; then
            printf '\n'
            log_err "Input cancelled (EOF / non-interactive stdin)."
            exit 1
        fi
    fi

    printf -v "$_rp_var_name" '%s' "$_rp_input"
}

# Verify file ownership and permissions before sourcing or reading credentials (fail-closed)
check_file_security() {
    local target="$1"
    local require_private="${2:-false}"

    local perms owner cur_uid
    perms="$(stat -L -c '%a' "$target" 2>/dev/null || stat -L -f '%Lp' "$target" 2>/dev/null || true)"
    owner="$(stat -L -c '%u' "$target" 2>/dev/null || stat -L -f '%u' "$target" 2>/dev/null || true)"
    if [[ -z "$perms" || ! "$perms" =~ ^[0-7]+$ || -z "$owner" || ! "$owner" =~ ^[0-9]+$ ]]; then
        log_err "Could not verify security attributes (permissions/ownership) of '$target'."
        exit 1
    fi

    cur_uid="$(id -u)"
    if [[ "$owner" != "$cur_uid" && "$owner" != "0" ]]; then
        log_err "Refusing to trust file '$target' owned by UID $owner (expected UID $cur_uid or root)."
        exit 1
    fi

    local mode=$((8#$perms))
    local group_other_write=$((mode & 8#022))
    local group_other_any=$((mode & 8#077))

    if (( group_other_write != 0 )); then
        log_warn "File '$target' is writable by group/others (mode $perms). Tightening to 600..."
        if ! chmod 600 "$target" 2>/dev/null; then
            log_err "Refusing to use insecure writable file '$target' (mode $perms)."
            exit 1
        fi
        return 0
    fi

    if [[ "$require_private" == "true" ]] && (( group_other_any != 0 )); then
        log_warn "Credentials file '$target' has permissions $perms (recommended: 600). Tightening..."
        if ! chmod 600 "$target" 2>/dev/null; then
            log_err "Could not tighten permissions on credentials file '$target' (mode $perms)."
            exit 1
        fi
    fi
}

# Find first available executable among candidate names (prefers mariadb* over deprecated mysql*)
find_binary() {
    local candidate path
    for candidate in "$@"; do
        if path="$(type -P "$candidate" 2>/dev/null)" && [[ -f "$path" && -x "$path" ]]; then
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

# Write a [client] option file atomically and safely (umask 077 prevents world-readable race condition).
# Pass $7="true" to back up any pre-existing file to <target>.bak (chmod 600) before overwriting.
write_client_cnf() {
    local target="$1"
    local user="$2"
    local password="$3"
    local host="$4"
    local port="$5"
    local socket="${6:-}"
    local backup_existing="${7:-false}"

    (
        umask 077
        local target_dir tmp_file
        target_dir="$(dirname -- "$target")"
        mkdir -p "$target_dir"
        tmp_file="$(mktemp "${target_dir}/.mariadb-cnf.XXXXXX")"
        trap 'rm -f "$tmp_file"' EXIT
        {
            printf '# MariaDB SwissKnife client credentials (auto-generated)\n'
            printf '[client]\n'
            printf 'user="%s"\n' "$(escape_cnf_value "$user")"
            printf 'password="%s"\n' "$(escape_cnf_value "$password")"
            printf 'host="%s"\n' "$(escape_cnf_value "$host")"
            printf 'port="%s"\n' "$(escape_cnf_value "$port")"
            if [[ -n "$socket" ]]; then
                printf 'socket="%s"\n' "$(escape_cnf_value "$socket")"
            fi
        } > "$tmp_file"
        chmod 600 "$tmp_file"
        if [[ "$backup_existing" == "true" && -f "$target" ]]; then
            cp -p "$target" "${target}.bak"
            chmod 600 "${target}.bak"
        fi
        mv -f "$tmp_file" "$target"
        trap - EXIT
    )
}

# Trim leading/trailing whitespace from a string
_trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# Read a single key from the [client] section of a .cnf file (best-effort, used by Setup.sh to display existing defaults)
read_cnf_value() {
    local cnf_file="$1"
    local key="$2"
    [[ -f "$cnf_file" ]] || return 1

    local line trimmed section="" cur_key raw
    while IFS= read -r line || [[ -n "$line" ]]; do
        trimmed="$(_trim_ws "$line")"
        [[ -z "$trimmed" || "$trimmed" == \#* || "$trimmed" == \;* ]] && continue
        if [[ "$trimmed" =~ ^\[[[:space:]]*([^][:space:]]+)[[:space:]]*\]$ ]]; then
            section="${BASH_REMATCH[1],,}"
            continue
        fi
        [[ "$section" == "client" ]] || continue
        [[ "$trimmed" == *"="* ]] || continue
        cur_key="$(_trim_ws "${trimmed%%=*}")"
        [[ "$cur_key" == "$key" ]] || continue
        raw="$(_trim_ws "${trimmed#*=}")"
        if [[ "$raw" == \"*\" && ${#raw} -ge 2 ]]; then
            raw="${raw#\"}"
            raw="${raw%\"}"
            raw="${raw//\\\"/\"}"
            raw="${raw//\\\\/\\}"
        elif [[ "$raw" == \'*\' && ${#raw} -ge 2 ]]; then
            raw="${raw#\'}"
            raw="${raw%\'}"
            raw="${raw//\\\'/\'}"
            raw="${raw//\\\\/\\}"
        fi
        printf '%s' "$raw"
        return 0
    done < "$cnf_file"
    return 1
}

# Migrate legacy repo-local configuration files into ~/.VLX_SwissTools/MariaDB_SwissKnife/
# Supports both old root-level mariadb.conf (including inline credentials) and previous repo config/ layout.
migrate_legacy_config() {
    if [[ "$CONFIG_FILE" != "$DEFAULT_CONFIG_FILE" || -f "$CONFIG_FILE" ]]; then
        return 0
    fi

    local legacy_conf="" legacy_cnf=""
    if [[ -f "${SUITE_DIR}/config/MariaDB_SwissKnife.conf" ]]; then
        legacy_conf="${SUITE_DIR}/config/MariaDB_SwissKnife.conf"
        legacy_cnf="${SUITE_DIR}/config/.mariadb-client.cnf"
    elif [[ -f "${SUITE_DIR}/mariadb.conf" ]]; then
        legacy_conf="${SUITE_DIR}/mariadb.conf"
        legacy_cnf="${SUITE_DIR}/.mariadb-client.cnf"
    else
        return 0
    fi

    init_suite true
    check_file_security "$legacy_conf" false
    log_info "Migrating legacy configuration from $legacy_conf to $CONFIG_FILE"

    if [[ -f "$legacy_cnf" && ! -f "$DEFAULT_CLIENT_CNF" ]]; then
        mv "$legacy_cnf" "$DEFAULT_CLIENT_CNF"
        chmod 600 "$DEFAULT_CLIENT_CNF" 2>/dev/null || true
    fi

    # Always parse and strip legacy inline credentials if MYSQL_USER/MYSQL_PASSWORD are present
    local has_inline_creds="false"
    if grep -qE '^[[:space:]]*(MYSQL_USER|MYSQL_PASSWORD)=' "$legacy_conf"; then
        has_inline_creds="true"
    fi

    if [[ "$has_inline_creds" == "true" ]]; then
        # Safely parse old inline-credential mariadb.conf WITHOUT sourcing it (avoids $/` expansion!)
        if (
            set -e
            MYSQL_USER="" MYSQL_PASSWORD="" MYSQL_HOST="localhost" MYSQL_PORT="3306"
            DATABASE="" MYSQLCONNECT="" MYSQLDUMP="" MYSQLCHECK=""
            BACKUP_DIR="${VLX_DATA_DIR}/backups" AUDIT_DIR="${VLX_DATA_DIR}/audits" LOG_DIR="${VLX_DATA_DIR}/logs"
            DB_DUMP_MIN=5 DB_DUMP_EXPIRE=30 BACKUP_INCLUDE_MYSQL_DB="false"
            FRAG_RATIO=0.2 MIN_DATA_FREE=104857600 OPTIMIZE_LOCAL="false"

            while IFS= read -r line || [[ -n "$line" ]]; do
                [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
                [[ "$line" == *"="* ]] || continue
                key="$(_trim_ws "${line%%=*}")"
                val="$(_trim_ws "${line#*=}")"
                if [[ "$val" == \"*\" && ${#val} -ge 2 ]]; then
                    val="${val#\"}"
                    val="${val%\"}"
                    val="${val//\\\"/\"}"
                    val="${val//\\\\/\\}"
                elif [[ "$val" == \'*\' && ${#val} -ge 2 ]]; then
                    val="${val#\'}"
                    val="${val%\'}"
                else
                    # Strip trailing inline comments only when preceded by whitespace (preserves '#' in passwords)
                    if [[ "$val" =~ ^(.*[^[:space:]])[[:space:]]+#.*$ ]]; then
                        val="$(_trim_ws "${BASH_REMATCH[1]}")"
                    fi
                fi
                case "$key" in
                    MYSQL_USER) MYSQL_USER="$val" ;;
                    MYSQL_PASSWORD) MYSQL_PASSWORD="$val" ;;
                    MYSQL_HOST) MYSQL_HOST="$val" ;;
                    MYSQL_PORT) MYSQL_PORT="$val" ;;
                    DATABASE) DATABASE="$val" ;;
                    MYSQLCONNECT) MYSQLCONNECT="$val" ;;
                    MYSQLDUMP) MYSQLDUMP="$val" ;;
                    MYSQLCHECK) MYSQLCHECK="$val" ;;
                    BACKUP_DIR) BACKUP_DIR="$val" ;;
                    AUDIT_DIR) AUDIT_DIR="$val" ;;
                    LOG_DIR) LOG_DIR="$val" ;;
                    DB_DUMP_MIN) DB_DUMP_MIN="$val" ;;
                    DB_DUMP_EXPIRE) DB_DUMP_EXPIRE="$val" ;;
                    BACKUP_INCLUDE_MYSQL_DB) BACKUP_INCLUDE_MYSQL_DB="$val" ;;
                    FRAG_RATIO) FRAG_RATIO="$val" ;;
                    MIN_DATA_FREE) MIN_DATA_FREE="$val" ;;
                    OPTIMIZE_LOCAL) OPTIMIZE_LOCAL="$val" ;;
                esac
            done < "$legacy_conf"

            if [[ ! -f "$DEFAULT_CLIENT_CNF" ]]; then
                write_client_cnf "$DEFAULT_CLIENT_CNF" "$MYSQL_USER" "$MYSQL_PASSWORD" "${MYSQL_HOST:-localhost}" "${MYSQL_PORT:-3306}"
            fi
            [[ -z "$MYSQLCHECK" ]] && MYSQLCHECK="$(find_binary mariadb-check mysqlcheck || true)"
            umask 077
            tmp_conf="$(mktemp "${VLX_CONF_DIR}/.migrate.XXXXXX")"
            {
                printf '# MariaDB SwissKnife Configuration (migrated from legacy mariadb.conf)\n'
                printf '# Migrated on %s\n\n' "$(date)"
                printf 'CLIENT_CNF=%q\n' "$DEFAULT_CLIENT_CNF"
                printf 'DATABASE=%q\n' "$DATABASE"
                printf 'MYSQLCONNECT=%q\n' "$MYSQLCONNECT"
                printf 'MYSQLDUMP=%q\n' "$MYSQLDUMP"
                printf 'MYSQLCHECK=%q\n' "$MYSQLCHECK"
                printf 'BACKUP_DIR=%q\n' "$BACKUP_DIR"
                printf 'DB_DUMP_MIN=%q\n' "$DB_DUMP_MIN"
                printf 'DB_DUMP_EXPIRE=%q\n' "$DB_DUMP_EXPIRE"
                printf 'BACKUP_INCLUDE_MYSQL_DB=%q\n' "$BACKUP_INCLUDE_MYSQL_DB"
                printf 'FRAG_RATIO=%q\n' "$FRAG_RATIO"
                printf 'MIN_DATA_FREE=%q\n' "$MIN_DATA_FREE"
                printf 'OPTIMIZE_LOCAL=%q\n' "$OPTIMIZE_LOCAL"
                printf 'AUDIT_DIR=%q\n' "$AUDIT_DIR"
                printf 'LOG_DIR=%q\n' "$LOG_DIR"
            } > "$tmp_conf"
            chmod 600 "$tmp_conf"
            mv -f "$tmp_conf" "$CONFIG_FILE"
        ); then
            rm -f "$legacy_conf"
            log_ok "Converted legacy inline credentials into $DEFAULT_CLIENT_CNF (chmod 600)."
        else
            log_err "Failed to migrate legacy configuration '$legacy_conf'."
            return 1
        fi
        return 0
    fi

    # Rewrite CLIENT_CNF line safely without sed regex/delimiter issues
    local tmp_mig escaped_legacy_cnf
    escaped_legacy_cnf="$(printf '%q' "$legacy_cnf")"
    tmp_mig="$(umask 077 && mktemp "${VLX_CONF_DIR}/.migrate.XXXXXX")"
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" == CLIENT_CNF=* && ( "$line" == *"$legacy_cnf"* || "$line" == *"$escaped_legacy_cnf"* || ( "$line" == *".mariadb-client.cnf"* && "$line" != *"$DEFAULT_CLIENT_CNF"* ) ) ]]; then
            printf 'CLIENT_CNF=%q\n' "$DEFAULT_CLIENT_CNF"
        else
            printf '%s\n' "$line"
        fi
    done < "$legacy_conf" > "$tmp_mig"
    chmod 600 "$tmp_mig"
    mv -f "$tmp_mig" "$CONFIG_FILE"
    rm -f "$legacy_conf"
}

# Load configuration and validate client option file
load_config() {
    init_suite
    migrate_legacy_config

    if [[ ! -f "$CONFIG_FILE" ]]; then
        log_err "Configuration file '$CONFIG_FILE' not found. Run ${SUITE_DIR}/modules/Setup.sh first."
        exit 1
    fi

    check_file_security "$CONFIG_FILE" false

    # shellcheck disable=SC1090
    source "$CONFIG_FILE"

    CLIENT_CNF="${CLIENT_CNF:-$DEFAULT_CLIENT_CNF}"
    if [[ ! -f "$CLIENT_CNF" ]]; then
        log_err "Client credentials file '$CLIENT_CNF' not found. Run ${SUITE_DIR}/modules/Setup.sh first."
        exit 1
    fi

    check_file_security "$CLIENT_CNF" true

    # Apply safe defaults for optional parameters
    DATABASE="${DATABASE:-}"
    BACKUP_DIR="${BACKUP_DIR:-${VLX_DATA_DIR}/backups}"
    AUDIT_DIR="${AUDIT_DIR:-${VLX_DATA_DIR}/audits}"
    LOG_DIR="${LOG_DIR:-${VLX_DATA_DIR}/logs}"
    DB_DUMP_MIN="${DB_DUMP_MIN:-5}"
    DB_DUMP_EXPIRE="${DB_DUMP_EXPIRE:-30}"
    BACKUP_INCLUDE_MYSQL_DB="${BACKUP_INCLUDE_MYSQL_DB:-false}"
    FRAG_RATIO="${FRAG_RATIO:-0.2}"
    MIN_DATA_FREE="${MIN_DATA_FREE:-104857600}"
    OPTIMIZE_LOCAL="${OPTIMIZE_LOCAL:-false}"
}

# Verify that required binary variables are non-empty and point to executable regular files
require_binaries() {
    local var_name bin_path missing=0
    for var_name in "$@"; do
        bin_path="${!var_name:-}"
        if [[ -z "$bin_path" || ! -f "$bin_path" || ! -x "$bin_path" ]]; then
            log_err "Required binary '$var_name' is missing or not executable (${bin_path:-unset})."
            missing=1
        fi
    done

    if [[ "$missing" -ne 0 ]]; then
        log_err "Install the MariaDB/MySQL client package for your distribution and re-run modules/Setup.sh."
        exit 1
    fi
}

# Validate that a value is a non-negative base-10 integer (no leading zeros, bounded against 64-bit overflow)
is_non_negative_int() {
    [[ "$1" =~ ^(0|[1-9][0-9]{0,17})$ ]]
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

# Execute mariadb/mysql client using --defaults-file (isolates from ~/.my.cnf and never exposes password on CLI)
db_exec() {
    "$MYSQLCONNECT" --defaults-file="$CLIENT_CNF" "$@"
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
