# Part 4: problems in the snippet

The snippet has 15 problems. The first eight are the ones I would block a merge for. For each one: what is wrong, why it matters for a payments company, and the fix. The full fixed version is at the end. This repository's real workflows (`.github/workflows/pr.yml`, `release.yml`) and Terraform (`infra/`) are the long version of the same fixes.

| # | Problem | Severity |
|---|---------|----------|
| 1 | `pull_request_target` + checkout of the PR head runs untrusted code with secrets | Critical |
| 2 | Deploys from a pull request; no review, branch rule or approval before production | Critical |
| 3 | Long-lived AWS access keys stored as GitHub secrets | Critical |
| 4 | DB password printed to the build log | Critical |
| 5 | `terraform apply -auto-approve` with no saved, reviewed plan (and no `init`) | High |
| 6 | Local backend: state lost after every run, no locking, secrets in plain text | High |
| 7 | Task role: `dynamodb:*` on `*` | High |
| 8 | Security group opens all TCP ports to the whole internet | High |
| 9 | Mutable `:latest` tag: no traceability, no reliable rollback, staging and prod can run different code | High |
| 10 | DynamoDB table: no PITR, no deletion protection, name shared by every environment | High |
| 11 | No `permissions:` block, so the `GITHUB_TOKEN` gets the repo default (often write) | Medium |
| 12 | Actions pinned to movable tags (`@v4`), not commit SHAs | Medium |
| 13 | No tests, lint, image scan, ECR login or smoke test before deploy | Medium |
| 14 | No `concurrency`, no `environment`, no timeout; two runs can deploy and apply at once | Medium |
| 15 | The HCL does not parse (commas between attributes, link markup in references) | Low |

---

### 1. `pull_request_target` + checkout of the PR's head commit ("pwn request")

```yaml
on:
  pull_request_target:
...
- uses: actions/checkout@v4
  with:
    ref: ${{ github.event.pull_request.head.sha }}
```

`pull_request_target` runs in the context of the base repository. It has the repository's secrets and a token that can write. The checkout then fetches the attacker's code from the fork, and `docker build` and `terraform apply` run it. Anyone with a GitHub account can open a PR whose Dockerfile `RUN` step, or a Terraform `external` data source, sends `AWS_KEY`, `AWS_SECRET` and `DB_PASSWORD` to their own server.

**Why it matters for payments:** an outsider with no access to the company gets production AWS credentials and the database password. That means card or customer data can be stolen, payments can be changed, and the PCI DSS scope is broken. There may be a duty to report the breach.

**Fix:** use `on: pull_request` for checks. It runs fork code with no secrets and a read-only token, and forks get no OIDC token. Deploy only `on: push` to `main`. Never check out PR code inside `pull_request_target`. (Recent versions of `actions/checkout` now refuse this pattern unless you set `allow-unsafe-pr-checkout: true`.)

### 2. Deploying from a pull request, with no gate before production

The only job is `deploy`, and it runs for every PR. Unreviewed code goes to the real environment before anyone approves it. Staging, smoke test, manual approval, branch protection: none of them exist.

**Why it matters for payments:** one bad or malicious PR changes how money moves at once. You also lose the change-management evidence that auditors (PCI DSS, SOC 2) and partner banks expect: who approved what, and when.

**Fix:** a PR runs checks and `plan` only. After merge, build once, deploy to staging, run the smoke test, then deploy to production through a GitHub `environment` with required reviewers and a "main branch only" rule.

### 3. Static AWS access keys in GitHub secrets

`aws-access-key-id: ${{ secrets.AWS_KEY }}` means a long-lived IAM user key exists, probably with admin rights since it runs `terraform apply`. These keys don't expire, get copied around, and are rarely rotated. If one leaks (see #1 and #4) it works from anywhere until someone notices.

**Why it matters for payments:** it is the single most common way cloud accounts get breached. Auditors flag long-lived keys right away.

**Fix:** GitHub OIDC. `permissions: id-token: write` plus `role-to-assume`. Each role trusts one exact `sub` claim (for example `repo:org/repo:environment:production`), the session lasts at most an hour, and nothing needs storing or rotating. Use separate roles: read-only for plan, and one per environment for apply.

### 4. Printing the database password

```yaml
- run: echo "DB password is ${{ secrets.DB_PASSWORD }}"
```

GitHub masks the exact secret string, but masking is best effort. Any transformation gets past it: base64, splitting, URL-encoding, `echo $X | rev`. Logs are kept and downloadable by anyone with read access to the repo. They are also forwarded to log tools. On top of that, `${{ }}` is pasted into the shell script before it runs, so a value with shell metacharacters becomes code.

**Why it matters for payments:** a database credential in logs is a reportable incident. Every copy of the log has to be found and purged, and the password rotated everywhere.

**Fix:** never print secrets. The pipeline shouldn't hold the DB password at all. The app reads it from Secrets Manager at start-up (ECS `secrets`, as in this repo), so CI never sees it. If a step really needs a value, pass it through `env:` and use `"$VAR"`, never `${{ }}` inside `run:`.

