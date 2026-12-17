#!/usr/bin/env bash
# Offline tests for rds_fleet_explorer.sh. No real AWS account is needed:
# a fake `aws` stub answers describe-*, list-tags-for-resource and
# sts get-caller-identity with a small fixed fleet.
#
# Usage: bash ./tests/test_offline.sh
# NOTE: scripts are always run via `bash ...`, never executed directly:
# GitHub's web upload strips the executable bit, so direct execution
# fails with exit 126 (Permission denied) in CI.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SCRIPT_DIR"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$1"; }

# --- --help / bash syntax ---------------------------------------------------
bash "$SCRIPT_DIR/rds_fleet_explorer.sh" --help | grep -q "Usage:" || fail "--help"
pass "--help"
bash -n "$SCRIPT_DIR/rds_fleet_explorer.sh" || fail "bash -n"
pass "bash -n"

# --- fake aws stub ----------------------------------------------------------
# Fleet (2 regions, 1 account 111111111111):
#   us-east-1: aurora-prd cluster (global primary, tags OK, deletion on),
#              aurora-prd-instance-1 (AWSBackup=true, no window tag),
#              pg14-standalone (no AWSBackup tag, deletion off),
#              pg15-standalone (AWSBackup=false, deletion on)
#   eu-west-1: aurora-sec cluster + instance (global secondary - skipped)
mkdir -p "$TMP/bin"
cat > "$TMP/bin/aws" <<'EOS'
#!/usr/bin/env bash
# Fake aws for tests. Parses --region and --resource-name, answers by
# service + operation found in the arguments.
region=""; resource=""; group=""
prev=""
for a in "$@"; do
    if [[ "$prev" == "--region" ]]; then region="$a"; fi
    if [[ "$prev" == "--resource-name" ]]; then resource="$a"; fi
    if [[ "$prev" == "--db-cluster-parameter-group-name" || "$prev" == "--db-parameter-group-name" ]]; then group="$a"; fi
    prev="$a"
done
args="$*"
if [[ "$args" == *"sts get-caller-identity"* ]]; then
    echo '{"Account":"111111111111","UserId":"AIDATEST","Arn":"arn:aws:iam::111111111111:user/test"}'
elif [[ "$args" == *"ec2 describe-regions"* ]]; then
    echo '{"Regions":[{"RegionName":"us-east-1"},{"RegionName":"eu-west-1"}]}'
elif [[ "$args" == *"describe-global-clusters"* ]]; then
    echo '{"GlobalClusters":[{"GlobalClusterIdentifier":"global-1","GlobalClusterMembers":[{"DBClusterArn":"arn:aws:rds:us-east-1:111111111111:cluster:aurora-prd","IsWriter":true},{"DBClusterArn":"arn:aws:rds:eu-west-1:111111111111:cluster:aurora-sec","IsWriter":false}]}]}'
elif [[ "$args" == *"describe-db-clusters"* ]]; then
    if [[ "$region" == "eu-west-1" ]]; then
        echo '{"DBClusters":[{"DBClusterIdentifier":"aurora-sec","Engine":"aurora-postgresql","EngineVersion":"14.12","Status":"available","Endpoint":"aurora-sec.cluster-zzzz.eu-west-1.rds.amazonaws.com","DeletionProtection":true,"GlobalClusterIdentifier":"global-1","DBClusterParameterGroup":"aurora-sec-params","DBClusterArn":"arn:aws:rds:eu-west-1:111111111111:cluster:aurora-sec"}]}'
    else
        echo '{"DBClusters":[{"DBClusterIdentifier":"aurora-prd","Engine":"aurora-postgresql","EngineVersion":"14.12","Status":"available","Endpoint":"aurora-prd.cluster-xxxx.us-east-1.rds.amazonaws.com","DeletionProtection":true,"GlobalClusterIdentifier":"global-1","DBClusterParameterGroup":"aurora-prd-params","DBClusterArn":"arn:aws:rds:us-east-1:111111111111:cluster:aurora-prd"}]}'
    fi
