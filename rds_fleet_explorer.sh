#!/usr/bin/env bash
# rds_fleet_explorer.sh - interactive RDS / Aurora fleet explorer (v1.1.0)
#
# Read-only. Scans RDS instances and Aurora clusters across the AWS
# profiles in ~/.aws/config (one profile per account, or the jump box
# IAM role when no profile is given), then answers questions from the
# scan: which servers are missing backup tags, which have deletion
# protection off, which run a given Postgres version, and so on.
#
# Flow:
#   1. Load rds_fleet_explorer.conf (every setting lives there;
#      command-line options override it for one run).
#   2. Scan once: for every profile x region, describe-db-clusters,
#      describe-db-instances, describe-global-clusters and
#      list-tags-for-resource. For Postgres servers the parameter
#      group is also read, to check the pg_tle extension is in
#      shared_preload_libraries and rds.allowed_extensions, and that
#      rds.force_ssl is on.
#      Aurora global secondaries are skipped
#      when ignore_global_secondary=yes in the conf.
#   3. Interactive menu, or a single --query for scripts / cron.
#      Results can be exported to CSV or to a servers.txt that
#      pg_drop_users can use.
#
# IAM needed (read-only): sts:GetCallerIdentity, rds:DescribeDBClusters,
# rds:DescribeDBInstances, rds:DescribeGlobalClusters,
# rds:DescribeDBParameters, rds:DescribeDBClusterParameters,
# rds:ListTagsForResource, ec2:DescribeRegions (only with all-regions=yes).
#
# After cloning, run:  chmod +x rds_fleet_explorer.sh
set -euo pipefail

SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="1.1.0"
RUN_ID="$(date -u '+%Y%m%d_%H%M%S')"

# ---------------------------------------------------------------------------
# Defaults - the conf file must set every key; these are only fallbacks
# used before the conf is loaded, and --check-config reports them.
# ---------------------------------------------------------------------------
PROFILE_CFG=""
ALL_REGIONS="no"
REGION_CFG=""
ENGINE_CFG=""
IDENTIFIER_CFG=""
BACKUP_TAG_KEY="AWSBackup"
BACKUP_TAG_ENABLED_VALUES="true,yes,enabled,1"
BACKUP_WINDOW_TAG_KEY="AWSBackupWindow"
REQUIRED_TAGS="AWSBackup,AWSBackupWindow"
DELETION_PROTECTION_EXPECTED="yes"
PG_TLE_EXPECTED="yes"
PG_TLE_EXTENSION="pg_tle"
FORCE_SSL_EXPECTED="yes"
FORCE_SSL_PARAMETER="rds.force_ssl"
FORCE_SSL_ENABLED_VALUE="1"
IGNORE_GLOBAL_SECONDARY="yes"
FORMAT_CFG="text,csv"
OUTPUT_DIR="./reports"
TZ_NAME="Asia/Kolkata"
NON_COMPLIANT_ONLY="no"
AWS_TIMEOUT="30"
MAX_ATTEMPTS="5"
PREFIX="rds_fleet_explorer"
LOG_FILE="./reports/run.log"
SAVE_SCAN="yes"

CONF_FILE=""
CONF_FILE_SET=false
CLI_PROFILE=""
CLI_REGION=""
CLI_ALL_REGIONS=""
CLI_ENGINE=""
CLI_IDENTIFIER=""
CLI_FORMAT=""
CLI_OUTPUT_DIR=""
QUERY=""
PG_VERSION=""
LOAD_SCAN=""
SCAN_ONLY=false
CHECK_CONFIG=false
LIST_PROFILES=false
VERBOSE=false

declare -A ACCOUNT_NAMES=()   # 12-digit account id -> friendly name

# Colours (disabled automatically if not a TTY)
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    YELLOW='\033[1;33m'
    BOLD='\033[1m'
    NC='\033[0m'
else
    RED=''
    YELLOW=''
    BOLD=''
    NC=''
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: $SCRIPT_NAME [OPTIONS]

Interactive RDS / Aurora fleet explorer. Scans every profile x region
once, then answers questions from that scan. Read-only.

Accounts and regions (all in the conf file; CLI overrides for one run):
  -P, --profile LIST     AWS CLI profiles, comma-separated, one per
                         account (default: the conf profile value;
                         empty = the current login / jump box IAM role)
  -r, --region LIST      Regions, comma-separated (replaces all-regions)
      --all-regions      Scan every enabled region
      --no-all-regions   Scan only the conf region(s)
  -e, --engine LIST      Engine globs, e.g. aurora-*,postgres
  -i, --identifier LIST  Identifier globs
      --conf FILE        Conf file (default: rds_fleet_explorer.conf
                         next to the script, then current directory)
      --check-config     Validate the conf file and exit, no AWS calls
      --list-profiles    List profiles found in ~/.aws/config and
                         ~/.aws/credentials, then exit

Queries:
      --query NAME       Run one query and exit: all, no-backup-tag,
                         backup-tag-ok, deletion-off, deletion-on,
                         pg-version, global, search, non-compliant,
                         no-pg-tle, pg-tle-ok, no-force-ssl,
                         force-ssl-ok
      --pg-version VER   Postgres version for --query pg-version
                         (default: 14; menu prompts for it)
      --format FMT       text,csv (default: text,csv when an output
                         directory is set, else text)
  -o, --output-dir DIR   Folder for CSV / scan files
      --non-compliant-only
                         Print only non-compliant rows
      --scan-only        Scan and print the summary, then exit
      --load-scan FILE   Skip the AWS scan; answer queries from a
                         scan file saved by an earlier run
  -v, --verbose          Print every region as it is scanned
  -h, --help             Show this help and exit
      --version          Show the version and exit

Interactive menu:
  1  All servers
  2  Servers without backup tags (AWSBackup / AWSBackupWindow)
  3  Servers with backup tags OK
  4  Deletion protection OFF
  5  Deletion protection ON
  6  Postgres version (you type the version, default 14)
  7  Aurora global clusters
  8  Search by identifier / tag
  9  Non-compliant summary (backup tags + deletion protection + pg_tle)
 10  Servers without pg_tle
 11  Servers with pg_tle OK
 12  Servers without force_ssl
 13  Servers with force_ssl OK
  0  Quit

Examples:
  $SCRIPT_NAME
  $SCRIPT_NAME --query no-backup-tag --format csv -o ./reports
  $SCRIPT_NAME --query pg-version --pg-version 14
  $SCRIPT_NAME -P prod,nonprod --all-regions --query deletion-off
  $SCRIPT_NAME --check-config
EOF
}

die() {
    printf '%sError:%s %s\n' "$RED" "$NC" "$1" >&2
    exit 1
}

log_msg() {
    local msg="$1"
    if [[ -n "${LOG_FILE:-}" ]]; then
        mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
        printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$msg" >> "$LOG_FILE" 2>/dev/null || true
    fi
}

