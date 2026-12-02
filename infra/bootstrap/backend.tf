# First apply: leave this commented out (state is local, git-ignored).
# Then uncomment, put in the bucket name from `terraform output tf_state_bucket`,
# and run `terraform init -migrate-state` to move bootstrap state into S3.
#
# terraform {
#   backend "s3" {
#     bucket       = "payments-tfstate-<account-id>-us-east-1"
#     key          = "payments/bootstrap/terraform.tfstate"
#     region       = "us-east-1"
#     encrypt      = true
#     use_lockfile = true
#   }
# }
