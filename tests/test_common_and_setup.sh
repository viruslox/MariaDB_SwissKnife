#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

# 1. Verify syntax of entrypoint and all modules
bash -n "$REPO_DIR/MariaDB_SwissKnife.sh" "$REPO_DIR"/modules/*.sh

# 2. Verify modules/common.sh is non-executable (644) and refuses direct execution
[[ ! -x "$REPO_DIR/modules/common.sh" ]] || { echo "common.sh should not be executable"; exit 1; }
set +e
bash "$REPO_DIR/modules/common.sh" >/dev/null 2>&1
RC=$?
set -e
[[ "$RC" -eq 1 ]] || { echo "Executing common.sh directly should exit 1"; exit 1; }

# 2b. Verify Setup.sh supports --help and rejects unknown flags
"$REPO_DIR/modules/Setup.sh" --help | grep -q "Usage: Setup.sh"
set +e
"$REPO_DIR/modules/Setup.sh" --unknown-flag >/dev/null 2>&1
RC=$?
set -e
[[ "$RC" -eq 1 ]] || { echo "Setup.sh should reject unknown flag"; exit 1; }

# 3. Copy suite to isolated temp dir to test Setup.sh, VLX_SwissTools paths, .bak backups, conservative updates, external config, and legacy migration
WORK_SUITE="$TMPDIR/suite"
export VLX_CONF_HOME="$TMPDIR/home_conf"
export VLX_DATA_HOME="$TMPDIR/home_data"
mkdir -p "$WORK_SUITE/modules" "$TMPDIR/bin"
cp "$REPO_DIR/MariaDB_SwissKnife.sh" "$WORK_SUITE/"
cp "$REPO_DIR"/modules/*.sh "$WORK_SUITE/modules/"

cat > "$TMPDIR/bin/mariadb" <<'MOCK'
#!/bin/bash
[[ "${1:-}" == --defaults-file=* ]] || { echo "Missing --defaults-file: $*" >&2; exit 99; }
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

# 3a. Initial interactive Setup.sh with special characters in password + custom socket + default VLX data dir
printf 'admin\np@ss$1`id`"q"\\ end\nmyapp\n127.0.0.1\n3306\n/run/mysqld/mysqld.sock\n\n' \
    | PATH="$TMPDIR/bin:$PATH" "$WORK_SUITE/modules/Setup.sh" > "$TMPDIR/setup.out" 2>&1

CONF_PATH="$VLX_CONF_HOME/MariaDB_SwissKnife/MariaDB_SwissKnife.conf"
CNF_PATH="$VLX_CONF_HOME/MariaDB_SwissKnife/.mariadb-client.cnf"
DATA_PATH="$VLX_DATA_HOME/MariaDB_SwissKnife"

[[ -f "$CONF_PATH" && -f "$CNF_PATH" ]] || { echo "Config files not created in VLX_CONF_HOME"; exit 1; }
[[ "$(stat -c '%a' "$CONF_PATH")" == "600" ]] || { echo "Config perms != 600"; exit 1; }
[[ "$(stat -c '%a' "$CNF_PATH")" == "600" ]] || { echo "Client cnf perms != 600"; exit 1; }
grep -q 'password="p@ss\$1`id`\\"q\\"\\\\ end"' "$CNF_PATH" || { echo "Password escaping mismatch"; cat "$CNF_PATH"; exit 1; }
grep -q 'socket="/run/mysqld/mysqld.sock"' "$CNF_PATH" || { echo "Socket missing in cnf"; cat "$CNF_PATH"; exit 1; }
[[ -f "$DATA_PATH/logs/setup.log" ]] || { echo "setup.log not created in VLX_DATA_HOME/MariaDB_SwissKnife/logs/"; exit 1; }

# 3b. Customize retention/paths and custom CLIENT_CNF, re-run Setup.sh:
#     First decline overwrite ('n') -> verify existing config/credentials stay untouched;
#     Then confirm overwrite ('y') -> verify custom values are preserved AND timestamped .bak.<ts> files (0600) are created!
CUSTOM_CNF="$VLX_CONF_HOME/MariaDB_SwissKnife/.custom-client.cnf"
cp "$CNF_PATH" "$CUSTOM_CNF"
chmod 600 "$CUSTOM_CNF"
sed -i "s|^CLIENT_CNF=.*|CLIENT_CNF=$(printf '%q' "$CUSTOM_CNF")|" "$CONF_PATH"
sed -i 's/^DB_DUMP_MIN=.*/DB_DUMP_MIN=14/' "$CONF_PATH"
sed -i 's/^DB_DUMP_EXPIRE=.*/DB_DUMP_EXPIRE=90/' "$CONF_PATH"
sed -i 's/^OPTIMIZE_LOCAL=.*/OPTIMIZE_LOCAL=true/' "$CONF_PATH"

