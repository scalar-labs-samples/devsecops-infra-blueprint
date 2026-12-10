output "workload_identity_pool_name" {
  description = "WIF Pool のリソース名。Pool Provider の参照に使用。"
  value       = google_iam_workload_identity_pool.gitlab.name
}

output "workload_identity_provider_name" {
  description = "WIF Provider のリソース名。.gitlab-ci.yml の GOOGLE_WORKLOAD_IDENTITY_PROVIDER に設定する。"
  value       = google_iam_workload_identity_pool_provider.gitlab.name
}

output "ci_plan_service_account_email" {
  description = "plan 用 SA のメールアドレス。GitLab CI/CD 変数の GOOGLE_PLAN_SERVICE_ACCOUNT に設定する。"
  value       = google_service_account.ci_plan.email
}

output "ci_plan_refresh_service_account_email" {
  description = "refresh を伴う plan 用 SA のメールアドレス。GitLab CI/CD 変数の GOOGLE_PLAN_REFRESH_SERVICE_ACCOUNT に設定する。"
  value       = google_service_account.ci_plan_refresh.email
}

output "ci_apply_service_account_email" {
  description = "apply 用 SA のメールアドレス。GitLab CI/CD 変数の GOOGLE_APPLY_SERVICE_ACCOUNT に設定する。"
  value       = google_service_account.ci_apply.email
}
