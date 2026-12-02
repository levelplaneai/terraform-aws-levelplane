# Levelplane's data plane in your AWS account (BYOC): what the levelplane chart needs from
# AWS, and the chart values that point it there (outputs.tf). Each of the network, the
# cluster, the database and the bucket is made here or is yours (create = false).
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

  # Secrets Manager names, <name>/<plane>-<what>, and the Kubernetes Secrets External
  # Secrets writes from them, <name>-<plane>-<what>.
  secrets = {
    # Yours to fill: enrollment-code, temporal-encryption-keys, temporal-encryption-key-id,
    # sandbox-token (the data plane's API and worker).
    dp-app = "${var.name}/dp-app"
    # Yours to fill: web-session-key (the web app).
    dp-web = "${var.name}/dp-web"
    # database-url and password: Terraform's with database.create, else yours.
    dp-db = "${var.name}/dp-db"
    # password, Temporal's user: Terraform's with database.create, else yours.
    temporal-db = "${var.name}/temporal-db"
  }

  # The data plane's key aliases, each a prefix the data plane's rights are scoped to by the
  # tag levelplane:keys=<prefix> it puts on every key it makes.
  tenant_keys_prefix      = "${var.name}/tenants"
  exchange_signing_prefix = "${var.name}/exchange-signing"
}
