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

variable "control_plane_url" {
  description = "Levelplane's control plane, which this data plane links to (BYOC). Null: the release runs its own."
  type        = string
  default     = null
}

variable "relay_url" {
  type    = string
  default = null
}

variable "files_bucket" {
  type = string
}

variable "relay_chunks" {
  description = "The release's own relay keeps its chunks in the files bucket."
  type        = bool
  default     = false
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
  description = "The Job that creates the apps' users and the data plane's database, as the master user: the Secrets Manager secret holding its credentials, and the Kubernetes service account allowed to read it. Null: no Job."
  type = object({
    admin_secret_arn = string
    service_account  = string
  })
  default = null
}

variable "external_secrets" {
  description = "Kubernetes Secret name => Secrets Manager secret (name or ARN) External Secrets copies into it."
  type        = map(string)
}

variable "bedrock" {
  type = object({
    geography = string
    models    = object({ fast = string, standard = string })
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
    web_hostname        = string
    public_api_hostname = optional(string)
    certificate_arn     = string
  })
  default = null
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

variable "sandbox_token_sha256" {
  type = string
}

variable "costing_worker_role_arn" {
  description = "The costing worker's own role: set, the chart gives it its own service account."
  type        = string
  default     = null
}
