#!/bin/bash
set -uo pipefail

# MariaDB SwissKnife - Main Menu

INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODULES_DIR="${INSTALL_DIR}/modules"

usage() {
    cat <<EOF
Usage: $(basename "$0") [command]

Commands:
  (none)     Launch the interactive main menu
  update     Update MariaDB SwissKnife via git pull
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
        echo "[INFO]: Updating MariaDB SwissKnife..."
        if ! command -v git >/dev/null 2>&1; then
            echo "[ERR]: 'git' is not installed. Please install git." >&2
            exit 1
        fi
        if [[ ! -d "${INSTALL_DIR}/.git" ]]; then
            echo "[ERR]: '${INSTALL_DIR}' is not a git repository. Cannot auto-update." >&2
            exit 1
        fi
        if git -C "$INSTALL_DIR" pull; then
            echo "[SUCCESS]: Update completed successfully."
            exit 0
        else
            echo "[ERR]: Update failed. Please check your internet connection or git configuration." >&2
            exit 1
        fi
        ;;
    "")
        ;;
    *)
        echo "[ERR]: Unknown command '$1'." >&2
        usage >&2
        exit 1
        ;;
esac

run_module() {
    local MOD_SCRIPT="${MODULES_DIR}/$1"
    if [[ ! -f "$MOD_SCRIPT" ]]; then
        echo "[ERR]: Module not found: $MOD_SCRIPT" >&2
        return 1
    fi
    if [[ -x "$MOD_SCRIPT" ]]; then
        "$MOD_SCRIPT"
    else
        bash "$MOD_SCRIPT"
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
    if ! read -r -p "Select an option [1-6]: " CHOICE; then
        echo ""
        echo "Exiting..."
        exit 0
    fi

    case "$CHOICE" in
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
            echo "[ERR]: Invalid option '$CHOICE'."
            ;;
    esac

    echo "Press Enter to return to menu..."
    read -r || exit 0
done
