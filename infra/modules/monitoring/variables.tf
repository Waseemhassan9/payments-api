variable "name" {
  type = string
}

variable "alb_arn_suffix" {
  type = string
}

variable "target_group_arn_suffix" {
  type = string
}

variable "table_name" {
  type = string
}

variable "http_5xx_threshold" {
  description = "5xx responses per minute that count as a breaching minute."
  type        = number
  default     = 5
}

variable "alarm_emails" {
  description = "Optional e-mail subscribers (each must confirm the subscription)."
  type        = list(string)
  default     = []
}
