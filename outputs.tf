module "kubernetes" {
  source = "./modules/kubernetes"

  name                    = var.name
  namespace               = local.namespace
  region                  = local.region
  cluster_name            = local.cluster.name
  vpc_id                  = local.vpc_id
  control_plane_url       = var.levelplane.control_plane_url
  relay_url               = var.levelplane.relay_url
  files_bucket            = local.files_bucket
  relay_chunks            = var.files.relay
  tenant_keys_prefix      = local.tenant_keys_prefix
  exchange_signing_prefix = local.exchange_signing_prefix
  database_host           = local.database_host
  database_setup = var.database.create ? {
    admin_secret_arn = aws_db_instance.this[0].master_user_secret[0].secret_arn
    service_account  = local.service_accounts.database_setup
  } : null
  external_secrets = local.external_secrets
  bedrock          = var.bedrock
  email = var.email == null ? null : {
    from_address  = var.email.from_address
    smtp_host     = local.smtp_host
    smtp_username = aws_iam_access_key.smtp[0].id
  }
  ingress = var.ingress == null ? null : {
    web_hostname        = var.ingress.web_hostname
    public_api_hostname = var.ingress.public_api_hostname
    certificate_arn     = aws_acm_certificate.ingress[0].arn
  }
  sandbox_runtime_class   = var.sandbox_nodes.create
  sandbox_label           = local.sandbox_label
  sandbox_token_sha256    = var.sandbox_token_sha256
  costing_worker_role_arn = var.costing_worker ? aws_iam_role.pods["costing-worker"].arn : null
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

output "secrets" {
  description = "The Secrets Manager secrets to fill (dp-app, dp-web; dp-db and temporal-db too with your own database), by name. README lists their keys."
  value       = { for k, s in aws_secretsmanager_secret.this : k => s.name }
}

output "link_key_arn" {
  description = "The link key, for Levelplane: its control plane signs your data plane's tokens with it."
  value       = one(aws_kms_key.link[*].arn)
}

output "dns_records" {
  description = "Records to create at your DNS provider, unless made in Route 53 here: the certificate's validation and SES's DKIM. Then point the web hostname at the load balancer the Ingress gets (kubectl get ingress -n <namespace>)."
  value = concat(
    try(var.ingress.route53_zone_id, null) == null ? local.certificate_validation_records : [],
    try(var.email.route53_zone_id, null) == null ? local.dkim_records : [],
  )
}
