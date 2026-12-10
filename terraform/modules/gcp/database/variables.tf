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
# Cloud SQL インスタンス設定変数
# ============================================================

variable "database_version" {
  description = "Cloud SQL データベースバージョン。GCP はメジャー + マイナーを POSTGRES_15 形式で指定する（Azure のようなメジャー指定のみではない）。"
  type        = string
  default     = "POSTGRES_15"

  validation {
    condition     = can(regex("^POSTGRES_[0-9]+$", var.database_version))
    error_message = "database_version は 'POSTGRES_15' のように 'POSTGRES_' + メジャーバージョン番号の形式で指定してください。"
  }
}

variable "instances" {
  description = "Cloud SQL インスタンス設定マップ。マップキーがインスタンス名のサフィックスになる（例: app-db, analytics-catalog-db）。"
  type = map(object({
    tier              = string
    disk_size         = number
    disk_type         = string
    availability_type = string
  }))

  validation {
    condition     = length(var.instances) > 0
    error_message = "少なくとも 1 つのインスタンスを定義してください。"
  }

  validation {
    condition = alltrue([
      for k, v in var.instances : contains(["ZONAL", "REGIONAL"], v.availability_type)
    ])
    error_message = "availability_type は 'ZONAL'（シングル AZ）または 'REGIONAL'（HA）のみ指定できます。"
  }
}

variable "master_username" {
  description = "Cloud SQL データベースの管理者ユーザー名。"
  type        = string
  default     = "dbadmin"

  validation {
    condition     = can(regex("^[a-zA-Z][a-zA-Z0-9_]{0,15}$", var.master_username))
    error_message = "master_username は英字始まり・16文字以内・英数字とアンダースコアのみ使用できます。"
  }
}

variable "master_password_versions" {
  description = "インスタンスごとのパスワードバージョン番号（map）。インクリメントするとパスワードをローテーションし Secret Manager の値も同時に更新する。指定のないインスタンスはバージョン 1 が使われる。Secret 側だけが失敗して不一致になった場合も、番号をもう一段上げて両方を書き直す。"
  type        = map(number)
  default     = {}

  validation {
    condition     = alltrue([for v in values(var.master_password_versions) : v >= 1])
    error_message = "master_password_versions の各値は 1 以上でなければなりません。"
  }

  validation {
    condition     = alltrue([for k in keys(var.master_password_versions) : contains(keys(var.instances), k)])
    error_message = "master_password_versions のキーは instances のキーセット内でなければなりません。"
  }

  validation {
    # キーを消すと lookup のフォールバック 1 に戻り、意図しないローテーションが走る。
    # 一度でも指定したら全インスタンス分を明示させる（空マップ = 全インスタンス版数 1 は許容）。
    condition = length(var.master_password_versions) == 0 || alltrue([
      for k in keys(var.instances) : contains(keys(var.master_password_versions), k)
    ])
    error_message = "master_password_versions を指定する場合は instances の全キーを列挙してください（キーを消すとバージョンが 1 に戻り意図しないローテーションが発生します）。"
  }
}

variable "secret_readers" {
  description = "Secret Manager の管理者パスワード secret に roles/secretmanager.secretAccessor を付与するメンバーリスト。例: [\"serviceAccount:ci@project.iam.gserviceaccount.com\"]。読み手を明示列挙するための受け口で、gcp/test は今は空を渡す（apply SA が読まない根拠は main.tf の secret_readers のコメント）。人間は roles/owner で全 Secret を読める。アプリ（ScalarDB）は IAM 認証を使うため不要。"
  type        = list(string)
  default     = []
}

variable "database_name" {
  description = "Cloud SQL インスタンス上に作成するデータベース名。"
  type        = string
  default     = "infra"
}

variable "deletion_protection" {
  description = "Cloud SQL インスタンスの削除保護。Test 環境は false（使い捨て）、Staging 以降は必ず true を指定すること。"
  type        = bool
  default     = false
}

variable "enable_point_in_time_recovery" {
  description = "ポイントインタイムリカバリ（PITR）を有効化するかどうか。true の場合、transaction_log_retention_days（最大 7 日）分のトランザクションログを保持し、任意の時点へのリストアが可能になる。Staging 以降は true を推奨。"
  type        = bool
  default     = false
}

