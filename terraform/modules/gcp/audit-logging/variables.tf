variable "project_id" {
  description = "GCP プロジェクト ID。データアクセスログを有効にするプロジェクトと、Sink を置くプロジェクトは同じ。"
  type        = string
}

variable "bucket_name" {
  description = "データアクセスログの送り先の GCS バケット名（modules/gcp/storage の audit_logs_bucket_name）。バケットは呼び出し側で作る。"
  type        = string

  validation {
    condition     = length(var.bucket_name) > 0
    error_message = "bucket_name が空です。modules/gcp/storage の enable_audit_logs_bucket = true にして、audit_logs_bucket_name を渡してください。"
  }
}

variable "bucket_id" {
  description = "バケットの id（modules/gcp/storage の audit_logs_bucket_id）。値は使わず、バケットが置き換わったときに Sink の書き込み権限を付け直す引き金にだけ使う。"
  type        = string
}

variable "sink_name" {
  description = "Log Sink の名前。"
  type        = string
  default     = "audit-data-access-to-gcs"
}

variable "services" {
  description = <<-EOT
    データアクセスログを有効にするサービス（audit config に書く名前）。Sink もこのサービスの記録だけを送る（BigQuery のように既定で出るサービスを入れない）。
    名前は API を有効にするときの名前と違うことがある。Cloud SQL は cloudsql.googleapis.com（sqladmin.googleapis.com は 400 で拒否される）。
    iamcredentials.googleapis.com（なりすまし: GenerateAccessToken など）は単独では有効にできず、iam.googleapis.com を有効にすると一緒に残る
    （記録のサービス名は iamcredentials のまま。Sink の filter には iam を入れたときに自動で足す）。
    1 日の量はサービスごとに大きく違う（KMS は Vault の自動 unseal、Cloud SQL・GCS は読み書きの回数で増える）。増やす前に量を測ること。
  EOT
  type        = set(string)
  default = [
    "iam.googleapis.com",
    "cloudkms.googleapis.com",
    "cloudsql.googleapis.com",
    "storage.googleapis.com",
  ]

  # どちらも apply の途中で 400（does not support service level configuration）になり、plan では分からない。
  validation {
    condition     = !contains(var.services, "sqladmin.googleapis.com") && !contains(var.services, "iamcredentials.googleapis.com")
    error_message = "sqladmin.googleapis.com は cloudsql.googleapis.com に、iamcredentials.googleapis.com は iam.googleapis.com に置き換えてください（audit config はこの名前を受け付けません）。"
  }
}

variable "log_types" {
  description = "有効にするログの種類。ADMIN_READ（設定の読み取り）・DATA_READ・DATA_WRITE。"
  type        = set(string)
  default     = ["ADMIN_READ", "DATA_READ", "DATA_WRITE"]

  validation {
    condition     = alltrue([for t in var.log_types : contains(["ADMIN_READ", "DATA_READ", "DATA_WRITE"], t)])
    error_message = "log_types は ADMIN_READ・DATA_READ・DATA_WRITE のいずれかです。"
  }
}
