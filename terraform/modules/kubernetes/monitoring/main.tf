# ============================================================
# NetworkPolicy について（意図的に未設定）
# ============================================================
# Alloy DaemonSet は以下の理由から NetworkPolicy を設定していない:
#   1. 複数 Namespace へのクロス Egress が必要
#      （scalardb / kong Namespace の metrics endpoint をスクレイプ）
#   2. Kubernetes API サーバーへの Egress が必要
#      （discovery.kubernetes / loki.source.kubernetes / k8sattributes）
#   3. 外部インターネット（GitLab Observability :14318）への Egress が必要
# 上記をすべて許可する NetworkPolicy は実質的に deny-all の効果がなく、
# 管理コストに対してセキュリティ上の利点が小さいため Test 環境では省略する。
# Staging 以降で要件が固まった段階で導入を検討すること。

# ============================================================
# monitoring Namespace
# kube-prometheus-stack が有効な環境ではそちらが作成するため、この
# モジュールでは作らない（create_namespace = false）。
# ============================================================

resource "kubernetes_namespace" "this" {
  count = var.enabled && var.create_namespace ? 1 : 0

  metadata {
    name = "monitoring"
  }
}

# ============================================================
# system-node-critical を使う Pod を許可する ResourceQuota（GKE のみ必要）
# ============================================================
# GKE は ResourceQuota admission の LimitedResources で system-node-critical /
# system-cluster-critical を制限しており、この scope の ResourceQuota が存在する
# Namespace でしか該当 priorityClass の Pod を作れない。GKE が既定で置いているのは
# kube-system だけなので、これが無いと node-exporter / alloy の DaemonSet Pod が
# admission で拒否され、Pod が1つも作られないまま helm の wait がタイムアウトする
# （DaemonSet の Event: insufficient quota to match these scopes）。
# hard の pods は GKE が kube-system に置いている quota と同じ 1G（実質無制限）にする。
# 個数を絞る意図は無く、scope に一致する quota を存在させることが目的のため。
# EKS にこの制限は無いので AWS 側では作らない（create_critical_priority_quota = false）。

resource "kubernetes_resource_quota" "critical_priority" {
  count = var.enabled && var.create_critical_priority_quota ? 1 : 0

  metadata {
    name      = "monitoring-critical-priority"
    namespace = "monitoring"
  }

  spec {
    hard = {
      pods = "1G"
    }

    scope_selector {
      match_expression {
        scope_name = "PriorityClass"
        operator   = "In"
        values     = ["system-node-critical", "system-cluster-critical"]
      }
    }
  }

  depends_on = [kubernetes_namespace.this]
}

# ============================================================
# node-exporter（Node の CPU・メモリ・ディスクメトリクス収集）
# ============================================================

resource "helm_release" "node_exporter" {
  count = var.enabled ? 1 : 0

  name       = "node-exporter"
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "prometheus-node-exporter"
  namespace  = "monitoring"
  version    = var.node_exporter_chart_version

  atomic          = true
  cleanup_on_fail = true
  timeout         = 300

  values = [
    file("${path.module}/../../../charts/monitoring/node-exporter-values.yaml"),
    yamlencode({ podLabels = merge({ app = "node-exporter" }, var.pod_labels) }),
  ]

  # node-exporter は priorityClassName: system-node-critical を使うため、GKE では
  # ResourceQuota が先に存在しないと Pod 作成が admission で拒否される。
  depends_on = [kubernetes_namespace.this, kubernetes_resource_quota.critical_priority]
}

# ============================================================
# kube-state-metrics（Pod・Deployment 状態メトリクス収集）
# ============================================================

resource "helm_release" "kube_state_metrics" {
  count = var.enabled ? 1 : 0

  name       = "kube-state-metrics"
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-state-metrics"
  namespace  = "monitoring"
  version    = var.kube_state_metrics_chart_version

  atomic          = true
  cleanup_on_fail = true
  timeout         = 300

  values = [
    file("${path.module}/../../../charts/monitoring/kube-state-metrics-values.yaml"),
    yamlencode({ podLabels = merge({ app = "kube-state-metrics" }, var.pod_labels) }),
  ]

  depends_on = [kubernetes_namespace.this]
}

