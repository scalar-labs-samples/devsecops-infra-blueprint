#!/bin/bash
#
# setup-gcp-test.sh の設定値。環境変数で上書きできる。
# 単体では実行しない。
#
# ここで定義する値は各ステップがサブシェル内で参照する。shellcheck からは
# 未使用に見えるため SC2034 をファイル単位で無効にしている。
# shellcheck disable=SC2034

# ---------------------------------------------------------------- GCP

: "${GCP_REGION:=asia-northeast1}"
: "${GCP_ENVIRONMENT:=test}"
# project は環境ごとに別（GCP は project が環境境界）。既定を test に固定すると、
# GCP_ENVIRONMENT=staging でも test の project を叩く。真実源は global の envs/<環境>.tfvars で、
# assert_ci_sa_identity_matches が食い違いを GCP を叩く前に落とす。ここは入力の手間を省く写し。
# 環境を足したときはこの case に1行足す（足さずに GCP_PROJECT_ID を渡せば動く）。
case "$GCP_ENVIRONMENT" in
  test) : "${GCP_PROJECT_ID:=my-infra-test}" ;;
  staging) : "${GCP_PROJECT_ID:=my-infra-staging}" ;;
  *) [[ -n "${GCP_PROJECT_ID:-}" ]] \
    || die "GCP_ENVIRONMENT=${GCP_ENVIRONMENT} の既定 project がありません。GCP_PROJECT_ID を渡すか config.sh の case に足してください" ;;
esac
# 真実源は環境 root の local.environment（run_step が全ステップの手前で照合する）。
# 手元は GCP_ENVIRONMENT から導出する。CI は WIF の変数を environment_scope（gcp-<環境>-*）で
# 分けている。test 限定の門（以前はここに die があった）で外した。
# ここに環境の許可リストは置かない。動かせるのは「環境 root（terraform/environments/gcp/<環境>/）が
# あり、global の envs/<環境>.tfvars の project_id が GCP_PROJECT_ID と一致する」環境だけで、
# run_step が全ステップの手前で両方を照合する（root が無ければ「main.tf がありません」で止まる）。
# 夜間停止だけは別に env-gcp.sh の ALLOWED_ENVIRONMENTS で絞る。
# CI で staging を流すときは GCP_ENVIRONMENT と GCP_RUNNER_TAG（gcp/staging）を同時に渡す。
# tags: は変数を 1 段しか展開しないため、片方だけ変えると before_script の実行時ガードが落とす。

# Runner VM のゾーンはここに置かない。tfvars の gitlab_runner.zone を
# verify-runner が直接読む（写すと、ずれたときに診断ログが黙って空になる）。

# CI 用 SA。terraform/global/gcp が作る名前と一致させること。
CI_PLAN_SA="infra-terraform-plan@${GCP_PROJECT_ID}.iam.gserviceaccount.com"
CI_APPLY_SA="infra-terraform-apply@${GCP_PROJECT_ID}.iam.gserviceaccount.com"
# main ブランチのみ impersonate 可能。Vault の GCP auth では CI_PLAN_SA の
# 代わりにこちらを使う（vault-login-jwt.sh の plan_refresh モード）。
CI_PLAN_REFRESH_SA="infra-terraform-plan-refresh@${GCP_PROJECT_ID}.iam.gserviceaccount.com"

# ---------------------------------------------------------------- GitLab

: "${GITLAB_API_URL:=https://gitlab.com/api/v4}"
: "${GITLAB_PROJECT_ID:=12345678}" # このリポジトリの GitLab プロジェクト ID（自分の値に置き換える）
# 既定値は my-infrastructure 固定。環境変数で上書きできるが、テンプレートとして
# 他プロジェクトへ展開する際はここを外部化すること（既定値のまま気づかず別プロジェクトの
# state や Runner を見る事故になり得る）。

# HTTP backend の basic 認証。PAT（api スコープ）は TF_HTTP_PASSWORD で渡す。
# 個人の識別子をリポジトリに置かないため、どちらも環境変数から受け取る。
: "${GITLAB_USERNAME:=}"

# ---------------------------------------------------------------- Runner

# Runner に付けるタグ。.gitlab-ci.yml の .gcp_terraform_infra_base /
# .gcp_terraform_k8s_base が self-hosted と $GCP_RUNNER_TAG の両方を要求する。
#
# bootstrap-runner-token が人間に案内する値と verify-runner が照合する値を
# 同じ出どころにする。別々に書くと「案内どおり入れたのに verify が落ちる」か、
# その逆（照合が緩くて CI が全 stuck）になる。
readonly RUNNER_TAGS=(self-hosted "gcp/${GCP_ENVIRONMENT}")

# Runner トークンを置く Secret 名。modules/gcp/gitlab-runner の
# local.derived_runner_token_secret_id と同じ規約で組み立てる。bootstrap は
# 「もう登録済みか」を apply の前に見るため、terraform output からは取れない。
# 両者がずれたら setup-gcp-test.spec.sh の「名前の真実源」の節が落ちる。
readonly RUNNER_TOKEN_SECRET_ID="my-infra-${GCP_ENVIRONMENT}-gitlab-runner-token"