trim() {
    local var="$1"
    var="${var#"${var%%[![:space:]]*}"}"
    var="${var%"${var##*[![:space:]]}"}"
    printf '%s' "$var"
}

# Glob match: $1 = value, $2 = comma-separated globs. Empty list matches.
glob_match() {
    local value="$1" list="$2"
    [[ -z "$list" ]] && return 0
    local pat
    IFS=',' read -r -a _globs <<< "$list"
    for pat in "${_globs[@]}"; do
        pat="$(trim "$pat")"
        # shellcheck disable=SC2053
        if [[ "$value" == $pat ]]; then return 0; fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# Conf file: key=value, read as text, never executed. Every key must be
# present (modelled on rds-backup-compliance's conf). Account-name lines
# look like:  111111111111 = prod-payments
# ---------------------------------------------------------------------------
REQUIRED_KEYS="profile all-regions region engine identifier backup_tag_key backup_tag_enabled_values backup_window_tag_key required_tags deletion_protection_expected pg_tle_expected pg_tle_extension force_ssl_expected force_ssl_parameter force_ssl_enabled_value ignore_global_secondary format output-dir tz non-compliant-only aws-timeout max-attempts prefix log-file save-scan"

load_conf() {
    local conf="$1"
    [[ -f "$conf" ]] || die "Conf file not found: $conf (copy rds_fleet_explorer.conf next to the script)"
    printf 'Using conf file: %s\n' "$conf"
    local -a seen_keys=()
    local key value raw_key raw_value
    while IFS='=' read -r raw_key raw_value || [[ -n "$raw_key" ]]; do
        key="$(trim "${raw_key%%#*}")"
        [[ -z "$key" ]] && continue
        [[ "$key" == \#* ]] && continue
        value="$(trim "${raw_value:-}")"
        # Account-name line: 12 digits = friendly name.
        if [[ "$key" =~ ^[0-9]{12}$ ]]; then
            ACCOUNT_NAMES["$key"]="$value"
            continue
        fi
        seen_keys+=("$key")
        case "$key" in
            profile)                       PROFILE_CFG="$value" ;;
            all-regions)                   ALL_REGIONS="$value" ;;
            region)                        REGION_CFG="$value" ;;
            engine)                        ENGINE_CFG="$value" ;;
            identifier)                    IDENTIFIER_CFG="$value" ;;
            backup_tag_key)                BACKUP_TAG_KEY="$value" ;;
            backup_tag_enabled_values)     BACKUP_TAG_ENABLED_VALUES="$value" ;;
            backup_window_tag_key)         BACKUP_WINDOW_TAG_KEY="$value" ;;
            required_tags)                 REQUIRED_TAGS="$value" ;;
            deletion_protection_expected)  DELETION_PROTECTION_EXPECTED="$value" ;;
            pg_tle_expected)             PG_TLE_EXPECTED="$value" ;;
            pg_tle_extension)            PG_TLE_EXTENSION="$value" ;;
            force_ssl_expected)          FORCE_SSL_EXPECTED="$value" ;;
            force_ssl_parameter)         FORCE_SSL_PARAMETER="$value" ;;
            force_ssl_enabled_value)     FORCE_SSL_ENABLED_VALUE="$value" ;;
            ignore_global_secondary)       IGNORE_GLOBAL_SECONDARY="$value" ;;
            format)                        FORMAT_CFG="$value" ;;
            output-dir)                    OUTPUT_DIR="$value" ;;
            tz)                            TZ_NAME="$value" ;;
            non-compliant-only)            NON_COMPLIANT_ONLY="$value" ;;
            aws-timeout)                   AWS_TIMEOUT="$value" ;;
            max-attempts)                  MAX_ATTEMPTS="$value" ;;
            prefix)                        PREFIX="$value" ;;
            log-file)                      LOG_FILE="$value" ;;
            save-scan)                     SAVE_SCAN="$value" ;;
            *) printf '%sWarning:%s unknown conf key ignored: %s\n' "$YELLOW" "$NC" "$key" >&2 ;;
        esac
    done < "$conf" || true
    local missing="" req
    for req in $REQUIRED_KEYS; do
        local found=false
        for key in "${seen_keys[@]}"; do
            [[ "$key" == "$req" ]] && found=true && break
        done
        [[ "$found" == false ]] && missing="$missing $req"
    done
    if [[ -n "$missing" ]]; then
        die "Conf file $conf is missing required keys:$missing"
    fi
    case "$ALL_REGIONS" in yes|no) ;; *) die "all-regions must be yes or no: '$ALL_REGIONS'" ;; esac
    case "$IGNORE_GLOBAL_SECONDARY" in yes|no) ;; *) die "ignore_global_secondary must be yes or no: '$IGNORE_GLOBAL_SECONDARY'" ;; esac
    case "$DELETION_PROTECTION_EXPECTED" in yes|no) ;; *) die "deletion_protection_expected must be yes or no: '$DELETION_PROTECTION_EXPECTED'" ;; esac
    case "$PG_TLE_EXPECTED" in yes|no) ;; *) die "pg_tle_expected must be yes or no: '$PG_TLE_EXPECTED'" ;; esac
    [[ -n "$PG_TLE_EXTENSION" ]] || die "pg_tle_extension must not be empty"
    case "$FORCE_SSL_EXPECTED" in yes|no) ;; *) die "force_ssl_expected must be yes or no: '$FORCE_SSL_EXPECTED'" ;; esac
    [[ -n "$FORCE_SSL_PARAMETER" ]] || die "force_ssl_parameter must not be empty"
    [[ -n "$FORCE_SSL_ENABLED_VALUE" ]] || die "force_ssl_enabled_value must not be empty"
    [[ -n "$BACKUP_TAG_KEY" ]] || die "backup_tag_key must not be empty"
    [[ -n "$REQUIRED_TAGS" ]] || die "required_tags must not be empty"
    return 0
}

find_auto_file() {
    local name="$1"
    if [[ -f "$SCRIPT_DIR/$name" ]]; then
        printf '%s' "$SCRIPT_DIR/$name"
    elif [[ -f "./$name" ]]; then
        printf '%s' "./$name"
    fi
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        -P|--profile)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            CLI_PROFILE="$2"; shift 2 ;;
        -r|--region)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            CLI_REGION="$2"; shift 2 ;;
        --all-regions)    CLI_ALL_REGIONS="yes"; shift ;;
        --no-all-regions) CLI_ALL_REGIONS="no"; shift ;;
        -e|--engine)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            CLI_ENGINE="$2"; shift 2 ;;
        -i|--identifier)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            CLI_IDENTIFIER="$2"; shift 2 ;;
        --conf)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            CONF_FILE="$2"; CONF_FILE_SET=true; shift 2 ;;
        --query)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            QUERY="$2"; shift 2 ;;
        --pg-version)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            PG_VERSION="$2"; shift 2 ;;
        --format)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            CLI_FORMAT="$2"; shift 2 ;;
        -o|--output-dir)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            CLI_OUTPUT_DIR="$2"; shift 2 ;;
        --non-compliant-only) NON_COMPLIANT_ONLY="yes"; shift ;;
        --scan-only)      SCAN_ONLY=true; shift ;;
        --load-scan)
            [[ $# -lt 2 ]] && die "Missing value for $1"
            LOAD_SCAN="$2"; shift 2 ;;
        --check-config)   CHECK_CONFIG=true; shift ;;
        --list-profiles)  LIST_PROFILES=true; shift ;;
        -v|--verbose)     VERBOSE=true; shift ;;
        --version)        printf '%s %s\n' "$SCRIPT_NAME" "$VERSION"; exit 0 ;;
        -h|--help)        usage; exit 0 ;;
        *) die "Unknown option: $1 (use --help for usage)" ;;
    esac