# ============================================================
# GitLab Observability トークン（Vault → K8s Secret）
# gitlab_otlp_endpoint が空の場合は Secret 自体不要なため作成しない。
# ============================================================
# Vault パス: secret/test/gitlab-observability
# キー: token
# 登録手順:
#   kubectl exec -n vault vault-0 -- \
#     vault kv put secret/<env>/gitlab-observability token="<PAT>"
#
# トークンの発行場所:
#   GitLab → プロジェクト → Settings → Access Tokens
#   必要スコープ: api
#   ※ write_observability スコープが将来追加された場合はそちらを使うこと

resource "kubernetes_manifest" "gitlab_observability_external_secret" {
  count = var.enabled && var.gitlab_otlp_endpoint != "" ? 1 : 0

  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "gitlab-observability-secret"
      namespace = "monitoring"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = var.secret_store_name
        kind = "ClusterSecretStore"
      }
      target = {
        name           = "gitlab-observability-secret"
        creationPolicy = "Owner"
        deletionPolicy = "Retain"
      }
      data = [
        {
          secretKey = "token"
          remoteRef = {
            key      = "${var.vault_secret_prefix}/gitlab-observability"
            property = "token"
          }
        }
      ]
    }
  }

  lifecycle {
    precondition {
      condition     = var.secret_store_ready
      error_message = "gitlab_otlp_endpoint が設定されていますが secret_store_ready が false です。ESO と vault モジュールの両方が有効になり ClusterSecretStore ${var.secret_store_name} が作成されるまでは Alloy が起動失敗します。"
    }
  }

  depends_on = [kubernetes_namespace.this]
}

# ============================================================
# Grafana Alloy（マルチ送信先対応: GitLab Observability / Loki / Tempo / Prometheus）
# 各送信先は対応する変数が空文字の場合は config から除外される。
# ============================================================

locals {
  # templatefile に渡すため、使わない側は空文字にする（テンプレートは空文字で部品を作らない）。
  kong_archive_s3            = try(var.kong_access_log_archive.s3, null) != null ? var.kong_access_log_archive.s3 : { bucket = "", region = "" }
  kong_archive_cloud_logging = try(var.kong_access_log_archive.cloud_logging, null) != null ? var.kong_access_log_archive.cloud_logging : { project = "", log_name = "" }

  # Alloy は stabilityLevel より不安定な部品を設定に書くと起動しない。下げるのは要る環境だけにする。
  # alloy-config.yaml の GA でない部品と、その部品を生成する条件の対応（部品を足したらここも足す）:
  #   otelcol.exporter.awss3  experimental    KONG_ARCHIVE_S3_BUCKET != ""
  #   otelcol.auth.google     public-preview  KONG_ARCHIVE_GCP_PROJECT != ""
  # 段階は Alloy v1.16 の文書による。tests/kong-access-log-archive.tftest.hcl が組み合わせを固定する。
  alloy_stability_level = (
    local.kong_archive_s3.bucket != "" ? "experimental" :
    local.kong_archive_cloud_logging.project != "" ? "public-preview" :
    "generally-available"
  )
}

