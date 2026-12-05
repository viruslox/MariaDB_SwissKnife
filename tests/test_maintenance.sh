#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

MOCK_BIN="$TMPDIR/bin"
mkdir -p "$MOCK_BIN"

cat > "$MOCK_BIN/mariadb" <<'MOCK'
#!/bin/bash
[[ "${1:-}" == --defaults-extra-file=* ]] || exit 99
SQL=""
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "-e" ]]; then SQL="$2"; shift 2; else shift; fi
done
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
elif [[ "$SQL" == *"data_free"* ]]; then
    printf 'big_table\tInnoDB\t500.00\t200.00\n'
elif [[ "$SQL" == "OPTIMIZE TABLE"* ]]; then
    if [[ "${MOCK_OPT_ERR:-0}" == "1" ]]; then
        printf 'appdb.big_table\toptimize\terror\tDisk full\n'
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
MIN_DATA_FREE=104857600
EOF

(
    cd /tmp
    export SUITE_DIR="$TMPDIR"

    # 1. OPTIMIZE TABLE error row must be detected even though client exits 0
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_OPT_ERR=1 "$REPO_DIR/modules/Maintenance.sh" > "$TMPDIR/m1.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on OPTIMIZE error row, got $RC"; cat "$TMPDIR/m1.out"; exit 1; }
    grep -q "Disk full" "$TMPDIR/m1.out" || { echo "Missing OPTIMIZE error message"; exit 1; }

    # 2. Connection failure must fail (never print false [OK])
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_MODE="conn_fail" "$REPO_DIR/modules/Maintenance.sh" > "$TMPDIR/m2.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on conn_fail"; exit 1; }

    # 3. innodb_file_per_table=OFF warning and clean run
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_FILE_PER_TABLE=0 "$REPO_DIR/modules/Maintenance.sh" > "$TMPDIR/m3.out" 2>&1
    grep -q "innodb_file_per_table is OFF" "$TMPDIR/m3.out" || { echo "Missing innodb_file_per_table warning"; exit 1; }
    grep -q "logs_no_pk" "$TMPDIR/m3.out" || { echo "Missing PK report"; exit 1; }
)

echo "test_maintenance: PASS"
