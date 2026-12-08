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
    var_error)
        if [[ "$SQL" == "SELECT 1" || "$SQL" == "SELECT 1 FROM mysql.user LIMIT 1" ]]; then exit 0; fi
        if [[ "$SQL" == "SELECT VERSION()" ]]; then echo "10.11.6-MariaDB"; exit 0; fi
        if [[ "$SQL" == *"information_schema.TABLES"* ]]; then exit 0; fi
        if [[ "$SQL" == *"information_schema.COLUMNS"* ]]; then
            printf 'user\nhost\npassword\nauthentication_string\nplugin\naccount_locked\nis_role\n'
            exit 0
        fi
        if [[ "$SQL" == SHOW\ VARIABLES* ]]; then
            echo "ERROR 2013: Lost connection during query" >&2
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
elif [[ "$SQL" == *"Variable_name = 'have_ssl'"* ]]; then
    printf 'have_ssl\t%s\n' "${MOCK_SSL:-YES}"
elif [[ "$SQL" == *"Variable_name = 'require_secure_transport'"* ]]; then
    printf 'require_secure_transport\t%s\n' "${MOCK_REQ_TLS:-ON}"
elif [[ "$SQL" == *"Variable_name = 'local_infile'"* ]]; then
    printf 'local_infile\t%s\n' "${MOCK_LOCAL_INFILE:-OFF}"
elif [[ "$SQL" == *"Variable_name = 'bind_address'"* ]]; then
    if [[ "${MOCK_BIND_EMPTY:-0}" == "1" ]]; then
        printf 'bind_address\t\n'
    else
        printf 'bind_address\t%s\n' "${MOCK_BIND:-127.0.0.1}"
    fi
elif [[ "$SQL" == *"Variable_name = 'skip_networking'"* ]]; then
    printf 'skip_networking\t%s\n' "${MOCK_SKIP_NET:-OFF}"
elif [[ "$SQL" == *"FROM mysql.global_priv"* ]]; then
    # Enforce MariaDB 10.4+ JSON boolean 'true' check AND auth_or[1] coverage
    if [[ "$SQL" != *"'true'"* || "$SQL" != *"auth_or[1]"* ]]; then
        echo "MOCK ERR: global_priv query must handle JSON boolean 'true' and auth_or[1]" >&2
        exit 1
    fi
    if [[ "${MOCK_FINDING:-0}" == "1" ]]; then
        printf '+------+-----------+-----------------------+-----------------------+\n| User | Host      | Plugin                | Alt_Plugin            |\n+------+-----------+-----------------------+-----------------------+\n| dev  | localhost | unix_socket           | mysql_native_password |\n+------+-----------+-----------------------+-----------------------+\n'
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
chmod 600 "$TEST_CONF"

