#!/bin/bash
#
# bootstrap に必要な API を有効化し、反映されるまで待つ。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。

step_main() {
  local enabled missing=()
  # probe で潰さない。取得に失敗すると空文字列になり、全 API が「未有効」と
  # 判定されて判断そのものが無意味になる（認証切れで実際に起きる）。
  if ! enabled="$(gcloud services list --enabled --project="$GCP_PROJECT_ID" --format="value(config.name)")"; then
    die "有効な API の一覧を取得できませんでした（gcloud の認証を確認してください）"
  fi

  local api
  for api in "${BOOTSTRAP_APIS[@]}"; do
    if grep -qx -- "$api" <<<"$enabled"; then
      ok "有効: ${api}"
    else
      log "未有効: ${api}"
      missing+=("$api")
    fi
  done

  if (( ${#missing[@]} > 0 )); then
    run gcloud services enable "${missing[@]}" --project="$GCP_PROJECT_ID"
  fi

  # ------------------------------------------------ 反映待ち
  # 有効化の完了報告と、実際に API が応答するまでには数分のずれがある。
  # 「plan は通ったのに apply の refresh で 403」がここを飛ばすと起きる。
  #
  # gcloud の既定の課金先ではなく --billing-project で対象プロジェクトを
  # consumer に固定する。Terraform と同じ経路で確認しないと意味がない。
  wait_until "Cloud Resource Manager API の反映" 300 15 \
    gcloud projects get-iam-policy "$GCP_PROJECT_ID" \
    --billing-project="$GCP_PROJECT_ID" --format="value(bindings.role)" || return 1

  wait_until "IAM API の反映" 300 15 \
    gcloud iam service-accounts list --project="$GCP_PROJECT_ID" \
    --billing-project="$GCP_PROJECT_ID" --format="value(email)" || return 1

  hr
  ok "enable-apis 完了。bootstrap-global に進めます"
}
