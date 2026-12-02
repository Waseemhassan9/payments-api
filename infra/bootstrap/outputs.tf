# Copy these into GitHub: Settings -> Secrets and variables -> Actions -> Variables.
# (They are identifiers, not secrets.) The deploy role ARNs go into the
# "staging" and "production" environments as DEPLOY_ROLE_ARN.

output "aws_account_id" {
  value = local.account_id
}

output "tf_state_bucket" {
  value = aws_s3_bucket.state.bucket
}

output "ecr_repository_url" {
  value = aws_ecr_repository.app.repository_url
}

output "plan_role_arn" {
  value = aws_iam_role.plan.arn
}

output "ecr_push_role_arn" {
  value = aws_iam_role.ecr_push.arn
}

output "deploy_role_arns" {
  value = { for env, role in aws_iam_role.deploy : env => role.arn }
}

output "api_key_secret_names" {
  value = { for env, s in aws_secretsmanager_secret.api_key : env => s.name }
}
