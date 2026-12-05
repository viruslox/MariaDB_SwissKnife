#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --db <name>   Override target database (also configurable via TARGET_DB env var)
  --dry-run     Analyze missing Primary Keys and fragmentation without running OPTIMIZE TABLE
  --local       Run OPTIMIZE LOCAL TABLE (skip binlog replication to avoid replica lag)
  -h, --help    Show this help message
EOF
}

CLI_DB=""
DRY_RUN="${DRY_RUN:-false}"
CLI_LOCAL=""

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
        --dry-run)
            DRY_RUN="true"
            shift
            ;;
        --local)
            CLI_LOCAL="true"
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

echo "This script identifies performance risks (tables without Primary Keys) and performs conditional optimization based on fragmentation heuristics."

load_config
init_module_log "maintenance"
require_binaries MYSQLCONNECT

# Resolve target database: CLI --db > TARGET_DB env > config DATABASE
TARGET_DB_FINAL="${CLI_DB:-${TARGET_DB:-$DATABASE}}"
if [[ -z "$TARGET_DB_FINAL" ]]; then
    log_err "No target database specified. Configure DATABASE in '$CONFIG_FILE' or pass --db <name>."
    exit 1
fi

if [[ -n "$CLI_LOCAL" ]]; then
    OPTIMIZE_LOCAL="true"
fi

if ! is_non_negative_int "$MIN_DATA_FREE"; then
    log_err "Invalid MIN_DATA_FREE value '$MIN_DATA_FREE' (must be bytes as a non-negative integer)."
    exit 1
fi

