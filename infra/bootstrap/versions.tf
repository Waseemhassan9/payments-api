# Bootstrap: applied ONCE, by a human administrator, with their own short-lived
# credentials (aws sso login / IAM Identity Center). It creates what the
# pipeline needs before it can run: state bucket, ECR repository, GitHub OIDC
# provider and roles, and the per-environment API key secrets.
#
# Its own state is local on first apply, then migrated into the bucket it
# created (see README, "Bootstrap").
terraform {
  required_version = ">= 1.11.0, < 2.0.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = "payments-api"
      ManagedBy = "terraform"
      Stack     = "bootstrap"
    }
  }
}
