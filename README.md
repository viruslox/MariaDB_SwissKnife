# MariaDB SwissKnife

A Bash suite for MariaDB/MySQL database administration, maintenance, and security auditing.
Designed for Linux environments, it provides a centralized configuration approach to manage backups, maintenance checks, storage engine migrations, and read-only security audits.

## Dependencies

* `Linux` & `Bash` (4.0+)
* `mariadb-client` (or `mysql-client`, providing `mariadb`/`mysql`, `mariadb-dump`/`mysqldump`, and optionally `mariadb-check`/`mysqlcheck`)
* `gzip` (optional, for compressing dumps)
* `find` and GNU `date` (standard on Linux)

## Installation & Setup

1. **Clone the repository:**
   ```bash
   git clone https://github.com/viruslox/MariaDB_SwissKnife.git
   cd MariaDB_SwissKnife
   chmod +x *.sh
   ```

2. **Configuration:**
   Run the setup script to detect installed binaries, verify connectivity, and store configuration locally:
   ```bash
   ./setup.sh
   ```
   * Non-secret settings (binary paths, default database, backup/audit directories, thresholds) are written to `mariadb.conf` (`chmod 600`).
   * Credentials are stored in `.mariadb-client.cnf` (`chmod 600`) and passed to client tools via `--defaults-extra-file`, so passwords are never exposed on the command line (`ps aux`) or broken by special characters.
   * Both files are excluded in `.gitignore`. You can also point scripts to an external configuration file using `MARIADB_SWISSKNIFE_CONF=/path/to/mariadb.conf`.

## Usage

All scripts resolve their own directory automatically, so they can be executed from any working directory (including `cron`).

### Backup & Retention

Performs logical dumps (`mariadb-dump` / `mysqldump` with `--single-transaction --routines --triggers`). Backs up all databases accessible to the configured user (skipping `information_schema`, `performance_schema`, and `sys`), or falls back to `DATABASE` if `SHOW DATABASES` is restricted.

Retention is enforced **per database**: the newest `DB_DUMP_MIN` backups of each database are always preserved regardless of age, and older backups beyond `DB_DUMP_MIN` are removed once older than `DB_DUMP_EXPIRE` days. Retention is skipped for any database whose current backup failed.

```bash
./Backup_strategy.sh
```

Config: adjust `BACKUP_DIR`, `DB_DUMP_MIN` (minimum copies per DB), and `DB_DUMP_EXPIRE` (days) in `mariadb.conf`.

### Security Audit

Generates a `chmod 600` text report in `AUDIT_DIR` (default `~/db_audits`) checking for:
* Active accounts with empty passwords (version-aware for MariaDB and MySQL, excluding roles, locked accounts, and socket/external auth plugins)
* Anonymous users
* Non-local `root` accounts
* Wildcard-host (`%`) accounts with `SUPER` or `GRANT` privileges

```bash
./Security_Audit.sh
```

### Maintenance Routine

Performs a health check on `DATABASE`:
* **Index Check**: alerts on base tables missing Primary Keys.
* **Defragmentation**: checks `data_free` against `MIN_DATA_FREE` (default: 100MB) and `data_free / (data_length + index_length)` against `FRAG_RATIO` (default: `0.2`), skipping InnoDB tables if `innodb_file_per_table` is `OFF`, and inspecting `OPTIMIZE TABLE` status rows for errors.

```bash
./Maintenance.sh
```

### Storage Engine Migration

Converts base tables in `DATABASE` to a validated target storage engine (default: `InnoDB`). Skips tables already using the target engine, warns and asks for confirmation before migrating to non-transactional engines (such as `Aria` or `MyISAM`), requires a verified pre-migration backup in `BACKUP_DIR` before altering any table, and runs `mariadb-check --analyze` afterward.

```bash
./Update_Storage_Engine.sh
```

## Automating via Cron

Since scripts locate `mariadb.conf` relative to their own path and authenticate via `--defaults-extra-file`, they can be scheduled directly via `crontab -e`:

```cron
# Daily Backup at 02:00 AM
0 2 * * * /path/to/MariaDB_SwissKnife/Backup_strategy.sh >> /var/log/db_backup.log 2>&1

# Weekly Maintenance (Sunday at 04:00 AM)
0 4 * * 0 /path/to/MariaDB_SwissKnife/Maintenance.sh >> /var/log/db_maint.log 2>&1
```

## License

This project is licensed under the GNU General Public License v3.0 — see the [LICENSE](LICENSE) file for details.

## Disclaimer

These scripts are provided "as is" without warranty of any kind. Always test on a staging environment before running maintenance or migration operations on production databases.
