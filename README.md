# payments-api

A small payments API on AWS with two environments (staging, production), Terraform and a GitHub Actions pipeline with safe releases.

- **App:** Node.js 24 (LTS) + Fastify. `GET /health`, `POST /payments` with an `Idempotency-Key`, stored in DynamoDB. Distroless image running as non-root.
- **Infra:** one Terraform root module plus four modules, used by both environments. Each environment has its own state and lock.
- **Pipeline:** PRs get lint, tests, image scan, fmt, validate and plan for both environments. After merge: build once, deploy to staging, smoke test, manual approval, then production with the **same digest**. GitHub OIDC only.
- **Docs:** [Part 4: snippet review](docs/part4-review.md) · [Part 5: incident and restore drill](docs/part5-operations.md)

> **Pipeline runs**
> - Release (build once → staging + smoke test → manual approval → production, same digest): [run #4](https://github.com/Waseemhassan9/payments-api/actions/runs/46842280711). Screenshots: [job graph](docs/screenshots/release-run.png), [production approval](docs/screenshots/production-approval.png), [staging smoke test](docs/screenshots/staging-smoke-test.png)
> - Pull request checks (lint, tests, image scan, fmt, validate, plan staging + production): [PR #2](https://github.com/Waseemhassan9/payments-api/pull/2). Screenshot: [PR checks](docs/screenshots/pr-checks.png)
> - Restore drill (staging PITR → new table, ACTIVE in 751 s, 2/2 items, 0 mismatches): logs [restore-drill-20261202T090332Z.log](docs/restore-drill-20261202T090332Z.log) · [restore-drill-20261202T092127Z.log](docs/restore-drill-20261202T092127Z.log) · screenshots [restore](docs/screenshots/restore-drill.png), [verification](docs/screenshots/restore-drill-verify.png)
>
> The first three release runs failed and were fixed; they're left visible on purpose:
> 1. OIDC `sub` mismatch: GitHub now puts immutable owner and repo IDs in the claim. Fixed in the role trust policies.
> 2. The image scan blocked a Debian 12 base image with unfixed OpenSSL/glibc CVEs. Moved to `distroless/nodejs24-debian13`.
> 3. The staging smoke test caught replays coming back with fields in a different order (DynamoDB doesn't keep map order). The first response is now stored as exact JSON, with regression tests.

---

## Architecture

```mermaid
flowchart LR
  client([Client / payment provider]) -->|HTTPS 443| alb

  subgraph aws["AWS account · us-east-1 · one VPC per environment"]
    subgraph public["Public subnets (2 AZs)"]
      alb[Application Load Balancer<br/>TLS 1.2/1.3 · HTTP→HTTPS redirect]
      nat[NAT gateway<br/>1 in staging, 1 per AZ in prod]
    end
    subgraph private["Private subnets (2 AZs) · no public IPs"]
      ecs[ECS Fargate service<br/>payments-api tasks<br/>read-only root FS, uid 65532]
    end
    ddb[(DynamoDB payments-env<br/>PITR + deletion protection)]
    sm[[Secrets Manager<br/>payments/env/api-key]]
    ecr[(ECR payments-api<br/>immutable tags, scan on push)]
    cw[CloudWatch alarms<br/>5xx · unhealthy hosts · throttles]
    sns[SNS topic]
  end

  alb -->|8080, from ALB SG only| ecs
  ecs -->|gateway endpoint| ddb
  ecs -. secret injected at start-up .-> sm
  ecs -. image pull .-> ecr
  ecs --> nat
  cw --> sns

  gha[GitHub Actions] -->|OIDC: plan / push / deploy roles| aws
```

**Request path:** client → ALB (public subnets, HTTPS) → Fargate tasks (private subnets, reachable only from the ALB security group) → DynamoDB through a free gateway endpoint. Tasks reach ECR, Secrets Manager and CloudWatch Logs through the NAT gateway. ECR image layers come from S3 through the gateway endpoint.

**Release path:**

```mermaid
flowchart LR
  pr[Pull request] --> checks[lint · tests · image scan<br/>fmt · validate · plan staging + prod]
  checks -->|review + merge| build[build once<br/>tag = commit SHA<br/>push + scan digest]
  build --> stg[apply staging<br/>image@sha256]
  stg --> smoke[smoke test]
  smoke --> gate{{manual approval<br/>GitHub environment}}
  gate --> prod[apply production<br/>same image@sha256]
  prod --> smoke2[read-only smoke test]
```

## Repository layout

```
app/                       Node.js API, tests, Dockerfile
infra/
  bootstrap/               run once by an admin: state bucket, ECR, OIDC provider + 4 roles, secrets
  stack/                   the root module, shared by every environment
  modules/
    network/               VPC, public/private subnets, NAT, gateway endpoints
    dynamodb/              table with PITR, deletion protection, encryption
    service/               ALB + HTTPS + certificate, ECS cluster/service/task, IAM roles, logs
    monitoring/            SNS topic + the 3 alarms
  environments/            staging|production .tfvars and .s3.tfbackend (the only per-env files)
.github/workflows/         pr.yml (checks + plan), release.yml (build → staging → approval → prod)
scripts/                   smoke-test.sh, restore-drill.sh
docs/                      Part 4, Part 5, screenshots and the drill log
```

---

## The API

| | |
|---|---|
| `GET /health` | `200 {"status":"ok","version":"<git sha>"}`. Shallow, so a DynamoDB blip doesn't empty the target group. |
| `POST /payments` | Headers: `x-api-key`, `Idempotency-Key` (1-255 chars of `[A-Za-z0-9_.:-]`). Body: `{"amountMinor": 1050, "currency": "USD"}` |

**Rules**

- `amountMinor` must be a JSON **integer**, from 1 to 2^53-1, in minor units (cents, paisa). Floats, strings (`"1050"`), zero and negatives get `400`. Type coercion is turned off on purpose.
- `currency` must be an uppercase ISO 4217 code the runtime knows (`USD`, `PKR`, `EUR`...). Unknown fields get `400`.
- **Idempotency:** the first request with a key stores `{requestHash, statusCode, response}` with a DynamoDB conditional put (`attribute_not_exists(pk)`), so concurrent duplicates can't both win.
  - Same key + same body → the **first answer**, byte for byte, with header `idempotent-replayed: true`. Key order in the JSON doesn't matter; the hash is over the normalised `{amountMinor, currency}`.
  - Same key + different body → `422 idempotency_key_reused`.
- Responses: `201` created/replayed, `400` validation, `401` bad or missing API key, `415` non-JSON, `422` key reuse, `500` with a request ID only (no internals).

```bash
curl -s -X POST https://<alb>/payments \
  -H 'content-type: application/json' -H "x-api-key: $API_KEY" \
  -H 'Idempotency-Key: order-1234' -d '{"amountMinor":2500,"currency":"PKR"}'
```

---

## How to run it

### 1. Locally (no AWS, no cost)

```bash
cd app && npm ci
npm run lint
npm test                                       # 29 unit tests, in-memory store
docker run -d -p 8000:8000 amazon/dynamodb-local
DYNAMODB_ENDPOINT=http://localhost:8000 npm test   # + 3 integration tests against real DynamoDB API

# or the whole thing in Docker:
docker compose up --build
curl localhost:8080/health
curl -i -X POST localhost:8080/payments -H 'content-type: application/json' \
  -H 'x-api-key: local-dev-key' -H 'Idempotency-Key: demo-1' -d '{"amountMinor":2500,"currency":"PKR"}'
```

### 2. In AWS

Prerequisites: Terraform >= 1.11 (CI uses 1.17.2), AWS CLI v2, an admin identity used **only** for the bootstrap (an IAM Identity Center / `aws sso login` session or CloudShell, not long-lived keys), and the GitHub repo.

**a) Bootstrap (once, by hand):**

```bash
cd infra/bootstrap
cp terraform.tfvars.example terraform.tfvars    # set github_owner / github_repo
terraform init
terraform apply
terraform output                                # values for step b
```

This creates the state bucket (versioned, SSE-KMS, TLS-only, public access blocked), the ECR repository, the GitHub OIDC provider, four IAM roles, and one API-key secret per environment. The secret values are generated with an **ephemeral** resource and written through a **write-only** argument, so they never land in Terraform state. Then move the bootstrap state into the bucket: uncomment `backend.tf` and run `terraform init -migrate-state`.

**b) GitHub settings:**

- **Settings → Environments:** create `staging`, and `production` with **Required reviewers** (yourself) and **Deployment branches: `main` only**.
- **Repository variables** (Settings → Secrets and variables → Actions → *Variables*; these are identifiers, not secrets):
  `AWS_REGION`, `AWS_ACCOUNT_ID`, `TF_STATE_BUCKET`, `ECR_REPOSITORY_URL`, `PLAN_ROLE_ARN`, `ECR_PUSH_ROLE_ARN`, and `SELF_SIGNED_CERT=true` if you have no domain.
- **Environment variables:** `DEPLOY_ROLE_ARN` in `staging` = `deploy_role_arns.staging`, in `production` = `deploy_role_arns.production`.
- **Branch protection on `main`:** require a PR, a review, and the `pull-request` checks.

**c) Ship:** open a PR (checks + plans), merge, watch `release`, approve production.

