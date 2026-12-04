# What the cluster gets from the AWS or GCP module (var.cloud), as text: the levelplane
# chart's values, the manifests to apply before it, and the controllers' Helm values. No
# provider: CI renders the chart with these values for each cloud and mode
# (deploy/terraform/<cloud>/tests), so a chart change that drops or renames a value fails
# there, not at a customer's install.

locals {
  secret = { for k in ["dp-app", "dp-sandbox", "dp-web", "dp-db", "dp-email", "temporal-db", "cp-app", "cp-db"] : k => "${var.name}-${k}" }

  byoc              = var.mode == "byoc"
  own_control_plane = !local.byoc
  air_gapped        = var.mode == "air-gapped"
  on_aws            = var.cloud == "aws"
  on_gcp            = var.cloud == "gcp"

  # <registry>/<repository>@<digest>, as the chart names its images: a mirror keeps each
  # image's repository, so image_registry replaces only the registry. The database setup
  # Job's, which runs on AWS only: on GCP, Terraform makes the database users itself.
  images = {
    postgres = { registry = "docker.io", repository = "library/postgres", digest = "sha256:0115267ab5a509022df9319c77be365cef335adb71556c75f60f5360ee247e71", tag = "18-alpine" }
    aws-cli  = { registry = "public.ecr.aws", repository = "aws-cli/aws-cli", digest = "sha256:f08ba09a46e3792797745332adb4925d0a35b050d1f5c9a0ef5a6bea12b34a84", tag = "2.27.50" }
  }
  image = { for k, i in local.images : k => "${coalesce(var.image_registry, i.registry)}/${i.repository}@${i.digest}" }

  # The controllers the install needs, from their own charts: External Secrets, and the
  # Ingress's (AWS's Load Balancer Controller, or Traefik and cert-manager on GCP, as
  # Levelplane's own cells run). Their image is the chart's own, from image_registry where
  # one is set.
  external_secrets_controller = {
    repository = "https://charts.external-secrets.io"
    chart      = "external-secrets"
    version    = "2.15.0"
    image      = { registry = "ghcr.io", repository = "external-secrets/external-secrets", tag = "v2.15.0" }
  }
  controllers = local.on_aws ? {
    external_secrets = local.external_secrets_controller
    aws_load_balancer_controller = {
      repository = "https://aws.github.io/eks-charts"
      chart      = "aws-load-balancer-controller"
      version    = "3.7.0"
      image      = { registry = "public.ecr.aws", repository = "eks/aws-load-balancer-controller", tag = "v3.7.0" }
    }
    } : {
    external_secrets = local.external_secrets_controller
    traefik = {
      repository = "https://traefik.github.io/charts"
      chart      = "traefik"
      version    = "42.3.0"
      image      = { registry = "docker.io", repository = "traefik", tag = "v3.7.17" }
    }
    cert_manager = {
      repository = "https://charts.jetstack.io"
      chart      = "cert-manager"
      version    = "v1.21.3"
      image      = { registry = "quay.io", repository = "jetstack/cert-manager-controller", tag = "v1.21.3" }
    }
  }
  controller_image = { for k, c in local.controllers : k => "${coalesce(var.image_registry, c.image.registry)}/${c.image.repository}" }
  # cert-manager's other images, beside its controller's: an air-gapped install copies them too.
  cert_manager_images = local.on_gcp ? [
    for c in ["webhook", "cainjector", "acmesolver", "startupapicheck"] : "quay.io/jetstack/cert-manager-${c}:v1.21.3"
  ] : []

  temporal_sql = {
    connectAddr    = "${var.database_host}:5432"
    existingSecret = local.secret.temporal-db
    # RDS and Cloud SQL require TLS; their certificates aren't signed by a public authority.
    tls = { enabled = true, enableHostVerification = false }
  }

  # The cloud's services, as the chart names them. From tuples: a conditional can't return
  # objects of different shapes.
  storage = [
    { backend = "s3", s3 = { bucket = var.files_bucket, region = var.region } },
    { backend = "gcs", gcs = { bucket = var.files_bucket } },
  ][local.on_aws ? 0 : 1]
  # On AWS the relay's chunks are under cell/relay/ in the files bucket; on GCP, in a bucket
  # of its own that only the relay reaches.
  relay_storage = [local.storage, { backend = "gcs", gcs = { bucket = try(var.gcp.relay_bucket, null) } }][local.on_aws ? 0 : 1]
  keys = [
    { backend = "aws-kms", awsKms = { region = var.region, aliasPrefix = try(var.aws.tenant_keys_prefix, null) } },
    { backend = "gcp-kms", gcpKms = { keyRing = try(var.gcp.tenant_keys_key_ring, null) } },
  ][local.on_aws ? 0 : 1]
  exchange_signing = [
    { awsKmsSigningAliasPrefix = try(var.aws.exchange_signing_prefix, null) },
    try(var.gcp.exchange_signing_key_ring, null) == null ? {} : { kmsSigningKeyRing = var.gcp.exchange_signing_key_ring },
  ][local.on_aws ? 0 : 1]
  bedrock               = try(var.aws.bedrock, null)
  vertex_ai             = try(var.gcp.vertex_ai, null)
  control_plane_signing = try(var.gcp.control_plane_signing, null)

  hostname = {
    for k in ["web", "control_plane", "exchange_relay", "public_api"] :
    k => try(var.ingress["${k}_hostname"], null)
  }

  own_control_plane_values = {
    controlPlane = merge(
      {
        database = { existingSecret = local.secret.cp-db }
        auth = merge(
          { existingSecret = local.secret.cp-app },
          [{}, {
            broker = "oidc"
            oidc   = { issuer = try(var.sign_in.issuer, null), clientId = try(var.sign_in.client_id, null) }
          }][var.sign_in == null ? 0 : 1],
          local.control_plane_signing == null ? {} : { kmsSigningKeyRing = local.control_plane_signing.key_ring },
        )
        forwardedAllowIps = var.pod_cidr
      },
      [{}, {
        bootstrap = {
          workspace = {
            name    = try(var.first_workspace.name, null)
            slug    = try(var.first_workspace.slug, null)
            domains = try(var.first_workspace.domains, null)
          }
          admins = try(var.first_workspace.admins, null)
        }
      }][var.first_workspace == null ? 0 : 1],
      local.hostname.control_plane == null ? {} : { publicUrl = "https://${local.hostname.control_plane}" },
      var.email == null ? {} : { email = { existingSecret = local.secret[var.email.secret] } },
      # Its own Kubernetes service account, the one the signing ring is granted to.
      local.control_plane_signing == null ? {} : { serviceAccountName = local.control_plane_signing.service_account },
    )
    relay = merge(
      { storage = local.relay_storage },
      local.hostname.exchange_relay == null ? {} : { publicUrl = "https://${local.hostname.exchange_relay}" },
    )
  }

  # The models: Bedrock or Vertex AI in the cloud's account, else Anthropic's API.
  agent = merge(
    local.bedrock == null ? {} : {
      agent = {
        models    = local.bedrock.models
        anthropic = { platform = "bedrock", bedrock = { region = var.region, geography = local.bedrock.geography } }
      }
    },
    local.vertex_ai == null ? {} : {
      agent = {
        models    = local.vertex_ai.models
        anthropic = { platform = "vertex", vertex = { project = var.gcp.project_id, location = local.vertex_ai.location } }
      }
    },
    [{}, {
      agent = {
        models    = { fast = "anthropic:claude-haiku-5-5", standard = "anthropic:claude-sonnet-5-5" }
        anthropic = { platform = "api", existingSecret = local.secret.dp-app }
      }
    }][var.anthropic_api ? 1 : 0],
  )

  helm_values = merge(
    var.image_registry == null ? {} : { global = { imageRegistry = var.image_registry } },
    # byoc: Levelplane's control plane signs people in, and its relay carries Exchange.
    local.byoc ? {
      controlPlane = { enabled = false }
      relay        = { enabled = false }
    } : {},
    # Otherwise the control plane and relay run here. Picked from a tuple: a conditional
    # can't return this object or an empty one, whose types differ.
    [local.own_control_plane_values, {}][local.own_control_plane ? 0 : 1],
    {
      dataPlane = merge(
        {
          tenancyMode = "single"
          database    = { existingSecret = local.secret.dp-db }
          # byoc: Levelplane's. Otherwise the release's own, by default.
          controlPlane = merge(
            { existingSecret = local.secret.dp-app },
            local.byoc ? { url = var.control_plane_url } : {},
          )
          temporal = { encryption = { existingSecret = local.secret.dp-app } }
          storage  = local.storage
          keys     = local.keys
          exchange = merge(
            local.exchange_signing,
            local.byoc ? { relayUrl = var.relay_url } : {},
          )
        },
        local.agent,
        var.email == null ? {} : { email = { existingSecret = local.secret[var.email.secret] } },
        local.hostname.public_api == null ? {} : { publicApi = { url = "https://${local.hostname.public_api}" } },
      )
      web = merge(
        { session = { existingSecret = local.secret.dp-web } },
        # Grafana at <web>/grafana, where the install runs its own (monitoring.tf).
        local.bundled_monitoring ? { grafanaUrl = local.grafana_url } : {},
        local.hostname.web == null ? {} : { publicUrl = "https://${local.hostname.web}" },
      )
      # Every app's traces, metrics and logs to Alloy (monitoring.tf), labelled with the
      # cluster as its Kubernetes metrics are. Without monitoring, nothing is exported.
      telemetry = local.monitoring_enabled ? {
        otlpEndpoint = local.alloy_receiver, otlpLogs = true, clusterName = var.name
      } : { otlpEndpoint = "", otlpLogs = false, clusterName = var.name }
      dashboards = { enabled = local.bundled_monitoring }
      # Generated, it's in the dp-app Secret too; collab, when you turn it on, reads it there.
      collab = { ticketKey = { existingSecret = local.secret.dp-app } }
      sandbox = {
        # GKE Sandbox has its own gvisor RuntimeClass; on EKS, the manifests' one.
        runtimeClassName = "gvisor"
        auth = merge(
          { existingSecret = local.secret[var.sandbox_secret] },
          var.sandbox_token_sha256 == null ? {} : { tokenSha256 = var.sandbox_token_sha256 },
        )
      }
    },
    # The chart's own Temporal, on the database beside the apps'. Without it, a Temporal of
    # yours: the chart's dataPlane.temporal, in values of your own.
    var.bundled_temporal ? {
      temporal = {
        enabled = true
        server = { config = { persistence = { datastores = {
          default    = { sql = local.temporal_sql }
          visibility = { sql = local.temporal_sql }
        } } } }
      }
    } : {},
    var.email == null ? {} : {
      email = {
        provider    = "smtp"
        fromAddress = var.email.from_address
        smtp        = { host = var.email.smtp_host, port = var.email.smtp_port, security = var.email.smtp_security, username = var.email.smtp_username }
      }
    },
    var.ingress == null ? {} : { ingress = [local.alb_ingress, local.traefik_ingress][local.on_aws ? 0 : 1] },
    # Every upload is checked for viruses, in every install: while no clamd pod is ready,
    # uploads are refused. freshclam keeps the signatures current from ClamAV's CDN, or
    # from a mirror; an air-gapped install without one keeps its image's signatures.
    {
      clamav = {
        enabled = true
        freshclam = var.clamav_mirror != null ? { enabled = true, mirror = var.clamav_mirror } : (
          local.air_gapped ? { enabled = false, mirror = "database.clamav.net" } : { enabled = true, mirror = "database.clamav.net" }
        )
      }
    },
    # Pod Identity needs no annotation; any annotation gives the costing worker a service
    # account of its own, which its role is associated with.
    try(var.aws.costing_worker_role_arn, null) == null ? {} : {
      costingWorker = { serviceAccount = { annotations = { "levelplane.ai/pod-identity-role" = var.aws.costing_worker_role_arn } } }
    },
    # Workload Identity: the worker (whose Kubernetes service account takes the shared one's
    # annotations) acts as its Google service account; only the worker's account may. The
    # costing worker, given an account of its own, gets a Kubernetes service account of its own.
    local.on_gcp ? {
      serviceAccount = { annotations = { "iam.gke.io/gcp-service-account" = var.gcp.worker_service_account } }
    } : {},
    try(var.gcp.costing_worker_service_account, null) == null ? {} : {
      costingWorker = { serviceAccount = { annotations = { "iam.gke.io/gcp-service-account" = var.gcp.costing_worker_service_account } } }
    },
  )

  alb_ingress = {
    enabled   = true
    className = "alb"
    # The chart's Ingresses (the app, the public API, the costing studio) share one
    # load balancer, so every hostname points at the same one.
    annotations = {
      "alb.ingress.kubernetes.io/group.name"         = var.name
      "alb.ingress.kubernetes.io/load-balancer-name" = var.name
      "alb.ingress.kubernetes.io/scheme"             = local.air_gapped ? "internal" : "internet-facing"
      "alb.ingress.kubernetes.io/target-type"        = "ip"
      "alb.ingress.kubernetes.io/listen-ports"       = jsonencode([{ HTTP = 80 }, { HTTPS = 443 }])
      "alb.ingress.kubernetes.io/ssl-redirect"       = "443"
      "alb.ingress.kubernetes.io/ssl-policy"         = "ELBSecurityPolicy-TLS13-1-2-2021-06"
      "alb.ingress.kubernetes.io/certificate-arn"    = try(var.ingress.certificate_arn, null)
      "alb.ingress.kubernetes.io/healthcheck-path"   = "/healthz"
    }
  }

  # Traefik serves every Ingress of the chart behind one regional load balancer, on the
  # module's address; TLS ends in the cluster, with certificates from cert-manager's issuer.
  # Without one, the certificates are TLS Secrets of yours (<release>-tls, and
  # <release>-public-api-tls for the public API).
  cluster_issuer = try(var.gcp.cluster_issuer, null)
  traefik_ingress = {
    enabled     = true
    className   = "traefik"
    annotations = local.cluster_issuer == null ? {} : { "cert-manager.io/cluster-issuer" = local.cluster_issuer }
  }

  secret_store = "${var.name}-${local.on_aws ? "aws-secrets-manager" : "gcp-secret-manager"}"
  secret_store_provider = [
    { aws = { service = "SecretsManager", region = var.region } },
    # Read as External Secrets' own Kubernetes service account, granted each secret through
    # Workload Identity: no key, and no Google service account.
    { gcpsm = { projectID = try(var.gcp.project_id, null) } },
  ][local.on_aws ? 0 : 1]

  manifests = concat(
    [{
      apiVersion = "v1"
      kind       = "Namespace"
      metadata   = { name = var.namespace }
    }],
    var.sandbox_runtime_class ? [{
      apiVersion = "node.k8s.io/v1"
      kind       = "RuntimeClass"
      metadata   = { name = "gvisor" }
      handler    = "runsc"
      scheduling = {
        nodeSelector = { (var.sandbox_label) = "true" }
        tolerations  = [{ key = var.sandbox_label, operator = "Equal", value = "true", effect = "NoSchedule" }]
      }
    }] : [],
    [{
      apiVersion = "external-secrets.io/v1"
      kind       = "ClusterSecretStore"
      metadata   = { name = local.secret_store }
      spec = {
        provider   = local.secret_store_provider
        conditions = [{ namespaces = concat([var.namespace], local.monitoring_enabled ? [local.monitoring_namespace] : []) }]
      }
    }],
    [for k8s, sources in var.external_secrets : {
      apiVersion = "external-secrets.io/v1"
      kind       = "ExternalSecret"
      metadata   = { name = k8s, namespace = var.namespace }
      spec = {
        refreshInterval = "1m"
        secretStoreRef  = { kind = "ClusterSecretStore", name = local.secret_store }
        target          = { name = k8s }
        # Every key of each JSON secret becomes a key of the Kubernetes Secret.
        dataFrom = [for source in sources : { extract = { key = source } }]
      }
    }],
    [for k8s, keys in var.external_secret_values : {
      apiVersion = "external-secrets.io/v1"
      kind       = "ExternalSecret"
      metadata   = { name = k8s, namespace = var.namespace }
      spec = {
        refreshInterval = "1m"
        secretStoreRef  = { kind = "ClusterSecretStore", name = local.secret_store }
        target          = { name = k8s }
        data            = [for key, source in keys : { secretKey = key, remoteRef = { key = source } }]
      }
    }],
    [for m in [local.database_setup_account, local.database_setup_job] : m if local.database_setup != null],
    # The control plane's own account, which the chart doesn't make: only it may sign.
    local.control_plane_signing == null || !local.own_control_plane ? [] : [{
      apiVersion                   = "v1"
      kind                         = "ServiceAccount"
      metadata                     = { name = local.control_plane_signing.service_account, namespace = var.namespace }
      automountServiceAccountToken = false
    }],
    # Let's Encrypt, over HTTP through Traefik, for the Ingress's certificates.
    local.on_gcp && local.cluster_issuer == "letsencrypt" ? [{
      apiVersion = "cert-manager.io/v1"
      kind       = "ClusterIssuer"
      metadata   = { name = "letsencrypt" }
      spec = { acme = {
        server              = "https://acme-v02.api.letsencrypt.org/directory"
        privateKeySecretRef = { name = "letsencrypt-account" }
        solvers             = [{ http01 = { ingress = { ingressClassName = "traefik" } } }]
      } }
    }] : [],
    local.monitoring_manifests,
  )

  database_setup = try(var.aws.database_setup, null)

  # Creates each app's user and database (Temporal creates its own two databases), neither
  # superuser nor BYPASSRLS (new roles' defaults, which RDS's master user may not even name),
  # and sets their passwords from the secrets Terraform wrote: run it after the first apply
  # and after each password_version change. Safe to run again.
  app_user_sql = { for db, password in merge(
    { data_plane = "dp_password" },
    local.own_control_plane ? { control_plane = "cp_password" } : {},
    ) : db => <<-EOT
    SELECT 'CREATE ROLE ${db}' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${db}') \gexec
    ALTER ROLE ${db} WITH LOGIN NOCREATEDB NOCREATEROLE PASSWORD :'${password}';
    GRANT ${db} TO CURRENT_USER;
    SELECT 'CREATE DATABASE ${db} OWNER ${db}' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${db}') \gexec
  EOT
  }
  database_setup_sql = join("", concat(
    [
      "\\getenv dp_password DP_PASSWORD\n",
      "\\getenv temporal_password TEMPORAL_PASSWORD\n",
    ],
    local.own_control_plane ? ["\\getenv cp_password CP_PASSWORD\n"] : [],
    values(local.app_user_sql),
    # The data plane's searches run as levelplane_search, a role its migrations make the
    # owner of a function. Only a role that may create roles can make it, which the data
    # plane's user may not: the data plane may switch to it, never inherit it (its
    # policies would become the data plane's own).
    [
      "SELECT 'CREATE ROLE levelplane_search NOLOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'levelplane_search') \\gexec\n",
      "GRANT levelplane_search TO data_plane WITH INHERIT FALSE, SET TRUE;\n",
    ],
    [
      "SELECT 'CREATE ROLE temporal' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'temporal') \\gexec\n",
      "ALTER ROLE temporal WITH LOGIN CREATEDB PASSWORD :'temporal_password';\n",
    ],
  ))

  # The master user's JSON secret ({"username", "password"}), read from the file the fetch
  # container wrote, JSON escapes undone.
  database_setup_script = <<-EOT
    set -eu
    field() {
      sed -nE 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)".*/\1/p' /creds/master.json | sed -E 's/\\(.)/\1/g'
    }
    PGUSER=$(field username)
    PGPASSWORD=$(field password)
    export PGUSER PGPASSWORD
    printf '%s\n' "$SETUP_SQL" | psql -v ON_ERROR_STOP=1
  EOT

  # The master password never becomes a Kubernetes Secret: the Job fetches it from Secrets
  # Manager as its own account (Pod Identity, the only role that may read it) into memory,
  # gone with the pod. The apps' passwords are in the cluster anyway, for the apps.
  database_setup_account_name = try(local.database_setup.service_account, "")
  database_setup_account = {
    apiVersion                   = "v1"
    kind                         = "ServiceAccount"
    metadata                     = { name = local.database_setup_account_name, namespace = var.namespace }
    automountServiceAccountToken = false
  }

  restricted_container = {
    allowPrivilegeEscalation = false
    readOnlyRootFilesystem   = true
    capabilities             = { drop = ["ALL"] }
  }

  database_setup_job = {
    apiVersion = "batch/v1"
    kind       = "Job"
    metadata   = { name = "${var.name}-database-setup", namespace = var.namespace }
    spec = {
      backoffLimit = 30
      template = {
        spec = {
          restartPolicy      = "OnFailure"
          serviceAccountName = local.database_setup_account_name
          securityContext = {
            runAsNonRoot   = true
            runAsUser      = 70 # postgres in the Alpine image
            runAsGroup     = 70
            seccompProfile = { type = "RuntimeDefault" }
          }
          volumes = [
            { name = "creds", emptyDir = { medium = "Memory", sizeLimit = "1Mi" } },
            { name = "home", emptyDir = { sizeLimit = "16Mi" } },
          ]
          initContainers = [{
            name    = "fetch"
            image   = local.image.aws-cli
            command = ["sh", "-c", "aws secretsmanager get-secret-value --secret-id \"$SECRET\" --query SecretString --output text > /creds/master.json"]
            env = [
              { name = "SECRET", value = try(local.database_setup.admin_secret_arn, "") },
              { name = "AWS_REGION", value = var.region },
              { name = "HOME", value = "/home/setup" },
            ]
            volumeMounts    = [{ name = "creds", mountPath = "/creds" }, { name = "home", mountPath = "/home/setup" }]
            securityContext = local.restricted_container
            resources       = { requests = { cpu = "50m", memory = "64Mi" }, limits = { memory = "256Mi" } }
          }]
          containers = [{
            name    = "setup"
            image   = local.image.postgres
            command = ["sh", "-c", local.database_setup_script]
            env = concat(
              [
                { name = "PGHOST", value = var.database_host },
                { name = "PGDATABASE", value = "postgres" },
                { name = "PGSSLMODE", value = "require" },
                { name = "DP_PASSWORD", valueFrom = { secretKeyRef = { name = local.secret.dp-db, key = "password" } } },
                { name = "TEMPORAL_PASSWORD", valueFrom = { secretKeyRef = { name = local.secret.temporal-db, key = "password" } } },
              ],
              local.own_control_plane ? [{ name = "CP_PASSWORD", valueFrom = { secretKeyRef = { name = local.secret.cp-db, key = "password" } } }] : [],
              [{ name = "SETUP_SQL", value = local.database_setup_sql }],
            )
            volumeMounts    = [{ name = "creds", mountPath = "/creds", readOnly = true }]
            securityContext = local.restricted_container
            resources       = { requests = { cpu = "50m", memory = "64Mi" }, limits = { memory = "128Mi" } }
          }]
        }
      }
    }
  }
}
