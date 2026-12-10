# ============================================================
# GCP Auth Method
# ============================================================
# modules/vault から で切り出し。gitlab_ci / gitlab_ci_plan / operator の
# token_policies は modules/vault の出力（gitlab_ci_policy_name / gitlab_ci_plan_policy_name /
# operator_policy_name）を参照することで、ポリシー本体を書き換えても値の参照による
# 暗黙依存で整合が保たれる。
#
# vault_gcp_auth_backend は AWS の vault_aws_auth_backend_client と異なり、
# マウント（enable）と config 書き込みを兼ねるリソースのため vault_auth_backend との併用不可（二重マウントエラー）。
# Vault が GKE 上で Workload Identity を使用して GCP IAM API を呼び出すため credentials は省略（ADC）。
#
# 【前提 IAM 権限】Vault サーバー側 GSA に以下が必要:
#   - iam.serviceAccounts.get
#   - iam.serviceAccountKeys.get
# クライアント側（gitlab-runner / bastion の SA）は自 SA に対する
#   roles/iam.serviceAccountTokenCreator（self-binding）が必要。
# 権限付与は environments/gcp/*/infra の Workload Identity 設定で行うこと。
resource "vault_gcp_auth_backend" "gcp" {
  count = var.enabled ? 1 : 0
  path  = "gcp"
}

resource "vault_gcp_auth_backend_role" "gitlab_ci" {
  count   = var.enabled ? 1 : 0
  backend = vault_gcp_auth_backend.gcp[0].path

  role                   = "gitlab-ci-${var.environment}"
  type                   = "iam"
  bound_projects         = [var.project_id]
  bound_service_accounts = [var.gitlab_runner_apply_service_account]
  token_policies         = [var.gitlab_ci_policy_name]
  token_ttl              = 3600
  token_max_ttl          = 3600
}

# plan(refresh) 専用 role。write policy を持つ上の gitlab_ci role とは bound_service_accounts を
# 完全に分ける。role 名は vault-login-jwt.sh の aud（https://vault/<role>）と後方一致で
# 照合されるため、ここを変えるとスクリプト側も変える必要がある。人間への指示ではなく
# setup-gcp-test.spec.sh が両者を突き合わせるので、片方だけ変えると spec が落ちる。
resource "vault_gcp_auth_backend_role" "gitlab_ci_plan" {
  count   = var.enabled ? 1 : 0
  backend = vault_gcp_auth_backend.gcp[0].path

  role                   = "gitlab-ci-plan-${var.environment}"
  type                   = "iam"
  bound_projects         = [var.project_id]
  bound_service_accounts = [var.gitlab_runner_plan_refresh_service_account]
  token_policies         = [var.gitlab_ci_plan_policy_name]
  token_ttl              = 3600
  token_max_ttl          = 3600
}

resource "vault_gcp_auth_backend_role" "operator" {
  count   = var.enabled ? 1 : 0
  backend = vault_gcp_auth_backend.gcp[0].path

  role                   = "operator-${var.environment}"
  type                   = "iam"
  bound_projects         = [var.project_id]
  bound_service_accounts = [var.bastion_service_account]
  token_policies         = [var.operator_policy_name]
  token_ttl              = 3600
  token_max_ttl          = 14400

  # bastion での `vault login -method=gcp` は service_account/credentials を明示しないため
  # GCE メタデータの identity token（有効期限固定1時間）にフォールバックする。jwt_exp では
  # 短縮できないため、Vault が許容する上限の 3600 秒に role 側を合わせる（既定900秒だと必ず拒否される）。
  max_jwt_exp = 3600
}
