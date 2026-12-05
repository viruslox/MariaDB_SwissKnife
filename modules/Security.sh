#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --strict      Exit with code 2 if one or more security findings are detected
  -h, --help    Show this help message
EOF
}

STRICT_MODE="false"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --strict)
            STRICT_MODE="true"
            shift
            ;;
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

echo "This script performs a read-only security audit on MariaDB/MySQL users, privileges, and server hardening settings."

load_config
init_module_log "security"
require_binaries MYSQLCONNECT

# 1. Verify basic connectivity first (distinguish connection errors from missing admin privileges)
if ! check_db_connection; then
    exit 1
fi

# 2. Verify privilege to inspect mysql.user
if ! db_exec -e "SELECT 1 FROM mysql.user LIMIT 1" >/dev/null 2>&1; then
    log_err "The DB user does not have permission to read 'mysql.user' (admin privileges required)."
    echo "RECOMMENDATION: Run the official hardening tool as root:"
    echo "  mariadb-secure-installation  (or mysql_secure_installation)"
    exit 1
fi

# 3. Detect server version, schema tables, and available columns in mysql.user
SERVER_VERSION="$(db_exec -N -B -e "SELECT VERSION()" 2>/dev/null || echo "unknown")"

if ! RAW_COLS="$(db_exec -N -B -e "
    SELECT LOWER(COLUMN_NAME)
    FROM information_schema.COLUMNS
    WHERE TABLE_SCHEMA = 'mysql'
      AND TABLE_NAME = 'user';")"; then
    log_err "Failed to inspect columns of mysql.user."
    exit 1
fi

declare -A USER_COLS=()
while IFS= read -r col; do
    [[ -n "$col" ]] && USER_COLS["$col"]=1
done <<< "$RAW_COLS"

HAS_GLOBAL_PRIV="false"
if db_exec -N -B -e "SELECT 1 FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'mysql' AND TABLE_NAME = 'global_priv';" 2>/dev/null | grep -q '^1$'; then
    if db_exec -e "SELECT 1 FROM mysql.global_priv LIMIT 1" >/dev/null 2>&1; then
        HAS_GLOBAL_PRIV="true"
    fi
fi

HAS_GLOBAL_GRANTS="false"
if db_exec -N -B -e "SELECT 1 FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'mysql' AND TABLE_NAME = 'global_grants';" 2>/dev/null | grep -q '^1$'; then
    if db_exec -e "SELECT 1 FROM mysql.global_grants LIMIT 1" >/dev/null 2>&1; then
        HAS_GLOBAL_GRANTS="true"
    fi
fi

EXTERNAL_PLUGINS="'unix_socket', 'socket', 'auth_socket', 'pam', 'gssapi', 'mysql_no_login'"

# Build version-accurate empty-password query
if [[ "$HAS_GLOBAL_PRIV" == "true" ]]; then
    # MariaDB 10.4+: inspect mysql.global_priv JSON directly so dual-auth (auth_or) empty passwords are caught too
    EMPTY_PWD_QUERY="
        SELECT User,
               Host,
               COALESCE(JSON_VALUE(Priv, '$.plugin'), '') AS Plugin,
               COALESCE(JSON_VALUE(Priv, '$.auth_or[0].plugin'), '') AS Alt_Plugin
        FROM mysql.global_priv
        WHERE COALESCE(JSON_VALUE(Priv, '$.is_role'), '0') <> '1'
          AND COALESCE(JSON_VALUE(Priv, '$.account_locked'), '0') <> '1'
          AND (
              (
                  COALESCE(JSON_VALUE(Priv, '$.plugin'), '') NOT IN (${EXTERNAL_PLUGINS})
                  AND COALESCE(JSON_VALUE(Priv, '$.authentication_string'), '') = ''
              )
              OR (
                  JSON_VALUE(Priv, '$.auth_or[0].plugin') IS NOT NULL
                  AND COALESCE(JSON_VALUE(Priv, '$.auth_or[0].plugin'), '') NOT IN (${EXTERNAL_PLUGINS})
                  AND COALESCE(JSON_VALUE(Priv, '$.auth_or[0].authentication_string'), '') = ''
              )
          );"