**d) Tear down** (everything must be gone afterwards):

```bash
cd infra/stack
for env in production staging; do
  terraform init -reconfigure -backend-config=../environments/$env.s3.tfbackend -backend-config="bucket=<state bucket>"
  ARGS="-var-file=../environments/$env.tfvars -var account_id=<id> -var image=<ecr url>:teardown \
        -var table_deletion_protection=false -var alb_deletion_protection=false"
  # 1. switch off deletion protection on the table and the ALB only. Targeted on purpose:
  #    a full apply would also roll ECS to the placeholder image and hang.
  terraform apply   $ARGS -target=module.table -target=module.service.aws_lb.this
  # 2. destroy the environment
  terraform destroy $ARGS
done
cd ../bootstrap && terraform apply -var force_destroy=true && terraform destroy -var force_destroy=true
# (if bootstrap state was migrated into the bucket, move it back to local first: comment out backend.tf, terraform init -migrate-state)
```

To bring the environments back, run the **release** workflow on `main` (Actions → release → Run workflow), or push to `main`. Staging plus production with approval takes about 20 minutes. The bootstrap is left in place between runs because it costs under $1/month.

Teardown uses the admin identity on purpose. The pipeline's deploy roles have an explicit `Deny` on `dynamodb:DeleteTable`.