variable "backup_retention_days" {
  description = "自動バックアップの保持日数（1〜365）。GCP Cloud SQL の許容範囲は 1〜365 日。Test 環境は 7 日（コスト優先）。"
  type        = number
  default     = 7

  validation {
    condition     = var.backup_retention_days >= 1 && var.backup_retention_days <= 365
    error_message = "backup_retention_days は 1〜365 の範囲で指定してください。"
  }
}

variable "backup_start_time" {
  description = "自動バックアップの開始時刻（UTC、HH:MM）。この時刻から 4 時間の窓のどこかで取られる。止めているインスタンスでは走らないため、夜間停止する環境は稼働中の時間帯を渡す。"
  type        = string
  default     = "19:00" # JST 翌 04:00、低トラフィック帯
  nullable    = false

  validation {
    condition     = can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", var.backup_start_time))
    error_message = "backup_start_time は UTC の HH:MM（00:00〜23:59）で指定してください。"
  }
}

variable "maintenance_window_day" {
  description = "メンテナンスウィンドウの曜日（1=月曜〜7=日曜）。デフォルトは月曜（1）。"
  type        = number
  default     = 1
  nullable    = false

  validation {
    condition     = var.maintenance_window_day >= 1 && var.maintenance_window_day <= 7
    error_message = "maintenance_window_day は 1（月）〜7（日）の範囲で指定してください。"
  }
}

variable "maintenance_window_hour" {
  description = "メンテナンスウィンドウの開始時刻（UTC、0〜23）。デフォルトは 19 時 UTC（JST 翌 04:00、低トラフィック帯）。夜間停止している環境では、停止中に来た更新が次の起動で当たるため、稼働時間帯の終わりに置く（曜日は maintenance_window_day と組で 1 つだけ。例: day = 2・hour = 11 = 火曜 11:00 UTC = JST 20:00）。メンテナンスの通知はオプトイン制（既定では送られない）で、プロジェクト単位・オプトインしたアカウント宛て。先にメンテナンスウィンドウの設定が要る。このモジュールの maintenance_window ブロックに通知の項目は無く、Terraform / API での設定可否は公式ドキュメントでは確認していないため、Console で有効にする。出典（2026-11-11 確認）: https://docs.cloud.google.com/sql/docs/postgres/maintenance / https://docs.cloud.google.com/sql/docs/postgres/set-maintenance-window"
  type        = number
  default     = 19
  nullable    = false

  validation {
    condition     = var.maintenance_window_hour >= 0 && var.maintenance_window_hour <= 23
    error_message = "maintenance_window_hour は 0〜23 の範囲で指定してください。"
  }
}

variable "max_connections" {
  description = "PostgreSQL の max_connections 設定値。ScalarDB のデフォルト接続プール設定が未公開のため余裕を持った 200 を設定。負荷テスト後に調整すること。"
  type        = number
  default     = 200

  validation {
    condition     = var.max_connections >= 10 && var.max_connections <= 5000
    error_message = "max_connections は 10〜5000 の範囲で指定してください。"
  }
}

variable "disk_autoresize" {
  description = "ストレージの自動拡張を有効化するかどうか。true の場合、使用量が閾値を超えると自動でディスクを拡張する（縮小は不可）。Test 環境はコスト管理のため false（固定サイズ）、Staging 以降は true を推奨。"
  type        = bool
  default     = false
}

variable "enable_query_insights" {
  description = "Cloud SQL Query Insights を有効化するかどうか。有効化するとクエリのパフォーマンス分析・スロークエリ特定が可能になるが、若干のオーバーヘッドが発生する。Test 環境は false、Staging 以降は true を推奨。"
  type        = bool
  default     = false
}

variable "enable_ssl_enforcement" {
  description = "ssl_mode = ENCRYPTED_ONLY（全接続に SSL 必須）を設定するかどうか。true: SSL 強制（Staging 推奨）、false: SSL 任意（Test 環境）。アプリケーションが SSL 接続していることを事前確認の上 true を設定すること。"
  type        = bool
  default     = false
}

variable "encryption_key_name" {
  description = "Cloud SQL ストレージ暗号化に使用する KMS CryptoKey ID（CMEK）。空文字列の場合は Google マネージドキーを使用。Staging 環境では modules/gcp/kms の cloud_sql_crypto_key_id を指定すること。新規作成時に指定する分は問題ないが、既存インスタンスへの後付けは再作成を伴い同名衝突で失敗する（未解消。main.tf の google_secret_manager_secret_version.db_master 直上コメント (2)(3) を参照）。"
  type        = string
  default     = ""
}
