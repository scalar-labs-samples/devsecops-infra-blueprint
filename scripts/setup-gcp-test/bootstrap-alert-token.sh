#!/bin/bash
#
# 監査ログのアラート（modules/gcp/audit-log-alerts）の Slack トークンを
# Secret Manager に登録する。オーケストレータがサブシェル内で source し step_main を呼ぶ。
#
# terraform.tfvars の audit_log_alerts.enabled = true だと、infra の apply は Secret の版
# （slack_token_secret_version）を ephemeral で読む。版が無いと apply-infra が読み取りで落ちる。
# Secret は infra 層が作るので、destroy すると中身ごと消え、作り直しのたびに入れ直しが要る。
# bootstrap-runner-token と同じく、Secret コンテナだけを -target で先に作り、本 apply の前に版を入れる。
readonly ALERT_TOKEN_TARGET="module.audit_log_alerts.google_secret_manager_secret.slack_token"
# Secret を読む側の付与（token_reader_members の全員。for_each なので添字なしで全インスタンスを指す）。
# Secret だけを先に作ると、その Secret が既知になって ephemeral の読み取りが本 apply の plan で開かれる。
# 付与が未適用だと、apply SA が versions.access を持たない構成（secretmanager.admin を外した後）では
# 本 apply の plan が 403 で止まり、再実行しても同じ状態から始まる。付与は Secret と一緒に先に作る。
readonly ALERT_TOKEN_READER_TARGET="module.audit_log_alerts.google_secret_manager_secret_iam_member.token_reader"
# 付与の反映待ち。IAM の付与は Secret の作成直後に効かないことがある（common.sh の wait_until の注記）。
: "${ALERT_TOKEN_READ_TIMEOUT:=300}"
: "${ALERT_TOKEN_READ_INTERVAL:=10}"