elif [[ "$args" == *"describe-db-instances"* ]]; then
    if [[ "$region" == "eu-west-1" ]]; then
        echo '{"DBInstances":[{"DBInstanceIdentifier":"aurora-sec-instance-1","Engine":"aurora-postgresql","EngineVersion":"14.12","DBInstanceStatus":"available","Endpoint":{"Address":"aurora-sec-instance-1.zzzz.eu-west-1.rds.amazonaws.com"},"DBInstanceClass":"db.r6g.large","MultiAZ":false,"DeletionProtection":true,"DBClusterIdentifier":"aurora-sec","DBParameterGroups":[{"DBParameterGroupName":"aurora-sec-instance-params"}],"DBInstanceArn":"arn:aws:rds:eu-west-1:111111111111:db:aurora-sec-instance-1"}]}'
    else
        echo '{"DBInstances":[
          {"DBInstanceIdentifier":"aurora-prd-instance-1","Engine":"aurora-postgresql","EngineVersion":"14.12","DBInstanceStatus":"available","Endpoint":{"Address":"aurora-prd-instance-1.xxxx.us-east-1.rds.amazonaws.com"},"DBInstanceClass":"db.r6g.large","MultiAZ":false,"DeletionProtection":true,"DBClusterIdentifier":"aurora-prd","DBParameterGroups":[{"DBParameterGroupName":"aurora-prd-instance-params"}],"DBInstanceArn":"arn:aws:rds:us-east-1:111111111111:db:aurora-prd-instance-1"},
          {"DBInstanceIdentifier":"pg14-standalone","Engine":"postgres","EngineVersion":"14.12","DBInstanceStatus":"available","Endpoint":{"Address":"pg14-standalone.xxxx.us-east-1.rds.amazonaws.com"},"DBInstanceClass":"db.m5.large","MultiAZ":false,"DeletionProtection":false,"DBParameterGroups":[{"DBParameterGroupName":"pg14-params"}],"DBInstanceArn":"arn:aws:rds:us-east-1:111111111111:db:pg14-standalone"},
          {"DBInstanceIdentifier":"pg15-standalone","Engine":"postgres","EngineVersion":"15.5","DBInstanceStatus":"available","Endpoint":{"Address":"pg15-standalone.xxxx.us-east-1.rds.amazonaws.com"},"DBInstanceClass":"db.m5.large","MultiAZ":false,"DeletionProtection":true,"DBParameterGroups":[{"DBParameterGroupName":"pg15-params"}],"DBInstanceArn":"arn:aws:rds:us-east-1:111111111111:db:pg15-standalone"}
        ]}'
    fi
elif [[ "$args" == *"describe-db-cluster-parameters"* || "$args" == *"describe-db-parameters"* ]]; then
    # pg_tle + force_ssl per parameter group:
    #   aurora-prd-params: pg_tle in both, force_ssl 1 (OK)
    #   aurora-prd-instance-params: allowed pg_tle only; preload and
    #       force_ssl come from the parent cluster group (OK by merge)
    #   pg14-params: preload has no pg_tle, force_ssl 0
    #   pg15-params: preload has pg_tle, allowed has no pg_tle, force_ssl 1
    case "$group" in
        aurora-prd-params|aurora-sec-params)
            echo '{"Parameters":[{"ParameterName":"shared_preload_libraries","ParameterValue":"pg_tle,pg_stat_statements"},{"ParameterName":"rds.allowed_extensions","ParameterValue":"pg_tle,postgis"},{"ParameterName":"rds.force_ssl","ParameterValue":"1"}]}' ;;
        aurora-prd-instance-params|aurora-sec-instance-params)
            echo '{"Parameters":[{"ParameterName":"shared_preload_libraries","ParameterValue":""},{"ParameterName":"rds.allowed_extensions","ParameterValue":"pg_tle"},{"ParameterName":"rds.force_ssl","ParameterValue":""}]}' ;;
        pg14-params)
            echo '{"Parameters":[{"ParameterName":"shared_preload_libraries","ParameterValue":"pg_stat_statements"},{"ParameterName":"rds.allowed_extensions","ParameterValue":"pg_tle"},{"ParameterName":"rds.force_ssl","ParameterValue":"0"}]}' ;;
        pg15-params)
            echo '{"Parameters":[{"ParameterName":"shared_preload_libraries","ParameterValue":"pg_tle"},{"ParameterName":"rds.allowed_extensions","ParameterValue":"postgis"},{"ParameterName":"rds.force_ssl","ParameterValue":"1"}]}' ;;
        *) echo '{"Parameters":[{"ParameterName":"shared_preload_libraries","ParameterValue":"pg_tle"},{"ParameterName":"rds.allowed_extensions","ParameterValue":"pg_tle"},{"ParameterName":"rds.force_ssl","ParameterValue":"1"}]}' ;;
    esac