# 監査ログのアラートの Slack トークンを置く Secret 名。modules/gcp/audit-log-alerts の
# google_secret_manager_secret.slack_token の secret_id と同じ規約で組み立てる。理由は上と同じ
# （bootstrap-alert-token は apply の前に版の有無を見る）。ずれたら spec の「名前の真実源」の節が落ちる。
readonly ALERT_TOKEN_SECRET_ID="my-infra-${GCP_ENVIRONMENT}-slack-alert-token"

# GitLab 側の Runner の description。既存の Runner（my-infrastructure / 別プロジェクトの GCP test は
# どちらも gcp-test）と同じにする。verify-runner は「置き場の token に対応する Runner」を
# 同じプロジェクト・description・タグから選ぶので、作成に渡す値と照合する値は RUNNER_TAGS と
# 同じ出どころ（ここ）にする。
readonly RUNNER_DESCRIPTION="gcp-${GCP_ENVIRONMENT}"

# Runner の token の作り方。auto（既定）は GitLab API で Runner を作って Secret に格納する。
# manual は GitLab の UI で人が作って貼る。API での作成が使えないときの逃げ道で、自動では切り替えない
# （黙って手動に落ちると、自動化が効いていないことに気づけない）。PAT の権限不足の逃げ道にはならない:
# 事前検査と verify-runner はどちらのモードでも同じ PAT で GitLab を読み、相乗り先すべてで Maintainer を要る。
: "${RUNNER_TOKEN_MODE:=auto}"
[[ "$RUNNER_TOKEN_MODE" == "auto" || "$RUNNER_TOKEN_MODE" == "manual" ]] \
  || die "RUNNER_TOKEN_MODE=${RUNNER_TOKEN_MODE} は auto か manual のどちらかです"

# ---------------------------------------------------------------- 外部コマンド

# どのステップでも要る外部コマンド。オーケストレータの run_step が毎回確認する。
# curl は gitlab_api（パイプラインスケジュール）と GCP の署名 API、python3 は plan の destroy 抽出と
# Runner の作成・検査（scripts/lib/gitlab-runner.sh。HTTP は urllib で行い curl を使わない）で使う。
readonly REQUIRED_CMDS=(gcloud terraform python3 curl)

# ---------------------------------------------------------------- Terraform

TF_GLOBAL_DIR="${REPO_ROOT}/terraform/global/gcp"
# .gitlab-ci.yml の GCP_TF_ROOT / GCP_TF_ROOT_K8S と同じ組み立て。
TF_INFRA_DIR="${REPO_ROOT}/terraform/environments/gcp/${GCP_ENVIRONMENT}/infra"
TF_K8S_DIR="${REPO_ROOT}/terraform/environments/gcp/${GCP_ENVIRONMENT}/kubernetes"

# global 層の tfvars は環境ごとに envs/<GCP_ENVIRONMENT>.tfvars へ分かれている。
# パスの組み立てはここに書かない。common.sh の gcp_tfvars_path が唯一の出どころで、
# 旧形式（terraform.tfvars の書き戻し）の禁止もそこに入っている。ここで組み立て直すと
# その禁止を迂回するパスが 2 本目の出どころとして生まれる。

# state 名は `global-gcp-<GCP_ENVIRONMENT>`。project ごとに WIF Pool と CI SA が
# 独立している（project = 環境）ため、環境ごとに別 state が要る。
# 2つ目の GCP project ができた場合はこの1行を変えるのではなく、envs/ にファイルを
# 1本足して state を1本増やす。
TF_STATE_GLOBAL="global-gcp-${GCP_ENVIRONMENT}"
# .gitlab-ci.yml の GCP_TF_STATE_NAME / GCP_TF_STATE_NAME_K8S と同じ組み立て。
# 手元と CI で別々に決めると層と state を取り違える。
TF_STATE_INFRA="gcp-${GCP_ENVIRONMENT}-infra"
TF_STATE_K8S="gcp-${GCP_ENVIRONMENT}-k8s"

# 反映待ちが原因の失敗を再試行するまでの待ち時間。
# Google は IAM の反映に稀に最大7分かかると明記しているため、短くし過ぎると意味がない。
: "${TRANSIENT_WAIT:=90}"

# ---------------------------------------------------------------- API

# bootstrap で必要になる API。terraform/global/gcp はこれらを自分で有効化できない
# （SA と WIF Pool の refresh に iam / cloudresourcemanager が要るため、
#   google_project_service を書いても plan 自体が 403 で落ちる）。
#
# iamcredentials と sts は Terraform リソースの refresh には現れず、
# impersonate と WIF のトークン交換という実行時経路でのみ使われる。
readonly BOOTSTRAP_APIS=(
  iam.googleapis.com
  iamcredentials.googleapis.com
  sts.googleapis.com
  cloudresourcemanager.googleapis.com
)
