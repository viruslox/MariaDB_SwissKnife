#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT
export VLX_CONF_HOME="$TMPDIR/vlx_conf"
export VLX_DATA_HOME="$TMPDIR/vlx_data"

# 1. --help and help print usage and exit 0
"$REPO_DIR/MariaDB_SwissKnife.sh" --help | grep -q "Usage: MariaDB_SwissKnife.sh"
"$REPO_DIR/MariaDB_SwissKnife.sh" help | grep -q "Usage: MariaDB_SwissKnife.sh"

# 2. Unknown command and extra arguments exit 1 with stderr error
set +e
ERR_OUT="$("$REPO_DIR/MariaDB_SwissKnife.sh" nonexistent_cmd 2>&1)"
RC=$?
set -e
[[ "$RC" -eq 1 ]] || { echo "Expected exit 1 for unknown command, got $RC"; exit 1; }
[[ "$ERR_OUT" == *"Unknown command"* ]] || { echo "Missing unknown command message"; exit 1; }

set +e
EXTRA_OUT="$("$REPO_DIR/MariaDB_SwissKnife.sh" update extra_arg 2>&1)"
RC=$?
set -e
[[ "$RC" -eq 1 ]] || { echo "Expected exit 1 for extra arguments, got $RC"; exit 1; }
[[ "$EXTRA_OUT" == *"Too many arguments"* ]] || { echo "Missing too many arguments message"; exit 1; }

# 3. Interactive menu handles invalid choice (to stderr) and exits cleanly on q
OUT_FILE="$TMPDIR/menu.out"
ERR_FILE="$TMPDIR/menu.err"
printf '99\nq\n' | "$REPO_DIR/MariaDB_SwissKnife.sh" >"$OUT_FILE" 2>"$ERR_FILE"
grep -q "Invalid option '99'" "$ERR_FILE" || { echo "Invalid option should go to stderr"; cat "$ERR_FILE"; exit 1; }
grep -q "Exiting..." "$OUT_FILE" || { echo "Expected clean exit on choice q"; exit 1; }

# 4. Interactive menu exits cleanly on EOF (Ctrl-D)
printf '' | "$REPO_DIR/MariaDB_SwissKnife.sh" >/dev/null 2>&1

# 5. Update command fails gracefully if not a git repo
NON_GIT="$TMPDIR/nongit"
mkdir -p "$NON_GIT/modules"
cp "$REPO_DIR/MariaDB_SwissKnife.sh" "$NON_GIT/"
cp "$REPO_DIR/modules/common.sh" "$NON_GIT/modules/"
set +e
UPD_OUT="$("$NON_GIT/MariaDB_SwissKnife.sh" update 2>&1)"
RC=$?
set -e
[[ "$RC" -eq 1 ]] || { echo "Expected exit 1 on non-git update, got $RC"; exit 1; }
[[ "$UPD_OUT" == *"not a git repository"* ]] || { echo "Missing non-git error"; exit 1; }

echo "test_entrypoint: PASS"
