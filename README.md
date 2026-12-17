# rds_fleet_explorer

Interactive, read-only RDS / Aurora fleet explorer for a jump box
that has read access to several AWS accounts through an IAM role.

It scans every profile × region once, then lets you ask questions
from that scan — which servers are missing backup tags, which have
deletion protection off, which run Postgres 14, and so on — without
calling AWS again for each question.

## Quick start

```bash
git clone https://github.com/manideepgrandhi/rds_fleet_explorer.git
cd rds_fleet_explorer
chmod +x rds_fleet_explorer.sh

# 1. Edit rds_fleet_explorer.conf once: profiles, regions, backup
#    tag keys, deletion protection, global-secondary handling.
#    It is modelled on rds-backup-compliance's conf: every setting
#    lives in the file, key=value, one per line.

# 2. Check the conf without calling AWS.
./rds_fleet_explorer.sh --check-config

# 3. Run it. It scans, then shows the interactive menu.
./rds_fleet_explorer.sh
```

## How it works

1. **Scan.** For each profile in the conf (empty = the current
   login, e.g. the jump box IAM role), `sts get-caller-identity`
   gives the account id. For each region it calls
   `describe-db-clusters`, `describe-db-instances`,
   `describe-global-clusters`, and `list-tags-for-resource` for
   every resource. One JSON record per cluster / instance is kept
   in memory (and saved to `reports/` when `save-scan=yes`).
2. **Ask.** The menu, or a single `--query` for scripts and cron,
   filters that scan with `jq`. No more AWS calls per question.
3. **Export.** Any result can be exported to CSV, or to a
   `servers.txt` of endpoints that `pg_drop_users` can use.

## The menu

| # | Query | What it shows |
| --- | --- | --- |
| 1 | All servers | Every cluster and instance scanned |
| 2 | Servers without backup tags | `backup_status` is not OK — see below |
| 3 | Servers with backup tags OK | `AWSBackup` enabled and `AWSBackupWindow` present |
| 4 | Deletion protection OFF | `DeletionProtection` is false |
| 5 | Deletion protection ON | `DeletionProtection` is true |
| 6 | Postgres version | You type the version (default 14) |
| 7 | Aurora global clusters | Clusters in a global database, primary and secondary |
| 8 | Search by identifier / tag | Free text, identifier or tag value |
| 9 | Non-compliant summary | Backup tag not OK, deletion protection off, pg_tle missing, or force_ssl off, where each is expected |
| 10 | Servers without pg_tle | pg_tle not in both `shared_preload_libraries` and `rds.allowed_extensions` |
| 11 | Servers with pg_tle OK | pg_tle in both places |
| 12 | Servers without force_ssl | `rds.force_ssl` not set to 1 |
| 13 | Servers with force_ssl OK | `rds.force_ssl` is 1 |
| 0 | Quit | |

Non-interactive form of the same queries:

```bash
./rds_fleet_explorer.sh --query no-backup-tag --format csv -o ./reports
./rds_fleet_explorer.sh --query pg-version --pg-version 14
./rds_fleet_explorer.sh -P prod,nonprod --all-regions --query deletion-off
./rds_fleet_explorer.sh --query non-compliant --non-compliant-only
```

## Example use cases

All examples use fake profile names (`prod`, `nonprod`) and fake
server names. The interactive menu does the same thing — pick the
option number instead of typing the `--query`.

### 1. Morning backup-tag audit across all accounts

Find every server whose backup tags are not OK, and save the list
for the team:

```bash
./rds_fleet_explorer.sh --query no-backup-tag --format csv -o ./reports
# reports/rds_fleet_explorer_<timestamp>_no-backup-tag.csv
```

Open the CSV, or run the same check interactively and pick option 2.
A server appears here when its `AWSBackup` tag is missing, set to
`false`, or its `AWSBackupWindow` tag is missing.

### 2. Check pg_tle before rolling it out

You have put pg_tle on all servers. Find the ones where it is not
actually usable yet:

```bash
./rds_fleet_explorer.sh --query no-pg-tle --format csv -o ./reports
```

`NOT_IN_SHARED_PRELOAD` means the parameter group needs
`shared_preload_libraries` updated (and a reboot);
`NOT_IN_ALLOWED_EXTENSIONS` means `rds.allowed_extensions` needs
`pg_tle` added. Option 11 shows the servers that are already OK.

### 3. SSL compliance check

Find every Postgres server that does not force SSL:

```bash
./rds_fleet_explorer.sh --query no-force-ssl
```

Those are the servers whose parameter group still has
`rds.force_ssl` at `0`. Option 13 lists the ones already on.

