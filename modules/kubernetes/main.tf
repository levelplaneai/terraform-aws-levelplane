# What the cluster gets from the module, as text: the levelplane chart's values, the
# manifests to apply before it, and the controllers' Helm values. No provider: CI renders the
# chart with these values (deploy/terraform/aws/tests), so a chart change that drops or
# renames a value fails there, not at a customer's install.

locals {
  secret = { for k in ["dp-app", "dp-web", "dp-db", "dp-email", "temporal-db"] : k => "${var.name}-${k}" }
  byoc   = var.control_plane_url != null

  temporal_sql = {
    connectAddr    = "${var.database_host}:5432"
    existingSecret = local.secret.temporal-db
    # RDS requires TLS; its certificates aren't signed by a public authority.
    tls = { enabled = true, enableHostVerification = false }
  }

  helm_values = merge(
    # Linked to Levelplane's control plane, which signs people in and carries Exchange.
    local.byoc ? {
      controlPlane = { enabled = false }
      relay        = { enabled = false }
    } : {},
    var.relay_chunks ? {
      relay = { storage = { backend = "s3", s3 = { bucket = var.files_bucket, region = var.region } } }
    } : {},
    {
      dataPlane = merge(
        {
          tenancyMode = "single"
          database    = { existingSecret = local.secret.dp-db }
          controlPlane = merge(
            { existingSecret = local.secret.dp-app },
            local.byoc ? { url = var.control_plane_url } : {},
          )
          temporal = { encryption = { existingSecret = local.secret.dp-app } }
          storage  = { backend = "s3", s3 = { bucket = var.files_bucket, region = var.region } }
          keys     = { backend = "aws-kms", awsKms = { region = var.region, aliasPrefix = var.tenant_keys_prefix } }
          exchange = merge(
            { awsKmsSigningAliasPrefix = var.exchange_signing_prefix },
            var.relay_url == null ? {} : { relayUrl = var.relay_url },
          )
        },
        var.bedrock == null ? {} : {
          agent = {
            models    = var.bedrock.models
            anthropic = { platform = "bedrock", bedrock = { region = var.region, geography = var.bedrock.geography } }
          }
        },
        var.email == null ? {} : { email = { existingSecret = local.secret.dp-email } },
        var.ingress == null || try(var.ingress.public_api_hostname, null) == null ? {} : {
          publicApi = { url = "https://${var.ingress.public_api_hostname}" }
        },
      )
      web = merge(
        { session = { existingSecret = local.secret.dp-web } },
        var.ingress == null ? {} : { publicUrl = "https://${var.ingress.web_hostname}" },
      )
      temporal = {
        enabled = true
        server = { config = { persistence = { datastores = {
          default    = { sql = local.temporal_sql }
          visibility = { sql = local.temporal_sql }
        } } } }
      }
      sandbox = {
        runtimeClassName = "gvisor"
        auth             = { existingSecret = local.secret.dp-app, tokenSha256 = var.sandbox_token_sha256 }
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
        annotations = {
          "alb.ingress.kubernetes.io/scheme"           = "internet-facing"
          "alb.ingress.kubernetes.io/target-type"      = "ip"
          "alb.ingress.kubernetes.io/listen-ports"     = jsonencode([{ HTTP = 80 }, { HTTPS = 443 }])
          "alb.ingress.kubernetes.io/ssl-redirect"     = "443"
          "alb.ingress.kubernetes.io/ssl-policy"       = "ELBSecurityPolicy-TLS13-1-2-2021-06"
          "alb.ingress.kubernetes.io/certificate-arn"  = var.ingress.certificate_arn
          "alb.ingress.kubernetes.io/healthcheck-path" = "/healthz"
        }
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
        conditions = [{ namespaces = [var.namespace] }]
      }
    }],
    [for k8s, source in var.external_secrets : {
      apiVersion = "external-secrets.io/v1"
      kind       = "ExternalSecret"
      metadata   = { name = k8s, namespace = var.namespace }
      spec = {
        refreshInterval = "1m"
        secretStoreRef  = { kind = "ClusterSecretStore", name = local.secret_store }
        target          = { name = k8s }
        # Every key of the JSON secret becomes a key of the Kubernetes Secret.
        dataFrom = [{ extract = { key = source } }]
      }
    }],
    [for m in [local.database_setup_account, local.database_setup_job] : m if var.database_setup != null],
  )

  # Creates the data plane's user and database and Temporal's user (it creates its own two
  # databases), neither superuser nor BYPASSRLS (new roles' defaults, which RDS's master user
  # may not even name), and sets their passwords from the secrets Terraform wrote: run it
  # after the first apply and after each password_version change. Safe to run again.
  database_setup_sql = <<-EOT
    \getenv dp_password DP_PASSWORD
    \getenv temporal_password TEMPORAL_PASSWORD
    SELECT 'CREATE ROLE data_plane' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'data_plane') \gexec
    ALTER ROLE data_plane WITH LOGIN NOCREATEDB NOCREATEROLE PASSWORD :'dp_password';
    GRANT data_plane TO CURRENT_USER;
    SELECT 'CREATE DATABASE data_plane OWNER data_plane' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'data_plane') \gexec
    SELECT 'CREATE ROLE temporal' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'temporal') \gexec
    ALTER ROLE temporal WITH LOGIN CREATEDB PASSWORD :'temporal_password';
  EOT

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
            image   = "public.ecr.aws/aws-cli/aws-cli:2.27.50@sha256:f08ba09a46e3792797745332adb4925d0a35b050d1f5c9a0ef5a6bea12b34a84"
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
            image   = "docker.io/library/postgres:18-alpine@sha256:0115267ab5a509022df9319c77be365cef335adb71556c75f60f5360ee247e71"
            command = ["sh", "-c", local.database_setup_script]
            env = [
              { name = "PGHOST", value = var.database_host },
              { name = "PGDATABASE", value = "postgres" },
              { name = "PGSSLMODE", value = "require" },
              { name = "DP_PASSWORD", valueFrom = { secretKeyRef = { name = local.secret.dp-db, key = "password" } } },
              { name = "TEMPORAL_PASSWORD", valueFrom = { secretKeyRef = { name = local.secret.temporal-db, key = "password" } } },
              { name = "SETUP_SQL", value = local.database_setup_sql },
            ]
            volumeMounts    = [{ name = "creds", mountPath = "/creds", readOnly = true }]
            securityContext = local.restricted_container
            resources       = { requests = { cpu = "50m", memory = "64Mi" }, limits = { memory = "128Mi" } }
          }]
        }
      }
    }
  }
}