else
    PWD_CONDITIONS=()
    if [[ -n "${USER_COLS[password]:-}" && -n "${USER_COLS[authentication_string]:-}" ]]; then
        PWD_CONDITIONS+=("COALESCE(Password, '') = '' AND COALESCE(authentication_string, '') = ''")
    elif [[ -n "${USER_COLS[authentication_string]:-}" ]]; then
        PWD_CONDITIONS+=("COALESCE(authentication_string, '') = ''")
    elif [[ -n "${USER_COLS[password]:-}" ]]; then
        PWD_CONDITIONS+=("COALESCE(Password, '') = ''")
    else
        log_err "Could not identify password column in mysql.user."
        exit 1
    fi

    SELECT_PWD_COLS="User, Host"
    if [[ -n "${USER_COLS[plugin]:-}" ]]; then
        SELECT_PWD_COLS+=", Plugin"
        PWD_CONDITIONS+=("COALESCE(plugin, '') NOT IN (${EXTERNAL_PLUGINS})")
    fi
    if [[ -n "${USER_COLS[account_locked]:-}" ]]; then
        PWD_CONDITIONS+=("COALESCE(account_locked, 'N') <> 'Y'")
    fi
    if [[ -n "${USER_COLS[is_role]:-}" ]]; then
        PWD_CONDITIONS+=("COALESCE(is_role, 'N') <> 'Y'")
    fi

    EMPTY_PWD_WHERE="${PWD_CONDITIONS[0]}"
    for (( i=1; i<${#PWD_CONDITIONS[@]}; i++ )); do
        EMPTY_PWD_WHERE+=" AND ${PWD_CONDITIONS[$i]}"
    done
    EMPTY_PWD_QUERY="SELECT ${SELECT_PWD_COLS} FROM mysql.user WHERE ${EMPTY_PWD_WHERE};"
fi

ROLE_FILTER=""
if [[ -n "${USER_COLS[is_role]:-}" ]]; then
    ROLE_FILTER="AND COALESCE(is_role, 'N') <> 'Y'"
fi

( umask 077; mkdir -p "$AUDIT_DIR" )
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
REPORT_FILE="${AUDIT_DIR}/Security_Report_${TIMESTAMP}.txt"

log_info "Creating security report: $REPORT_FILE"

AUDIT_ERRORS=0
AUDIT_FINDINGS=0
ERR_LOG="$(mktemp)"
cleanup() {
    rm -f "$ERR_LOG"
}
trap cleanup EXIT

# Helper: execute a tabular check query, distinguish query errors from PASS, and format output
run_check() {
    local title="$1"
    local query="$2"
    local pass_msg="$3"
    local fail_msg="$4"
    local recommendation="${5:-}"

    local rc=0
    local out=""
    : > "$ERR_LOG"

    out="$(db_exec -t -e "$query" 2>"$ERR_LOG")" || rc=$?

    printf '[INFO]: %s\n' "$title"
    if [[ "$rc" -ne 0 ]]; then
        printf 'STATUS: ERROR - Query execution failed (exit code: %d)\n' "$rc"
        if [[ -s "$ERR_LOG" ]]; then
            sed 's/^/  /' "$ERR_LOG"
        fi
        AUDIT_ERRORS=$((AUDIT_ERRORS + 1))
    elif [[ -z "$out" ]]; then
        printf 'STATUS: PASS (%s)\n' "$pass_msg"
    else
        printf 'STATUS: FAILED - %s\n' "$fail_msg"
        printf '%s\n' "$out"
        if [[ -n "$recommendation" ]]; then
            printf 'Recommendation: %s\n' "$recommendation"
        fi
        AUDIT_FINDINGS=$((AUDIT_FINDINGS + 1))
    fi
    printf '\n'
}

# Helper: read a single server system variable (returns value or empty on missing)
get_server_var() {
    local var_name="$1"
    local row
    row="$(db_exec -N -B -e "SHOW VARIABLES LIKE '${var_name}';" 2>/dev/null || true)"
    if [[ -n "$row" ]]; then
        printf '%s' "${row#*$'\t'}"
    fi
}

(
    umask 077
    : > "$REPORT_FILE"
    chmod 600 "$REPORT_FILE"
)

{
    printf 'MariaDB SwissKnife - Security Audit Report\n'
    printf 'Date: %s\n' "$(date)"
    printf 'Server Version: %s\n\n' "$SERVER_VERSION"

    run_check \
        "Checking for active users with empty passwords" \
        "$EMPTY_PWD_QUERY" \
        "No active users with empty passwords found" \
        "Found active users with empty passwords:" \
        "Set strong passwords using ALTER USER or lock/drop unused accounts."

    run_check \
        "Checking for anonymous users" \
        "SELECT User, Host FROM mysql.user WHERE User = '' ${ROLE_FILTER};" \
        "No anonymous users found" \
        "Found anonymous users:" \
        "Remove anonymous users with DROP USER ''@'<host>'; or run mariadb-secure-installation."

    run_check \
        "Checking for remote root accounts (Host not local)" \
        "SELECT User, Host FROM mysql.user WHERE User = 'root' AND Host NOT IN ('localhost', '127.0.0.1', '::1') ${ROLE_FILTER};" \
        "Root is restricted to local hosts only" \
        "Root can connect from non-local hosts:" \
        "Verify 'root'@'localhost' exists, then DROP USER 'root'@'<remote_host>'; or restrict to a dedicated admin user/IP."

    if [[ -n "${USER_COLS[super_priv]:-}" && -n "${USER_COLS[grant_priv]:-}" ]]; then
        run_check \
            "Checking for wildcard-host ('%') accounts with SUPER or GRANT privileges" \
            "SELECT User, Host, Super_priv, Grant_priv FROM mysql.user WHERE Host = '%' AND (Super_priv = 'Y' OR Grant_priv = 'Y') ${ROLE_FILTER};" \
            "No wildcard-host accounts with SUPER/GRANT privileges found" \
            "Found wildcard-host accounts with elevated privileges:" \
            "Restrict privileged accounts to specific IPs or private subnets instead of '%'."
    fi

    if [[ "$HAS_GLOBAL_GRANTS" == "true" ]]; then
        run_check \
            "Checking for wildcard-host ('%') accounts with MySQL 8+ dynamic admin privileges" \
            "SELECT USER, HOST, PRIV FROM mysql.global_grants WHERE HOST = '%' AND PRIV IN ('SYSTEM_USER', 'CONNECTION_ADMIN', 'ROLE_ADMIN', 'BINLOG_ADMIN', 'SERVICE_CONNECTION_ADMIN', 'SESSION_VARIABLES_ADMIN');" \
            "No wildcard-host accounts with dynamic admin privileges found" \
            "Found wildcard-host accounts with dynamic admin privileges:" \
            "Restrict accounts with dynamic admin grants to specific hosts or subnets."
    fi

    # Server-level hardening checks
    printf '[INFO]: Checking server TLS/SSL configuration\n'
    HAVE_SSL="$(get_server_var have_ssl)"
    REQ_TLS="$(get_server_var require_secure_transport)"
    if [[ "${HAVE_SSL^^}" == "YES" ]]; then
        if [[ "${REQ_TLS^^}" == "ON" || "$REQ_TLS" == "1" ]]; then
            printf 'STATUS: PASS (TLS/SSL enabled and require_secure_transport=ON)\n\n'
        else
            printf 'STATUS: FAILED - TLS/SSL is enabled (have_ssl=%s) but require_secure_transport is %s\n' "$HAVE_SSL" "${REQ_TLS:-OFF}"
            printf 'Recommendation: Enable require_secure_transport = ON for remote connections.\n\n'
            AUDIT_FINDINGS=$((AUDIT_FINDINGS + 1))
        fi
    else
        printf 'STATUS: FAILED - TLS/SSL is not enabled (have_ssl=%s)\n' "${HAVE_SSL:-unknown}"
        printf 'Recommendation: Configure TLS certificates and enable SSL/TLS on the server.\n\n'
        AUDIT_FINDINGS=$((AUDIT_FINDINGS + 1))
    fi

    printf '[INFO]: Checking local_infile setting\n'
    LOCAL_INFILE="$(get_server_var local_infile)"
    if [[ "${LOCAL_INFILE^^}" == "ON" || "$LOCAL_INFILE" == "1" ]]; then
        printf 'STATUS: FAILED - local_infile is enabled (%s)\n' "$LOCAL_INFILE"
        printf 'Recommendation: Set local_infile = OFF in server configuration unless strictly required.\n\n'
        AUDIT_FINDINGS=$((AUDIT_FINDINGS + 1))
    else
        printf 'STATUS: PASS (local_infile=%s)\n\n' "${LOCAL_INFILE:-OFF}"
    fi

    printf '[INFO]: Checking bind_address exposure\n'
    BIND_ADDR="$(get_server_var bind_address)"
    if [[ "$BIND_ADDR" == "0.0.0.0" || "$BIND_ADDR" == "*" || "$BIND_ADDR" == "::" ]]; then
        printf 'STATUS: FAILED - Server listens on all interfaces (bind_address=%s)\n' "$BIND_ADDR"
        printf 'Recommendation: Bind to 127.0.0.1 or a dedicated private interface and enforce firewall rules.\n\n'
        AUDIT_FINDINGS=$((AUDIT_FINDINGS + 1))
    else
        printf 'STATUS: PASS (bind_address=%s)\n\n' "${BIND_ADDR:-unspecified}"
    fi

    printf 'Summary: %d finding(s), %d query error(s).\n' "$AUDIT_FINDINGS" "$AUDIT_ERRORS"
} > "$REPORT_FILE"

if [[ "$AUDIT_ERRORS" -ne 0 ]]; then
    log_err "Audit completed with ${AUDIT_ERRORS} query error(s). Check $REPORT_FILE"
    exit 1
fi

if [[ "$AUDIT_FINDINGS" -ne 0 ]]; then
    log_warn "Audit complete with ${AUDIT_FINDINGS} security finding(s). Check $REPORT_FILE"
    if [[ "$STRICT_MODE" == "true" ]]; then
        exit 2
    fi
else
    log_success "Audit complete with no findings. Report saved to $REPORT_FILE"
fi

exit 0