### 4. Postgres 14 fleet before an upgrade

List everything still on Postgres 14, to plan the upgrade to 15
or 16:

```bash
./rds_fleet_explorer.sh --query pg-version --pg-version 14
```

Or interactively, option 6, then type `14`. The same works for
any version, e.g. `--pg-version 15`.

### 5. Deletion protection off — safety audit

Before any decommissioning work, find the servers that could be
deleted by accident:

```bash
./rds_fleet_explorer.sh -P prod --all-regions --query deletion-off
```

Option 5 lists the protected ones instead.

### 6. One account, one region — quick check

You do not always want the whole fleet. Scope it down for one run:

```bash
./rds_fleet_explorer.sh -P prod -r us-east-1 --query non-compliant
```

The `-P` / `-r` flags override the conf for that run only; the
conf itself is unchanged.

### 7. Aurora global clusters

See the global databases, primary and secondary together (the
secondaries are skipped by default — set
`ignore_global_secondary=no` in the conf to include them):

```bash
./rds_fleet_explorer.sh --query global
```

### 8. Find one server

Search by identifier or by a tag value, interactively with
option 8, or non-interactively from the full list:

```bash
./rds_fleet_explorer.sh --query all --format csv -o ./reports
grep -i "aurora-prd" reports/rds_fleet_explorer_*_all.csv
```

### 9. Feed the leaver cleanup into pg_drop_users

You have a list of users to drop. First get the endpoints of the
servers that need it — here, every Postgres 14 server. Run it
interactively, choose option 6, type `14`, then export with
`[s]ervers.txt` at the prompt:

```bash
./rds_fleet_explorer.sh
# 6 -> 14 -> s
# reports/servers_pg-version_<timestamp>.txt
```

Then run `pg_drop_users` with that file:

```bash
./pg_drop_users.sh --servers-file reports/servers_pg-version_<timestamp>.txt -u alice --dry-run
```

The CSV export (`--query pg-version --pg-version 14 --format csv`)
has the same endpoints in its `endpoint` column, if you would
rather build the list from that.

### 10. Weekly report from cron

Run it non-interactively every week and keep the CSV. The scan
is saved to `reports/` (`save-scan=yes`), so you can replay the
same scan later without calling AWS again:

```bash
# crontab: 0 8 * * 1 /path/to/rds_fleet_explorer.sh --query non-compliant --format csv -o /path/to/reports
./rds_fleet_explorer.sh --load-scan reports/rds_fleet_explorer_<timestamp>.jsonl --query no-backup-tag
```

## Backup tags — `AWSBackup` and `AWSBackupWindow`

A server counts as backup-tagged (`backup_status = OK`) only when
both of these hold:

- the `AWSBackup` tag is present **and** its value is one of
  `backup_tag_enabled_values` in the conf (default
  `true,yes,enabled,1`, case-insensitive), and
- the `AWSBackupWindow` tag is present.

Otherwise it is one of:

- `MISSING_BACKUP_TAG` — no `AWSBackup` tag at all
- `BACKUP_DISABLED` — the tag is present but its value is not an
  enabled value (e.g. `false`, `no`)
- `MISSING_WINDOW_TAG` — `AWSBackup` is enabled, but there is no
  `AWSBackupWindow` tag

All three keys live in the conf, so if your tag keys or enabled
values change, edit the conf — never the script:

```text
backup_tag_key=AWSBackup
backup_tag_enabled_values=true,yes,enabled,1
backup_window_tag_key=AWSBackupWindow
required_tags=AWSBackup,AWSBackupWindow
```

## pg_tle and force_ssl

Both are checked from the **parameter group only** — no database
connection is made, so this script needs no DB password. That means
they prove the server is *configured* for pg_tle / SSL, not that
`CREATE EXTENSION pg_tle` was run in a database, or that a client
actually connects over SSL.

**pg_tle** is usable on a Postgres server only when it is in both:

- `shared_preload_libraries`, and
- `rds.allowed_extensions`

