# Levelplane in your AWS account, as any install type (var.mode): what the levelplane chart
# needs from AWS, and the chart values that point it there (outputs.tf). Each of the network,
# the cluster, the database and the bucket is made here or is yours (create = false).
#
# Nothing here runs in the cluster: the outputs give the controllers' Helm values and the
# manifests to apply (README), so a plan needs no access to Kubernetes, and Argo CD or Helm
# can own what runs there.

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  region     = data.aws_region.current.region
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  tags       = merge({ "levelplane:install" = var.name }, var.tags)

  # byoc links to Levelplane's control plane and relay; the other modes run their own.
  own_control_plane = var.mode != "byoc"
  internet          = var.mode != "air-gapped"
  bedrock           = local.internet ? var.bedrock : null

  # The chart's names: <release>-levelplane, or the release's own name when it says
  # levelplane already (Helm's fullname, cut at 40 characters).
  namespace = var.kubernetes.namespace
  fullname = trimsuffix(substr(
    strcontains(var.kubernetes.release, "levelplane") ? var.kubernetes.release : "${var.kubernetes.release}-levelplane",
    0, 40,
  ), "-")
  service_accounts = {
    api            = "${local.fullname}-data-plane-api"
    worker         = "${local.fullname}-data-plane-worker"
    costing_worker = "${local.fullname}-costing-worker"
    relay          = "${local.fullname}-relay"
    database_setup = "${var.name}-database-setup"
  }

  # Secrets Manager names, <name>/<plane>-<what>. Terraform generates the random ones
  # (generate_secrets, secrets.tf), and writes the ones you give it (var.secrets) to the
  # -given secrets, so writing one never replaces the other.
  secrets = merge(
    {
      # Generated: collab-ticket-key, temporal-encryption-keys, temporal-encryption-key-id,
      # and the enrollment-code of an install with its own control plane.
      dp-app = "${var.name}/dp-app"
      # Given: enrollment-code (byoc), anthropic-api-key.
      dp-given = "${var.name}/dp-given"
      # Generated: web-session-key (the web app).
      dp-web = "${var.name}/dp-web"
      # database-url and password: Terraform's with database.create, else yours.
      dp-db = "${var.name}/dp-db"
      # password, Temporal's user: Terraform's with database.create, else yours.
      temporal-db = "${var.name}/temporal-db"
    },
    # sandbox-token: the one random secret in Terraform's state (secrets.tf).
    var.generate_secrets ? { dp-sandbox = "${var.name}/dp-sandbox" } : {},
    local.own_control_plane ? {
      # Generated: session-key (the control plane).
      cp-app = "${var.name}/cp-app"
      # Given: oidc-client-secret.
      cp-given = "${var.name}/cp-given"
      # database-url and password: Terraform's with database.create, else yours.
      cp-db = "${var.name}/cp-db"
    } : {},
    # smtp-password: Terraform's (email.tf).
    var.email == null ? {} : { dp-email = "${var.name}/dp-email" },
    # Given: your OTLP endpoint's credentials, for Alloy (monitoring.tf).
    var.telemetry.otlp_auth == "none" ? {} : { monitoring-given = "${var.name}/monitoring-given" },
  )

  # The Kubernetes Secrets External Secrets writes, <name>-<key>, each from these secrets,
  # a later one's keys winning.
  kubernetes_secrets = merge(
    {
      dp-app      = ["dp-app", "dp-given"]
      dp-web      = ["dp-web"]
      dp-db       = ["dp-db"]
      temporal-db = ["temporal-db"]
    },
    var.generate_secrets ? { dp-sandbox = ["dp-sandbox"] } : {},
    local.own_control_plane ? { cp-app = ["cp-app", "cp-given"], cp-db = ["cp-db"] } : {},
    var.email == null ? {} : { dp-email = ["dp-email"] },
  )

  # The data plane's key aliases, each a prefix the data plane's rights are scoped to by the
  # tag levelplane:keys=<prefix> it puts on every key it makes.
  tenant_keys_prefix      = "${var.name}/tenants"
  exchange_signing_prefix = "${var.name}/exchange-signing"
}
