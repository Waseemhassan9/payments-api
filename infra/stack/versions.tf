terraform {
  required_version = ">= 1.11.0, < 2.0.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }

  # Partial configuration: bucket, key and locking come from
  # ../environments/<env>.s3.tfbackend plus -backend-config="bucket=...".
  # Each environment has its own state object and its own lock file.
  backend "s3" {}
}

provider "aws" {
  region = var.aws_region

  # Refuse to run against the wrong AWS account by accident.
  allowed_account_ids = [var.account_id]

  default_tags {
    tags = {
      Project     = "payments-api"
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}
