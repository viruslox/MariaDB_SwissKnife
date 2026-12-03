#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

echo "This script performs a read-only security audit on MariaDB/MySQL users and privileges."

load_config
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

# 3. Detect server version and available columns in mysql.user for MariaDB/MySQL compatibility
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

# Build version-accurate empty-password condition
PWD_CONDITIONS=()
if [[ -n "${USER_COLS[password]:-}" && -n "${USER_COLS[authentication_string]:-}" ]]; then
    # Both columns exist (MariaDB 10.2+ / MySQL 5.6): password is empty only if BOTH are empty
    PWD_CONDITIONS+=("COALESCE(Password, '') = '' AND COALESCE(authentication_string, '') = ''")
elif [[ -n "${USER_COLS[authentication_string]:-}" ]]; then
    # MySQL 5.7+ / 8.0+
    PWD_CONDITIONS+=("COALESCE(authentication_string, '') = ''")
elif [[ -n "${USER_COLS[password]:-}" ]]; then
    # Legacy MySQL / MariaDB
    PWD_CONDITIONS+=("COALESCE(Password, '') = ''")
else
    log_err "Could not identify password column in mysql.user."
    exit 1
fi

SELECT_PWD_COLS="User, Host"
if [[ -n "${USER_COLS[plugin]:-}" ]]; then
    SELECT_PWD_COLS+=", Plugin"
    PWD_CONDITIONS+=("COALESCE(plugin, '') NOT IN ('unix_socket', 'socket', 'auth_socket', 'pam', 'gssapi', 'mysql_no_login')")
fi
if [[ -n "${USER_COLS[account_locked]:-}" ]]; then
    PWD_CONDITIONS+=("COALESCE(account_locked, 'N') <> 'Y'")
fi
if [[ -n "${USER_COLS[is_role]:-}" ]]; then
    PWD_CONDITIONS+=("COALESCE(is_role, 'N') <> 'Y'")
fi

EMPTY_PWD_WHERE="$(IFS=' '; printf '%s' "${PWD_CONDITIONS[0]}")"
for (( i=1; i<${#PWD_CONDITIONS[@]}; i++ )); do
    EMPTY_PWD_WHERE+=" AND ${PWD_CONDITIONS[$i]}"
done

ROLE_FILTER=""
if [[ -n "${USER_COLS[is_role]:-}" ]]; then
    ROLE_FILTER="AND COALESCE(is_role, 'N') <> 'Y'"
fi

mkdir -p "$AUDIT_DIR"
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

# Helper: execute a check query, distinguish query errors from PASS, and format output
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
        "SELECT ${SELECT_PWD_COLS} FROM mysql.user WHERE ${EMPTY_PWD_WHERE};" \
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

    printf 'Summary: %d finding(s), %d query error(s).\n' "$AUDIT_FINDINGS" "$AUDIT_ERRORS"
} > "$REPORT_FILE"

if [[ "$AUDIT_ERRORS" -ne 0 ]]; then
    log_err "Audit completed with ${AUDIT_ERRORS} query error(s). Check $REPORT_FILE"
    exit 1
fi

if [[ "$AUDIT_FINDINGS" -ne 0 ]]; then
    log_warn "Audit complete with ${AUDIT_FINDINGS} security finding(s). Check $REPORT_FILE"
else
    log_success "Audit complete with no findings. Report saved to $REPORT_FILE"
fi

exit 0