elif [[ "$args" == *"list-tags-for-resource"* ]]; then
    case "$resource" in
        *aurora-prd) echo '{"TagList":[{"Key":"AWSBackup","Value":"true"},{"Key":"AWSBackupWindow","Value":"daily"},{"Key":"Env","Value":"prod"}]}' ;;
        *aurora-prd-instance-1) echo '{"TagList":[{"Key":"AWSBackup","Value":"true"},{"Key":"Env","Value":"prod"}]}' ;;
        *pg14-standalone) echo '{"TagList":[{"Key":"Env","Value":"prod"}]}' ;;
        *pg15-standalone) echo '{"TagList":[{"Key":"AWSBackup","Value":"false"},{"Key":"AWSBackupWindow","Value":"daily"}]}' ;;
        *) echo '{"TagList":[{"Key":"AWSBackup","Value":"true"},{"Key":"AWSBackupWindow","Value":"daily"}]}' ;;
    esac
else
    echo '{}'
fi
exit 0
EOS
chmod +x "$TMP/bin/aws"
export PATH="$TMP/bin:$PATH"

# --- test conf (shipped conf, with test regions / output) -------------------
sed -e 's|^region=$|region=us-east-1,eu-west-1|' \
    -e "s|^output-dir=./reports\$|output-dir=$TMP/reports|" \
    -e "s|^log-file=./reports/run.log\$|log-file=$TMP/run.log|" \
    "$SCRIPT_DIR/rds_fleet_explorer.conf" > "$TMP/test.conf"
grep -q "region=us-east-1,eu-west-1" "$TMP/test.conf" || fail "test conf regions not set"

# --- --check-config (no AWS calls) ------------------------------------------
bash "$SCRIPT_DIR/rds_fleet_explorer.sh" --conf "$TMP/test.conf" --check-config \
    | grep -q "Conf OK" || fail "--check-config"
pass "--check-config"

# --- scan-only: 4 scanned, 2 global secondaries skipped, 3 non-compliant ---
out="$(bash "$SCRIPT_DIR/rds_fleet_explorer.sh" --conf "$TMP/test.conf" --scan-only 2>&1)" \
    || fail "--scan-only exited non-zero"
echo "$out" | grep -q "Servers scanned      : 4" || fail "scan did not find 4 servers: $out"
echo "$out" | grep -q "Global secondaries skipped: 2" || fail "scan did not skip 2 global secondaries: $out"
echo "$out" | grep -q "Non-compliant        : 3" || fail "scan did not count 3 non-compliant: $out"
scan_file="$(ls "$TMP"/reports/rds_fleet_explorer_*.jsonl | head -1)"
test -f "$scan_file" || fail "scan file was not saved"
pass "--scan-only: 4 scanned, 2 secondaries skipped, 3 non-compliant"

# --- no-backup-tag: pg14 (missing), pg15 (disabled), aurora instance (no window) ---
out="$(bash "$SCRIPT_DIR/rds_fleet_explorer.sh" --conf "$TMP/test.conf" \
    --query no-backup-tag --format text 2>&1)" || fail "--query no-backup-tag failed"
