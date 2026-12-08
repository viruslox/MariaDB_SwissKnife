#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

MOCK_BIN="$TMPDIR/bin"
mkdir -p "$MOCK_BIN" "$TMPDIR/logs"

cat > "$MOCK_BIN/mariadb" <<'MOCK'
#!/bin/bash
[[ "${1:-}" == --defaults-file=* ]] || { echo "Expected --defaults-file" >&2; exit 99; }
SQL=""
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "-e" ]]; then SQL="$2"; shift 2; else shift; fi
done
echo "SQL: $SQL" >> "${MOCK_LOG:-/dev/null}"
if [[ "${MOCK_MODE:-normal}" == "conn_fail" ]]; then
    echo "ERROR 2002: Can't connect" >&2
    exit 1
fi
if [[ "$SQL" == "SELECT 1" ]]; then
    exit 0
elif [[ "$SQL" == *"PRIMARY KEY"* ]]; then
    printf 'logs_no_pk\n'
elif [[ "$SQL" == *"@@innodb_file_per_table"* ]]; then
    echo "${MOCK_FILE_PER_TABLE:-1}"
elif [[ "$SQL" == *"information_schema_stats_expiry"* && "$SQL" == SHOW* ]]; then
    [[ "${MOCK_MYSQL8:-0}" == "1" ]] && printf 'information_schema_stats_expiry\t86400\n'
    exit 0
elif [[ "$SQL" == *"data_free"* ]]; then
    if [[ "$SQL" != *"data_length + index_length + data_free"* ]]; then
        echo "MOCK ERR: expected allocated-space fragmentation denominator" >&2
        exit 1
    fi
    if [[ "$SQL" == *"IN ('myisam', 'aria')"* ]]; then
        # InnoDB excluded properly
        exit 0
    fi
    printf 'big_table\tInnoDB\t500.00\t200.00\n'
elif [[ "$SQL" == OPTIMIZE* ]]; then
    if [[ "${MOCK_OPT_ERR:-0}" == "1" ]]; then
        printf 'appdb.big_table\toptimize\terror\tDisk full\n'
    elif [[ "${MOCK_OPT_ERR:-0}" == "2" ]]; then
        printf 'appdb.big_table\toptimize\tstatus\tOperation failed\n'
    else
        printf 'appdb.big_table\toptimize\tnote\tTable does not support optimize, doing recreate + analyze instead\n'
        printf 'appdb.big_table\toptimize\tstatus\tOK\n'
    fi
fi
MOCK
chmod +x "$MOCK_BIN/mariadb"

TEST_CNF="$TMPDIR/.mariadb-client.cnf"
TEST_CONF="$TMPDIR/MariaDB_SwissKnife.conf"
printf '[client]\nuser="u"\npassword="p"\nhost="localhost"\nport="3306"\n' > "$TEST_CNF"
chmod 600 "$TEST_CNF"

cat > "$TEST_CONF" <<EOF
CLIENT_CNF=$(printf '%q' "$TEST_CNF")
DATABASE='appdb'
MYSQLCONNECT=$(printf '%q' "$MOCK_BIN/mariadb")
FRAG_RATIO=0.2
MIN_DATA_FREE=524288
LOG_DIR=$(printf '%q' "$TMPDIR/logs")
EOF
chmod 600 "$TEST_CONF"

MOCK_LOG="$TMPDIR/sql.log"

(
    cd /tmp
    export VLX_CONF_HOME="$TMPDIR/vlx_conf"
    export VLX_DATA_HOME="$TMPDIR/vlx_data"

    # 1. --dry-run inspects fragmentation and formats <1MB threshold as KB without calling OPTIMIZE
    : > "$MOCK_LOG"
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_MYSQL8=1 MOCK_LOG="$MOCK_LOG" \
        "$REPO_DIR/modules/Maintenance.sh" --db customdb --dry-run --local > "$TMPDIR/m_dry.out" 2>"$TMPDIR/m_dry.err"
    grep -q "512KB" "$TMPDIR/m_dry.out" || { echo "Expected 512KB display"; cat "$TMPDIR/m_dry.out"; exit 1; }
    grep -q "\[DRY-RUN\]:.*OPTIMIZE LOCAL TABLE" "$TMPDIR/m_dry.out" || { echo "DRY-RUN should reflect --local"; cat "$TMPDIR/m_dry.out"; exit 1; }
    grep -q "logs_no_pk" "$TMPDIR/m_dry.err" || { echo "Missing PK table list should go to stderr for cron >/dev/null visibility"; cat "$TMPDIR/m_dry.err"; exit 1; }
    ! grep -q "SQL: OPTIMIZE" "$MOCK_LOG" || { echo "DRY-RUN must not run OPTIMIZE!"; exit 1; }
    grep -q "information_schema_stats_expiry = 0" "$MOCK_LOG" || { echo "Expected stats_expiry=0 on MySQL 8"; exit 1; }
    grep -q "table_schema = 'customdb'" "$MOCK_LOG" || { echo "Expected --db override to customdb"; exit 1; }

    # 2. --local runs OPTIMIZE LOCAL TABLE
    : > "$MOCK_LOG"
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_LOG="$MOCK_LOG" \
        "$REPO_DIR/modules/Maintenance.sh" --local > "$TMPDIR/m_loc.out" 2>&1
    grep -q "OPTIMIZE LOCAL TABLE" "$MOCK_LOG" || { echo "Expected OPTIMIZE LOCAL TABLE"; cat "$MOCK_LOG"; exit 1; }

    # 3. OPTIMIZE TABLE error row AND 'Operation failed' status row both detected
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_OPT_ERR=1 "$REPO_DIR/modules/Maintenance.sh" > "$TMPDIR/m1.out" 2>&1
    RC1=$?
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_OPT_ERR=2 "$REPO_DIR/modules/Maintenance.sh" > "$TMPDIR/m1b.out" 2>&1
    RC2=$?
    set -e
    [[ "$RC1" -eq 1 && "$RC2" -eq 1 ]] || { echo "Expected exit 1 on OPTIMIZE errors (got $RC1, $RC2)"; exit 1; }

    # 4. Connection failure must fail (never print false [OK])
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_MODE="conn_fail" "$REPO_DIR/modules/Maintenance.sh" > "$TMPDIR/m2.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on conn_fail"; exit 1; }

    # 5. innodb_file_per_table=OFF excludes 'innodb' from engine list and skips OPTIMIZE
    : > "$MOCK_LOG"
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_FILE_PER_TABLE=0 MOCK_LOG="$MOCK_LOG" \
        "$REPO_DIR/modules/Maintenance.sh" > "$TMPDIR/m3.out" 2>&1
    grep -q "innodb_file_per_table is OFF" "$TMPDIR/m3.out" || { echo "Missing innodb_file_per_table warning"; exit 1; }
    grep -q "IN ('myisam', 'aria')" "$MOCK_LOG" || { echo "Query missing InnoDB exclusion"; exit 1; }
    ! grep -q "SQL: OPTIMIZE" "$MOCK_LOG" || { echo "InnoDB table should not be optimized when file_per_table=0"; exit 1; }
)

[[ -s "$TMPDIR/logs/maintenance.log" ]] || { echo "maintenance.log not written"; exit 1; }
grep -q "logs_no_pk" "$TMPDIR/logs/maintenance.log" || { echo "Missing PK table details in maintenance.log"; cat "$TMPDIR/logs/maintenance.log"; exit 1; }
echo "test_maintenance: PASS"
