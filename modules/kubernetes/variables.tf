variable "cloud" {
  description = "aws or gcp: the root module that calls this one. It decides the chart's storage, keys, models and Ingress, and the secret store."
  type        = string
  default     = "aws"

  validation {
    condition     = contains(["aws", "gcp"], var.cloud)
    error_message = "cloud is aws or gcp."
  }
}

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

variable "pod_cidr" {
  description = "Pods' addresses (on EKS the VPC's, which the VPC CNI gives them): whose X-Forwarded-For the control plane believes."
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

variable "database_host" {
  type = string
}

variable "bundled_temporal" {
  description = "Run the chart's Temporal, on the database at database_host as the temporal user. False: a Temporal of yours."
  type        = bool
  default     = true
}

variable "external_secrets" {
  description = "Kubernetes Secret name => the secrets (names or ARNs) External Secrets copies into it, each a JSON object, a later one's keys winning."
  type        = map(list(string))
}

variable "external_secret_values" {
  description = "Kubernetes Secret name => its keys, each copied from a secret holding a single value (Cloud SQL's DATABASE_URLs)."
  type        = map(map(string))
  default     = {}
}

variable "aws" {
  description = "On AWS: the cluster and VPC (the Load Balancer Controller's), the key alias prefixes, the database setup Job (the Secrets Manager secret holding the master user's credentials, and the Kubernetes service account allowed to read it; null: no Job), Bedrock, and the costing worker's role."
  type = object({
    cluster_name            = string
    vpc_id                  = string
    tenant_keys_prefix      = string
    exchange_signing_prefix = string
    database_setup = optional(object({
      admin_secret_arn = string
      service_account  = string
    }))
    bedrock = optional(object({
      geography = string
      models    = object({ fast = string, standard = string })
    }))
    costing_worker_role_arn = optional(string)
  })
  default = null
}

variable "gcp" {
  description = <<-EOT
    On GCP: the project, the key rings, the Google service accounts the worker and the
    costing worker act as, the relay's bucket, Vertex AI, the control plane's signing ring and
    its Kubernetes service account, the Ingress's address, the cert-manager issuer of its
    certificates (null: none, TLS Secrets of your own), and External Secrets' Kubernetes
    service account.
  EOT
  type = object({
    project_id                       = string
    tenant_keys_key_ring             = string
    exchange_signing_key_ring        = optional(string)
    worker_service_account           = string
    costing_worker_service_account   = optional(string)
    relay_bucket                     = optional(string)
    external_secrets_service_account = string
    vertex_ai = optional(object({
      location = string
      models   = object({ fast = string, standard = string })
    }))
    control_plane_signing = optional(object({
      key_ring        = string
      service_account = string
    }))
    ingress_ip     = optional(string)
    internal_ip    = optional(bool, false)
    cluster_issuer = optional(string)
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
  description = "SMTP: the password is smtp-password in the Kubernetes Secret <name>-<secret>."
  type = object({
    from_address  = string
    smtp_host     = string
    smtp_port     = optional(number, 587)
    smtp_security = optional(string, "starttls")
    smtp_username = string
    secret        = optional(string, "dp-email")
  })
  default = null
}

variable "ingress" {
  type = object({
    web_hostname            = string
    control_plane_hostname  = optional(string)
    exchange_relay_hostname = optional(string)
    public_api_hostname     = optional(string)
    certificate_arn         = optional(string)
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
