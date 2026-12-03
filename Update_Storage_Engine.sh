#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

echo "This script performs a bulk storage engine migration for the configured database."
echo "Includes a verified pre-run backup and post-migration statistics analysis."

load_config
require_binaries MYSQLCONNECT MYSQLDUMP

if [[ -z "$DATABASE" ]]; then
    log_err "DATABASE is not configured in '$CONFIG_FILE'. Re-run setup.sh and specify a target database."
    exit 1
fi

if ! check_db_connection "$DATABASE"; then
    exit 1
fi
log_ok "Connected to database '$DATABASE'."

# Fetch supported storage engines and transaction support directly from the server
if ! RAW_ENGINES="$(db_exec -N -B -e "SHOW ENGINES")"; then
    log_err "Failed to query supported storage engines."
    exit 1
fi

declare -A SUPPORTED_ENGINES=()
declare -A ENGINE_TRANSACTIONS=()
AVAILABLE_LIST=()

while IFS=$'\t' read -r eng support _comment tx _xa _savepoints; do
    [[ -z "$eng" ]] && continue
    if [[ "${support^^}" == "YES" || "${support^^}" == "DEFAULT" ]]; then
        SUPPORTED_ENGINES["${eng,,}"]="$eng"
        ENGINE_TRANSACTIONS["${eng,,}"]="${tx^^}"
        AVAILABLE_LIST+=("$eng")
    fi
done <<< "$RAW_ENGINES"