printf '\nwrongpass\n\n\n\n\n\nn\n' \
    | PATH="$TMPDIR/bin:$PATH" "$WORK_SUITE/modules/Setup.sh" > "$TMPDIR/setup2_abort.out" 2>&1
grep -q 'Overwrite cancelled' "$TMPDIR/setup2_abort.out" || { echo "Expected overwrite cancellation message"; cat "$TMPDIR/setup2_abort.out"; exit 1; }
grep -q 'password="p@ss' "$CUSTOM_CNF" || { echo "Declined overwrite clobbered custom CLIENT_CNF!"; exit 1; }
[[ -z "$(find "$(dirname "$CONF_PATH")" -maxdepth 1 -name '*.bak.*')" ]] || { echo "Declined overwrite should not create .bak files"; exit 1; }

printf '\nnewpass\n\n\n\n\n\ny\n' \
    | PATH="$TMPDIR/bin:$PATH" "$WORK_SUITE/modules/Setup.sh" > "$TMPDIR/setup2.out" 2>&1
(
    set -euo pipefail
    # shellcheck disable=SC1090
    source "$CONF_PATH"
    [[ "$CLIENT_CNF" == "$CUSTOM_CNF" ]] || { echo "Custom CLIENT_CNF wiped: $CLIENT_CNF"; exit 1; }
    [[ "$DATABASE" == "myapp" ]] || { echo "DATABASE not preserved: $DATABASE"; exit 1; }
    [[ "$DB_DUMP_MIN" == "14" ]] || { echo "DB_DUMP_MIN wiped: $DB_DUMP_MIN"; exit 1; }
    [[ "$DB_DUMP_EXPIRE" == "90" ]] || { echo "DB_DUMP_EXPIRE wiped: $DB_DUMP_EXPIRE"; exit 1; }
    [[ "$OPTIMIZE_LOCAL" == "true" ]] || { echo "OPTIMIZE_LOCAL wiped: $OPTIMIZE_LOCAL"; exit 1; }
)
grep -q 'password="newpass"' "$CUSTOM_CNF" || { echo "Updated password not written to custom CLIENT_CNF"; exit 1; }
CONF_BAK="$(find "$(dirname "$CONF_PATH")" -maxdepth 1 -name 'MariaDB_SwissKnife.conf.bak.*' | head -n 1)"
CNF_BAK="$(find "$(dirname "$CUSTOM_CNF")" -maxdepth 1 -name '.custom-client.cnf.bak.*' | head -n 1)"
[[ -n "$CONF_BAK" && "$(stat -c '%a' "$CONF_BAK")" == "600" ]] || { echo "Missing or insecure .conf.bak.<ts> after re-Setup"; ls -la "$(dirname "$CONF_PATH")"; exit 1; }
[[ -n "$CNF_BAK" && "$(stat -c '%a' "$CNF_BAK")" == "600" ]] || { echo "Missing or insecure .cnf.bak.<ts> after re-Setup"; ls -la "$(dirname "$CUSTOM_CNF")"; exit 1; }
grep -q 'password="p@ss' "$CNF_BAK" || { echo "Old password missing in .cnf.bak.<ts>"; exit 1; }

# 3c. External MARIADB_SWISSKNIFE_CONF must NOT overwrite main suite's .mariadb-client.cnf or pollute VLX_DATA_HOME
#     Also verify empty password on remote TCP host prints an explicit warning
EXT_DIR="$TMPDIR/ext_profile"
EXT_DATA="$TMPDIR/ext_data"
mkdir -p "$EXT_DIR"
EXT_CONF="$EXT_DIR/prod.conf"
EXT_VLX_DATA="$TMPDIR/fresh_vlx_data"
printf 'produser\n\nproddb\n10.0.0.5\n3306\n\n%s/\n' "$EXT_DATA" \
    | PATH="$TMPDIR/bin:$PATH" VLX_DATA_HOME="$EXT_VLX_DATA" MARIADB_SWISSKNIFE_CONF="$EXT_CONF" \
      "$WORK_SUITE/modules/Setup.sh" > "$TMPDIR/setup_ext.out" 2>&1
