# Part 5: Operations

## Incident: 9 PM, right after a deploy, 10% of payment requests return 5xx and provider webhooks time out

**My working assumption:** the deploy caused it until proven otherwise. The timing matches, and 10% looks like "some tasks are bad" (a mixed rollout, one bad AZ, or one bad code path), not "everything is down". Payments are at stake, so I **roll back first and diagnose second**. A rollback to a known-good digest is cheap and safe here because the API is idempotent: clients and the provider retry with the same `Idempotency-Key` and get the first answer, so nothing is charged twice.

### First 15 minutes

| Time | What I do | Why |
|------|-----------|-----|
| 0-2 min | Acknowledge the page (5xx alarm). Open an incident channel, name myself incident commander, and post: *"Payments API 5xx ~10% since 21:0x deploy of `<sha>`. Rolling back. Next update 21:15."* Freeze deploys: cancel any pending production approval and pause the release workflow. | Someone owns it, people know, nobody ships on top of it. |
| 2-5 min | **Confirm scope fast, from dashboards only:** ALB `HTTPCode_Target_5XX` vs `HTTPCode_ELB_5XX` (app errors or no healthy target / timeouts?), `UnHealthyHostCount`, `TargetResponseTime` p99, ECS service events (is a deployment still `IN_PROGRESS`, did tasks stop?), DynamoDB throttles and latency. In Logs Insights, filter `level >= 50` (errors) for the new task-definition revision. | Three minutes to see whether it's the new version (errors only from new tasks, or new tasks crashing or failing health checks) or something else (DynamoDB throttles, provider outage, NAT/AZ). Not to find the root cause. |
| 5-8 min | **Roll back** (below), unless the data clearly points away from the deploy, for example DynamoDB throttling at the same time as a traffic spike. | Rollback is the fastest way back to safe. |
| 8-12 min | Watch it recover: 5xx back to baseline, unhealthy hosts 0, p99 latency normal. Smoke test (`scripts/smoke-test.sh`, read-only in prod). Check that webhook requests from the provider now get 2xx in time. | Prove the fix instead of assuming it. |
| 12-15 min | **Webhooks:** check the provider dashboard for failed or retrying deliveries. Most providers retry with backoff. If deliveries were exhausted, ask them to redeliver, or use their "resend" API for that time window. Our handlers must be idempotent on the provider's event ID. Status update in the channel. If it was customer-visible, tell support and update the status page. | Webhook timeouts mean missed payment status changes (succeeded, failed, refunded). Reconciling them matters more than the 5xx itself. |

After that: open a ticket to reconcile the incident window. Compare our records against the provider's report for 21:00 to recovery and look for payments stuck in an intermediate state or missing status updates. Then write a blameless post-mortem within 48 hours.

### The rollback

The pipeline deploys an image **by digest** and keeps every image (immutable tags, last 50 retained), so a rollback is "deploy the previous digest". There are three levels, fastest first:

1. **Automatic:** the ECS deployment circuit breaker rolls back by itself if the new tasks fail to start or fail health checks. That doesn't help here, because the new tasks are *healthy* but return some 5xx, so the health check passes.
2. **Fastest manual (about 2-4 min), ECS directly:** point the service back at the previous task definition revision. It holds the previous image digest.

   ```bash
   aws ecs describe-services --cluster payments-production --services payments-production \
     --query 'services[0].deployments[].{status:status,td:taskDefinition,running:runningCount}'
   aws ecs list-task-definitions --family-prefix payments-production --sort DESC --max-items 3
   aws ecs update-service --cluster payments-production --service payments-production \
     --task-definition payments-production:<previous-revision>
   aws ecs wait services-stable --cluster payments-production --services payments-production
   ```

   New tasks start alongside the old ones and the ALB drains the bad tasks (deregistration delay 30 s). Terraform state now differs from reality, which is fine for an emergency; step 3 fixes it.
3. **Proper (git is the source of truth):** `git revert` the bad commit, merge, and the release pipeline deploys. Or re-run the last good release run (`workflow_dispatch`), which redeploys its digest through staging and the production approval. That brings Terraform back in line.

If the bad release included a **schema or data change** (new item shape written by the new version), I'd check that the old version can still read items written in the last minutes before rolling back. That's why changes must be backward compatible for one release (expand, then contract).

### What I'd change so it can't happen again

The root cause decides the code fix. These changes stop the *class* of incident:

