# The chart's secrets, in Secrets Manager. External Secrets copies each into a Kubernetes
# Secret of the chart's namespace (cluster_manifests), refreshed every minute. Values a
# person adds (README) and values Terraform writes are in separate secrets, so neither
# writer replaces the other's. Terraform makes the containers; it writes only the database
# passwords (write-only) and the SES password.
resource "aws_secretsmanager_secret" "this" {
  for_each = merge(local.secrets, var.email == null ? {} : { dp-email = "${var.name}/dp-email" })

  name = each.value
  # A deleted secret's name stays taken this long.
  recovery_window_in_days = 7
  tags                    = local.tags
}

locals {
  # Every secret External Secrets reads, by the Kubernetes Secret it writes: <name>-<key>.
  # Not RDS's master user: only the database_setup Job reads it, itself (identity.tf).
  external_secrets = { for k, s in aws_secretsmanager_secret.this : "${var.name}-${k}" => s.name }
}
