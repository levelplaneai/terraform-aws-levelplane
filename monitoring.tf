# Monitoring, in every install unless telemetry.enabled is false
# (docs/specs/v3-install-monitoring.md): Grafana Alloy collects
# the pods' logs, the cluster's metrics and the apps' traces, metrics and logs, and sends them
# to your OTLP endpoint (telemetry.otlp_endpoint) or to a Grafana stack the install runs
# itself: Loki, Tempo and Mimir, each on a bucket of its own, and Grafana at
# https://<web_hostname>/grafana. The install submodule installs them; this makes what they
# need in AWS.

locals {
  monitoring_namespace = "monitoring"
  bundled_monitoring   = var.telemetry.enabled && var.telemetry.otlp_endpoint == null

  # Each backend's bucket and the service account its pods run as.
  monitoring_backends = local.bundled_monitoring ? {
    logs    = { service_account = "loki" }
    traces  = { service_account = "tempo" }
    metrics = { service_account = "mimir" }
  } : {}
}

resource "aws_s3_bucket" "monitoring" {
  for_each = local.monitoring_backends

  bucket_prefix = "${var.name}-${each.key}-"
  # Monitoring data, not your records: it goes with the install.
  force_destroy = true
  tags          = local.tags
}

resource "aws_s3_bucket_public_access_block" "monitoring" {
  for_each = aws_s3_bucket.monitoring

  bucket                  = each.value.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "monitoring" {
  for_each = aws_s3_bucket.monitoring

  bucket = each.value.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# Each backend deletes what's older than telemetry.retention_days itself (its compactor):
# a lifecycle rule would also delete the files it keeps for good (Mimir's cluster seed).
resource "aws_s3_bucket_lifecycle_configuration" "monitoring" {
  for_each = aws_s3_bucket.monitoring

  bucket = each.value.id
  rule {
    id     = "unfinished-uploads"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

resource "aws_s3_bucket_policy" "monitoring" {
  for_each = aws_s3_bucket.monitoring

  bucket = each.value.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "TLSOnly"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [each.value.arn, "${each.value.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })

  depends_on = [aws_s3_bucket_public_access_block.monitoring]
}

# Each backend reads and writes its own bucket, and nothing else.
data "aws_iam_policy_document" "monitoring" {
  for_each = local.monitoring_backends

  statement {
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.monitoring[each.key].arn]
  }
  statement {
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.monitoring[each.key].arn}/*"]
  }
}

# The OTLP endpoint's credentials (var.secrets), for Alloy: written again when
# secrets_version goes up, as the other secrets you give.
locals {
  monitoring_given = {
    for k, v in {
      username    = var.secrets.otlp_username
      password    = var.secrets.otlp_password
      bearerToken = var.secrets.otlp_token
    } : k => v if v != null
  }
}

resource "aws_secretsmanager_secret_version" "monitoring_given" {
  count = var.telemetry.otlp_auth == "none" ? 0 : 1

  secret_id                = aws_secretsmanager_secret.this["monitoring-given"].id
  secret_string_wo         = jsonencode(local.monitoring_given)
  secret_string_wo_version = var.secrets_version
}