done

# --list-profiles needs no conf file.
if [[ "$LIST_PROFILES" == true ]]; then
    {
        grep -h '^\[profile ' ~/.aws/config 2>/dev/null | sed 's/^\[profile \(.*\)\]$/\1/' || true
        grep -h '^\[default\]' ~/.aws/config 2>/dev/null | sed 's/^\[\(.*\)\]$/\1/' || true
        grep -h '^\[' ~/.aws/credentials 2>/dev/null | sed 's/^\[\(.*\)\]$/\1/' || true
    } | sort -u
    exit 0
fi

# Load conf (CLI values set above win for the list options).
if [[ "$CONF_FILE_SET" == true ]]; then
    load_conf "$CONF_FILE"
else
    CONF_FILE="$(find_auto_file "rds_fleet_explorer.conf")"
    if [[ -n "$CONF_FILE" ]]; then
        load_conf "$CONF_FILE"
    else
        die "No conf file found next to the script or in the current directory. Copy rds_fleet_explorer.conf there first."
    fi
fi
[[ -n "$CLI_PROFILE" ]] && PROFILE_CFG="$CLI_PROFILE"
[[ -n "$CLI_REGION" ]] && { REGION_CFG="$CLI_REGION"; ALL_REGIONS="no"; }
[[ -n "$CLI_ALL_REGIONS" ]] && ALL_REGIONS="$CLI_ALL_REGIONS"
[[ -n "$CLI_ENGINE" ]] && ENGINE_CFG="$CLI_ENGINE"
[[ -n "$CLI_IDENTIFIER" ]] && IDENTIFIER_CFG="$CLI_IDENTIFIER"
[[ -n "$CLI_FORMAT" ]] && FORMAT_CFG="$CLI_FORMAT"
[[ -n "$CLI_OUTPUT_DIR" ]] && OUTPUT_DIR="$CLI_OUTPUT_DIR"

if [[ "$CHECK_CONFIG" == true ]]; then
    printf 'Conf OK: %s\n' "$CONF_FILE"
    printf '  profiles              : %s\n' "${PROFILE_CFG:-(current login / jump box IAM role)}"
    printf '  all-regions           : %s\n' "$ALL_REGIONS"
    printf '  regions               : %s\n' "${REGION_CFG:-(profile default)}"
    printf '  engine / identifier   : %s / %s\n' "${ENGINE_CFG:-(all)}" "${IDENTIFIER_CFG:-(all)}"
    printf '  backup tag key        : %s (enabled values: %s)\n' "$BACKUP_TAG_KEY" "$BACKUP_TAG_ENABLED_VALUES"
    printf '  backup window tag key : %s\n' "$BACKUP_WINDOW_TAG_KEY"
    printf '  required tags         : %s\n' "$REQUIRED_TAGS"
    printf '  deletion protection   : expected=%s\n' "$DELETION_PROTECTION_EXPECTED"
    printf '  pg_tle extension      : %s (expected=%s)\n' "$PG_TLE_EXTENSION" "$PG_TLE_EXPECTED"
    printf '  force_ssl parameter   : %s = %s (expected=%s)\n' "$FORCE_SSL_PARAMETER" "$FORCE_SSL_ENABLED_VALUE" "$FORCE_SSL_EXPECTED"
    printf '  ignore global secondary: %s\n' "$IGNORE_GLOBAL_SECONDARY"
    printf '  output                : format=%s dir=%s\n' "$FORMAT_CFG" "$OUTPUT_DIR"
    printf '  account names         : %s\n' "${#ACCOUNT_NAMES[@]} configured"
    exit 0
fi

# Pre-flight checks.
# --load-scan answers queries from a saved scan and never calls AWS.
if [[ -z "$LOAD_SCAN" ]]; then
    command -v aws >/dev/null 2>&1 || die "'aws' CLI not found in PATH. Install AWS CLI v2 on the jump box."
fi
command -v jq >/dev/null 2>&1 || die "'jq' not found in PATH. Install jq."
case "$QUERY" in
    ""|all|no-backup-tag|backup-tag-ok|deletion-off|deletion-on|pg-version|global|search|non-compliant|no-pg-tle|pg-tle-ok|no-force-ssl|force-ssl-ok) ;;
    *) die "Unknown --query: '$QUERY' (see --help)" ;;
esac

# ---------------------------------------------------------------------------
# AWS helpers
# ---------------------------------------------------------------------------
# aws_call PROFILE REGION <aws args...>: runs aws with the profile /
# region (omitted when empty), timeouts and retries. Prints stdout.
aws_call() {
    local profile="$1" region="$2"
    shift 2
    local -a args=()
    [[ -n "$profile" ]] && args+=(--profile "$profile")
    [[ -n "$region" ]] && args+=(--region "$region")
    args+=(--cli-connect-timeout "$AWS_TIMEOUT" --cli-read-timeout "$AWS_TIMEOUT")
    local attempt=1 out=""
    while [[ $attempt -le $MAX_ATTEMPTS ]]; do
        if out="$(aws "${args[@]}" "$@" --output json 2>/dev/null)"; then
            printf '%s' "$out"
            return 0
        fi
        attempt=$((attempt + 1))
        sleep 2
    done
    return 1
}

# Resolve the regions to scan for one profile.
resolve_regions() {
    local profile="$1"
    if [[ "$ALL_REGIONS" == "yes" ]]; then
        aws_call "$profile" "" ec2 describe-regions --query 'Regions[].RegionName' \
            | jq -r '.[]' 2>/dev/null || die "Could not list regions for profile '${profile:-default}' (needs ec2:DescribeRegions)"
    elif [[ -n "$REGION_CFG" ]]; then
        printf '%s' "$REGION_CFG" | tr ',' '\n'
    else
        local def_region=""
        if [[ -n "$profile" ]]; then
            def_region="$(aws configure get region --profile "$profile" 2>/dev/null || true)"
        else
            def_region="$(aws configure get region 2>/dev/null || true)"
        fi
        [[ -n "$def_region" ]] || die "No region configured for profile '${profile:-default}': set region= in the conf or pass -r"
        printf '%s\n' "$def_region"
    fi
}

