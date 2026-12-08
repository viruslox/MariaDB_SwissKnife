# MariaDB SwissKnife

Part of the **SwissKnife** operations suite — a comprehensive Bash toolset for managing MariaDB and MySQL instances.
Designed for **User-Space** usage (no root required), centralized configuration, and **Cron** automation.

## Features

* **Interactive Main Menu**: Unified entry point (`MariaDB_SwissKnife.sh`) with safe self-update support (`update` via `git pull --ff-only`).
* **Standardized VLX_SwissTools Layout**: Settings and credentials live in `~/.VLX_SwissTools/MariaDB_SwissKnife/` (`0700`), completely decoupled from the Git repository, while operational data (`backups/`, `audits/`, `logs/`) defaults to the visible `~/VLX_SwissTools/MariaDB_SwissKnife/` directory (configurable in setup/config). Legacy repo-local configs migrate automatically.
* **Isolated & Secure Credentials**: Credentials are stored in `~/.VLX_SwissTools/MariaDB_SwissKnife/.mariadb-client.cnf` (or adjacent `.<profile>.cnf` for external configs) with `0600` permissions and passed via `--defaults-file`, completely isolated from `~/.my.cnf` and never exposed in `ps aux`. Config ownership and permissions are verified (fail-closed) before sourcing, and re-running Setup asks explicit `[y/N]` confirmation and creates atomic `0600` `.bak.<timestamp>` backups before overwriting.
* **Automated Backups**: Atomic logical dumps (`--single-transaction --routines --triggers --events`), `flock` concurrency protection, automatic `gzip` compression when available (under `umask 077`), and safe per-database retention policies with `--dry-run` prediction.
* **Maintenance**: Detection of missing Primary Keys and conditional `OPTIMIZE TABLE` (or `OPTIMIZE LOCAL TABLE`) with `--dry-run`, `flock` protection, MySQL 8+ stats cache bypass, and `innodb_file_per_table` awareness.
* **Security Audits**: Version-aware read-only audits for MariaDB 10.4+ (`mysql.global_priv`, including dual-auth), MySQL 8+ (`mysql.global_grants`), and server hardening (`have_ssl`, `require_secure_transport`, `local_infile`, `bind_address` including empty-default/`skip_networking`), generating `0600` reports with optional `--strict` exit code (`2` on findings).
* **Storage Engine Migration**: Validated bulk engine conversion (default `InnoDB`) using `information_schema.ENGINES` (excluding destructive/pseudo engines such as `BLACKHOLE`), cross-DB Foreign Key checks, consistent pre-migration backups in `backups/pre_migration/`, and `--dry-run`/`--yes` automation flags.
* **Persistent Module Logging**: All functional modules log timestamped activity inside `logs/` (`chmod 600`).

## Requirements

* `bash` (4.4+)
* `mariadb-client` (or `mysql-client`, providing `mariadb`/`mysql`, `mariadb-dump`/`mysqldump`, and optionally `mariadb-check`/`mysqlcheck`)
* Standard utilities: `awk`, `cksum`, `find`, `grep`, `mktemp`, `sed`, `sort`, GNU `date`, `stat`
* Optional utilities: `flock` (concurrency locking), `gzip` (automatic backup compression), `git` (self-update)

## Installation

1. Clone the repository:
   ```bash
   git clone https://github.com/viruslox/MariaDB_SwissKnife.git
   cd MariaDB_SwissKnife
   ```

2. Run the main menu to configure your database connection:
   ```bash
   ./MariaDB_SwissKnife.sh
   ```
   Select **1) Setup & Configuration** to detect client binaries, verify credentials, choose the data directory, and create `~/.VLX_SwissTools/MariaDB_SwissKnife/MariaDB_SwissKnife.conf`. Re-running setup backs up previous config/credentials to `.bak` (`chmod 600`) and preserves existing custom binary paths, directories, retention settings, and thresholds.

## Usage

### Interactive Menu

Launch the primary entry point without arguments:

```bash
./MariaDB_SwissKnife.sh
```

```text
================================================
  MariaDB SwissKnife - Main Menu
================================================
  1) Setup & Configuration
  2) Backup Strategy
  3) Maintenance Tasks
  4) Security Audit
  5) Storage Engine Migration
  6) Update Suite (git pull --ff-only)
  q) Exit
================================================
```

