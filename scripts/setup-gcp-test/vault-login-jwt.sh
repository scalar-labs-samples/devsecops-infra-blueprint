#!/bin/bash
#
# Vault の GCP auth method（type=iam）にログインするための署名済み JWT を発行する。
#
# ステップではないが、SA 名・プロジェクト・環境名は他のステップと同じ lib/config.sh を
# 真実源にし、run_step が全ステップ手前で通すのと同じ照合（assert_*）を自前で通す。
#
# 呼び出し元が impersonate している plan_refresh/apply SA の権限で IAM Credentials API の
# signJwt を呼ぶ。その SA に自 SA への roles/iam.serviceAccountTokenCreator が要る
# （gcp/test/infra の google_service_account_iam_member.vault_gcp_auth_token_creator）。
# provider が ambient credential から JWT を作れないためこの道具が要る（→）。
#
# plan_refresh は main ブランチのみ WIF で trust される CI 専用 SAで、人間の
# impersonate 許可を持たない（terraform/global/gcp に plan_refresh 用の impersonators が
# 無い。plan/apply は terraform_operators/terraform_appliers で人間も impersonate できる）。
# そのため plan_refresh モードは、CI が ADC（自分自身 = plan_refresh）から自己 impersonate
# する形でのみ動く。人間が手元で bootstrap するときは apply モードを使う。
#
# アクセストークンの取り方は実行環境で変える:
#   - CI（$CI が非空。GitLab が全ジョブで自動設定）: GitLab OIDC → STS → IAM Credentials API の
#     generateAccessToken を curl で直接踏む。gcloud auth login --cred-file はコンポーネント
#     初期化を伴い、kubeconfig 取得（gcloud container clusters get-credentials）とは別工程で
#     その初期化コストを二重に払うことになるため、この工程では gcloud を使わない。
#     GITLAB_OIDC_TOKEN と GOOGLE_WORKLOAD_IDENTITY_PROVIDER が要る（.gitlab-ci.yml の
#     .gcp_terraform_base が id_tokens と CI 変数で用意する）。
#   - 手元（$CI が空）: ログイン済みの gcloud で impersonate する（従来どおり）。
#
# 使い方（CI での利用を想定。手元での bootstrap は apply モードを使う）:
#   export TF_VAR_vault_login_jwt="$(scripts/setup-gcp-test/vault-login-jwt.sh plan_refresh)"
#   terraform -chdir=terraform/environments/gcp/test/kubernetes apply

set -euo pipefail

usage() {
  cat <<'USAGE' >&2
使い方: vault-login-jwt.sh <plan_refresh|apply> [project_id] [--role-only]

  plan_refresh|apply   どちらの SA で署名するか
                        （lib/config.sh の CI_PLAN_REFRESH_SA / CI_APPLY_SA）
  project_id            GCP プロジェクト ID（既定: lib/config.sh の GCP_PROJECT_ID）
  --role-only           JWT を発行せず、そのモードの Vault role 名だけを出して終わる。
                        TF_VAR_vault_login_role の値をここから取るため。
                        aud と role が同じ1箇所から出ることを保証する。

環境名は引数で受けない（環境軸を持つのは global 層だけ。 /）。

標準出力に署名済み JWT（--role-only なら role 名）のみを書く。
診断ログはすべて標準エラーに出す。
USAGE
}

[[ $# -ge 1 ]] || { usage; exit 1; }

readonly ROLE_KIND="$1"
shift

# --role-only はどこに置かれても拾う。残りは project_id として扱う（従来どおり位置引数）。
ROLE_ONLY=0
declare -a POSITIONAL=()
for arg in "$@"; do
  case "$arg" in
    --role-only) ROLE_ONLY=1 ;;
    # 未知のオプションを位置引数として吸うと、--dry-run のようなタイプミスが
    # GCP_PROJECT_ID="--dry-run" になり、assert が「project_id の食い違い」で落ちて
    # 原因が読み取れなくなる（fail-closed ではあるが診断が嘘になる）。
    -*)          echo "エラー: 未知のオプション: ${arg}" >&2; usage; exit 1 ;;
    *)           POSITIONAL+=("$arg") ;;
  esac
done
readonly ROLE_ONLY
set -- ${POSITIONAL[@]+"${POSITIONAL[@]}"}

case "$ROLE_KIND" in
  plan_refresh|apply) ;;
  *)
    echo "エラー: 第1引数は plan_refresh または apply（渡された値: ${ROLE_KIND}）" >&2
    usage
    exit 1
    ;;
esac

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly REPO_ROOT
readonly LIB_DIR="${REPO_ROOT}/scripts/setup-gcp-test/lib"

