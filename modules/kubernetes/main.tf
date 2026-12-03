# What the cluster gets from the module, as text: the levelplane chart's values, the
# manifests to apply before it, and the controllers' Helm values. No provider: CI renders the
# chart with these values for each mode (deploy/terraform/aws/tests), so a chart change that
# drops or renames a value fails there, not at a customer's install.

locals {
  secret = { for k in ["dp-app", "dp-sandbox", "dp-web", "dp-db", "dp-email", "temporal-db", "cp-app", "cp-db"] : k => "${var.name}-${k}" }

  byoc              = var.mode == "byoc"
  own_control_plane = !local.byoc
  air_gapped        = var.mode == "air-gapped"

  # <registry>/<repository>@<digest>, as the chart names its images: a mirror keeps each
  # image's repository, so image_registry replaces only the registry.
  images = {
    postgres = { registry = "docker.io", repository = "library/postgres", digest = "sha256:0115267ab5a509022df9319c77be365cef335adb71556c75f60f5360ee247e71", tag = "18-alpine" }
    aws-cli  = { registry = "public.ecr.aws", repository = "aws-cli/aws-cli", digest = "sha256:f08ba09a46e3792797745332adb4925d0a35b050d1f5c9a0ef5a6bea12b34a84", tag = "2.27.50" }
  }
  image = { for k, i in local.images : k => "${coalesce(var.image_registry, i.registry)}/${i.repository}@${i.digest}" }

  # The two controllers the install needs, from their own charts. Their image is the chart's
  # own, from image_registry where one is set.
  controllers = {
    external_secrets = {
      repository = "https://charts.external-secrets.io"
      chart      = "external-secrets"
      version    = "2.15.0"
      image      = { registry = "ghcr.io", repository = "external-secrets/external-secrets", tag = "v2.15.0" }
    }
    aws_load_balancer_controller = {
      repository = "https://aws.github.io/eks-charts"
      chart      = "aws-load-balancer-controller"
      version    = "3.7.0"
      image      = { registry = "public.ecr.aws", repository = "eks/aws-load-balancer-controller", tag = "v3.7.0" }
    }
  }
  controller_image = { for k, c in local.controllers : k => "${coalesce(var.image_registry, c.image.registry)}/${c.image.repository}" }

  temporal_sql = {
    connectAddr    = "${var.database_host}:5432"
    existingSecret = local.secret.temporal-db
    # RDS requires TLS; its certificates aren't signed by a public authority.
    tls = { enabled = true, enableHostVerification = false }
  }

  s3 = { backend = "s3", s3 = { bucket = var.files_bucket, region = var.region } }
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
        )
        forwardedAllowIps = var.vpc_cidr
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
      var.email == null ? {} : { email = { existingSecret = local.secret.dp-email } },
    )
    relay = merge(
      { storage = local.s3 },
      local.hostname.exchange_relay == null ? {} : { publicUrl = "https://${local.hostname.exchange_relay}" },
    )
  }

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
          storage  = local.s3
          keys     = { backend = "aws-kms", awsKms = { region = var.region, aliasPrefix = var.tenant_keys_prefix } }
          exchange = merge(
            { awsKmsSigningAliasPrefix = var.exchange_signing_prefix },
            local.byoc ? { relayUrl = var.relay_url } : {},
          )
        },
        var.bedrock == null ? {} : {
          agent = {
            models    = var.bedrock.models
            anthropic = { platform = "bedrock", bedrock = { region = var.region, geography = var.bedrock.geography } }
          }
        },
        [{}, {
          agent = {
            models    = { fast = "anthropic:claude-haiku-5-5", standard = "anthropic:claude-sonnet-5-5" }
            anthropic = { platform = "api", existingSecret = local.secret.dp-app }
          }
        }][var.anthropic_api ? 1 : 0],
        var.email == null ? {} : { email = { existingSecret = local.secret.dp-email } },
        local.hostname.public_api == null ? {} : { publicApi = { url = "https://${local.hostname.public_api}" } },
      )
      web = merge(
        { session = { existingSecret = local.secret.dp-web } },
        # Grafana at <web>/grafana, where the install runs its own (monitoring.tf).
        local.bundled_monitoring ? { grafanaUrl = local.grafana_url } : {},
        local.hostname.web == null ? {} : { publicUrl = "https://${local.hostname.web}" },
      )
      temporal = {
        enabled = true
        server = { config = { persistence = { datastores = {
          default    = { sql = local.temporal_sql }
          visibility = { sql = local.temporal_sql }
        } } } }
      }
      # Every app's traces, metrics and logs to Alloy (monitoring.tf), labelled with the
      # cluster as its Kubernetes metrics are. Without monitoring, nothing is exported.
      telemetry = local.monitoring_enabled ? {
        otlpEndpoint = local.alloy_receiver, otlpLogs = true, clusterName = var.name
      } : { otlpEndpoint = "", otlpLogs = false, clusterName = var.name }
      dashboards = { enabled = local.bundled_monitoring }
      # Generated, it's in the dp-app Secret too; collab, when you turn it on, reads it there.
      collab = { ticketKey = { existingSecret = local.secret.dp-app } }
      sandbox = {
        runtimeClassName = "gvisor"
        auth = merge(
          { existingSecret = local.secret[var.sandbox_secret] },
          var.sandbox_token_sha256 == null ? {} : { tokenSha256 = var.sandbox_token_sha256 },
        )
      }
    },
    var.email == null ? {} : {
      email = {
        provider    = "smtp"
        fromAddress = var.email.from_address
        smtp        = { host = var.email.smtp_host, port = 587, security = "starttls", username = var.email.smtp_username }
      }
    },
    var.ingress == null ? {} : {
      ingress = {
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
          "alb.ingress.kubernetes.io/certificate-arn"    = var.ingress.certificate_arn
          "alb.ingress.kubernetes.io/healthcheck-path"   = "/healthz"
        }
      }
    },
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
    var.costing_worker_role_arn == null ? {} : {
      costingWorker = { serviceAccount = { annotations = { "levelplane.ai/pod-identity-role" = var.costing_worker_role_arn } } }
    },
  )

  secret_store = "${var.name}-aws-secrets-manager"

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
        provider   = { aws = { service = "SecretsManager", region = var.region } }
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
    [for m in [local.database_setup_account, local.database_setup_job] : m if var.database_setup != null],
    local.monitoring_manifests,
  )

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
  database_setup_account_name = try(var.database_setup.service_account, "")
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
              { name = "SECRET", value = try(var.database_setup.admin_secret_arn, "") },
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
