output "eso_role_name" {
  description = "ESO 用 Vault role 名"
  value       = var.enabled ? vault_kubernetes_auth_backend_role.eso[0].role_name : null
}

output "kubernetes_auth_backend_path" {
  description = "Kubernetes auth method の mount path。SecretStore の auth.kubernetes.mountPath に渡す。"
  value       = var.enabled ? vault_auth_backend.kubernetes[0].path : null
}

output "gitlab_ci_policy_name" {
  description = "CI（apply）用ポリシー名。modules/{cloud}/vault-auth の gitlab_ci role の token_policies に渡す。"
  value       = var.enabled ? vault_policy.gitlab_ci[0].name : null
}

output "gitlab_ci_plan_policy_name" {
  description = "CI（plan/refresh 専用・読み取りのみ）用ポリシー名。var.enable_plan_policy = true の場合のみ作成される。modules/{cloud}/vault-auth の gitlab_ci_plan 相当 role の token_policies に渡す。"
  value       = var.enabled && var.enable_plan_policy ? vault_policy.gitlab_ci_plan[0].name : null
}

output "operator_policy_name" {
  description = "踏み台（operator）用ポリシー名。modules/{cloud}/vault-auth の operator role の token_policies に渡す。"
  value       = var.enabled ? vault_policy.operator[0].name : null
}
