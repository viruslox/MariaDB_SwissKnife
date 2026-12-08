#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

export VLX_CONF_HOME="$TMPDIR/vlx_conf"
export VLX_DATA_HOME="$TMPDIR/vlx_data"

MOCK_BIN="$TMPDIR/bin"
mkdir -p "$MOCK_BIN" "$TMPDIR/backups" "$TMPDIR/audits" "$TMPDIR/logs"

cat > "$MOCK_BIN/mariadb" <<'MOCK'
#!/bin/bash
[[ "${1:-}" == --defaults-file=* ]] || { echo "Expected --defaults-file" >&2; exit 99; }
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
elif [[ "$SQL" == "SHOW DATABASES" ]]; then
    if [[ "${MOCK_MODE:-normal}" == "show_restricted" ]]; then
        echo "ERROR 1227: Access denied" >&2
        exit 1
    fi
    printf 'information_schema\nperformance_schema\nsys\nmysql\nappdb\nfaildb\n'
fi
MOCK

cat > "$MOCK_BIN/mariadb-dump" <<'MOCK'
#!/bin/bash
[[ "${1:-}" == --defaults-file=* ]] || { echo "Expected --defaults-file" >&2; exit 99; }
echo "DUMP_ARGS: $*" >> "${MOCK_LOG:-/dev/null}"
DB="${*: -1}"
if [[ "${MOCK_DUMP_FAIL_DB:-}" == "$DB" ]]; then
    echo "mysqldump: Got error 1044 for $DB" >&2
    exit 2
fi
echo "-- Mock SQL dump for $DB"
MOCK

chmod +x "$MOCK_BIN/mariadb" "$MOCK_BIN/mariadb-dump"

TEST_CNF="$TMPDIR/.mariadb-client.cnf"
TEST_CONF="$TMPDIR/MariaDB_SwissKnife.conf"
printf '[client]\nuser="u"\npassword="p"\nhost="localhost"\nport="3306"\n' > "$TEST_CNF"
chmod 600 "$TEST_CNF"

cat > "$TEST_CONF" <<EOF
CLIENT_CNF=$(printf '%q' "$TEST_CNF")
DATABASE='appdb'
MYSQLCONNECT=$(printf '%q' "$MOCK_BIN/mariadb")
MYSQLDUMP=$(printf '%q' "$MOCK_BIN/mariadb-dump")
BACKUP_DIR=$(printf '%q' "$TMPDIR/backups")
DB_DUMP_MIN=3
DB_DUMP_EXPIRE=30
AUDIT_DIR=$(printf '%q' "$TMPDIR/audits")
LOG_DIR=$(printf '%q' "$TMPDIR/logs")
EOF
chmod 600 "$TEST_CONF"

# Seed mixed legacy 4-digit HHMM and 6-digit HHMMSS backups from 2020 (>30 days):
# On 20200105, 020030 MUST sort newer than legacy 0200!
touch_old() { echo "old" > "$TMPDIR/backups/$1"; }
touch_old "20200101_0200_appdb.sql.gz"
touch_old "20200104_0200_appdb.sql.gz"
touch_old "20200105_0200_appdb.sql.gz"
touch_old "20200105_020030_appdb.sql.gz"
touch_old "20200101_020000_faildb.sql.gz"
touch_old "20200102_020000_faildb.sql.gz"
touch_old "20200103_020000_faildb.sql.gz"
touch_old "20200104_020000_faildb.sql.gz"

MOCK_LOG="$TMPDIR/dump.log"
: > "$MOCK_LOG"

# 0. Verify --help exits 0 without running dumps, and unknown flags exit 1
"$REPO_DIR/modules/Backup.sh" --help | grep -q "Usage: Backup.sh"
set +e
"$REPO_DIR/modules/Backup.sh" --bad-opt >/dev/null 2>&1
RC=$?
set -e
[[ "$RC" -eq 1 ]] || { echo "Backup.sh should reject unknown flag"; exit 1; }