---

## Monthly cost of both environments (real account, us-east-1, on-demand, low traffic)

Rates (us-east-1, checked December 2026): Fargate $0.04048/vCPU-h + $0.004445/GB-h · ALB $0.0225/h + $0.008/LCU-h · NAT gateway $0.045/h + $0.045/GB · public IPv4 $0.005/h per address · 730 h/month.

| Item | Staging | Production | Notes |
|---|---:|---:|---|
| Fargate (0.25 vCPU / 0.5 GB per task) | $9.01 (1 task) | $18.02 (2 tasks) | $0.01234 per task-hour |
| ALB (hours + ~0.5 LCU) | $19.35 | $19.35 | |
| ALB public IPv4 (2 AZs) | $7.30 | $7.30 | |
| NAT gateway hours + EIP | $36.50 (1) | $73.00 (2) | biggest fixed cost |
| NAT data processing | ~$1 | ~$2 | DynamoDB and S3 bypass NAT via free gateway endpoints |
| DynamoDB on-demand + PITR | ~$1 | ~$2 | PITR $0.20/GB-month; tiny table |
| Secrets Manager (1 secret) | $0.40 | $0.40 | |
| CloudWatch (5 alarm metrics, logs) | ~$1.50 | ~$2.50 | |
| Container Insights | – | ~$3 | on in prod only |
| **Total** | **≈ $76** | **≈ $128** | |
| Shared: ECR storage, state bucket, KMS requests | | | ≈ $1 |

**About $205/month for both environments.** Roughly 60% of that is fixed network cost (NAT + ALB + IPv4), not compute. For this assignment I ran it for a few hours, about **$0.28/hour** with both environments up, then tore it down.

Ways to cut it further (not done, to keep the reference setup "production-shaped"):

- Replace NAT with interface endpoints for ECR, Logs and Secrets Manager (~$7.30 per endpoint per AZ, so cheaper only with one or two AZs).
- Share one ALB between environments with host rules.
- Use ARM64 (Graviton) Fargate (−20% compute).
- Scale staging to 0 at night.

---

## Main decisions

**Environments without copy-paste.** One root module (`infra/stack`) is used by both environments. The only per-environment files are a `.tfvars` (sizes, CIDR, NAT mode, retention) and a `.s3.tfbackend` (state key). Each environment has its own state object (`payments/<env>/terraform.tfstate`) and its own lock (`use_lockfile`: S3-native locking, no DynamoDB lock table needed since Terraform 1.10). I chose this over workspaces because workspaces share one backend config and make it too easy to apply to the wrong environment. `allowed_account_ids` in the provider is another guard.

**Terraform does the deploy.** The image digest is a Terraform variable. `terraform apply` with a saved plan updates the task definition and waits for ECS steady state (`wait_for_steady_state`), so a failing deploy fails the pipeline. There's one source of truth, no drift between "infra" and "deploy", and rollback is "apply the previous digest". The trade-off: every deploy is a full plan, which is slower (minutes).

**Safe releases.**

- The image is built once, tagged with the commit SHA, and the repo has immutable tags.
- Production receives the exact digest staging tested.
- Rolling deploy at 100/200%: new tasks must pass the ALB health check before old ones stop.
- The ECS circuit breaker rolls back automatically if tasks fail.
- Production is behind a GitHub environment with required reviewers and a `main`-only rule.

