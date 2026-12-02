environment = "staging"
aws_region  = "us-east-1"
# account_id is passed by the pipeline (-var account_id=...) so the repo has no account-specific values.

vpc_cidr           = "10.10.0.0/16"
az_count           = 2
single_nat_gateway = true # one NAT gateway: cheaper, acceptable for staging

desired_count           = 1
cpu                     = 256
memory                  = 512
log_retention_days      = 14
container_insights      = false
alb_deletion_protection = false
http_5xx_threshold      = 5