# 0b. Verify --dry-run and --db create/delete no files
: > "$MOCK_LOG"
(
    cd /tmp
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_LOG="$MOCK_LOG" \
        "$REPO_DIR/modules/Backup.sh" --db appdb --dry-run > "$TMPDIR/bkp_dry.out" 2>&1
)
! grep -q "DUMP_ARGS:" "$MOCK_LOG" || { echo "Dry-run must not call mysqldump"; exit 1; }
[[ -f "$TMPDIR/backups/20200101_0200_appdb.sql.gz" ]] || { echo "Dry-run must not delete old backups"; exit 1; }
grep -q "\[DRY-RUN\]: Would dump 'appdb'" "$TMPDIR/bkp_dry.out" || { echo "Missing dry-run dump message"; exit 1; }
grep -q "\[DRY-RUN\]: Would delete expired backup for 'appdb': 20200104_0200_appdb.sql.gz" "$TMPDIR/bkp_dry.out" || { echo "Dry-run should account for planned dump in retention prediction"; cat "$TMPDIR/bkp_dry.out"; exit 1; }

# 1. Run from /tmp (cron simulation): verifies --events, skips 'mysql', per-DB retention, HHMM vs HHMMSS ordering, failed-DB protection
(
    cd /tmp
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_DUMP_FAIL_DB="faildb" MOCK_LOG="$MOCK_LOG" \
        "$REPO_DIR/modules/Backup.sh" > "$TMPDIR/bkp.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on failed DB, got $RC"; cat "$TMPDIR/bkp.out"; exit 1; }
)

# Verify --events passed and 'mysql' skipped by default
grep -q -- "--events" "$MOCK_LOG" || { echo "Missing --events flag in mysqldump"; cat "$MOCK_LOG"; exit 1; }
! grep -q -- "--databases -- mysql" "$MOCK_LOG" || { echo "System 'mysql' schema should be skipped by default"; exit 1; }

# Verify appdb kept 3 newest: today + 20200105_020030 + 20200105_0200 (and deleted 20200104 & 20200101)
APPDB_CNT="$(find "$TMPDIR/backups" -maxdepth 1 -name '*_appdb.sql*' | wc -l)"
[[ "$APPDB_CNT" -eq 3 ]] || { echo "Expected 3 appdb backups, got $APPDB_CNT"; ls -la "$TMPDIR/backups"; exit 1; }
[[ -f "$TMPDIR/backups/20200105_020030_appdb.sql.gz" ]] || { echo "20200105_020030 should be preserved over older HHMM!"; ls -la "$TMPDIR/backups"; exit 1; }
[[ ! -f "$TMPDIR/backups/20200104_0200_appdb.sql.gz" ]] || { echo "20200104_0200 should have been deleted"; exit 1; }

# Verify faildb kept all 4 old backups and left no .tmp files
FAILDB_CNT="$(find "$TMPDIR/backups" -maxdepth 1 -name '*_faildb.sql*' | wc -l)"
[[ "$FAILDB_CNT" -eq 4 ]] || { echo "Expected 4 faildb backups preserved, got $FAILDB_CNT"; exit 1; }
[[ "$(find "$TMPDIR/backups" -name '*.tmp' | wc -l)" -eq 0 ]] || { echo "Orphan .tmp file left behind"; exit 1; }

# Verify persistent module log written WITH error details from mysqldump
[[ -s "$TMPDIR/logs/backup.log" ]] || { echo "backup.log not written"; exit 1; }
grep -q "Got error 1044 for faildb" "$TMPDIR/logs/backup.log" || { echo "mysqldump stderr missing in backup.log"; cat "$TMPDIR/logs/backup.log"; exit 1; }

# 2. Verify SHOW DATABASES fallback to configured DATABASE
: > "$MOCK_LOG"
(
    cd /tmp
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_MODE="show_restricted" MOCK_LOG="$MOCK_LOG" \
        "$REPO_DIR/modules/Backup.sh" > "$TMPDIR/bkp_fb.out" 2>&1
)
grep -q -- "--databases -- appdb" "$MOCK_LOG" || { echo "Expected fallback dump of appdb"; cat "$MOCK_LOG"; exit 1; }

# 3. Verify connection failure exits non-zero
(
    cd /tmp
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_MODE="conn_fail" \
        "$REPO_DIR/modules/Backup.sh" > "$TMPDIR/bkp2.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on conn_fail, got $RC"; exit 1; }
)

echo "test_backup: PASS"
