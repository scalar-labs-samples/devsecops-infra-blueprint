# ============================================================
# Analytics Metering
# ============================================================

output "analytics_metering_bucket_name" {
  description = "Analytics Metering GCS バケット名"
  value       = google_storage_bucket.analytics_metering.name
}

output "analytics_metering_bucket_url" {
  description = "Analytics Metering GCS バケット URL（gs://...）。ScalarDB Analytics の設定に使用。"
  value       = google_storage_bucket.analytics_metering.url
}

# ============================================================
# VPC Flow Logs
# ============================================================

output "vpc_flow_logs_bucket_name" {
  description = "VPC Flow Logs GCS バケット名。Log Sink の destination に使用。enable_vpc_flow_logs_bucket = false の場合は空文字列。"
  value       = var.enable_vpc_flow_logs_bucket ? google_storage_bucket.vpc_flow_logs[0].name : ""
}

# ============================================================
# Cloud Audit Logs
# ============================================================

output "audit_logs_bucket_name" {
  description = "Cloud Audit Logs GCS バケット名。Log Sink の destination に使用。enable_audit_logs_bucket = false の場合は空文字列。"
  value       = var.enable_audit_logs_bucket ? google_storage_bucket.audit_logs[0].name : ""
}

output "audit_logs_bucket_id" {
  description = "Cloud Audit Logs GCS バケットの id。バケットが置き換わったときに、Sink の書き込み権限を付け直す引き金に使う（値そのものは名前と同じ）。enable_audit_logs_bucket = false の場合は空文字列。"
  value       = var.enable_audit_logs_bucket ? google_storage_bucket.audit_logs[0].id : ""
}

# ============================================================
# Velero
# ============================================================

output "velero_bucket_name" {
  description = "Velero バックアップ GCS バケット名。Velero の BackupStorageLocation に設定すること。enable_velero_bucket = false の場合は空文字列。"
  value       = var.enable_velero_bucket ? google_storage_bucket.velero[0].name : ""
}

output "velero_bucket_url" {
  description = "Velero バックアップ GCS バケット URL（gs://...）。enable_velero_bucket = false の場合は空文字列。"
  value       = var.enable_velero_bucket ? google_storage_bucket.velero[0].url : ""
}

# ============================================================
# Loki / Tempo
# ============================================================

output "loki_bucket_name" {
  description = "Loki ログ GCS バケット名。Loki の storage_config に設定すること。enable_loki_bucket = false の場合は空文字列。"
  value       = var.enable_loki_bucket ? google_storage_bucket.loki[0].name : ""
}

output "tempo_bucket_name" {
  description = "Tempo トレース GCS バケット名。Tempo の storage に設定すること。enable_tempo_bucket = false の場合は空文字列。"
  value       = var.enable_tempo_bucket ? google_storage_bucket.tempo[0].name : ""
}
