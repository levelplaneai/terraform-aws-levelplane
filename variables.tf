variable "mode" {
  description = <<-EOT
    The install type. byoc: the data plane only, linked to Levelplane's control plane, which
    signs people in. self-hosted: the control plane and the relay run here too, with your
    OIDC provider. air-gapped: as self-hosted, in a VPC with no internet access, with images
    from image_registry and no models.
  EOT
  type        = string
  default     = "byoc"

  validation {
    condition     = contains(["byoc", "self-hosted", "air-gapped"], var.mode)
    error_message = "mode is byoc, self-hosted or air-gapped."
  }
}

variable "name" {
  description = "The prefix of every resource name: the cluster, the database, the bucket, the secrets (<name>/...), the roles and the key aliases (alias/<name>/...)."
  type        = string
  default     = "levelplane"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,30}[a-z0-9]$", var.name))
    error_message = "name has 3 to 32 lowercase letters, digits and hyphens, and starts with a letter."
  }
}

variable "tags" {
  description = "Tags on every resource that takes them."
  type        = map(string)
  default     = {}
}

variable "kubernetes" {
  description = "The namespace and the Helm release name of the levelplane chart. The roles are associated with the service accounts that these names give."
  type = object({
    namespace = optional(string, "levelplane")
    release   = optional(string, "levelplane")
  })
  default = {}
}

variable "levelplane" {
  description = <<-EOT
    The values that Levelplane gives you for a byoc install. control_plane_role_arn is
    optional. When you set it, the module makes the link key in your account, and only that
    role can sign with it. Give Levelplane the link_key_arn output.
  EOT
  type = object({
    control_plane_url      = optional(string)
    relay_url              = optional(string)
    control_plane_role_arn = optional(string)
  })
  default = {}

  validation {
    condition     = var.mode != "byoc" || (var.levelplane.control_plane_url != null && var.levelplane.relay_url != null)
    error_message = "A byoc install needs levelplane.control_plane_url and levelplane.relay_url."
  }
}

variable "network" {
  description = <<-EOT
    The VPC. With create = true, the module makes a VPC of cidr across availability_zones
    zones. byoc and self-hosted get public subnets, NAT gateways (one per zone, or one when
    nat_gateway_per_zone = false) and an S3 gateway endpoint. air-gapped gets private subnets
    and VPC endpoints for the AWS services the install uses. With create = false, give
    vpc_id and at least two private_subnet_ids in different zones.
  EOT
  type = object({
    create               = optional(bool, true)
    cidr                 = optional(string, "10.0.0.0/16")
    availability_zones   = optional(number, 3)
    nat_gateway_per_zone = optional(bool, true)
    vpc_id               = optional(string)
    private_subnet_ids   = optional(list(string), [])
  })
  default = {}

  validation {
    condition     = var.network.create || (var.network.vpc_id != null && length(var.network.private_subnet_ids) >= 2)
    error_message = "With network.create = false, give network.vpc_id and at least two network.private_subnet_ids."
  }
  validation {
    condition     = !var.network.create || (var.network.availability_zones >= 2 && var.network.availability_zones <= 3)
    error_message = "network.availability_zones is 2 or 3. The database needs two zones, and the subnets are sized for three."
  }
}