grep -q "Empty password specified for non-local host '10.0.0.5:3306'" "$TMPDIR/setup_ext.out" || { echo "Expected empty-password remote host warning"; cat "$TMPDIR/setup_ext.out"; exit 1; }
[[ -f "$EXT_DIR/.prod.cnf" ]] || { echo "External profile cnf not created adjacent to prod.conf"; ls -la "$EXT_DIR"; exit 1; }
grep -q 'user="admin"' "$CNF_PATH" || { echo "Main suite .mariadb-client.cnf was clobbered!"; exit 1; }
grep -q 'user="produser"' "$EXT_DIR/.prod.cnf" || { echo "External cnf missing produser"; exit 1; }
[[ -f "$EXT_DATA/logs/setup.log" ]] || { echo "External setup.log not written into custom Data Directory"; exit 1; }
[[ ! -d "$EXT_VLX_DATA/MariaDB_SwissKnife" ]] || { echo "External Setup polluted default VLX_DATA_HOME!"; exit 1; }

# 3c2. Re-running Setup.sh with ~/ data dir expands tilde cleanly and updates BACKUP_DIR/AUDIT_DIR/LOG_DIR
FAKE_HOME="$TMPDIR/fake_home"
mkdir -p "$FAKE_HOME"
printf '\n\n\n\n\n\n~/custom_mdb_data/\ny\n' \
    | HOME="$FAKE_HOME" PATH="$TMPDIR/bin:$PATH" MARIADB_SWISSKNIFE_CONF="$EXT_CONF" \
      "$WORK_SUITE/modules/Setup.sh" > "$TMPDIR/setup_tilde.out" 2>&1
(
    set -euo pipefail
    # shellcheck disable=SC1090
    source "$EXT_CONF"
    [[ "$BACKUP_DIR" == "$FAKE_HOME/custom_mdb_data/backups" ]] || { echo "Tilde/trailing-slash expansion failed: $BACKUP_DIR"; exit 1; }
    [[ "$LOG_DIR" == "$FAKE_HOME/custom_mdb_data/logs" ]] || { echo "LOG_DIR mismatch: $LOG_DIR"; exit 1; }
)
[[ -f "$FAKE_HOME/custom_mdb_data/logs/setup.log" ]] || { echo "setup.log not written in expanded ~/custom_mdb_data/logs"; exit 1; }

# 3c3. Symlinked module invocation works cleanly
ln -s "$WORK_SUITE/modules/Setup.sh" "$TMPDIR/setup-link"
"$TMPDIR/setup-link" --help | grep -q "MARIADB_SWISSKNIFE_CONF"

# 3d. Non-TTY EOF in Setup.sh must fail with exit code 1 (never silent exit 0 in cron)
set +e
PATH="$TMPDIR/bin:$PATH" "$WORK_SUITE/modules/Setup.sh" </dev/null >/dev/null 2>&1
RC=$?
set -e
[[ "$RC" -eq 1 ]] || { echo "Setup.sh on /dev/null should exit 1, got $RC"; exit 1; }

# 4. Test legacy inline-password mariadb.conf migration into VLX_CONF_HOME (without plaintext password left in conf)
LEG_SUITE="$TMPDIR/legacy"
LEG_CONF_HOME="$TMPDIR/legacy_vlx_conf"
LEG_DATA_HOME="$TMPDIR/legacy_vlx_data"
mkdir -p "$LEG_SUITE/modules"
cp "$REPO_DIR/modules/common.sh" "$LEG_SUITE/modules/"
cat > "$LEG_SUITE/mariadb.conf" <<'EOF'
export MYSQL_USER="olduser"
MYSQL_PASSWORD="old$password" # trailing comment after quotes
DATABASE="legacydb"
MYSQL_HOST="localhost"
MYSQL_PORT="3306"
DB_DUMP_MIN=7 # inline comment should be stripped
EOF
chmod 644 "$LEG_SUITE/mariadb.conf"
(
    SUITE_DIR="$LEG_SUITE"
    VLX_CONF_HOME="$LEG_CONF_HOME"
    VLX_DATA_HOME="$LEG_DATA_HOME"
    # shellcheck disable=SC1091
    source "$LEG_SUITE/modules/common.sh"
    migrate_legacy_config
    [[ -f "$LEG_CONF_HOME/MariaDB_SwissKnife/MariaDB_SwissKnife.conf" ]] || exit 1
    [[ -f "$LEG_CONF_HOME/MariaDB_SwissKnife/.mariadb-client.cnf" ]] || exit 1
    [[ ! -f "$LEG_SUITE/mariadb.conf" ]] || exit 1
    ! grep -q "MYSQL_PASSWORD" "$LEG_CONF_HOME/MariaDB_SwissKnife/MariaDB_SwissKnife.conf" || { echo "Plaintext password remained in conf!"; exit 1; }
    grep -q 'user="olduser"' "$LEG_CONF_HOME/MariaDB_SwissKnife/.mariadb-client.cnf" || exit 1
    grep -q 'password="old\$password"' "$LEG_CONF_HOME/MariaDB_SwissKnife/.mariadb-client.cnf" || { echo "Password with trailing comment failed"; cat "$LEG_CONF_HOME/MariaDB_SwissKnife/.mariadb-client.cnf"; exit 1; }
    # shellcheck disable=SC1091
    source "$LEG_CONF_HOME/MariaDB_SwissKnife/MariaDB_SwissKnife.conf"
    [[ "$DB_DUMP_MIN" == "7" ]] || { echo "Inline comment not stripped: [$DB_DUMP_MIN]"; exit 1; }
)

