output "helm_values" {
  value = yamlencode(local.helm_values)
}

output "cluster_manifests" {
  value = join("", [for m in local.manifests : "---\n${yamlencode(m)}"])
}

output "aws_load_balancer_controller_values" {
  value = yamlencode({
    clusterName = var.cluster_name
    # Pods can't reach instance metadata (one hop), so the controller is told these.
    region         = var.region
    vpcId          = var.vpc_id
    serviceAccount = { create = true, name = "aws-load-balancer-controller" }
  })
}

output "external_secrets_values" {
  value = yamlencode({
    serviceAccount = { create = true, name = "external-secrets" }
  })
}
