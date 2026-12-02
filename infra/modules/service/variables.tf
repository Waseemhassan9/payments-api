variable "name" {
  description = "Name prefix, for example payments-staging."
  type        = string
}

variable "aws_region" {
  type = string
}

variable "account_id" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "public_subnet_ids" {
  type = list(string)
}

variable "private_subnet_ids" {
  type = list(string)
}

variable "image" {
  description = "Container image, pinned by digest: <repo>@sha256:..."
  type        = string
}

variable "app_version" {
  description = "Git commit SHA, reported by GET /health so the smoke test can check what is running."
  type        = string
  default     = "unknown"
}

variable "ecr_repository_arn" {
  type = string
}

variable "table_name" {
  type = string
}

variable "table_arn" {
  type = string
}

variable "api_key_secret_arn" {
  type = string
}

variable "container_port" {
  type    = number
  default = 8080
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
  description = "Optional DNS name for a real ACM certificate. Empty means a self-signed certificate."
  type        = string
  default     = ""
}

variable "route53_zone_id" {
  description = "Hosted zone for domain_name. Required when domain_name is set."
  type        = string
  default     = ""
}