if [[ ${#AVAILABLE_LIST[@]} -eq 0 ]]; then
    log_err "No supported storage engines returned by server."
    exit 1
fi

log_info "Available storage engines: ${AVAILABLE_LIST[*]}"
printf 'Specify target storage engine (default: InnoDB): '
IFS= read -r REQUESTED_ENGINE
REQUESTED_ENGINE="${REQUESTED_ENGINE:-InnoDB}"

REQ_LOWER="${REQUESTED_ENGINE,,}"
if [[ -z "${SUPPORTED_ENGINES[$REQ_LOWER]:-}" ]]; then
    log_err "Storage engine '$REQUESTED_ENGINE' is not supported by this server."
    log_info "Supported engines: ${AVAILABLE_LIST[*]}"
    exit 1
fi

TARGET_ENGINE="${SUPPORTED_ENGINES[$REQ_LOWER]}"
DB_SQL="$(escape_sql_literal "$DATABASE")"

# Warn and ask confirmation when migrating to a non-transactional engine (e.g. Aria, MyISAM)
if [[ "${ENGINE_TRANSACTIONS[$REQ_LOWER]}" != "YES" ]]; then
    FK_COUNT="$(db_exec -N -B -e "
        SELECT COUNT(*)
        FROM information_schema.TABLE_CONSTRAINTS
        WHERE TABLE_SCHEMA = '${DB_SQL}'
          AND CONSTRAINT_TYPE = 'FOREIGN KEY';" 2>/dev/null || echo "0")"

    log_warn "Engine '$TARGET_ENGINE' does NOT support ACID transactions or Foreign Keys."
    if [[ "$FK_COUNT" =~ ^[0-9]+$ ]] && (( FK_COUNT > 0 )); then
        log_warn "Database '$DATABASE' currently has ${FK_COUNT} Foreign Key constraint(s) that may block or break migration!"
    fi
    log_warn "Note: Backup_strategy.sh uses --single-transaction, which only guarantees consistent dumps on transactional engines (e.g. InnoDB)."
    printf "Are you sure you want to migrate '%s' to '%s'? [y/N]: " "$DATABASE" "$TARGET_ENGINE"
    IFS= read -r CONFIRM
    if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
        log_info "Migration aborted by user."
        exit 0
    fi
fi

# Fetch base tables and skip those already using TARGET_ENGINE
if ! RAW_TABLES="$(db_exec -N -B -e "
    SELECT TABLE_NAME, COALESCE(ENGINE, '')
    FROM information_schema.TABLES
    WHERE TABLE_SCHEMA = '${DB_SQL}'
      AND TABLE_TYPE = 'BASE TABLE'
    ORDER BY TABLE_NAME;")"; then
    log_err "Failed to list tables in '$DATABASE'."
    exit 1
fi

TABLES_TO_ALTER=()
SKIPPED_COUNT=0
while IFS=$'\t' read -r TBL CUR_ENG; do
    [[ -z "$TBL" ]] && continue
    if [[ "${CUR_ENG,,}" == "${TARGET_ENGINE,,}" ]]; then
        SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
    else
        TABLES_TO_ALTER+=("$TBL")
    fi
done <<< "$RAW_TABLES"

if [[ ${#TABLES_TO_ALTER[@]} -eq 0 ]]; then
    log_ok "All ${SKIPPED_COUNT} table(s) in '$DATABASE' already use '$TARGET_ENGINE'. Nothing to migrate."
    exit 0
fi

log_info "Found ${#TABLES_TO_ALTER[@]} table(s) to migrate to '$TARGET_ENGINE' (${SKIPPED_COUNT} already on '$TARGET_ENGINE')."

# Verified pre-migration backup in BACKUP_DIR (atomic, chmod 600)
mkdir -p "$BACKUP_DIR"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
DUMP_FILE="${BACKUP_DIR}/${TIMESTAMP}_${DATABASE}_pre_migration.sql"
TMP_DUMP="${DUMP_FILE}.tmp"
ERR_LOG="$(mktemp)"

cleanup() {
    rm -f "$ERR_LOG" "$TMP_DUMP"
}
trap cleanup EXIT

log_info "Creating pre-migration backup: $DUMP_FILE"
DUMP_RC=0
(
    umask 077
    "$MYSQLDUMP" --defaults-extra-file="$CLIENT_CNF" \
        --single-transaction --routines --triggers \
        --databases "$DATABASE" > "$TMP_DUMP" 2> "$ERR_LOG"
) || DUMP_RC=$?

if [[ "$DUMP_RC" -ne 0 || ! -s "$TMP_DUMP" ]]; then
    log_err "Pre-migration backup failed (exit code: $DUMP_RC). Aborting without modifying any tables!"
    if [[ -s "$ERR_LOG" ]]; then
        sed 's/^/  /' "$ERR_LOG" >&2
    fi
    exit 1
fi

mv "$TMP_DUMP" "$DUMP_FILE"
chmod 600 "$DUMP_FILE"
log_ok "Pre-migration backup verified and saved in $DUMP_FILE"

# Alter each table
ALTERED_COUNT=0
FAILED_COUNT=0

for TABLE in "${TABLES_TO_ALTER[@]}"; do
    ESC_TBL="$(escape_sql_ident "$TABLE")"
    log_info "Altering table '$TABLE' -> ENGINE=$TARGET_ENGINE..."

    ALT_RC=0
    ALT_ERR="$(db_exec -D "$DATABASE" -N -e "ALTER TABLE \`${ESC_TBL}\` ENGINE=${TARGET_ENGINE}" 2>&1)" || ALT_RC=$?
    if [[ "$ALT_RC" -ne 0 ]]; then
        log_err "Error altering table '$TABLE' (exit code: $ALT_RC): $ALT_ERR"
        FAILED_COUNT=$((FAILED_COUNT + 1))
    else
        ALTERED_COUNT=$((ALTERED_COUNT + 1))
    fi
done

# Refresh table/index statistics (ALTER TABLE already rebuilds tables, so REPAIR/OPTIMIZE are unnecessary)
if (( ALTERED_COUNT > 0 )); then
    if [[ -n "${MYSQLCHECK:-}" && -x "$MYSQLCHECK" ]]; then
        log_info "Analyzing updated tables in '$DATABASE'..."
        if ! "$MYSQLCHECK" --defaults-extra-file="$CLIENT_CNF" --analyze "$DATABASE"; then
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

log_success "Migration complete: ${ALTERED_COUNT} table(s) converted to '${TARGET_ENGINE}' (${SKIPPED_COUNT} skipped)."
exit 0
