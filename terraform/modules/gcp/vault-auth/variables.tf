variable "enabled" {
  description = "GCP Auth Method（vault_gcp_auth_backend 等）を作成するか。Vault 本体が起動・初期化済みの場合のみ true にすること。"
  type        = bool
}

variable "environment" {
  description = "環境名（例: staging, test）。role 名を環境単位に区別するために使用する。"
  type        = string
}

variable "gitlab_ci_policy_name" {
  description = "CI（apply）用ポリシー名。module.vault.gitlab_ci_policy_name を渡す。"
  type        = string
  # module.vault は var.enabled = false のとき null を返す。null が渡ると
  # token_policies = [null] のまま plan を通ってしまうため、ここで弾く。
  nullable = false
}

variable "gitlab_ci_plan_policy_name" {
  description = "CI（plan/refresh 専用・読み取りのみ）用ポリシー名。module.vault.gitlab_ci_plan_policy_name を渡す（module.vault 側で enable_plan_policy = true が必要）。"
  type        = string
  # module.vault は var.enable_plan_policy = false（渡し忘れ含む）のとき null を返す。
  # token_policies = [null] のまま plan を通すと の分離が無言で崩れるため弾く。
  nullable = false
}

variable "operator_policy_name" {
  description = "踏み台（operator）用ポリシー名。module.vault.operator_policy_name を渡す。"
  type        = string
  nullable    = false
}

variable "project_id" {
  description = "GCP プロジェクト ID。"
  type        = string
}

variable "gitlab_runner_plan_refresh_service_account" {
  description = "plan(refresh) 専用 CI SA のメールアドレス。全ブランチから impersonate できる MR 用 plan SA は含めない。"
  type        = string
}

variable "gitlab_runner_apply_service_account" {
  description = "apply 用 CI SA のメールアドレス。"
  type        = string
}

variable "bastion_service_account" {
  description = "踏み台の GCP サービスアカウントのメールアドレス。"
  type        = string
}
