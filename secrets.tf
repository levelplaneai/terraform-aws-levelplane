# The chart's secrets, in Secrets Manager. External Secrets copies them into Kubernetes
# Secrets of the chart's namespace (cluster_manifests), refreshed every minute.
resource "aws_secretsmanager_secret" "this" {
  for_each = local.secrets

  name = each.value
  # A deleted secret's name stays taken this long.
  recovery_window_in_days = 7
  tags                    = local.tags
}

locals {
  # Every secret External Secrets reads, by the Kubernetes Secret it writes. Not RDS's
  # master user: only the database_setup Job reads it, itself (identity.tf).
  external_secrets = {
    for k, sources in local.kubernetes_secrets :
    "${var.name}-${k}" => [for s in sources : aws_secretsmanager_secret.this[s].name]
  }
}

# The random secrets, generated on every run and sent through write-only arguments, so they
# never reach Terraform's state or plans. Each is written once, when its secret is made:
# after that, rotating one is yours (lpctl, or the AWS CLI), and Terraform never writes it
# again. Secrets Manager keeps the version a write replaces (AWSPREVIOUS).
ephemeral "random_password" "key" {
  for_each = toset(["web-session", "collab-ticket", "temporal", "session"])

  length = 32
  # Every printable ASCII character: 32 of them are about 209 random bits.
  override_special = "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~"
}

ephemeral "random_password" "enrollment_code" {
  # 43 base64url characters, as `lpe_` + Python's token_urlsafe(32).
  length           = 43
  override_special = "-_"
}

locals {
  # 32 bytes, base64url: the keys' form (`openssl rand -base64 32 | tr '+/' '-_'`).
  generated_key = {
    for k, p in ephemeral.random_password.key :
    k => replace(replace(base64encode(p.result), "+", "-"), "/", "_")
  }
  # Named by month, as lpctl names the keys it adds.
  temporal_key_id = formatdate("YYYY-MM", plantimestamp())
}

resource "aws_secretsmanager_secret_version" "data_plane_app" {
  count = var.generate_secrets ? 1 : 0

  secret_id = aws_secretsmanager_secret.this["dp-app"].id
  secret_string_wo = jsonencode(merge(
    {
      collab-ticket-key          = local.generated_key["collab-ticket"]
      temporal-encryption-keys   = "${local.temporal_key_id}=${base64encode(ephemeral.random_password.key["temporal"].result)}"
      temporal-encryption-key-id = local.temporal_key_id
    },
    # The control plane here registers its data plane with this code (controlPlane.bootstrap).
    # byoc: Levelplane's, given in var.secrets.
    local.own_control_plane ? { enrollment-code = "lpe_${ephemeral.random_password.enrollment_code.result}" } : {},
  ))
  secret_string_wo_version = 1
}

resource "aws_secretsmanager_secret_version" "data_plane_web" {
  count = var.generate_secrets ? 1 : 0

  secret_id                = aws_secretsmanager_secret.this["dp-web"].id
  secret_string_wo         = jsonencode({ web-session-key = local.generated_key["web-session"] })
  secret_string_wo_version = 1
}

resource "aws_secretsmanager_secret_version" "control_plane_app" {
  count = var.generate_secrets && local.own_control_plane ? 1 : 0

  secret_id = aws_secretsmanager_secret.this["cp-app"].id
  # A Fernet key: changing it signs everyone out.
  secret_string_wo         = jsonencode({ session-key = local.generated_key["session"] })
  secret_string_wo_version = 1
}

# The sandbox token is the one random secret in the state: the chart needs its SHA-256 in
# its values on every apply, which an ephemeral token can't give. It only lets the worker
# call a sandbox's runtime, which the chart's NetworkPolicy lets no other pod reach.
resource "random_password" "sandbox_token" {
  count = var.generate_secrets ? 1 : 0

  length           = 43
  override_special = "-_"
}

resource "aws_secretsmanager_secret_version" "sandbox" {
  count = var.generate_secrets ? 1 : 0

  secret_id     = aws_secretsmanager_secret.this["dp-sandbox"].id
  secret_string = jsonencode({ sandbox-token = random_password.sandbox_token[0].result })
}

# What you give (var.secrets), each plane's in its own secret, written again only when
# secrets_version goes up. Written even empty: External Secrets fails on a secret with no
# value.
locals {
  given = merge(
    {
      dp-given = {
        for k, v in {
          enrollment-code   = var.secrets.enrollment_code
          anthropic-api-key = var.secrets.anthropic_api_key
        } : k => v if v != null
      }
    },
    local.own_control_plane ? {
      cp-given = {
        for k, v in { oidc-client-secret = var.secrets.oidc_client_secret } : k => v if v != null
      }
    } : {},
  )
}

resource "aws_secretsmanager_secret_version" "given" {
  for_each = toset(concat(["dp-given"], local.own_control_plane ? ["cp-given"] : []))

  secret_id                = aws_secretsmanager_secret.this[each.key].id
  secret_string_wo         = jsonencode(local.given[each.key])
  secret_string_wo_version = var.secrets_version
}