variable "cluster" {
  description = <<-EOT
    The EKS cluster. With create = true, the module makes a cluster with a node group for the
    apps and the add-ons the install needs. The VPC CNI enforces NetworkPolicies. The Terraform
    caller and admin_principal_arns are cluster admins. The public endpoint accepts
    endpoint_public_access_cidrs, and an empty list keeps the endpoint private. With
    create = false, give the name of your cluster. It must run the EKS Pod Identity Agent
    add-on and enforce NetworkPolicies.
  EOT
  type = object({
    create                       = optional(bool, true)
    name                         = optional(string) # default: var.name
    kubernetes_version           = optional(string, "1.35")
    endpoint_public_access_cidrs = optional(list(string), [])
    admin_principal_arns         = optional(list(string), [])
    deletion_protection          = optional(bool, true)
    nodes = optional(object({
      instance_types = optional(list(string), ["m7i.xlarge"])
      min_size       = optional(number, 2)
      max_size       = optional(number, 6)
      desired_size   = optional(number, 3)
      disk_size_gb   = optional(number, 50)
    }), {})
  })
  default = {}

  validation {
    condition     = var.mode != "air-gapped" || length(var.cluster.endpoint_public_access_cidrs) == 0
    error_message = "An air-gapped cluster has no public endpoint: leave cluster.endpoint_public_access_cidrs empty."
  }
}

variable "sandbox_nodes" {
  description = <<-EOT
    The node group for agent sandboxes. Each node installs gVisor at boot and checks the
    download against gvisor_sha512. A taint keeps every pod off these nodes except the pods of
    the gvisor RuntimeClass. The nodes download gVisor from gvisor_url: an https URL, or an
    s3:// URL that the nodes may read. The default is the gVisor release on Google's
    servers. Use x86_64 instance types.
  EOT
  type = object({
    create         = optional(bool, true)
    instance_types = optional(list(string), ["m7i.xlarge"])
    min_size       = optional(number, 1)
    max_size       = optional(number, 4)
    desired_size   = optional(number, 2)
    disk_size_gb   = optional(number, 50)
    gvisor_release = optional(string, "20261123")
    gvisor_url     = optional(string)
    # SHA-512 of the release's x86_64/gvisor.tar.bz2 (its .sha512 file beside it).
    gvisor_sha512 = optional(string, "bd0c27a0ad9489d5df82bce740512311db01755e2bc5be66564bbdf8febddf8eec46881a1d02fc79f7b2d167b6a320dc7596259df4d20f2e8dcf36db2273e967")
  })
  default = {}

  validation {
    condition     = var.mode != "air-gapped" || !var.sandbox_nodes.create || var.sandbox_nodes.gvisor_url != null
    error_message = "Air-gapped nodes can't reach Google's servers: set sandbox_nodes.gvisor_url to a copy of gvisor.tar.bz2, such as an s3:// URL."
  }
  validation {
    condition     = var.sandbox_nodes.gvisor_url == null || can(regex("^(https|s3)://", var.sandbox_nodes.gvisor_url))
    error_message = "sandbox_nodes.gvisor_url starts with https:// or s3://."
  }
}

variable "database" {
  description = <<-EOT
    Postgres. With create = true, the module makes an RDS instance that only the cluster can
    reach, over TLS. RDS keeps the master password. The database_setup Job creates the apps'
    users and databases. Raise password_version to change their passwords, then run the Job
    again. With create = false, give host, and fill the database secrets yourself.
  EOT
  type = object({
    create                   = optional(bool, true)
    host                     = optional(string)
    engine_version           = optional(string, "18")
    instance_class           = optional(string, "db.t4g.large")
    allocated_storage_gb     = optional(number, 20)
    max_allocated_storage_gb = optional(number, 200)
    multi_az                 = optional(bool, false)
    backup_retention_days    = optional(number, 7)
    deletion_protection      = optional(bool, true)
    skip_final_snapshot      = optional(bool, false)
    password_version         = optional(number, 1)
  })
  default = {}

  validation {
    condition     = var.database.create || var.database.host != null
    error_message = "With database.create = false, give database.host."
  }
}

variable "files" {
  description = <<-EOT
    The bucket for files. S3 encrypts each object with its workspace's key in AWS KMS. With
    create = true, the module makes a private, versioned bucket named bucket, or
    <name>-files-<random>. A deleted file can be restored for soft_delete_days. With
    create = false, give the name of your bucket. In self-hosted and air-gapped installs,
    the relay keeps its file chunks under cell/relay/ in the same bucket.
  EOT
  type = object({
    create           = optional(bool, true)
    bucket           = optional(string)
    soft_delete_days = optional(number, 7)
    force_destroy    = optional(bool, false)
  })
  default = {}

  validation {
    condition     = var.files.create || var.files.bucket != null
    error_message = "With files.create = false, give files.bucket."
  }
}

