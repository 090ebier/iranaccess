# Smart Server Auto Tuner v7.0

PHP, LiteSpeed (lsws) and MySQL/MariaDB tuning, plus a backup/rollback manager, for servers that keep PHP under `/usr/local/php*/`.

Evolved from *php-tuner.sh* (author: Abolfazl Erfani).
https://github.com/090ebier/iranacces

> **Status:** v7.0 has 3 menus. **Database tuning is marked beta** and is expected to change as the script grows.

---

## Table of contents

1. [Overview](#1-overview)
2. [Requirements and quick start](#2-requirements-and-quick-start)
3. [Workflow](#3-workflow)
4. [Resource overview](#4-resource-overview)
5. [Menu 1: PHP tuning](#5-menu-1-php-tuning)
6. [Menu 2: Database tuning (beta)](#6-menu-2-database-tuning-beta)
7. [Menu 3: Backup / rollback manager](#7-menu-3-backup--rollback-manager)
8. [Safety and security precautions](#8-safety-and-security-precautions)
9. [Known limitations](#9-known-limitations)
10. [Troubleshooting](#10-troubleshooting)
11. [Changes from v6.0](#11-changes-from-v60)

---

## 1. Overview

On start the script shows a resource overview, then one menu:

```
1) PHP tuning
2) Database tuning (beta)
3) Backup / rollback manager
```

| Menu | What it changes | Restarts a service? |
|------|-----------------|---------------------|
| 1 PHP tuning | `php.ini`, and on LiteSpeed also `httpd_config.xml` | Yes (see 5.4) |
| 2 Database tuning (beta) | `my.cnf` | **Never.** It only tells you to restart the DB yourself |
| 3 Backup / rollback | Restores a chosen backup of any of the above | PHP/lsws: asks; database: never |

No monitoring, no daemon. The script runs once and exits. Everything it does is a handful of fast commands.

## 2. Requirements and quick start

- Root, bash 4.0+, systemd, GNU `sed` / `awk` / `grep` / coreutils
- Optional: `xmllint` (validates the LiteSpeed XML), `my_print_defaults` (shows the effective database config), `redis-cli` (Redis RAM reserve)

```bash
chmod +x smart_server_tuner_v7.sh
./smart_server_tuner_v7.sh --dry-run    # shows diffs, changes nothing
./smart_server_tuner_v7.sh              # real run
```

| Option | Meaning |
|--------|---------|
| `-n`, `--dry-run` | Show a diff for every file; write nothing, restart nothing |
| `-h`, `--help` | Usage |

(`TUNER_ROOT=/some/dir` makes the script work on a copy of the file tree under that directory and skips the root check. It exists for testing only.)

## 3. Workflow

```
 resource overview (available / used / services using RAM)
        |
 main menu: 1 PHP   2 Database   3 Backup manager
        |
 1 PHP:  detect stack -> LSWS or php-fpm path -> mode -> backup -> edit -> restart
 2 DB:   find my.cnf -> current vs profiles -> pick profile -> backup -> edit -> "restart it yourself"
 3 Mgr:  pick section -> numbered backups -> pick one -> diff -> confirm -> safe restore
```

## 4. Resource overview

Shown before the menu, from a single `free` and a single `ps`:

- **Available:** CPU cores, total RAM, swap (container/cgroup limits are used when lower than the host's)
- **Used:** used and available RAM right now
- **Services using RAM:** current memory of the main consumers, grouped by service, with values. Examples: LiteSpeed/httpd/nginx, lsphp/php-fpm, mysqld/mariadbd, Redis, memcached, clamd, mail, Java, Docker
- **Stack:** control panel, web server(s) and PHP handler as detected

This is a snapshot, not monitoring.

**Tunable RAM** (used by LiteSpeed limits and database profiles):

```
OS reserve     = max(10% of RAM, 512 MB)
Other services = current RAM of the services above, minus the component being tuned
                 (+ Redis maxmemory / memcached -m headroom)
Manual reserve = optional extra MB you type (e.g. Docker containers)
Tunable RAM    = RAM - OS reserve - other services - manual reserve     (floor 256 MB)
```

## 5. Menu 1: PHP tuning

### 5.1 Stack detection

| Detected stack | What the script does |
|----------------|----------------------|
| **LiteSpeed (lsws / lsphp)** | Asks for the mode, edits `php.ini` **and** the LiteSpeed XML limits |
| **Apache + php-fpm** or **nginx + Apache + php-fpm** | Same as v6.0: asks for the mode and edits `php.ini` only |

No DirectAdmin configuration and no php-fpm `pm.*` pool values are touched.

`php.ini` is used by lsphp and php-fpm alike (`/usr/local/phpXX/lib/php.ini`). The LiteSpeed XML does not hold PHP directives; it controls how LiteSpeed runs and limits lsphp.

### 5.2 Modes (PHP values)

Keys set in every mode: `memory_limit`, `post_max_size`, `upload_max_filesize`, `max_execution_time`, `max_input_time`, `max_input_vars`, `max_file_uploads`, `default_socket_timeout`, `session.gc_maxlifetime`, plus `date.timezone`. A missing key is appended; a commented-out key (`;date.timezone =`) is replaced.

**Auto** picks a tier from RAM:

| Value | LOW (< 2 GB) | MEDIUM (2-8 GB) | HIGH (8 GB+) |
|-------|--------------|-----------------|--------------|
| memory_limit | 1024M | 1536M | 2048M |
| post_max_size | 256M | 512M | 768M |
| upload_max_filesize | 256M | 512M | 768M |
| max_execution_time | 300 | 300 | 300 |
| max_input_time | 400 | 450 | 500 |
| max_input_vars | 8000 | 12000 | 20000 |
| max_file_uploads | 100 | 200 | 300 |
| default_socket_timeout | 180 | 240 | 300 |
| session.gc_maxlifetime | 14400 | 21600 | 28800 |

**Profile** (you choose, default Balanced):

| Value | 1 Performance | 2 Balanced | 3 Secure |
|-------|---------------|-----------|----------|
| Intended for | High traffic / heavy sites | Most servers | Shared or limited servers |
| memory_limit | 4096M | 2048M | 512M |
| post_max_size | 1024M | 768M | 128M |
| upload_max_filesize | 1024M | 768M | 128M |
| max_execution_time | 600 | 300 | 120 |
| max_input_time | 600 | 450 | 150 |
| max_input_vars | 30000 | 12000 | 3000 |
| max_file_uploads | 300 | 200 | 50 |
| default_socket_timeout | 300 | 240 | 90 |
| session.gc_maxlifetime | 43200 | 21600 | 7200 |

**Custom** asks for every value; Enter accepts the default:

| Prompt | Default |
|--------|---------|
| memory_limit | 1024M |
| post_max_size | 256M |
| upload_max_filesize | 256M |
| max_execution_time | 300 |
| max_input_time | 400 |
| max_input_vars | 8000 |
| max_file_uploads | 100 |
| default_socket_timeout | 180 |
| session.gc_maxlifetime | 14400 |

Custom values are written as typed and are not range-checked. Check with `--dry-run` first.

**Timezone** (default `Asia/Tehran`) must match `^[A-Za-z0-9_+/-]+$` and exist in `/usr/share/zoneinfo`. **Target versions:** Enter or `all`, or a list such as `74 81 83` (`7.4`, `8.1`, `php81` also accepted).

### 5.3 LiteSpeed XML limits (LiteSpeed stack only)

File: `/usr/local/lsws/conf/httpd_config.xml` (LiteSpeed Enterprise). OpenLiteSpeed uses `.conf` and is skipped with a warning. **Values are only raised, never lowered.**

Inside `<tuning>` (added if missing):

| Tag | Target |
|-----|--------|
| `maxConnections` | tunable RAM < 1 GB: 2000, < 3 GB: 5000, < 6 GB: 10000, < 12 GB: 15000, else 20000, capped at half of LiteSpeed's hard open-files limit |
| `maxSSLConnections` | same as `maxConnections` |
| `maxKeepAliveReq` | 10000 |
| `inMemBufSize` | clamp(tunable RAM / 40, 60, 512) MB |
| `totalInMemCacheSize` | clamp(tunable RAM / 60, 20, 256) MB |
| `totalMMapCacheSize` | 2 x `totalInMemCacheSize` |

Raised only where they already exist:

| Tag / variable | Target |
|----------------|--------|
| `maxReqBodySize` | `post_max_size` + 64 MB (max 2047M), so uploads do not hit a 413 |
| `maxConns`, `LSAPI_CHILDREN=` | estimated PHP workers = clamp(tunable RAM x 70% / 100 MB, 8, 400) |
| `phpSuExecMaxConn` | clamp(workers / 4, 5, 50) |

The XML is validated with `xmllint` when available; if invalid, the backup is restored at once. `admin_config.xml`, vhost configs and templates are never touched.

### 5.4 Restart

| Stack | Restart after editing |
|-------|-----------------------|
| LiteSpeed | lsphp processes (any process name starting with `lsphp`) get SIGTERM; if any remain after about 3 seconds they get `-9`. LiteSpeed respawns workers with the new `php.ini`. Because `httpd_config.xml` is only read at startup, a graceful `lswsctrl restart` runs first whenever the XML was edited (skipped if LiteSpeed is not running) |
| Apache/nginx + php-fpm | php-fpm units restarted, httpd/nginx reloaded gracefully |

If a restart fails, the PHP and LiteSpeed files of this run are restored from their backups and the restart is tried once more.

## 6. Menu 2: Database tuning (beta)

### 6.1 Finding the config

The script looks for the config in `/etc/my.cnf` and `/etc/mysql/my.cnf` (symlinks are resolved). If none exists it asks:

```
No my.cnf found. Create /etc/my.cnf? [Y/n]
```

### 6.2 Current values vs profiles

When the file exists, the script prints the values it currently sets and compares them with the three profiles:

```
Setting                    Current      Conservative  Balanced   Performance
innodb_buffer_pool_size    512M         1024M         1664M      2496M
max_connections            151          154           289        477
tmp_table_size             (default)    128M          128M       128M
...
```

- **Current** is read from the config files, not from the running server. `my_print_defaults` shows the merged result of all included files when it exists; otherwise the main file is parsed. A setting not in any file shows as `(default)`.
- No database login is made, so no credentials are needed and the live server is never queried.
- If a profile value is lower than a value you set now (for example `max_connections`), the script marks it with a warning before you choose.

### 6.3 Profiles

A profile decides how much of the tunable RAM the database may use. All sizes are derived from that budget:

| Profile | Database budget |
|---------|-----------------|
| Conservative | 25% of tunable RAM |
| Balanced | 40% of tunable RAM |
| Performance | 60% of tunable RAM (for database-heavy servers; PHP needs RAM too) |

| Setting | Rule |
|---------|------|
| `innodb_buffer_pool_size` | 60% of the budget, at least 128M, rounded down to a safe multiple |
| `innodb_buffer_pool_instances` | MySQL and MariaDB < 10.5 only: min(cores, 8) when the pool is 1 GB or more, else 1 |
| `innodb_log_file_size` | pool / 4, between 64M and 2G (MariaDB and MySQL < 8.0.30) |
| `innodb_redo_log_capacity` | pool / 2, between 256M and 4G (MySQL 8.0.30+, used instead of the line above) |
| `innodb_log_buffer_size` | 16M below 4 GB RAM, else 64M |
| `innodb_flush_method` | `O_DIRECT` |
| `max_connections` | min(tier ceiling, (budget - pool - key buffer - log buffer - 128MB) / 3MB), at least 50 |
| `thread_cache_size` | cores x 8, between 16 and 64 |
| `table_open_cache` / `table_definition_cache` | from the tier table; definition = half of open cache, 1000-4000 |
| `tmp_table_size`, `max_heap_table_size` | from the tier table |
| `key_buffer_size` | < 1.5 GB RAM: 16M, < 4 GB: 32M, < 16 GB: 64M, else 128M |
| `performance_schema` | `OFF` only below 2 GB RAM |

Tier table (by total RAM):

| RAM | max_connections ceiling | tmp / heap table | table_open_cache |
|-----|-------------------------|------------------|------------------|
| < 1.5 GB | 100 | 32M | 2000 |
| < 4 GB | 200 | 64M | 4000 |
| < 8 GB | 300 | 128M | 6000 |
| < 16 GB | 500 | 128M | 8000 |
| 16 GB+ | 800 | 256M | 10000 |

Not touched: `innodb_flush_log_at_trx_commit`, binary logging, the query cache, `skip_name_resolve`, per-session buffers, `max_allowed_packet`. These are rule-of-thumb starting points, not benchmarked values.

### 6.4 Applying

1. The file is backed up, then a marked block is written at the end:

   ```ini
   # BEGIN smart-php-tuner (...)
   [mysqld]
   ...
   # END smart-php-tuner
   ```

   Re-running replaces only that block. The last occurrence of an option wins, so the block overrides older values above it.
2. On MySQL 8.0.16+ the result is checked with `mysqld --validate-config`; if rejected, the backup is restored.
3. **The database is never restarted by the script.** It ends with:

   ```
   Config saved. Restart when it is safe to do so:  systemctl restart mysql   (or mariadb / mysqld)
   ```

Because a wrong value only shows up at the next restart, keep the backup and read the validation result. MariaDB has no validate command, so test the restart in a maintenance window.

## 7. Menu 3: Backup / rollback manager

1. **Choose a section:** PHP (a PHP version), LiteSpeed XML, or database config.
2. **Pick from a numbered list**, newest first (ordered by the timestamp in the file name), with date, type and size. Backups made by earlier restores (`.pre-restore-*`) are listed too.
3. **Review** a short diff between the current file and the chosen backup, then confirm.
4. **Safe restore:**
   - the current file is first saved as `<file>.pre-restore-<timestamp>`, so a restore can itself be undone (if that name exists, `-1`, `-2` ... is appended; nothing is ever overwritten)
   - the backup is copied to a temp file in the same directory, given the owner and mode of the current file, and renamed over it, so an interruption never leaves a half-written config
5. **Service handling:** PHP and LiteSpeed offer the same restart as tuning; for the database it only tells you to restart it yourself.

Backups are created automatically before every edit:

| Component | Backup name |
|-----------|-------------|
| PHP | `/usr/local/php<ver>/lib/php.ini.backup-<YYYY-MM-DD-HHMMSS>` |
| LiteSpeed | `/usr/local/lsws/conf/httpd_config.xml.backup-<timestamp>` |
| Database | `<my.cnf>.backup-<timestamp>` |

## 8. Safety and security precautions

- **Root check, `--dry-run` and confirmation.** Nothing is edited before you confirm.
- **Backup first, always** (`cp -p`, second-precision names). Rollback in a run only restores that run's backups.
- **Input checks.** Timezone is whitelisted and passed to PHP as an argument (v6.0 embedded it in `php -r`). PHP versions are reduced to digits. Menu input is matched against fixed lists. No `eval`, no network access.
- **No database credentials.** The database menu never connects to the server.
- **Safe edits.** Only `php.ini`, `httpd_config.xml` and `my.cnf` are edited; `sed -i --follow-symlinks`; temp files from `mktemp`; ownership and mode preserved.
- **LiteSpeed is raise-only**, and lsphp limits are only raised where they already exist.
- **Validation:** `xmllint` for the XML, `--validate-config` for MySQL 8.0.16+, restart checks for PHP and LiteSpeed.
- **Database never restarted automatically.**
- **Be aware:** large upload limits (768M-1024M) suit trusted uploads and widen the attack surface on public forms; use the Secure profile on exposed servers. Backups of `my.cnf` may contain passwords, so keep their permissions.

## 9. Known limitations

- Rollback only catches services that fail to start, not settings that start fine but misbehave. Use the manager for those.
- The backup list used by an in-progress run is in memory only. If the script is interrupted, restore with menu 3.
- **Overrides:** a `php_value` in a site's `.htaccess` or a vhost override can beat `php.ini`.
- LiteSpeed Enterprise only; `httpdWorkers` is not changed (license-dependent).
- Apache, nginx and php-fpm pool values (`pm.*`) are not tuned. No DirectAdmin configuration is used.
- The "current values" view shows the config files, not live variables.
- A PHP rebuild by the control panel can regenerate `php.ini`; re-run afterwards.
- The XML tag names follow the documented layout and have not been tested against every LiteSpeed version; check the dry-run diff.

## 10. Troubleshooting

| Symptom | What to check |
|---------|---------------|
| "LiteSpeed Enterprise not found" | `/usr/local/lsws/conf/httpd_config.xml` is missing (OpenLiteSpeed or custom path) |
| XML validation failed | The backup was restored automatically; check the dry-run diff |
| Web restart failed | The PHP and LiteSpeed files of this run were restored; check the LiteSpeed log or php-fpm unit |
| Uploads fail with 413 | LiteSpeed `maxReqBodySize` must be at least `post_max_size` |
| Database fails after restart | Restore the backup from menu 3, then check the service log for the unknown option |
| Values revert after a panel rebuild | Re-run the script |
| No change shown for LiteSpeed | Existing values are already higher (raise-only) |

## 11. Changes from v6.0

| Area | v6.0 | v7.0 |
|------|------|------|
| Menus | one mode menu with Backup Manager as item 4 | 3 menus: PHP, database, backup/rollback |
| Scope | php.ini only | php.ini + LiteSpeed XML + MySQL/MariaDB config |
| Startup | CPU and RAM line | resource overview with services and their memory |
| Stack | httpd/nginx/lsws check at restart time | stack detected up front; LiteSpeed and php-fpm paths |
| PHP modes and values | Auto / Profile / Custom | unchanged |
| Preview | none | `--dry-run` with diffs |
| Timezone check | embedded in `php -r` | whitelist, zoneinfo, argument passing |
| Commented ini keys | skipped | un-commented and set |
| Rollback | restored every `*.backup-*` file found | restores this run's backups; manager restores a chosen backup with a diff and a pre-restore copy |
| LiteSpeed restart | `pkill -9 lsws` and `lsphp` | lsphp stopped with SIGTERM (then `-9` if needed), graceful LiteSpeed restart when the XML changed |
| Database | none | profiles, config only, restart left to you |
| Error handling | `set -e` + global `ERR` trap | explicit checks |
