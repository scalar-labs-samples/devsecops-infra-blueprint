variable "project_id" {
  description = "GCP プロジェクト ID"
  type        = string
}

variable "region" {
  description = "GCP リージョン（バケットの配置リージョン）。例: asia-northeast1"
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

variable "analytics_metering_lifecycle_days" {
  description = "Analytics Metering バケットのオブジェクト保持日数。ライセンス条項・監査要件に応じて tfvars で上書きすること。"
  type        = number
  default     = 90
}

variable "analytics_metering_writer_enabled" {
  description = "Analytics Metering バケットに ScalarDB Analytics Server の GSA の書き込み権限を付けるかどうか。GSA のメールアドレスは作成前は未確定で for_each の集合に使えないため、plan 時に決まるこのフラグで切り替える。"
  type        = bool
  default     = false
}

variable "analytics_metering_service_account_email" {
  description = "ScalarDB Analytics Server の GSA のメールアドレス。analytics_metering_writer_enabled = true のとき必須。メータリングバケットにだけ roles/storage.objectCreator と roles/storage.objectViewer を付け、直下の current にだけ条件付きで roles/storage.objectUser を付ける。"
  type        = string
  default     = null

  validation {
    condition     = !var.analytics_metering_writer_enabled || try(length(var.analytics_metering_service_account_email) > 0, false)
    error_message = "analytics_metering_writer_enabled = true のときは analytics_metering_service_account_email を指定してください。"
  }
}

variable "enable_vpc_flow_logs_bucket" {
  description = "VPC Flow Logs 用 GCS バケットを作成するかどうか。Log Sink の転送先として使用。test の VPC Flow Logs は Cloud Logging のバケットを使うので false のまま。"
  type        = bool
  default     = false
}

variable "enable_audit_logs_bucket" {
  description = "Cloud Audit Logs 保管用 GCS バケットを作成するかどうか。CloudTrail 相当。Log Sink は modules/gcp/audit-logging が作る。"
  type        = bool
  default     = false
}

variable "audit_log_retention_days" {
  description = "Cloud Audit Logs バケットのオブジェクト保持日数。コンプライアンス監査（年次）を考慮し 365 日以上を推奨。"
  type        = number
  default     = 400
}

variable "enable_velero_bucket" {
  description = "Velero バックアップ用 GCS バケットを作成するかどうか。"
  type        = bool
  default     = false
}

variable "velero_backup_retention_days" {
  description = "Velero バックアップバケットの現行バージョン保持日数。enable_velero_bucket = true のとき必須。Velero の TTL + 2 日にする（TTL と同じだと Velero が消す前にバケット側で消え、中身の無いバックアップ記録が残る）。"
  type        = number
  default     = null

  # 既定値を持たない。TTL は環境ごとに違うため、どの既定値を置いても「TTL と同じ日数」に
  # なる root を作れてしまう（既定 14 は staging の TTL 14 日とちょうど同値だった）。
  validation {
    condition     = !var.enable_velero_bucket || try(var.velero_backup_retention_days > 0, false)
    error_message = "enable_velero_bucket = true のときは velero_backup_retention_days を指定してください（Velero の TTL + 2 日）。"
  }
}

variable "velero_service_account_email" {
  description = "Velero の GSA のメールアドレス。enable_velero_bucket = true のとき必須。velero バケットにだけ roles/storage.objectUser を付ける。"
  type        = string
  default     = null

  validation {
    condition     = !var.enable_velero_bucket || try(length(var.velero_service_account_email) > 0, false)
    error_message = "enable_velero_bucket = true のときは velero_service_account_email を指定してください。"
  }
}

variable "enable_loki_bucket" {
  description = "Loki ログストレージ用 GCS バケットを作成するかどうか。Staging 環境でのみ有効化すること。"
  type        = bool
  default     = false
}

variable "loki_log_retention_days" {
  description = "Loki ログ用 GCS バケットの保持日数。enable_loki_bucket = true のとき必須。modules/contracts/loki-retention の bucket_expiration_days（Loki chart の values の retention_period と retention_stream の最長 + 2 日）を渡す。手で書くと Loki 側だけ変えても plan が通る。"
  type        = number
  default     = null

  # 既定値を持たない。バケット側は compactor の取りこぼしを拾う保険であって主体ではないので、
  # コンポーネント側の保持期間より必ず後に消す（既定 7 は retention_period 168h とちょうど同値だった）。
  validation {
    condition     = !var.enable_loki_bucket || try(var.loki_log_retention_days > 0, false)
    error_message = "enable_loki_bucket = true のときは loki_log_retention_days を指定してください（コンポーネント側の保持期間 + 2 日）。"
  }
}

variable "enable_tempo_bucket" {
  description = "Tempo トレースストレージ用 GCS バケットを作成するかどうか。Staging 環境でのみ有効化すること。"
  type        = bool
  default     = false
}

variable "tempo_trace_retention_days" {
  description = "Tempo トレース用 GCS バケットの保持日数。enable_tempo_bucket = true のとき必須。terraform/charts/tempo/values.yaml の tempo.retention（72h = 3 日、compactor.compaction.block_retention にマップされる） + 2 日にする（同値だと compactor が消す前にバケット側で消え、インデックスが実体を失う）。"
  type        = number
  default     = null

  # 既定値を持たない。バケット側は compactor の取りこぼしを拾う保険であって主体ではないので、
  # コンポーネント側の保持期間より必ず後に消す（既定 3 は retention 72h とちょうど同値だった）。
  validation {
    condition     = !var.enable_tempo_bucket || try(var.tempo_trace_retention_days > 0, false)
    error_message = "enable_tempo_bucket = true のときは tempo_trace_retention_days を指定してください（コンポーネント側の保持期間 + 2 日）。"
  }
}
