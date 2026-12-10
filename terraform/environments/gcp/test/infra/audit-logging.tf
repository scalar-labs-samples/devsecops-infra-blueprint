# ============================================================
# データアクセスログと GCS への Sink
# ============================================================
# 中身は modules/gcp/audit-logging（GCP staging の第 1 段で同じモジュールを呼ぶ予定。まだ呼んでいない）。
# 送り先は modules/gcp/storage の audit_logs バケット（90 日で NEARLINE、400 日で削除。test は Google 管理鍵）。
# 所有者: Terraform（この層の state）。
#
# 通知（L-1〜L-5）は audit-log-alerts.tf。VPC フローログは flow-logs.tf（こちらは Cloud Logging の 90 日バケット）。

module "audit_logging" {
  source = "../../../../modules/gcp/audit-logging"

  project_id  = var.project_id
  bucket_name = module.storage.audit_logs_bucket_name
  bucket_id   = module.storage.audit_logs_bucket_id

  # 既定に任せず明示する。量が大きいのは storage（読み書きの回数）と cloudkms（Vault の自動 unseal）。
  # _Default にも同じログが 30 日残り、課金は二重になる。1 日の量は apply 後に測る。
  # audit config の名前で書く（Cloud SQL は cloudsql。なりすましの iamcredentials は iam に含まれ、filter にはモジュールが足す）。
  services  = ["iam.googleapis.com", "cloudkms.googleapis.com", "cloudsql.googleapis.com", "storage.googleapis.com"]
  log_types = ["ADMIN_READ", "DATA_READ", "DATA_WRITE"]

  depends_on = [google_project_service.required]
}
