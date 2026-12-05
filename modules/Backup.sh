#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

echo "This script performs and maintains logical database backups (all accessible DBs, or the configured DB)."

load_config
init_module_log "backup"
acquire_lock "backup"
require_binaries MYSQLCONNECT MYSQLDUMP

if ! is_non_negative_int "$DB_DUMP_MIN"; then
    log_err "Invalid DB_DUMP_MIN value '$DB_DUMP_MIN' (must be a non-negative integer)."
    exit 1
fi
if ! is_non_negative_int "$DB_DUMP_EXPIRE"; then
    log_err "Invalid DB_DUMP_EXPIRE value '$DB_DUMP_EXPIRE' (must be a non-negative integer)."
    exit 1
fi

( umask 077; mkdir -p "$BACKUP_DIR" )
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"

MY_GZIP="$(find_binary gzip || true)"
if [[ -z "$MY_GZIP" ]]; then
    log_warn "'gzip' not found. Database dumps will not be compressed."
fi

# Verify connectivity before attempting discovery or dumps
if ! check_db_connection; then
    exit 1
fi

# Database discovery (skip virtual/system metadata schemas; skip 'mysql' unless BACKUP_INCLUDE_MYSQL_DB=true)
DB_LIST=()
RAW_DBS=""
if RAW_DBS="$(db_exec -N -B -e "SHOW DATABASES" 2>/dev/null)"; then
    while IFS= read -r db; do
        [[ -z "$db" ]] && continue
        case "$db" in
            information_schema|performance_schema|sys) continue ;;
            mysql)
                if [[ "${BACKUP_INCLUDE_MYSQL_DB,,}" != "true" ]]; then
                    continue
                fi
                log_warn "Including system 'mysql' schema (BACKUP_INCLUDE_MYSQL_DB=true); note that non-transactional system tables are not snapshot-consistent with --single-transaction."
                ;;
        esac
        DB_LIST+=("$db")
    done <<< "$RAW_DBS"
else
    log_warn "SHOW DATABASES failed or is restricted; falling back to configured DATABASE."
fi

