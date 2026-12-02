# ---------------------------------------------------------------------------
# GitHub Actions -> AWS with OIDC. No access keys exist anywhere.
#
# Roles (each trusts one precise GitHub "sub" claim):
#   payments-gha-plan               pull_request + main  read-only, used for terraform plan
#   payments-gha-ecr-push           main branch only     push images to the one ECR repo
#   payments-gha-deploy-staging     environment:staging     apply + deploy staging
#   payments-gha-deploy-production  environment:production  apply + deploy production
#
# The production role can only be assumed by a job that runs in the GitHub
# "production" environment, which requires a manual approval and only allows
# the main branch. So nobody can deploy to production from a branch or a PR.
# ---------------------------------------------------------------------------

locals {
  github_repo_full = "${var.github_owner}/${var.github_repo}"

  # GitHub now puts immutable IDs in the OIDC "sub" claim:
  #   repo:<owner>@<owner_id>/<repo>@<repo_id>:<context>
  # The IDs never change, so a deleted-and-recreated repo (or a renamed
  # account taken over by someone else) gets a different sub and is refused.
  # Find them with: gh api repos/<owner>/<repo> --jq '.owner.id, .id'
  github_subject = (var.github_owner_id != "" && var.github_repo_id != ""
    ? "repo:${var.github_owner}@${var.github_owner_id}/${var.github_repo}@${var.github_repo_id}"
    : "repo:${local.github_repo_full}"
  )

  oidc_provider_arn = var.create_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : (
    "arn:${local.partition}:iam::${local.account_id}:oidc-provider/token.actions.githubusercontent.com"
  )

  state_objects_arn = "${aws_s3_bucket.state.arn}/payments"
}

resource "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 1 : 0

  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "trust" {
  for_each = {
    plan              = ["${local.github_subject}:pull_request", "${local.github_subject}:ref:refs/heads/main"]
    ecr-push          = ["${local.github_subject}:ref:refs/heads/main"]
    deploy-staging    = ["${local.github_subject}:environment:staging"]
    deploy-production = ["${local.github_subject}:environment:production"]
  }

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Exact match, no wildcards: a fork, another repo or another branch
    # gets a different "sub" and cannot assume the role.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = each.value
    }
  }
}

# Lets a role read/write state objects through S3 (bucket uses SSE-KMS with the AWS managed key).
data "aws_iam_policy_document" "state_kms" {
  statement {
    sid       = "StateKmsViaS3"
    actions   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["s3.${var.aws_region}.amazonaws.com"]
    }
  }
}