Available modules:
* **Setup & Configuration** (`modules/Setup.sh`): Detect/preserve client binaries, verify connectivity, configure the visible data directory (`~/VLX_SwissTools/MariaDB_SwissKnife`), and write `~/.VLX_SwissTools/MariaDB_SwissKnife/MariaDB_SwissKnife.conf` + `.mariadb-client.cnf` (supports optional Unix socket path and `.bak` backups on re-setup).
* **Backup Strategy** (`modules/Backup.sh`): Run logical dumps with per-database retention (`DB_DUMP_MIN`, default `5`; `DB_DUMP_EXPIRE`, default `30` days; `BACKUP_INCLUDE_MYSQL_DB`, default `false`). Supports `--db <name>` and `--dry-run`.
* **Maintenance Tasks** (`modules/Maintenance.sh`): Check missing Primary Keys and optimize fragmented tables (`FRAG_RATIO` in `[0, 1)`, default `0.2`; `MIN_DATA_FREE` in **bytes**, default `104857600` = 100 MB; `OPTIMIZE_LOCAL`, default `false`). Supports `--db <name>`, `--dry-run`, and `--local`.
* **Security Audit** (`modules/Security.sh`): Generate `0600` security audit reports in `AUDIT_DIR`. Supports `--strict` (exit code `2` on findings).
* **Storage Engine Migration** (`modules/StorageEngine.sh`): Convert tables to a validated engine (default `InnoDB`) after a verified pre-migration backup in `BACKUP_DIR/pre_migration/`. Supports `--db <name>`, `--engine <name>`, `--dry-run`, and `--yes` (fails with exit code `1` in non-TTY/cron mode if required flags are omitted).

### CLI & Automation

The main entry point and every module support `-h` / `--help`:

```bash
./MariaDB_SwissKnife.sh help
./modules/Backup.sh --help
./modules/Maintenance.sh --help
./modules/Security.sh --help
./modules/StorageEngine.sh --help
./modules/Setup.sh --help
```

All modules are CWD-independent (safe from cron or symlinks), log persistently to `LOG_DIR/<module>.log` (default: `~/VLX_SwissTools/MariaDB_SwissKnife/logs/<module>.log`, `chmod 600`), and write-heavy modules (`Backup.sh`, `Maintenance.sh`, `StorageEngine.sh`) guard against overlapping runs with per-config `flock` locks:

```cron
# Daily Backup at 02:00 AM (logs to ~/VLX_SwissTools/MariaDB_SwissKnife/logs/backup.log)
0 2 * * * /path/to/MariaDB_SwissKnife/modules/Backup.sh >/dev/null

# Weekly Maintenance (Sunday at 04:00 AM, logs to ~/VLX_SwissTools/MariaDB_SwissKnife/logs/maintenance.log)
0 4 * * 0 /path/to/MariaDB_SwissKnife/modules/Maintenance.sh --local >/dev/null
```

Modules also accept external profile configs (creating an adjacent `.<name>.cnf` credentials file) and environment overrides (`MARIADB_SWISSKNIFE_CONF`, `VLX_CONF_HOME`, `VLX_DATA_HOME`, `TARGET_DB`, `TARGET_ENGINE`, `DRY_RUN`, `AUTO_YES`, `STRICT_MODE`):

```bash
MARIADB_SWISSKNIFE_CONF="$HOME/.config/mariadb-swissknife/prod.conf" ./modules/Setup.sh
./modules/Backup.sh --db appdb --dry-run
./modules/Maintenance.sh --db appdb --dry-run
./modules/StorageEngine.sh --db appdb --engine InnoDB --dry-run
./modules/Security.sh --strict
```

### Updating

Update to the latest version via `git pull --ff-only` (from CLI or main menu option `6`):

```bash
./MariaDB_SwissKnife.sh update
```

## Running Tests

```bash
./tests/run_tests.sh
```

## Directory Structure

Code and runtime data are strictly separated (overridable via `VLX_CONF_HOME`, `VLX_DATA_HOME`, or `MARIADB_SWISSKNIFE_CONF`):

```text
~/.VLX_SwissTools/MariaDB_SwissKnife/   # Hidden settings & secrets (dir 0700)
├── MariaDB_SwissKnife.conf             # Suite configuration (mode 0600, .bak on update)
└── .mariadb-client.cnf                 # Client credentials (mode 0600, .bak on update)

~/VLX_SwissTools/MariaDB_SwissKnife/    # Visible operational data (configurable in .conf)
├── backups/                            # Logical dumps & pre_migration/ (dir 0700)
├── audits/                             # Security audit reports (dir 0700, files 0600)
└── logs/                               # Module logs & flock files (dir 0700, files 0600)

MariaDB_SwissKnife/                     # Repository (code & tests only)
├── MariaDB_SwissKnife.sh               # Main menu & CLI entrypoint
├── modules/                            # Functional modules and shared library
│   ├── common.sh                       # Shared helpers (mode 644, sourced only)
│   ├── Setup.sh
│   ├── Backup.sh
│   ├── Maintenance.sh
│   ├── Security.sh
│   └── StorageEngine.sh
└── tests/                              # Automated test suite
    ├── run_tests.sh
    └── test_*.sh / verify_security.sh
```

## License

This project is licensed under the GNU General Public License v3.0 (GPLv3) — see the [LICENSE](LICENSE) file for details.

## Disclaimer

These scripts are provided "as is" without warranty of any kind. Always test on a staging environment before running maintenance, backup, or migration operations on production databases.
