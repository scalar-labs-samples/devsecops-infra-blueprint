#!/bin/bash
#
# 起動後に全ノードが Ready で、全 Pod・全 DaemonSet が揃ったことを確認する。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。

# 夜間停止明けは滞留した Pod が朝1台目のノードに殺到し、priority の低い DaemonSet が
# 行列に負けて永久 Pending になることがある（AWS staging で実績）。gcloud の成功だけでは
# これを検出できないため、Pod まで見る。
# 上書きできるのは spec が待ち時間を縮めるため。運用で変える値ではない。
: "${VERIFY_NODES_TIMEOUT:=900}"
: "${VERIFY_WORKLOADS_TIMEOUT:=1800}"
: "${VERIFY_INTERVAL:=30}"
# 追加の合格条件（Vault・ESO）は、ワークロードが揃った後の確認なので全部で共有する短い上限にする。
# 条件ごとに VERIFY_WORKLOADS_TIMEOUT を与えると、env:start:gcp の RUNNER_SCRIPT_TIMEOUT を超える。
: "${VERIFY_EXTRA_TIMEOUT:=300}"

# ノードが1台以上あり、全台 Ready なら 0。
nodes_ready() {
  local json
  json="$(kubectl get nodes -o json)" || return 1
  python3 -c '
import json, sys
nodes = json.load(sys.stdin)["items"]
def ready(n):
    return any(c["type"] == "Ready" and c["status"] == "True" for c in n["status"].get("conditions", []))
sys.exit(0 if nodes and all(ready(n) for n in nodes) else 1)
' <<<"$json"
}

# 揃っていないものを1行ずつ出す。何も出なければ揃っている。
#
# Failed の Pod は数えない。Spot の回収やノード停止で落ちた Pod は Failed のまま
# GC されるまで残り、起動の成否とは関係なく毎朝ここに並ぶため。
workload_problems() {
  local pods daemonsets
  pods="$(kubectl get pods -A -o json)" || return 1
  daemonsets="$(kubectl get daemonsets -A -o json)" || return 1
  # JSON は標準入力で渡す。環境変数や引数で渡すと、実クラスタの Pod 一覧（数 MB）が
  # 上限を超えて "Argument list too long" になり、判定が毎回失敗する（実測）。
  python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    meta, status = p["metadata"], p.get("status", {})
    phase = status.get("phase")
    if phase in ("Succeeded", "Failed"):
        continue
    statuses = status.get("containerStatuses") or []
    if phase == "Running" and statuses and all(c.get("ready") for c in statuses):
        continue
    owner = (meta.get("ownerReferences") or [{}])[0].get("kind", "-")
    print("pod", meta["namespace"] + "/" + meta["name"], "phase=" + str(phase), "owner=" + owner,
          "priorityClass=" + (p["spec"].get("priorityClassName") or "-"))
' <<<"$pods" || return 1
  python3 -c '
import json, sys
for d in json.load(sys.stdin)["items"]:
    meta, status = d["metadata"], d.get("status", {})
    desired, ready = status.get("desiredNumberScheduled", 0), status.get("numberReady", 0)
    if desired != ready:
        print("daemonset", meta["namespace"] + "/" + meta["name"], "ready=%d/%d" % (ready, desired))
' <<<"$daemonsets"
}

# Vault の server Pod が 3 台あり、全台が初期化済み・unseal 済みなら 0。
# Vault は service_registration "kubernetes" で自分の Pod に vault-initialized / vault-sealed ラベルを付ける
# （values-staging.yaml）。ラベルで見れば pods/exec も Vault の token も要らない。
# raft ストレージであることは Terraform の precondition（modules/kubernetes/vault）が見ている。
# 合格しないときは、落ちた理由を標準エラーに出す（wait_until は出力を捨てるので、最後に step_main が1回だけ見せる）。
vault_servers_ready() {
  local sel="app.kubernetes.io/name=vault,component=server" all ready
  all="$(kubectl get pods -n vault -l "$sel" -o name)" || return 1
  ready="$(kubectl get pods -n vault -l "${sel},vault-initialized=true,vault-sealed=false" -o name)" || return 1
  local n_all n_ready
  n_all="$(grep -c . <<<"$all" || true)"
  n_ready="$(grep -c . <<<"$ready" || true)"
  (( n_all == 3 && n_ready == 3 )) && return 0
  err "Vault の server Pod が ${n_all} 台、うち初期化済みかつ unseal 済みが ${n_ready} 台（3 台とも必要）"
  return 1
}

