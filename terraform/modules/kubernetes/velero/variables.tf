variable "enabled" {
  description = "Velero のインストールを有効にするか"
  type        = bool
  default     = false
}

variable "chart_version" {
  description = "Velero Helm chart のバージョン"
  type        = string

  validation {
    condition     = !var.enabled || var.chart_version != ""
    error_message = "enabled = true の場合は chart_version を指定してください。terraform.tfvars の helm_charts.velero.version を確認してください。"
  }
}

variable "namespace" {
  description = "Velero をデプロイする Kubernetes Namespace"
  type        = string
  default     = "velero"
}

variable "service_account_annotations" {
  description = "Velero ServiceAccount に付与するアノテーション。クラウドプロバイダーの Workload Identity 設定に使用（例: AWS IRSA, Azure Workload Identity）。"
  type        = map(string)
  default     = {}
}

variable "schedule" {
  description = "Velero バックアップスケジュール（cron 形式）。デフォルトは毎日 1:00 UTC。"
  type        = string
  default     = "0 1 * * *"
}

variable "ttl" {
  description = "バックアップの保持期間（例: 168h0m0s = 7日、336h0m0s = 14日）"
  type        = string
  default     = "168h0m0s"
}

variable "plugin_version" {
  description = "Velero のオブジェクトストア プラグインのバージョン。object_storage.backend に応じて velero-plugin-for-aws / velero-plugin-for-gcp のどちらかに使われる。Velero 本体と互換性のあるバージョンを指定すること（例: v1.14.x は Velero v1.18.x 対応）。プラグインは提供元ごとにイメージが分かれるため、backend を変える際は対象イメージに当該タグが存在することを確認すること"
  type        = string
  default     = "v1.14.1"
}

variable "extra_values_files" {
  description = "環境固有の Helm values ファイルパスのリスト。基本値の上に重ねて適用される。"
  type        = list(string)
  default     = []
}

variable "csi_snapshot_driver" {
  description = "VolumeSnapshotClass が使用する CSI driver 名（例: AWSは ebs.csi.aws.com）。呼び出し元で指定する。"
  type        = string
}

variable "kubeconfig_path" {
  description = "VolumeSnapshotClassのkubectl applyに使用するkubeconfigファイルのパス。呼び出し元で生成して渡す。"
  type        = string
}

variable "object_storage" {
  description = "バックアップの保存先。呼び出し元が platform.object_storage.backend + buckets[\"velero\"] からそのまま組み立てて渡す（素通し）。"

  type = object({
    backend = string      # "s3" | "gcs"
    name    = string      # バケット名
    config  = map(string) # backend が要求するキーのみ（s3: region / gcs: project + service_account）
  })

  validation {
    condition     = contains(["s3", "gcs"], var.object_storage.backend)
    error_message = "object_storage.backend は 's3' または 'gcs' を指定してください。azure は values-storage-azure.yaml の作成後に追加します（Azure の Velero Blob バックアップ設計が未了のため）。"
  }

  # gcs は BackupStorageLocation の config.serviceAccount が必須。キーごと無ければ
  # templatefile が未定義参照で落ちるが、空文字はレンダリングを通ってしまい、実行時に
  # BSL が Unavailable になるまで表に出ないため、ここで弾く。
  validation {
    condition     = var.object_storage.backend != "gcs" || try(length(var.object_storage.config["service_account"]) > 0, false)
    error_message = "object_storage.backend = \"gcs\" のときは config に service_account（Velero GSA のメールアドレス）を空でない値で含めてください。"
  }

  validation {
    condition     = var.object_storage.name != ""
    error_message = "object_storage.name は空文字を指定できません。platform.object_storage.buckets[\"velero\"].name を渡してください。"
  }

  validation {
    condition     = alltrue([for v in values(var.object_storage.config) : v != ""])
    error_message = "object_storage.config に空文字の値を含めることはできません。"
  }
}

variable "pod_labels" {
  description = "Pod に付けるラベル（Kyverno require-labels の team / env）。app はモジュールが付ける。"
  type        = map(string)
  default     = {}
}
