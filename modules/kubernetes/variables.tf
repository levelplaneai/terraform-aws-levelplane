variable "mode" {
  description = "byoc, self-hosted or air-gapped, as the root module's."
  type        = string
}

variable "name" {
  type = string
}

variable "namespace" {
  type = string
}

variable "region" {
  type = string
}

variable "cluster_name" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "vpc_cidr" {
  description = "Pods' addresses (the VPC CNI gives them the VPC's): whose X-Forwarded-For the control plane believes."
  type        = string
}

variable "control_plane_url" {
  description = "Levelplane's control plane, which a byoc data plane links to."
  type        = string
  default     = null
}

variable "relay_url" {
  description = "Levelplane's relay, which a byoc data plane delivers through."
  type        = string
  default     = null
}

variable "files_bucket" {
  type = string
}

variable "tenant_keys_prefix" {
  type = string
}

variable "exchange_signing_prefix" {
  type = string
}

variable "database_host" {
  type = string
}

variable "database_setup" {
  description = "The Job that creates the apps' users and databases, as the master user: the Secrets Manager secret holding its credentials, and the Kubernetes service account allowed to read it. Null: no Job."
  type = object({
    admin_secret_arn = string
    service_account  = string
  })
  default = null
}

variable "external_secrets" {
  description = "Kubernetes Secret name => the Secrets Manager secrets (names or ARNs) External Secrets copies into it, a later one's keys winning."
  type        = map(list(string))
}

variable "bedrock" {
  type = object({
    geography = string
    models    = object({ fast = string, standard = string })
  })
  default = null
}

variable "anthropic_api" {
  description = "The agent's models on Anthropic's API, with the key in the dp-app Secret (where bedrock is null and the install reaches the internet)."
  type        = bool
  default     = false
}

variable "sign_in" {
  description = "The OIDC provider of a control plane that runs here."
  type = object({
    issuer    = string
    client_id = string
  })
  default = null
}

variable "first_workspace" {
  description = "The workspace a control plane that runs here makes (controlPlane.bootstrap)."
  type = object({
    name    = string
    slug    = string
    domains = list(string)
    admins  = list(string)
  })
  default = null
}

variable "email" {
  type = object({
    from_address  = string
    smtp_host     = string
    smtp_username = string
  })
  default = null
}

variable "ingress" {
  type = object({
    web_hostname            = string
    control_plane_hostname  = optional(string)
    exchange_relay_hostname = optional(string)
    public_api_hostname     = optional(string)
    certificate_arn         = string
  })
  default = null
}

variable "clamav_mirror" {
  description = "A ClamAV signature mirror (https). Null: ClamAV's CDN, or none in an air-gapped install."
  type        = string
  default     = null
}

variable "image_registry" {
  description = "Where every image is copied to (the chart's global.imageRegistry). Null: their public registries."
  type        = string
  default     = null
}

variable "sandbox_runtime_class" {
  description = "Include the gvisor RuntimeClass, for the module's sandbox nodes."
  type        = bool
  default     = true
}

variable "sandbox_label" {
  type    = string
  default = "levelplane.ai/sandbox"
}

variable "sandbox_secret" {
  description = "The Kubernetes Secret with the sandbox-token: dp-sandbox where the module generates it, else dp-app."
  type        = string
  default     = "dp-app"
}

variable "sandbox_token_sha256" {
  type    = string
  default = null
}

variable "costing_worker_role_arn" {
  description = "The costing worker's own role: set, the chart gives it its own service account."
  type        = string
  default     = null
}

variable "monitoring" {
  description = "Whether there's monitoring at all (enabled), and where Alloy sends: otlp_endpoint (with otlp_auth none, basic or bearer, its credentials in the Secrets Manager secret named secret), or, without one, the bundled Loki, Tempo and Mimir, on buckets (logs, traces, metrics)."
  type = object({
    enabled        = optional(bool, true)
    otlp_endpoint  = optional(string)
    otlp_auth      = optional(string, "none")
    retention_days = optional(number, 30)
    buckets        = optional(map(string), {})
    secret         = optional(string)
  })
  default = {}
}
