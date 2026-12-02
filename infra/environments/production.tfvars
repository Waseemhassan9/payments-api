environment = "production"
aws_region  = "us-east-1"

vpc_cidr           = "10.20.0.0/16"
az_count           = 2
single_nat_gateway = false # one NAT gateway per AZ: an AZ failure does not cut outbound access

desired_count           = 2 # one task per AZ
cpu                     = 256
memory                  = 512
log_retention_days      = 90
container_insights      = true
alb_deletion_protection = true
http_5xx_threshold      = 5
