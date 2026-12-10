#!/bin/bash
#
# Security Command Center の Standard をプロジェクトで有効にする（人の作業）と、
# 脅威検知のサービスが実効で有効になっていないことの確認。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。
#
# ティアの有効化はコマンドで入らない。Terraform の provider（7.46.2・最新の 8.11.0 とも）に有効化の
# リソースは無く、gcloud scc manage services update が変えるのは各サービスの設定だけで、ティアは変わらない
# （GCP test で、SHA を ENABLED にしても実効が DISABLED のままだった）。
# だから手順を出して待ち、終わったら実効の状態を読んで確かめる。
#
# 確かめるのは 2 つ。
# 1. 脅威検知（Event / Container / VM Threat Detection）が実効で有効でないこと。脅威検知は Premium の機能で
#    課金される。実効で有効なら、Standard ではなく Premium を有効にしている。
# 2. Security Health Analytics が実効で有効なこと。Standard を有効にした印として見る（GCP test で実測:
#    有効化の前は全サービスが DISABLED、コンソールで Standard を有効にした直後に SHA と Artifact Analysis だけが
#    ENABLED になった）。Enter を押したが有効化を忘れていた、を通さない。
#
# 前提: securitycentermanagement.googleapis.com が有効（infra の required_apis。apply-infra で入る）。

# 実効で有効になっていてはいけないサービス。Standard の列に印が無い。
readonly SCC_THREAT_DETECTION_SERVICES=(
  EVENT_THREAT_DETECTION
  CONTAINER_THREAT_DETECTION
  VM_THREAT_DETECTION
)

# Standard を有効にすると実効で有効になるサービス（上の実測）。
readonly SCC_STANDARD_MARKER_SERVICE=SECURITY_HEALTH_ANALYTICS

# プロジェクトの SCC サービスの実効の状態を「サービス名<TAB>状態」で出す。
scc_service_states() {
  gcloud scc manage services list --project="$GCP_PROJECT_ID" --billing-project="$GCP_PROJECT_ID" \
    --format="value(name.basename(),effectiveEnablementState)"
}

# 一覧（scc_service_states の出力）から 1 サービスの実効の状態を出す。
# 一覧に無いサービスを「無効」と読まない。名前が変わったこと自体を検知する。
#   scc_state_of <サービス名> <一覧>
scc_state_of() {
  local state
  state="$(awk -F'\t' -v n="$1" '$1 == n { print $2 }' <<<"$2")"
  [[ -n "$state" ]] || die "SCC のサービス $1 が一覧にありません（サービス名が変わった可能性があります）"
  printf '%s' "$state"
}

step_main() {
  pause_for_human "【ローカル PC・ブラウザ】Security Command Center の Standard をプロジェクトで有効にする" \
    "コンソールの Security Command Center の概要で、プロジェクト ${GCP_PROJECT_ID} を選び、ティアに Standard を選んで有効にする。" \
    "  https://console.cloud.google.com/security/command-center/overview?project=${GCP_PROJECT_ID}" \
    "Premium は選ばない（課金される。脅威検知は Premium の機能）。組織がすでに Standard を使っているなら、この作業は要らない。" \
    "ティアの有効化はコマンドで入らない。gcloud scc manage services update が変えるのは各サービスの設定だけ。" \
    "" \
    "終わったら Enter。Standard が実効で有効になり、脅威検知のサービスが有効でないことをこのスクリプトが確かめる。"

  local states
  # probe で潰さない。取得に失敗すると空になり、「脅威検知は無効」と読めてしまう。
  states="$(scc_service_states)" || die "SCC のサービスの状態を取得できませんでした" \
    "securitycentermanagement.googleapis.com が ${GCP_PROJECT_ID} で有効か（apply-infra で入る）と、gcloud の認証を確認して、このステップ（enable-scc）を再実行してください"
  [[ -n "$states" ]] || die "SCC のサービスの状態が 0 件でした（出力の形が変わったか、API の応答が空）"

  local svc state enabled=()
  for svc in "${SCC_THREAT_DETECTION_SERVICES[@]}"; do
    # die はコマンド置換の中では置換のサブシェルしか終わらせないので、ここでも止める。
    state="$(scc_state_of "$svc" "$states")" || exit 1
    if [[ "$state" == "ENABLED" ]]; then
      enabled+=("$svc")
    else
      ok "${svc}: ${state}"
    fi
  done

  if (( ${#enabled[@]} > 0 )); then
    die "脅威検知のサービスが実効で有効です: ${enabled[*]}" \
      "これらは Premium の機能で課金されます。意図していないなら、コンソールで Premium になっていないかを確認し、サービスを無効にしてください"
  fi

  ok "脅威検知（${SCC_THREAT_DETECTION_SERVICES[*]}）は実効で有効ではありません"

  # 課金に関わる脅威検知を先に知らせ、その後で Standard の有効化を見る。
  state="$(scc_state_of "$SCC_STANDARD_MARKER_SERVICE" "$states")" || exit 1
  [[ "$state" == "ENABLED" ]] || die "Standard が実効で有効になっていません（${SCC_STANDARD_MARKER_SERVICE}: ${state}）" \
    "コンソールで Standard の有効化が終わったかを確かめ、このステップ（enable-scc）を再実行してください"

  hr
  ok "Standard は実効で有効です（${SCC_STANDARD_MARKER_SERVICE}: ENABLED）"
}
