output "load_balancer" {
  description = "The load balancer's DNS name: every hostname points at it."
  value       = one(data.aws_lb.this[*].dns_name)
}

output "dns_records" {
  description = "Records to create at your DNS provider, unless made in Route 53 here: each hostname, pointed at the load balancer."
  value = local.install.route53_zone_id != null || length(data.aws_lb.this) == 0 ? [] : [
    for h in local.install.hostnames : { name = h, type = "CNAME", value = data.aws_lb.this[0].dns_name }
  ]
}

output "chart_version" {
  description = "The levelplane chart's version that runs."
  value       = helm_release.levelplane.version
}