account_name_for() {
    local account="$1"
    if [[ -n "${ACCOUNT_NAMES[$account]:-}" ]]; then
        printf '%s (%s)' "${ACCOUNT_NAMES[$account]}" "$account"
    else
        printf '%s' "$account"
    fi
}

# Tag value for one key in a TagList JSON array (jq). Empty if absent.
tag_value() {
    local tags_json="$1" key="$2"
    printf '%s' "$tags_json" | jq -r --arg k "$key" '.[] | select(.Key == $k) | .Value' 2>/dev/null | head -1
}

# Is $1 in the comma-separated enabled-values list $2? (case-insensitive)
value_enabled() {
    local value="$1" list="$2"
    local v
    v="$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')"
    local item
    IFS=',' read -r -a _vals <<< "$list"
    for item in "${_vals[@]}"; do
        if [[ "$(trim "$item" | tr '[:upper:]' '[:lower:]')" == "$v" ]]; then return 0; fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# pg_tle check (parameter groups only - no database connection).
# pg_tle is usable on a Postgres server only when it is BOTH in
# shared_preload_libraries and in rds.allowed_extensions. For Aurora
# those live in the DB cluster parameter group; for RDS Postgres they
# live in the DB parameter group. An Aurora instance inherits its
# cluster's parameter group, so both groups are merged.
# Statuses: OK | N/A (not a Postgres engine) | NOT_IN_SHARED_PRELOAD |
# NOT_IN_ALLOWED_EXTENSIONS | UNKNOWN (parameter group could not be read)
# ---------------------------------------------------------------------------
declare -A PARAM_GROUP_CACHE=()   # "profile|region|kind|group" -> "preload|allowed"
declare -A CLUSTER_PARAM_GROUP=() # "account|region|cluster" -> cluster parameter group name

# list_contains LIST ITEM: is ITEM one comma-separated value in LIST?
list_contains() {
    local list="$1" item="$2" v
    IFS=',' read -r -a _items <<< "$list"
    for v in "${_items[@]}"; do
        [[ "$(trim "$v")" == "$item" ]] && return 0
    done
    return 1
}

# param_values PROFILE REGION KIND GROUP: prints
# "preload|allowed|force_ssl" for the three parameters, from the cache
# when the group was already read.
param_values() {
    local profile="$1" region="$2" kind="$3" group="$4"
    local cache_key="${profile}|${region}|${kind}|${group}"
    if [[ -n "${PARAM_GROUP_CACHE[$cache_key]:-}" ]]; then
        printf '%s' "${PARAM_GROUP_CACHE[$cache_key]}"
        return 0
    fi
    local params_json preload allowed
    if [[ "$kind" == "cluster" ]]; then
        params_json="$(aws_call "$profile" "$region" rds describe-db-cluster-parameters --db-cluster-parameter-group-name "$group" 2>/dev/null || echo '')"
    else
        params_json="$(aws_call "$profile" "$region" rds describe-db-parameters --db-parameter-group-name "$group" 2>/dev/null || echo '')"
    fi
    if [[ -z "$params_json" ]]; then
        PARAM_GROUP_CACHE["$cache_key"]="ERROR|ERROR|ERROR"
        printf 'ERROR|ERROR|ERROR'
        return 0
    fi
    preload="$(printf '%s' "$params_json" | jq -r '.Parameters[]? | select(.ParameterName == "shared_preload_libraries") | .ParameterValue // ""' 2>/dev/null | head -1)"
    allowed="$(printf '%s' "$params_json" | jq -r '.Parameters[]? | select(.ParameterName == "rds.allowed_extensions") | .ParameterValue // ""' 2>/dev/null | head -1)"
    local force_ssl=""
    force_ssl="$(printf '%s' "$params_json" | jq -r --arg p "$FORCE_SSL_PARAMETER" '.Parameters[]? | select(.ParameterName == $p) | .ParameterValue // ""' 2>/dev/null | head -1)"
    PARAM_GROUP_CACHE["$cache_key"]="${preload}|${allowed}|${force_ssl}"
    printf '%s|%s|%s' "$preload" "$allowed" "$force_ssl"
}

# check_pg_tle PROFILE REGION ENGINE TYPE OWN_GROUP PARENT_GROUP
# TYPE is cluster or instance; OWN_GROUP is that resource's own
# parameter group, PARENT_GROUP is the parent cluster's parameter
# group for an Aurora instance (empty otherwise).
check_pg_tle() {
    local profile="$1" region="$2" engine="$3" type="$4" own_group="$5" parent_group="$6"
    case "$engine" in
        *postgres*) ;;
        *) printf 'N/A'; return 0 ;;
    esac
    if [[ -z "$own_group" && -z "$parent_group" ]]; then
        printf 'UNKNOWN'; return 0
    fi
    local preload="" allowed="" pair p_preload p_allowed p_force
    if [[ -n "$own_group" ]]; then
        pair="$(param_values "$profile" "$region" "$type" "$own_group")"
        IFS='|' read -r preload allowed _force <<< "$pair"
    fi
    if [[ -n "$parent_group" ]]; then
        pair="$(param_values "$profile" "$region" "cluster" "$parent_group")"
        IFS='|' read -r p_preload p_allowed p_force <<< "$pair"
        [[ -n "$p_preload" ]] && preload="${preload:+$preload,}$p_preload"
        [[ -n "$p_allowed" ]] && allowed="${allowed:+$allowed,}$p_allowed"
    fi
    if [[ "$preload" == "ERROR" || "$allowed" == "ERROR" ]]; then
        printf 'UNKNOWN'; return 0
    fi
    if ! list_contains "$preload" "$PG_TLE_EXTENSION"; then
        printf 'NOT_IN_SHARED_PRELOAD'; return 0
    fi
    if ! list_contains "$allowed" "$PG_TLE_EXTENSION"; then
        printf 'NOT_IN_ALLOWED_EXTENSIONS'; return 0
    fi
    printf 'OK'
}

# check_force_ssl PROFILE REGION ENGINE TYPE OWN_GROUP PARENT_GROUP
# Same parameter-group lookup as pg_tle, but for the SSL parameter
# (rds.force_ssl for Postgres). The instance's own group wins when it
# sets the parameter; otherwise the parent cluster's group is used.
# Statuses: OK | N/A (not a Postgres engine) | NOT_ENABLED | UNKNOWN
check_force_ssl() {
    local profile="$1" region="$2" engine="$3" type="$4" own_group="$5" parent_group="$6"
    case "$engine" in
        *postgres*) ;;
        *) printf 'N/A'; return 0 ;;
    esac
    if [[ -z "$own_group" && -z "$parent_group" ]]; then
        printf 'UNKNOWN'; return 0
    fi
    local force_ssl="" pair p_force
    if [[ -n "$own_group" ]]; then
        pair="$(param_values "$profile" "$region" "$type" "$own_group")"
        IFS='|' read -r _preload _allowed force_ssl <<< "$pair"
    fi
    if [[ -z "$force_ssl" && -n "$parent_group" ]]; then
        pair="$(param_values "$profile" "$region" "cluster" "$parent_group")"
        IFS='|' read -r _preload _allowed p_force <<< "$pair"
        force_ssl="$p_force"
    fi
    if [[ "$force_ssl" == "ERROR" ]]; then
        printf 'UNKNOWN'; return 0
    fi
    if [[ "$force_ssl" == "$FORCE_SSL_ENABLED_VALUE" ]]; then
        printf 'OK'; return 0
    fi
    printf 'NOT_ENABLED'
}

