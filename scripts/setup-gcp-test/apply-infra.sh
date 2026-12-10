#!/bin/bash
#
# $TF_INFRA_DIR（環境 root の infra 層）を apply する。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。

# destroy で鍵の版は DESTROY_SCHEDULED になる。google_kms_crypto_key は版を管理しないため、
# import した鍵に使える版が無くても apply は成功し、Vault の unseal だけが後で落ちる。
# 鍵がまだ無い（更地）なら apply が版ごと作るので見ない。読めなければ止める。
assert_unseal_key_usable() {
  local ring="$1" key="$2" state rc=0
  state="$(describe_value kms keys describe "$key" --keyring="$ring" --location="$GCP_REGION" \
    --project="$GCP_PROJECT_ID" --format='value(primary.state)')" || rc=$?
  (( rc == 4 )) && return 0
  (( rc == 0 )) || die "Vault unseal 鍵 ${key} を読めませんでした。primary 版が使えるかは確かめられていません（gcloud の認証と cloudkms の権限を確認してください）"
  if [[ "$state" == "ENABLED" ]]; then
    ok "Vault unseal 鍵 ${key} の primary 版は ENABLED"
    return 0
  fi
  # 戻せるのは DESTROY_SCHEDULED（restore）と DISABLED（enable）だけ。DESTROYED や primary 無しなど
  # それ以外は戻せないので新しい版を primary にする（primary が DESTROYED のときの出力は未実測のため、
  # DESTROYED と空を分けず同じ案内にする）。Vault のデータは作ったときの版で包まれているので、
  # データが残る再開の経路では新しい版では読めない。戻せる版は戻す。
  case "$state" in
    DESTROY_SCHEDULED|DISABLED)
      die "Vault unseal 鍵 ${key} の primary 版が ${state} です。破棄予定の間なら戻せます:
       gcloud kms keys versions list --key=${key} --keyring=${ring} --location=${GCP_REGION} --project=${GCP_PROJECT_ID}
       gcloud kms keys versions restore <版> --key=${key} --keyring=${ring} --location=${GCP_REGION} --project=${GCP_PROJECT_ID}
       gcloud kms keys versions enable <版> --key=${key} --keyring=${ring} --location=${GCP_REGION} --project=${GCP_PROJECT_ID}
       （restore だけでは DISABLED のまま。enable まで要る）" ;;
    *)
      die "Vault unseal 鍵 ${key} の primary 版が ${state:-（無し）} です。戻せないので、新しい版を primary にしてから再実行してください:
       gcloud kms keys versions create --key=${key} --keyring=${ring} --location=${GCP_REGION} --project=${GCP_PROJECT_ID} --primary
       （前の Vault のデータが残っていても、そのデータはもう unseal できない。Vault は作り直しになる）" ;;
  esac
}

# 削除済みのカスタムロールも describe は成功し、value(deleted) が True を返す（生きていれば空。
# 使い捨ての ID で作って消して実測）。取り込んでも削除済みのままで apply が落ちるうえ、
# 同じ ID では 44 日間作り直せない。undelete が効くのは削除から 7 日まで
# （https://docs.cloud.google.com/iam/docs/creating-custom-roles）。無い（更地）なら apply が作る。読めなければ止める。
assert_role_not_deleted() {
  local role_id="$1" deleted rc=0
  deleted="$(describe_value iam roles describe "$role_id" --project="$GCP_PROJECT_ID" --format='value(deleted)')" || rc=$?
  (( rc == 4 )) && return 0
  (( rc == 0 )) || die "カスタムロール ${role_id} を読めませんでした。削除済みかは確かめられていません（gcloud の認証と iam の権限を確認してください）"
  [[ "$deleted" == "True" ]] \
    && die "カスタムロール ${role_id} が削除済みです。gcloud iam roles undelete ${role_id} --project=${GCP_PROJECT_ID} で戻してから再実行してください
       （undelete が効くのは削除から 7 日まで。過ぎていたら同じ ID は最長 44 日作れないので、role_id を変える。
        terraform/environments/gcp/test/infra/main.tf とこのスクリプトの両方。一致は spec が照合する）"
  return 0
}

# plan SA で保存しない plan を取り、成功だけを見る。-out を付けない（apply に使わない）。
# read_token = false は子プロセスの環境にだけ渡す（シェルに残さない）。
# この確認が見るのは Secret の読み取り以外の権限だけ。plan SA が Slack トークンの Secret を読めないことは
# read_token = false で避けているので、確認が通っても、main の plan(refresh) SA が読めるかは分からない。
# setup の apply には、手元で false を渡す経路を止める guard が無い（CI の apply ジョブにはある。README「監査ログのアラート」）。
plan_role_check() {
  local dir="$1"
  log "plan 用ロールの確認（plan SA: ${CI_PLAN_SA}、保存しない plan、トークンは読まない）"
  ( export TF_VAR_audit_log_alerts_read_token=false
    tf_as "$CI_PLAN_SA" -chdir="$dir" plan -input=false -lock=false )
}

