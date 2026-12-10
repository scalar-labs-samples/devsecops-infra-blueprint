#!/bin/bash
#
# terraform/global/gcp を apply する（WIF Pool・CI 用 SA・人間向け IAM）。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。

step_main() {
  # global 層は CI から apply しない。apply SA が projectIamAdmin を持つため、
  # CI から人間向け IAM を書けるようにすると CI が自分に権限を足せる経路ができる。
  # ここは owner のローカル実行専任とし、impersonate もしない。
  log "global/gcp をローカル（owner）で apply します。impersonate はしません"

  tf_http_env "$TF_STATE_GLOBAL"

  # -reconfigure は infra 側の init と揃える。
  #
  # backend "http" {} は空ブロックで、向き先は TF_HTTP_* 環境変数だけで与えている。
  # terraform の backend 変更検知は「設定ブロック + -backend-config」から作ったハッシュを
  # .terraform/terraform.tfstate の保存値と比べる仕組みで、環境変数由来の値は比較対象に
  # 入らない。したがって state 名を変えても Backend configuration changed は出ず、
  # 新しい address を黙って掴む（v1.14.8 で実測）。-migrate-state も同じ理由で無視される。
  # state の移し替えは init では起きない。移行は -backend-config で移行先を明示する
  # 手順に従うこと。
  #
  # -reconfigure 自体は残す。過去に -backend-config 付きで init した作業ディレクトリには
  # 非 null の設定が保存されており、それを捨てて環境変数の向き先に戻す働きがある。
  run terraform -chdir="$TF_GLOBAL_DIR" init -input=false -reconfigure || return 1

  # terraform.tfvars を置いていないため -var-file を必ず渡す。
  # ここを空のまま呼ぶと project_id 等に default が無い変数で plan がエラーになり、
  # 「値を渡し忘れたまま別環境へ apply する」経路そのものが構造的に塞がれる。
  # state 名は envs/ のファイル名から来る（config.sh の TF_STATE_GLOBAL）。
  # 中身の project_id が重複していると、別名の state が同じ project を管理対象にする。
  assert_env_tfvars_projects_unique "${TF_GLOBAL_DIR}/envs" || return 1

  # この root は CI から apply されずドリフト検出が無い。消すと元に戻せない
  # リソースが prevent_destroy 無しで足されていないかを apply の手前で見る。
  assert_global_prevent_destroy_covered "${TF_GLOBAL_DIR}/main.tf" || return 1

  local tfvars
  tfvars="$(gcp_tfvars_path "$TF_GLOBAL_DIR")" || return 1
  tf_plan_and_apply "$TF_GLOBAL_DIR" "global/gcp" "" "" "$tfvars" || return 1

  hr
  ok "bootstrap-global 完了。verify-impersonation に進めます"
}
