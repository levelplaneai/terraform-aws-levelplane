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
  value = !local.on_aws ? null : yamlencode(merge(
    {
      clusterName = try(var.aws.cluster_name, null)
      # Pods can't reach instance metadata (one hop), so the controller is told these.
      region         = var.region
      vpcId          = try(var.aws.vpc_id, null)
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

output "traefik_values" {
  value = !local.on_gcp ? null : yamlencode(merge(
    {
      # Two, so a rollout or a node's drain never leaves the hostnames unserved.
      deployment          = { replicas = 2 }
      podDisruptionBudget = { enabled = true, maxUnavailable = 1 }
      resources           = { requests = { cpu = "100m", memory = "128Mi" }, limits = { memory = "256Mi" } }
      ingressClass        = { enabled = true, isDefaultClass = false, name = "traefik" }
      ports = { web = {
        http            = { redirections = { entryPoint = { to = "websecure", scheme = "https", permanent = true } } }
        allowACMEByPass = true
      } }
      service = merge(
        # The module's address; Local keeps people's addresses for the control plane's logs.
        { spec = merge({ externalTrafficPolicy = "Local" }, var.gcp.ingress_ip == null ? {} : { loadBalancerIP = var.gcp.ingress_ip }) },
        var.gcp.internal_ip ? { annotations = { "networking.gke.io/load-balancer-type" = "Internal" } } : {},
      )
    },
    var.image_registry == null ? {} : { image = { registry = var.image_registry } },
  ))
}

output "cert_manager_values" {
  value = !local.on_gcp ? null : yamlencode(merge(
    {
      crds = { enabled = true, keep = true }
      # GKE Autopilot doesn't let workloads write to kube-system.
      global = { leaderElection = { namespace = "cert-manager" } }
    },
    # From a tuple: a conditional can't return this object or an empty one.
    [{}, {
      image           = { repository = "${coalesce(var.image_registry, "-")}/jetstack/cert-manager-controller" }
      webhook         = { image = { repository = "${coalesce(var.image_registry, "-")}/jetstack/cert-manager-webhook" } }
      cainjector      = { image = { repository = "${coalesce(var.image_registry, "-")}/jetstack/cert-manager-cainjector" } }
      acmesolver      = { image = { repository = "${coalesce(var.image_registry, "-")}/jetstack/cert-manager-acmesolver" } }
      startupapicheck = { image = { repository = "${coalesce(var.image_registry, "-")}/jetstack/cert-manager-startupapicheck" } }
    }][var.image_registry == null ? 0 : 1],
  ))
}

output "external_secrets_values" {
  value = yamlencode(merge(
    # On GCP, named as Secret Manager grants it each secret.
    { serviceAccount = { create = true, name = local.on_aws ? "external-secrets" : var.gcp.external_secrets_service_account } },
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
    [for i in local.images : "${i.registry}/${i.repository}:${i.tag}@${i.digest}" if local.on_aws],
    [for c in local.controllers : "${c.image.registry}/${c.image.repository}:${c.image.tag}"],
    local.cert_manager_images,
    local.monitoring_images,
  )
}

output "monitoring_releases" {
  description = "The monitoring charts, by release name, with their repository, version and values: installed in the monitoring namespace, after cluster_manifests."
  value       = local.monitoring_releases
}
