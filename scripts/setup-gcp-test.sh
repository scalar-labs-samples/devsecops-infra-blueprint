#!/bin/bash
#
# GCP test 環境構築
#
# AWS 版の setup スクリプトの GCP 版。作業単位のサブコマンドで実行する。
# 各ステップは scripts/setup-gcp-test/ 配下の独立したファイルで、
# サブシェル内で実行されるためステップ間で変数も cd も漏れない。
#
#   ./setup-gcp-test.sh preflight
#   ./setup-gcp-test.sh all --dry-run
#   ./setup-gcp-test.sh list
#
# ステップ名は「何をするか」で付ける。番号を振ると、途中に1つ挟むたびに
# 以降すべての名前と、それを指している手順書・issue が全部ずれる。
#
# all は人の作業と CI のジョブを挟みながら環境を建てる。人や CI が要るところでは、
# ステップが手順を出して待ち、終わったら結果を確かめてから次へ進む（pause_for_human）。
# k8s 層（gcp-test-k8s）の apply はこのスクリプトでは打たない:
#   init-vault           Vault の初期化と root token での apply を人が流す（vault.md）
#   apply-kubernetes-ci  素の apply とスキーマ投入を CI で流す
# 済んでいるステップは確かめて飛ばすので、中断したら all を流し直せばよい。
#
# 事前に必要な環境変数:
#   GITLAB_USERNAME   GitLab のユーザー名（HTTP backend の basic 認証）
#   TF_HTTP_PASSWORD  api スコープの PAT。-backend-config で渡すと
#                     .terraform/terraform.tfstate に平文で残るため環境変数を使う。
#                     Runner の作成（bootstrap-runner-token）と検査（verify-runner）にも使う
#                     （Runner を作る対象の全プロジェクトで Maintainer 以上であること）
#
# 任意の環境変数:
#   RUNNER_TOKEN_MODE  auto（既定）は Runner を GitLab API で作って Secret に格納する。
#                      manual は GitLab の UI で人が作って貼る（API での作成が使えないときの逃げ道。
#                      作成の前後の検査は同じ PAT で読むので、PAT の権限不足の逃げ道にはならない）
#   GITLAB_RUNNER_PAT  Runner の作成と検査にだけ使う PAT（api スコープ）。未設定なら TF_HTTP_PASSWORD
#                      を使う（相乗り先での Maintainer を backend 用の PAT に持たせたくないときに分ける）
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
readonly STEP_DIR="${REPO_ROOT}/scripts/setup-gcp-test"
readonly LIB_DIR="${STEP_DIR}/lib"

DRY_RUN=0

# 実行順。ファイル名は <ステップ名>.sh 。
readonly STEPS=(
  preflight
  enable-apis
  bootstrap-global
  verify-impersonation
  bootstrap-runner-token
  bootstrap-alert-token
  apply-infra
  delegate-dns
  init-vault
  put-vault-secrets
  create-db-roles
  verify-runner
  apply-kong
  apply-kubernetes-ci
  register-analytics-datasource
  put-kubecost-alerts
  enable-scc
  enable-schedules
)

# shellcheck source=scripts/setup-gcp-test/lib/common.sh
source "${LIB_DIR}/common.sh"
# shellcheck source=scripts/setup-gcp-test/lib/config.sh
source "${LIB_DIR}/config.sh"
# AWS 版の setup スクリプトと共有する Runner の作成・検査（GitLab API の呼び出しと時刻の比較）。
# shellcheck source=scripts/lib/gitlab-runner.sh
source "${REPO_ROOT}/scripts/lib/gitlab-runner.sh"

# ステップはサブシェルで動かす。cd も export も trap も呼び出し元へ持ち帰らせない。
run_step() {
  local step="$1"
  local script="${STEP_DIR}/${step}.sh"
  [[ -f "$script" ]] || die "ステップが見つかりません: ${step}"

  # preflight を通さず単独ステップで実行するのがこのスクリプトの想定ユースケース
  # （list で並べて途中から再開できることが売り）。python3 や curl が無いと
  # 「JSON が空」に近い分かりにくい失敗になるため、どのステップでも先に確認する。
  require_cmd "${REQUIRED_CMDS[@]}"

  hr
  log "=== ${step} ==="
  hr

  # preflight ではなくここに置く。実際に GCP を叩くのは apply-infra や
  # bootstrap-runner-token のほうで、preflight に置くと危険が生じる経路では走らない。
  # リポジトリ内のファイルを読むだけなので認証も外部コマンドも要らない。
  #
  # identity（SA・project）と環境名は別の軸。環境名がずれると Secret 名・VM 名・
  # KMS prefix・state 名・参照先 root がまとめてずれるため、同じ位置で両方を照合する。
  # 環境名を先に見る。identity の照合は環境 root のファイルを読むので、
  # 参照先が別環境なら identity の判定そのものが無意味になる。
  assert_gcp_environment_matches "$TF_INFRA_DIR"
  assert_ci_sa_identity_matches "$TF_GLOBAL_DIR" "$TF_INFRA_DIR" "$TF_K8S_DIR"

  (
    set -euo pipefail
    # shellcheck source=/dev/null
    source "$script"
    step_main
  )
}

# ヘッダーコメントをそのまま出す。行番号で範囲を指定すると、ヘッダーを1行増やした
# だけで set -euo pipefail が --help の出力に混ざる（実際に混ざっていた）。
# 2行目から連続するコメント行が切れたところで止めれば、増減しても壊れない。
usage() {
  local line
  while IFS= read -r line; do
    [[ "$line" == "#"* ]] || break
    line="${line#\#}"
    printf '%s\n' "${line# }"
  done < <(tail -n +2 "${BASH_SOURCE[0]}")
}

main() {
  local target=""
  local arg

  for arg in "$@"; do
    # shellcheck disable=SC2034  # DRY_RUN は common.sh の run() がサブシェル内で参照する
    case "$arg" in
      --dry-run) DRY_RUN=1 ;;
      -h|--help) usage; exit 0 ;;
      *)         target="$arg" ;;
    esac
  done

  local step
  case "$target" in
    ""|list)
      for step in "${STEPS[@]}"; do printf '  %s\n' "$step"; done
      ;;
    all)
      for step in "${STEPS[@]}"; do run_step "$step"; done
      hr
      ok "全ステップが完了しました"
      ;;
    *)
      # 実行順に無い名前を弾く。打ち間違いで静かに何もしないのを防ぐ。
      for step in "${STEPS[@]}"; do
        if [[ "$step" == "$target" ]]; then
          run_step "$target"
          return 0
        fi
      done
      die "不明なステップ: ${target}（list で一覧を出せます）"
      ;;
  esac
}

main "$@"
