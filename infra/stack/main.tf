# One root module, used by every environment. The differences between
# staging and production live only in ../environments/<env>.tfvars.

locals {
  name = "payments-${var.environment}"
}

data "aws_ecr_repository" "app" {
  name = var.ecr_repository_name
}

# The secret is created (and its value generated) by ../bootstrap, which only
# an administrator applies. This stack reads its metadata (ARN) only, never
# the value, so the read-only plan role never needs GetSecretValue.
data "aws_secretsmanager_secret" "api_key" {
  name = "payments/${var.environment}/api-key"
}

module "network" {
  source = "../modules/network"

  name               = local.name
  aws_region         = var.aws_region
  cidr_block         = var.vpc_cidr
  az_count           = var.az_count
  single_nat_gateway = var.single_nat_gateway
}

module "table" {
  source = "../modules/dynamodb"

  name                = local.name
  deletion_protection = var.table_deletion_protection
}

module "service" {
  source = "../modules/service"

  name               = local.name
  aws_region         = var.aws_region
  account_id         = var.account_id
  vpc_id             = module.network.vpc_id
  public_subnet_ids  = module.network.public_subnet_ids
  private_subnet_ids = module.network.private_subnet_ids

  image              = var.image
  app_version        = var.app_version
  ecr_repository_arn = data.aws_ecr_repository.app.arn
  table_name         = module.table.name
  table_arn          = module.table.arn
  api_key_secret_arn = data.aws_secretsmanager_secret.api_key.arn

  cpu                     = var.cpu
  memory                  = var.memory
  desired_count           = var.desired_count
  log_retention_days      = var.log_retention_days
  container_insights      = var.container_insights
  alb_deletion_protection = var.alb_deletion_protection
  domain_name             = var.domain_name
  route53_zone_id         = var.route53_zone_id
}

module "monitoring" {
  source = "../modules/monitoring"

  name                    = local.name
  alb_arn_suffix          = module.service.alb_arn_suffix
  target_group_arn_suffix = module.service.target_group_arn_suffix
  table_name              = module.table.name
  http_5xx_threshold      = var.http_5xx_threshold
  alarm_emails            = var.alarm_emails
}