if [[ ${#DB_LIST[@]} -eq 0 ]]; then
    if [[ -n "$DATABASE" ]]; then
        DB_LIST=("$DATABASE")
    else
        log_err "No databases discovered and no default DATABASE configured in '$CONFIG_FILE'."
        exit 1
    fi
fi

ERR_LOG="$(mktemp)"
ACTIVE_TMP_FILE=""
cleanup() {
    rm -f "$ERR_LOG"
    if [[ -n "$ACTIVE_TMP_FILE" && -f "$ACTIVE_TMP_FILE" ]]; then
        rm -f "$ACTIVE_TMP_FILE"
    fi
}
trap cleanup EXIT

declare -A FAILED_DBS=()
HAS_FAILURES=0

# Take dumps (atomic temp file, chmod 600, check exit code, stderr, and non-empty output)
for DB_NAME in "${DB_LIST[@]}"; do
    # Guard against path traversal characters in database name
    if [[ "$DB_NAME" == *"/"* || "$DB_NAME" == *".."* || "$DB_NAME" == "." ]]; then
        log_err "Skipping database with unsafe filename characters: '$DB_NAME'."
        FAILED_DBS["$DB_NAME"]=1
        HAS_FAILURES=1
        continue
    fi

    FILE_NAME="${BACKUP_DIR}/${TIMESTAMP}_${DB_NAME}.sql"
    TMP_FILE="${FILE_NAME}.tmp"
    ACTIVE_TMP_FILE="$TMP_FILE"
    log_info "Taking dump of '$DB_NAME'..."

    DUMP_RC=0
    (
        umask 077
        "$MYSQLDUMP" --defaults-file="$CLIENT_CNF" \
            --single-transaction --routines --triggers --events \
            --databases "$DB_NAME" > "$TMP_FILE" 2> "$ERR_LOG"
    ) || DUMP_RC=$?

    if [[ "$DUMP_RC" -eq 0 && -s "$TMP_FILE" ]]; then
        mv "$TMP_FILE" "$FILE_NAME"
        ACTIVE_TMP_FILE=""
        chmod 600 "$FILE_NAME"
        if [[ -n "$MY_GZIP" ]]; then
            GZIP_ERR=""
            if GZIP_ERR="$("$MY_GZIP" -f "$FILE_NAME" 2>&1)"; then
                log_ok "$DB_NAME dump saved and compressed: ${FILE_NAME}.gz"
            else
                log_err "Failed to compress dump '$FILE_NAME': $GZIP_ERR"
                FAILED_DBS["$DB_NAME"]=1
                HAS_FAILURES=1
            fi
        else
            log_ok "$DB_NAME dump saved: $FILE_NAME"
        fi
    else
        rm -f "$TMP_FILE"
        ACTIVE_TMP_FILE=""
        if [[ "$DUMP_RC" -eq 0 ]]; then
            log_err "Dump of '$DB_NAME' produced an empty file."
        else
            log_err "Dump of '$DB_NAME' failed (exit code: $DUMP_RC)."
        fi
        if [[ -s "$ERR_LOG" ]]; then
            sed 's/^/  /' "$ERR_LOG" >&2
        fi
        FAILED_DBS["$DB_NAME"]=1
        HAS_FAILURES=1
    fi
done

# Per-database retention:
# Always keep at least the DB_DUMP_MIN newest backup timestamps for each database,
# and only delete older ones whose date prefix is strictly older than DB_DUMP_EXPIRE days.
CUTOFF_DATE="$(date -d "-${DB_DUMP_EXPIRE} days" +%Y%m%d)"
declare -A DB_ENTRIES=()

while IFS= read -r -d '' FILE_PATH; do
    FILENAME="$(basename "$FILE_PATH")"
    if [[ "$FILENAME" =~ ^([0-9]{8})_([0-9]{4,6})_(.+)\.sql(\.gz)?$ ]]; then
        DATE_PART="${BASH_REMATCH[1]}"
        TIME_PART="${BASH_REMATCH[2]}"
        DB_KEY="${BASH_REMATCH[3]}"
        # Pad 4-digit legacy HHMM to 6-digit HHMM00 so reverse sort orders HHMMSS > HHMM accurately
        while (( ${#TIME_PART} < 6 )); do
            TIME_PART="${TIME_PART}0"
        done
        ENTRY="${DATE_PART}_${TIME_PART}"$'\t'"${FILENAME}"
        if [[ -z "${DB_ENTRIES[$DB_KEY]:-}" ]]; then
            DB_ENTRIES["$DB_KEY"]="$ENTRY"
        else
            DB_ENTRIES["$DB_KEY"]+=$'\n'"$ENTRY"
        fi
    fi
done < <(find "$BACKUP_DIR" -maxdepth 1 -type f \( -name "*.sql" -o -name "*.sql.gz" \) -print0)

for DB_KEY in "${!DB_ENTRIES[@]}"; do
    if [[ -n "${FAILED_DBS[$DB_KEY]:-}" ]]; then
        log_warn "Skipping retention for '$DB_KEY' because today's dump failed."
        continue
    fi

    # Sort newest first by normalized YYYYMMDD_HHMMSS key
    mapfile -t SORTED_ENTRIES < <(printf '%s\n' "${DB_ENTRIES[$DB_KEY]}" | LC_ALL=C sort -t$'\t' -k1,1r)

    # Count distinct backup timestamps (so coexisting .sql and .sql.gz of the same run count once)
    declare -A SEEN_TS=()
    UNIQUE_TS_COUNT=0
    DELETED=0

    for ENTRY in "${SORTED_ENTRIES[@]}"; do
        SORT_TS="${ENTRY%%$'\t'*}"
        FILENAME="${ENTRY#*$'\t'}"

        if [[ -z "${SEEN_TS[$SORT_TS]:-}" ]]; then
            SEEN_TS["$SORT_TS"]=1
            UNIQUE_TS_COUNT=$((UNIQUE_TS_COUNT + 1))
        fi

        # Always preserve the DB_DUMP_MIN most recent backup timestamps
        if (( UNIQUE_TS_COUNT <= DB_DUMP_MIN )); then
            continue
        fi

        FILE_DATE_STR="${SORT_TS%%_*}"
        if [[ "$FILE_DATE_STR" =~ ^[0-9]{8}$ && "$FILE_DATE_STR" < "$CUTOFF_DATE" ]]; then
            log_info "Deleting expired backup for '$DB_KEY': $FILENAME"
            rm -f -- "${BACKUP_DIR}/${FILENAME}"
            DELETED=$((DELETED + 1))
        fi
    done
    unset SEEN_TS

    if (( UNIQUE_TS_COUNT <= DB_DUMP_MIN )); then
        log_info "Retention skipped for '$DB_KEY': $UNIQUE_TS_COUNT backup(s) <= minimum ($DB_DUMP_MIN)."
    elif (( DELETED == 0 )); then
        log_info "No expired backups to delete for '$DB_KEY' (total: $UNIQUE_TS_COUNT, cutoff: $CUTOFF_DATE)."
    fi
done

if [[ "$HAS_FAILURES" -ne 0 ]]; then
    log_err "Backup procedure completed with one or more failures."
    exit 1
fi

log_success "Backup procedure completed."
exit 0
