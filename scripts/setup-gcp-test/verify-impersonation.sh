#!/bin/bash
#
# CI 用 SA を impersonate できることを確認する。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。

step_main() {
  # 以降の層は CI と同じ ID（apply SA）で流す。owner のまま流すと
  # ci_apply_sa_roles の過不足に気づけず、CI に載せた瞬間に落ちる。
  #
  # roles/owner は iam.serviceAccounts.getAccessToken を含まないため、
  # owner を持っていても impersonate はできない。global/gcp の
  # terraform_operators / terraform_appliers に自分が入っている必要がある。
  local sa
  for sa in "$CI_PLAN_SA" "$CI_APPLY_SA"; do
    wait_until "${sa} の impersonate" 300 15 \
      gcloud auth print-access-token --impersonate-service-account="$sa" || {
        err "impersonate できません"
        # 握り潰すと案内のパスが空になり「 の terraform_operators」と出る。
        local tfvars
        tfvars="$(gcp_tfvars_path "$TF_GLOBAL_DIR")" || return 1
        err "${tfvars#"${REPO_ROOT}/"} の terraform_operators / terraform_appliers に"
        err "自分のアカウントが入っているか確認してください（roles/owner では代替できません）"
        return 1
      }
  done

  hr
  ok "verify-impersonation 完了。bootstrap-runner-token に進めます"

  # 以降のステップは tf_as が env で1コマンドずつ渡すため、実行 ID の設定は不要。
  # export すると層を跨いだときに取り違えるため、案内もしない。
  # 手で terraform を叩く場合だけ env で1コマンドに閉じて渡すこと。
  log "実行 ID はステップ側が層ごとに切り替えます（export は不要）"
  log "手で叩く場合: env GOOGLE_IMPERSONATE_SERVICE_ACCOUNT=<SA> terraform ..."
}