# ---------------------------------------------------------------------------
# Scan: one JSON-lines record per cluster / instance, in $SCAN_FILE.
# Record fields: account, account_name, region, profile, type,
# identifier, engine, engine_version, status, endpoint, instance_class,
# multi_az, deletion_protection, global_cluster, global_role,
# backup_tag, backup_window_tag, backup_status, pg_tle_status,
# force_ssl_status, tags (object).
# backup_status: OK | MISSING_BACKUP_TAG | BACKUP_DISABLED |
#                MISSING_WINDOW_TAG
# pg_tle_status: OK | N/A | NOT_IN_SHARED_PRELOAD |
#                NOT_IN_ALLOWED_EXTENSIONS | UNKNOWN
# force_ssl_status: OK | N/A | NOT_ENABLED | UNKNOWN
# ---------------------------------------------------------------------------
SCAN_FILE=""
SCAN_TMPDIR=""
declare -A CLUSTER_ROLE=()        # "account|region|cluster" -> primary|secondary|standalone
declare -A SECONDARY_CLUSTERS=()  # "account|region|cluster" -> 1
TOTAL_SCANNED=0
TOTAL_SKIPPED_SECONDARY=0
NON_COMPLIANT_COUNT=0
declare -a FAILED_REGIONS=()

scan_one_region() {
    local profile="$1" region="$2" account="$3"
    local key_prefix="${account}|${region}"
    [[ "$VERBOSE" == true ]] && printf 'Scanning %s %s (profile %s)...\n' "$account" "$region" "${profile:-default}"
    local global_json clusters_json instances_json
    global_json="$(aws_call "$profile" "$region" rds describe-global-clusters 2>/dev/null || echo '{"GlobalClusters":[]}')"
    # Secondary clusters: members that are not the writer.
    while IFS= read -r sec_arn; do
        [[ -z "$sec_arn" ]] && continue
        local sec_id="${sec_arn##*:}"
        SECONDARY_CLUSTERS["${key_prefix}|${sec_id}"]=1
    done < <(printf '%s' "$global_json" | jq -r '.GlobalClusters[]?.GlobalClusterMembers[]? | select(.IsWriter == false) | .DBClusterArn' 2>/dev/null || true)

    clusters_json="$(aws_call "$profile" "$region" rds describe-db-clusters)" \
        || { FAILED_REGIONS+=("${account} ${region} (describe-db-clusters)"); return 1; }
    instances_json="$(aws_call "$profile" "$region" rds describe-db-instances)" \
        || { FAILED_REGIONS+=("${account} ${region} (describe-db-instances)"); return 1; }

    # --- clusters first, so instances can inherit their global role ---
    local cluster
    while IFS= read -r cluster; do
        [[ -z "$cluster" ]] && continue
        local identifier engine version status endpoint delprot global_cluster role arn
        identifier="$(printf '%s' "$cluster" | jq -r '.DBClusterIdentifier')"
        engine="$(printf '%s' "$cluster" | jq -r '.Engine')"
        version="$(printf '%s' "$cluster" | jq -r '.EngineVersion // ""')"
        status="$(printf '%s' "$cluster" | jq -r '.Status')"
        endpoint="$(printf '%s' "$cluster" | jq -r '.Endpoint // ""')"
        delprot="$(printf '%s' "$cluster" | jq -r '.DeletionProtection // false')"
        global_cluster="$(printf '%s' "$cluster" | jq -r '.GlobalClusterIdentifier // ""')"
        arn="$(printf '%s' "$cluster" | jq -r '.DBClusterArn')"
        local param_group=""
        param_group="$(printf '%s' "$cluster" | jq -r '.DBClusterParameterGroup // ""')"
        CLUSTER_PARAM_GROUP["${key_prefix}|${identifier}"]="$param_group"
        if [[ -n "$global_cluster" ]]; then
            if [[ -n "${SECONDARY_CLUSTERS[${key_prefix}|${identifier}]:-}" ]]; then role="secondary"; else role="primary"; fi
        else
            role="standalone"
        fi
        CLUSTER_ROLE["${key_prefix}|${identifier}"]="$role"
        glob_match "$engine" "$ENGINE_CFG" || continue
        glob_match "$identifier" "$IDENTIFIER_CFG" || continue
        if [[ "$role" == "secondary" && "$IGNORE_GLOBAL_SECONDARY" == "yes" ]]; then
            TOTAL_SKIPPED_SECONDARY=$((TOTAL_SKIPPED_SECONDARY + 1))
            log_msg "SKIP secondary cluster $identifier ($account $region, ignore_global_secondary=yes)"
            continue
        fi
        add_record "$account" "$region" "$profile" "cluster" "$identifier" "$engine" "$version" "$status" "$endpoint" "" "false" "$delprot" "$global_cluster" "$role" "$arn" "$param_group" ""
    done < <(printf '%s' "$clusters_json" | jq -c '.DBClusters[]?' 2>/dev/null || true)

    # --- instances ---
    local inst
    while IFS= read -r inst; do
        [[ -z "$inst" ]] && continue
        local identifier engine version status endpoint class multi delprot parent role arn
        identifier="$(printf '%s' "$inst" | jq -r '.DBInstanceIdentifier')"
        engine="$(printf '%s' "$inst" | jq -r '.Engine')"
        version="$(printf '%s' "$inst" | jq -r '.EngineVersion // ""')"
        status="$(printf '%s' "$inst" | jq -r '.DBInstanceStatus')"
        endpoint="$(printf '%s' "$inst" | jq -r '.Endpoint.Address // ""')"
        class="$(printf '%s' "$inst" | jq -r '.DBInstanceClass')"
        multi="$(printf '%s' "$inst" | jq -r '.MultiAZ // false')"
        delprot="$(printf '%s' "$inst" | jq -r '.DeletionProtection // false')"
        parent="$(printf '%s' "$inst" | jq -r '.DBClusterIdentifier // ""')"
        arn="$(printf '%s' "$inst" | jq -r '.DBInstanceArn')"
        local param_group=""
        param_group="$(printf '%s' "$inst" | jq -r '.DBParameterGroups[0].DBParameterGroupName // ""')"
        local parent_param_group=""
        if [[ -n "$parent" ]]; then
            parent_param_group="${CLUSTER_PARAM_GROUP[${key_prefix}|${parent}]:-}"
        fi
        if [[ -n "$parent" && -n "${CLUSTER_ROLE[${key_prefix}|${parent}]:-}" ]]; then
            role="${CLUSTER_ROLE[${key_prefix}|${parent}]}"
        elif [[ -n "$(printf '%s' "$inst" | jq -r '.ReadReplicaSourceDBInstanceIdentifier // ""')" ]]; then
            role="replica"
        else
            role="standalone"
        fi
        glob_match "$engine" "$ENGINE_CFG" || continue
        glob_match "$identifier" "$IDENTIFIER_CFG" || continue
        if [[ "$role" == "secondary" && "$IGNORE_GLOBAL_SECONDARY" == "yes" ]]; then
            TOTAL_SKIPPED_SECONDARY=$((TOTAL_SKIPPED_SECONDARY + 1))
            log_msg "SKIP secondary instance $identifier ($account $region, parent cluster $parent)"
            continue
        fi
        local global_cluster=""
        if [[ -n "$parent" ]]; then
            global_cluster="$(printf '%s' "$clusters_json" | jq -r --arg p "$parent" '.DBClusters[]? | select(.DBClusterIdentifier == $p) | .GlobalClusterIdentifier // ""')"
        fi
        add_record "$account" "$region" "$profile" "instance" "$identifier" "$engine" "$version" "$status" "$endpoint" "$class" "$multi" "$delprot" "$global_cluster" "$role" "$arn" "$param_group" "$parent_param_group"
    done < <(printf '%s' "$instances_json" | jq -c '.DBInstances[]?' 2>/dev/null || true)
    return 0
}