echo "$out" | grep -q "pg14-standalone" || fail "no-backup-tag missed pg14-standalone"
echo "$out" | grep -q "pg15-standalone" || fail "no-backup-tag missed pg15-standalone"
echo "$out" | grep -q "aurora-prd-instance-1" || fail "no-backup-tag missed aurora-prd-instance-1"
echo "$out" | grep -q "MISSING_BACKUP_TAG" || fail "no-backup-tag has no MISSING_BACKUP_TAG row"
echo "$out" | grep -q "BACKUP_DISABLED" || fail "no-backup-tag has no BACKUP_DISABLED row"
echo "$out" | grep -q "MISSING_WINDOW_TAG" || fail "no-backup-tag has no MISSING_WINDOW_TAG row"
if echo "$out" | grep -q "aurora-prd "; then fail "no-backup-tag wrongly included aurora-prd"; fi
if echo "$out" | grep -q "aurora-sec"; then fail "no-backup-tag wrongly included a global secondary"; fi
pass "--query no-backup-tag (missing / disabled / missing window)"

# --- CSV export of the same query -------------------------------------------
bash "$SCRIPT_DIR/rds_fleet_explorer.sh" --conf "$TMP/test.conf" \
    --query no-backup-tag --format csv -o "$TMP/out" >/dev/null 2>&1 \
    || fail "CSV export failed"
csv="$(ls "$TMP"/out/rds_fleet_explorer_*_no-backup-tag.csv | head -1)"
test -f "$csv" || fail "CSV file was not written"
grep -q "pg14-standalone" "$csv" || fail "CSV has no pg14-standalone"
grep -q "backup_tag,backup_window_tag,backup_status" "$csv" || fail "CSV header is wrong"
pass "CSV export for no-backup-tag"

# --- deletion-off: only pg14-standalone --------------------------------------
out="$(bash "$SCRIPT_DIR/rds_fleet_explorer.sh" --conf "$TMP/test.conf" \
    --query deletion-off --format text 2>&1)" || fail "--query deletion-off failed"
echo "$out" | grep -q "pg14-standalone" || fail "deletion-off missed pg14-standalone"
if echo "$out" | grep -q "pg15-standalone"; then fail "deletion-off wrongly included pg15-standalone"; fi
pass "--query deletion-off"

# --- pg-version 14: pg14, aurora-prd, aurora instance; not pg15 --------------
out="$(bash "$SCRIPT_DIR/rds_fleet_explorer.sh" --conf "$TMP/test.conf" \
    --query pg-version --pg-version 14 --format text 2>&1)" || fail "--query pg-version failed"
echo "$out" | grep -q "pg14-standalone" || fail "pg-version 14 missed pg14-standalone"
echo "$out" | grep -q "aurora-prd" || fail "pg-version 14 missed aurora-prd"
if echo "$out" | grep -q "pg15-standalone"; then fail "pg-version 14 wrongly included pg15-standalone"; fi
pass "--query pg-version 14"

# --- global: aurora-prd only, secondary skipped ------------------------------
out="$(bash "$SCRIPT_DIR/rds_fleet_explorer.sh" --conf "$TMP/test.conf" \
    --query global --format text 2>&1)" || fail "--query global failed"
echo "$out" | grep -q "aurora-prd" || fail "global query missed aurora-prd"
if echo "$out" | grep -q "aurora-sec"; then fail "global query wrongly included a secondary"; fi
pass "--query global (secondary ignored)"

# --- no-pg-tle: pg14 (no preload), pg15 (not in allowed); aurora OK -----
out="$(bash "$SCRIPT_DIR/rds_fleet_explorer.sh" --conf "$TMP/test.conf" \
    --query no-pg-tle --format text 2>&1)" || fail "--query no-pg-tle failed"
echo "$out" | grep -q "pg14-standalone" || fail "no-pg-tle missed pg14-standalone"
echo "$out" | grep -q "pg15-standalone" || fail "no-pg-tle missed pg15-standalone"
echo "$out" | grep -q "NOT_IN_SHARED_PRELOAD" || fail "no-pg-tle has no NOT_IN_SHARED_PRELOAD row"
echo "$out" | grep -q "NOT_IN_ALLOWED_EXTENSIONS" || fail "no-pg-tle has no NOT_IN_ALLOWED_EXTENSIONS row"
if echo "$out" | grep -q "aurora-prd "; then fail "no-pg-tle wrongly included aurora-prd"; fi
pass "--query no-pg-tle"