# 位置引数は config.sh の既定より優先させる。config.sh 側が `: "${VAR:=既定}"` のため、
# source より前に入れておけば上書きになる（export 不要。同一シェルで参照するだけ）。
[[ $# -ge 1 && -n "$1" ]] && GCP_PROJECT_ID="$1"

# shellcheck source=scripts/setup-gcp-test/lib/common.sh
source "${LIB_DIR}/common.sh"
# shellcheck source=scripts/setup-gcp-test/lib/config.sh
source "${LIB_DIR}/config.sh"

# CI では gcloud を通らない経路（下の $CI 分岐）を使うため require から外す。
if [[ -n "${CI:-}" ]]; then
  require_cmd curl python3
else
  require_cmd gcloud curl python3
fi

# ずれたまま署名すると Vault に拒否されるか別プロジェクトの SA を叩く（GCP を叩くまで出ない）。
# >&2 は common.sh の ok() が stdout に書くため。stdout は JWT 専用で、混ざると
# TF_VAR_vault_login_jwt が壊れる。
assert_gcp_environment_matches "$TF_INFRA_DIR" >&2
assert_ci_sa_identity_matches "$TF_GLOBAL_DIR" "$TF_INFRA_DIR" "$TF_K8S_DIR" >&2

# impersonate に失敗したときの案内先。パスを直書きすると envs/ への移行で嘘になる。
GLOBAL_TFVARS="$(gcp_tfvars_path "$TF_GLOBAL_DIR")"
readonly GLOBAL_TFVARS="${GLOBAL_TFVARS#"${REPO_ROOT}/"}"

# Vault 側の role 名（terraform/modules/gcp/vault-auth/main.tf の vault_gcp_auth_backend_role.*）。
# apply は write policy の gitlab_ci、plan_refresh は read-only policy の gitlab_ci_plan。
case "$ROLE_KIND" in
  plan_refresh) readonly SA="$CI_PLAN_REFRESH_SA"; readonly VAULT_ROLE="gitlab-ci-plan-${GCP_ENVIRONMENT}" ;;
  apply)        readonly SA="$CI_APPLY_SA";        readonly VAULT_ROLE="gitlab-ci-${GCP_ENVIRONMENT}" ;;
esac

readonly AUDIENCE="https://vault/${VAULT_ROLE}"

# --role-only は role 名だけを出して終わる。CI の TF_VAR_vault_login_role は
# ここから取る。role 名を .gitlab-ci.yml 側にも書くと、aud（上の AUDIENCE）と
# TF_VAR_vault_login_role が別々に育ち、食い違った瞬間に Vault が login を拒否する。
# 照合（assert_*）を通したあとに出すので、環境や project がずれていればここまで来ない。
if (( ROLE_ONLY )); then
  printf '%s' "$VAULT_ROLE"
  exit 0
fi

# 実効的な制約は JWT 自身の有効期限（発行から JWT_TTL_SECONDS 秒以内に login）。
# max_jwt_exp（既定 900 秒、login 時刻起点）はこの構成では実質効かない。
# 840 秒（旧600秒）は helm_release の refresh が重い k8s root でも login が間に合うように
# 上げた値。これ以上の余裕が要るなら modules/vault の role 側の max_jwt_exp を延ばすこと。
readonly JWT_TTL_SECONDS=840

if [[ -n "${CI:-}" ]]; then
  # CI。GitLab OIDC → STS → IAM Credentials API の3段を curl で直接踏む。
  # .gcp_terraform_base の before_script が書く external_account 資格情報
  # （/tmp/gcp-credentials.json）と同じ経路を、gcloud を介さずに辿っている。
  [[ -n "${GITLAB_OIDC_TOKEN:-}" ]] || {
    echo "エラー: GITLAB_OIDC_TOKEN が空です（ジョブの id_tokens 設定を確認してください）" >&2
    exit 1
  }
  [[ -n "${GOOGLE_WORKLOAD_IDENTITY_PROVIDER:-}" ]] || {
    echo "エラー: GOOGLE_WORKLOAD_IDENTITY_PROVIDER が空です" >&2
    exit 1
  }

  # OIDC トークンと federated token は curl の引数に載るため、同一コンテナ内の別プロセスから
  # ps で読める。docker executor のジョブ単位隔離（1ジョブ1コンテナ）を前提に許容している。
  # shell executor に移すならここは --data @- に変えること。TTL は STS 側で短い。
  echo "[vault-login-jwt] GitLab OIDC トークンを STS で交換します" >&2
  # URL は最後の引数に置く（このリポジトリの curl 呼び出しの並びに合わせる。
  # スタブ・ログの双方が末尾を URL として読む）。
  STS_RESPONSE="$(curl -sS -X POST \
    -H "Content-Type: application/x-www-form-urlencoded" \
    --data-urlencode "grant_type=urn:ietf:params:oauth:grant-type:token-exchange" \
    --data-urlencode "audience=//iam.googleapis.com/${GOOGLE_WORKLOAD_IDENTITY_PROVIDER}" \
    --data-urlencode "scope=https://www.googleapis.com/auth/cloud-platform" \
    --data-urlencode "requested_token_type=urn:ietf:params:oauth:token-type:access_token" \
    --data-urlencode "subject_token=${GITLAB_OIDC_TOKEN}" \
    --data-urlencode "subject_token_type=urn:ietf:params:oauth:token-type:jwt" \
    "https://sts.googleapis.com/v1/token")" || {
    echo "エラー: STS のトークン交換自体が失敗しました（ネットワークを確認）" >&2
    exit 1
  }
  FEDERATED_TOKEN="$(STS_RESPONSE="$STS_RESPONSE" python3 -c '
