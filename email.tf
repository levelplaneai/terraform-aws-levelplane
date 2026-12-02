# Platform email (invitations and the like) through Amazon SES's SMTP interface, from your
# domain, signed with DKIM. A new account's SES sends only to verified addresses until AWS
# grants it production access (README).

locals {
  smtp_host = "email-smtp.${local.region}.amazonaws.com"
  dkim_records = var.email == null ? [] : [
    for t in aws_ses_domain_dkim.this[0].dkim_tokens : {
      name  = "${t}._domainkey.${var.email.domain}"
      type  = "CNAME"
      value = "${t}.dkim.amazonses.com"
    }
  ]
}

resource "aws_ses_domain_identity" "this" {
  count = var.email == null ? 0 : 1

  domain = var.email.domain
}

resource "aws_ses_domain_dkim" "this" {
  count = var.email == null ? 0 : 1

  domain = aws_ses_domain_identity.this[0].domain
}

resource "aws_route53_record" "dkim" {
  count = try(var.email.route53_zone_id, null) == null ? 0 : 3

  zone_id = var.email.route53_zone_id
  name    = local.dkim_records[count.index].name
  type    = "CNAME"
  records = [local.dkim_records[count.index].value]
  ttl     = 1800
}

# SMTP authenticates with an IAM user's access key: SES's SMTP interface takes no role. It
# may send from from_address only.
resource "aws_iam_user" "smtp" {
  count = var.email == null ? 0 : 1

  name = "${var.name}-ses-smtp"
  tags = local.tags
}

resource "aws_iam_user_policy" "smtp" {
  count = var.email == null ? 0 : 1

  name   = "send-from-${var.email.domain}"
  user   = aws_iam_user.smtp[0].name
  policy = data.aws_iam_policy_document.smtp[0].json
}

data "aws_iam_policy_document" "smtp" {
  count = var.email == null ? 0 : 1

  statement {
    actions   = ["ses:SendRawEmail"]
    resources = [aws_ses_domain_identity.this[0].arn]
    condition {
      test     = "StringEquals"
      variable = "ses:FromAddress"
      values   = [var.email.from_address]
    }
  }
}

# Its secret, and so the SMTP password derived from it, is in Terraform's state: SES's
# password can only be derived from a secret access key, which AWS hands out once, here.
# Replace the key (terraform apply -replace) to rotate it.
resource "aws_iam_access_key" "smtp" {
  count = var.email == null ? 0 : 1

  user = aws_iam_user.smtp[0].name
}

resource "aws_secretsmanager_secret_version" "smtp" {
  count = var.email == null ? 0 : 1

  secret_id     = aws_secretsmanager_secret.this["dp-email"].id
  secret_string = jsonencode({ smtp-password = aws_iam_access_key.smtp[0].ses_smtp_password_v4 })
}
