# MariaDB SwissKnife

A comprehensive Bash suite for managing MariaDB/MySQL instances.
Designed for **User-Space** usage (no root required), centralized configuration, and **Cron** automation.

## Features

* **Interactive Main Menu**: Single entry point (`MariaDB_SwissKnife.sh`) with safe self-update support (`update` via `git pull --ff-only`).
* **Isolated & Secure Credentials**: Credentials are stored in `config/.mariadb-client.cnf` (`chmod 600`) and passed via `--defaults-file`, completely isolated from `~/.my.cnf` and never exposed in `ps aux`. Config permissions are checked before sourcing.
* **Automated Backups**: Atomic logical dumps (`--single-transaction --routines --triggers --events`), `flock` concurrency protection, optional `gzip` compression, and safe per-database retention policies.
* **Maintenance**: Detection of missing Primary Keys and conditional `OPTIMIZE TABLE` (or `OPTIMIZE LOCAL TABLE`) with `--dry-run`, `flock` protection, MySQL 8+ stats cache bypass, and `innodb_file_per_table` awareness.
* **Security Audits**: Version-aware read-only audits for MariaDB 10.4+ (`mysql.global_priv` incl. dual-auth), MySQL 8+ (`mysql.global_grants`), and server hardening (`have_ssl`, `require_secure_transport`, `local_infile`, `bind_address`), generating `0600` reports with optional `--strict` exit code.
* **Storage Engine Migration**: Validated bulk engine conversion (default `InnoDB`) using `information_schema.ENGINES`, cross-DB Foreign Key checks, consistent pre-migration backups in `backups/pre_migration/`, and `--dry-run`/`--yes` automation flags.
* **Persistent Module Logging**: All modules log timestamped activity inside `logs/` (`chmod 600`).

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
   Select **1. Setup & Configuration** to detect binaries, verify credentials, and create `config/MariaDB_SwissKnife.conf`. Re-running setup preserves existing custom paths, retention settings, and thresholds.

## Usage

### Main Menu

The primary entry point is `MariaDB_SwissKnife.sh`:

```bash
./MariaDB_SwissKnife.sh
```

From here, you can access all modules:
* **Setup & Configuration** (`modules/Setup.sh`): Detect client binaries, verify connectivity, and write `config/MariaDB_SwissKnife.conf` + `config/.mariadb-client.cnf` (supports optional Unix socket path and `-h`/`--help`).
* **Backup Strategy** (`modules/Backup.sh`): Run logical dumps with per-database retention (`DB_DUMP_MIN`, default `5`; `DB_DUMP_EXPIRE`, default `30` days; `BACKUP_INCLUDE_MYSQL_DB`, default `false`). Supports `--db <name>`, `--dry-run`, and `-h`/`--help`.
* **Maintenance Tasks** (`modules/Maintenance.sh`): Check missing Primary Keys and optimize fragmented tables (`FRAG_RATIO`, default `0.2` of total allocated space; `MIN_DATA_FREE`, default `100MB`). Supports `--db <name>`, `--dry-run`, and `--local`.
* **Security Audit** (`modules/Security.sh`): Generate `0600` security audit reports in `audits/`. Supports `--strict` (exit code `2` on findings).
* **Storage Engine Migration** (`modules/StorageEngine.sh`): Convert tables to a validated engine (default `InnoDB`) after a verified pre-migration backup in `backups/pre_migration/`. Supports `--db <name>`, `--engine <name>`, `--dry-run`, and `--yes`.

### Updating

To update the tool to the latest version:

```bash
./MariaDB_SwissKnife.sh update
```

### Automation (Cron & Non-Interactive Mode)

All modules resolve paths relative to the suite directory automatically, log persistently to `logs/<module>.log` (`chmod 600`), and write-heavy modules (`Backup.sh`, `Maintenance.sh`, `StorageEngine.sh`) guard against overlapping runs with per-config `flock` locks. Because modules already log to `logs/`, you can discard or keep cron output as preferred:

```cron
# Daily Backup at 02:00 AM (module logs to logs/backup.log)
0 2 * * * /path/to/MariaDB_SwissKnife/modules/Backup.sh >/dev/null

# Weekly Maintenance (Sunday at 04:00 AM, module logs to logs/maintenance.log)
0 4 * * 0 /path/to/MariaDB_SwissKnife/modules/Maintenance.sh --local >/dev/null
```

Modules also accept overrides for external configs and target databases:

```bash
MARIADB_SWISSKNIFE_CONF=/etc/mariadb-swissknife/prod.conf ./modules/Setup.sh
./modules/Backup.sh --db appdb --dry-run
./modules/Maintenance.sh --db appdb --dry-run
./modules/StorageEngine.sh --db appdb --engine InnoDB --dry-run
./modules/Security.sh --strict
```

## Running Tests

```bash
./tests/run_tests.sh
```

## Requirements

* `bash` (4.4+)
* `mariadb-client` (or `mysql-client`, providing `mariadb`/`mysql`, `mariadb-dump`/`mysqldump`, and optionally `mariadb-check`/`mysqlcheck`)
* Standard utilities: `find`, `cksum`, `awk`, GNU `date`, GNU `stat`, `flock` (optional, for concurrency locking), `gzip` (optional, for compressed backups), `git` (for self-update)

## Directory Structure

```text
MariaDB_SwissKnife/
├── MariaDB_SwissKnife.sh       # Main menu & CLI entrypoint
├── modules/                    # Functional modules and shared helpers
│   ├── common.sh               # Shared library (mode 644, sourced only)
│   ├── Setup.sh
│   ├── Backup.sh
│   ├── Maintenance.sh
│   ├── Security.sh
│   └── StorageEngine.sh
├── tests/                      # Automated test suite
│   ├── run_tests.sh
│   ├── test_entrypoint.sh
│   ├── test_common_and_setup.sh
│   ├── test_backup.sh
│   ├── test_maintenance.sh
│   ├── test_storage_engine.sh
│   └── verify_security.sh
├── config/                     # Runtime configuration & .mariadb-client.cnf (gitignored)
├── backups/                    # Default backup destination & pre_migration/ (gitignored)
├── audits/                     # Security audit reports (gitignored)
└── logs/                       # Module logs & lock files (gitignored)
```

## License

This project is licensed under the GNU General Public License v3.0 — see the [LICENSE](LICENSE) file for details.

## Disclaimer

These scripts are provided "as is" without warranty of any kind. Always test on a staging environment before running maintenance or migration operations on production databases.