import json, os, sys
d = json.loads(os.environ["STS_RESPONSE"])
if "access_token" not in d:
    print(json.dumps(d), file=sys.stderr)
    sys.exit(1)
print(d["access_token"])
')" || {
    echo "エラー: STS のレスポンスに access_token がありません（上のレスポンス本体を確認）。" >&2
    echo "        よくある原因: WIF Provider の attribute_condition / allowed_audiences が" >&2
    echo "        このジョブの OIDC トークンと合っていない" >&2
    exit 1
  }

  echo "[vault-login-jwt] ${SA} を impersonate してアクセストークンを取得します（IAM Credentials API）" >&2
  IMPERSONATE_RESPONSE="$(curl -sS -X POST \
    -H "Authorization: Bearer ${FEDERATED_TOKEN}" \
    -H "Content-Type: application/json" \
    -d '{"scope":["https://www.googleapis.com/auth/cloud-platform"]}' \
    "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/${SA}:generateAccessToken")" || {
    echo "エラー: generateAccessToken の呼び出し自体が失敗しました（ネットワークを確認）" >&2
    exit 1
  }
  ACCESS_TOKEN="$(IMPERSONATE_RESPONSE="$IMPERSONATE_RESPONSE" python3 -c '
import json, os, sys
d = json.loads(os.environ["IMPERSONATE_RESPONSE"])
if "accessToken" not in d:
    print(json.dumps(d), file=sys.stderr)
    sys.exit(1)
print(d["accessToken"])
')" || {
    echo "エラー: generateAccessToken のレスポンスに accessToken がありません（上のレスポンス本体を確認）。" >&2
    echo "        よくある原因: CI の WIF principal に ${SA} への roles/iam.workloadIdentityUser が無い" >&2
    exit 1
  }
else
  echo "[vault-login-jwt] ${SA} を impersonate してアクセストークンを取得します" >&2
  ACCESS_TOKEN="$(gcloud auth print-access-token --impersonate-service-account="$SA")" || {
    echo "エラー: ${SA} の impersonate に失敗しました。${GLOBAL_TFVARS} の" >&2
    echo "        terraform_operators / terraform_appliers に自分が入っているか確認してください" >&2
    exit 1
  }
fi
[[ -n "$ACCESS_TOKEN" ]] || {
  echo "エラー: アクセストークンが空でした" >&2
  exit 1
}

# base64url 化は API 側が行う。前置き代入の名前をシェル側と別にしてあるのは SA / AUDIENCE が
# readonly のため（`SA="$SA" python3` は bash が拒否し、python3 は KeyError で落ちる）。
PAYLOAD="$(JWT_SUB="$SA" JWT_AUD="$AUDIENCE" JWT_EXP=$(( $(date +%s) + JWT_TTL_SECONDS )) python3 -c '
import json, os
print(json.dumps({"sub": os.environ["JWT_SUB"], "aud": os.environ["JWT_AUD"], "exp": int(os.environ["JWT_EXP"])}))
')"

REQUEST_BODY="$(JWT_PAYLOAD="$PAYLOAD" python3 -c '
import json, os
print(json.dumps({"payload": os.environ["JWT_PAYLOAD"]}))
')"

echo "[vault-login-jwt] IAM Credentials API の signJwt を ${SA} に対して呼びます" >&2
RESPONSE="$(curl -sS -X POST \
  -H "Authorization: Bearer ${ACCESS_TOKEN}" \
  -H "Content-Type: application/json" \
  -d "$REQUEST_BODY" \
  "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/${SA}:signJwt")" || {
  echo "エラー: signJwt の呼び出し自体が失敗しました（ネットワーク / API 有効化を確認）" >&2
  exit 1
}

SIGNED_JWT="$(SIGN_RESPONSE="$RESPONSE" python3 -c '
import json, os, sys
d = json.loads(os.environ["SIGN_RESPONSE"])
if "signedJwt" not in d:
    print(json.dumps(d), file=sys.stderr)
    sys.exit(1)
print(d["signedJwt"])
')" || {
  echo "エラー: signJwt のレスポンスに signedJwt がありません（上に出たレスポンス本体を確認）。" >&2
  echo "        よくある原因: ${SA} に自 SA への roles/iam.serviceAccountTokenCreator が無い" >&2
  echo "        （google_service_account_iam_member.vault_gcp_auth_token_creator が gcp/test/infra に未 apply）" >&2
  exit 1
}

printf '%s' "$SIGNED_JWT"