# add_record ... $15 = ARN, $16 = own parameter group,
# $17 = parent cluster parameter group (Aurora instances).
# Fetches tags, computes backup_status, pg_tle_status and
# force_ssl_status, appends one JSON record to $SCAN_FILE.
add_record() {
    local account="$1" region="$2" profile="$3" type="$4" identifier="$5"
    local engine="$6" version="$7" status="$8" endpoint="$9" class="${10}"
    local multi="${11}" delprot="${12}" global_cluster="${13}" role="${14}" arn="${15}"
    local param_group="${16}" parent_param_group="${17}"
    local tags_json
    tags_json="$(aws_call "$profile" "$region" rds list-tags-for-resource --resource-name "$arn" 2>/dev/null | jq -c '.TagList // []' 2>/dev/null || echo '[]')"
    local backup_tag backup_window backup_status
    backup_tag="$(tag_value "$tags_json" "$BACKUP_TAG_KEY")"
    backup_window="$(tag_value "$tags_json" "$BACKUP_WINDOW_TAG_KEY")"
    if [[ -z "$backup_tag" ]]; then
        backup_status="MISSING_BACKUP_TAG"
    elif ! value_enabled "$backup_tag" "$BACKUP_TAG_ENABLED_VALUES"; then
        backup_status="BACKUP_DISABLED"
    elif [[ -z "$backup_window" ]]; then
        backup_status="MISSING_WINDOW_TAG"
    else
        backup_status="OK"
    fi
    local pg_tle_status force_ssl_status
    pg_tle_status="$(check_pg_tle "$profile" "$region" "$engine" "$type" "$param_group" "$parent_param_group")"
    force_ssl_status="$(check_force_ssl "$profile" "$region" "$engine" "$type" "$param_group" "$parent_param_group")"
    local tags_obj
    tags_obj="$(printf '%s' "$tags_json" | jq -c 'map({(.Key): .Value}) | add // {}' 2>/dev/null || echo '{}')"
    jq -n -c \
        --arg account "$account" --arg account_name "$(account_name_for "$account")" \
        --arg region "$region" --arg profile "${profile:-default}" --arg type "$type" \
        --arg identifier "$identifier" --arg engine "$engine" --arg version "$version" \
        --arg status "$status" --arg endpoint "$endpoint" --arg class "$class" \
        --argjson multi "$multi" --argjson delprot "$delprot" \
        --arg global_cluster "$global_cluster" --arg role "$role" \
        --arg backup_tag "$backup_tag" --arg backup_window "$backup_window" \
        --arg backup_status "$backup_status" --arg pg_tle_status "$pg_tle_status" \
        --arg force_ssl_status "$force_ssl_status" --argjson tags "$tags_obj" \
        '{account:$account, account_name:$account_name, region:$region, profile:$profile, type:$type, identifier:$identifier, engine:$engine, engine_version:$version, status:$status, endpoint:$endpoint, instance_class:$class, multi_az:$multi, deletion_protection:$delprot, global_cluster:$global_cluster, global_role:$role, backup_tag:$backup_tag, backup_window_tag:$backup_window, backup_status:$backup_status, pg_tle_status:$pg_tle_status, force_ssl_status:$force_ssl_status, tags:$tags}' \
        >> "$SCAN_FILE"
    TOTAL_SCANNED=$((TOTAL_SCANNED + 1))
    local non_compliant=false
    [[ "$backup_status" != "OK" ]] && non_compliant=true
    [[ "$DELETION_PROTECTION_EXPECTED" == "yes" && "$delprot" == "false" ]] && non_compliant=true
    [[ "$PG_TLE_EXPECTED" == "yes" && "$pg_tle_status" != "OK" && "$pg_tle_status" != "N/A" ]] && non_compliant=true
    [[ "$FORCE_SSL_EXPECTED" == "yes" && "$force_ssl_status" != "OK" && "$force_ssl_status" != "N/A" ]] && non_compliant=true
    [[ "$non_compliant" == true ]] && NON_COMPLIANT_COUNT=$((NON_COMPLIANT_COUNT + 1))
}

run_scan() {
    SCAN_TMPDIR="$(mktemp -d)"
    SCAN_FILE="$SCAN_TMPDIR/scan.jsonl"
    : > "$SCAN_FILE"
    local -a profiles=()
    if [[ -n "$PROFILE_CFG" ]]; then
        IFS=',' read -r -a profiles <<< "$PROFILE_CFG"
    else
        profiles=("")
    fi
    local profile account regions region
    for profile in "${profiles[@]}"; do
        profile="$(trim "$profile")"
        local identity
        identity="$(aws_call "$profile" "" sts get-caller-identity)" \
            || die "Cannot get caller identity for profile '${profile:-default}': check the IAM role / profile in ~/.aws/config"
        account="$(printf '%s' "$identity" | jq -r '.Account')"
        [[ -n "$account" && "$account" != "null" ]] || die "Could not read account id for profile '${profile:-default}'"
        log_msg "SCAN profile=${profile:-default} account=$account"
        regions="$(resolve_regions "$profile")"
        while IFS= read -r region; do
            [[ -z "$region" ]] && continue
            scan_one_region "$profile" "$region" "$account" || true
        done <<< "$regions"
    done
    if [[ "$SAVE_SCAN" == "yes" && -n "$OUTPUT_DIR" ]]; then
        mkdir -p "$OUTPUT_DIR"
        cp "$SCAN_FILE" "$OUTPUT_DIR/${PREFIX}_${RUN_ID}.jsonl"
        log_msg "SCAN saved to $OUTPUT_DIR/${PREFIX}_${RUN_ID}.jsonl"
    fi
    log_msg "SCAN complete: scanned=$TOTAL_SCANNED skipped_secondary=$TOTAL_SKIPPED_SECONDARY non_compliant=$NON_COMPLIANT_COUNT failed_regions=${#FAILED_REGIONS[@]}"
}

