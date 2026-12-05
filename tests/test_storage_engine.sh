#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

MOCK_BIN="$TMPDIR/bin"
mkdir -p "$MOCK_BIN" "$TMPDIR/backups"

cat > "$MOCK_BIN/mariadb" <<'MOCK'
#!/bin/bash
[[ "${1:-}" == --defaults-extra-file=* ]] || exit 99
SQL=""
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "-e" ]]; then SQL="$2"; shift 2; else shift; fi
done
if [[ "$SQL" == "SELECT 1" ]]; then
    exit 0
elif [[ "$SQL" == "SHOW ENGINES" ]]; then
    printf 'InnoDB\tDEFAULT\tSupports transactions\tYES\tYES\tYES\n'
    printf 'Aria\tYES\tCrash-safe tables\tNO\tNO\tNO\n'
    printf 'MyISAM\tYES\tNon-transactional\tNO\tNO\tNO\n'
elif [[ "$SQL" == *"FOREIGN KEY"* ]]; then
    echo "3"
elif [[ "$SQL" == *"SELECT TABLE_NAME, COALESCE(ENGINE"* ]]; then
    printf 'already_innodb\tInnoDB\n'
    printf 'legacy_myisam\tMyISAM\n'
    printf 'broken_tbl\tMyISAM\n'
elif [[ "$SQL" == "ALTER TABLE"* ]]; then
    echo "CALLED_ALTER: $SQL" >> "${MOCK_LOG:-/dev/null}"
    if [[ "$SQL" == *"broken_tbl"* && "${MOCK_ALTER_FAIL:-0}" == "1" ]]; then
        echo "ERROR 1217: Foreign key error" >&2
        exit 1
    fi
fi
MOCK

cat > "$MOCK_BIN/mariadb-dump" <<'MOCK'
#!/bin/bash
[[ "${1:-}" == --defaults-extra-file=* ]] || exit 99
if [[ "${MOCK_DUMP_FAIL:-0}" == "1" ]]; then
    echo "mysqldump: disk full" >&2
    exit 2
fi
echo "-- Mock pre-migration dump"
MOCK

cat > "$MOCK_BIN/mariadb-check" <<'MOCK'
#!/bin/bash
echo "CALLED_CHECK: $*" >> "${MOCK_LOG:-/dev/null}"
echo "appdb.legacy_myisam OK"
MOCK

chmod +x "$MOCK_BIN/mariadb" "$MOCK_BIN/mariadb-dump" "$MOCK_BIN/mariadb-check"

TEST_CNF="$TMPDIR/.mariadb-client.cnf"
TEST_CONF="$TMPDIR/MariaDB_SwissKnife.conf"
printf '[client]\nuser="u"\npassword="p"\nhost="localhost"\nport="3306"\n' > "$TEST_CNF"
chmod 600 "$TEST_CNF"

cat > "$TEST_CONF" <<EOF
CLIENT_CNF=$(printf '%q' "$TEST_CNF")
DATABASE='appdb'
MYSQLCONNECT=$(printf '%q' "$MOCK_BIN/mariadb")
MYSQLDUMP=$(printf '%q' "$MOCK_BIN/mariadb-dump")
MYSQLCHECK=$(printf '%q' "$MOCK_BIN/mariadb-check")
BACKUP_DIR=$(printf '%q' "$TMPDIR/backups")
EOF

MOCK_LOG="$TMPDIR/calls.log"

(
    cd /tmp
    export SUITE_DIR="$TMPDIR"

    # 1. Invalid engine rejected
    set +e
    printf 'InvalidEngine\n' | MARIADB_SWISSKNIFE_CONF="$TEST_CONF" "$REPO_DIR/modules/StorageEngine.sh" > "$TMPDIR/s1.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on invalid engine"; exit 1; }

    # 2. Non-transactional engine (Aria) warns about FKs and aborts on 'n'
    printf 'Aria\nn\n' | MARIADB_SWISSKNIFE_CONF="$TEST_CONF" "$REPO_DIR/modules/StorageEngine.sh" > "$TMPDIR/s2.out" 2>&1
    grep -q "Migration aborted by user" "$TMPDIR/s2.out" || { echo "Expected abort on Aria confirmation"; exit 1; }

    # 3. Pre-migration dump failure aborts BEFORE altering any table
    : > "$MOCK_LOG"
    set +e
    printf '\n' | MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_DUMP_FAIL=1 MOCK_LOG="$MOCK_LOG" "$REPO_DIR/modules/StorageEngine.sh" > "$TMPDIR/s3.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on dump failure"; exit 1; }
    ! grep -q "CALLED_ALTER" "$MOCK_LOG" || { echo "ALTER TABLE ran despite dump failure!"; exit 1; }

    # 4. Default InnoDB skips already_innodb, alters MyISAM tables, runs --analyze
    : > "$MOCK_LOG"
    printf '\n' | MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_LOG="$MOCK_LOG" "$REPO_DIR/modules/StorageEngine.sh" > "$TMPDIR/s4.out" 2>&1
    ! grep -q "already_innodb" "$MOCK_LOG" || { echo "already_innodb should be skipped"; exit 1; }
    grep -q "legacy_myisam" "$MOCK_LOG" || { echo "legacy_myisam should be altered"; exit 1; }
    grep -q "CALLED_CHECK:.*--analyze" "$MOCK_LOG" || { echo "Expected --analyze call"; exit 1; }

    # 5. ALTER failure reports real non-zero exit code (not 0)
    set +e
    printf '\n' | MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_ALTER_FAIL=1 "$REPO_DIR/modules/StorageEngine.sh" > "$TMPDIR/s5.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on ALTER failure"; exit 1; }
    grep -q "exit code: 1" "$TMPDIR/s5.out" || { echo "Expected real exit code 1"; cat "$TMPDIR/s5.out"; exit 1; }
)

echo "test_storage_engine: PASS"
