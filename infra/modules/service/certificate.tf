# Two ways to get a certificate for the HTTPS listener:
#
# 1. domain_name + route53_zone_id set (the real setup): a public ACM
#    certificate, validated by DNS, renewed by AWS automatically.
# 2. No domain (this assignment, in a personal account with no domain): a
#    self-signed certificate for the ALB DNS name, imported into ACM. Traffic
#    is still encrypted, but clients cannot verify it, so the smoke test uses
#    `curl --insecure`. Never acceptable for real payment traffic, and the
#    private key ends up in Terraform state (which is encrypted, versioned and
#    access-controlled in S3, but still).

locals {
  use_acm_dns     = var.domain_name != ""
  certificate_arn = local.use_acm_dns ? aws_acm_certificate.dns[0].arn : aws_acm_certificate.self_signed[0].arn
}

resource "aws_acm_certificate" "dns" {
  count = local.use_acm_dns ? 1 : 0

  domain_name       = var.domain_name
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "validation" {
  for_each = local.use_acm_dns ? {
    for o in aws_acm_certificate.dns[0].domain_validation_options : o.domain_name => o
  } : {}

  zone_id         = var.route53_zone_id
  name            = each.value.resource_record_name
  type            = each.value.resource_record_type
  records         = [each.value.resource_record_value]
  ttl             = 60
  allow_overwrite = true
}

resource "aws_acm_certificate_validation" "this" {
  count = local.use_acm_dns ? 1 : 0

  certificate_arn         = aws_acm_certificate.dns[0].arn
  validation_record_fqdns = [for r in aws_route53_record.validation : r.fqdn]
}

resource "aws_route53_record" "app" {
  count = local.use_acm_dns ? 1 : 0

  zone_id = var.route53_zone_id
  name    = var.domain_name
  type    = "A"

  alias {
    name                   = aws_lb.this.dns_name
    zone_id                = aws_lb.this.zone_id
    evaluate_target_health = true
  }
}

resource "tls_private_key" "self_signed" {
  count = local.use_acm_dns ? 0 : 1

  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

resource "tls_self_signed_cert" "this" {
  count = local.use_acm_dns ? 0 : 1

  private_key_pem       = tls_private_key.self_signed[0].private_key_pem
  validity_period_hours = 24 * 90
  early_renewal_hours   = 24 * 14
  dns_names             = [aws_lb.this.dns_name]
  allowed_uses          = ["key_encipherment", "digital_signature", "server_auth"]

  subject {
    common_name  = aws_lb.this.dns_name
    organization = "payments-api demo (self-signed)"
  }
}

resource "aws_acm_certificate" "self_signed" {
  count = local.use_acm_dns ? 0 : 1

  private_key      = tls_private_key.self_signed[0].private_key_pem
  certificate_body = tls_self_signed_cert.this[0].cert_pem

  lifecycle {
    create_before_destroy = true
  }
}
