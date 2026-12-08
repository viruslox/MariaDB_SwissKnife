#!/usr/bin/env bash
set -euo pipefail

_resolve_script_dir() {
    local src="$1" resolved=""
    if command -v readlink >/dev/null 2>&1; then
        resolved="$(readlink -f "$src" 2>/dev/null || true)"
    fi
    if [[ -n "$resolved" ]]; then
        dirname -- "$resolved"
    else
        (cd -P -- "$(dirname -- "$src")" && pwd)
    fi
}

SCRIPT_DIR="$(_resolve_script_dir "${BASH_SOURCE[0]}")"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Performs a read-only security audit on MariaDB/MySQL users, privileges, and server hardening settings.

Options:
  --strict      Exit with code 2 if one or more security findings are detected (also via STRICT_MODE=true)
  -h, --help    Show this help message

Environment:
  MARIADB_SWISSKNIFE_CONF   Path to configuration file (default: ~/.VLX_SwissTools/MariaDB_SwissKnife/MariaDB_SwissKnife.conf)
  VLX_CONF_HOME             Base directory for hidden suite configuration (default: ~/.VLX_SwissTools)
  VLX_DATA_HOME             Base directory for operational data (default: ~/VLX_SwissTools)
EOF
}

STRICT_MODE="${STRICT_MODE:-false}"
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

load_config
init_module_log "security"
require_binaries MYSQLCONNECT

print_header "MariaDB SwissKnife - Security Audit"

# 1. Verify basic connectivity first (distinguish connection errors from missing admin privileges)
if ! check_db_connection; then
    exit 1
fi

# 2. Verify privilege to inspect mysql.user
if ! db_exec -e "SELECT 1 FROM mysql.user LIMIT 1" >/dev/null 2>&1; then
    log_err "The DB user does not have permission to read 'mysql.user' (admin privileges required)."
    log_info "RECOMMENDATION: Run the official hardening tool as root: mariadb-secure-installation (or mysql_secure_installation)"
    exit 1
fi

# 3. Detect server version, schema tables, and available columns in mysql.user
SERVER_VERSION="$(db_exec -N -B -r -e "SELECT VERSION()" 2>/dev/null || echo "unknown")"

if ! RAW_COLS="$(db_exec -N -B -r -e "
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
if db_exec -N -B -r -e "SELECT 1 FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'mysql' AND TABLE_NAME = 'global_priv';" 2>/dev/null | grep -q '^1$'; then
    if db_exec -e "SELECT 1 FROM mysql.global_priv LIMIT 1" >/dev/null 2>&1; then
        HAS_GLOBAL_PRIV="true"
    fi
fi

HAS_GLOBAL_GRANTS="false"
if db_exec -N -B -r -e "SELECT 1 FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'mysql' AND TABLE_NAME = 'global_grants';" 2>/dev/null | grep -q '^1$'; then
    if db_exec -e "SELECT 1 FROM mysql.global_grants LIMIT 1" >/dev/null 2>&1; then
        HAS_GLOBAL_GRANTS="true"
    fi
fi

EXTERNAL_PLUGINS="'unix_socket', 'socket', 'auth_socket', 'pam', 'gssapi', 'mysql_no_login', 'authentication_ldap_sasl', 'authentication_ldap_simple', 'authentication_kerberos', 'authentication_oci', 'authentication_iam', 'aws_authentication'"