### 5. `terraform apply -auto-approve` with no plan

There's no `terraform init`, no saved plan, and nobody looks at what will change. It applies whatever the PR contains, including `destroy`. Combined with #6, the run has no state, so Terraform tries to create everything again (name clashes) or, after partial state, deletes things.

**Why it matters for payments:** one unreviewed apply can delete the payments table, a NAT gateway or a security group in the middle of the day and cause an outage or data loss.

**Fix:** `plan` on the PR so it can be reviewed. After merge: `terraform plan -out=tfplan`, then `terraform apply tfplan` applies exactly what was planned. Production waits behind an approval. Deletion protection is set on stateful resources.

### 6. `backend "local" {}`

State lives on the runner's disk and is gone when the job ends. The next run has no idea what already exists. There's no locking, so two runs at once corrupt each other. State holds secrets and resource details in plain text, and there's no history to recover from.

**Why it matters for payments:** lost or corrupt state leads to drift, duplicated or orphaned infrastructure, and risky manual fixes in production. Unencrypted state is a data exposure.

**Fix:** an S3 backend with versioning, SSE-KMS, public access blocked, TLS-only bucket policy and locking (`use_lockfile = true`, or a DynamoDB lock table on older Terraform). Use a separate state key per environment, and IAM so each deploy role can only touch its own key.

### 7. `dynamodb:*` on `Resource = "*"`

The app's task role can `DeleteTable`, `Scan` every table, `ExportTableToPointInTime` to S3, `UpdateContinuousBackups` (turn off PITR), and touch production from staging.

**Why it matters for payments:** any bug or RCE in the app (an SSRF, a vulnerable dependency) turns into "dump every payments table and delete it". Least privilege is a PCI DSS requirement (7.2).

**Fix:**

```hcl
data "aws_iam_policy_document" "task" {
  statement {
    actions   = ["dynamodb:GetItem", "dynamodb:PutItem"]
    resources = [aws_dynamodb_table.payments.arn]
  }
}
resource "aws_iam_role_policy" "task" {
  role   = aws_iam_role.task.id
  policy = data.aws_iam_policy_document.task.json
}
```

### 8. Security group: TCP 0-65535 from `0.0.0.0/0`

Every port on the app tasks is open to the whole internet. That skips the load balancer (and any WAF and TLS on it), and exposes debug ports, metrics endpoints and anything else listening.

**Why it matters for payments:** the cardholder-data environment must not be reachable from the internet except through controlled entry points (PCI DSS 1.3). This rule makes the app a direct target for scanners within minutes.

**Fix:** tasks in private subnets. The app port is reachable only from the ALB's security group. The internet reaches only the ALB, on 443 (and 80 for the redirect).

```hcl
resource "aws_vpc_security_group_ingress_rule" "app_from_alb" {
  security_group_id            = aws_security_group.app.id
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
}
```

### 9. `docker push $ECR/api:latest`

`latest` changes with every push. You can't tell which commit is running, staging and production can pull different images, and "roll back to the previous version" has no meaning. Two PRs racing overwrite each other. Also `$ECR` is never set and there is no `docker login`, so the step fails as written.

**Why it matters for payments:** incident response needs "what exactly is running?" in seconds. Auditors want a traceable path from code to production.

**Fix:** tag by commit SHA, make ECR tags immutable, deploy by digest (`repo@sha256:...`), and promote the same digest from staging to production.

### 10. The DynamoDB table

No point-in-time recovery, so a bad write or a bug can't be undone. No deletion protection, so one API call or one `terraform destroy` removes all payment records. The fixed name `payments` means staging and production clash in the same account. Encryption is left at the default with no option for a customer-managed key.

**Why it matters for payments:** payment records are the ledger. Losing them, or being unable to restore them to a known point, is an existential problem and a regulatory one (record-keeping duties).

**Fix:**

```hcl
resource "aws_dynamodb_table" "payments" {
  name                        = "payments-${var.environment}"
  billing_mode                = "PAY_PER_REQUEST"
  hash_key                    = "pk"
  deletion_protection_enabled = true

  attribute {
    name = "pk"
    type = "S"
  }

  point_in_time_recovery {
    enabled = true
  }

  server_side_encryption {
    enabled = true # optionally kms_key_arn = a CMK
  }
}
```

### 11. No `permissions:` block

The job gets the repository's default `GITHUB_TOKEN` scope, often `write-all` on older repositories. Combined with #1, attacker code can push to branches, create releases or change workflow files.

**Fix:** `permissions: contents: read` at the top level, and grant `id-token: write` only to the jobs that assume an AWS role.

### 12. Actions pinned to tags

`actions/checkout@v4` and `aws-actions/configure-aws-credentials@v4` are tags that can be moved. If an action's repository is compromised, the next run executes the attacker's code with your secrets. That has happened to popular actions (tj-actions/changed-files, 2025).