# terraform.tfvars の audit_log_alerts ブロックから、引用符の無い値（bool・数値）を 1 つ読む。
# tfvars_value は引用符付きの文字列だけを読むので使えない。0 件・2 件以上・書式違いは止める
# （読めないまま「無効」と扱うと、トークンを入れずに apply-infra へ進み、そこで落ちる）。
#   alert_tfvars_value <tfvars> <キー> <値の正規表現>
alert_tfvars_value() {
  local tfvars="$1" key="$2" pattern="$3"
  local rel="${tfvars#"${REPO_ROOT}/"}" body lines rc=0
  [[ -r "$tfvars" ]] || die "${rel} を読めません（audit_log_alerts.${key} を確認できません）"
  body="$(awk '
    /^audit_log_alerts[[:space:]]*=[[:space:]]*\{[[:space:]]*$/ { inb = 1; next }
    inb && /^\}/ { inb = 0 }
    inb { print }
  ' "$tfvars")" || die "${rel} を読めませんでした（awk が失敗しました）"
  [[ -n "$body" ]] || die "${rel} に audit_log_alerts ブロックがありません（トップレベルの 'audit_log_alerts = {' から '}' までを前提にしています）"
  lines="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" <<<"$body")" || rc=$?
  (( rc <= 1 )) || die "${rel} を読めませんでした（grep が ${rc} で終了）"
  [[ -n "$lines" && "$(grep -c '' <<<"$lines")" == 1 ]] \
    || die "${rel} の audit_log_alerts.${key} が 1 件ではありません: ${lines:-（無し）}"
  [[ "$lines" =~ ^[[:space:]]*${key}[[:space:]]*=[[:space:]]*(${pattern})[[:space:]]*(#.*)?$ ]] \
    || die "${rel} の audit_log_alerts.${key} の値を読めませんでした（${pattern} の形を前提にしています）: ${lines}"
  printf '%s\n' "${BASH_REMATCH[1]}"
}

# 版の状態。enabled / disabled / destroyed（value の表示は小文字。実測）、
# 版が無ければ空、Secret コンテナが無ければ MISSING。
# 読めなければ 2 で返す（「無い」に混ぜると、認証切れのままトークンを入れに行って落ちる）。
# コンテナの有無は secrets list で見る（versions list は「コンテナが無い」と「読めない」をどちらも非 0 で返す）。
# --dry-run で認証が無いときは読めないので、コンテナが無いものとして流れを見せる。
alert_token_version_state() {
  local secret="$1" version="$2" names states
  if ! names="$(gcloud secrets list --project="$GCP_PROJECT_ID" --filter="name:${secret}" \
    --format="value(name.basename())" --verbosity=error)"; then
    (( DRY_RUN )) && { echo MISSING; return 0; }
    err "Secret Manager を読めませんでした（gcloud の認証を確認してください）: ${secret}"
    return 2
  fi
  grep -qxF -- "$secret" <<<"$names" || { echo MISSING; return 0; }
  # value(name) は版の番号だけに縮む（name.basename() と同じ）。番号と状態をタブ区切りで受ける。
  if ! states="$(gcloud secrets versions list "$secret" --project="$GCP_PROJECT_ID" \
    --format="value(name.basename(),state)")"; then
    (( DRY_RUN )) && { echo; return 0; }
    err "Secret ${secret} の版を読めませんでした（gcloud の認証を確認してください）"
    return 2
  fi
  awk -F'\t' -v v="$version" '$1 == v { print $2 }' <<<"$states"
}

# Secret が次に振る版の番号（一覧にある最大の番号 + 1。一覧が空なら 1）。読めなければ 2 で返す。
# 一覧に出ない版（破棄済みの番号が一覧に出るかは公式に記載が無い）は数えられないので、
# 登録の後の照合（register_alert_token の末尾）も残す。
alert_next_version_no() {
  local secret="$1" states
  states="$(gcloud secrets versions list "$secret" --project="$GCP_PROJECT_ID" \
    --format="value(name.basename(),state)")" || {
    err "Secret ${secret} の版を読めませんでした（gcloud の認証を確認してください）"
    return 2
  }
  awk -F'\t' 'BEGIN { m = 0 } $1 + 0 > m { m = $1 + 0 } END { print m + 1 }' <<<"$states"
}

# 人が Slack アプリのトークンを貼り、Secret の次の版として登録する。
# 登録された版の番号が tfvars の slack_token_secret_version と違えば止める（違う版を読む apply は落ちる）。
register_alert_token() {
  local secret="$1" version="$2" channel="$3" token added next_no
  # 書き込む前に、次に振られる番号が tfvars の版を超えないかを見る（登録した版は消せないので、
  # 行き過ぎてから止めると、使えない版が Secret に残る）。人にトークンを貼らせる前に止める。
  if (( ! DRY_RUN )); then
    next_no="$(alert_next_version_no "$secret")" || return 1
    (( next_no <= version )) || die "次に振られる版が ${next_no} で、terraform.tfvars の slack_token_secret_version（${version}）を超えます。何も登録せずに止めました。
       slack_token_secret_version を ${next_no} 以上に直すか、gcloud secrets versions list ${secret} --project=${GCP_PROJECT_ID} で番号を確かめてください"
  fi
  pause_for_human "【Slack の画面】監査ログのアラートのトークン（置き場: ${secret}）" \
    "通知に使う Slack アプリ（api.slack.com/apps）を開く" \
    "  OAuth & Permissions > Bot User OAuth Token（xoxb- で始まる）をコピーする" \
    "  Bot Token Scopes に chat:write があること" \
    "Slack の ${channel} にボットを入れておく（/invite @<ボット名>。入っていないと通知が届かない）"

  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m Bot トークンを受け取り Secret Manager に版 %s として登録する（%s）\n' "$version" "$secret"
    return 0
  fi

  token="$(ask '       xoxb- トークンを貼り付けて Enter: ' silent)"
  [[ -n "$token" ]] || die "トークンが空です"
  [[ "$token" == xoxb-* ]] || die "トークンが xoxb- で始まっていません。Bot User OAuth Token を貼り付けてください（xoxp- はユーザーのトークン）"

  # 版の番号は Secret が振る（次の番号）。トークンを差し替えた後（tfvars の版が 2 以上）に作り直すと、
  # 新しい Secret の最初の版は 1 になる。tfvars の版に届くまで同じトークンを足して番号を進める
  # （tfvars を 1 に戻す MR を挟まずに作り直せる）。行き過ぎ（tfvars の版より大きい番号）は止める。
  # --data-file=- で標準入力から渡す。引数にすると ps とシェル履歴に残る。末尾に改行を入れない。
  local tries=0
  while :; do
    added="$(printf '%s' "$token" | gcloud secrets versions add "$secret" \
      --data-file=- --project="$GCP_PROJECT_ID" --format="value(name.basename())")" \
      || { unset token; die "Secret への登録に失敗しました"; }
    [[ "$added" =~ ^[0-9]+$ ]] || { unset token; die "登録した版の番号を読めませんでした: ${added:-（空）}"; }
    (( added < version && ++tries < version )) || break
    log "版 ${added} を登録しました。tfvars の版 ${version} まで同じトークンで番号を進めます"
  done
  unset token

  (( added <= version )) || die "登録した版が ${added} で、terraform.tfvars の slack_token_secret_version（${version}）より新しい版があります。
       slack_token_secret_version を ${added} に直してから apply-infra に進んでください（違う版を読むと apply が落ちる）"
  (( added == version )) || die "${version} 回足しても版が ${added} までしか進みませんでした（tfvars の版は ${version}）。
       gcloud secrets versions list ${secret} --project=${GCP_PROJECT_ID} で番号を確かめてください"
  ok "Slack トークンを ${secret} の版 ${version} として登録しました"
}

step_main() {
  local tfvars="${TF_INFRA_DIR}/terraform.tfvars" enabled version channel
  enabled="$(alert_tfvars_value "$tfvars" enabled 'true|false')" || return 1
  if [[ "$enabled" == "false" ]]; then
    ok "audit_log_alerts.enabled = false。トークンは読まないので登録しない"
    ok "bootstrap-alert-token 完了。apply-infra に進めます"
    return 0
  fi
  version="$(alert_tfvars_value "$tfvars" slack_token_secret_version '[1-9][0-9]*')" || return 1
  channel="$(tfvars_value "$tfvars" audit_log_alerts.slack_channel_name)" || return 1

  local state rc=0
  state="$(alert_token_version_state "$ALERT_TOKEN_SECRET_ID" "$version")" || rc=$?
  (( rc == 0 )) || return 1

  case "$state" in
    enabled)
      ok "Slack トークンは登録済み: ${ALERT_TOKEN_SECRET_ID} の版 ${version}"
      ok "bootstrap-alert-token 完了。apply-infra に進めます"
      return 0 ;;
    disabled)
      # 戻すか新しい版にするかは人が決める（無効化した理由をスクリプトは知らない）。
      die "${ALERT_TOKEN_SECRET_ID} の版 ${version} が disabled です。使えるトークンなら有効にし、使えないなら新しい版を登録して slack_token_secret_version を上げてください:
       gcloud secrets versions enable ${version} --secret=${ALERT_TOKEN_SECRET_ID} --project=${GCP_PROJECT_ID}" ;;
    destroyed)
      # destroyed の版は enable できない。新しい版にするしかない。
      die "${ALERT_TOKEN_SECRET_ID} の版 ${version} は destroyed（破棄済み）で、有効に戻せません。新しい版を登録して slack_token_secret_version をその番号に上げてください" ;;
    MISSING)
      log "Secret コンテナだけを先に作ります（トークンを本 apply の前に入れるため）"
      tf_http_env "$TF_STATE_INFRA"
      ensure_apis_enabled "$TF_INFRA_DIR" || return 1
      run terraform -chdir="$TF_INFRA_DIR" init -input=false -reconfigure || return 1
      # destroy ゲートを掛けない理由は bootstrap-runner-token の同じ apply と同じ。対象は Secret コンテナと、
      # -target が巻き込む依存の google_project_service だけ（disable_on_destroy = false）。
      # 依存を辿る向きなので、Secret を読む ephemeral と通知チャネルは対象に入らない。
      # 読み手の付与（token_reader）は Secret に依存するだけで Secret の依存元ではないので、明示して足す。
      retry_transient "alert token secret container" 3 \
        tf_as "$CI_APPLY_SA" -chdir="$TF_INFRA_DIR" apply -input=false -auto-approve \
        -target="$ALERT_TOKEN_TARGET" -target="$ALERT_TOKEN_READER_TARGET" || return 1 ;;
    "")
      ;;  # コンテナはあるが、その番号の版がまだ無い
    *)
      die "${ALERT_TOKEN_SECRET_ID} の版 ${version} の状態を読めませんでした: ${state}" ;;
  esac

  register_alert_token "$ALERT_TOKEN_SECRET_ID" "$version" "$channel" || return 1

  # 本 apply（apply-infra）は apply SA で版を ephemeral に読む。付与が効くまで進めない
  # （効く前に進むと、apply-infra が 403 で落ちる）。版の中身は捨てる（wait_until が出力を捨てる）。
  wait_until "apply SA が ${ALERT_TOKEN_SECRET_ID} の版 ${version} を読める" \
    "$ALERT_TOKEN_READ_TIMEOUT" "$ALERT_TOKEN_READ_INTERVAL" \
    gcloud secrets versions access "$version" --secret="$ALERT_TOKEN_SECRET_ID" \
    --project="$GCP_PROJECT_ID" --impersonate-service-account="$CI_APPLY_SA" || return 1

  hr
  ok "bootstrap-alert-token 完了。apply-infra に進めます"
}