- **Canary / blue-green with automatic rollback on 5xx.** Use ECS blue/green (native ECS blue/green deployments or CodeDeploy) with ALB weighted target groups: send 5-10% of traffic to the new version for 10 minutes, and a CloudWatch alarm on that target group's 5xx rate or p99 latency rolls back automatically. A health check alone can't catch "healthy but returns some 5xx". This would have contained the incident to a small slice for a few minutes, with no human involved.
- **A better production gate:** the smoke test after the production deploy runs before traffic shifts (test listener), not after.
- **A stronger staging test:** a short replayed or synthetic load test plus a **webhook contract test** (a signed sample webhook from the provider's sandbox through our endpoint, with a latency budget) in staging before the approval button appears.
- **Webhook handling off the hot path:** acknowledge provider webhooks fast (verify signature, write the event to SQS or DynamoDB, return 200 within ~100 ms) and process them asynchronously. A slow or failing deploy then delays processing instead of timing out the provider and triggering their retry storms.
- **Deploy windows and error budget:** no production deploys at 9 PM local unless it's a hotfix. Deploy when the team is around and traffic is lower. Freeze deploys when the error budget is burned.
- **Alarm tuning:** page on the 5xx *rate* (5xx / requests), and alert on p99 latency and on webhook endpoint errors separately, so a 10% partial failure pages within 2 minutes.
- **Runbook:** this page, with the exact commands, linked from the alarm description.

---

## Restore drill: staging table to a point in time

PITR is enabled on both tables (`infra/modules/dynamodb`). A restore **always creates a new table**; it never overwrites the source. That is safer: you check the copy before deciding what to do with it.

### Commands

`scripts/restore-drill.sh` does all of this and logs to `docs/restore-drill-<timestamp>.log`. The steps:

```bash
REGION=us-east-1
SOURCE=payments-staging
TARGET=payments-staging-restore-$(date -u +%Y%m%dT%H%M%SZ)

# 1. Is PITR on, and what is the restorable window?
aws dynamodb describe-continuous-backups --table-name $SOURCE --region $REGION \
  --query 'ContinuousBackupsDescription.PointInTimeRecoveryDescription'
# -> EarliestRestorableDateTime / LatestRestorableDateTime (about now - 5 min)

# 2. Restore to a chosen second (for example just before a bad write)
aws dynamodb restore-table-to-point-in-time --region $REGION \
  --source-table-name $SOURCE --target-table-name $TARGET \
  --restore-date-time 2026-12-02T15:30:00Z \
  --billing-mode-override PAY_PER_REQUEST

# 3. Wait for ACTIVE
aws dynamodb wait table-exists --table-name $TARGET --region $REGION
aws dynamodb describe-table --table-name $TARGET --region $REGION \
  --query 'Table.{Status:TableStatus,Items:ItemCount,Restore:RestoreSummary}'
```

**Evidence (run on 2 Dec 2026 against the deployed staging table):** restored `payments-staging` to `2026-12-02T08:58:32Z` into `payments-staging-restore-20261202T090332Z`. ACTIVE after **751 s**; the logs are in `docs/restore-drill-*.log`, with screenshots in `docs/screenshots/restore-drill*.png`.

- Item count: 2 in the source, 2 restored. 0 items newer than the restore time. Sampled items identical.
- The restored table came up with **PITR disabled and deletion protection off**. That is the point about settings that do not carry over.
- The first run reported 2 false "DIFF"s because it hashed the raw CLI JSON, and DynamoDB doesn't keep attribute order. I fixed the check to compare the fields in a fixed order and re-ran it in `VERIFY_TABLE` mode: 0 mismatches.

### Checking the restored data before using it

1. **The restore itself:** `RestoreSummary.RestoreDateTime` equals the time I asked for, and the status is `ACTIVE`.
2. **Counts:** the item count of the restored table matches what I expect at that time. Count the source with a filter `createdAt <= T`, or use the count from an S3 export at T. A restored table can't have more items than existed at T.
3. **Nothing from after T:** a scan with `createdAt > T` returns 0 items.
4. **Content matches:** for a sample of keys (random, plus any keys named in the incident), compare item hashes between source and restore. Items not changed after T must be identical. The known-bad items should show their *pre-incident* values.
5. **Application-level check:** run the app's read path against the restored table (a staging task with `PAYMENTS_TABLE=<restored>`, or a script). Replaying a known `Idempotency-Key` must return its original payment, and `requestHash` must still match the body.
6. **Reconcile with the outside world:** compare against the payment provider's records for the window. The provider is the other half of the truth for payments.
7. **Settings a restore does NOT copy:** PITR, deletion protection, TTL, auto scaling, tags, CloudWatch alarms and IAM policies (which name the table ARN). Turn PITR and deletion protection on before the table holds anything important.

### Using it

I wouldn't swap the whole table unless the source is truly lost. Usually only some items are bad, so I **copy the correct versions of the affected items back** into the live table (a reviewed script, conditional writes, logged). If the whole table must be replaced: stop writes (scale the service to 0 or put up a maintenance response), point `PAYMENTS_TABLE` and the IAM policy at the restored table through Terraform (`terraform import` the restored table into the module, or rename via a new variable), apply, then turn writes back on. Then delete the drill table: `aws dynamodb delete-table --table-name $TARGET`.

Drills should run regularly (quarterly) with the time-to-restore recorded, so the RTO we promise is one we have measured.