variable "ingress" {
  description = <<-EOT
    The hostnames people and other systems use, served by an Application Load Balancer.
    web_hostname is the web app. control_plane_hostname is where people sign in, and
    self-hosted and air-gapped installs need it. exchange_relay_hostname is where other
    installs reach this one's Exchange relay, and public_api_hostname is the public API.
    Both are optional. The module makes an ACM certificate for the hostnames. To use your
    own certificate, give certificate_arn. Give route53_zone_id to validate the certificate
    in that zone. The load balancer is internal in air-gapped installs. Null: no Ingress.
  EOT
  type = object({
    web_hostname            = string
    control_plane_hostname  = optional(string)
    exchange_relay_hostname = optional(string)
    public_api_hostname     = optional(string)
    route53_zone_id         = optional(string)
    certificate_arn         = optional(string)
  })
  default = null

  validation {
    condition     = var.mode == "byoc" || try(var.ingress.control_plane_hostname, null) != null
    error_message = "self-hosted and air-gapped installs sign people in here: set ingress.control_plane_hostname."
  }
}

variable "bedrock" {
  description = "Claude on Amazon Bedrock for the agent and costing, through the cross-region inference profiles of geography: us, eu, apac or global. models are the chart's model aliases. Null: Anthropic's API instead, with secrets.anthropic_api_key. Air-gapped installs have no models and ignore this variable."
  type = object({
    geography = optional(string, "us")
    models = optional(object({
      fast     = optional(string, "anthropic:claude-haiku-5-5")
      standard = optional(string, "anthropic:claude-sonnet-5-5")
    }), {})
  })
  default = {}
}

variable "costing_worker" {
  description = "Gives the costing worker (the chart's costingWorker.enabled) its own role: the files, their keys and Bedrock."
  type        = bool
  default     = false
}

variable "email" {
  description = <<-EOT
    Email through Amazon SES over SMTP. SES verifies domain with DKIM. The SMTP credentials
    can send from from_address only. Terraform's state holds the SMTP password, because SES
    derives it from an access key. Null: no email.
  EOT
  type = object({
    domain          = string
    from_address    = string
    route53_zone_id = optional(string)
  })
  default = null
}

variable "clamav_mirror" {
  description = "Every install checks uploads for viruses with ClamAV, whose signatures come from ClamAV's CDN. An air-gapped install can't reach it: give a mirror of your own (https), or the signatures stay those of the chart's image until its next release."
  type        = string
  default     = null

  validation {
    condition     = var.clamav_mirror == null || startswith(coalesce(var.clamav_mirror, "-"), "https://")
    error_message = "clamav_mirror starts with https://."
  }
}

variable "image_registry" {
  description = "The registry that holds a copy of every image, for the chart's global.imageRegistry and the database_setup Job. Air-gapped installs need it. Null: the images' public registries."
  type        = string
  default     = null

  validation {
    condition     = var.mode != "air-gapped" || var.image_registry != null
    error_message = "An air-gapped install pulls every image from image_registry: set it."
  }
}

variable "sign_in" {
  description = "Your OIDC provider, which signs people in to a self-hosted or air-gapped install: its issuer URL and the client ID it gave Levelplane. Give the client's secret in secrets.oidc_client_secret."
  type = object({
    issuer    = string
    client_id = string
  })
  default = null

  validation {
    condition     = var.mode == "byoc" || var.sign_in != null
    error_message = "self-hosted and air-gapped installs sign people in with your OIDC provider: set sign_in."
  }
}