# ---------------------------------------------------------------------------
# Queries - each prints matching records (JSON lines) from $SCAN_FILE.
# ---------------------------------------------------------------------------
query_records() {
    local name="$1" arg="${2:-}"
    case "$name" in
        all)               cat "$SCAN_FILE" ;;
        no-backup-tag)     jq -c 'select(.backup_status != "OK")' "$SCAN_FILE" ;;
        backup-tag-ok)     jq -c 'select(.backup_status == "OK")' "$SCAN_FILE" ;;
        deletion-off)      jq -c 'select(.deletion_protection == false)' "$SCAN_FILE" ;;
        deletion-on)       jq -c 'select(.deletion_protection == true)' "$SCAN_FILE" ;;
        pg-version)        jq -c --arg v "$arg" 'select((.engine | test("postgres")) and (.engine_version | startswith($v)))' "$SCAN_FILE" ;;
        global)            jq -c 'select(.global_cluster != "")' "$SCAN_FILE" ;;
        search)            jq -c --arg q "$arg" 'select((.identifier | ascii_downcase | contains($q | ascii_downcase)) or (.tags | tostring | ascii_downcase | contains($q | ascii_downcase)))' "$SCAN_FILE" ;;
        non-compliant)     jq -c 'select(.backup_status != "OK" or .deletion_protection == false or (.pg_tle_status != "OK" and .pg_tle_status != "N/A") or (.force_ssl_status != "OK" and .force_ssl_status != "N/A"))' "$SCAN_FILE" ;;
        no-pg-tle)         jq -c 'select(.pg_tle_status != "OK" and .pg_tle_status != "N/A")' "$SCAN_FILE" ;;
        pg-tle-ok)         jq -c 'select(.pg_tle_status == "OK")' "$SCAN_FILE" ;;
        no-force-ssl)      jq -c 'select(.force_ssl_status != "OK" and .force_ssl_status != "N/A")' "$SCAN_FILE" ;;
        force-ssl-ok)      jq -c 'select(.force_ssl_status == "OK")' "$SCAN_FILE" ;;
        *) die "Unknown query: $name" ;;
    esac
}

count_records() {
    local name="$1" arg="${2:-}"
    query_records "$name" "$arg" | wc -l | tr -d ' '
}

# Print a table for one query, honouring --non-compliant-only.
print_table() {
    local name="$1" arg="${2:-}" title="$3"
    local rows
    rows="$(query_records "$name" "$arg")"
    if [[ "$NON_COMPLIANT_ONLY" == "yes" ]]; then
        rows="$(printf '%s\n' "$rows" | jq -c 'select(.backup_status != "OK" or .deletion_protection == false or (.pg_tle_status != "OK" and .pg_tle_status != "N/A") or (.force_ssl_status != "OK" and .force_ssl_status != "N/A"))' 2>/dev/null || true)"
    fi
    local n=0
    [[ -n "$rows" ]] && n="$(printf '%s\n' "$rows" | wc -l | tr -d ' ')"
    printf '\n%s=== %s (%s) ===%s\n' "$BOLD" "$title" "$n" "$NC"
    printf '%-14s %-12s %-9s %-24s %-16s %-8s %-10s %-18s %-10s %-12s %-10s %s\n' \
        "ACCOUNT" "REGION" "TYPE" "IDENTIFIER" "ENGINE" "VERSION" "STATUS" "BACKUP" "DEL-PROT" "PG_TLE" "SSL" "GLOBAL"
    printf '%s\n' "-------------- ------------ --------- ------------------------ ---------------- -------- ---------- ------------------ ---------- ------------ ---------- ----------"
    if [[ -z "$rows" ]]; then
        printf '(no servers match)\n'
        return 0
    fi
    printf '%s\n' "$rows" | jq -r '[.account, .region, .type, .identifier, .engine, .engine_version, .status, .backup_status, (.deletion_protection | tostring), (.pg_tle_status // "N/A"), (.force_ssl_status // "N/A"), .global_role] | @tsv' \
        | while IFS=$'\t' read -r account region type identifier engine version status backup delprot pg_tle force_ssl role; do
            printf '%-14s %-12s %-9s %-24s %-16s %-8s %-10s %-18s %-10s %-12s %-10s %s\n' \
                "$account" "$region" "$type" "$identifier" "$engine" "$version" "$status" "$backup" "$delprot" "$pg_tle" "$force_ssl" "$role"
        done
}

export_csv() {
    local name="$1" arg="${2:-}" out="$3"
    {
        printf 'account,account_name,region,profile,type,identifier,engine,engine_version,status,endpoint,instance_class,multi_az,deletion_protection,global_cluster,global_role,backup_tag,backup_window_tag,backup_status,pg_tle_status,force_ssl_status\n'
        query_records "$name" "$arg" | jq -r '[.account, .account_name, .region, .profile, .type, .identifier, .engine, .engine_version, .status, .endpoint, .instance_class, .multi_az, .deletion_protection, .global_cluster, .global_role, .backup_tag, .backup_window_tag, .backup_status, (.pg_tle_status // "N/A"), (.force_ssl_status // "N/A")] | @csv'
    } > "$out"
    printf 'CSV written: %s\n' "$out"
}

export_servers_txt() {
    local name="$1" arg="${2:-}" out="$3"
    query_records "$name" "$arg" | jq -r 'select(.endpoint != "") | .endpoint' | sort -u > "$out"
    printf 'servers.txt written: %s (%s endpoints)\n' "$out" "$(wc -l < "$out" | tr -d ' ')"
}

# After a query in the menu, offer an export of exactly those rows.
offer_export() {
    local name="$1" arg="${2:-}"
    printf 'Export these rows? [c]sv, [s]ervers.txt (endpoints for pg_drop_users), [n]o: '
    local answer=""
    IFS= read -r answer || answer=""
    case "$answer" in
        c|C)
            local out="${OUTPUT_DIR}/${PREFIX}_${RUN_ID}_${name}.csv"
            mkdir -p "$OUTPUT_DIR"
            export_csv "$name" "$arg" "$out" ;;
        s|S)
            local out="${OUTPUT_DIR}/servers_${name}_${RUN_ID}.txt"
            mkdir -p "$OUTPUT_DIR"
            export_servers_txt "$name" "$arg" "$out" ;;
        *) : ;;
    esac
}

