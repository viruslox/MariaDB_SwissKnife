#!/bin/bash
set -uo pipefail

# MariaDB SwissKnife - Main Menu

INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODULES_DIR="${INSTALL_DIR}/modules"

# shellcheck source=modules/common.sh
source "${MODULES_DIR}/common.sh"

usage() {
    cat <<EOF
Usage: $(basename "$0") [command]

Commands:
  (none)     Launch the interactive main menu
  update     Update MariaDB SwissKnife via git pull (--ff-only)
  -h, --help Show this help message
EOF
}

# Handle CLI Commands
case "${1:-}" in
    -h|--help)
        usage
        exit 0
        ;;
    update)
        log_info "Updating MariaDB SwissKnife..."
        if ! command -v git >/dev/null 2>&1; then
            log_err "'git' is not installed. Please install git."
            exit 1
        fi
        if [[ ! -d "${INSTALL_DIR}/.git" ]]; then
            log_err "'${INSTALL_DIR}' is not a git repository. Cannot auto-update."
            exit 1
        fi
        if git -C "$INSTALL_DIR" pull --ff-only; then
            log_success "Update completed successfully."
            exit 0
        else
            log_err "Update failed (check connectivity, local modifications, or git configuration)."
            exit 1
        fi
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
    echo ""
    echo "========================================="
    echo "    MariaDB SwissKnife - Main Menu"
    echo "========================================="
    echo "1. Setup & Configuration"
    echo "2. Backup Strategy"
    echo "3. Maintenance Tasks"
    echo "4. Security Audit"
    echo "5. Storage Engine Migration"
    echo "6. Exit"
    echo "========================================="
    choice=""
    if ! IFS= read -r -p "Select an option [1-6]: " choice; then
        echo ""
        echo "Exiting..."
        exit 0
    fi

    case "$choice" in
        1) run_module "Setup.sh" || true ;;
        2) run_module "Backup.sh" || true ;;
        3) run_module "Maintenance.sh" || true ;;
        4) run_module "Security.sh" || true ;;
        5) run_module "StorageEngine.sh" || true ;;
        6)
            echo "Exiting..."
            exit 0
            ;;
        *)
            log_err "Invalid option '$choice'."
            ;;
    esac

    echo "Press Enter to return to menu..."
    IFS= read -r || exit 0
done
