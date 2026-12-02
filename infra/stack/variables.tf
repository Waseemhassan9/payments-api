variable "environment" {
  description = "staging or production"
  type        = string

  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be staging or production."
  }
}

variable "aws_region" {
  type    = string
  default = "us-east-1"
}

variable "account_id" {
  description = "AWS account this environment lives in (guard against applying to the wrong account)."
  type        = string
}

variable "ecr_repository_name" {
  type    = string
  default = "payments-api"
}

variable "image" {
  description = "Image to run, by digest: <account>.dkr.ecr.<region>.amazonaws.com/payments-api@sha256:..."
  type        = string

  validation {
    # Production must never run a mutable tag. Plans on pull requests may use a tag.
    condition     = can(regex("^[0-9]{12}\\.dkr\\.ecr\\.[a-z0-9-]+\\.amazonaws\\.com/[a-z0-9._/-]+(@sha256:[a-f0-9]{64}|:[A-Za-z0-9._-]+)$", var.image))
    error_message = "image must be an ECR image reference with a digest (preferred) or a tag."
  }
}

variable "app_version" {
  description = "Git commit SHA of the image."
  type        = string
  default     = "unknown"
}

variable "vpc_cidr" {
  type = string
}

variable "az_count" {
  type    = number
  default = 2
}

variable "single_nat_gateway" {
  type    = bool
  default = false
}

variable "table_deletion_protection" {
  type    = bool
  default = true
}

variable "cpu" {
  type    = number
  default = 256
}

variable "memory" {
  type    = number
  default = 512
}

variable "desired_count" {
  type    = number
  default = 1
}

variable "log_retention_days" {
  type    = number
  default = 30
}

variable "container_insights" {
  type    = bool
  default = false
}

variable "alb_deletion_protection" {
  type    = bool
  default = false
}

variable "domain_name" {
  type    = string
  default = ""
}

variable "route53_zone_id" {
  type    = string
  default = ""
}

variable "http_5xx_threshold" {
  type    = number
  default = 5
}

variable "alarm_emails" {
  type    = list(string)
  default = []
}
