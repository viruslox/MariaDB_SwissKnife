#!/usr/bin/env bash
set -uo pipefail

# MariaDB SwissKnife - Main Menu

_resolve_self_dir() {
    local src="$1" resolved=""
    if command -v readlink >/dev/null 2>&1; then
        resolved="$(readlink -f "$src" 2>/dev/null || true)"
    fi
    if [[ -n "$resolved" ]]; then
        dirname -- "$resolved"
    else
        (cd -P -- "$(dirname -- "$src")" && pwd)
    fi
}

INSTALL_DIR="$(_resolve_self_dir "${BASH_SOURCE[0]}")"
MODULES_DIR="${INSTALL_DIR}/modules"

# shellcheck source=modules/common.sh
source "${MODULES_DIR}/common.sh" || {
    echo "[ERR]: Failed to load ${MODULES_DIR}/common.sh" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage: $(basename "$0") [command]

Commands:
  (none)            Launch the interactive main menu
  update            Update MariaDB SwissKnife via git pull (--ff-only)
  help, -h, --help  Show this help message

Environment:
  MARIADB_SWISSKNIFE_CONF   Path to configuration file (default: ~/.VLX_SwissTools/MariaDB_SwissKnife/MariaDB_SwissKnife.conf)
  VLX_CONF_HOME             Base directory for hidden suite configuration (default: ~/.VLX_SwissTools)
  VLX_DATA_HOME             Base directory for operational data (default: ~/VLX_SwissTools)
EOF
}

# Handle CLI Commands
if (( $# > 1 )); then
    log_err "Too many arguments: $*"
    usage >&2
    exit 1
fi

case "${1:-}" in
    help|-h|--help)
        usage
        exit 0
        ;;
    update)
        self_update "false"
        exit $?
        ;;
    "")
        ;;
    *)
        log_err "Unknown command '$1'."
        usage >&2
        exit 1
        ;;
esac

run_module() {
    local mod_script="${MODULES_DIR}/$1"
    if [[ ! -f "$mod_script" ]]; then
        log_err "Module not found: $mod_script"
        return 1
    fi
    if [[ -x "$mod_script" ]]; then
        "$mod_script"
    else
        bash "$mod_script"
    fi
}

while true; do
    print_header "MariaDB SwissKnife - Main Menu"
    echo "  1) Setup & Configuration"
    echo "  2) Backup Strategy"
    echo "  3) Maintenance Tasks"
    echo "  4) Security Audit"
    echo "  5) Storage Engine Migration"
    echo "  6) Update Suite (git pull --ff-only)"
    echo "  q) Exit"
    echo "================================================"
    choice=""
    if ! IFS= read -r -p "Select an option [1-6, q]: " choice; then
        echo ""
        echo "Exiting..."
        exit 0
    fi

    case "$choice" in
        1) run_module "Setup.sh" ;;
        2) run_module "Backup.sh" ;;
        3) run_module "Maintenance.sh" ;;
        4) run_module "Security.sh" ;;
        5) run_module "StorageEngine.sh" ;;
        6) self_update "true" ;;
        [Qq])
            echo "Exiting..."
            exit 0
            ;;
        *)
            log_err "Invalid option '$choice'."
            continue
            ;;
    esac

    echo "Press Enter to return to menu..."
    IFS= read -r || exit 0
done
