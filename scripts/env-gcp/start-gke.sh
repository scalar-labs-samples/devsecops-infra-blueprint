#!/bin/bash
#
# GKE のノードプールを terraform.tfvars の値に戻す。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。

# 戻す値は tfvars から読む。ここに台数を写すと、tfvars を変えた日から
# 「朝の起動のたびに terraform plan に差分が出る」状態になる。
step_main() {
  gke_cluster_exists \
    || die "クラスタ $(env_cluster_name) がありません（起こす対象が無い。環境が未構築ならスケジュールを止めてください）"

  local tfvars="${TF_INFRA_DIR}/terraform.tfvars"
  local pools name autoscaled system_nodes
  pools="$(gke_pools)" || exit 1

  grep -q "^${ENV_SYSTEM_POOL}	" <<<"$pools" \
    || die "ノードプール ${ENV_SYSTEM_POOL} がありません（modules/gcp/kubernetes-cluster のプール名が変わっていないか確認してください）"
  # 引数の中の $(...) は失敗しても set -e で止まらないため、先に受ける。
  system_nodes="$(tfvars_count "$tfvars" kubernetes_cluster.system_node_count)" || exit 1
  gke_resize "$ENV_SYSTEM_POOL" "$system_nodes"

  local min max policy
  while IFS=$'\t' read -r name autoscaled; do
    [[ "$name" != "$ENV_SYSTEM_POOL" ]] || continue
    if [[ "$autoscaled" == "true" ]]; then
      ok "ノードプール ${name}: 既にオートスケール有効"
      continue
    fi

    # 扱えるのは total 指定のプールだけ。per-zone 指定や固定台数のプールが増えたら、
    # 黙って total として戻すのではなくここで止める。
    min="$(tfvars_count --optional "$tfvars" "node_groups.${name}.total_min_node_count")" || exit 1
    max="$(tfvars_count --optional "$tfvars" "node_groups.${name}.total_max_node_count")" || exit 1
    [[ -n "$min" && -n "$max" ]] \
      || die "node_groups.${name} に total_min_node_count / total_max_node_count がありません（このスクリプトは total 指定のオートスケールしか戻せません。scripts/env-gcp/start-gke.sh に戻し方を足してください）"
    policy="$(tfvars_scalar --optional "$tfvars" "node_groups.${name}.location_policy")" || exit 1
    [[ -z "$policy" || "$policy" =~ ^(ANY|BALANCED)$ ]] \
      || die "node_groups.${name}.location_policy が ANY / BALANCED ではありません: ${policy}"

    gke_wait_idle
    log "ノードプール ${name} のオートスケールを戻す（total ${min}〜${max}${policy:+, ${policy}}）"
    # 台数は指定しない。Pending の Pod があれば autoscaler が 0 台から増やす。
    run gcloud container clusters update "$(env_cluster_name)" --project="$GCP_PROJECT_ID" \
      --region="$GCP_REGION" --node-pool="$name" --enable-autoscaling \
      --total-min-nodes="$min" --total-max-nodes="$max" \
      ${policy:+--location-policy="$policy"} --quiet
  done <<<"$pools"

  # stop が途中で失敗してノードが残っていると、cordon されたままで Pod が載らない。
  require_cmd kubectl
  local nodes node
  nodes="$(kubectl get nodes -o name)" \
    || die "kubectl でノードを取得できませんでした（kubeconfig と、GKE のコントロールプレーンに届く場所かを確認してください）"
  while IFS= read -r node; do
    [[ -n "$node" ]] || continue
    run kubectl uncordon "$node"
  done <<<"$nodes"

  if (( DRY_RUN )); then
    return 0
  fi

  # gcloud が成功を返しても、オートスケールが切れたままだと app の Pod は永久に Pending になる。
  pools="$(gke_pools)" || exit 1
  while IFS=$'\t' read -r name autoscaled; do
    [[ "$name" == "$ENV_SYSTEM_POOL" || "$autoscaled" == "true" ]] \
      || die "ノードプール ${name} のオートスケールが有効になっていません（gcloud container node-pools describe ${name} を確認してください）"
  done <<<"$pools"

  ok "GKE のノードプールを戻した"
}