**Fix:** pin to a full commit SHA with the version in a comment, and let Dependabot update them (`.github/dependabot.yml` in this repo).

### 13. No checks before deploy

No lint, unit tests, image vulnerability scan, `terraform fmt`/`validate`, ECR login or post-deploy smoke test. The first sign of a bug is production.

**Fix:** the PR workflow in this repo (lint, tests with DynamoDB Local, image build and scan, non-root check, fmt, validate, plan for both environments) and a smoke test after each deploy.

### 14. No concurrency control, environment or timeout

Two merges close together run two `terraform apply`s and two deploys at the same time. With no `environment:` there's nowhere to put approvals or environment-scoped settings. No timeout means a stuck job holds runners and locks for 6 hours.

**Fix:** `concurrency: { group: release-main, cancel-in-progress: false }`, `environment: production` with required reviewers, and `timeout-minutes` on every job.

### 15. Syntax

The HCL doesn't parse. Block attributes are separated by commas on one line (`type = "ingress", from_port = 0, ...`), which HCL does not allow; each attribute goes on its own line. References like `[aws_iam_role.task.id](http://aws_iam_role.task.id/)` are probably e-mail auto-linking, but as written they are invalid. `runs-on: ubuntu-latest` also changes under you; pin `ubuntu-24.04`.

---

## Fixed version

```yaml
# .github/workflows/release.yml (PR checks live in a separate pull_request workflow)
on:
  push:
    branches: [main]

permissions:
  contents: read

concurrency:
  group: release-main
  cancel-in-progress: false

jobs:
  build:
    runs-on: ubuntu-24.04
    timeout-minutes: 20
    permissions: { contents: read, id-token: write }
    outputs:
      image: ${{ steps.ref.outputs.image }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with: { persist-credentials: false }
      - uses: aws-actions/configure-aws-credentials@dc15517bef6b1d2dbba9c6871a971c61ecfbc08e # v6.3.2
        with:
          role-to-assume: ${{ vars.ECR_PUSH_ROLE_ARN }} # OIDC, no keys
          aws-region: ${{ vars.AWS_REGION }}
      - uses: aws-actions/amazon-ecr-login@7290e214a610b32bc0eef81748948b6d466a8783 # v2.2.0
      - uses: docker/build-push-action@c3c9e263c25d99ce0380d002d59b67737d91b0dc # v7.4.0
        id: build
        with:
          context: app
          push: true
          tags: ${{ vars.ECR_REPOSITORY_URL }}:${{ github.sha }} # immutable repo
      - id: ref
        env:
          REPO: ${{ vars.ECR_REPOSITORY_URL }}
          DIGEST: ${{ steps.build.outputs.digest }}
        run: echo "image=${REPO}@${DIGEST}" >> "$GITHUB_OUTPUT"
      # + image scan of that digest

  deploy-production: # (staging + smoke test job omitted here for length; see release.yml)
    needs: build
    runs-on: ubuntu-24.04
    timeout-minutes: 45
    environment: production # required reviewers + main only
    permissions: { contents: read, id-token: write }
    defaults: { run: { working-directory: infra/stack } }
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with: { persist-credentials: false }
      - uses: hashicorp/setup-terraform@dfe3c3f87815947d99a8997f908cb6525fc44e9e # v4.0.1
      - uses: aws-actions/configure-aws-credentials@dc15517bef6b1d2dbba9c6871a971c61ecfbc08e # v6.3.2
        with:
          role-to-assume: ${{ vars.DEPLOY_ROLE_ARN }} # trusts only environment:production
          aws-region: ${{ vars.AWS_REGION }}
      - run: terraform init -backend-config=../environments/production.s3.tfbackend -backend-config="bucket=${{ vars.TF_STATE_BUCKET }}"
      - env:
          IMAGE: ${{ needs.build.outputs.image }}
        run: |
          terraform plan -var-file=../environments/production.tfvars -var "image=${IMAGE}" -out=tfplan
          terraform apply tfplan
      # no secrets are echoed; the app reads its DB password from Secrets Manager at start-up
```

```hcl
terraform {
  backend "s3" {
    bucket       = "payments-tfstate-<account>-us-east-1"
    key          = "payments/production/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}

resource "aws_iam_role_policy" "task" {
  role = aws_iam_role.task.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["dynamodb:GetItem", "dynamodb:PutItem"]
      Resource = aws_dynamodb_table.payments.arn
    }]
  })
}

resource "aws_vpc_security_group_ingress_rule" "app_from_alb" {
  security_group_id            = aws_security_group.app.id
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
}

resource "aws_dynamodb_table" "payments" {
  name                        = "payments-${var.environment}"
  billing_mode                = "PAY_PER_REQUEST"
  hash_key                    = "pk"
  deletion_protection_enabled = true

  attribute {
    name = "pk"
    type = "S"
  }

  point_in_time_recovery {
    enabled = true
  }

  server_side_encryption {
    enabled = true
  }
}
```
