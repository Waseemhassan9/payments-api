resource "aws_dynamodb_table" "this" {
  name         = var.name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"

  attribute {
    name = "pk"
    type = "S"
  }

  # Continuous backups: restore to any second in the last 35 days.
  point_in_time_recovery {
    enabled = true
  }

  # The API refuses DeleteTable while this is on, whoever asks.
  deletion_protection_enabled = var.deletion_protection

  # Encrypted at rest. With a CMK (kms_key_arn) you also control and audit key use.
  server_side_encryption {
    enabled     = true
    kms_key_arn = var.kms_key_arn
  }

  tags = { Name = var.name }
}
