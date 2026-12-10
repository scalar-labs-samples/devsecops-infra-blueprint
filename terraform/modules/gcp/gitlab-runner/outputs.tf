# ============================================================
# GCE VM
# ============================================================

output "instance_name" {
  description = "GitLab Runner VM 名"
  value       = google_compute_instance.gitlab_runner.name
}

output "instance_zone" {
  description = "GitLab Runner VM のゾーン"
  value       = google_compute_instance.gitlab_runner.zone
}

# ============================================================
# Service Account
# ============================================================

output "service_account_email" {
  description = "GitLab Runner SA のメールアドレス（WIF 経由の Terraform 操作権限付与時に使用）"
  value       = google_service_account.gitlab_runner.email
}

# ============================================================
# Secret Manager
# ============================================================

output "runner_token_secret_id" {
  description = "Runner トークンを保管した Secret Manager シークレット ID"
  value       = google_secret_manager_secret.runner_token.secret_id
}
