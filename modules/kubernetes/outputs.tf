output "helm_values" {
  value = yamlencode(local.helm_values)
}

output "manifests" {
  value = local.manifests
}

output "cluster_manifests" {
  value = join("", [for m in local.manifests : "---\n${yamlencode(m)}"])
}

output "controllers" {
  description = "The controllers' charts and versions, for the install submodule."
  value       = { for k, c in local.controllers : k => { repository = c.repository, chart = c.chart, version = c.version } }
}

output "aws_load_balancer_controller_values" {
  value = yamlencode(merge(
    {
      clusterName = var.cluster_name
      # Pods can't reach instance metadata (one hop), so the controller is told these.
      region         = var.region
      vpcId          = var.vpc_id
      serviceAccount = { create = true, name = "aws-load-balancer-controller" }
      # The chart would make a new certificate for its webhook on every upgrade: until its
      # new pods are ready, the cluster refuses every new Service.
      keepTLSSecret = true
    },
    [{}, { image = { repository = local.controller_image.aws_load_balancer_controller } }][var.image_registry == null ? 0 : 1],
    # Shield and WAF have no VPC endpoints; off, the controller never calls them.
    local.air_gapped ? { enableShield = false, enableWaf = false, enableWafv2 = false } : {},
  ))
}

output "external_secrets_values" {
  value = yamlencode(merge(
    { serviceAccount = { create = true, name = "external-secrets" } },
    # From a tuple: a conditional can't return this object or an empty one.
    [{}, {
      image          = { repository = local.controller_image.external_secrets }
      webhook        = { image = { repository = local.controller_image.external_secrets } }
      certController = { image = { repository = local.controller_image.external_secrets } }
    }][var.image_registry == null ? 0 : 1],
  ))
}

output "images" {
  description = "The images the manifests, the controllers and monitoring run, by their source: copy them to image_registry, keeping each repository."
  value = concat(
    [for i in local.images : "${i.registry}/${i.repository}:${i.tag}@${i.digest}"],
    [for c in local.controllers : "${c.image.registry}/${c.image.repository}:${c.image.tag}"],
    local.monitoring_images,
  )
}

output "monitoring_releases" {
  description = "The monitoring charts, by release name, with their repository, version and values: installed in the monitoring namespace, after cluster_manifests."
  value       = local.monitoring_releases
}
