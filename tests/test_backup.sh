#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

MOCK_BIN="$TMPDIR/bin"
mkdir -p "$MOCK_BIN" "$TMPDIR/backups" "$TMPDIR/audits"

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
elif [[ "$SQL" == "SHOW DATABASES" ]]; then
    printf 'information_schema\nperformance_schema\nsys\nappdb\nfaildb\n'
fi
MOCK

cat > "$MOCK_BIN/mariadb-dump" <<'MOCK'
#!/bin/bash
[[ "${1:-}" == --defaults-extra-file=* ]] || exit 99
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
EOF

# Seed 5 old (>30 days) backups for both databases
for d in 20200101 20200102 20200103 20200104 20200105; do
    echo "old" > "$TMPDIR/backups/${d}_020000_appdb.sql.gz"
    echo "old" > "$TMPDIR/backups/${d}_020000_faildb.sql.gz"
done

# Run from /tmp to verify cron-safe path resolution
(
    cd /tmp
    set +e
    SUITE_DIR="$TMPDIR" MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_DUMP_FAIL_DB="faildb" "$REPO_DIR/modules/Backup.sh" > "$TMPDIR/bkp.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on failed DB, got $RC"; cat "$TMPDIR/bkp.out"; exit 1; }
)

# appdb: 5 old + 1 new = 6 -> DB_DUMP_MIN=3 keeps exactly 3 newest
APPDB_CNT="$(find "$TMPDIR/backups" -name '*_appdb.sql*' | wc -l)"
[[ "$APPDB_CNT" -eq 3 ]] || { echo "Expected 3 appdb backups, got $APPDB_CNT"; ls -la "$TMPDIR/backups"; exit 1; }

# faildb: failed today -> retention skipped -> all 5 old backups preserved, no broken new file
FAILDB_CNT="$(find "$TMPDIR/backups" -name '*_faildb.sql*' | wc -l)"
[[ "$FAILDB_CNT" -eq 5 ]] || { echo "Expected 5 faildb backups preserved, got $FAILDB_CNT"; ls -la "$TMPDIR/backups"; exit 1; }

# Verify connection failure exits non-zero
(
    cd /tmp
    set +e
    SUITE_DIR="$TMPDIR" MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_MODE="conn_fail" "$REPO_DIR/modules/Backup.sh" > "$TMPDIR/bkp2.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on conn_fail, got $RC"; exit 1; }
)

echo "test_backup: PASS"
