#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

MOCK_BIN="$TMPDIR/bin"
mkdir -p "$MOCK_BIN" "$TMPDIR/audits" "$TMPDIR/logs"

cat > "$MOCK_BIN/mariadb" <<'MOCK'
#!/bin/bash
# Enforce --defaults-file and forbid CLI -p password flag
[[ "${1:-}" == --defaults-file=* ]] || { echo "Missing --defaults-file" >&2; exit 99; }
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
        if [[ "$SQL" == *"information_schema.TABLES"* ]]; then exit 0; fi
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

if [[ "$SQL" == "SELECT 1" || "$SQL" == "SELECT 1 FROM mysql.user LIMIT 1" || "$SQL" == "SELECT 1 FROM mysql.global_priv LIMIT 1" || "$SQL" == "SELECT 1 FROM mysql.global_grants LIMIT 1" ]]; then
    exit 0
elif [[ "$SQL" == "SELECT VERSION()" ]]; then
    [[ "${MOCK_FLAVOR:-mariadb}" == "mysql8" ]] && echo "8.0.36" || echo "10.11.6-MariaDB"
elif [[ "$SQL" == *"TABLE_NAME = 'global_priv'"* ]]; then
    [[ "${MOCK_FLAVOR:-mariadb}" == "mariadb" ]] && echo "1"
    exit 0
elif [[ "$SQL" == *"TABLE_NAME = 'global_grants'"* ]]; then
    [[ "${MOCK_FLAVOR:-mariadb}" == "mysql8" ]] && echo "1"
    exit 0
elif [[ "$SQL" == *"information_schema.COLUMNS"* ]]; then
    if [[ "${MOCK_FLAVOR:-mariadb}" == "mysql8" ]]; then
        printf 'user\nhost\nauthentication_string\nplugin\naccount_locked\nsuper_priv\ngrant_priv\n'
    else
        printf 'user\nhost\npassword\nauthentication_string\nplugin\naccount_locked\nis_role\nsuper_priv\ngrant_priv\n'
    fi
elif [[ "$SQL" == *"SHOW VARIABLES LIKE 'have_ssl'"* ]]; then
    printf 'have_ssl\t%s\n' "${MOCK_SSL:-YES}"
elif [[ "$SQL" == *"SHOW VARIABLES LIKE 'require_secure_transport'"* ]]; then
    printf 'require_secure_transport\t%s\n' "${MOCK_REQ_TLS:-ON}"
elif [[ "$SQL" == *"SHOW VARIABLES LIKE 'local_infile'"* ]]; then
    printf 'local_infile\t%s\n' "${MOCK_LOCAL_INFILE:-OFF}"
elif [[ "$SQL" == *"SHOW VARIABLES LIKE 'bind_address'"* ]]; then
    printf 'bind_address\t%s\n' "${MOCK_BIND:-127.0.0.1}"
elif [[ "$SQL" == *"FROM mysql.global_priv"* ]]; then
    if [[ "${MOCK_FINDING:-0}" == "1" ]]; then
        printf '+------+-----------+-----------------------+------------+\n| User | Host      | Plugin                | Alt_Plugin |\n+------+-----------+-----------------------+------------+\n| dev  | localhost | unix_socket           | mysql_native_password |\n+------+-----------+-----------------------+------------+\n'
    fi
    exit 0
elif [[ "$SQL" == *"FROM mysql.global_grants"* ]]; then
    if [[ "${MOCK_FINDING:-0}" == "1" ]]; then
        printf '+------+------+-------------+\n| USER | HOST | PRIV        |\n+------+------+-------------+\n| ops  | %%    | SYSTEM_USER |\n+------+------+-------------+\n'
    fi
    exit 0
elif [[ "$SQL" == *"FROM mysql.user WHERE"* ]]; then
    if [[ "${MOCK_FLAVOR:-mariadb}" == "mysql8" && "$SQL" == *"Password"* ]]; then
        echo "ERROR 1054: Unknown column 'Password'" >&2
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
LOG_DIR=$(printf '%q' "$TMPDIR/logs")
EOF

(
    cd /tmp
    export SUITE_DIR="$TMPDIR"

    # 1. Clean MariaDB 10.11 run (uses mysql.global_priv, all server hardening PASS)
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_FLAVOR="mariadb" \
        "$REPO_DIR/modules/Security.sh" --strict > "$TMPDIR/sec1.out" 2>&1

    # 2. Clean MySQL 8.0 run (uses mysql.user + mysql.global_grants)
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_FLAVOR="mysql8" \
        "$REPO_DIR/modules/Security.sh" --strict > "$TMPDIR/sec2.out" 2>&1

    # 3. Real findings detected + --strict exits 2 (MariaDB dual-auth + server hardening findings)
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_FLAVOR="mariadb" MOCK_FINDING=1 MOCK_LOCAL_INFILE=ON MOCK_BIND=0.0.0.0 \
        "$REPO_DIR/modules/Security.sh" --strict > "$TMPDIR/sec_find.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 2 ]] || { echo "Expected exit 2 in --strict mode on findings, got $RC"; cat "$TMPDIR/sec_find.out"; exit 1; }
    FIND_REPORT="$(ls -1t "$TMPDIR/audits"/Security_Report_*.txt | head -n 1)"
    grep -q "STATUS: FAILED - Found active users with empty passwords" "$FIND_REPORT" || { echo "Missing empty-pwd finding"; cat "$FIND_REPORT"; exit 1; }
    grep -q "local_infile is enabled" "$FIND_REPORT" || { echo "Missing local_infile finding"; exit 1; }
    grep -q "bind_address=0.0.0.0" "$FIND_REPORT" || { echo "Missing bind_address finding"; exit 1; }

    # 4. MySQL 8 dynamic privilege finding detected
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_FLAVOR="mysql8" MOCK_FINDING=1 \
        "$REPO_DIR/modules/Security.sh" --strict > "$TMPDIR/sec_m8_find.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 2 ]] || { echo "Expected exit 2 on MySQL 8 dynamic priv finding, got $RC"; exit 1; }

    # 5. Connection failure vs missing admin privilege distinction
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_MODE="conn_fail" "$REPO_DIR/modules/Security.sh" > "$TMPDIR/sec3.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on conn_fail"; exit 1; }
    grep -q "Failed to connect" "$TMPDIR/sec3.out" || { echo "Conn fail misreported"; exit 1; }

    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_MODE="no_admin" "$REPO_DIR/modules/Security.sh" > "$TMPDIR/sec4.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on no_admin"; exit 1; }
    grep -q "permission to read 'mysql.user'" "$TMPDIR/sec4.out" || { echo "No-admin message missing"; exit 1; }

    # 6. SQL error must produce STATUS: ERROR and exit 1 (NEVER STATUS: PASS)
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_MODE="sql_error" "$REPO_DIR/modules/Security.sh" > "$TMPDIR/sec5.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on SQL error"; exit 1; }
)

LATEST_REPORT="$(ls -1t "$TMPDIR/audits"/Security_Report_*.txt | head -n 1)"
[[ "$(stat -c '%a' "$LATEST_REPORT")" == "600" ]] || { echo "Audit report permissions != 600"; exit 1; }
grep -q "STATUS: ERROR" "$LATEST_REPORT" || { echo "Expected STATUS: ERROR in report"; cat "$LATEST_REPORT"; exit 1; }
[[ -s "$TMPDIR/logs/security.log" ]] || { echo "security.log not written"; exit 1; }

echo "verify_security: PASS"
