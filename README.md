# MariaDB SwissKnife

A comprehensive Bash suite for managing MariaDB/MySQL instances.
Designed for **User-Space** usage (no root required), centralized configuration, and **Cron** automation.

## Features

* **Interactive Main Menu**: Single entry point (`MariaDB_SwissKnife.sh`) with self-update support (`update`).
* **Secure Credential Handling**: Credentials are stored in `config/.mariadb-client.cnf` (`chmod 600`) and passed via `--defaults-extra-file`, never exposed in the process list (`ps aux`).
* **Automated Backups**: Atomic logical dumps (`mariadb-dump` / `mysqldump`) with optional `gzip` compression and safe per-database retention policies.
* **Maintenance**: Detection of missing Primary Keys and conditional `OPTIMIZE TABLE` based on fragmentation thresholds (aware of `innodb_file_per_table`).
* **Security Audits**: Version-aware read-only audits for MariaDB and MySQL generating `0600` reports (empty passwords, anonymous users, remote `root`, wildcard privileged accounts).
* **Storage Engine Migration**: Validated bulk engine conversion (default `InnoDB`) with mandatory verified pre-migration backup and Foreign Key safety checks.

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
   Select **1. Setup & Configuration** to detect binaries, verify credentials, and create `config/MariaDB_SwissKnife.conf`.

## Usage

### Main Menu

The primary entry point is `MariaDB_SwissKnife.sh`:

```bash
./MariaDB_SwissKnife.sh
```

From here, you can access all modules:
* **Setup & Configuration** (`modules/Setup.sh`): Detect client binaries, verify connectivity, and write `config/MariaDB_SwissKnife.conf` + `config/.mariadb-client.cnf`.
* **Backup Strategy** (`modules/Backup.sh`): Run logical dumps with per-database retention (`DB_DUMP_MIN`, default `5`; `DB_DUMP_EXPIRE`, default `30` days).
* **Maintenance Tasks** (`modules/Maintenance.sh`): Check missing Primary Keys and optimize fragmented tables (`FRAG_RATIO`, default `0.2`; `MIN_DATA_FREE`, default `100MB`).
* **Security Audit** (`modules/Security.sh`): Generate `0600` security audit reports in `audits/`.
* **Storage Engine Migration** (`modules/StorageEngine.sh`): Convert tables to a validated engine (default `InnoDB`) after a verified pre-migration backup.

### Updating

To update the tool to the latest version:

```bash
./MariaDB_SwissKnife.sh update
```

### Automation (Cron & Non-Interactive Mode)

All modules resolve paths relative to the suite directory automatically, so they can be run directly from any working directory or scheduled via `crontab -e`:

```cron
# Daily Backup at 02:00 AM
0 2 * * * /path/to/MariaDB_SwissKnife/modules/Backup.sh >> /path/to/MariaDB_SwissKnife/logs/backup.log 2>&1

# Weekly Maintenance (Sunday at 04:00 AM)
0 4 * * 0 /path/to/MariaDB_SwissKnife/modules/Maintenance.sh >> /path/to/MariaDB_SwissKnife/logs/maintenance.log 2>&1
```

You can also point any module to an external configuration file using `MARIADB_SWISSKNIFE_CONF=/path/to/MariaDB_SwissKnife.conf`.

## Running Tests

```bash
./tests/run_tests.sh
```

## Requirements

* `bash` (4.0+)
* `mariadb-client` (or `mysql-client`, providing `mariadb`/`mysql`, `mariadb-dump`/`mysqldump`, and optionally `mariadb-check`/`mysqlcheck`)
* Standard utilities: `find`, GNU `date`, `gzip` (optional, for compressed backups), `git` (for self-update)

## Directory Structure

```text
MariaDB_SwissKnife/
├── MariaDB_SwissKnife.sh       # Main menu & CLI entrypoint
├── modules/                    # Functional modules and shared helpers
│   ├── common.sh
│   ├── Setup.sh
│   ├── Backup.sh
│   ├── Maintenance.sh
│   ├── Security.sh
│   └── StorageEngine.sh
├── tests/                      # Automated test suite
│   ├── run_tests.sh
│   ├── test_common_and_setup.sh
│   ├── test_backup.sh
│   ├── test_maintenance.sh
│   ├── test_storage_engine.sh
│   └── verify_security.sh
├── config/                     # Runtime configuration & .mariadb-client.cnf (gitignored)
├── backups/                    # Default backup destination (gitignored)
├── audits/                     # Security audit reports (gitignored)
└── logs/                       # Log directory (gitignored)
```

## License

This project is licensed under the GNU General Public License v3.0 — see the [LICENSE](LICENSE) file for details.

## Disclaimer

These scripts are provided "as is" without warranty of any kind. Always test on a staging environment before running maintenance or migration operations on production databases.