resource "helm_release" "alloy" {
  count = var.enabled ? 1 : 0

  name       = "alloy"
  repository = "https://grafana.github.io/helm-charts"
  chart      = "alloy"
  namespace  = "monitoring"
  version    = var.alloy_chart_version

  atomic          = true
  cleanup_on_fail = true
  timeout         = 600 # DaemonSet は全ノードで image pull が走るため 300s では不足する

  # ── 設定整合性チェック ──────────────────────────────────────────────────
  # ログ・メトリクスの forward_to が空になると Alloy が起動時エラーになるため、
  # 送信先が1つも設定されていない状態を terraform plan 時に検出する。
  lifecycle {
    precondition {
      condition     = var.loki_endpoint != "" || var.gitlab_otlp_endpoint != ""
      error_message = "loki_endpoint か gitlab_otlp_endpoint のどちらかは必須です（ログの転送先がゼロになり Alloy が起動失敗します）。"
    }
    precondition {
      condition     = var.prometheus_remote_write_url != "" || var.gitlab_otlp_endpoint != ""
      error_message = "prometheus_remote_write_url か gitlab_otlp_endpoint のどちらかは必須です（メトリクスの転送先がゼロになり Alloy が起動失敗します）。"
    }
    precondition {
      # map が空でないだけでは足りない。キーの値が空でないことも見る（空文字の annotation は ServiceAccount だけ作られ、認証が実行時に失敗する）。S3 なのに GCP のキー（またはその逆）だと、Alloy は起動しても 403 で書けない。
      condition = var.kong_access_log_archive == null || (
        try(var.kong_access_log_archive.s3, null) != null
        ? trimspace(lookup(var.service_account_annotations, "eks.amazonaws.com/role-arn", "")) != ""
        : trimspace(lookup(var.service_account_annotations, "iam.gke.io/gcp-service-account", "")) != ""
      )
      error_message = "kong_access_log_archive を設定する場合は、送り先に合う annotation を service_account_annotations に渡してください（S3: eks.amazonaws.com/role-arn、Cloud Logging: iam.gke.io/gcp-service-account）。権限が無いまま送ると、Alloy は起動しても書き込みが 403 で失敗し続け、90 日の置き場に何も残りません。"
    }
    precondition {
      condition     = !var.enable_kong_otel || var.tempo_endpoint != "" || var.gitlab_otlp_endpoint != ""
      error_message = "enable_kong_otel = true にするには tempo_endpoint か gitlab_otlp_endpoint を設定してください（OTLP 受信パイプラインが存在しないと Kong OTel データが全ロストします）。"
    }
  }

  values = concat(
    [
      file("${path.module}/../../../charts/monitoring/alloy-values.yaml"),
      templatefile("${path.module}/../../../charts/monitoring/alloy-config.yaml", {
        GITLAB_OTLP_ENDPOINT             = var.gitlab_otlp_endpoint
        LOKI_ENDPOINT                    = var.loki_endpoint
        TEMPO_ENDPOINT                   = var.tempo_endpoint
        PROMETHEUS_REMOTE_WRITE_URL      = var.prometheus_remote_write_url
        PROMETHEUS_REMOTE_WRITE_URL_BASE = replace(var.prometheus_remote_write_url, "/api/v1/write", "")
        TRACES_SAMPLING_RATE             = var.traces_sampling_rate
        ENABLE_KONG_OTEL                 = var.enable_kong_otel
        CLUSTER_NAME                     = var.cluster_name
        CLOUD_PROVIDER                   = var.cloud_provider
        KONG_ARCHIVE_S3_BUCKET           = local.kong_archive_s3.bucket
        KONG_ARCHIVE_S3_REGION           = local.kong_archive_s3.region
        KONG_ARCHIVE_GCP_PROJECT         = local.kong_archive_cloud_logging.project
        KONG_ARCHIVE_LOG_NAME            = local.kong_archive_cloud_logging.log_name
      })
    ],
    [for f in var.extra_values_files : file(f)],
    [yamlencode({
      controller     = { podLabels = merge({ app = "alloy" }, var.pod_labels) }
      alloy          = { stabilityLevel = local.alloy_stability_level }
      serviceAccount = { annotations = var.service_account_annotations }
    })]
  )

  depends_on = [
    helm_release.node_exporter,
    helm_release.kube_state_metrics,
    kubernetes_manifest.gitlab_observability_external_secret,
    # alloy も controller.priorityClassName: system-node-critical を使う（node-exporter と同じ理由）。
    kubernetes_resource_quota.critical_priority,
  ]
}

# ============================================================
# Pyrra（SLO 管理・Burn Rate アラート自動生成）
# Staging のみ有効（pyrra_chart_version が空でない場合にインストール）
# SLO の数値は kubernetes/staging/base/charts/pyrra/values.yaml で一元管理し、
# ArgoCD が ServiceLevelObjective CRD を自動同期する。
# ============================================================

