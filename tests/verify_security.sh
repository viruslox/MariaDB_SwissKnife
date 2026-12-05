#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

MOCK_BIN="$TMPDIR/bin"
mkdir -p "$MOCK_BIN" "$TMPDIR/audits"

cat > "$MOCK_BIN/mariadb" <<'MOCK'
#!/bin/bash
# Enforce --defaults-extra-file and forbid CLI -p password flag
[[ "${1:-}" == --defaults-extra-file=* ]] || { echo "Missing --defaults-extra-file" >&2; exit 99; }
for arg in "$@"; do
    [[ "$arg" != -p* ]] || { echo "Password leaked on CLI!" >&2; exit 98; }
done

SQL=""
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "-e" ]]; then SQL="$2"; shift 2; else shift; fi
done

case "${MOCK_MODE:-normal}" in
    conn_fail)
        echo "ERROR 2002: Can't connect" >&2
        exit 1
        ;;
    no_admin)
        if [[ "$SQL" == *"mysql.user"* ]]; then
            echo "ERROR 1142: SELECT command denied" >&2
            exit 1
        fi
        exit 0
        ;;
    sql_error)
        if [[ "$SQL" == "SELECT 1" || "$SQL" == "SELECT 1 FROM mysql.user LIMIT 1" ]]; then exit 0; fi
        if [[ "$SQL" == "SELECT VERSION()" ]]; then echo "8.0.36"; exit 0; fi
        if [[ "$SQL" == *"information_schema.COLUMNS"* ]]; then
            printf 'user\nhost\nauthentication_string\nplugin\naccount_locked\n'
            exit 0
        fi
        if [[ "$SQL" == *"FROM mysql.user WHERE"* ]]; then
            echo "ERROR 1054: Simulated SQL failure" >&2
            exit 1
        fi
        exit 0
        ;;
esac

if [[ "$SQL" == "SELECT 1" || "$SQL" == "SELECT 1 FROM mysql.user LIMIT 1" ]]; then
    exit 0
elif [[ "$SQL" == "SELECT VERSION()" ]]; then
    [[ "${MOCK_FLAVOR:-mariadb}" == "mysql8" ]] && echo "8.0.36" || echo "10.11.6-MariaDB"
elif [[ "$SQL" == *"information_schema.COLUMNS"* ]]; then
    if [[ "${MOCK_FLAVOR:-mariadb}" == "mysql8" ]]; then
        printf 'user\nhost\nauthentication_string\nplugin\naccount_locked\nsuper_priv\ngrant_priv\n'
    else
        printf 'user\nhost\npassword\nauthentication_string\nplugin\naccount_locked\nis_role\nsuper_priv\ngrant_priv\n'
    fi
elif [[ "$SQL" == *"FROM mysql.user WHERE"* ]]; then
    if [[ "${MOCK_FLAVOR:-mariadb}" == "mysql8" && "$SQL" == *"Password"* ]]; then
        echo "ERROR 1054: Unknown column 'Password'" >&2
        exit 1
    fi
    if [[ "$SQL" == *"COALESCE(Password"* && "$SQL" == *" OR "* ]]; then
        echo "MOCK ERR: must use AND between Password and authentication_string" >&2
        exit 1
    fi
    exit 0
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
AUDIT_DIR=$(printf '%q' "$TMPDIR/audits")
EOF

(
    cd /tmp
    export SUITE_DIR="$TMPDIR"

    # 1. MariaDB 10.11 schema (Password + authentication_string + is_role + account_locked)
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_FLAVOR="mariadb" "$REPO_DIR/modules/Security.sh" > "$TMPDIR/sec1.out" 2>&1

    # 2. MySQL 8.0 schema (no Password column)
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_FLAVOR="mysql8" "$REPO_DIR/modules/Security.sh" > "$TMPDIR/sec2.out" 2>&1

    # 3. Connection failure vs missing admin privilege distinction
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_MODE="conn_fail" "$REPO_DIR/modules/Security.sh" > "$TMPDIR/sec3.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on conn_fail"; exit 1; }
    grep -q "Failed to connect" "$TMPDIR/sec3.out" || { echo "Conn fail misreported"; cat "$TMPDIR/sec3.out"; exit 1; }

    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_MODE="no_admin" "$REPO_DIR/modules/Security.sh" > "$TMPDIR/sec4.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on no_admin"; exit 1; }
    grep -q "permission to read 'mysql.user'" "$TMPDIR/sec4.out" || { echo "No-admin message missing"; exit 1; }

    # 4. SQL error must produce STATUS: ERROR and exit 1 (NEVER STATUS: PASS)
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_MODE="sql_error" "$REPO_DIR/modules/Security.sh" > "$TMPDIR/sec5.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on SQL error"; exit 1; }
)

LATEST_REPORT="$(ls -1t "$TMPDIR/audits"/Security_Report_*.txt | head -n 1)"
[[ "$(stat -c '%a' "$LATEST_REPORT")" == "600" ]] || { echo "Audit report permissions != 600"; exit 1; }
grep -q "STATUS: ERROR" "$LATEST_REPORT" || { echo "Expected STATUS: ERROR in report"; cat "$LATEST_REPORT"; exit 1; }

echo "verify_security: PASS"
