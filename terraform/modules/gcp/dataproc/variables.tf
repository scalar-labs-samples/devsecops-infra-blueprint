# ============================================================
# 共通変数
# ============================================================

variable "project_id" {
  description = "GCP プロジェクト ID"
  type        = string
}

variable "region" {
  description = "GCP リージョン（例: asia-northeast1）"
  type        = string
}

variable "environment" {
  description = "環境名（test / staging）"
  type        = string

  validation {
    condition     = contains(["test", "staging"], var.environment)
    error_message = "environment は 'test' または 'staging' のみ指定できます。"
  }
}

# ============================================================
# ネットワーク変数
# ============================================================

variable "network" {
  description = "Dataproc クラスターを配置する VPC ネットワーク self_link（modules/gcp/network の network_self_link output を渡すこと）"
  type        = string
}

variable "subnetwork" {
  description = "Dataproc クラスターを配置するサブネット self_link（modules/gcp/network の private_subnet_self_link output を渡すこと）。internal_ip_only = true のため、渡すサブネットには (1) private_ip_google_access = true（GCS staging・Dataproc API 到達用）と (2) そのサブネットを網羅する Cloud NAT（spark.jars.packages の Maven Central 取得用）が必須。"
  type        = string
}

variable "zone" {
  description = "Dataproc クラスターを配置するゾーン。省略時（空文字列）はリージョン内で Dataproc が自動選択する。ゾーンを固定したい場合のみ指定（例: asia-northeast1-a）。"
  type        = string
  default     = ""
}

# ============================================================
# クラスター設定変数
# ============================================================

variable "master_machine_type" {
  description = "Master ノードのマシンタイプ。AWS EMR の m5.xlarge 相当。"
  type        = string
  default     = "n2-standard-4"
}

variable "worker_machine_type" {
  description = "Worker ノードのマシンタイプ。AWS EMR の m5.xlarge 相当。"
  type        = string
  default     = "n2-standard-4"
}

variable "worker_count" {
  description = "Worker ノード数。Test 環境はコスト優先のため最小構成（2）を推奨。"
  type        = number
  default     = 2

  validation {
    condition     = var.worker_count >= 2
    error_message = "worker_count は 2 以上を指定してください（Dataproc の最小要件）。"
  }
}

variable "preemptible_worker_count" {
  description = "Preemptible（スポット相当）Worker ノード数。Test 環境はコスト削減のため使用。Staging は 0 推奨。"
  type        = number
  default     = 0
}

variable "image_version" {
  description = "Dataproc イメージバージョン（例: 2.2-debian12）。固定して意図しない更新を防ぐ。"
  type        = string
  default     = "2.2-debian12"
}

variable "spark_version" {
  description = "Spark バージョン（例: 3.5）。image_version と対応させること。2.2-debian12 → 3.5、2.1-debian11 → 3.3。"
  type        = string
  default     = "3.5"
}

variable "scala_version" {
  description = "Scala バージョン（例: 2.12）。image_version と対応させること。2.2-debian12 → 2.12。"
  type        = string
  default     = "2.12"
}

variable "log_expiration_days" {
  description = "Dataproc ログ用 GCS バケットの保持日数。AWS EMR の log_retention_days に相当（AWS test 環境の 30 日に合わせている）。"
  type        = number
  default     = 30
}

variable "temp_expiration_days" {
  description = "Dataproc 一時バケットの保持日数。Spark / MapReduce の履歴ファイルもここに保存されるため、ジョブ履歴を遡りたい期間に合わせること（Dataproc 自動生成バケットの既定は 90 日）。Test 環境はコスト削減のため 7 日、Staging は用途に応じて延長すること。"
  type        = number
  default     = 7
}

# ============================================================
# ScalarDB Analytics 変数
# ============================================================

variable "analytics_spark_connector_version" {
  description = "ScalarDB Analytics Spark コネクタのバージョン（例: 3.14.0）。analytics_server_host を指定する場合は必須。Helm chart の scalardb_analytics バージョンと対応させること。"
  type        = string
  default     = ""

  validation {
    condition     = var.analytics_server_host == "" || var.analytics_spark_connector_version != ""
    error_message = "analytics_server_host を指定する場合は analytics_spark_connector_version も必須です。"
  }
}

variable "analytics_server_host" {
  description = "ScalarDB Analytics Server の内部 LoadBalancer の IP（VPC 内プライベート IP）。呼び出し元の infra root が google_compute_address で予約した IP を渡す。"
  type        = string
  default     = ""
}

variable "analytics_catalog_port" {
  description = "ScalarDB Analytics Server カタログ gRPC ポート（デフォルト: 11051）"
  type        = number
  default     = 11051
}

variable "analytics_metering_port" {
  description = "ScalarDB Analytics Server メータリング gRPC ポート（デフォルト: 11052）"
  type        = number
  default     = 11052
}

variable "analytics_catalog_name" {
  description = "ScalarDB Analytics Server に登録されたカタログ名"
  type        = string
  default     = "default"
}

variable "enabled" {
  description = "false にするとクラスター・バケット・ファイアウォール等の全リソースを作成しない。AWS EMR の var.emr.enabled に相当。使わない期間に false で停止できる。"
  type        = bool
  default     = true
}

variable "idle_delete_ttl" {
  description = "アイドル状態が続いた場合にクラスターを自動削除するまでの時間（例: \"3600s\"）。AWS EMR の auto_termination_policy.idle_timeout に相当。空文字列で無効化。有効範囲は 300s〜1209600s。自動削除後は tfstate と実体が乖離し次の apply で再作成 diff が出る（AWS EMR と同じ挙動）。"
  type        = string
  default     = "3600s"

  validation {
    condition     = var.idle_delete_ttl == "" || can(regex("^[0-9]+s$", var.idle_delete_ttl))
    error_message = "idle_delete_ttl は空文字列（無効化）または秒数表記（例: \"3600s\"）で指定してください。有効範囲 300s〜1209600s は Dataproc API 側で検証されます。"
  }
}

variable "preemptibility" {
  description = "Preemptible ワーカーのプリエンプティビリティ種別。SPOT（GCP 推奨、実行時間上限なし）または PREEMPTIBLE（旧世代、24 時間上限）。"
  type        = string
  default     = "SPOT"

  validation {
    condition     = contains(["SPOT", "PREEMPTIBLE", "NON_PREEMPTIBLE"], var.preemptibility)
    error_message = "preemptibility は SPOT / PREEMPTIBLE / NON_PREEMPTIBLE のいずれかを指定してください。"
  }
}

variable "cluster_creator_members" {
  description = "Dataproc クラスターを作成するプリンシパルのリスト（例: [\"serviceAccount:ci-apply@project.iam.gserviceaccount.com\"]）。Dataproc VM SA への roles/iam.serviceAccountUser（actAs）を付与する。CI apply SA 等、クラスター作成権限が必要なプリンシパルを渡すこと。"
  type        = list(string)
  default     = []
}
