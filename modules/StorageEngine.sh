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

Performs a bulk storage engine migration for the target database with a verified pre-migration backup.

Options:
  --db <name>        Override target database (also via TARGET_DB env var)
  --engine <name>    Target storage engine (also via TARGET_ENGINE env var; default: InnoDB)
  --dry-run          List tables that would be migrated without taking a backup or running ALTER TABLE (also via DRY_RUN=true)
  --yes              Skip interactive confirmation for non-transactional engines (also via AUTO_YES=true)
  -h, --help         Show this help message

Environment:
  MARIADB_SWISSKNIFE_CONF   Path to configuration file (default: ~/.VLX_SwissTools/MariaDB_SwissKnife/MariaDB_SwissKnife.conf)
  VLX_CONF_HOME             Base directory for hidden suite configuration (default: ~/.VLX_SwissTools)
  VLX_DATA_HOME             Base directory for operational data (default: ~/VLX_SwissTools)
EOF
}

CLI_DB=""
CLI_ENGINE=""
DRY_RUN="${DRY_RUN:-false}"
AUTO_YES="${AUTO_YES:-false}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --db)
            if [[ $# -lt 2 || -z "$2" ]]; then
                log_err "Option '--db' requires a database name."
                exit 1
            fi
            CLI_DB="$2"
            shift 2
            ;;
        --engine)
            if [[ $# -lt 2 || -z "$2" ]]; then
                log_err "Option '--engine' requires an engine name."
                exit 1
            fi
            CLI_ENGINE="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN="true"
            shift
            ;;
        --yes)
            AUTO_YES="true"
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
init_module_log "storage_engine"
require_binaries MYSQLCONNECT MYSQLDUMP

print_header "MariaDB SwissKnife - Storage Engine Migration"

TARGET_DB_FINAL="${CLI_DB:-${TARGET_DB:-$DATABASE}}"
if [[ -z "$TARGET_DB_FINAL" ]]; then
    log_err "No target database specified. Configure DATABASE in '$CONFIG_FILE' or pass --db <name>."
    exit 1
fi

if [[ "$TARGET_DB_FINAL" == *"/"* || "$TARGET_DB_FINAL" == *".."* || "$TARGET_DB_FINAL" == "." || "$TARGET_DB_FINAL" == -* ]]; then
    log_err "Target database name '$TARGET_DB_FINAL' contains unsafe path or CLI characters."
    exit 1
fi

if ! is_true "$DRY_RUN"; then
    acquire_lock "storage_engine"
fi

if ! check_db_connection "$TARGET_DB_FINAL"; then
    exit 1
fi
log_ok "Connected to database '$TARGET_DB_FINAL'."

# Fetch supported storage engines (exclude destructive/pseudo engines like BLACKHOLE and PERFORMANCE_SCHEMA)
if ! RAW_ENGINES="$(db_exec -N -B -r -e "
    SELECT ENGINE, SUPPORT, COALESCE(TRANSACTIONS, 'NO')
    FROM information_schema.ENGINES
    WHERE SUPPORT IN ('YES', 'DEFAULT')
      AND UPPER(ENGINE) NOT IN ('BLACKHOLE', 'PERFORMANCE_SCHEMA', 'FEDERATED', 'MRG_MYISAM', 'SEQUENCE')
    ORDER BY ENGINE;")"; then
    log_err "Failed to query supported storage engines."
    exit 1
fi

declare -A SUPPORTED_ENGINES=()
declare -A ENGINE_TRANSACTIONS=()
AVAILABLE_LIST=()

while IFS=$'\t' read -r eng support tx; do
    [[ -z "$eng" ]] && continue
    [[ "$eng" =~ ^[A-Za-z0-9_]+$ ]] || continue
    SUPPORTED_ENGINES["${eng,,}"]="$eng"
    ENGINE_TRANSACTIONS["${eng,,}"]="${tx^^}"
    AVAILABLE_LIST+=("$eng")
done <<< "$RAW_ENGINES"

if [[ ${#AVAILABLE_LIST[@]} -eq 0 ]]; then
    log_err "No supported storage engines returned by server."
    exit 1
fi

log_info "Available storage engines: ${AVAILABLE_LIST[*]}"

REQUESTED_ENGINE="${CLI_ENGINE:-${TARGET_ENGINE:-}}"
if [[ -z "$REQUESTED_ENGINE" ]]; then
    read_prompt "Specify target storage engine (default: InnoDB): " REQUESTED_ENGINE false \
        "Non-interactive mode: specify target storage engine via --engine <name> or TARGET_ENGINE."
    REQUESTED_ENGINE="${REQUESTED_ENGINE:-InnoDB}"
fi

# Validate engine identifier BEFORE indexing associative array (prevents subscript crash/injection)
if [[ ! "$REQUESTED_ENGINE" =~ ^[A-Za-z0-9_]+$ ]]; then
    log_err "Storage engine '$REQUESTED_ENGINE' is not a valid engine name."
    log_info "Supported engines: ${AVAILABLE_LIST[*]}"
    exit 1
fi

REQ_LOWER="${REQUESTED_ENGINE,,}"
if [[ -z "${SUPPORTED_ENGINES["$REQ_LOWER"]:-}" ]]; then
    log_err "Storage engine '$REQUESTED_ENGINE' is not supported by this server."
    log_info "Supported engines: ${AVAILABLE_LIST[*]}"
    exit 1
fi

TARGET_ENGINE_FINAL="${SUPPORTED_ENGINES["$REQ_LOWER"]}"
DB_SQL="$(escape_sql_literal "$TARGET_DB_FINAL")"

# Inspect tables FIRST so we never prompt for confirmation when there is nothing to migrate
if ! RAW_TABLES="$(db_exec -N -B -r -e "
    SELECT TABLE_NAME, COALESCE(ENGINE, '')
    FROM information_schema.TABLES
    WHERE TABLE_SCHEMA = '${DB_SQL}'
      AND TABLE_TYPE = 'BASE TABLE'
    ORDER BY TABLE_NAME;")"; then
    log_err "Failed to list tables in '$TARGET_DB_FINAL'."
    exit 1
fi

TABLES_TO_ALTER=()
SKIPPED_COUNT=0
TOTAL_TABLES=0
HAS_NON_TX_SOURCE="false"

while IFS=$'\t' read -r TBL CUR_ENG; do
    [[ -z "$TBL" ]] && continue
    TOTAL_TABLES=$((TOTAL_TABLES + 1))
    CUR_LOWER="${CUR_ENG,,}"
    if [[ -n "$CUR_LOWER" && "$CUR_LOWER" =~ ^[A-Za-z0-9_]+$ && "${ENGINE_TRANSACTIONS["$CUR_LOWER"]:-NO}" != "YES" ]]; then
        HAS_NON_TX_SOURCE="true"
    fi
    if [[ "$CUR_LOWER" == "${TARGET_ENGINE_FINAL,,}" ]]; then
        SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
    else
        TABLES_TO_ALTER+=("$TBL")
    fi
done <<< "$RAW_TABLES"

if (( TOTAL_TABLES == 0 )); then
    log_ok "No base tables found in '$TARGET_DB_FINAL'. Nothing to migrate."
    exit 0
fi

if [[ ${#TABLES_TO_ALTER[@]} -eq 0 ]]; then
    log_ok "All ${SKIPPED_COUNT} table(s) in '$TARGET_DB_FINAL' already use '$TARGET_ENGINE_FINAL'. Nothing to migrate."
    exit 0
fi

log_info "Found ${#TABLES_TO_ALTER[@]} table(s) to migrate to '$TARGET_ENGINE_FINAL' (${SKIPPED_COUNT} already on '$TARGET_ENGINE_FINAL')."

# Warn and ask confirmation when migrating to a non-transactional engine (checks both local and cross-DB FKs)
if [[ "${ENGINE_TRANSACTIONS["$REQ_LOWER"]}" != "YES" ]]; then
    FK_COUNT=""
    FK_RC=0
    FK_ERR="$(mktemp)"
    FK_COUNT="$(db_exec -N -B -r -e "
        SELECT COUNT(*)
        FROM information_schema.KEY_COLUMN_USAGE
        WHERE (TABLE_SCHEMA = '${DB_SQL}' OR REFERENCED_TABLE_SCHEMA = '${DB_SQL}')
          AND REFERENCED_TABLE_NAME IS NOT NULL;" 2>"$FK_ERR")" || FK_RC=$?

    log_warn "Engine '$TARGET_ENGINE_FINAL' does NOT support ACID transactions or Foreign Keys."
    if (( FK_RC != 0 )); then
        log_warn "Could not inspect Foreign Key references for '$TARGET_DB_FINAL' (exit code: $FK_RC); verify FKs manually before proceeding."
        log_err_file "$FK_ERR"
    elif [[ "$FK_COUNT" =~ ^[0-9]+$ ]] && (( 10#$FK_COUNT > 0 )); then
        log_warn "Found ${FK_COUNT} Foreign Key reference(s) involving '$TARGET_DB_FINAL' (including cross-database FKs) that may block or break migration!"
    fi
    rm -f "$FK_ERR"
    log_warn "Note: modules/Backup.sh uses --single-transaction, which only guarantees consistent dumps on transactional engines (e.g. InnoDB)."
    if ! is_true "$DRY_RUN" && ! is_true "$AUTO_YES"; then
        read_prompt "Are you sure you want to migrate ${#TABLES_TO_ALTER[@]} table(s) in '${TARGET_DB_FINAL}' to '${TARGET_ENGINE_FINAL}'? [y/N]: " CONFIRM false \
            "Non-interactive mode: pass --yes (or AUTO_YES=true) to confirm migration to non-transactional engine '${TARGET_ENGINE_FINAL}'."
        if [[ ! "$CONFIRM" =~ ^[Yy]([Ee][Ss])?$ ]]; then
            log_info "Migration aborted by user."
            exit 0
        fi
    fi
fi

if is_true "$DRY_RUN"; then
    log_info "[DRY-RUN]: Tables that would be converted to '$TARGET_ENGINE_FINAL':"
    for TABLE in "${TABLES_TO_ALTER[@]}"; do
        log_detail "- $TABLE"
    done
    log_success "Storage engine migration dry-run completed (no changes made)."
    exit 0
fi

# Verified pre-migration backup in BACKUP_DIR/pre_migration (isolated from Backup.sh retention!)
PRE_MIG_DIR="${BACKUP_DIR}/pre_migration"
ensure_private_dir "$PRE_MIG_DIR"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
DUMP_FILE="${PRE_MIG_DIR}/${TIMESTAMP}_${TARGET_DB_FINAL}_pre_migration.sql"
TMP_DUMP="${DUMP_FILE}.tmp"
ERR_LOG="$(mktemp)"

cleanup() {
    rm -f "$ERR_LOG" "$TMP_DUMP"
}
install_cleanup_trap cleanup

# Choose consistent dump locking mode based on current table engines
DUMP_LOCK_FLAG="--single-transaction"
if [[ "$HAS_NON_TX_SOURCE" == "true" ]]; then
    DUMP_LOCK_FLAG="--lock-tables"
    log_info "Non-transactional source tables detected: using --lock-tables for a consistent pre-migration dump."
fi

log_info "Creating pre-migration backup: $DUMP_FILE"
DUMP_RC=0
(
    umask 077
    "$MYSQLDUMP" --defaults-file="$CLIENT_CNF" \
        "$DUMP_LOCK_FLAG" --routines --triggers --events \
        --databases -- "$TARGET_DB_FINAL" > "$TMP_DUMP" 2> "$ERR_LOG"
) || DUMP_RC=$?

if [[ "$DUMP_RC" -ne 0 || ! -s "$TMP_DUMP" ]]; then
    if [[ "$DUMP_RC" -eq 0 ]]; then
        log_err "Pre-migration backup produced an empty file. Aborting without modifying any tables!"
    else
        log_err "Pre-migration backup failed (exit code: $DUMP_RC). Aborting without modifying any tables!"
    fi
    log_err_file "$ERR_LOG"
    exit 1
fi

mv "$TMP_DUMP" "$DUMP_FILE"
chmod 600 "$DUMP_FILE"

MY_GZIP="$(find_binary gzip || true)"
if [[ -n "$MY_GZIP" ]]; then
    GZIP_ERR=""
    if GZIP_ERR="$( ( umask 077; "$MY_GZIP" -f "$DUMP_FILE" ) 2>&1 )"; then
        log_ok "Pre-migration backup verified and saved in ${DUMP_FILE}.gz"
    else
        log_err "Failed to compress pre-migration backup '$DUMP_FILE': $GZIP_ERR. Aborting without modifying any tables!"
        exit 1
    fi
else
    log_ok "Pre-migration backup verified and saved in $DUMP_FILE"
fi

# Alter each table
ALTERED_COUNT=0
FAILED_COUNT=0

for TABLE in "${TABLES_TO_ALTER[@]}"; do
    ESC_TBL="$(escape_sql_ident "$TABLE")"
    log_info "Altering table '$TABLE' -> ENGINE=$TARGET_ENGINE_FINAL..."

    ALT_RC=0
    ALT_ERR="$(db_exec -D "$TARGET_DB_FINAL" -N -e "ALTER TABLE \`${ESC_TBL}\` ENGINE=${TARGET_ENGINE_FINAL}" 2>&1)" || ALT_RC=$?
    if [[ "$ALT_RC" -ne 0 ]]; then
        log_err "Error altering table '$TABLE' (exit code: $ALT_RC): $ALT_ERR"
        FAILED_COUNT=$((FAILED_COUNT + 1))
    else
        ALTERED_COUNT=$((ALTERED_COUNT + 1))
    fi
done

# Refresh table/index statistics (ALTER TABLE already rebuilds tables, so REPAIR/OPTIMIZE are unnecessary)
if (( ALTERED_COUNT > 0 )); then
    if [[ -n "${MYSQLCHECK:-}" && -f "$MYSQLCHECK" && -x "$MYSQLCHECK" ]]; then
        log_info "Analyzing updated tables in '$TARGET_DB_FINAL'..."
        CHECK_RC=0
        CHECK_OUT="$("$MYSQLCHECK" --defaults-file="$CLIENT_CNF" --analyze -- "$TARGET_DB_FINAL" 2>&1)" || CHECK_RC=$?
        if [[ -n "$CHECK_OUT" ]]; then
            while IFS= read -r line; do
                log_detail "$line"
            done <<< "$CHECK_OUT"
        fi
        if [[ "$CHECK_RC" -ne 0 ]] || grep -qiE '(^|[[:space:]])error([[:space:]]*:|$)' <<< "$CHECK_OUT"; then
            log_warn "Table analysis reported issues."
        fi
    else
        log_warn "mariadb-check/mysqlcheck not configured; skipping post-migration ANALYZE."
    fi
fi

if (( FAILED_COUNT > 0 )); then
    log_err "Migration finished with ${FAILED_COUNT} error(s) (${ALTERED_COUNT} table(s) migrated)."
    exit 1
fi

log_success "Migration complete: ${ALTERED_COUNT} table(s) converted to '${TARGET_ENGINE_FINAL}' (${SKIPPED_COUNT} skipped)."
exit 0
