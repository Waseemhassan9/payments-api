variable "name" {
  description = "Table name, unique per environment (for example payments-staging)."
  type        = string
}

variable "deletion_protection" {
  description = "Keep true. Set false only on purpose, right before a planned teardown."
  type        = bool
  default     = true
}

variable "kms_key_arn" {
  description = "Optional customer managed KMS key. Null uses the AWS managed DynamoDB key."
  type        = string
  default     = null
}
