#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

echo "This script performs and maintains logical database backups (all accessible DBs, or the configured DB)."

load_config
require_binaries MYSQLCONNECT MYSQLDUMP

if ! is_non_negative_int "$DB_DUMP_MIN"; then
    log_err "Invalid DB_DUMP_MIN value '$DB_DUMP_MIN' (must be a non-negative integer)."
    exit 1
fi
if ! is_non_negative_int "$DB_DUMP_EXPIRE"; then
    log_err "Invalid DB_DUMP_EXPIRE value '$DB_DUMP_EXPIRE' (must be a non-negative integer)."
    exit 1
fi

mkdir -p "$BACKUP_DIR"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"

MY_GZIP="$(find_binary gzip || true)"
if [[ -z "$MY_GZIP" ]]; then
    log_warn "'gzip' not found. Database dumps will not be compressed."
fi

# Verify connectivity before attempting discovery or dumps
if ! check_db_connection; then
    exit 1
fi

# Database discovery (skip virtual/system metadata schemas)
DB_LIST=()
RAW_DBS=""
if RAW_DBS="$(db_exec -N -e "SHOW DATABASES" 2>/dev/null)"; then
    while IFS= read -r db; do
        [[ -z "$db" ]] && continue
        case "$db" in
            information_schema|performance_schema|sys) continue ;;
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
cleanup() {
    rm -f "$ERR_LOG"
}
trap cleanup EXIT

declare -A FAILED_DBS=()
HAS_FAILURES=0

# Take dumps (atomic temp file, chmod 600, check exit code and stderr)
for DB_NAME in "${DB_LIST[@]}"; do
    FILE_NAME="${BACKUP_DIR}/${TIMESTAMP}_${DB_NAME}.sql"
    TMP_FILE="${FILE_NAME}.tmp"
    log_info "Taking dump of '$DB_NAME'..."

    DUMP_RC=0
    (
        umask 077
        "$MYSQLDUMP" --defaults-extra-file="$CLIENT_CNF" \
            --single-transaction --routines --triggers \
            --databases "$DB_NAME" > "$TMP_FILE" 2> "$ERR_LOG"
    ) || DUMP_RC=$?

    if [[ "$DUMP_RC" -eq 0 && -s "$TMP_FILE" ]]; then
        mv "$TMP_FILE" "$FILE_NAME"
        chmod 600 "$FILE_NAME"
        if [[ -n "$MY_GZIP" ]]; then
            if "$MY_GZIP" -f "$FILE_NAME"; then
                log_ok "$DB_NAME dump saved and compressed: ${FILE_NAME}.gz"
            else
                log_err "Failed to compress dump '$FILE_NAME'."
                FAILED_DBS["$DB_NAME"]=1
                HAS_FAILURES=1
            fi
        else
            log_ok "$DB_NAME dump saved: $FILE_NAME"
        fi
    else
        rm -f "$TMP_FILE"
        log_err "Dump of '$DB_NAME' failed (exit code: $DUMP_RC)."
        if [[ -s "$ERR_LOG" ]]; then
            sed 's/^/  /' "$ERR_LOG" >&2
        fi
        FAILED_DBS["$DB_NAME"]=1
        HAS_FAILURES=1
    fi
done

# Per-database retention:
# Always keep at least the DB_DUMP_MIN newest backups for each database,
# and only delete older ones whose date prefix is strictly older than DB_DUMP_EXPIRE days.
CUTOFF_DATE="$(date -d "-${DB_DUMP_EXPIRE} days" +%Y%m%d)"
declare -A DB_FILES=()

while IFS= read -r -d '' FILE_PATH; do
    FILENAME="$(basename "$FILE_PATH")"
    if [[ "$FILENAME" =~ ^([0-9]{8})_([0-9]{4,6})_(.+)\.sql(\.gz)?$ ]]; then
        DB_KEY="${BASH_REMATCH[3]}"
        if [[ -z "${DB_FILES[$DB_KEY]:-}" ]]; then
            DB_FILES["$DB_KEY"]="$FILENAME"
        else
            DB_FILES["$DB_KEY"]+=$'\n'"$FILENAME"
        fi
    fi
done < <(find "$BACKUP_DIR" -maxdepth 1 -type f \( -name "*.sql" -o -name "*.sql.gz" \) -print0)

for DB_KEY in "${!DB_FILES[@]}"; do
    if [[ -n "${FAILED_DBS[$DB_KEY]:-}" ]]; then
        log_warn "Skipping retention for '$DB_KEY' because today's dump failed."
        continue
    fi

    # Sort newest first (ISO timestamp YYYYMMDD_HHMM[SS] sorts chronologically)
    mapfile -t SORTED_FILES < <(printf '%s\n' "${DB_FILES[$DB_KEY]}" | LC_ALL=C sort -r)
    TOTAL="${#SORTED_FILES[@]}"

    if (( TOTAL <= DB_DUMP_MIN )); then
        log_info "Retention skipped for '$DB_KEY': $TOTAL backup(s) <= minimum ($DB_DUMP_MIN)."
        continue
    fi

    IDX=0
    DELETED=0
    for FILENAME in "${SORTED_FILES[@]}"; do
        IDX=$((IDX + 1))
        # Always preserve the DB_DUMP_MIN most recent backups
        if (( IDX <= DB_DUMP_MIN )); then
            continue
        fi

        FILE_DATE_STR="${FILENAME%%_*}"
        if [[ "$FILE_DATE_STR" =~ ^[0-9]{8}$ && "$FILE_DATE_STR" < "$CUTOFF_DATE" ]]; then
            log_info "Deleting expired backup for '$DB_KEY': $FILENAME"
            rm -f -- "${BACKUP_DIR}/${FILENAME}"
            DELETED=$((DELETED + 1))
        fi
    done

    if (( DELETED == 0 )); then
        log_info "No expired backups to delete for '$DB_KEY' (total: $TOTAL, cutoff: $CUTOFF_DATE)."
    fi
done

if [[ "$HAS_FAILURES" -ne 0 ]]; then
    log_err "Backup procedure completed with one or more failures."
    exit 1
fi

log_success "Backup procedure completed."
exit 0