variable "first_workspace" {
  description = "The workspace a self-hosted or air-gapped install makes when it first starts. People whose email is in domains sign in to it, and admins get an invitation. Made once: change it later in the app."
  type = object({
    name    = string
    slug    = string
    domains = list(string)
    admins  = list(string)
  })
  default = null

  validation {
    condition     = var.mode == "byoc" || var.first_workspace != null
    error_message = "self-hosted and air-gapped installs make their first workspace: set first_workspace."
  }
}

variable "secrets" {
  description = <<-EOT
    The secrets you give. enrollment_code is Levelplane's, for a byoc install.
    oidc_client_secret is your OIDC client's, for a self-hosted or air-gapped install.
    anthropic_api_key is needed with bedrock = null. otlp_username and otlp_password
    (telemetry.otlp_auth = "basic") or otlp_token ("bearer") are your OTLP endpoint's. Ephemeral: Terraform writes them to
    Secrets Manager and keeps none. It writes them on the first apply, and again each time
    you raise secrets_version, so give all of them then.
  EOT
  type = object({
    enrollment_code    = optional(string)
    oidc_client_secret = optional(string)
    anthropic_api_key  = optional(string)
    otlp_username      = optional(string)
    otlp_password      = optional(string)
    otlp_token         = optional(string)
  })
  default   = {}
  ephemeral = true
}

variable "telemetry" {
  description = <<-EOT
    Where the install's monitoring goes: the pods' logs, the cluster's metrics, and the
    apps' traces, metrics and logs. Empty: a Grafana stack in the cluster (Loki, Tempo,
    Mimir, on buckets of their own), which admins open at https://<web_hostname>/grafana.
    With otlp_endpoint: there, over OTLP/HTTP, and nothing is stored here. otlp_auth is
    none, basic (secrets.otlp_username and otlp_password) or bearer (secrets.otlp_token).
    retention_days is how long the bundled stack keeps data. enabled = false installs no
    monitoring at all.
  EOT
  type = object({
    enabled        = optional(bool, true)
    otlp_endpoint  = optional(string)
    otlp_auth      = optional(string, "none")
    retention_days = optional(number, 30)
  })
  default = {}

  validation {
    condition     = var.telemetry.enabled || var.telemetry.otlp_endpoint == null
    error_message = "telemetry.otlp_endpoint sends monitoring somewhere: leave telemetry.enabled on."
  }
  validation {
    condition     = contains(["none", "basic", "bearer"], var.telemetry.otlp_auth)
    error_message = "telemetry.otlp_auth is none, basic or bearer."
  }
  validation {
    condition     = var.telemetry.otlp_endpoint == null || can(regex("^https?://", var.telemetry.otlp_endpoint))
    error_message = "telemetry.otlp_endpoint is a URL: https://..."
  }
  validation {
    condition     = var.telemetry.otlp_endpoint != null || var.telemetry.otlp_auth == "none"
    error_message = "telemetry.otlp_auth is for an otlp_endpoint: set one."
  }
}

variable "secrets_version" {
  description = "Raise it to write var.secrets again, such as a new enrollment code."
  type        = number
  default     = 1
}

variable "generate_secrets" {
  description = "Generate the random secrets the chart needs, once, in Secrets Manager. False: you fill them, and give sandbox_token_sha256. An install from module 0.2.0, whose secrets were filled by hand, sets false: generating would replace them."
  type        = bool
  default     = true
}

variable "sandbox_token_sha256" {
  description = "With generate_secrets = false: the SHA-256 of the sandbox-token in <name>/dp-app, for the chart's sandbox.auth.tokenSha256. Null: set that value in your own chart values."
  type        = string
  default     = null

  validation {
    condition     = var.sandbox_token_sha256 == null || can(regex("^[0-9a-f]{64}$", var.sandbox_token_sha256))
    error_message = "sandbox_token_sha256 is 64 lowercase hex characters."
  }
}
