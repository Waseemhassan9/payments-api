variable "aws_region" {
  type    = string
  default = "us-east-1"
}

variable "github_owner" {
  description = "GitHub user or organisation that owns the repository."
  type        = string
}

variable "github_repo" {
  description = "Repository name."
  type        = string
  default     = "payments-api"
}

variable "github_owner_id" {
  description = "Numeric GitHub account ID of the owner (part of the OIDC sub claim). Empty = name-only sub format."
  type        = string
  default     = ""
}

variable "github_repo_id" {
  description = "Numeric GitHub repository ID (part of the OIDC sub claim). Empty = name-only sub format."
  type        = string
  default     = ""
}

variable "environments" {
  type    = list(string)
  default = ["staging", "production"]
}

variable "create_oidc_provider" {
  description = "Set false if the account already has the GitHub OIDC provider."
  type        = bool
  default     = true
}

variable "force_destroy" {
  description = "Allow terraform destroy to empty the state bucket and ECR repo. Only for tearing down this demo."
  type        = bool
  default     = false
}
