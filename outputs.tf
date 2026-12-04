module "kubernetes" {
  source = "./modules/kubernetes"

  cloud             = "aws"
  mode              = var.mode
  name              = var.name
  namespace         = local.namespace
  region            = local.region
  pod_cidr          = local.vpc_cidr
  control_plane_url = var.levelplane.control_plane_url
  relay_url         = var.levelplane.relay_url
  files_bucket      = local.files_bucket
  database_host     = local.database_host
  aws = {
    cluster_name            = local.cluster.name
    vpc_id                  = local.vpc_id
    tenant_keys_prefix      = local.tenant_keys_prefix
    exchange_signing_prefix = local.exchange_signing_prefix
    database_setup = var.database.create ? {
      admin_secret_arn = aws_db_instance.this[0].master_user_secret[0].secret_arn
      service_account  = local.service_accounts.database_setup
    } : null
    bedrock                 = local.bedrock
    costing_worker_role_arn = var.costing_worker ? aws_iam_role.pods["costing-worker"].arn : null
  }
  external_secrets = local.external_secrets
  anthropic_api    = local.internet && var.bedrock == null
  sign_in          = local.own_control_plane ? var.sign_in : null
  first_workspace  = local.own_control_plane ? var.first_workspace : null
  email = var.email == null ? null : {
    from_address  = var.email.from_address
    smtp_host     = local.smtp_host
    smtp_username = aws_iam_access_key.smtp[0].id
  }
  ingress = var.ingress == null ? null : {
    web_hostname            = var.ingress.web_hostname
    control_plane_hostname  = local.own_control_plane ? var.ingress.control_plane_hostname : null
    exchange_relay_hostname = local.own_control_plane ? var.ingress.exchange_relay_hostname : null
    public_api_hostname     = var.ingress.public_api_hostname
    certificate_arn         = local.issued_certificate_arn
  }
  image_registry = var.image_registry
  clamav_mirror  = var.clamav_mirror
  monitoring = {
    enabled        = var.telemetry.enabled
    otlp_endpoint  = var.telemetry.otlp_endpoint
    otlp_auth      = var.telemetry.otlp_auth
    retention_days = var.telemetry.retention_days
    buckets        = { for k, b in aws_s3_bucket.monitoring : k => b.bucket }
    secret         = try(aws_secretsmanager_secret.this["monitoring-given"].name, null)
  }
  sandbox_runtime_class = var.sandbox_nodes.create
  sandbox_label         = local.sandbox_label
  sandbox_secret        = var.generate_secrets ? "dp-sandbox" : "dp-app"
  # A digest of a random token says nothing of it: it's in the chart's values and pod specs.
  sandbox_token_sha256 = var.generate_secrets ? nonsensitive(sha256(random_password.sandbox_token[0].result)) : var.sandbox_token_sha256
}

output "helm_values" {
  description = "Values for the levelplane chart: the AWS services above, and the Kubernetes Secrets External Secrets writes. Add your own (clamav, telemetry...) beside them: helm install ... -f <(terraform output -raw helm_values) -f yours.yaml."
  value       = module.kubernetes.helm_values
}

output "cluster_manifests" {
  description = "Apply after External Secrets is installed and before the chart: the namespace, the gvisor RuntimeClass, the secret store and its ExternalSecrets, and the database setup Job. kubectl apply -f <(terraform output -raw cluster_manifests)."
  value       = module.kubernetes.cluster_manifests
}

output "aws_load_balancer_controller_values" {
  description = "Values for the eks/aws-load-balancer-controller chart, in kube-system: its service account is the one its role is associated with."
  value       = var.ingress == null ? null : module.kubernetes.aws_load_balancer_controller_values
}

output "external_secrets_values" {
  description = "Values for the external-secrets chart, in the external-secrets namespace: its service account is the one its role is associated with."
  value       = module.kubernetes.external_secrets_values
}

output "kubernetes" {
  description = "The cluster's API, for the helm provider that the install submodule uses: provider \"helm\" { kubernetes = module.levelplane.kubernetes }. Its token comes from the AWS CLI (aws eks get-token)."
  value = {
    host                   = local.cluster.endpoint
    cluster_ca_certificate = base64decode(local.cluster.ca_certificate)
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", local.cluster.name, "--region", local.region]
    }
  }
}

output "install" {
  description = "What the install submodule (modules/install) puts in the cluster."
  value = {
    region      = local.region
    namespace   = local.namespace
    release     = var.kubernetes.release
    helm_values = module.kubernetes.helm_values
    manifests   = module.kubernetes.manifests
    controllers = module.kubernetes.controllers
    monitoring  = module.kubernetes.monitoring_releases
    # Mimir's volumes need the EBS CSI driver running first.
    ebs_csi_driver     = one(aws_eks_addon.ebs_csi[*].id)
    external_secrets   = module.kubernetes.external_secrets_values
    load_balancer      = var.ingress == null ? null : module.kubernetes.aws_load_balancer_controller_values
    password_version   = var.database.password_version
    load_balancer_name = var.ingress == null ? null : var.name
    hostnames          = local.ingress_hostnames
    route53_zone_id    = try(var.ingress.route53_zone_id, null)
  }
}

output "cluster_name" {
  description = "aws eks update-kubeconfig --name <cluster_name> --region <region>."
  value       = local.cluster.name
}

output "region" {
  value = local.region
}

output "vpc_id" {
  value = local.vpc_id
}

output "files_bucket" {
  value = local.files_bucket
}

output "database_host" {
  value = local.database_host
}

output "images" {
  description = "The images that cluster_manifests, the two controllers and monitoring run. An air-gapped install copies them to image_registry, with the chart's images."
  value       = module.kubernetes.images
}

output "secrets" {
  description = "The Secrets Manager secrets of the install, by name. The README lists the keys you fill."
  value       = { for k, s in aws_secretsmanager_secret.this : k => s.name }
}

output "link_key_arn" {
  description = "The link key, for Levelplane: its control plane signs your data plane's tokens with it."
  value       = one(aws_kms_key.link[*].arn)
}

output "dns_records" {
  description = "Records to create at your DNS provider, unless made in Route 53 here: the certificate's validation and SES's DKIM. The install submodule's dns_records output gives the hostnames' records."
  value = concat(
    try(var.ingress.route53_zone_id, null) == null ? local.certificate_validation_records : [],
    try(var.email.route53_zone_id, null) == null ? local.dkim_records : [],
  )
}
