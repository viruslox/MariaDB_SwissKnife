#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

# 1. Verify syntax of entrypoint and all modules
bash -n "$REPO_DIR/MariaDB_SwissKnife.sh" "$REPO_DIR"/modules/*.sh

# 2. Verify CLI help flag on main entrypoint
"$REPO_DIR/MariaDB_SwissKnife.sh" --help | grep -q "Usage: MariaDB_SwissKnife.sh"

# 3. Copy suite to isolated temp dir to test Setup.sh, permissions, and legacy migration
WORK_SUITE="$TMPDIR/suite"
mkdir -p "$WORK_SUITE/modules" "$TMPDIR/bin"
cp "$REPO_DIR/MariaDB_SwissKnife.sh" "$WORK_SUITE/"
cp "$REPO_DIR"/modules/*.sh "$WORK_SUITE/modules/"

cat > "$TMPDIR/bin/mariadb" <<'MOCK'
#!/bin/bash
[[ "${1:-}" == --defaults-extra-file=* ]] || { echo "Missing --defaults-extra-file" >&2; exit 99; }
for arg in "$@"; do
    [[ "$arg" != -p* ]] || { echo "Password passed on CLI" >&2; exit 98; }
done
exit 0
MOCK
cat > "$TMPDIR/bin/mariadb-dump" <<'MOCK'
#!/bin/bash
exit 0
MOCK
cat > "$TMPDIR/bin/mariadb-check" <<'MOCK'
#!/bin/bash
exit 0
MOCK
chmod +x "$TMPDIR/bin/"*

# Test interactive Setup.sh with special characters in password
printf 'admin\np@ss$1`id`"q"\\ end\nmyapp\n127.0.0.1\n3306\n' \
    | PATH="$TMPDIR/bin:$PATH" "$WORK_SUITE/modules/Setup.sh" > "$TMPDIR/setup.out" 2>&1

CONF_PATH="$WORK_SUITE/config/MariaDB_SwissKnife.conf"
CNF_PATH="$WORK_SUITE/config/.mariadb-client.cnf"

[[ -f "$CONF_PATH" && -f "$CNF_PATH" ]] || { echo "Config files not created"; exit 1; }
[[ "$(stat -c '%a' "$CONF_PATH")" == "600" ]] || { echo "Config perms != 600"; exit 1; }
[[ "$(stat -c '%a' "$CNF_PATH")" == "600" ]] || { echo "Client cnf perms != 600"; exit 1; }
grep -q 'password="p@ss\$1`id`\\"q\\"\\\\ end"' "$CNF_PATH" || { echo "Password escaping mismatch"; cat "$CNF_PATH"; exit 1; }

# Verify runtime directories were initialized
for d in config backups audits logs; do
    [[ -d "$WORK_SUITE/$d" ]] || { echo "Missing runtime dir: $d"; exit 1; }
done

# Verify sourcing config works safely under set -euo pipefail
(
    set -euo pipefail
    # shellcheck disable=SC1090
    source "$CONF_PATH"
    [[ "$DATABASE" == "myapp" ]] || { echo "Unexpected DATABASE=$DATABASE"; exit 1; }
)

# 4. Test legacy config migration from root mariadb.conf -> config/MariaDB_SwissKnife.conf
LEG_SUITE="$TMPDIR/legacy"
mkdir -p "$LEG_SUITE/modules"
cp "$REPO_DIR/modules/common.sh" "$LEG_SUITE/modules/"
echo "DATABASE='legacydb'" > "$LEG_SUITE/mariadb.conf"
echo "[client]" > "$LEG_SUITE/.mariadb-client.cnf"
(
    SUITE_DIR="$LEG_SUITE"
    # shellcheck disable=SC1091
    source "$LEG_SUITE/modules/common.sh"
    migrate_legacy_config
    [[ -f "$LEG_SUITE/config/MariaDB_SwissKnife.conf" ]] || exit 1
    [[ -f "$LEG_SUITE/config/.mariadb-client.cnf" ]] || exit 1
    [[ ! -f "$LEG_SUITE/mariadb.conf" ]] || exit 1
)

echo "test_common_and_setup: PASS"