of the parameter group (the DB cluster parameter group for Aurora,
the DB parameter group for RDS Postgres; an Aurora instance inherits
its cluster's group). Otherwise the status is one of:

- `NOT_IN_SHARED_PRELOAD` — not in `shared_preload_libraries`
- `NOT_IN_ALLOWED_EXTENSIONS` — not in `rds.allowed_extensions`
- `UNKNOWN` — the parameter group could not be read

Non-Postgres engines show `N/A`.

**force_ssl** is the `rds.force_ssl` parameter (value `1` = on).
Status is `OK`, `NOT_ENABLED`, or `UNKNOWN`; non-Postgres engines
show `N/A`.

All of it lives in the conf:

```text
pg_tle_expected=yes
pg_tle_extension=pg_tle
force_ssl_expected=yes
force_ssl_parameter=rds.force_ssl
force_ssl_enabled_value=1
```

With `pg_tle_expected=yes` / `force_ssl_expected=yes` (the defaults),
a Postgres server missing either counts as non-compliant in the
summary and in query 9. Set either to `no` and it is only shown in
its own queries. Parameter groups are read once per run and cached,
so a group shared by many servers costs one AWS call.

```bash
./rds_fleet_explorer.sh --query no-pg-tle --format csv -o ./reports
./rds_fleet_explorer.sh --query no-force-ssl
```

## Deletion protection

`deletion_protection_expected=yes` (the default) means a server
with `DeletionProtection` off counts as non-compliant in the
summary and in query 9. Set it to `no` and deletion protection
is only shown in queries 4 and 5, never in the summary count.

## Aurora global clusters

A cluster in a global database is `primary` in its writer region
and `secondary` in the other regions. Secondaries keep no local
backups of their own, so with the default

```text
ignore_global_secondary=yes
```

clusters **and** their member instances in a secondary region are
skipped during the scan (counted separately in the summary, and
logged). Set it to `no` to include them like any other server.
The role comes from `describe-global-clusters`; if that call is
denied, clusters show as `primary` / `standalone` and are not
skipped.

## Configuration — `rds_fleet_explorer.conf`

`key=value`, read as text, never executed. Every key must be
present; a missing key stops the run with the list of missing
keys. CLI options override it for one run. It follows the same
style as `rds-backup-compliance`'s conf: `profile`,
`all-regions`, `region`, `engine`, `identifier` under
*Accounts and regions*; the backup-tag keys under *Backup tags*;
`deletion_protection_expected`; `ignore_global_secondary`;
`format`, `output-dir`, `tz`, `non-compliant-only`, `save-scan`,
`log-file` under *Output*; account names as
`111111111111 = prod-payments`; `aws-timeout`, `max-attempts`,
`prefix` under *Advanced*.

- `profile` — comma-separated AWS CLI profiles, one per account.
  Empty = the current login (jump box IAM role).
- `all-regions` — `yes` scans every enabled region (needs
  `ec2:DescribeRegions`); `no` scans only `region=` (empty =
  the profile's default region).
- `engine`, `identifier` — comma-separated globs to filter the
  scan, e.g. `aurora-*,postgres`.
- `format` — `text,csv`. CSV files go to `output-dir`.
- `pg_tle_expected`, `pg_tle_extension`, `force_ssl_expected`,
  `force_ssl_parameter`, `force_ssl_enabled_value` — see
  *pg_tle and force_ssl* above.
- `save-scan` — `yes` saves the raw scan as
  `<prefix>_<timestamp>.jsonl` in `output-dir`, for a later
  `--load-scan FILE` run with no AWS calls.

## Accounts and regions

Profiles come from `~/.aws/config` — the script never asks for
keys. List what it can see with:

```bash
./rds_fleet_explorer.sh --list-profiles
```

IAM needed, read-only: `sts:GetCallerIdentity`,
`rds:DescribeDBClusters`, `rds:DescribeDBInstances`,
`rds:DescribeGlobalClusters`, `rds:DescribeDBParameters`,
`rds:DescribeDBClusterParameters`, `rds:ListTagsForResource`, and
`ec2:DescribeRegions` only when `all-regions=yes`.

## Output

- Text tables on screen, with counts.
- CSV: `account,account_name,region,profile,type,identifier,
  engine,engine_version,status,endpoint,instance_class,multi_az,
  deletion_protection,global_cluster,global_role,backup_tag,
  backup_window_tag,backup_status,pg_tle_status,force_ssl_status`.
- `servers.txt`: endpoints from the current result, one per
  line, for `pg_drop_users`.
- Scan file: `<prefix>_<timestamp>.jsonl` in `output-dir`
  when `save-scan=yes`; reuse it with `--load-scan FILE`.

## Testing

```bash
bash -n rds_fleet_explorer.sh
bash ./tests/test_offline.sh
```

The tests use a fake `aws` stub, so they need no real AWS
account. They check `--check-config`, the backup-tag statuses,
deletion protection, Postgres 14 filtering, global-secondary
skipping, and CSV / servers.txt export. CI runs `shellcheck`
and `bash -n` on every push.

## License

MIT. See `LICENSE`.
