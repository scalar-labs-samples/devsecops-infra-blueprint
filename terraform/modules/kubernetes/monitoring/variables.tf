variable "enabled" {
  description = "monitoring スタック（Grafana Alloy + node-exporter + kube-state-metrics）のインストールを有効にするか"
  type        = bool
}

variable "create_namespace" {
  description = "monitoring Namespace をこのモジュールで作成するか。kube-prometheus-stack が有効な環境ではそちらが作成するため false にする。"
  type        = bool
  default     = false
}

variable "create_critical_priority_quota" {
  description = "system-node-critical を使う Pod を monitoring Namespace で許可する ResourceQuota を作成するか。GKE は ResourceQuota admission の LimitedResources で system-node-critical / system-cluster-critical を制限しており、該当 scope の ResourceQuota がある Namespace でしかその priorityClass の Pod を作れない（GKE 既定では kube-system のみ）。GKE では true にすること。EKS にこの制限は無いため既定は false。"
  type        = bool
  default     = false
}

variable "enable_slo_dashboard" {
  description = "SLO ダッシュボードの ConfigMap を作成するか。クラスタ内 Grafana が読み込む前提のため、GitLab Observability で参照する環境では false にする。"
  type        = bool
  default     = false
}

variable "alloy_chart_version" {
  description = "Grafana Alloy Helm chart のバージョン"
  type        = string
}

variable "node_exporter_chart_version" {
  description = "Prometheus node-exporter Helm chart のバージョン"
  type        = string
}

variable "kube_state_metrics_chart_version" {
  description = "kube-state-metrics Helm chart のバージョン"
  type        = string
}

variable "beyla_chart_version" {
  description = "Grafana Beyla Helm chart のバージョン。空文字、または tempo_endpoint が空（alloy_otlp Service 未作成）の場合はインストールしない。"
  type        = string
  default     = ""
}

variable "beyla_extra_values_files" {
  description = "環境固有の Beyla Helm values ファイルパスのリスト。beyla_chart_version が空の場合は使用されない。"
  type        = list(string)
  default     = []
}

variable "gitlab_otlp_endpoint" {
  description = "GitLab Observability の OTLP HTTP エンドポイント（UI の Endpoint details で確認）。空文字で無効化。"
  type        = string
  default     = ""
}

variable "loki_endpoint" {
  description = "Loki の Push エンドポイント（例: http://loki.monitoring.svc.cluster.local:3100/loki/api/v1/push）。空文字で無効化。"
  type        = string
  default     = ""
}

variable "tempo_endpoint" {
  description = "Tempo の OTLP gRPC エンドポイント（例: tempo.monitoring.svc.cluster.local:4317）。空文字で無効化。"
  type        = string
  default     = ""
}

variable "prometheus_remote_write_url" {
  description = "Prometheus の remote_write エンドポイント（例: http://prometheus.monitoring.svc.cluster.local:9090/api/v1/write）。空文字で無効化。"
  type        = string
  default     = ""
}

variable "traces_sampling_rate" {
  description = "トレースのサンプリングレート（0.0–1.0）。Test: 1.0 / Staging: 0.3 を推奨。トレースは tempo_endpoint / gitlab_otlp_endpoint のうち設定済みのものへ送る。Kong のアクセスログには使わない（セキュリティ調査用に全件残す）。"
  type        = number
  default     = 0.1

  validation {
    condition     = var.traces_sampling_rate >= 0.0 && var.traces_sampling_rate <= 1.0
    error_message = "traces_sampling_rate は 0.0 以上 1.0 以下の値を指定してください。"
  }
}

variable "enable_kong_otel" {
  description = "Kong OTel プラグイン経由のメトリクス・トレース受信を有効にするか。true にすると tempo_endpoint か gitlab_otlp_endpoint が必須。"
  type        = bool
  default     = false
}

variable "vault_secret_prefix" {
  description = "Vault シークレットのパスプレフィックス（環境名）。例: test → secret/test/gitlab-observability"
  type        = string
}

variable "cluster_name" {
  description = "このモジュールが載っている Kubernetes クラスタ名（EKS / GKE / AKS 共通）。Alloy の OTel パイプラインを通るシグナルに k8s.cluster.name 属性として付与される（クラスタ内 Loki / Prometheus へ直接流れる分には付かない）。"
  type        = string
}

