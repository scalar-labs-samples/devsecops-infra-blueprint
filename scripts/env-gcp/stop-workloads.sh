#!/bin/bash
#
# ノードを落とす前に、ノードの上の Pod を先に消す。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。

# ノードプールをいきなり 0 にすると、Kyverno の Pod が他の Pod と一緒に退避される。
# Kyverno の webhook は Pod の DELETE を failurePolicy=Fail で見ているため、Kyverno が
# 居なくなった後は kubelet が出す最終の DELETE が全部拒否され、Pod が消えず、GKE は
# ノードの削除を最大 1 時間待つ（実測。kubelet のログに
# "failed calling webhook validate.kyverno.svc-fail ... no endpoints available"）。
# webhook の持ち主が生きているうちに、それ以外の Pod の削除を終わらせる。
: "${ENV_EVACUATE_TIMEOUT:=600}"
: "${ENV_EVACUATE_INTERVAL:=15}"
# terminationGracePeriodSeconds が長い Pod（velero は 3600）に夜間停止を待たせない。
readonly ENV_EVACUATE_GRACE=60

# 最後まで残す namespace を1行ずつ出す。
#
# Pod の DELETE を failurePolicy=Fail で見ている webhook の Service がある namespace と、
# kube-system（API サーバーから webhook へ届く経路の konnectivity-agent が居る）。
# namespace 名を写さず webhook の設定から引く。fail-closed な webhook が増えても追従する。
keep_namespaces() {
  local json
  json="$(kubectl get validatingwebhookconfigurations -o json)" || return 1
  python3 -c '
import json, sys
keep = {"kube-system"}
for cfg in json.load(sys.stdin)["items"]:
    for w in cfg.get("webhooks", []):
        service = w.get("clientConfig", {}).get("service")
        if not service or w.get("failurePolicy") != "Fail":
            continue
        for r in w.get("rules", []):
            ops, res = r.get("operations", []), r.get("resources", [])
            if ("DELETE" in ops or "*" in ops) and any(x in ("pods", "*", "pods/*", "*/*") for x in res):
                keep.add(service["namespace"])
print("\n".join(sorted(keep)))
' <<<"$json"
}

# ノードに載っていて、先に消す Pod を「namespace<TAB>名前」で出す。
# DaemonSet の Pod は消してもすぐ同じノードに戻るので対象にしない。
evacuees() {
  local keep pods
  keep="$(keep_namespaces)" || return 1
  pods="$(kubectl get pods -A -o json)" || return 1
  KEEP="$keep" python3 -c '
import json, os, sys
keep = set(os.environ["KEEP"].split())
for p in json.load(sys.stdin)["items"]:
    meta = p["metadata"]
    if not p["spec"].get("nodeName") or meta["namespace"] in keep:
        continue
    if any(o.get("kind") == "DaemonSet" for o in meta.get("ownerReferences") or []):
        continue
    print(meta["namespace"], meta["name"], sep="\t")
' <<<"$pods"
}

evacuated() {
  local rest
  rest="$(evacuees)" || return 1
  [[ -z "$rest" ]]
}

step_main() {
  if ! gke_cluster_exists; then
    warn "クラスタ $(env_cluster_name) がありません（環境が未構築）。Pod の退避は飛ばします"
    return 0
  fi
  require_cmd kubectl

  local nodes node
  nodes="$(kubectl get nodes -o name)" \
    || die "kubectl でノードを取得できませんでした（kubeconfig と、GKE のコントロールプレーンに届く場所かを確認してください）"
  if [[ -z "$nodes" ]]; then
    ok "ノードが 0 台のため退避する Pod は無い"
    return 0
  fi

  # 消した Pod が同じノードで作り直されないようにする。ノードごと消えるので戻す処理は要らないが、
  # 途中で失敗してノードが残った場合は start-gke が uncordon する。
  while IFS= read -r node; do
    run kubectl cordon "$node"
  done <<<"$nodes"

  local keep targets ns name
  keep="$(keep_namespaces)" || die "webhook の設定を取得できませんでした（kubectl get validatingwebhookconfigurations）"
  log "最後まで残す namespace: $(tr '\n' ' ' <<<"$keep")"
  targets="$(evacuees)" || die "Pod の一覧を取得できませんでした（kubectl get pods -A）"
  if [[ -z "$targets" ]]; then
    ok "退避する Pod は無い"
    return 0
  fi

  log "$(grep -c '' <<<"$targets") 個の Pod を消す"
  while IFS=$'\t' read -r ns name; do
    run kubectl delete pod -n "$ns" "$name" --wait=false --grace-period="$ENV_EVACUATE_GRACE"
  done <<<"$targets"

  if ! wait_until "ノードの上の Pod が消える" "$ENV_EVACUATE_TIMEOUT" "$ENV_EVACUATE_INTERVAL" evacuated; then
    err "消えなかった Pod:"
    evacuees >&2 || err "kubectl で一覧を取得できませんでした"
    die "Pod が ${ENV_EVACUATE_TIMEOUT} 秒以内に消えませんでした（このままノードプールを 0 にすると GKE がノードの削除を最大 1 時間待ちます）"
  fi

  ok "ノードの上の Pod を消した"
}
