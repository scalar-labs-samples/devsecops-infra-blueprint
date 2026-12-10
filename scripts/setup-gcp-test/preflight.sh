#!/bin/bash
#
# 前提の確認。GCP にも GitLab にも書き込まない。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。

# global 層の tfvars に自分が登録されているかを見る。
#
# roles/owner は iam.serviceAccounts.getAccessToken を含まないため、owner を
# 持っていても impersonate はできない。terraform_operators / terraform_appliers に
# 自分が入っていないと verify-impersonation で落ちる。
#
# 2つのリストは別々の行にある。ファイル全体を1回 grep すると、片方にだけ足した
# 状態を「両方に登録済み」と報告してしまう（apply SA 側で verify-impersonation が
# 落ちるまで気づけない）。行を2つ並べて片方だけ編集するのは、まったく足さないより
# 起きやすい写し漏れなので、リストごとに見る。
warn_if_not_registered() {
  local tfvars="$1" account="$2"
  local rel="${tfvars#"${REPO_ROOT}/"}"

  if [[ ! -f "$tfvars" ]]; then
    warn "${rel} がありません（terraform_operators / terraform_appliers を確認できません）"
    return 0
  fi

  # group を含む行は、自分がメンバーかを tfvars からは判定できない（Workspace 側の状態）。
  # 誤警告にせず、確認を verify-impersonation に回す（以前、個人アカウントから group へ移した）。
  local list line missing=() by_group=()
  for list in terraform_operators terraform_appliers; do
    # 行が無いのは正当な tfvars（variables.tf の既定は []）。grep の終了コード 1 を、オーケストレータの
    # set -e に拾わせない（拾わせると警告も出さずにステップが終わる）。
    line="$(grep -E "^${list}[[:space:]]*=" "$tfvars" || true)"
    # 行末のコメント（staging.tfvars は各行に書く）を値と数えない。コメントに user:... や "group: が
    # あると、リストが空でも登録済みと見なして警告しない。メールアドレスに # は入らない。
    line="${line%%#*}"
    if grep -qF "user:${account}" <<<"$line"; then
      continue
    elif grep -qF '"group:' <<<"$line"; then
      by_group+=("$list")
    else
      missing+=("$list")
    fi
  done

  if (( ${#missing[@]} > 0 )); then
    warn "${account} が ${rel} の ${missing[*]} にありません"
    warn "このまま進めると verify-impersonation で落ちます（roles/owner では代替できません）"
    warn "既存の要素を消さずに追記すること（置き換えると bootstrap-global の destroy ゲートで止まります）"
    return 0
  fi

  if (( ${#by_group[@]} > 0 )); then
    log "${rel} の ${by_group[*]} は group で渡されています。preflight では ${account} がメンバーかを確かめません（verify-impersonation で確かめます）"
    return 0
  fi

  ok "${account} は terraform_operators / terraform_appliers の両方に登録されています"
}

step_main() {
  # ------------------------------------------------ terraform のバージョン
  # versions.tf が `required_version = "= 1.14.8"` と完全一致で固定しているため、
  # ずれていると init の時点で落ちる。先に見て理由を明示する。
  #
  # global だけを見ると、片方だけ更新された瞬間に preflight は通って apply-infra の
  # init で落ちる。このスクリプトが触る全ディレクトリを回して照合する。
  local have dir want
  have="$(terraform version -json | python3 -c 'import json,sys; print(json.load(sys.stdin)["terraform_version"])')"
  for dir in "$TF_GLOBAL_DIR" "$TF_INFRA_DIR" "$TF_K8S_DIR"; do
    # kubernetes 層はステップがまだ無い（待ち）。ディレクトリが無い時期は飛ばす。
    [[ -f "${dir}/versions.tf" ]] || continue
    want="$(sed -n 's/.*required_version *= *"= *\([0-9.]*\)".*/\1/p' "${dir}/versions.tf")"
    if [[ -n "$want" && "$want" != "$have" ]]; then
      die "terraform ${want} が必要ですが ${have} です（${dir#"${REPO_ROOT}/"}/versions.tf が完全一致で固定しています）"
    fi
  done
  ok "terraform ${have}（照合先の versions.tf すべてと一致）"

  # ------------------------------------------------ gcloud の認証
  local account
  account="$(probe gcloud config get-value account)"
  [[ -n "$account" && "$account" != "(unset)" ]] || die "gcloud にログインしていません: gcloud auth login"
  ok "gcloud アカウント: ${account}"

  local adc="${HOME}/.config/gcloud/application_default_credentials.json"
  [[ -f "$adc" ]] || die "ADC がありません: gcloud auth application-default login"

  # ------------------------------------------------ ADC の quota project
  # ここが対象プロジェクト以外を向いていると、API 未有効化のまま手元だけ成功し、
  # CI（WIF で SA として動くため個人プロジェクトを経由できない）だけが 403 で落ちる。
  # 実際にこの食い違いで API 有効化の漏れが長期間隠れていた。
  # パスは環境変数で渡す。Python コードに埋め込むと $HOME にクォートが含まれる場合に
  # シンタックスエラーになる（値がコードとして再解析されるため）。
  local quota
  quota="$(ADC_PATH="$adc" python3 -c '
import json, os
with open(os.environ["ADC_PATH"]) as f:
    print(json.load(f).get("quota_project_id") or "")
')"
  if [[ "$quota" != "$GCP_PROJECT_ID" ]]; then
    err "ADC の quota project が '${quota:-未設定}' です（期待値: ${GCP_PROJECT_ID}）"
    die "gcloud auth application-default set-quota-project ${GCP_PROJECT_ID} を実行してください"
  fi
  ok "ADC quota project: ${quota}"

  # ------------------------------------------------ プロジェクトへの権限
  # bootstrap は projectIamAdmin / serviceAccountAdmin / workloadIdentityPoolAdmin /
  # storage.admin / serviceUsageAdmin を同時に要求するため owner で流す。
  # 取得失敗と「owner を持っていない」を区別する。probe で潰すと、認証が切れた
  # ときに「owner がありません」という誤った警告になる。
  local roles
  if ! roles="$(gcloud projects get-iam-policy "$GCP_PROJECT_ID" \
    --flatten="bindings[].members" \
    --filter="bindings.members:${account}" \
    --format="value(bindings.role)" 2>/dev/null)"; then
    warn "プロジェクトの IAM ポリシーを取得できませんでした（owner の有無は未確認）"
  elif ! grep -q "roles/owner" <<<"$roles"; then
    warn "${account} に roles/owner がありません（保持ロール: ${roles:-なし}）"
    warn "bootstrap は owner を前提にしています。bootstrap-global で権限不足になる可能性があります"
  else
    ok "${account} は roles/owner を保持しています"
  fi

  # ------------------------------------------------ GitLab backend の認証
  require_env TF_HTTP_PASSWORD
  [[ -n "$GITLAB_USERNAME" ]] || die "環境変数 GITLAB_USERNAME が未設定です"
  ok "GitLab backend の認証情報は環境変数から供給されます"

  # ------------------------------------------------ impersonate の前提
  # tfvars はローカルファイルなので、bootstrap-global を流す前にここで読める。
  # 2人目以降は必ず tfvars の編集が必要になるため、apply の前に伝える。
  # コマンド置換で受けると gcp_tfvars_path の die がサブシェルで終わり、
  # 空パスのまま WARN を出して rc=0 で「preflight 完了」まで進む。
  # 旧形式の禁止は die でしか表明できないので、必ず変数に受けて伝播させる。
  local tfvars
  tfvars="$(gcp_tfvars_path "$TF_GLOBAL_DIR")" || return 1
  warn_if_not_registered "$tfvars" "$account"

  hr
  ok "preflight 完了。enable-apis に進めます"
}