step_main() {
  # 手で export した TF_HTTP_* を持ち込ませない。層を跨いだ直後に
  # 前の層の state を指したまま plan を撃つと、config は infra・state は global という
  # 組み合わせになり、plan に「CI 用 SA と WIF Pool を消して infra を全部作る」が出る
  # （実際に発生。apply していれば CI 認証が消えていた）。
  tf_http_env "$TF_STATE_INFRA"

  # API の反映は事前に確認できる（IAM の反映は確認手段が無く、待ちたい対象を
  # 同じ apply が作るため事前確認は原理的に不可能。そちらは retry_transient で受ける）。
  ensure_apis_enabled "$TF_INFRA_DIR" || return 1

  run terraform -chdir="$TF_INFRA_DIR" init -input=false -reconfigure || return 1

  # GCP は KMS keyring を削除できないため、destroy 後も実体が残る。
  # state が空の状態で apply すると `already exists` で落ちるので先に取り込む。
  # 名前は modules/gcp/kms の local.name_prefix（my-infra-<環境>）に合わせる。
  local kms_prefix="my-infra-${GCP_ENVIRONMENT}"
  local kms_ring="projects/${GCP_PROJECT_ID}/locations/${GCP_REGION}/keyRings/${kms_prefix}-keyring"

  tf_import_if_missing "$TF_INFRA_DIR" "module.kms.google_kms_key_ring.main" "$kms_ring" \
    gcloud kms keyrings describe "${kms_prefix}-keyring" \
      --location="$GCP_REGION" --project="$GCP_PROJECT_ID" || return 1

  # 鍵は modules/gcp/kms の for_each 側にある。test は environment == "test" なので
  # 常に ephemeral（削除保護なし）に入る。鍵を増やすときはここに import も足すこと
  # ―― CryptoKey も削除できないため、keyring と同じく再構築で必ず `already exists` になる。
  # 一致は scripts/tests/setup-gcp-test.spec.sh の「10. import アドレスとモジュールの一致」が見る。
  local unseal_address='module.kms.google_kms_crypto_key.ephemeral["vault-unseal"]'

  tf_import_if_missing "$TF_INFRA_DIR" "$unseal_address" \
    "${kms_ring}/cryptoKeys/${kms_prefix}-key-vault-unseal" \
    --moved-from "module.kms.google_kms_crypto_key.vault_unseal" \
    gcloud kms keys describe "${kms_prefix}-key-vault-unseal" \
      --keyring="${kms_prefix}-keyring" --location="$GCP_REGION" --project="$GCP_PROJECT_ID" || return 1
  assert_unseal_key_usable "${kms_prefix}-keyring" "${kms_prefix}-key-vault-unseal" || return 1

  # prevent_destroy を付けたものは、建て直しのときは state から外して残す。
  # 残したまま state に無いと apply が `already exists` で落ちるので、KMS と同じく取り込む。
  # 対象の一覧は scripts/tests/setup-gcp-test.spec.sh の「10. import アドレスとモジュールの一致」が見る。
  local zone="my-infra-${GCP_ENVIRONMENT}-kong"
  tf_import_if_missing "$TF_INFRA_DIR" "google_dns_managed_zone.kong" \
    "projects/${GCP_PROJECT_ID}/managedZones/${zone}" \
    gcloud dns managed-zones describe "$zone" --project="$GCP_PROJECT_ID" || return 1

  local role_id="infraVaultUnsealKeyGetter"
  assert_role_not_deleted "$role_id" || return 1
  tf_import_if_missing "$TF_INFRA_DIR" "google_project_iam_custom_role.vault_unseal_key_getter" \
    "projects/${GCP_PROJECT_ID}/roles/${role_id}" \
    gcloud iam roles describe "$role_id" --project="$GCP_PROJECT_ID" || return 1

  # 保存しない確認用の plan を plan SA で 1 回取り、plan 用 read-only ロールが足りているかを見る
  # トークンの読み取りは read_token = false で止める（plan SA は Secret を読めない）。保存しない plan なので、目印の値が通知チャネルに送られることはない。
  retry_transient "gcp/${GCP_ENVIRONMENT}/infra plan 用ロールの確認" 3 \
    plan_role_check "$TF_INFRA_DIR" || {
      err "plan 用ロールの確認で失敗しました。plan SA の read-only ロール（global/gcp の ci_plan_permissions）が足りているかを確認してください"
      return 1
    }

  # 本番の plan は apply SA で取る。plan SA（全ブランチから使える）は監査ログのアラートの Slack トークンの
  # Secret を読めず（読めるのは main 限定の plan(refresh) SA だけで、人はその SA になれない）、
  # audit_log_alerts.enabled = true だと plan の ephemeral の読み取りで落ちる。plan の読み取りに
  # read_token = false を渡す手は使えない（保存した plan を apply するので、目印の値が通知チャネルに送られる）。
  # API 有効化と IAM 付与の反映待ちで初回だけ落ちることがある（IAP / actAs /
  # svc.id.goog はいずれも 実際に踏んだ）。既知の文言に限って再試行する。
  retry_transient "gcp/${GCP_ENVIRONMENT}/infra" 3 \
    tf_plan_and_apply "$TF_INFRA_DIR" "gcp/${GCP_ENVIRONMENT}/infra" "$CI_APPLY_SA" "$CI_APPLY_SA" || return 1

  hr
  ok "apply-infra 完了。delegate-dns に進めます"
}
