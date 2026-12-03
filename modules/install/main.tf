# Installs Levelplane in the cluster that the root module made or was given, from its
# outputs: the AWS Load Balancer Controller, External Secrets, the manifests (the namespace,
# the gvisor RuntimeClass, the secret store and its ExternalSecrets, the database setup
# Job), and the levelplane chart, in that order. Then it points the hostnames at the
# load balancer, in Route 53.
#
# Everything is a Helm release, so a plan needs no CRD in the cluster yet, and an upgrade is
# a new module version. Customers who deploy with Argo CD or Flux skip this module and use
# the root module's outputs.

locals {
  install = var.levelplane.install

  levelplane_repository = coalesce(var.chart_registry, "oci://ghcr.io/levelplaneai/charts")

  # The database setup Job runs after every install and upgrade of the manifests (a Helm hook,
  # replaced each time: a Job's pod template can't change), and the release waits for it. A
  # new password_version changes the manifests' values, so it runs again and sets the new
  # passwords. From a tuple: a conditional can't return the Job or another manifest.
  manifests = [
    for m in local.install.manifests : [m, merge(m, {
      metadata = merge(m.metadata, {
        annotations = {
          "helm.sh/hook"                   = "post-install,post-upgrade"
          "helm.sh/hook-delete-policy"     = "before-hook-creation"
          "levelplane.ai/password-version" = tostring(local.install.password_version)
        }
      })
    })][m.kind == "Job" ? 1 : 0]
  ]
}

resource "helm_release" "external_secrets" {
  replace          = true # see the levelplane release
  name             = "external-secrets"
  namespace        = "external-secrets"
  create_namespace = true
  repository       = coalesce(var.chart_registry, local.install.controllers.external_secrets.repository)
  chart            = local.install.controllers.external_secrets.chart
  version          = local.install.controllers.external_secrets.version
  values           = [local.install.external_secrets]
  # Its webhook checks the secret store and the ExternalSecrets the manifests create.
  wait = true

  depends_on = [helm_release.aws_load_balancer_controller]
}

resource "helm_release" "manifests" {
  replace   = true # see the levelplane release
  name      = "${local.install.release}-aws"
  namespace = "kube-system" # the namespace it makes isn't there yet
  chart     = "${path.module}/charts/manifests"
  values    = [yamlencode({ manifests = local.manifests })]
  wait      = true
  timeout   = 900

  depends_on = [helm_release.external_secrets]
}

# Monitoring (docs/specs/v3-install-monitoring.md): Alloy, and without an OTLP endpoint of
# yours, Loki, Tempo, Mimir and Grafana, in the monitoring namespace the manifests make.
resource "helm_release" "monitoring" {
  for_each = local.install.monitoring

  replace    = true # see the levelplane release
  name       = each.key
  namespace  = "monitoring"
  repository = coalesce(var.chart_registry, each.value.repository)
  chart      = each.value.chart
  version    = each.value.version
  values     = [each.value.values]
  wait       = true
  timeout    = 900

  depends_on = [helm_release.manifests]
}

resource "helm_release" "aws_load_balancer_controller" {
  # By the load balancer's name, known at plan: the controller's values aren't, on a first
  # apply.
  count = local.install.load_balancer_name == null ? 0 : 1

  replace    = true # see the levelplane release
  name       = "aws-load-balancer-controller"
  namespace  = "kube-system"
  repository = coalesce(var.chart_registry, local.install.controllers.aws_load_balancer_controller.repository)
  chart      = local.install.controllers.aws_load_balancer_controller.chart
  version    = local.install.controllers.aws_load_balancer_controller.version
  values     = [local.install.load_balancer]
  # First, and ready before anything else: its webhook checks every new Service in the
  # cluster, and refuses them all while its pods start.
  wait = true
}

# Destroyed after the chart and before the controller: it waits for the controller to delete
# the load balancer of the chart's Ingresses, and its security groups, which would otherwise
# keep the VPC from being deleted.
resource "terraform_data" "load_balancer_deleted" {
  count = local.install.load_balancer_name == null ? 0 : 1

  input = { name = local.install.load_balancer_name, region = local.install.region }

  provisioner "local-exec" {
    when    = destroy
    command = "aws elbv2 wait load-balancers-deleted --names '${self.input.name}' --region '${self.input.region}'"
  }

  depends_on = [helm_release.aws_load_balancer_controller]
}

resource "helm_release" "levelplane" {
  # A failed install stays, to look into (helm status, kubectl), and the next apply
  # installs it again: replace re-uses the name of a failed release, never of one that
  # runs.
  replace    = true
  name       = local.install.release
  namespace  = local.install.namespace
  repository = local.levelplane_repository
  chart      = "levelplane"
  version    = coalesce(var.chart_version, local.module_version)
  values     = concat([local.install.helm_values], var.values)
  # Its pods, migrations first: a first install takes a few minutes.
  wait    = true
  timeout = 1200

  depends_on = [helm_release.manifests, helm_release.aws_load_balancer_controller, terraform_data.load_balancer_deleted]
}

# The controller makes the load balancer within a minute of the Ingress; this waits for it.
# The AWS CLI is the one the helm provider's token comes from.
resource "terraform_data" "load_balancer" {
  count = local.install.load_balancer_name == null ? 0 : 1

  input = { name = local.install.load_balancer_name, region = local.install.region }

  provisioner "local-exec" {
    command = "aws elbv2 wait load-balancer-available --names '${self.input.name}' --region '${self.input.region}'"
  }

  depends_on = [helm_release.levelplane]
}

data "aws_lb" "this" {
  count = local.install.load_balancer_name == null ? 0 : 1

  name = local.install.load_balancer_name

  depends_on = [terraform_data.load_balancer]
}

resource "aws_route53_record" "hostnames" {
  for_each = local.install.route53_zone_id == null ? toset([]) : toset(local.install.hostnames)

  zone_id = local.install.route53_zone_id
  name    = each.key
  type    = "A"
  alias {
    name                   = data.aws_lb.this[0].dns_name
    zone_id                = data.aws_lb.this[0].zone_id
    evaluate_target_health = true
  }
}
