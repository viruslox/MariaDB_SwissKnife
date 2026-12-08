#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

MOCK_BIN="$TMPDIR/bin"
mkdir -p "$MOCK_BIN" "$TMPDIR/backups" "$TMPDIR/logs"

cat > "$MOCK_BIN/mariadb" <<'MOCK'
#!/bin/bash
[[ "${1:-}" == --defaults-file=* ]] || { echo "Expected --defaults-file" >&2; exit 99; }
SQL=""
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "-e" ]]; then SQL="$2"; shift 2; else shift; fi
done
if [[ "$SQL" == "SELECT 1" ]]; then
    exit 0
elif [[ "$SQL" == *"information_schema.ENGINES"* ]]; then
    printf 'InnoDB\tDEFAULT\tYES\n'
    printf 'Aria\tYES\tNO\n'
    printf 'MyISAM\tYES\tNO\n'
elif [[ "$SQL" == *"KEY_COLUMN_USAGE"* ]]; then
    echo "3"
elif [[ "$SQL" == *"SELECT TABLE_NAME, COALESCE(ENGINE"* ]]; then
    if [[ "${MOCK_EMPTY_DB:-0}" == "1" ]]; then
        exit 0
    fi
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
[[ "${1:-}" == --defaults-file=* ]] || { echo "Expected --defaults-file" >&2; exit 99; }
echo "CALLED_DUMP: $*" >> "${MOCK_LOG:-/dev/null}"
if [[ "${MOCK_DUMP_FAIL:-0}" == "1" ]]; then
    echo "mysqldump: disk full" >&2
    exit 2
fi
echo "-- Mock pre-migration dump"
MOCK

cat > "$MOCK_BIN/mariadb-check" <<'MOCK'
#!/bin/bash
[[ "${1:-}" == --defaults-file=* ]] || { echo "Expected --defaults-file" >&2; exit 99; }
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
LOG_DIR=$(printf '%q' "$TMPDIR/logs")
EOF
chmod 600 "$TEST_CONF"

MOCK_LOG="$TMPDIR/calls.log"

(
    cd /tmp
    export VLX_CONF_HOME="$TMPDIR/vlx_conf"
    export VLX_DATA_HOME="$TMPDIR/vlx_data"

    # 1. Invalid engine (and unsafe subscript characters) rejected via --engine
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" "$REPO_DIR/modules/StorageEngine.sh" --engine InvalidEngine > "$TMPDIR/s1.out" 2>&1
    RC=$?
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" "$REPO_DIR/modules/StorageEngine.sh" --engine 'a]$(id)' > "$TMPDIR/s1b.out" 2>&1
    RC2=$?
    set -e
    [[ "$RC" -eq 1 && "$RC2" -eq 1 ]] || { echo "Expected exit 1 on invalid/unsafe engine (got $RC, $RC2)"; exit 1; }

    # 2. Non-transactional engine (Aria) warns about local/cross-DB FKs and aborts on 'n'
    printf 'Aria\nn\n' | MARIADB_SWISSKNIFE_CONF="$TEST_CONF" "$REPO_DIR/modules/StorageEngine.sh" > "$TMPDIR/s2.out" 2>&1
    grep -q "cross-database FKs" "$TMPDIR/s2.out" || { echo "Missing FK warning"; cat "$TMPDIR/s2.out"; exit 1; }
    grep -q "Migration aborted by user" "$TMPDIR/s2.out" || { echo "Expected abort on Aria confirmation"; exit 1; }

    # 3. Empty DB prints clear message WITHOUT asking confirmation even for Aria!
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_EMPTY_DB=1 \
        "$REPO_DIR/modules/StorageEngine.sh" --engine Aria < /dev/null > "$TMPDIR/s_empty.out" 2>&1
    grep -q "No base tables found" "$TMPDIR/s_empty.out" || { echo "Expected clear empty-DB message"; cat "$TMPDIR/s_empty.out"; exit 1; }

    # 4. DRY_RUN=true env var works (case-insensitive) and does not dump or alter
    : > "$MOCK_LOG"
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_LOG="$MOCK_LOG" DRY_RUN=TRUE \
        "$REPO_DIR/modules/StorageEngine.sh" --engine InnoDB > "$TMPDIR/s_dry.out" 2>&1
    ! grep -q "CALLED_DUMP\|CALLED_ALTER" "$MOCK_LOG" || { echo "Dry-run must not dump or alter"; exit 1; }

    # 5. Pre-migration dump failure aborts BEFORE altering any table
    : > "$MOCK_LOG"
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_DUMP_FAIL=1 MOCK_LOG="$MOCK_LOG" \
        "$REPO_DIR/modules/StorageEngine.sh" --engine InnoDB > "$TMPDIR/s3.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on dump failure"; exit 1; }
    ! grep -q "CALLED_ALTER" "$MOCK_LOG" || { echo "ALTER TABLE ran despite dump failure!"; exit 1; }

    # 6. InnoDB migration from MyISAM uses --lock-tables + --events, saves dump in pre_migration/, skips already_innodb, runs --analyze
    : > "$MOCK_LOG"
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_LOG="$MOCK_LOG" \
        "$REPO_DIR/modules/StorageEngine.sh" --engine InnoDB > "$TMPDIR/s4.out" 2>&1
    grep -q "CALLED_DUMP:.*--lock-tables.*--events" "$MOCK_LOG" || { echo "Expected --lock-tables and --events for MyISAM source"; cat "$MOCK_LOG"; exit 1; }
    ! grep -q "already_innodb" "$MOCK_LOG" || { echo "already_innodb should be skipped"; exit 1; }
    grep -q "legacy_myisam" "$MOCK_LOG" || { echo "legacy_myisam should be altered"; exit 1; }
    grep -q "CALLED_CHECK:.*--analyze" "$MOCK_LOG" || { echo "Expected --analyze call"; exit 1; }
    [[ "$(find "$TMPDIR/backups/pre_migration" -name '*_appdb_pre_migration.sql*' | wc -l)" -ge 1 ]] || { echo "Pre-migration dump not saved in backups/pre_migration/"; exit 1; }

    # 7. ALTER failure reports real non-zero exit code (not 0)
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_ALTER_FAIL=1 \
        "$REPO_DIR/modules/StorageEngine.sh" --engine InnoDB > "$TMPDIR/s5.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on ALTER failure"; exit 1; }
    grep -q "exit code: 1" "$TMPDIR/s5.out" || { echo "Expected real exit code 1"; cat "$TMPDIR/s5.out"; exit 1; }

    # 8. Non-interactive (/dev/null) without --engine or without --yes for Aria must exit 1 (never silent exit 0 in cron)
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" "$REPO_DIR/modules/StorageEngine.sh" </dev/null >"$TMPDIR/s_notty1.out" 2>&1
    RC_NT1=$?
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" "$REPO_DIR/modules/StorageEngine.sh" --engine Aria </dev/null >"$TMPDIR/s_notty2.out" 2>&1
    RC_NT2=$?
    set -e
    [[ "$RC_NT1" -eq 1 && "$RC_NT2" -eq 1 ]] || { echo "Expected exit 1 on non-TTY missing engine/yes (got $RC_NT1, $RC_NT2)"; exit 1; }
)

[[ -s "$TMPDIR/logs/storage_engine.log" ]] || { echo "storage_engine.log not written"; exit 1; }
echo "test_storage_engine: PASS"