variable "cloud_provider" {
  description = "このクラスタが載っているクラウド。OTel セマンティック規約の cloud.provider として、Alloy の OTel パイプラインを通るシグナルに付与する。クラスタ名（my-infra-<env>-cluster）は AWS / GCP でクラウド名を含まず同一になるため、同じ GitLab Observability に相乗りした環境を切り分ける唯一の手がかりがこの属性になる。呼び出し元の var.cloud をそのまま渡すこと。"
  type        = string

  validation {
    condition     = contains(["aws", "gcp", "azure"], var.cloud_provider)
    error_message = "cloud_provider は aws / gcp / azure のいずれかを指定してください（OTel セマンティック規約の cloud.provider の値）。"
  }
}

variable "extra_values_files" {
  description = "環境固有の Helm values ファイルパスのリスト（例: values-staging.yaml）。alloy に適用される。"
  type        = list(string)
  default     = []
}

variable "pyrra_chart_version" {
  description = "Pyrra Helm chart のバージョン。空文字の場合はインストールしない（Test 環境はスキップ）。"
  type        = string
  default     = ""
}

variable "pyrra_extra_values_files" {
  description = "環境固有の Pyrra Helm values ファイルパスのリスト。pyrra_chart_version が空の場合は使用されない。"
  type        = list(string)
  default     = []
}

variable "secret_store_name" {
  description = "ExternalSecret が参照する ClusterSecretStore の名前。呼び出し元から module.kubernetes_vault.secret_store_name を渡すこと。"
  type        = string
  default     = "vault-backend"

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.secret_store_name))
    error_message = "secret_store_name は RFC1123 準拠の名前（小文字英数字とハイフン）である必要があります。"
  }
}

variable "secret_store_ready" {
  description = "secret_store_name が指す ClusterSecretStore が実際に解決可能か。ESO と vault モジュールの両方が有効な場合のみ true にすること。gitlab_otlp_endpoint を設定する場合は true である必要がある。false のまま設定すると ExternalSecret が secret_store_name を解決できず Alloy が起動失敗する。"
  type        = bool
}

variable "pod_labels" {
  description = "Pod に付けるラベル（Kyverno require-labels の team / env）。app はモジュールが付ける。"
  type        = map(string)
  default     = {}
}

variable "kong_access_log_archive" {
  description = <<-EOT
    Kong のアクセスログを 90 日残す置き場。Alloy が秘密を伏せた後の Kong の proxy の行だけを送る。
    null で送らない（staging は Loki の retention_stream が 90 日を持つ）。置き場と権限は infra 層が作る。
      - s3: AWS。bucket / region を渡す。otelcol.exporter.awss3（experimental）を使うため Alloy の stabilityLevel が experimental になる
      - cloud_logging: GCP。project / log_name を渡す。log_name は infra 層の Sink の filter と一致させる。
        otelcol.auth.google（public preview）を使うため Alloy の stabilityLevel が public-preview になる
    送るには Alloy の ServiceAccount に書き込み権限が要る（service_account_annotations）。
  EOT
  type = object({
    s3 = optional(object({
      bucket = string
      region = string
    }))
    cloud_logging = optional(object({
      project  = string
      log_name = string
    }))
  })
  default = null

  # Terraform の || は短絡しないため、null のときに属性を引いても落ちないよう try で包む。
  validation {
    condition     = (try(var.kong_access_log_archive.s3, null) == null) != (try(var.kong_access_log_archive.cloud_logging, null) == null) || var.kong_access_log_archive == null
    error_message = "kong_access_log_archive は s3 と cloud_logging のどちらか一方だけを指定してください（送らないときは null）。"
  }

  validation {
    condition = alltrue([
      for v in [
        try(var.kong_access_log_archive.s3.bucket, null),
        try(var.kong_access_log_archive.s3.region, null),
        try(var.kong_access_log_archive.cloud_logging.project, null),
        try(var.kong_access_log_archive.cloud_logging.log_name, null),
      ] : v == null || trimspace(coalesce(v, " ")) != ""
    ])
    error_message = "kong_access_log_archive の各値（s3.bucket / s3.region / cloud_logging.project / cloud_logging.log_name）は空文字にできません。空のバケット名やログ名は apply を通り、送信だけが実行時に失敗します。"
  }
}

variable "service_account_annotations" {
  description = "Alloy の ServiceAccount に付ける annotations（IRSA の eks.amazonaws.com/role-arn / Workload Identity の iam.gke.io/gcp-service-account）。kong_access_log_archive を使うときに要る。"
  type        = map(string)
  default     = {}
}
