# The entry: the chart's Ingress, served by an Application Load Balancer that the AWS Load
# Balancer Controller makes, with TLS ending there, in your region. Internet-facing, or
# internal in an air-gapped VPC. The controller's role and Pod Identity are in identity.tf.

locals {
  # The control plane's and relay's hostnames only where they run here (not byoc).
  ingress_hostnames = var.ingress == null ? [] : compact(concat(
    [var.ingress.web_hostname, var.ingress.public_api_hostname],
    local.own_control_plane ? [var.ingress.control_plane_hostname, var.ingress.exchange_relay_hostname] : [],
  ))
  make_certificate = var.ingress != null && try(var.ingress.certificate_arn, null) == null
  certificate_arn  = var.ingress == null ? null : coalesce(var.ingress.certificate_arn, try(aws_acm_certificate.ingress[0].arn, null))
}

resource "aws_acm_certificate" "ingress" {
  count = local.make_certificate ? 1 : 0

  domain_name               = var.ingress.web_hostname
  subject_alternative_names = slice(local.ingress_hostnames, 1, length(local.ingress_hostnames))
  validation_method         = "DNS"
  tags                      = local.tags

  lifecycle {
    create_before_destroy = true
  }
}

locals {
  certificate_validation_records = local.make_certificate ? [
    for o in aws_acm_certificate.ingress[0].domain_validation_options : {
      name  = o.resource_record_name
      type  = o.resource_record_type
      value = o.resource_record_value
    }
  ] : []
}

resource "aws_route53_record" "certificate_validation" {
  for_each = local.make_certificate && try(var.ingress.route53_zone_id, null) != null ? {
    for o in aws_acm_certificate.ingress[0].domain_validation_options : o.domain_name => o
  } : {}

  zone_id         = var.ingress.route53_zone_id
  name            = each.value.resource_record_name
  type            = each.value.resource_record_type
  records         = [each.value.resource_record_value]
  ttl             = 300
  allow_overwrite = true
}

# Waits for the certificate only where its records are made here; elsewhere the load
# balancer gets it once you've added them.
resource "aws_acm_certificate_validation" "ingress" {
  count = length(aws_route53_record.certificate_validation) > 0 ? 1 : 0

  certificate_arn         = aws_acm_certificate.ingress[0].arn
  validation_record_fqdns = [for r in aws_route53_record.certificate_validation : r.fqdn]
}

locals {
  # The load balancer gets the certificate once it's issued: where its records are made
  # here, the chart's values wait for that.
  issued_certificate_arn = try(aws_acm_certificate_validation.ingress[0].certificate_arn, local.certificate_arn)
}
