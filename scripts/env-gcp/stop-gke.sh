#!/bin/bash
#
# GKE の全ノードプールを 0 台にし、ノードが本当に 0 台になったことを確かめる。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。

: "${ENV_NODES_GONE_TIMEOUT:=900}"
: "${ENV_NODES_GONE_INTERVAL:=20}"

# リサイズの成功は「ノードが 0 台」を意味しない。オートスケーラが切る前に決めた増設は、
# リサイズの後に反映されることがある（実測）。
nodes_gone() {
  local nodes
  nodes="$(kubectl get nodes -o name)" || return 1
  [[ -z "$nodes" ]]
}

resize_all_to_zero() {
  local pools="$1" name autoscaled
  # system を最後にする。stop-workloads が残した Pod（Kyverno と kube-system）は system に載っている。
  while IFS=$'\t' read -r name autoscaled; do
    [[ "$name" != "$ENV_SYSTEM_POOL" ]] || continue
    gke_resize "$name" 0
  done <<<"$pools"
  gke_resize "$ENV_SYSTEM_POOL" 0
}

step_main() {
  if ! gke_cluster_exists; then
    warn "クラスタ $(env_cluster_name) がありません（環境が未構築）。GKE の停止は飛ばします"
    return 0
  fi
  require_cmd kubectl

  local pools name autoscaled
  pools="$(gke_pools)" || exit 1
  # --dry-run では stop-autoscaling が実際には切っていないので見ない。
  while IFS=$'\t' read -r name autoscaled; do
    [[ "$autoscaled" == "false" ]] || (( DRY_RUN )) \
      || die "ノードプール ${name} のオートスケールが有効なままです（0 にしても増やし直されます。stop-autoscaling のログを確認してください）"
  done <<<"$pools"

  resize_all_to_zero "$pools"

  if (( DRY_RUN )); then
    return 0
  fi

  if ! wait_until "ノードが 0 台になる" "$ENV_NODES_GONE_TIMEOUT" "$ENV_NODES_GONE_INTERVAL" nodes_gone; then
    warn "ノードが残っているため、もう一度 0 台にする"
    resize_all_to_zero "$pools"
    if ! wait_until "ノードが 0 台になる（2回目）" "$ENV_NODES_GONE_TIMEOUT" "$ENV_NODES_GONE_INTERVAL" nodes_gone; then
      err "残っているノード:"
      kubectl get nodes >&2 || err "kubectl でノードを取得できませんでした"
      die "ノードが 0 台になりません（gcloud compute instance-groups managed list で targetSize を確認してください）"
    fi
  fi

  ok "GKE のノードを 0 台にした"
}
