variable "name" {
  description = "Prefix of every resource: the cluster, database, bucket, secrets (<name>/...), roles and key aliases (alias/<name>/...)."
  type        = string
  default     = "levelplane"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,30}[a-z0-9]$", var.name))
    error_message = "Lowercase letters, digits and hyphens, 3 to 32 characters, starting with a letter."
  }
}

variable "tags" {
  description = "Tags on every resource that takes them."
  type        = map(string)
  default     = {}
}

variable "kubernetes" {
  description = "Where the levelplane chart is installed: its namespace and Helm release name. They name the Kubernetes service accounts the roles below are associated with."
  type = object({
    namespace = optional(string, "levelplane")
    release   = optional(string, "levelplane")
  })
  default = {}
}

variable "network" {
  description = <<-EOT
    The VPC. create = true: a VPC of cidr across availability_zones zones, with public subnets
    (load balancers, NAT) and private ones (nodes, pods, the database), a NAT gateway per zone
    (or one, nat_gateway_per_zone = false) and an S3 gateway endpoint. create = false: your
    VPC, vpc_id and at least two private_subnet_ids in different zones, with outbound
    internet access; tag the subnets kubernetes.io/role/elb = 1 (public) or
    kubernetes.io/role/internal-elb = 1 (private) for the load balancer.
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
    error_message = "network.availability_zones is 2 or 3: the database needs two zones, and the subnets are carved for at most three."
  }
}

variable "cluster" {
  description = <<-EOT
    The EKS cluster. create = true: a cluster of kubernetes_version with a node group for the
    apps (nodes), its add-ons (VPC CNI with network policies, CoreDNS, kube-proxy, the Pod
    Identity Agent), API authentication through access entries for you (the creator) and
    admin_principal_arns, and its public endpoint open to endpoint_public_access_cidrs only
    (none: private). create = false: your cluster, by name, which must run the EKS Pod
    Identity Agent add-on and enforce NetworkPolicies.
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
}

variable "sandbox_nodes" {
  description = <<-EOT
    The agent sandboxes' node group: gVisor (runsc) installed on each node
    from gvisor_release, checked against its SHA-512, and tainted so that only pods of the
    gvisor RuntimeClass (in the cluster_manifests output) run there. On the cluster above,
    created or yours. x86_64 instance types only.
  EOT
  type = object({
    create         = optional(bool, true)
    instance_types = optional(list(string), ["m7i.xlarge"])
    min_size       = optional(number, 1)
    max_size       = optional(number, 4)
    desired_size   = optional(number, 2)
    disk_size_gb   = optional(number, 50)
    gvisor_release = optional(string, "20261123")
    # SHA-512 of the release's x86_64/gvisor.tar.bz2 (its .sha512 file beside it).
    gvisor_sha512 = optional(string, "bd0c27a0ad9489d5df82bce740512311db01755e2bc5be66564bbdf8febddf8eec46881a1d02fc79f7b2d167b6a320dc7596259df4d20f2e8dcf36db2273e967")
  })
  default = {}
}

variable "database" {
  description = <<-EOT
    Postgres. create = true: an RDS instance in the private subnets, reached from the cluster
    only, over TLS. Its master password is kept by RDS in Secrets Manager; the database_setup
    Job (cluster_manifests) creates the data plane's database and user, and Temporal's user,
    with passwords Terraform writes to <name>/dp-db and <name>/temporal-db without keeping
    them in its state. Raise password_version to rotate them, then run the Job again.
    create = false: your Postgres at host; put its URL and Temporal's password in those
    two secrets yourself (README).
  EOT
  type = object({
    create                   = optional(bool, true)
    host                     = optional(string) # yours, with create = false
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
    error_message = "With database.create = false, give database.host: Temporal connects to it."
  }
}

variable "files" {
  description = <<-EOT
    The files bucket: every object encrypted by S3 with its
    workspace's key in AWS KMS. create = true: a private bucket named bucket, or
    <name>-files-<random> when unset, versioned so that a deleted object stays restorable for
    soft_delete_days. create = false: your bucket, by name. relay = true: the Exchange relay
    keeps its file chunks in it too, under cell/relay/, deleted after 40 days whatever the
    relay did (only where this install runs its own relay; BYOC uses Levelplane's).
  EOT
  type = object({
    create           = optional(bool, true)
    bucket           = optional(string)
    soft_delete_days = optional(number, 7)
    relay            = optional(bool, false)
    force_destroy    = optional(bool, false)
  })
  default = {}

  validation {
    condition     = var.files.create || var.files.bucket != null
    error_message = "With files.create = false, give files.bucket."
  }
}

variable "levelplane" {
  description = <<-EOT
    What Levelplane gives you for a BYOC install. control_plane_url and relay_url go into the
    chart values. control_plane_role_arn: the AWS role Levelplane's control plane signs your
    data plane's tokens as; set, a signing key is made here (the link key) that only that role
    may use, every use in your CloudTrail: give Levelplane the link_key_arn output. Null:
    Levelplane's control plane keeps your data plane's link key.
  EOT
  type = object({
    control_plane_url      = optional(string)
    relay_url              = optional(string)
    control_plane_role_arn = optional(string)
  })
  default = {}
}

variable "bedrock" {
  description = "Claude on Amazon Bedrock for the agent and costing, through cross-region inference profiles of geography (us, eu, apac... or global, which may process anywhere), with the pods' own identity. models: the chart's model aliases. Null: no Bedrock rights or model values."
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
  description = "Rights for the costing worker (the chart's costingWorker.enabled) as its own Kubernetes service account: the files, their keys and Bedrock."
  type        = bool
  default     = false
}

variable "ingress" {
  description = <<-EOT
    The public entry: an ACM certificate for web_hostname (the web app) and
    public_api_hostname (the public API, optional), and the AWS Load Balancer Controller's
    role, for the chart's Ingress on an internet-facing ALB. route53_zone_id: the hosted zone
    to validate the certificate in; without it, create the dns_records output's validation
    records at your DNS provider. Null: no Ingress.
  EOT
  type = object({
    web_hostname        = string
    public_api_hostname = optional(string)
    route53_zone_id     = optional(string)
  })
  default = null
}

variable "email" {
  description = <<-EOT
    Platform email through Amazon SES over SMTP: domain verified with DKIM (records in
    dns_records, or in route53_zone_id), and SMTP credentials allowed to send from
    from_address only, written to <name>/dp-email. The SMTP password, derived from an access
    key, is in Terraform's state. Null: no email values.
  EOT
  type = object({
    domain          = string
    from_address    = string
    route53_zone_id = optional(string)
  })
  default = null
}

variable "sandbox_token_sha256" {
  description = "SHA-256 of the sandbox token you put in <name>/dp-app as sandbox-token: printf %s \"$TOKEN\" | sha256sum. Sandboxes only ever see the digest."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{64}$", var.sandbox_token_sha256))
    error_message = "64 lowercase hex characters."
  }
}