resource "helm_release" "pyrra" {
  count = var.enabled && var.pyrra_chart_version != "" ? 1 : 0

  name       = "pyrra"
  repository = "https://pyrra-dev.github.io/helm-charts"
  chart      = "pyrra"
  namespace  = "monitoring"
  version    = var.pyrra_chart_version

  atomic          = true
  cleanup_on_fail = true
  timeout         = 300

  values = concat(
    [for f in var.pyrra_extra_values_files : file(f)],
    [yamlencode({ podLabels = merge({ app = "pyrra" }, var.pod_labels) })]
  )

  # Pyrra は起動時に prometheusURL に接続するため Prometheus が先に起動している必要がある
  depends_on = [
    helm_release.alloy,
  ]
}

# ============================================================
# SLO カスタムダッシュボード
# Pyrra built-in ダッシュボードの代替（pyrra_objective メトリクス不要）
# Kong / ScalarDB の実メトリクスを直接使用する
# クラスタ内 Grafana（kube-prometheus-stack）が読み込む ConfigMap のため、
# GitLab Observability で参照する環境では作成しない。
# ============================================================
locals {
  slo_dashboard_cm = yamldecode(file("${path.module}/../../../charts/monitoring/slo-dashboard.yaml"))
}

resource "kubernetes_config_map" "slo_dashboard" {
  count = var.enabled && var.enable_slo_dashboard ? 1 : 0

  metadata {
    name        = local.slo_dashboard_cm.metadata.name
    namespace   = local.slo_dashboard_cm.metadata.namespace
    labels      = local.slo_dashboard_cm.metadata.labels
    annotations = local.slo_dashboard_cm.metadata.annotations
  }

  data = local.slo_dashboard_cm.data

  depends_on = [kubernetes_namespace.this]
}

# ============================================================
# Alloy OTLP 受信 Service
# tempo_endpoint が設定されている場合のみ作成。
#
# 使い分け:
# - k8sattributes のノード情報が必要（Kong OTel メトリクス等）
#   → Kong 側で NODE_IP:4317 を使用（hostPort 経由・同一ノード確定）
# - ノード情報が不要（アプリトレースのみ）
#   → alloy-otlp.monitoring.svc.cluster.local:4317 を使用（この Service）
# ============================================================
resource "kubernetes_service" "alloy_otlp" {
  count = var.enabled && var.tempo_endpoint != "" ? 1 : 0

  metadata {
    name      = "alloy-otlp"
    namespace = "monitoring"
    labels = {
      "app.kubernetes.io/name"       = "alloy"
      "app.kubernetes.io/managed-by" = "terraform"
    }
  }

  spec {
    selector = {
      "app.kubernetes.io/name" = "alloy"
    }

    port {
      name        = "otlp-grpc"
      port        = 4317
      target_port = 4317
      protocol    = "TCP"
    }

    port {
      name        = "otlp-http"
      port        = 4318
      target_port = 4318
      protocol    = "TCP"
    }

    type = "ClusterIP"
  }

  depends_on = [helm_release.alloy]
}

# ============================================================
# Beyla（eBPFベースのゼロコード計装: ScalarDB / ScalarDB Analytics / Keycloak のトレース自動収集）
# alloy_otlp Service が存在する場合のみ作成する（送信先そのものの存在が前提）。
# beyla_chart_version が空の場合もスキップする（pyrra と同じ、自分のバージョン変数で自己ゲートする）。
# ============================================================
resource "helm_release" "beyla" {
  count = length(kubernetes_service.alloy_otlp) > 0 && var.beyla_chart_version != "" ? 1 : 0

  name       = "beyla"
  repository = "https://grafana.github.io/helm-charts"
  chart      = "beyla"
  namespace  = "monitoring"
  version    = var.beyla_chart_version

  atomic          = true
  cleanup_on_fail = true
  timeout         = 300 # イメージが軽量（~50MB、alloyの145MBより小さい）なため node-exporter と同じ300sで十分

  values = [for f in var.beyla_extra_values_files : file(f)]

  # alloy_otlp Service（送信先）が先に存在している必要がある
  depends_on = [
    kubernetes_service.alloy_otlp,
  ]

  lifecycle {
    precondition {
      condition     = length(var.beyla_extra_values_files) > 0
      error_message = "beyla_chart_version を設定する場合は beyla_extra_values_files で discovery スコープを必ず指定してください（未指定だと全 namespace が計装対象になり、Kong 等との二重計装が発生します）。"
    }
  }
}