if [[ ! "$FRAG_RATIO" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    log_err "Invalid FRAG_RATIO value '$FRAG_RATIO' (e.g., 0.2 for 20%)."
    exit 1
fi

if [[ "${DRY_RUN,,}" != "true" ]]; then
    acquire_lock "maintenance"
fi

if ! check_db_connection "$TARGET_DB_FINAL"; then
    exit 1
fi

format_bytes() {
    local bytes="$1"
    if (( bytes >= 1048576 )); then
        printf '%dMB' $((bytes / 1048576))
    elif (( bytes >= 1024 )); then
        printf '%dKB' $((bytes / 1024))
    else
        printf '%dB' "$bytes"
    fi
}

DB_SQL="$(escape_sql_literal "$TARGET_DB_FINAL")"
HAS_FAILURES=0

ERR_LOG="$(mktemp)"
cleanup() {
    rm -f "$ERR_LOG"
}
trap cleanup EXIT

# 1. Missing Primary Keys Check
log_info "Index health check - missing primary keys in '$TARGET_DB_FINAL'"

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
    log_err "Failed to query missing primary keys for '$TARGET_DB_FINAL'."
    exit 1
fi

MISSING_PK_TABLES=()
while IFS= read -r TABLE; do
    [[ -n "$TABLE" ]] && MISSING_PK_TABLES+=("$TABLE")
done <<< "$RAW_MISSING_PK"

if [[ ${#MISSING_PK_TABLES[@]} -eq 0 ]]; then
    log_ok "All base tables in '$TARGET_DB_FINAL' have Primary Keys."
else
    log_warn "The following tables in '$TARGET_DB_FINAL' lack a Primary Key:"
    for TBL in "${MISSING_PK_TABLES[@]}"; do
        printf '  - %s\n' "$TBL"
    done
    echo "Consider adding an explicit Primary Key (e.g. AUTO_INCREMENT) to these tables."
fi

# 2. Fragmentation Analysis & Conditional Optimization
MIN_DATA_FREE_HR="$(format_bytes "$MIN_DATA_FREE")"
log_info "Fragmentation analysis (thresholds: data_free > ${MIN_DATA_FREE_HR} and data_free / (data_length + index_length) > ${FRAG_RATIO})"

OPTIMIZABLE_ENGINES="'innodb', 'myisam', 'aria'"
INNODB_FILTER=""
FILE_PER_TABLE="$(db_exec -N -B -e "SELECT @@innodb_file_per_table" 2>/dev/null || true)"
if [[ "$FILE_PER_TABLE" == "0" || "${FILE_PER_TABLE^^}" == "OFF" ]]; then
    log_warn "innodb_file_per_table is OFF: data_free reflects the shared tablespace and OPTIMIZE TABLE will not shrink ibdata1. Skipping InnoDB tables."
    INNODB_FILTER="AND engine <> 'InnoDB'"
fi

# On MySQL 8.0+, disable 24h information_schema stats cache for this session so data_free is fresh
STATS_PREFIX=""
if db_exec -N -B -e "SHOW VARIABLES LIKE 'information_schema_stats_expiry'" 2>/dev/null | grep -qi "information_schema_stats_expiry"; then
    STATS_PREFIX="SET SESSION information_schema_stats_expiry = 0;"
fi

if ! RAW_FRAG="$(db_exec -N -B -e "
    ${STATS_PREFIX}
    SELECT table_name,
           COALESCE(engine, 'UNKNOWN'),
           ROUND((data_length + index_length) / 1048576, 2),
           ROUND(data_free / 1048576, 2)
    FROM information_schema.tables
    WHERE table_schema = '${DB_SQL}'
      AND table_type = 'BASE TABLE'
      AND LOWER(COALESCE(engine, '')) IN (${OPTIMIZABLE_ENGINES})
      AND (data_length + index_length) > 0
      AND data_free > ${MIN_DATA_FREE}
      AND (data_free / (data_length + index_length)) > ${FRAG_RATIO}
      ${INNODB_FILTER}
    ORDER BY data_free DESC;")"; then
    log_err "Failed to query table fragmentation for '$TARGET_DB_FINAL'."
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
elif [[ "${DRY_RUN,,}" == "true" ]]; then
    log_info "[DRY-RUN]: Found ${#FRAGMENTED_TABLES[@]} table(s) eligible for OPTIMIZE TABLE (no changes made):"
    for INFO in "${FRAGMENTED_INFO[@]}"; do
        printf '  - %s\n' "$INFO"
    done
else
    OPT_CMD="OPTIMIZE TABLE"
    if [[ "${OPTIMIZE_LOCAL,,}" == "true" ]]; then
        OPT_CMD="OPTIMIZE LOCAL TABLE"
        log_info "Using OPTIMIZE LOCAL TABLE (NO_WRITE_TO_BINLOG enabled)."
    fi

    log_info "Optimizing ${#FRAGMENTED_TABLES[@]} fragmented table(s):"
    for idx in "${!FRAGMENTED_TABLES[@]}"; do
        TBL="${FRAGMENTED_TABLES[$idx]}"
        INFO="${FRAGMENTED_INFO[$idx]}"
        ESC_TBL="$(escape_sql_ident "$TBL")"
        log_info "Optimizing ${INFO}..."

        : > "$ERR_LOG"
        OPT_RC=0
        OPT_OUT="$(db_exec -N -B -D "$TARGET_DB_FINAL" -e "${OPT_CMD} \`${ESC_TBL}\`" 2>"$ERR_LOG")" || OPT_RC=$?

        if [[ "$OPT_RC" -ne 0 ]]; then
            log_err "${OPT_CMD} failed for '$TBL' (exit code: $OPT_RC)"
            if [[ -s "$ERR_LOG" ]]; then
                sed 's/^/  /' "$ERR_LOG" >&2
            fi
            HAS_FAILURES=1
            continue
        fi

        # OPTIMIZE TABLE returns rows: Table<TAB>Op<TAB>Msg_type<TAB>Msg_text
        # Even when Msg_type is 'error' or status is 'Operation failed', the client exits 0.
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
                status)
                    if [[ "${r_text,,}" == *"failed"* ]]; then
                        log_err "OPTIMIZE TABLE '$TBL' status: ${r_text}"
                        TABLE_ERR=1
                    fi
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
