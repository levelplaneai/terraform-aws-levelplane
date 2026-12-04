# Monitoring (docs/specs/v3-install-monitoring.md): the charts the install submodule installs
# in the monitoring namespace, and their values. Alloy (k8s-monitoring) always; Loki, Tempo,
# Mimir and Grafana when no OTLP endpoint is given. As text, like the rest of this module, so
# CI renders each chart with these values.

locals {
  monitoring_namespace = "monitoring"
  monitoring_enabled   = var.monitoring.enabled
  bundled_monitoring   = var.monitoring.enabled && var.monitoring.otlp_endpoint == null
  retention            = "${var.monitoring.retention_days * 24}h"

  # The apps send their traces, metrics and logs here, over OTLP/HTTP.
  alloy_receiver = "http://k8s-monitoring-alloy-receiver.${local.monitoring_namespace}.svc:4318"
  grafana_url    = "http://grafana.${local.monitoring_namespace}.svc"

  # registry/repository@tag: each chart's images, from image_registry where one is set.
  registry = var.image_registry

  # The images the monitoring charts run, as an air-gapped install copies them: Alloy's, and
  # the bundled stack's without an endpoint. Read from a cluster running these chart versions.
  monitoring_images = !local.monitoring_enabled ? [] : concat(
    [
      "docker.io/grafana/alloy:v1.21.3",
      "ghcr.io/grafana/alloy-operator:1.14.4",
      "quay.io/prometheus-operator/prometheus-config-reloader:v0.94.2",
    ],
    local.on_aws ? ["quay.io/prometheus/node-exporter:v1.13.1"] : [],
    [
      "registry.k8s.io/kube-state-metrics/kube-state-metrics:v2.20.0",
      "registry.k8s.io/kubectl:v1.34.9",
    ],
    local.bundled_monitoring ? [
      "docker.io/grafana/loki:3.7.11",
      "docker.io/grafana/tempo:3.1.1",
      "docker.io/grafana/mimir:3.2.7",
      "docker.io/grafana/grafana:13.3.2-distroless",
      "quay.io/kiwigrid/k8s-sidecar:2.14.3",
    ] : [],
  )

  monitoring_charts = {
    k8s-monitoring = { repository = "https://grafana.github.io/helm-charts", version = "4.6.2" }
    loki           = { repository = "https://grafana-community.github.io/helm-charts", version = "21.6.5" }
    tempo          = { repository = "https://grafana-community.github.io/helm-charts", version = "3.2.1" }
    mimir          = { repository = "https://grafana.github.io/helm-charts", version = "6.2.3", chart = "mimir-distributed" }
    grafana        = { repository = "https://grafana-community.github.io/helm-charts", version = "14.7.1" }
  }

  s3_endpoint = "s3.${var.region}.amazonaws.com"
  bucket      = { for k in ["logs", "traces", "metrics"] : k => lookup(var.monitoring.buckets, k, "") }

  # Each backend's object store: S3 through Pod Identity, or Cloud Storage through Workload
  # Identity (each backend's Kubernetes service account is granted its own bucket).
  loki_storage = [
    { type = "s3", bucketNames = { for k in ["chunks", "ruler", "admin"] : k => local.bucket.logs }, s3 = { region = var.region } },
    { type = "gcs", bucketNames = { for k in ["chunks", "ruler", "admin"] : k => local.bucket.logs } },
  ][local.on_aws ? 0 : 1]
  tempo_storage = [
    { backend = "s3", s3 = { bucket = local.bucket.traces, endpoint = local.s3_endpoint, region = var.region } },
    { backend = "gcs", gcs = { bucket_name = local.bucket.traces } },
  ][local.on_aws ? 0 : 1]
  mimir_storage = [
    { backend = "s3", s3 = { endpoint = local.s3_endpoint, region = var.region, bucket_name = local.bucket.metrics } },
    { backend = "gcs", gcs = { bucket_name = local.bucket.metrics } },
  ][local.on_aws ? 0 : 1]

  # Where Alloy sends: the bundled backends, or the customer's endpoint. From tuples: a
  # conditional can't return objects of different shapes.
  monitoring_destinations = [{
    metrics = { type = "prometheus", url = "http://mimir-distributor.${local.monitoring_namespace}.svc:8080/api/v1/push" }
    logs    = { type = "loki", url = "http://loki.${local.monitoring_namespace}.svc:3100/loki/api/v1/push" }
    traces = {
      type     = "otlp"
      url      = "http://tempo.${local.monitoring_namespace}.svc:4317"
      protocol = "grpc"
      tls      = { insecure = true }
      metrics  = { enabled = false }
      logs     = { enabled = false }
      traces   = { enabled = true }
    }
    }, {
    customer = merge(
      {
        type     = "otlp"
        url      = var.monitoring.otlp_endpoint
        protocol = "http"
        metrics  = { enabled = true }
        logs     = { enabled = true }
        traces   = { enabled = true }
      },
      [{}, {
        auth   = { type = var.monitoring.otlp_auth == "basic" ? "basic" : "bearerToken" }
        secret = { create = false, name = "${var.name}-monitoring", namespace = local.monitoring_namespace }
      }][var.monitoring.otlp_auth == "none" ? 0 : 1],
    )
  }][local.bundled_monitoring ? 0 : 1]

  k8s_monitoring_values = merge(
    {
      cluster      = { name = var.name }
      destinations = local.monitoring_destinations
      # Each feature on the collector made for it.
      clusterMetrics = { enabled = true, collector = "alloy-metrics" }
      clusterEvents  = { enabled = true, collector = "alloy-singleton" }
      applicationObservability = {
        enabled   = true
        collector = "alloy-receiver"
        receivers = { otlp = { http = { enabled = true, port = 4318 }, grpc = { enabled = true, port = 4317 } } }
      }
      collectors = {
        alloy-metrics   = { presets = ["clustered", "statefulset"] }
        alloy-logs      = { presets = local.on_aws ? ["filesystem-log-reader", "daemonset"] : ["clustered", "statefulset"] }
        alloy-receiver  = { presets = ["deployment"] }
        alloy-singleton = { presets = ["singleton"] }
      }
    },
    # On EKS, the nodes' own CPU, memory, disk and network from node-exporter, and the pods'
    # logs read from each node's disk. GKE Autopilot runs no pod with the host's network or
    # files: the pods' logs come through the Kubernetes API, and the nodes are Google's.
    [{
      hostMetrics       = { enabled = true, collector = "alloy-metrics", linuxHosts = { enabled = true } }
      podLogsViaLoki    = { enabled = true, collector = "alloy-logs" }
      telemetryServices = { kube-state-metrics = { deploy = true }, node-exporter = { deploy = true } }
      }, {
      podLogsViaKubernetesApi = { enabled = true, collector = "alloy-logs" }
      telemetryServices       = { kube-state-metrics = { deploy = true }, node-exporter = { deploy = false } }
    }][local.on_aws ? 0 : 1],
    [{}, { global = { image = { registry = local.registry }, imageRegistry = local.registry } }][local.registry == null ? 0 : 1],
  )

  loki_values = merge(
    {
      deploymentMode = "SingleBinary"
      loki = {
        auth_enabled = false
        commonConfig = { replication_factor = 1 }
        storage      = local.loki_storage
        schemaConfig = { configs = [{
          from  = "2025-01-01", store = "tsdb", object_store = local.loki_storage.type, schema = "v13"
          index = { prefix = "index_", period = "24h" }
        }] }
        limits_config = { retention_period = local.retention }
        compactor     = { retention_enabled = true, delete_request_store = local.loki_storage.type }
      }
      singleBinary   = { replicas = 1, persistence = { enabled = false } }
      backend        = { replicas = 0 }
      read           = { replicas = 0 }
      write          = { replicas = 0 }
      chunksCache    = { enabled = false }
      resultsCache   = { enabled = false }
      gateway        = { enabled = false }
      lokiCanary     = { enabled = false }
      test           = { enabled = false }
      sidecar        = { rules = { enabled = false } }
      serviceAccount = { create = true, name = "loki" }
    },
    [{}, { global = { image = { registry = local.registry } } }][local.registry == null ? 0 : 1],
  )

  tempo_values = merge(
    {
      tempo = {
        registry          = coalesce(local.registry, "docker.io")
        reportingEnabled  = false
        retention         = local.retention
        extraVolumeMounts = [{ name = "data", mountPath = "/var/tempo" }]
        storage           = { trace = merge(local.tempo_storage, { wal = { path = "/var/tempo/wal" } }) }
        receivers = { otlp = { protocols = {
          grpc = { endpoint = "0.0.0.0:4317" }
          http = { endpoint = "0.0.0.0:4318" }
        } } }
      }
      tempoQuery     = { enabled = false }
      persistence    = { enabled = false }
      extraVolumes   = [{ name = "data", emptyDir = {} }]
      serviceAccount = { create = true, name = "tempo" }
    },
  )

  # Mimir's classic path (no Kafka), one replica of each, replication factor 1. The ingester
  # keeps up to two hours of samples before uploading them, so it and the two other
  # stateful parts get a volume (on EKS gp3, made in cluster_manifests; on GKE the default).
  mimir_volume = [{ enabled = true, storageClass = "gp3" }, { enabled = true }][local.on_aws ? 0 : 1]
  mimir_values = merge(
    {
      kafka              = { enabled = false }
      minio              = { enabled = false }
      alertmanager       = { enabled = false }
      ruler              = { enabled = false }
      overrides_exporter = { enabled = false }
      rollout_operator   = { enabled = false }
      gateway            = { enabled = false }
      serviceAccount     = { create = true, name = "mimir" }
      mimir = { structuredConfig = {
        # One install, one tenant: Alloy sends, and Grafana asks, without naming one.
        multitenancy_enabled = false
        usage_stats          = { enabled = false }
        ingest_storage       = { enabled = false }
        ingester             = { push_grpc_method_enabled = true, ring = { replication_factor = 1 } }
        common               = { storage = local.mimir_storage }
        blocks_storage       = { storage_prefix = "blocks" }
        limits = {
          compactor_blocks_retention_period = "${var.monitoring.retention_days}d"
          max_global_series_per_user        = 1000000
          ingestion_rate                    = 100000
        }
      } }
      ingester       = { replicas = 1, zoneAwareReplication = { enabled = false }, persistentVolume = merge(local.mimir_volume, { size = "20Gi" }) }
      store_gateway  = { replicas = 1, zoneAwareReplication = { enabled = false }, persistentVolume = merge(local.mimir_volume, { size = "10Gi" }) }
      compactor      = { replicas = 1, persistentVolume = merge(local.mimir_volume, { size = "10Gi" }) }
      distributor    = { replicas = 1 }
      querier        = { replicas = 1 }
      query_frontend = { replicas = 1 }
      # The querier and query-frontend find each other through it, whatever else is off.
      query_scheduler = { replicas = 1 }
    },
    [{}, { global = { image = { registry = local.registry } }, image = { repository = "${coalesce(local.registry, "docker.io")}/grafana/mimir" } }][local.registry == null ? 0 : 1],
  )

  # Grafana, at <web>/grafana through the web app, which signs people in (§5): its auth proxy
  # trusts the header the web app sets, and the NetworkPolicy in cluster_manifests lets
  # nothing else reach it. No login form, no basic auth, no Live (websockets).
  grafana_values = merge(
    {
      replicas              = 1
      persistence           = { enabled = false }
      testFramework         = { enabled = false }
      assertNoLeakedSecrets = false
      "grafana.ini" = {
        server = {
          root_url            = local.hostname.web == null ? "%(protocol)s://%(domain)s:%(http_port)s/grafana/" : "https://${local.hostname.web}/grafana/"
          serve_from_sub_path = true
        }
        auth             = { disable_login_form = true, disable_signout_menu = true }
        "auth.anonymous" = { enabled = false }
        "auth.basic"     = { enabled = false }
        "auth.proxy" = {
          enabled            = true
          header_name        = "X-WEBAUTH-USER"
          header_property    = "email"
          headers            = "Name:X-WEBAUTH-NAME"
          auto_sign_up       = true
          enable_login_token = false
        }
        users     = { auto_assign_org = true, auto_assign_org_role = "Admin", allow_sign_up = false }
        live      = { max_connections = 0 }
        analytics = { reporting_enabled = false, check_for_updates = false, check_for_plugin_updates = false }
        news      = { news_feed_enabled = false }
      }
      datasources = { "datasources.yaml" = {
        apiVersion = 1
        datasources = [
          { name = "Mimir", uid = "mimir", type = "prometheus", url = "http://mimir-query-frontend.${local.monitoring_namespace}.svc:8080/prometheus", isDefault = true },
          { name = "Loki", uid = "loki", type = "loki", url = "http://loki.${local.monitoring_namespace}.svc:3100" },
          {
            name     = "Tempo", uid = "tempo", type = "tempo", url = "http://tempo.${local.monitoring_namespace}.svc:3200"
            jsonData = { tracesToLogsV2 = { datasourceUid = "loki" }, serviceMap = { datasourceUid = "mimir" } }
          },
        ]
      } }
      # The levelplane chart's dashboards (dashboards.enabled), and any other labelled so.
      sidecar = { dashboards = { enabled = true, label = "grafana_dashboard", labelValue = "1", searchNamespace = "ALL" } }
    },
    [{}, { global = { imageRegistry = local.registry } }][local.registry == null ? 0 : 1],
  )

  monitoring_values = merge(
    [{}, { k8s-monitoring = local.k8s_monitoring_values }][local.monitoring_enabled ? 1 : 0],
    [{}, {
      loki    = local.loki_values
      tempo   = local.tempo_values
      mimir   = local.mimir_values
      grafana = local.grafana_values
    }][local.bundled_monitoring ? 1 : 0],
  )

  monitoring_releases = {
    for name, values in local.monitoring_values : name => {
      repository = local.monitoring_charts[name].repository
      chart      = lookup(local.monitoring_charts[name], "chart", name)
      version    = local.monitoring_charts[name].version
      values     = yamlencode(values)
    }
  }

  # In cluster_manifests: the namespace; the volumes' class; the endpoint's credentials;
  # and who may reach Grafana: the web app's pods alone.
  monitoring_manifests = [[], concat(
    [{ apiVersion = "v1", kind = "Namespace", metadata = { name = local.monitoring_namespace } }],
    local.on_aws && local.bundled_monitoring ? [{
      apiVersion           = "storage.k8s.io/v1"
      kind                 = "StorageClass"
      metadata             = { name = "gp3" }
      provisioner          = "ebs.csi.aws.com"
      volumeBindingMode    = "WaitForFirstConsumer"
      allowVolumeExpansion = true
      reclaimPolicy        = "Delete"
      parameters           = { type = "gp3", encrypted = "true" }
    }] : [],
    [[
      {
        apiVersion = "networking.k8s.io/v1"
        kind       = "NetworkPolicy"
        metadata   = { name = "grafana-from-the-web-app", namespace = local.monitoring_namespace }
        spec = {
          podSelector = { matchLabels = { "app.kubernetes.io/name" = "grafana" } }
          policyTypes = ["Ingress"]
          ingress = [{
            from = [{
              namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = var.namespace } }
              podSelector       = { matchLabels = { "app.kubernetes.io/name" = "levelplane", "app.kubernetes.io/component" = "web" } }
            }]
            ports = [{ port = 3000, protocol = "TCP" }]
          }]
        }
      },
      ], [], [{
        apiVersion = "external-secrets.io/v1"
        kind       = "ExternalSecret"
        metadata   = { name = "${var.name}-monitoring", namespace = local.monitoring_namespace }
        spec = {
          refreshInterval = "1m"
          secretStoreRef  = { kind = "ClusterSecretStore", name = local.secret_store }
          target          = { name = "${var.name}-monitoring" }
          dataFrom        = [{ extract = { key = var.monitoring.secret } }]
        }
    }]][local.bundled_monitoring ? 0 : (var.monitoring.otlp_auth == "none" ? 1 : 2)],
  )][local.monitoring_enabled ? 1 : 0]
}
