# Changelog

## v1.1.0 — pg_tle and force_ssl checks

- pg_tle check, all in the conf: `pg_tle_expected` and
  `pg_tle_extension` (default `pg_tle`). A Postgres server counts as
  OK only when pg_tle is in BOTH `shared_preload_libraries` and
  `rds.allowed_extensions` of its parameter group, else
  `NOT_IN_SHARED_PRELOAD` / `NOT_IN_ALLOWED_EXTENSIONS`. Aurora
  instances inherit their cluster's parameter group. Menu options 10
  and 11, `--query no-pg-tle` / `pg-tle-ok`.
- force_ssl check, all in the conf: `force_ssl_expected`,
  `force_ssl_parameter` (default `rds.force_ssl`) and
  `force_ssl_enabled_value` (default `1`). Statuses OK / NOT_ENABLED /
  UNKNOWN, N/A for non-Postgres engines. Menu options 12 and 13,
  `--query no-force-ssl` / `force-ssl-ok`.
- Both checks feed the non-compliant summary when expected, and the
  `pg_tle_status` / `force_ssl_status` columns in tables and CSV.
  Parameter groups are cached per run, so a shared group is read once.
- Note: both checks read the parameter group only. They prove the
  server is configured for pg_tle / SSL, not that `CREATE EXTENSION
  pg_tle` was run in a database or that a client actually uses SSL.
- README "Example use cases" section (10 cases): backup-tag audit,
  pg_tle rollout check, SSL compliance, Postgres 14 upgrade list,
  deletion-protection audit, one account / one region, Aurora global
  clusters, finding one server, feeding endpoints to pg_drop_users,
  and a weekly cron report.


## v1.0.0 — initial release

- Interactive RDS / Aurora fleet explorer (read-only): scan once
  across the AWS profiles and regions in the conf, then answer
  questions from the cached scan.
- Conf modelled on rds-backup-compliance's conf: every setting in
  one `key=value` file, `--check-config` validates it, CLI options
  override it for one run. Profiles from `~/.aws/config`; empty
  profile = the current login / jump box IAM role.
- Backup tags, all in the conf: `AWSBackup` must be present with an
  enabled value (`true,yes,enabled,1`) and `AWSBackupWindow` must be
  present, else `MISSING_BACKUP_TAG` / `BACKUP_DISABLED` /
  `MISSING_WINDOW_TAG`.
- Deletion protection queries (OFF / ON) and
  `deletion_protection_expected` for the non-compliant summary.
- Aurora global clusters: `ignore_global_secondary=yes` (default)
  skips clusters and member instances in a secondary region, so
  they do not show up as missing backup tags.
- Menu (9 queries) plus non-interactive `--query` for scripts and
  cron, CSV and `servers.txt` export (endpoints for pg_drop_users),
  `--load-scan` to reuse a saved scan, `--scan-only`,
  `--list-profiles`.
- Offline tests with a fake `aws` stub; CI runs shellcheck and
  `bash -n`.