(
    cd /tmp
    export VLX_CONF_HOME="$TMPDIR/vlx_conf"
    export VLX_DATA_HOME="$TMPDIR/vlx_data"

    extract_report() {
        sed -n 's/^\[INFO\]: Creating security report: //p' "$1" | tail -n 1
    }

    # 1. Clean MariaDB 10.11 run (uses mysql.global_priv, all server hardening PASS)
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_FLAVOR="mariadb" \
        "$REPO_DIR/modules/Security.sh" --strict > "$TMPDIR/sec1.out" 2>&1

    # 2. Clean MySQL 8.0 run (uses mysql.user + mysql.global_grants)
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_FLAVOR="mysql8" \
        "$REPO_DIR/modules/Security.sh" --strict > "$TMPDIR/sec2.out" 2>&1

    # 2b. skip_networking=ON with wildcard bind_address=* and SSL disabled must PASS (local-socket-only server)
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_FLAVOR="mysql8" MOCK_SKIP_NET="ON" MOCK_BIND="*" MOCK_SSL="DISABLED" \
        "$REPO_DIR/modules/Security.sh" --strict > "$TMPDIR/sec_skipnet.out" 2>&1
    SKIP_REPORT="$(extract_report "$TMPDIR/sec_skipnet.out")"
    grep -q "skip_networking=ON; TCP networking disabled" "$SKIP_REPORT" || { echo "Expected skip_networking PASS"; cat "$SKIP_REPORT"; exit 1; }

    # 3. Real findings detected + STRICT_MODE=true env var exits 2 (dual-auth + comma-separated bind_address!)
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_FLAVOR="mariadb" MOCK_FINDING=1 MOCK_LOCAL_INFILE=ON MOCK_BIND="127.0.0.1, 0.0.0.0" STRICT_MODE=true \
        "$REPO_DIR/modules/Security.sh" > "$TMPDIR/sec_find.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 2 ]] || { echo "Expected exit 2 with STRICT_MODE=true on findings, got $RC"; cat "$TMPDIR/sec_find.out"; exit 1; }
    FIND_REPORT="$(extract_report "$TMPDIR/sec_find.out")"
    grep -q "STATUS: FAILED - Found active users with empty passwords" "$FIND_REPORT" || { echo "Missing empty-pwd finding"; cat "$FIND_REPORT"; exit 1; }
    grep -q "local_infile is enabled" "$FIND_REPORT" || { echo "Missing local_infile finding"; exit 1; }
    grep -q "bind_address=127.0.0.1, 0.0.0.0" "$FIND_REPORT" || { echo "Missing comma-separated bind_address finding"; cat "$FIND_REPORT"; exit 1; }

    # 3b. SHOW VARIABLES failure must report STATUS: ERROR with real non-zero exit code (never exit code: 0 or false PASS!)
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_MODE="var_error" \
        "$REPO_DIR/modules/Security.sh" > "$TMPDIR/sec_varerr.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on SHOW VARIABLES failure, got $RC"; exit 1; }
    VARERR_REPORT="$(extract_report "$TMPDIR/sec_varerr.out")"
    grep -q "STATUS: ERROR - Failed to query server variable local_infile (exit code: 1)" "$VARERR_REPORT" || { echo "Expected STATUS: ERROR with exit code 1 for local_infile"; cat "$VARERR_REPORT"; exit 1; }
    grep -q "STATUS: ERROR - Failed to query server variable bind_address (exit code: 1)" "$VARERR_REPORT" || { echo "Expected STATUS: ERROR with exit code 1 for bind_address"; cat "$VARERR_REPORT"; exit 1; }

    # 3c. Empty bind_address (MariaDB default) with skip_networking=OFF must report FAILED (not false PASS!)
    set +e
    MARIADB_SWISSKNIFE_CONF="$TEST_CONF" MOCK_FLAVOR="mariadb" MOCK_BIND_EMPTY=1 MOCK_SKIP_NET=OFF \
        "$REPO_DIR/modules/Security.sh" --strict > "$TMPDIR/sec_empty_bind.out" 2>&1
    RC=$?
    set -e
    [[ "$RC" -eq 2 ]] || { echo "Expected exit 2 on empty bind_address with skip_networking=OFF, got $RC"; cat "$TMPDIR/sec_empty_bind.out"; exit 1; }
    EB_REPORT="$(extract_report "$TMPDIR/sec_empty_bind.out")"
    grep -q "bind_address is empty/unspecified" "$EB_REPORT" || { echo "Expected empty bind_address finding"; cat "$EB_REPORT"; exit 1; }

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

LATEST_REPORT="$(sed -n 's/^\[INFO\]: Creating security report: //p' "$TMPDIR/sec5.out" | tail -n 1)"
[[ "$(stat -c '%a' "$LATEST_REPORT")" == "600" ]] || { echo "Audit report permissions != 600"; exit 1; }
grep -q "STATUS: ERROR" "$LATEST_REPORT" || { echo "Expected STATUS: ERROR in report"; cat "$LATEST_REPORT"; exit 1; }
[[ -s "$TMPDIR/logs/security.log" ]] || { echo "security.log not written"; exit 1; }

echo "verify_security: PASS"
