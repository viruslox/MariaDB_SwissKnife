#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

echo "This script identifies performance risks (tables without Primary Keys) and performs conditional optimization based on fragmentation heuristics."

load_config
require_binaries MYSQLCONNECT

if [[ -z "$DATABASE" ]]; then
    log_err "DATABASE is not configured in '$CONFIG_FILE'. Re-run setup.sh and specify a target database."
    exit 1
fi

if ! is_non_negative_int "$MIN_DATA_FREE"; then
    log_err "Invalid MIN_DATA_FREE value '$MIN_DATA_FREE' (must be bytes as a non-negative integer)."
    exit 1
fi

if [[ ! "$FRAG_RATIO" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    log_err "Invalid FRAG_RATIO value '$FRAG_RATIO' (e.g., 0.2 for 20%)."
    exit 1
fi

if ! check_db_connection "$DATABASE"; then
    exit 1
fi

DB_SQL="$(escape_sql_literal "$DATABASE")"
HAS_FAILURES=0

# 1. Missing Primary Keys Check
log_info "Index health check - missing primary keys in '$DATABASE'"

if ! RAW_MISSING_PK="$(db_exec -N -B -e "
    SELECT t.table_name
    FROM information_schema.tables t
    LEFT JOIN information_schema.table_constraints c
      ON t.table_schema = c.table_schema
     AND t.table_name = c.table_name
     AND c.constraint_type = 'PRIMARY KEY'
    WHERE t.table_schema = '${DB_SQL}'
      AND t.table_type = 'BASE TABLE'
      AND c.constraint_name IS NULL
    ORDER BY t.table_name;")"; then
    log_err "Failed to query missing primary keys for '$DATABASE'."
    exit 1
fi

MISSING_PK_TABLES=()
while IFS= read -r TABLE; do
    [[ -n "$TABLE" ]] && MISSING_PK_TABLES+=("$TABLE")
done <<< "$RAW_MISSING_PK"

if [[ ${#MISSING_PK_TABLES[@]} -eq 0 ]]; then
    log_ok "All base tables in '$DATABASE' have Primary Keys."
else
    log_warn "The following tables in '$DATABASE' lack a Primary Key:"
    for TBL in "${MISSING_PK_TABLES[@]}"; do
        printf '  - %s\n' "$TBL"
    done
    echo "Consider adding an explicit Primary Key (e.g. AUTO_INCREMENT) to these tables."
fi

# 2. Fragmentation Analysis & Conditional Optimization
MIN_DATA_FREE_MB=$((MIN_DATA_FREE / 1024 / 1024))
log_info "Fragmentation analysis (thresholds: data_free > ${MIN_DATA_FREE_MB}MB and data_free / (data_length + index_length) > ${FRAG_RATIO})"

INNODB_FILTER=""
FILE_PER_TABLE="$(db_exec -N -B -e "SELECT @@innodb_file_per_table" 2>/dev/null || true)"
if [[ "$FILE_PER_TABLE" == "0" || "${FILE_PER_TABLE^^}" == "OFF" ]]; then
    log_warn "innodb_file_per_table is OFF: data_free reflects the shared tablespace and OPTIMIZE TABLE will not shrink ibdata1. Skipping InnoDB tables."
    INNODB_FILTER="AND engine <> 'InnoDB'"
fi

if ! RAW_FRAG="$(db_exec -N -B -e "
    SELECT table_name,
           COALESCE(engine, 'UNKNOWN'),
           ROUND((data_length + index_length) / 1048576, 2),
           ROUND(data_free / 1048576, 2)
    FROM information_schema.tables
    WHERE table_schema = '${DB_SQL}'
      AND table_type = 'BASE TABLE'
      AND (data_length + index_length) > 0
      AND data_free > ${MIN_DATA_FREE}
      AND (data_free / (data_length + index_length)) > ${FRAG_RATIO}
      ${INNODB_FILTER}
    ORDER BY data_free DESC;")"; then
    log_err "Failed to query table fragmentation for '$DATABASE'."
    exit 1
fi

FRAGMENTED_TABLES=()
FRAGMENTED_INFO=()
while IFS=$'\t' read -r TBL ENG SIZE_MB FREE_MB; do
    [[ -z "$TBL" ]] && continue
    FRAGMENTED_TABLES+=("$TBL")
    FRAGMENTED_INFO+=("${TBL} (engine=${ENG}, size=${SIZE_MB}MB, data_free=${FREE_MB}MB)")
done <<< "$RAW_FRAG"

if [[ ${#FRAGMENTED_TABLES[@]} -eq 0 ]]; then
    log_ok "No tables exceed fragmentation thresholds. No optimization needed."
else
    log_info "Optimizing ${#FRAGMENTED_TABLES[@]} fragmented table(s):"
    for idx in "${!FRAGMENTED_TABLES[@]}"; do
        TBL="${FRAGMENTED_TABLES[$idx]}"
        INFO="${FRAGMENTED_INFO[$idx]}"
        ESC_TBL="$(escape_sql_ident "$TBL")"
        log_info "Optimizing ${INFO}..."

        OPT_RC=0
        OPT_OUT="$(db_exec -N -B -D "$DATABASE" -e "OPTIMIZE TABLE \`${ESC_TBL}\`" 2>&1)" || OPT_RC=$?

        if [[ "$OPT_RC" -ne 0 ]]; then
            log_err "OPTIMIZE TABLE failed for '$TBL' (exit code: $OPT_RC): $OPT_OUT"
            HAS_FAILURES=1
            continue
        fi

        # OPTIMIZE TABLE returns rows: Table<TAB>Op<TAB>Msg_type<TAB>Msg_text
        # Even when Msg_type is 'error', the client exits 0, so inspect each row.
        TABLE_ERR=0
        while IFS=$'\t' read -r _r_tbl _r_op r_type r_text; do
            [[ -z "${r_type:-}" ]] && continue
            case "${r_type,,}" in
                error)
                    log_err "OPTIMIZE TABLE '$TBL' error: ${r_text:-unknown error}"
                    TABLE_ERR=1
                    ;;
                warning)
                    log_warn "OPTIMIZE TABLE '$TBL' warning: ${r_text:-}"
                    ;;
                note)
                    log_info "OPTIMIZE TABLE '$TBL' note: ${r_text:-}"
                    ;;
            esac
        done <<< "$OPT_OUT"

        if [[ "$TABLE_ERR" -ne 0 ]]; then
            HAS_FAILURES=1
        else
            log_ok "Optimized '$TBL'."
        fi
    done
fi

echo ""
if [[ "$HAS_FAILURES" -ne 0 ]]; then
    log_err "Maintenance completed with errors."
    exit 1
fi

log_success "Maintenance complete."
exit 0