# Build version-accurate empty-password query
if [[ "$HAS_GLOBAL_PRIV" == "true" ]]; then
    # MariaDB 10.4+: JSON booleans extract as 'true' (not '1'), and auth_or[0] is often '{}'
    # with alternative auth methods placed at auth_or[1], auth_or[2], etc.
    EMPTY_PWD_QUERY="
        SELECT User,
               Host,
               COALESCE(JSON_VALUE(Priv, '$.plugin'), '') AS Plugin,
               COALESCE(
                   NULLIF(JSON_VALUE(Priv, '$.auth_or[1].plugin'), ''),
                   NULLIF(JSON_VALUE(Priv, '$.auth_or[0].plugin'), ''),
                   NULLIF(JSON_VALUE(Priv, '$.auth_or[2].plugin'), ''),
                   ''
               ) AS Alt_Plugin
        FROM mysql.global_priv
        WHERE LOWER(COALESCE(JSON_VALUE(Priv, '$.is_role'), '0')) NOT IN ('1', 'true')
          AND LOWER(COALESCE(JSON_VALUE(Priv, '$.account_locked'), '0')) NOT IN ('1', 'true')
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
              OR (
                  JSON_VALUE(Priv, '$.auth_or[1].plugin') IS NOT NULL
                  AND COALESCE(JSON_VALUE(Priv, '$.auth_or[1].plugin'), '') NOT IN (${EXTERNAL_PLUGINS})
                  AND COALESCE(JSON_VALUE(Priv, '$.auth_or[1].authentication_string'), '') = ''
              )
              OR (
                  JSON_VALUE(Priv, '$.auth_or[2].plugin') IS NOT NULL
                  AND COALESCE(JSON_VALUE(Priv, '$.auth_or[2].plugin'), '') NOT IN (${EXTERNAL_PLUGINS})
                  AND COALESCE(JSON_VALUE(Priv, '$.auth_or[2].authentication_string'), '') = ''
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

ACTIVE_USER_FILTER="$ROLE_FILTER"
if [[ -n "${USER_COLS[account_locked]:-}" ]]; then
    ACTIVE_USER_FILTER+=" AND COALESCE(account_locked, 'N') <> 'Y'"
fi

ensure_private_dir "$AUDIT_DIR"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
REPORT_FILE="${AUDIT_DIR}/Security_Report_${TIMESTAMP}.txt"
if [[ -e "$REPORT_FILE" ]]; then
    REPORT_FILE="${AUDIT_DIR}/Security_Report_${TIMESTAMP}_$$.txt"
fi

log_info "Creating security report: $REPORT_FILE"

AUDIT_ERRORS=0
AUDIT_FINDINGS=0
ERR_LOG="$(mktemp)"
cleanup() {
    rm -f "$ERR_LOG"
}
install_cleanup_trap cleanup

# Helper: execute a tabular check query, distinguish query errors from PASS, and format output
run_check() {
    local title="$1"
    local query="$2"
    local pass_msg="$3"
    local fail_msg="$4"
    local recommendation="${5:-}"

    local rc=0
    local out=""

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

# Helper: read a single server system variable into a named variable, returning non-zero on DB error
fetch_server_var() {
    local var_name="$1"
    local __out_var="$2"
    local row="" rc=0

    row="$(db_exec -N -B -r -e "SHOW VARIABLES WHERE Variable_name = '${var_name}';" 2>"$ERR_LOG")" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf -v "$__out_var" '%s' ""
        return "$rc"
    fi

    if [[ -n "$row" ]]; then
        printf -v "$__out_var" '%s' "${row#*$'\t'}"
    else
        printf -v "$__out_var" '%s' ""
    fi
    return 0
}

report_var_error() {
    local var_name="$1"
    local rc="$2"
    printf 'STATUS: ERROR - Failed to query server variable %s (exit code: %d)\n' "$var_name" "$rc"
    if [[ -s "$ERR_LOG" ]]; then
        sed 's/^/  /' "$ERR_LOG"
    fi
    printf '\n'
    AUDIT_ERRORS=$((AUDIT_ERRORS + 1))
}

# Check if comma-separated bind_address exposes any wildcard interface (0.0.0.0, *, ::, [::], ::0)
is_wildcard_bind_address() {
    local raw="$1"
    local addr trimmed
    local -a addrs=()
    IFS=',' read -r -a addrs <<< "$raw"
    for addr in "${addrs[@]}"; do
        trimmed="$(_trim_ws "$addr")"
        case "$trimmed" in
            "0.0.0.0"|"*"|"::"|"[::]"|"::0"|"0:0:0:0:0:0:0:0")
                return 0
                ;;
        esac
    done
    return 1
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
            "Checking for active wildcard-host ('%') accounts with SUPER or GRANT privileges" \
            "SELECT User, Host, Super_priv, Grant_priv FROM mysql.user WHERE Host = '%' AND (Super_priv = 'Y' OR Grant_priv = 'Y') ${ACTIVE_USER_FILTER};" \
            "No active wildcard-host accounts with SUPER/GRANT privileges found" \
            "Found active wildcard-host accounts with elevated privileges:" \
            "Restrict privileged accounts to specific IPs or private subnets instead of '%'."
    fi

    if [[ "$HAS_GLOBAL_GRANTS" == "true" ]]; then
        DYN_PRIV_LIST="'SYSTEM_USER', 'CONNECTION_ADMIN', 'ROLE_ADMIN', 'BINLOG_ADMIN', 'SERVICE_CONNECTION_ADMIN', 'SESSION_VARIABLES_ADMIN', 'SYSTEM_VARIABLES_ADMIN', 'SET_USER_ID', 'PERSIST_RO_VARIABLES_ADMIN', 'BACKUP_ADMIN', 'CLONE_ADMIN', 'REPLICATION_SLAVE_ADMIN'"
        if [[ -n "${USER_COLS[account_locked]:-}" ]]; then
            DYN_GRANTS_QUERY="SELECT g.USER, g.HOST, g.PRIV FROM mysql.global_grants g LEFT JOIN mysql.user u ON g.USER = u.User AND g.HOST = u.Host WHERE g.HOST = '%' AND COALESCE(u.account_locked, 'N') <> 'Y' AND g.PRIV IN (${DYN_PRIV_LIST});"
        else
            DYN_GRANTS_QUERY="SELECT USER, HOST, PRIV FROM mysql.global_grants WHERE HOST = '%' AND PRIV IN (${DYN_PRIV_LIST});"
        fi
        run_check \
            "Checking for active wildcard-host ('%') accounts with MySQL 8+ dynamic admin privileges" \
            "$DYN_GRANTS_QUERY" \
            "No active wildcard-host accounts with dynamic admin privileges found" \
            "Found active wildcard-host accounts with dynamic admin privileges:" \
            "Restrict accounts with dynamic admin grants to specific hosts or subnets."
    fi

    # Determine whether TCP networking is completely disabled (skip_networking=ON)
    SKIP_NET=""
    SN_RC=0
    TCP_DISABLED="false"
    fetch_server_var "skip_networking" SKIP_NET || SN_RC=$?
    if (( SN_RC == 0 )) && [[ "${SKIP_NET^^}" == "ON" || "$SKIP_NET" == "1" ]]; then
        TCP_DISABLED="true"
    fi

    # Server-level hardening checks (capture real non-zero exit codes; errors produce STATUS: ERROR, never false PASS)
    printf '[INFO]: Checking server TLS/SSL configuration\n'
    if [[ "$TCP_DISABLED" == "true" ]]; then
        printf 'STATUS: PASS (skip_networking=%s; TCP networking disabled — local socket only)\n\n' "$SKIP_NET"
    else
        HAVE_SSL=""
        REQ_TLS=""
        SSL_RC=0
        fetch_server_var "have_ssl" HAVE_SSL || SSL_RC=$?
        if (( SSL_RC != 0 )); then
            report_var_error "have_ssl" "$SSL_RC"
        else
            TLS_RC=0
            fetch_server_var "require_secure_transport" REQ_TLS || TLS_RC=$?
            if (( TLS_RC != 0 )); then
                report_var_error "require_secure_transport" "$TLS_RC"
            elif [[ "${HAVE_SSL^^}" == "YES" ]]; then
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
        fi
    fi

    printf '[INFO]: Checking local_infile setting\n'
    LOCAL_INFILE=""
    LI_RC=0
    fetch_server_var "local_infile" LOCAL_INFILE || LI_RC=$?
    if (( LI_RC != 0 )); then
        report_var_error "local_infile" "$LI_RC"
    elif [[ "${LOCAL_INFILE^^}" == "ON" || "$LOCAL_INFILE" == "1" ]]; then
        printf 'STATUS: FAILED - local_infile is enabled (%s)\n' "$LOCAL_INFILE"
        printf 'Recommendation: Set local_infile = OFF in server configuration unless strictly required.\n\n'
        AUDIT_FINDINGS=$((AUDIT_FINDINGS + 1))
    else
        printf 'STATUS: PASS (local_infile=%s)\n\n' "${LOCAL_INFILE:-OFF}"
    fi

    printf '[INFO]: Checking bind_address exposure\n'
    if [[ "$TCP_DISABLED" == "true" ]]; then
        printf 'STATUS: PASS (skip_networking=%s; TCP networking disabled)\n\n' "$SKIP_NET"
    else
        BIND_ADDR=""
        BA_RC=0
        fetch_server_var "bind_address" BIND_ADDR || BA_RC=$?
        if (( BA_RC != 0 )); then
            report_var_error "bind_address" "$BA_RC"
        elif [[ -z "$BIND_ADDR" ]]; then
            if (( SN_RC != 0 )); then
                report_var_error "skip_networking" "$SN_RC"
            else
                printf 'STATUS: FAILED - bind_address is empty/unspecified (server listens on all interfaces)\n'
                printf 'Recommendation: Set bind_address = 127.0.0.1 (or a dedicated private interface) and enforce firewall rules.\n\n'
                AUDIT_FINDINGS=$((AUDIT_FINDINGS + 1))
            fi
        elif is_wildcard_bind_address "$BIND_ADDR"; then
            printf 'STATUS: FAILED - Server listens on all interfaces (bind_address=%s)\n' "$BIND_ADDR"
            printf 'Recommendation: Bind to 127.0.0.1 or a dedicated private interface and enforce firewall rules.\n\n'
            AUDIT_FINDINGS=$((AUDIT_FINDINGS + 1))
        else
            printf 'STATUS: PASS (bind_address=%s)\n\n' "$BIND_ADDR"
        fi
    fi

    printf 'Summary: %d finding(s), %d query error(s).\n' "$AUDIT_FINDINGS" "$AUDIT_ERRORS"
} > "$REPORT_FILE"

if [[ "$AUDIT_ERRORS" -ne 0 ]]; then
    log_err "Audit completed with ${AUDIT_ERRORS} query error(s). Check $REPORT_FILE"
    exit 1
fi

if [[ "$AUDIT_FINDINGS" -ne 0 ]]; then
    log_warn "Audit complete with ${AUDIT_FINDINGS} security finding(s). Check $REPORT_FILE"
    if is_true "$STRICT_MODE"; then
        exit 2
    fi
else
    log_success "Audit complete with no findings. Report saved to $REPORT_FILE"
fi

exit 0
