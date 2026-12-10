# ============================================================
# 監査ログのログベースアラート 6 本（L-1〜L-5 と通知の送信失敗 N-1）と Slack の通知チャネル
# ============================================================
# 中身は modules/gcp/audit-log-alerts（GCP staging の第 1 段でも同じモジュールを呼ぶ）。
# 所有者: Terraform（この層の state）。Slack トークンの値だけは手で Secret Manager に登録する。
#
# ⚠️ enabled = true の apply は、Secret に slack_token_secret_version の版が無いと ephemeral の読み取りで落ちる。
#    Secret はこの層が作るので、destroy すると版ごと消える。作り直しでは setup-gcp-test.sh の bootstrap-alert-token が
#    Secret の入れ物だけを先に作り、apply-infra の前に版を登録する。
#
# ⚠️ CI の apply 用 SA に monitoring.*（global/gcp の ci_apply_permissions）が要る。無いと通知チャネル・ポリシーの
#    作成で terraform_gcp_infra_apply が 403 で落ちる。global を作り直したときも global を先に apply すること。

module "audit_log_alerts" {
  source = "../../../../modules/gcp/audit-log-alerts"

  project_id                 = var.project_id
  environment                = local.environment
  enable_alerts              = var.audit_log_alerts.enabled
  slack_channel_name         = var.audit_log_alerts.slack_channel_name
  slack_token_secret_version = var.audit_log_alerts.slack_token_secret_version

  failure_email = var.audit_log_alerts.failure_email

  # MR の plan（全ブランチから使える plan 用 SA）には Slack のトークンを読ませない。.gitlab-ci.yml の
  # terraform_gcp_infra_plan が MR では TF_VAR_audit_log_alerts_read_token=false を渡す。
  # main の plan（main からしか impersonate できない plan(refresh) SA）・apply・手元は既定（true）で読む。
  # 前例: Vault の plan role は main 限定の plan_refresh にだけ束ねている（global/gcp/main.tf の ci_plan_refresh のコメント「全ブランチから impersonate できる ci_plan には持たせない」）。
  read_token = var.audit_log_alerts_read_token

  # main の plan でトークンの読み取り（版の有無・権限）を apply より前に確かめるため、plan(refresh) SA に
  # この Secret 1 本だけを読ませる。全ブランチから使える ci_plan_sa_email は渡さない。
  # apply 用 SA にも読ませる（admin を持たず、apply の ephemeral の読み取りはこの付与で通る）。
  # global/gcp より先に、この付与を main から apply しておく（global/gcp の ci_apply_permissions）。
  # 更地の再構築で Secret を -target で先に作る経路は、token_reader も -target に入れる（bootstrap-alert-token.sh）。
  token_reader_members = [
    "serviceAccount:${local.ci_plan_refresh_sa_email}",
    "serviceAccount:${local.ci_apply_sa_email}",
  ]

  depends_on = [google_project_service.required]
}