# 4b. Test v2 -> v3 migration preserves external CLIENT_CNF and rewrites repo-local CLIENT_CNF
V2_SUITE="$TMPDIR/v2_suite"
V2_CONF_HOME="$TMPDIR/v2_conf"
V2_DATA_HOME="$TMPDIR/v2_data"
mkdir -p "$V2_SUITE/modules" "$V2_SUITE/config"
cp "$REPO_DIR/modules/common.sh" "$V2_SUITE/modules/"
printf '[client]\nuser="v2user"\npassword="v2pass"\n' > "$V2_SUITE/config/.mariadb-client.cnf"
chmod 600 "$V2_SUITE/config/.mariadb-client.cnf"
cat > "$V2_SUITE/config/MariaDB_SwissKnife.conf" <<EOF
CLIENT_CNF=$(printf '%q' "$V2_SUITE/config/.mariadb-client.cnf")
DATABASE='v2db'
EOF
chmod 600 "$V2_SUITE/config/MariaDB_SwissKnife.conf"
(
    SUITE_DIR="$V2_SUITE"
    VLX_CONF_HOME="$V2_CONF_HOME"
    VLX_DATA_HOME="$V2_DATA_HOME"
    # shellcheck disable=SC1091
    source "$V2_SUITE/modules/common.sh"
    migrate_legacy_config
    # shellcheck disable=SC1091
    source "$V2_CONF_HOME/MariaDB_SwissKnife/MariaDB_SwissKnife.conf"
    [[ "$CLIENT_CNF" == "$V2_CONF_HOME/MariaDB_SwissKnife/.mariadb-client.cnf" ]] || { echo "v2 CLIENT_CNF not rewritten: $CLIENT_CNF"; exit 1; }
    [[ -f "$CLIENT_CNF" && "$(stat -c '%a' "$CLIENT_CNF")" == "600" ]] || exit 1
    [[ ! -f "$V2_SUITE/config/MariaDB_SwissKnife.conf" && ! -f "$V2_SUITE/config/.mariadb-client.cnf" ]] || exit 1
)

# 5. Test check_file_security is truly fail-closed on world-writable (0666) and symlinked configs,
#    while still tightening non-writable 0644 credentials files to 0600
chmod 666 "$EXT_CONF"
set +e
(
    export MARIADB_SWISSKNIFE_CONF="$EXT_CONF"
    # shellcheck disable=SC1091
    source "$WORK_SUITE/modules/common.sh"
    load_config >/dev/null 2>&1
)
RC_WRIT=$?
set -e
[[ "$RC_WRIT" -eq 1 ]] || { echo "World-writable config MUST be refused (exit 1), got $RC_WRIT"; exit 1; }

chmod 600 "$EXT_CONF"
ln -s "$EXT_CONF" "$EXT_DIR/link.conf"
set +e
(
    export MARIADB_SWISSKNIFE_CONF="$EXT_DIR/link.conf"
    # shellcheck disable=SC1091
    source "$WORK_SUITE/modules/common.sh"
    load_config >/dev/null 2>&1
)
RC_LINK=$?
set -e
[[ "$RC_LINK" -eq 1 ]] || { echo "Symlinked config MUST be refused (exit 1), got $RC_LINK"; exit 1; }

chmod 644 "$EXT_DIR/.prod.cnf"
(
    export MARIADB_SWISSKNIFE_CONF="$EXT_CONF"
    # shellcheck disable=SC1091
    source "$WORK_SUITE/modules/common.sh"
    load_config >/dev/null 2>&1
)
[[ "$(stat -c '%a' "$EXT_DIR/.prod.cnf")" == "600" ]] || { echo "Readable 0644 client cnf was not tightened to 600"; exit 1; }

echo "test_common_and_setup: PASS"
