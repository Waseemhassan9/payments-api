#!/usr/bin/env bash
# DynamoDB point-in-time restore drill (staging).
#
#   ./scripts/restore-drill.sh [restore-time-ISO8601]   e.g. 2026-12-02T15:30:00Z
#
# Restores payments-staging into a NEW table (a restore never overwrites the
# source), waits for it, then checks it before anyone uses it. Everything is
# logged to docs/restore-drill-<timestamp>.log for the evidence.
set -euo pipefail

SOURCE=${SOURCE_TABLE:-payments-staging}
REGION=${AWS_REGION:-us-east-1}
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
# VERIFY_TABLE=<restored table> skips the restore and only re-runs the checks.
TARGET="${VERIFY_TABLE:-${SOURCE}-restore-${STAMP}}"
RESTORE_TIME=${1:-$(date -u -d '-5 minutes' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-5M +%Y-%m-%dT%H:%M:%SZ)}
LOG="docs/restore-drill-${STAMP}.log"
mkdir -p docs
exec > >(tee -a "$LOG") 2>&1

aws() { command aws --region "$REGION" "$@"; }
echo "== restore drill $STAMP: $SOURCE -> $TARGET at $RESTORE_TIME (region $REGION)"
aws sts get-caller-identity --query Arn --output text

echo "== 1. PITR status and restorable window of the source"
aws dynamodb describe-continuous-backups --table-name "$SOURCE" \
  --query 'ContinuousBackupsDescription.PointInTimeRecoveryDescription'

if [[ -n "${VERIFY_TABLE:-}" ]]; then
  echo "== verify-only mode: checking existing restored table $TARGET"
  RESTORE_TIME=$(aws dynamodb describe-table --table-name "$TARGET" --query 'Table.RestoreSummary.RestoreDateTime' --output text)
  [[ "$RESTORE_TIME" == "None" ]] && RESTORE_TIME=${1:?pass the restore time used, e.g. 2026-12-02T08:58:32Z}
else
echo "== 2. start restore"
aws dynamodb restore-table-to-point-in-time \
  --source-table-name "$SOURCE" \
  --target-table-name "$TARGET" \
  --restore-date-time "$RESTORE_TIME" \
  --billing-mode-override PAY_PER_REQUEST \
  --query 'TableDescription.{Table:TableName,Status:TableStatus,RestoreInProgress:RestoreSummary.RestoreInProgress,RestoreTime:RestoreSummary.RestoreDateTime}'

echo "== 3. wait until ACTIVE (usually minutes; long for big tables)"
# (the built-in waiter gives up after ~8 minutes; restores often take longer)
start=$(date +%s)
until [[ "$(aws dynamodb describe-table --table-name "$TARGET" --query Table.TableStatus --output text 2>/dev/null)" == "ACTIVE" ]]; do
  [[ $(( $(date +%s) - start )) -gt 3600 ]] && { echo "FAIL: restore not ACTIVE after 60 min"; exit 1; }
  echo "  $(date -u +%H:%M:%S) still restoring..."; sleep 30
done
echo "restore took $(( $(date +%s) - start ))s"
fi
aws dynamodb describe-table --table-name "$TARGET" \
  --query 'Table.{Status:TableStatus,Items:ItemCount,Restore:RestoreSummary,SSE:SSEDescription.Status,Key:KeySchema}'

echo "== 4. checks before use"
count() { aws dynamodb scan --table-name "$1" --select COUNT --consistent-read --query Count --output text; }
# (fine for staging-sized tables; for big tables compare with an export to S3 + Athena instead)
src_count=$(count "$SOURCE"); dst_count=$(count "$TARGET")
echo "items: source(now)=$src_count restored(@$RESTORE_TIME)=$dst_count"
[[ "$dst_count" -le "$src_count" ]] || echo "WARN: restored table has MORE items than source now (deletes after restore time?)"

echo "-- no item newer than the restore time:"
newer=$(aws dynamodb scan --table-name "$TARGET" --select COUNT \
  --filter-expression 'createdAt > :t' --expression-attribute-values "{\":t\":{\"S\":\"$RESTORE_TIME\"}}" \
  --query Count --output text)
echo "items with createdAt > restore time: $newer"; [[ "$newer" == "0" ]] || { echo "FAIL"; exit 1; }

echo "-- sample of items present in both tables with identical content:"
mismatch=0
for pk in $(aws dynamodb scan --table-name "$TARGET" --max-items 20 --projection-expression pk --query 'Items[].pk.S' --output text | tr '\t' '\n' | grep -v '^None$' || true); do
  key="{\"pk\":{\"S\":\"$pk\"}}"
  # Project the attributes in a fixed order: DynamoDB (and so the CLI's JSON)
  # does not keep attribute order, so hashing the raw JSON gives false DIFFs.
  fields='Item.[pk.S, requestHash.S, statusCode.N, response.S || to_string(response.M), createdAt.S]'
  a=$(aws dynamodb get-item --table-name "$SOURCE" --key "$key" --consistent-read --query "$fields" --output json | sha256sum | cut -c1-16)
  b=$(aws dynamodb get-item --table-name "$TARGET" --key "$key" --consistent-read --query "$fields" --output json | sha256sum | cut -c1-16)
  if [[ "$a" == "$b" ]]; then echo "  same  $pk"; else echo "  DIFF  $pk"; mismatch=$((mismatch+1)); fi
done
echo "sample mismatches: $mismatch (expected 0 unless items changed after the restore time)"

echo "-- settings a restore does NOT copy (must be re-applied before real use):"
aws dynamodb describe-continuous-backups --table-name "$TARGET" \
  --query 'ContinuousBackupsDescription.PointInTimeRecoveryDescription.PointInTimeRecoveryStatus'
aws dynamodb describe-table --table-name "$TARGET" --query 'Table.DeletionProtectionEnabled'
echo "(PITR, deletion protection, TTL, auto scaling, tags, alarms and IAM all have to be set on the new table)"

echo "== done. Restored table: $TARGET. Delete it after the drill:"
echo "   aws dynamodb delete-table --table-name $TARGET --region $REGION"
