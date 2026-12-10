#!/bin/bash
#
# ノードプールのオートスケールを切る。停止の最初に行う。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。

# オートスケール有効のプールは、Pending の Pod があれば 0 台からでも増やされる
# （公式: "cluster autoscaler ... can scale up from zero node clusters"）。
# stop-workloads が Pod を消すと作り直された Pod が Pending になるため、その前に切る。
# 後に回すと、消した Pod を載せるために app ノードが 1 台増え、リサイズの後に反映されて
# 停止後もノードが残った（実測）。
step_main() {
  if ! gke_cluster_exists; then
    warn "クラスタ $(env_cluster_name) がありません（環境が未構築）。オートスケールの停止は飛ばします"
    return 0
  fi

  local pools name autoscaled
  pools="$(gke_pools)" || exit 1

  while IFS=$'\t' read -r name autoscaled; do
    [[ "$autoscaled" == "true" ]] || continue
    gke_wait_idle
    log "ノードプール ${name} のオートスケールを切る"
    run gcloud container clusters update "$(env_cluster_name)" --project="$GCP_PROJECT_ID" \
      --region="$GCP_REGION" --node-pool="$name" --no-enable-autoscaling --quiet
  done <<<"$pools"

  ok "オートスケールを切った"
}