print_summary() {
    printf '\n%s=== Scan summary ===%s\n' "$BOLD" "$NC"
    printf 'Servers scanned      : %s\n' "$TOTAL_SCANNED"
    printf 'Non-compliant        : %s (backup tag not OK, deletion protection off, pg_tle missing, or force_ssl off, where each is expected)\n' "$NON_COMPLIANT_COUNT"
    printf 'Global secondaries skipped: %s (ignore_global_secondary=%s)\n' "$TOTAL_SKIPPED_SECONDARY" "$IGNORE_GLOBAL_SECONDARY"
    printf 'Backup tag key       : %s (enabled values: %s); window tag: %s\n' "$BACKUP_TAG_KEY" "$BACKUP_TAG_ENABLED_VALUES" "$BACKUP_WINDOW_TAG_KEY"
    printf 'pg_tle / force_ssl    : %s (expected=%s); %s = %s (expected=%s)\n' "$PG_TLE_EXTENSION" "$PG_TLE_EXPECTED" "$FORCE_SSL_PARAMETER" "$FORCE_SSL_ENABLED_VALUE" "$FORCE_SSL_EXPECTED"
    if [[ ${#FAILED_REGIONS[@]} -gt 0 ]]; then
        printf '%sFailed regions:%s\n' "$RED" "$NC"
        printf '  %s\n' "${FAILED_REGIONS[@]}"
    fi
    printf 'Report time          : %s (%s)\n' "$(TZ="$TZ_NAME" date '+%Y-%m-%d %H:%M %Z' 2>/dev/null || date -u '+%Y-%m-%d %H:%M UTC')" "$TZ_NAME"
    printf 'Scan file            : %s\n' "$SCAN_FILE"
}

# ---------------------------------------------------------------------------
# Interactive menu
# ---------------------------------------------------------------------------
run_menu() {
    while true; do
        printf '\n%s=== RDS fleet explorer ===%s\n' "$BOLD" "$NC"
        printf 'Scanned: %s servers, %s non-compliant, %s global secondaries skipped\n' \
            "$TOTAL_SCANNED" "$NON_COMPLIANT_COUNT" "$TOTAL_SKIPPED_SECONDARY"
        cat <<'EOF'
  1  All servers
  2  Servers without backup tags (AWSBackup / AWSBackupWindow)
  3  Servers with backup tags OK
  4  Deletion protection OFF
  5  Deletion protection ON
  6  Postgres version (you type the version)
  7  Aurora global clusters
  8  Search by identifier / tag
  9  Non-compliant summary (backup tags + deletion protection)
  0  Quit
EOF
        printf 'Choose an option: '
        local choice=""
        IFS= read -r choice || choice=""
        case "$choice" in
            1) print_table all "" "All servers"; offer_export all "" ;;
            2) print_table no-backup-tag "" "Servers without backup tags"; offer_export no-backup-tag "" ;;
            3) print_table backup-tag-ok "" "Servers with backup tags OK"; offer_export backup-tag-ok "" ;;
            4) print_table deletion-off "" "Deletion protection OFF"; offer_export deletion-off "" ;;
            5) print_table deletion-on "" "Deletion protection ON"; offer_export deletion-on "" ;;
            6)
                printf 'Postgres version [14]: '
                local ver=""
                IFS= read -r ver || ver=""
                [[ -z "$ver" ]] && ver="14"
                print_table pg-version "$ver" "Postgres version $ver"
                offer_export pg-version "$ver" ;;
            7) print_table global "" "Aurora global clusters"; offer_export global "" ;;
            8)
                printf 'Search text (identifier or tag value): '
                local q=""
                IFS= read -r q || q=""
                [[ -z "$q" ]] && { printf 'Nothing to search for.\n'; continue; }
                print_table search "$q" "Search: $q"
                offer_export search "$q" ;;
            9) print_table non-compliant "" "Non-compliant summary"; offer_export non-compliant "" ;;
            10) print_table no-pg-tle "" "Servers without pg_tle"; offer_export no-pg-tle "" ;;
            11) print_table pg-tle-ok "" "Servers with pg_tle OK"; offer_export pg-tle-ok "" ;;
            12) print_table no-force-ssl "" "Servers without force_ssl"; offer_export no-force-ssl "" ;;
            13) print_table force-ssl-ok "" "Servers with force_ssl OK"; offer_export force-ssl-ok "" ;;
            0|q|Q) printf 'Bye.\n'; break ;;
            *) printf 'Unknown option: %s\n' "$choice" ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
cleanup() {
    [[ -n "${SCAN_TMPDIR:-}" ]] && rm -rf "$SCAN_TMPDIR" 2>/dev/null || true
}
trap cleanup EXIT

if [[ -n "$LOAD_SCAN" ]]; then
    [[ -f "$LOAD_SCAN" ]] || die "Scan file not found: $LOAD_SCAN"
    SCAN_TMPDIR="$(mktemp -d)"
    SCAN_FILE="$SCAN_TMPDIR/scan.jsonl"
    cp "$LOAD_SCAN" "$SCAN_FILE"
    TOTAL_SCANNED="$(wc -l < "$SCAN_FILE" | tr -d ' ')"
    NON_COMPLIANT_COUNT="$(jq -c 'select(.backup_status != "OK" or .deletion_protection == false or ((.pg_tle_status // "N/A") != "OK" and (.pg_tle_status // "N/A") != "N/A") or ((.force_ssl_status // "N/A") != "OK" and (.force_ssl_status // "N/A") != "N/A"))' "$SCAN_FILE" | wc -l | tr -d ' ')"
    TOTAL_SKIPPED_SECONDARY=0
    log_msg "Loaded scan from $LOAD_SCAN: $TOTAL_SCANNED records"
else
    run_scan
fi

print_summary

if [[ "$SCAN_ONLY" == true ]]; then
    exit 0
fi

if [[ -n "$QUERY" ]]; then
    # Non-interactive: one query, then exit.
    q_arg="$PG_VERSION"
    [[ "$QUERY" == "pg-version" && -z "$q_arg" ]] && q_arg="14"
    if [[ "$QUERY" == "search" ]]; then
        die "--query search needs the menu (type the search text there), or use --query all with grep"
    fi
    if [[ "$FORMAT_CFG" == *"csv"* && -n "$OUTPUT_DIR" ]]; then
        mkdir -p "$OUTPUT_DIR"
        export_csv "$QUERY" "$q_arg" "$OUTPUT_DIR/${PREFIX}_${RUN_ID}_${QUERY}.csv"
    fi
    if [[ "$FORMAT_CFG" == *"text"* ]]; then
        print_table "$QUERY" "$q_arg" "Query: $QUERY"
    fi
    exit 0
fi

run_menu
exit 0
