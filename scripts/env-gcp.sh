#!/bin/bash
# GCP 環境を停止・起動する（GKE ノードプールと Cloud SQL）。
#
# 使用方法:
#   ./scripts/env-gcp.sh stop  [--dry-run]    オートスケールを切り、Pod を消し、Cloud SQL を止め、ノードを 0 台にする
#   ./scripts/env-gcp.sh start [--dry-run]    Cloud SQL を起こし、ノードプールを戻し、Pod が揃うまで待つ
#
# 前提:
#   - gcloud が認証済み（対象 project は terraform/environments/gcp/<環境>/infra/terraform.tfvars から読む）
#   - kubectl が GKE に届くこと（社内 IP か GCP Runner。kubeconfig は取得済みであること）
#
# Runner VM と踏み台 VM はここでは触らない。Compute Engine のインスタンススケジュール
# （environments/gcp/<環境>/infra の instance_schedule）が止めて起こす。
#
# 停止中は Terraform と実態がずれる（ノード数・オートスケール・activationPolicy）。
# 停止中に terraform apply を流すと環境が起きる。
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
readonly STEP_DIR="${REPO_ROOT}/scripts/env-gcp"
readonly SETUP_LIB_DIR="${REPO_ROOT}/scripts/setup-gcp-test/lib"

DRY_RUN=0

# 実行順。ファイル名は <ステップ名>.sh 。
# 途中のステップが失敗しても残りは実行する（止め損ねると一晩課金が続くため）。終了コードは非ゼロにする。
readonly STOP_STEPS=(stop-autoscaling stop-workloads stop-cloudsql stop-gke)
readonly START_STEPS=(start-cloudsql start-gke verify-workloads)

# 止めてよい環境。夜間に止める前提の環境だけを足す。production は足さない。
# staging は AWS staging と同じ夜間停止にする。
# config.sh の test 限定の門は外してある。このスクリプト（停止・起動）で production を
# 夜間に止めないための門は、この許可リストだけ（config.sh は環境 root の有無でしか止めない）。
# 足したら verify-workloads.sh の verify_extra_checks にも、その環境の分を足す（足さないと起動後の確認が落ちる）。
readonly ALLOWED_ENVIRONMENTS=(test staging)

# shellcheck source=scripts/setup-gcp-test/lib/common.sh
source "${SETUP_LIB_DIR}/common.sh"

# config.sh の既定（test）より先に見るため、未指定は test として扱う。
assert_allowed_environment() {
  local want="${GCP_ENVIRONMENT:-test}" env
  for env in "${ALLOWED_ENVIRONMENTS[@]}"; do
    [[ "$want" != "$env" ]] || return 0
  done
  die "env-gcp.sh は ${ALLOWED_ENVIRONMENTS[*]} のいずれかの環境でしか動かしません（GCP_ENVIRONMENT=${want}）。夜間に止める環境を足すなら ALLOWED_ENVIRONMENTS に足してください"
}
assert_allowed_environment

# shellcheck source=scripts/setup-gcp-test/lib/config.sh
source "${SETUP_LIB_DIR}/config.sh"
# shellcheck source=scripts/env-gcp/lib/env.sh
source "${STEP_DIR}/lib/env.sh"

# ステップはサブシェルで動かす。cd も export も trap も呼び出し元へ持ち帰らせない。
run_step() {
  local step="$1"
  local script="${STEP_DIR}/${step}.sh"
  [[ -r "$script" ]] || die "ステップが見つかりません: ${step}"

  hr
  log "=== ${step} ==="
  hr

  (
    set -euo pipefail
    # shellcheck source=/dev/null
    source "$script"
    step_main
  )
}

# ヘッダーコメントをそのまま出す（setup-gcp-test.sh と同じ）。
usage() {
  local line
  while IFS= read -r line; do
    [[ "$line" == "#"* ]] || break
    line="${line#\#}"
    printf '%s\n' "${line# }"
  done < <(tail -n +2 "${BASH_SOURCE[0]}")
}

main() {
  local action=""
  while (( $# )); do
    case "$1" in
      stop|start)
        [[ -z "$action" ]] || die "stop / start はどちらか1つだけ指定してください"
        action="$1" ;;
      --dry-run) DRY_RUN=1 ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "不明な引数: $1" ;;
    esac
    shift
  done
  [[ -n "$action" ]] || { usage >&2; die "stop か start を指定してください"; }

  require_cmd gcloud python3
  assert_gcp_environment_matches "$TF_INFRA_DIR"

  # project と region は tfvars から読む。config.sh の既定値や CI 変数に写すと、
  # tfvars と食い違ったとき別の project を止めに行く。
  GCP_PROJECT_ID="$(tfvars_value "${TF_INFRA_DIR}/terraform.tfvars" project_id)" || exit 1
  GCP_REGION="$(tfvars_value "${TF_INFRA_DIR}/terraform.tfvars" region)" || exit 1

  log "${GCP_ENVIRONMENT} 環境（${GCP_PROJECT_ID} / ${GCP_REGION}）を ${action} する"

  local step rc failed=""
  if [[ "$action" == "stop" ]]; then
    for step in "${STOP_STEPS[@]}"; do
      # `run_step ... || ...` と書くと、サブシェルの中の set -e まで無効になる。
      set +e
      run_step "$step"
      rc=$?
      set -e
      (( rc == 0 )) || failed+=" ${step}"
    done
    [[ -z "$failed" ]] || die "失敗したステップ:${failed}（上のログを確認してください。残りのステップは実行済みです）"
    ok "停止した。Terraform との差分は朝の start で解消する"
  else
    for step in "${START_STEPS[@]}"; do run_step "$step"; done
    ok "起動した"
  fi
}

main "$@"