# --- pg-tle-ok: aurora cluster + instance (instance inherits cluster group) --
out="$(bash "$SCRIPT_DIR/rds_fleet_explorer.sh" --conf "$TMP/test.conf" \
    --query pg-tle-ok --format text 2>&1)" || fail "--query pg-tle-ok failed"
echo "$out" | grep -q "aurora-prd" || fail "pg-tle-ok missed aurora-prd"
echo "$out" | grep -q "aurora-prd-instance-1" || fail "pg-tle-ok missed aurora-prd-instance-1"
if echo "$out" | grep -q "pg14-standalone"; then fail "pg-tle-ok wrongly included pg14-standalone"; fi
pass "--query pg-tle-ok (Aurora instance inherits cluster parameter group)"

# --- no-force-ssl: only pg14 (force_ssl 0) ------------------------------------
out="$(bash "$SCRIPT_DIR/rds_fleet_explorer.sh" --conf "$TMP/test.conf" \
    --query no-force-ssl --format text 2>&1)" || fail "--query no-force-ssl failed"
echo "$out" | grep -q "pg14-standalone" || fail "no-force-ssl missed pg14-standalone"
echo "$out" | grep -q "NOT_ENABLED" || fail "no-force-ssl has no NOT_ENABLED row"
if echo "$out" | grep -q "pg15-standalone"; then fail "no-force-ssl wrongly included pg15-standalone"; fi
pass "--query no-force-ssl"

# --- force-ssl-ok: aurora cluster + instance, pg15 -----------------------------
out="$(bash "$SCRIPT_DIR/rds_fleet_explorer.sh" --conf "$TMP/test.conf" \
    --query force-ssl-ok --format text 2>&1)" || fail "--query force-ssl-ok failed"
echo "$out" | grep -q "aurora-prd" || fail "force-ssl-ok missed aurora-prd"
echo "$out" | grep -q "pg15-standalone" || fail "force-ssl-ok missed pg15-standalone"
if echo "$out" | grep -q "pg14-standalone"; then fail "force-ssl-ok wrongly included pg14-standalone"; fi
pass "--query force-ssl-ok"

# --- interactive menu: option 2, no export, quit ------------------------------
out="$(printf '2\nn\n0\n' | bash "$SCRIPT_DIR/rds_fleet_explorer.sh" --conf "$TMP/test.conf" 2>&1)" \
    || fail "interactive menu failed"
echo "$out" | grep -q "Servers without backup tags" || fail "menu option 2 did not run"
echo "$out" | grep -q "pg14-standalone" || fail "menu option 2 missed pg14-standalone"
pass "interactive menu option 2 (no-backup-tag), then quit"

# --- --load-scan: same answers with no AWS calls ------------------------------
mkdir -p "$TMP/emptybin"
# A PATH with no aws at all: the run must not call AWS.
out="$(PATH="$TMP/emptybin:/usr/bin:/bin" bash "$SCRIPT_DIR/rds_fleet_explorer.sh" \
    --conf "$TMP/test.conf" --load-scan "$scan_file" \
    --query deletion-off --format text 2>&1)" || fail "--load-scan failed"
echo "$out" | grep -q "pg14-standalone" || fail "--load-scan deletion-off missed pg14-standalone"
pass "--load-scan answers queries with no AWS calls"

# --- shellcheck, if available ---------------------------------------------
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -S warning "$SCRIPT_DIR/rds_fleet_explorer.sh" || fail "shellcheck"
    shellcheck -S warning "$SCRIPT_DIR/tests/test_offline.sh" || fail "shellcheck (tests)"
    pass "shellcheck"
else
    printf 'SKIP: shellcheck not installed locally (CI runs it)\n'
fi

printf '\nAll offline tests passed.\n'