# ---------------------------------------------------------------------------
# Plan role: read-only.
# It runs code from pull requests (same-repo branches; forks get no OIDC
# token), and terraform plan can execute provider/data-source code, so it
# must not be able to change anything or read customer data or secrets.
# Plans run with -lock=false, so it does not even need to write a lock file.
# ---------------------------------------------------------------------------
resource "aws_iam_role" "plan" {
  name                 = "payments-gha-plan"
  assume_role_policy   = data.aws_iam_policy_document.trust["plan"].json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "plan_readonly" {
  role       = aws_iam_role.plan.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/ReadOnlyAccess"
}

data "aws_iam_policy_document" "plan" {
  source_policy_documents = [data.aws_iam_policy_document.state_kms.json]

  # ReadOnlyAccess can read data, not just configuration. Take that away.
  statement {
    sid    = "DenyDataPlaneReads"
    effect = "Deny"

    actions = [
      "dynamodb:GetItem",
      "dynamodb:BatchGetItem",
      "dynamodb:Query",
      "dynamodb:Scan",
      "dynamodb:PartiQLSelect",
      "dynamodb:GetRecords",
      "dynamodb:ExportTableToPointInTime",
      "secretsmanager:GetSecretValue",
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
      "logs:GetLogEvents",
      "logs:FilterLogEvents",
      "logs:StartQuery",
    ]

    resources = ["*"]
  }

  statement {
    sid           = "DenyObjectReadsOutsideState"
    effect        = "Deny"
    actions       = ["s3:GetObject", "s3:GetObjectVersion"]
    not_resources = ["${aws_s3_bucket.state.arn}/*"]
  }
}

resource "aws_iam_role_policy" "plan" {
  name   = "plan-guardrails"
  role   = aws_iam_role.plan.id
  policy = data.aws_iam_policy_document.plan.json
}

# ---------------------------------------------------------------------------
# ECR push role: build once on main, push, scan.
# ---------------------------------------------------------------------------
resource "aws_iam_role" "ecr_push" {
  name                 = "payments-gha-ecr-push"
  assume_role_policy   = data.aws_iam_policy_document.trust["ecr-push"].json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "ecr_push" {
  statement {
    sid       = "EcrAuth"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid = "PushPullOwnRepo"

    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:DescribeImages",
      "ecr:DescribeImageScanFindings",
    ]

    resources = [aws_ecr_repository.app.arn]
  }
}

resource "aws_iam_role_policy" "ecr_push" {
  name   = "ecr-push"
  role   = aws_iam_role.ecr_push.id
  policy = data.aws_iam_policy_document.ecr_push.json
}

# ---------------------------------------------------------------------------
# Deploy roles: terraform apply for ONE environment.
# State: only payments/<env>/*. IAM: only roles named payments-<env>-*.
# DynamoDB: only table payments-<env>, and never DeleteTable.
# ---------------------------------------------------------------------------
resource "aws_iam_role" "deploy" {
  for_each = toset(var.environments)

  name                 = "payments-gha-deploy-${each.key}"
  assume_role_policy   = data.aws_iam_policy_document.trust["deploy-${each.key}"].json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "deploy" {
  for_each = toset(var.environments)

  source_policy_documents = [data.aws_iam_policy_document.state_kms.json]

  statement {
    sid       = "StateBucketList"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.state.arn]
  }

  statement {
    sid       = "OwnEnvironmentStateOnly"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${local.state_objects_arn}/${each.key}/*"]
  }

  # The services this stack manages. In a single demo account these are
  # account-wide; with one AWS account per environment (the real setup)
  # the account itself is the boundary.
  statement {
    sid = "ManageStackServices"

    actions = [
      "ec2:*",
      "elasticloadbalancing:*",
      "ecs:*",
      "logs:*",
      "cloudwatch:*",
      "sns:*",
      "acm:*",
      "route53:*",
      "application-autoscaling:*",
      "dynamodb:ListTables",
      "dynamodb:DescribeLimits",
    ]

    resources = ["*"]
  }

  statement {
    sid     = "OwnTableOnly"
    actions = ["dynamodb:*"]

    resources = [
      "arn:${local.partition}:dynamodb:${var.aws_region}:${local.account_id}:table/payments-${each.key}",
      "arn:${local.partition}:dynamodb:${var.aws_region}:${local.account_id}:table/payments-${each.key}/*",
    ]
  }

  statement {
    sid       = "NeverDeleteTables"
    effect    = "Deny"
    actions   = ["dynamodb:DeleteTable", "dynamodb:DeleteBackup"]
    resources = ["*"]
  }

  statement {
    sid = "OwnRolesOnly"

    actions = [
      "iam:GetRole",
      "iam:CreateRole",
      "iam:DeleteRole",
      "iam:UpdateRole",
      "iam:UpdateAssumeRolePolicy",
      "iam:TagRole",
      "iam:UntagRole",
      "iam:GetRolePolicy",
      "iam:PutRolePolicy",
      "iam:DeleteRolePolicy",
      "iam:ListRolePolicies",
      "iam:ListAttachedRolePolicies",
      "iam:ListInstanceProfilesForRole",
    ]

    resources = ["arn:${local.partition}:iam::${local.account_id}:role/payments-${each.key}-*"]
  }

  statement {
    sid       = "PassOwnRolesToEcsOnly"
    actions   = ["iam:PassRole"]
    resources = ["arn:${local.partition}:iam::${local.account_id}:role/payments-${each.key}-*"]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  statement {
    sid       = "ServiceLinkedRoles"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "iam:AWSServiceName"
      values   = ["ecs.amazonaws.com", "elasticloadbalancing.amazonaws.com"]
    }
  }

  statement {
    sid       = "ReadImageRepo"
    actions   = ["ecr:DescribeRepositories", "ecr:DescribeImages", "ecr:ListTagsForResource"]
    resources = [aws_ecr_repository.app.arn]
  }

  statement {
    sid       = "OwnSecretMetadata"
    actions   = ["secretsmanager:DescribeSecret", "secretsmanager:GetResourcePolicy"]
    resources = ["arn:${local.partition}:secretsmanager:${var.aws_region}:${local.account_id}:secret:payments/${each.key}/*"]
  }

  statement {
    sid       = "ListSecretsForLookup"
    actions   = ["secretsmanager:ListSecrets"]
    resources = ["*"]
  }

  # Only staging's smoke test creates a real payment, and needs the API key.
  # The production deploy role cannot read the production key.
  dynamic "statement" {
    for_each = each.key == "staging" ? [1] : []
    content {
      sid       = "StagingSmokeTestReadsApiKey"
      actions   = ["secretsmanager:GetSecretValue"]
      resources = [aws_secretsmanager_secret.api_key["staging"].arn]
    }
  }
}

resource "aws_iam_role_policy" "deploy" {
  for_each = toset(var.environments)

  name   = "deploy-${each.key}"
  role   = aws_iam_role.deploy[each.key].id
  policy = data.aws_iam_policy_document.deploy[each.key].json
}