# ExternalSecret が 1 件以上あり、全件が Ready=True（reason=SecretSynced）なら 0。
# 0 件は「同期できている」ではなく「まだ何も作られていない」ので落とす。
# 対象はクラスタ全体（-A）。無関係な ExternalSecret が 1 件落ちていても不合格になるので、
# 有効化（第 2 段①）の前に、基盤が所有するものだけに絞るか、全体でよいかを決めること。
eso_secrets_synced() {
  local json
  json="$(kubectl get externalsecrets -A -o json)" || return 1
  python3 -c '
import json, sys
items = json.load(sys.stdin)["items"]
def synced(e):
    return any(c.get("type") == "Ready" and c.get("status") == "True" and c.get("reason") == "SecretSynced"
               for c in (e.get("status") or {}).get("conditions", []))
bad = [e.get("metadata", {}).get("namespace", "?") + "/" + e.get("metadata", {}).get("name", "?") for e in items if not synced(e)]
if not items:
    print("ExternalSecret が 1 件もありません", file=sys.stderr)
for b in bad:
    print("SecretSynced でない ExternalSecret:", b, file=sys.stderr)
sys.exit(0 if items and not bad else 1)
' <<<"$json"
}

# 環境ごとの追加の合格条件（関数名を1行ずつ出す）。何も出さないのは「足さないと決めた」環境だけ。
# 環境を足した人が決め忘れないよう、知らない環境は die する。
#   test    : 足さない（Vault は standalone 1 台、ESO の確認は setup-test の範囲）
#   staging : 第 2 段①で vault_servers_ready と eso_secrets_synced を有効にする（Vault HA・ESO が入ってから）
verify_extra_checks() {
  case "$1" in
    test|staging) ;;
    *) die "verify-workloads.sh は環境 $1 の追加の合格条件を知りません（verify_extra_checks に足してください）" ;;
  esac
}

workloads_settled() {
  local problems
  problems="$(workload_problems)" || return 1
  [[ -z "$problems" ]]
}

step_main() {
  require_cmd kubectl

  if (( DRY_RUN )); then
    log "dry-run のためワークロードの確認は飛ばす"
    return 0
  fi

  wait_until "全ノードが Ready" "$VERIFY_NODES_TIMEOUT" "$VERIFY_INTERVAL" nodes_ready \
    || die "ノードが Ready になりません（kubectl get nodes を確認してください。kubectl が API に届かない場合も同じ表示になります）"

  if ! wait_until "全 Pod・全 DaemonSet が揃う" "$VERIFY_WORKLOADS_TIMEOUT" "$VERIFY_INTERVAL" workloads_settled; then
    err "揃っていないワークロード:"
    workload_problems >&2 || err "kubectl で一覧を取得できませんでした"
    die "起動後にワークロードが揃いませんでした（Pending の DaemonSet があれば、同じノードの Pod の requests と priorityClass を確認してください）"
  fi

  # die を親に伝えるため、プロセス置換ではなく変数に受ける。
  local extra check started left
  extra="$(verify_extra_checks "$GCP_ENVIRONMENT")" || exit 1
  started=$SECONDS
  while IFS= read -r check; do
    [[ -n "$check" ]] || continue
    left=$(( VERIFY_EXTRA_TIMEOUT - (SECONDS - started) ))
    (( left > 0 )) || left=1
    if ! wait_until "${check}" "$left" "$VERIFY_INTERVAL" "$check"; then
      err "合格しなかった理由:"
      "$check" >&2 || true
      die "起動後の確認 ${check} が合格しません（kubectl で該当のリソースを確認してください。kubectl が API に届かない場合も同じ表示になります）"
    fi
  done <<<"$extra"

  ok "全ノードが Ready、全 Pod・全 DaemonSet が揃った"
}