**Identity: four OIDC roles, each trusting one exact `sub`.** GitHub now includes immutable owner and repo IDs in the `sub` (`repo:Waseemhassan9@169898706/payments-api@1480406592:environment:production`), and the trust policies match that exact form. A repo that is deleted and recreated under the same name, or an account name that someone else takes over, gets different IDs and is refused.

- `plan` (`pull_request` / `main`): `ReadOnlyAccess` plus an explicit **Deny** on data reads (DynamoDB items, secret values, SSM parameters, log events, S3 objects outside the state bucket). A PR's Terraform code runs during plan, so this role must not be able to read customer data. Plans run with `-lock=false`, so it writes nothing at all.
- `ecr-push` (`main` only): push and scan one repository.
- `deploy-staging` / `deploy-production` (`environment:<env>`): can only touch their own state key, their own table (never `DeleteTable`) and IAM roles named `payments-<env>-*`, and can `PassRole` only to ECS tasks. Only the staging role can read its API key, for the write smoke test; the production smoke test is read-only.

**Least privilege at runtime.** The task role has `dynamodb:GetItem` and `dynamodb:PutItem` on its own table ARN, and nothing else. The execution role can pull its one image, write its one log group, and read its one secret.

**Secret.** `payments/<env>/api-key` is created by the bootstrap (value never in state). ECS injects it as `API_KEY` at task start (`secrets` / `valueFrom`). The app refuses to start without it, so a missing secret becomes a failed deploy and an automatic rollback, not a broken service.

**HTTPS.** If `domain_name` + `route53_zone_id` are set, the ALB gets a public ACM certificate validated through DNS and renewed by AWS. **I don't have a domain for this account**, so the default is a self-signed certificate for the ALB's DNS name, made with the `tls` provider and imported into ACM. Traffic is encrypted, but clients can't verify it, so the smoke test uses `--insecure` (`SELF_SIGNED_CERT=true`). In a real setup the certificate would always be ACM with a real domain. The self-signed key also lives in Terraform state, which is acceptable only for a demo.

**Alarms** (to an SNS topic, optional e-mail subscribers):

- Target + ALB 5xx ≥ 5/min in 2 of 3 minutes.
- `UnHealthyHostCount` > 0 for 2 minutes.
- DynamoDB read + write throttle events > 0.

**Image.** Multi-stage build. The runtime is `distroless/nodejs24-debian13:nonroot`: no shell, no package manager, uid 65532, files owned by root. The task sets `readonlyRootFilesystem`. The PR pipeline checks that the user isn't root and scans with Grype. The release pipeline scans the pushed digest before deploying.

**Actions supply chain.** Every third-party action is pinned to a full commit SHA. Dependabot keeps actions, npm, Docker and Terraform providers up to date.

**Idempotency storage.** One item per key, keyed `IDEMPOTENCY#<key>`, with the response stored on it. That keeps the write a single conditional put. Because creating a payment here is one DynamoDB write (no external provider call), there's no "in-progress" state to handle. With a real payment provider in the middle, I'd write a `PENDING` record first, return `409` to concurrent duplicates, and expire stale locks.

## What I'd do next with more time

- **Separate AWS accounts** per environment (AWS Organizations + SCPs). Today both live in one account, so the deploy roles' `ec2:*`/`ecs:*` are account-wide; the account would become the real blast-radius boundary.
- **Canary / blue-green deploys** with automatic rollback on the 5xx rate (see Part 5). The circuit breaker only catches tasks that fail health checks.
- **AWS WAF** on the ALB (managed rule sets, rate limit). ALB access logs to S3. VPC flow logs.
- **Customer-managed KMS keys** for DynamoDB, Secrets Manager, logs and SNS.
- **Auto scaling** for the service on CPU and request count. A deep `/ready` check.
- **Pin base images by digest.** Generate an SBOM and sign images (cosign); verify the signature before deploy.
- Plan output as a PR comment, and policy checks on the plan (OPA/Conftest, Checkov).
- A real ledger model: payment state machine, `GET /payments/{id}`, provider integration, webhooks via SQS.
- API keys per client (scoped idempotency keys per client) instead of one shared key, and secret rotation with dual-key overlap.

## Notes and limits

- Single AWS account for both environments (personal account). Environment isolation is by naming, separate VPCs, separate state keys and IAM scoping, not by account.
- **AI tools used:** Claude (Anthropic), in the Claude desktop app (Cowork), helped scaffold the code, Terraform, workflows and write-ups. I reviewed, ran and tested everything, and the design decisions above are mine to defend.
