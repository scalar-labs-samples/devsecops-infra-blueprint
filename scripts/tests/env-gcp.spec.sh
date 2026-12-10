#!/bin/bash
# scripts/env-gcp.sh（GCP 環境の停止・起動）が、止める順序・冪等性・異常系を守っているか確認する。
# 使用方法: ./scripts/tests/env-gcp.spec.sh
#
# 前提: gcloud / kubectl はスタブするため GCP 認証は不要。
# スタブは状態（ノードプール・Cloud SQL）をファイルに持ち、変更系の呼び出しを記録する。
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
SUT="${ROOT}/scripts/env-gcp.sh"
CI_FILE="${ROOT}/.gitlab-ci.yml"

indent() { while IFS= read -r line; do printf '       | %s\n' "$line"; done <<<"$1"; }
pass=0; fail=0
check_names=""

# check がまるごと消えても「0 failed」で緑になるため、実行件数を固定する。
# check を増減したらこの数も更新すること。
readonly EXPECTED_CHECKS=82

#   want_re に "!..." を渡すと「その文字列が出ないこと」の検査になる。空文字は禁止。
check() {
  local name="$1" want_rc="$2" want_re="$3"; shift 3
  check_names+="${name}"$'\n'
  if [[ -z "$want_re" ]]; then
    printf '\033[0;31mBUG \033[0m %s: 期待出力が空\n' "$name"; fail=$((fail+1)); return
  fi
  local out rc ok_rc=0 ok_re=0
  out=$("$@" 2>&1); rc=$?
  if [[ "$want_rc" == "nonzero" ]]; then (( rc != 0 )) && ok_rc=1; else (( rc == want_rc )) && ok_rc=1; fi
  if [[ "${want_re:0:1}" == "!" ]]; then
    grep -qE -- "${want_re:1}" <<<"$out" || ok_re=1
  else
    grep -qE -- "$want_re" <<<"$out" && ok_re=1
  fi
  if (( ok_rc && ok_re )); then
    printf '\033[0;32mPASS\033[0m %s (rc=%d)\n' "$name" "$rc"; pass=$((pass+1))
  else
    printf '\033[0;31mFAIL\033[0m %s (rc=%d, 期待 rc=%s, 期待出力 /%s/)\n' "$name" "$rc" "$want_rc" "$want_re"
    indent "${out}"; fail=$((fail+1))
  fi
}

expect_eq() {
  local name="$1" want="$2" have="$3"
  check_names+="${name}"$'\n'
  if [[ "$want" == "$have" ]]; then
    printf '\033[0;32mPASS\033[0m %s\n' "$name"; pass=$((pass+1))
  else
    printf '\033[0;31mFAIL\033[0m %s\n' "$name"
    printf '       期待:\n'; indent "$want"
    printf '       実測:\n'; indent "$have"
    fail=$((fail+1))
  fi
}

# ---------------------------------------------------------------- スタブ

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "${WORK}/bin"

# 状態ファイル:
#   cluster   在れば「クラスタがある」
#   pools     名前<TAB>true|false
#   sql       名前<TAB>activationPolicy<TAB>state
#   calls     変更系の呼び出し（1行1回）
# STUB_FAIL に一致する引数の呼び出しは認証切れを装って落ちる。
# STUB_STUCK_AUTOSCALING=1 なら --enable-autoscaling が成功を返すのに有効にならない。
cat > "${WORK}/bin/gcloud" <<'STUB'
#!/bin/bash
args="$*"
if [[ -n "${STUB_FAIL:-}" && "$args" == *"$STUB_FAIL"* ]]; then
  echo "ERROR: (gcloud) Reauthentication required." >&2; exit 1
fi
pool=""; policy=""
for a in "$@"; do
  case "$a" in
    --node-pool=*) pool="${a#*=}" ;;
    --activation-policy=*) policy="${a#*=}" ;;
  esac
done
set_pool() {
  awk -F'\t' -v OFS='\t' -v p="$1" -v v="$2" '$1 == p { $2 = v } { print }' "${STUB_DIR}/pools" > "${STUB_DIR}/pools.new" \
    && mv "${STUB_DIR}/pools.new" "${STUB_DIR}/pools"
}
case "$args" in
  "container clusters list"*)
    [[ -f "${STUB_DIR}/cluster" ]] && echo "my-infra-test-cluster"; exit 0 ;;
  "container node-pools list"*)
    python3 -c '
import json, sys
print(json.dumps([{"name": n, "autoscaling": {"enabled": e == "true"}}
                  for n, e in (l.rstrip("\n").split("\t") for l in open(sys.argv[1]))]))' "${STUB_DIR}/pools"; exit 0 ;;
  "container operations list"*) exit 0 ;;
  "container clusters update"*"--no-enable-autoscaling"*)
    echo "$args" >> "${STUB_DIR}/calls"; set_pool "$pool" false; exit 0 ;;
  "container clusters update"*"--enable-autoscaling"*)
    echo "$args" >> "${STUB_DIR}/calls"
    [[ -n "${STUB_STUCK_AUTOSCALING:-}" ]] || set_pool "$pool" true; exit 0 ;;
  "container clusters resize"*)
    echo "$args" >> "${STUB_DIR}/calls"
    # system を 0 にしたらノードが消える。STUB_NODE_STAYS=1 なら残る（リサイズ後に増設が反映された形）。
    [[ "$args" == *"--node-pool=system --num-nodes=0"* && -z "${STUB_NODE_STAYS:-}" ]] && : > "${STUB_DIR}/nodes"
    exit 0 ;;
  "sql instances list"*)
    cat "${STUB_DIR}/sql"; exit 0 ;;
  # STUB_SQL_BUSY に名前を入れたインスタンスは、操作が終わらないまま残る。
  "sql operations list"*)
    for a in "$@"; do
      [[ "$a" == "--instance=${STUB_SQL_BUSY:-__none__}" ]] && echo "operation-busy"
    done
    exit 0 ;;
  "sql instances patch"*)
    echo "$args" >> "${STUB_DIR}/calls"
    # 実物と同じく NEVER で STOPPED、ALWAYS で RUNNABLE になる。STUB_SQL_STUCK=1 なら state が変わらない。
    st=""; [[ -n "${STUB_SQL_STUCK:-}" ]] || { [[ "$policy" == "NEVER" ]] && st=STOPPED || st=RUNNABLE; }
    awk -F'\t' -v OFS='\t' -v n="$4" -v v="$policy" -v st="$st" '$1 == n { $2 = v; if (st != "") $3 = st } { print }' \
      "${STUB_DIR}/sql" > "${STUB_DIR}/sql.new" && mv "${STUB_DIR}/sql.new" "${STUB_DIR}/sql"; exit 0 ;;
esac
echo "stub gcloud: 想定外の呼び出し: $args" >&2; exit 64
STUB

# kubectl は ${STUB_DIR}/nodes.json などをそのまま返す。delete pod は pods.json から消す。
# STUB_STUCK_PODS=1 なら delete pod が成功を返すのに Pod が消えない（webhook に拒否され続ける形）。
cat > "${WORK}/bin/kubectl" <<'STUB'
#!/bin/bash
if [[ -n "${STUB_FAIL:-}" && "$*" == *"$STUB_FAIL"* ]]; then
  echo "Unable to connect to the server" >&2; exit 1
fi
case "$*" in
  "get nodes -o json") cat "${STUB_DIR}/nodes.json" ;;
  "get nodes -o name") cat "${STUB_DIR}/nodes" ;;
  "get pods -A -o json") cat "${STUB_DIR}/pods.json" ;;
  "get daemonsets -A -o json") cat "${STUB_DIR}/daemonsets.json" ;;
  "get validatingwebhookconfigurations -o json") cat "${STUB_DIR}/webhooks.json" ;;
  "get externalsecrets -A -o json") cat "${STUB_DIR}/externalsecrets.json" ;;
  "get pods -n vault -l app.kubernetes.io/name=vault,component=server -o name") cat "${STUB_DIR}/vault-pods" ;;
  "get pods -n vault -l app.kubernetes.io/name=vault,component=server,vault-initialized=true,vault-sealed=false -o name") cat "${STUB_DIR}/vault-ready-pods" ;;
  "cordon "*|"uncordon "*) echo "kubectl $*" >> "${STUB_DIR}/calls" ;;
  "delete pod -n "*)
    echo "kubectl $*" >> "${STUB_DIR}/calls"
    [[ -n "${STUB_STUCK_PODS:-}" ]] || python3 -c '
import json, sys
path, ns, name = sys.argv[1:4]
d = json.load(open(path))
d["items"] = [p for p in d["items"] if (p["metadata"]["namespace"], p["metadata"]["name"]) != (ns, name)]
json.dump(d, open(path, "w"))' "${STUB_DIR}/pods.json" "$4" "$5" ;;
  *) echo "stub kubectl: 想定外の呼び出し: $*" >&2; exit 64 ;;
esac
STUB
chmod +x "${WORK}/bin/gcloud" "${WORK}/bin/kubectl"

# 稼働中の状態に戻す。
reset_running() {
  rm -rf "${WORK}/state"; mkdir -p "${WORK}/state"
  : > "${WORK}/state/cluster"
  : > "${WORK}/state/calls"
  printf 'app\ttrue\nsystem\tfalse\n' > "${WORK}/state/pools"
  printf 'my-infra-test-app-db\tALWAYS\tRUNNABLE\nmy-infra-test-analytics-catalog-db\tALWAYS\tRUNNABLE\n' > "${WORK}/state/sql"
  cat > "${WORK}/state/nodes.json" <<'JSON'
{"items":[{"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}
JSON
  echo "node/system-1" > "${WORK}/state/nodes"
  # kong-0 と eso-webhook-0 は先に消す対象（後者の webhook は failurePolicy=Ignore で、居なくても DELETE を止めない）。
  # kyverno（fail-closed な webhook の持ち主）・kube-system・DaemonSet は残す。
  cat > "${WORK}/state/pods.json" <<'JSON'
{"items":[
 {"metadata":{"namespace":"kong","name":"kong-0","ownerReferences":[{"kind":"StatefulSet"}]},"spec":{"nodeName":"system-1"},"status":{"phase":"Running","containerStatuses":[{"ready":true}]}},
 {"metadata":{"namespace":"external-secrets","name":"eso-webhook-0","ownerReferences":[{"kind":"ReplicaSet"}]},"spec":{"nodeName":"system-1"},"status":{"phase":"Running","containerStatuses":[{"ready":true}]}},
 {"metadata":{"namespace":"kyverno","name":"kyverno-admission-0","ownerReferences":[{"kind":"ReplicaSet"}]},"spec":{"nodeName":"system-1"},"status":{"phase":"Running","containerStatuses":[{"ready":true}]}},
 {"metadata":{"namespace":"kube-system","name":"konnectivity-agent-0","ownerReferences":[{"kind":"ReplicaSet"}]},"spec":{"nodeName":"system-1"},"status":{"phase":"Running","containerStatuses":[{"ready":true}]}},
 {"metadata":{"namespace":"monitoring","name":"alloy-x","ownerReferences":[{"kind":"DaemonSet"}]},"spec":{"nodeName":"system-1"},"status":{"phase":"Running","containerStatuses":[{"ready":true}]}},
 {"metadata":{"namespace":"default","name":"old-job"},"spec":{},"status":{"phase":"Failed"}}
]}
JSON
  cat > "${WORK}/state/webhooks.json" <<'JSON'
{"items":[
 {"webhooks":[{"failurePolicy":"Fail","clientConfig":{"service":{"namespace":"kyverno"}},"rules":[{"operations":["CREATE","DELETE"],"resources":["pods"]}]}]},
 {"webhooks":[{"failurePolicy":"Ignore","clientConfig":{"service":{"namespace":"external-secrets"}},"rules":[{"operations":["*"],"resources":["*"]}]}]},
 {"webhooks":[{"failurePolicy":"Fail","clientConfig":{"url":"https://example.invalid"},"rules":[{"operations":["DELETE"],"resources":["*"]}]}]}
]}
JSON
  cat > "${WORK}/state/daemonsets.json" <<'JSON'
{"items":[{"metadata":{"namespace":"monitoring","name":"alloy"},"status":{"desiredNumberScheduled":1,"numberReady":1}}]}
JSON
}

# 停止済みの状態にする。
reset_stopped() {
  reset_running
  printf 'app\tfalse\nsystem\tfalse\n' > "${WORK}/state/pools"
  printf 'my-infra-test-app-db\tNEVER\tSTOPPED\nmy-infra-test-analytics-catalog-db\tNEVER\tSTOPPED\n' > "${WORK}/state/sql"
  : > "${WORK}/state/nodes"
}

# env -i で作る。手元の GCP_ENVIRONMENT や DRY_RUN が混ざらないようにする。
in_env() {
  env -i PATH="${WORK}/bin:/usr/local/bin:/usr/bin:/bin" HOME="$WORK" STUB_DIR="${WORK}/state" \
    VERIFY_NODES_TIMEOUT=1 VERIFY_WORKLOADS_TIMEOUT=1 VERIFY_INTERVAL=1 \
    ENV_GKE_IDLE_TIMEOUT=1 ENV_GKE_IDLE_INTERVAL=1 ENV_SQL_TIMEOUT=1 ENV_SQL_INTERVAL=1 \
    ENV_EVACUATE_TIMEOUT=1 ENV_EVACUATE_INTERVAL=1 ENV_NODES_GONE_TIMEOUT=1 ENV_NODES_GONE_INTERVAL=1 "$@"
}

# 変更系の呼び出しを、検査に要る部分だけに縮めて並べる。
calls() {
  sed -E 's/ --project=[^ ]+//; s/ --region=[^ ]+//; s/ --quiet//; s/ my-infra-test-cluster//' "${WORK}/state/calls"
}

# ---------------------------------------------------------------- 引数

check "引数: 無しは落ちる" nonzero "stop か start を指定してください" in_env "$SUT"
check "引数: 不明な引数は落ちる" nonzero "不明な引数: restart" in_env "$SUT" restart
check "引数: stop と start の同時指定は落ちる" nonzero "どちらか1つだけ" in_env "$SUT" stop start
check "引数: --help は使い方を出す" 0 "env-gcp.sh stop" in_env "$SUT" --help
# config.sh の test 限定の門は外れている。production を夜間に止めるのを防ぐのは env-gcp.sh 自身の
# ガードだけ。落ちるのが config.sh ではなく env-gcp.sh 自身のガードであることまで見る。
check "引数: production は env-gcp.sh 自身が拒む" nonzero "env-gcp.sh は test staging のいずれかの環境でしか動かしません" \
  in_env GCP_ENVIRONMENT=production "$SUT" stop
check "引数: 未知の環境も env-gcp.sh 自身が拒む" nonzero "env-gcp.sh は test staging のいずれかの環境でしか動かしません" \
  in_env GCP_ENVIRONMENT=dev "$SUT" stop

# staging は env-gcp.sh 自身のガードを通る。その先（環境 root が無い、tfvars の読み取り）で
# 落ちるかどうかはここの関心ではないので、自身のガードの文言が出たかだけを見て、終了コードは問わない。
guard_verdict() {
  local out
  out="$(in_env GCP_ENVIRONMENT="$1" "$SUT" stop --dry-run 2>&1)" || true
  if grep -qF "env-gcp.sh は" <<<"$out" && grep -qF "でしか動かしません" <<<"$out"; then
    echo "拒否"
  else
    echo "通過"
  fi
}
expect_eq "引数: staging は env-gcp.sh 自身のガードを通る" "通過" "$(guard_verdict staging)"
expect_eq "引数: test は env-gcp.sh 自身のガードを通る" "通過" "$(guard_verdict test)"
expect_eq "引数: production は env-gcp.sh 自身のガードで拒否される" "拒否" "$(guard_verdict production)"

# ---------------------------------------------------------------- stop

reset_running
check "stop: 稼働中から止められる" 0 "停止した" in_env "$SUT" stop
# Pod を先に消すのは、webhook の持ち主（kyverno）が生きているうちに削除を終わらせるため。
# kyverno・kube-system・DaemonSet の Pod は消さない。
# オートスケールを Pod の削除より先に切るのは、消した Pod を載せるためにノードが増やされないようにするため。
expect_eq "stop: オートスケールを切り、Pod を消し、Cloud SQL を止め、system を最後に 0 にする" \
"container clusters update --node-pool=app --no-enable-autoscaling
kubectl cordon node/system-1
kubectl delete pod -n kong kong-0 --wait=false --grace-period=60
kubectl delete pod -n external-secrets eso-webhook-0 --wait=false --grace-period=60
sql instances patch my-infra-test-app-db --activation-policy=NEVER --async
sql instances patch my-infra-test-analytics-catalog-db --activation-policy=NEVER --async
container clusters resize --node-pool=app --num-nodes=0
container clusters resize --node-pool=system --num-nodes=0" "$(calls)"

reset_stopped
check "stop: 2回目も成功する" 0 "既に activationPolicy=NEVER" in_env "$SUT" stop
expect_eq "stop: 2回目は Pod・オートスケール・Cloud SQL を触らない" \
"container clusters resize --node-pool=app --num-nodes=0
container clusters resize --node-pool=system --num-nodes=0" "$(calls)"

reset_running
check "stop: --dry-run は何も変えない" 0 "DRY" in_env "$SUT" stop --dry-run
expect_eq "stop: --dry-run は変更系を呼ばない" "" "$(calls)"

reset_running; rm -f "${WORK}/state/cluster"; : > "${WORK}/state/sql"
check "stop: 環境が無ければ飛ばして成功する" 0 "環境が未構築" in_env "$SUT" stop
expect_eq "stop: 環境が無ければ変更系を呼ばない" "" "$(calls)"

# 認証切れを「環境が無い」に丸めると、止まっていないのに毎晩緑になる。
reset_running
check "stop: クラスタ一覧の失敗は未構築に丸めない" nonzero "GKE クラスタの一覧を取得できませんでした" \
  in_env STUB_FAIL="container clusters list" "$SUT" stop
reset_running
check "stop: Cloud SQL 一覧の失敗は未構築に丸めない" nonzero "Cloud SQL の一覧を取得できませんでした" \
  in_env STUB_FAIL="sql instances list" "$SUT" stop
reset_running
check "stop: Cloud SQL 一覧の失敗で「止めた」と言わない" nonzero "!Cloud SQL を止めた" \
  in_env STUB_FAIL="sql instances list" "$SUT" stop

# Pod が消えないままノードを落とすと GKE が最大 1 時間待つ。残りは止めたうえで失敗を返す。
reset_running
check "stop: Pod が消えなければ名前を出して落ちる" nonzero "kong[[:space:]]+kong-0" in_env STUB_STUCK_PODS=1 "$SUT" stop
reset_running
check "stop: Pod が消えなくても残りのステップは実行する" nonzero "失敗したステップ: stop-workloads" in_env STUB_STUCK_PODS=1 "$SUT" stop
expect_eq "stop: Pod が消えなくても Cloud SQL とノードプールは止める" "5" \
  "$(calls | grep -c -E '^(sql instances patch|container clusters)')"
reset_running
check "stop: kubectl が届かなければ落ちる" nonzero "kubectl でノードを取得できませんでした" \
  in_env STUB_FAIL="get nodes -o name" "$SUT" stop
reset_running
check "stop: webhook の設定を読めなければ Pod を消さない" nonzero "webhook の設定を取得できませんでした" \
  in_env STUB_FAIL="get validatingwebhookconfigurations" "$SUT" stop
expect_eq "stop: webhook の設定を読めなければ delete pod を呼ばない" "0" "$(calls | grep -c 'delete pod')"

# 止めた Cloud SQL は STOPPED になる。activationPolicy だけ見て「止めた」と言わない。
reset_running
check "stop: Cloud SQL が STOPPED にならなければ落ちる" nonzero "Cloud SQL が 1 秒以内に STOPPED になりませんでした" \
  in_env STUB_SQL_STUCK=1 "$SUT" stop
reset_stopped
check "start: Cloud SQL が RUNNABLE にならなければ落ちる" nonzero "Cloud SQL が 1 秒以内に RUNNABLE になりませんでした" \
  in_env STUB_SQL_STUCK=1 "$SUT" start

# ALWAYS にした直後から state は RUNNABLE を返すが、操作が終わるまで接続できない。
reset_stopped
check "start: Cloud SQL の操作が終わるまでノードを戻さない" nonzero "Cloud SQL が 1 秒以内に RUNNABLE になりませんでした" \
  in_env STUB_SQL_BUSY=my-infra-test-app-db "$SUT" start
expect_eq "start: Cloud SQL の操作が終わらなければ GKE を触らない" "0" "$(calls | grep -c '^container')"
reset_running; printf 'my-infra-test-app-db\tNEVER\tSTOPPED\nmy-infra-test-analytics-catalog-db\tNEVER\tSTOPPED\n' > "${WORK}/state/sql"
check "stop: 既に NEVER でも前回の操作が終わっていなければ待つ" nonzero "Cloud SQL が 1 秒以内に STOPPED になりませんでした" \
  in_env STUB_SQL_BUSY=my-infra-test-app-db "$SUT" stop

# オートスケールを切れなかったなら、0 にしても増やし直されるのでリサイズしない。
reset_running
check "stop: オートスケールを切れなければノードプールを 0 にしない" nonzero "オートスケールが有効なままです" \
  in_env STUB_FAIL="--no-enable-autoscaling" "$SUT" stop
expect_eq "stop: オートスケールを切れなければリサイズを呼ばない" "0" "$(calls | grep -c 'clusters resize')"

# リサイズが成功してもノードが残ることがある。1 回だけやり直し、それでも残れば落ちる。
reset_running
check "stop: リサイズ後もノードが残れば落ちる" nonzero "ノードが 0 台になりません" in_env STUB_NODE_STAYS=1 "$SUT" stop
expect_eq "stop: ノードが残ればリサイズを 1 回だけやり直す" "4" "$(calls | grep -c 'clusters resize')"
reset_running
check "stop: ノードが 0 台になったことまで確かめる" 0 "GKE のノードを 0 台にした" in_env "$SUT" stop

# ---------------------------------------------------------------- start

reset_stopped
check "start: 停止中から起こせる" 0 "起動した" in_env "$SUT" start
expect_eq "start: Cloud SQL を先に起こし、tfvars の値でプールを戻す" \
"sql instances patch my-infra-test-app-db --activation-policy=ALWAYS --async
sql instances patch my-infra-test-analytics-catalog-db --activation-policy=ALWAYS --async
container clusters resize --node-pool=system --num-nodes=1
container clusters update --node-pool=app --enable-autoscaling --total-min-nodes=0 --total-max-nodes=1 --location-policy=ANY" "$(calls)"

reset_running
check "start: 稼働中に流しても成功する" 0 "既にオートスケール有効" in_env "$SUT" start
expect_eq "start: 稼働中は system の台数指定と uncordon だけを流す" \
"container clusters resize --node-pool=system --num-nodes=1
kubectl uncordon node/system-1" "$(calls)"

reset_stopped; rm -f "${WORK}/state/cluster"
check "start: クラスタが無ければ落ちる" nonzero "起こす対象が無い" in_env "$SUT" start
reset_stopped; : > "${WORK}/state/sql"
check "start: Cloud SQL が無ければ落ちる" nonzero "起こす対象が無い" in_env "$SUT" start

# gcloud が成功を返してもオートスケールが切れたままなら、app の Pod は永久に Pending になる。
reset_stopped
check "start: オートスケールが戻らなければ落ちる" nonzero "オートスケールが有効になっていません" \
  in_env STUB_STUCK_AUTOSCALING=1 "$SUT" start

# tfvars に無いプールを total 0〜N として勝手に戻さない。
reset_stopped; printf 'app\tfalse\nbatch\tfalse\nsystem\tfalse\n' > "${WORK}/state/pools"
check "start: tfvars に無いプールは落ちる" nonzero "node_groups ブロックに batch がありません" in_env "$SUT" start

reset_stopped; printf 'app\tfalse\n' > "${WORK}/state/pools"
check "start: system プールが無ければ落ちる" nonzero "ノードプール system がありません" in_env "$SUT" start

# ---------------------------------------------------------------- 起動後の確認

reset_stopped
cat > "${WORK}/state/daemonsets.json" <<'JSON'
{"items":[{"metadata":{"namespace":"monitoring","name":"alloy"},"status":{"desiredNumberScheduled":2,"numberReady":1}}]}
JSON
check "verify: DaemonSet が揃わなければ落ちて名前を出す" nonzero "daemonset monitoring/alloy ready=1/2" in_env "$SUT" start

reset_stopped
cat > "${WORK}/state/pods.json" <<'JSON'
{"items":[{"metadata":{"namespace":"kyverno","name":"kyverno-0","ownerReferences":[{"kind":"ReplicaSet"}]},
 "spec":{"priorityClassName":"high"},"status":{"phase":"Pending"}}]}
JSON
check "verify: Pending の Pod があれば落ちて owner と priorityClass を出す" nonzero \
  "pod kyverno/kyverno-0 phase=Pending owner=ReplicaSet priorityClass=high" in_env "$SUT" start

reset_stopped
cat > "${WORK}/state/pods.json" <<'JSON'
{"items":[{"metadata":{"namespace":"kong","name":"kong-0"},"spec":{},"status":{"phase":"Running","containerStatuses":[{"ready":false}]}}]}
JSON
check "verify: Running でも Ready でなければ落ちる" nonzero "pod kong/kong-0 phase=Running" in_env "$SUT" start

# 実クラスタの Pod 一覧は数 MB になる。環境変数や引数で渡すと上限を超えて判定が毎回失敗する。
reset_stopped
python3 -c '
import json
pad = "x" * 1000
print(json.dumps({"items": [{"metadata": {"namespace": "load", "name": "p%d" % i, "annotations": {"pad": pad}},
    "spec": {}, "status": {"phase": "Running", "containerStatuses": [{"ready": True}]}} for i in range(3000)]}))
' > "${WORK}/state/pods.json"
check "verify: Pod の一覧が数 MB でも判定できる" 0 "全ノードが Ready、全 Pod・全 DaemonSet が揃った" in_env "$SUT" start

reset_stopped; echo '{"items":[]}' > "${WORK}/state/nodes.json"
check "verify: ノードが 0 台なら落ちる" nonzero "ノードが Ready になりません" in_env "$SUT" start

# ---------------------------------------------------------------- 環境ごとの追加の合格条件

# verify-workloads.sh の関数を単体で呼ぶ。staging の環境 root は後の作業まで無く step_main は通らないので、
# step_main ではなく関数を直接見る。
# shellcheck disable=SC2016  # bash -c の中で展開させる
verify_fn() {
  in_env REPO_ROOT="$ROOT" bash -c '
    set -euo pipefail
    DRY_RUN=0
    source "${REPO_ROOT}/scripts/setup-gcp-test/lib/common.sh"
    source "${REPO_ROOT}/scripts/env-gcp/verify-workloads.sh"
    "$@"' _ "$@"
}
# vault_case と同じ状況で、vault_servers_ready が標準エラーに出す理由を見る。
verify_fn_stderr_of_vault() {
  local i all="" ready=""
  for ((i = 0; i < $1; i++)); do all+="pod/vault-${i}"$'\n'; done
  for ((i = 0; i < $2; i++)); do ready+="pod/vault-${i}"$'\n'; done
  printf '%s' "$all" > "${WORK}/state/vault-pods"
  printf '%s' "$ready" > "${WORK}/state/vault-ready-pods"
  verify_fn vault_servers_ready 2>&1 || true
}
# 関数の合否を語に変える（関数自体は何も出力しない）。
verify_verdict() { if verify_fn "$@"; then echo 合格; else echo 不合格; fi; }
check "verify 追加: test は追加の合格条件を持たない" 0 "!." verify_fn verify_extra_checks test
check "verify 追加: staging は追加の合格条件を持たない（第 2 段①で足す）" 0 "!." verify_fn verify_extra_checks staging
check "verify 追加: 知らない環境は落ちる" nonzero "環境 production の追加の合格条件を知りません" verify_fn verify_extra_checks production

reset_stopped
cat > "${WORK}/state/externalsecrets.json" <<'JSON'
{"items":[{"status":{"conditions":[{"type":"Ready","status":"True","reason":"SecretSynced"}]}},
          {"status":{"conditions":[{"type":"Ready","status":"True","reason":"SecretSynced"}]}}]}
JSON
check "verify 追加: 全 ExternalSecret が SecretSynced なら合格" 0 "^合格$" verify_verdict eso_secrets_synced
echo '{"items":[{"status":{"conditions":[{"type":"Ready","status":"False","reason":"SecretSyncedError"}]}}]}' > "${WORK}/state/externalsecrets.json"
check "verify 追加: SecretSyncedError が1件でもあれば落ちる" 0 "^不合格$" verify_verdict eso_secrets_synced
echo '{"items":[]}' > "${WORK}/state/externalsecrets.json"
check "verify 追加: ExternalSecret が 0 件なら落ちる" 0 "^不合格$" verify_verdict eso_secrets_synced
echo '{"items":[{"metadata":{"namespace":"app","name":"db"},"status":{"conditions":[{"type":"Ready","status":"False","reason":"SecretSyncedError"}]}}]}' > "${WORK}/state/externalsecrets.json"
eso_stderr() { verify_fn eso_secrets_synced 2>&1 || true; }
check "verify 追加: 合格しない ExternalSecret の名前を出す" 0 "SecretSynced でない ExternalSecret: app/db" eso_stderr

printf 'pod/vault-0\npod/vault-1\npod/vault-2\n' > "${WORK}/state/vault-pods"
printf 'pod/vault-0\npod/vault-1\npod/vault-2\n' > "${WORK}/state/vault-ready-pods"
check "verify 追加: Vault 3 台が unseal 済みなら合格" 0 "^合格$" verify_verdict vault_servers_ready
printf 'pod/vault-0\npod/vault-1\n' > "${WORK}/state/vault-pods"
check "verify 追加: Vault が 2 台なら落ちる" 0 "^不合格$" verify_verdict vault_servers_ready

# 環境の一覧は env-gcp.sh の ALLOWED_ENVIRONMENTS と verify_extra_checks の 2 か所にある。
# 片方だけ足すと、Cloud SQL と GKE を起こした後の start 末尾で初めて落ちるので、ここで突き合わせる。
allowed_envs_all_known() {
  local line envs env bad=0
  line="$(grep -E '^readonly ALLOWED_ENVIRONMENTS=\(' "$SUT")" || { echo "ALLOWED_ENVIRONMENTS が見つからない"; return 1; }
  envs="$(sed -E 's/^[^(]*\(([^)]*)\).*$/\1/' <<<"$line")"
  [[ -n "$envs" && "$envs" != "$line" ]] || { echo "ALLOWED_ENVIRONMENTS の中身を読めない: ${line}"; return 1; }
  for env in $envs; do
    verify_fn verify_extra_checks "$env" >/dev/null 2>&1 || { echo "verify_extra_checks が ${env} を知らない"; bad=1; }
  done
  (( bad == 0 )) || return 1
  echo "ALLOWED_ENVIRONMENTS（${envs}）はすべて verify_extra_checks が知っている"
}
check "verify 追加: 許可した環境はすべて verify_extra_checks が知っている" 0 "すべて verify_extra_checks が知っている" allowed_envs_all_known

# vault_servers_ready の条件を1つずつ外して落ちることを見る。条件を消しても緑のままになるのを防ぐ。
# 第 1 引数: 全 server Pod の台数、第 2 引数: そのうち初期化済みかつ unseal 済みの台数。
# kubectl exec を使わないことは、stub が exec を想定外として落とすことで担保している。
vault_case() {
  local i all="" ready=""
  for ((i = 0; i < $1; i++)); do all+="pod/vault-${i}"$'\n'; done
  for ((i = 0; i < $2; i++)); do ready+="pod/vault-${i}"$'\n'; done
  printf '%s' "$all" > "${WORK}/state/vault-pods"
  printf '%s' "$ready" > "${WORK}/state/vault-ready-pods"
  verify_verdict vault_servers_ready
}
check "verify 追加: Vault が 1 台でも sealed か未初期化なら落ちる" 0 "^不合格$" vault_case 3 2
check "verify 追加: Vault が 4 台でも落ちる" 0 "^不合格$" vault_case 4 3
check "verify 追加: Vault が落ちる理由を出す" 0 "うち初期化済みかつ unseal 済みが 2 台" \
  verify_fn_stderr_of_vault 3 2

# step_main が verify_extra_checks の返した条件を実際に回すこと。環境の分岐は上で見たので、
# ここでは追加の条件を差し替えて、合格なら通り、不合格なら名前を出して落ちることを見る。
# shellcheck disable=SC2016  # bash -c の中で展開させる
step_with_extra() {
  in_env REPO_ROOT="$ROOT" EXTRA_NAMES="$1" bash -c '
    set -euo pipefail
    DRY_RUN=0
    source "${REPO_ROOT}/scripts/setup-gcp-test/lib/common.sh"
    source "${REPO_ROOT}/scripts/env-gcp/verify-workloads.sh"
    GCP_ENVIRONMENT=test
    fake_ok() { return 0; }
    fake_ng() { echo "理由: 揃っていない" >&2; return 1; }
    verify_extra_checks() { printf "%s\n" $EXTRA_NAMES; }
    step_main'
}
reset_stopped
check "verify 追加: 追加の条件が合格なら step_main も通る" 0 "全ノードが Ready、全 Pod・全 DaemonSet が揃った" step_with_extra "fake_ok"
reset_stopped
check "verify 追加: 追加の条件が落ちたら理由も出す" nonzero "理由: 揃っていない" step_with_extra "fake_ng"
reset_stopped
check "verify 追加: 追加の条件が1つ落ちれば step_main も名前を出して落ちる" nonzero "起動後の確認 fake_ng が合格しません" step_with_extra "fake_ok fake_ng"


# 追加の条件は VERIFY_EXTRA_TIMEOUT を全部で共有する。1 つ目が 4 秒で通り、2 つ目が通らないとき、
# 全体は 6 秒 + 起動の所要で終わる。条件ごとに上限を与える形に戻ると 4 + 6 = 10 秒かかる。
# shellcheck disable=SC2016  # bash -c の中で展開させる
step_with_late() {
  in_env REPO_ROOT="$ROOT" LATE_FILE="${WORK}/late-start" VERIFY_EXTRA_TIMEOUT=6 bash -c '
    set -euo pipefail
    DRY_RUN=0
    source "${REPO_ROOT}/scripts/setup-gcp-test/lib/common.sh"
    source "${REPO_ROOT}/scripts/env-gcp/verify-workloads.sh"
    GCP_ENVIRONMENT=test
    fake_late() { [[ -f "$LATE_FILE" ]] || date +%s > "$LATE_FILE"; (( $(date +%s) - $(cat "$LATE_FILE") >= 4 )); }
    fake_never() { return 1; }
    verify_extra_checks() { printf "fake_late\nfake_never\n"; }
    step_main' >/dev/null 2>&1
}
shared_deadline_elapsed() {
  local t0 t1
  rm -f "${WORK}/late-start"; reset_stopped
  t0="$(date +%s)"; step_with_late || true; t1="$(date +%s)"
  echo "elapsed=$(( t1 - t0 ))"
}
check "verify 追加: 追加の条件は上限を全部で共有する" 0 "^elapsed=([0-8])$" shared_deadline_elapsed

# ---------------------------------------------------------------- tfvars_scalar

cat > "${WORK}/fixture.tfvars" <<'TFVARS'
kubernetes_cluster = {
  inner = {
    system_node_count = 9
  }
  system_node_count = 2 # コメント = "9"
  name              = "abc"
}
node_groups = {
  app = {
    total_max_node_count = 3
    total_max_node_count = 4
  }
  scalar = {
    labels = {
      "workload-type" = "scalar"
      total_max_node_count = 99
    }
    taints = [
      {
        key    = "workload-type"
        effect = "NO_SCHEDULE"
      },
    ]
    location_policy      = "BALANCED"
    total_max_node_count = 5
  }
  tools = {
    # 例: labels = { "a" = "b" } を書くとこうなる
    labels = { "workload-type" = "test-tools" } # 1 行の入れ子
    taints = [{
      key    = "workload-type"
      effect = "NO_SCHEDULE"
    }, {
      key    = "x"
      effect = "NO_EXECUTE"
    }]
    location_policy      = "ANY"
    total_max_node_count = 1
  }
  quoted = {
    note   = "has } brace and # hash"
    taints = [ # }
      # } コメントの閉じ括弧
      { key = "a#b", effect = "NO_SCHEDULE" },
    ]
    location_policy = "BALANCED"
  }
}
TFVARS

# shellcheck disable=SC2016  # bash -c の中で展開させる
scalar() {
  in_env REPO_ROOT="$ROOT" FIXTURE="${WORK}/fixture.tfvars" bash -c '
    set -euo pipefail
    DRY_RUN=0
    source "${REPO_ROOT}/scripts/setup-gcp-test/lib/common.sh"
    source "${REPO_ROOT}/scripts/env-gcp/lib/env.sh"
    "$@"' _ "$@"
}
check "tfvars: 数値を読み、行末コメントの = に釣られない" 0 "^2$" scalar tfvars_count "${WORK}/fixture.tfvars" kubernetes_cluster.system_node_count
check "tfvars: 引用符付きの値も読む" 0 "^abc$" scalar tfvars_scalar "${WORK}/fixture.tfvars" kubernetes_cluster.name
check "tfvars: 数値でなければ落ちる" nonzero "整数ではありません" scalar tfvars_count "${WORK}/fixture.tfvars" kubernetes_cluster.name
check "tfvars: 同じキーが2件あれば落ちる" nonzero "が 2 件です" scalar tfvars_count "${WORK}/fixture.tfvars" node_groups.app.total_max_node_count
check "tfvars: labels / taints の入れ子の後ろのキーも読む" 0 "^BALANCED$" scalar tfvars_scalar "${WORK}/fixture.tfvars" node_groups.scalar.location_policy
check "tfvars: 入れ子の後ろの数値も読む（入れ子の中の同名キーに釣られない）" 0 "^5$" scalar tfvars_count "${WORK}/fixture.tfvars" node_groups.scalar.total_max_node_count
check "tfvars: コメント行の { や 1 行の入れ子、}, { を 1 行に書く形でも後ろのキーを読む" 0 "^ANY$" scalar tfvars_scalar "${WORK}/fixture.tfvars" node_groups.tools.location_policy
check "tfvars: 同じ形の後ろの数値も読む" 0 "^1$" scalar tfvars_count "${WORK}/fixture.tfvars" node_groups.tools.total_max_node_count
check "tfvars: 引用符の中の } # とコメント内の } でも後ろのキーを読む" 0 "^BALANCED$" scalar tfvars_scalar "${WORK}/fixture.tfvars" node_groups.quoted.location_policy
check "tfvars: ブロック直下のキーは入れ子の同名キーに釣られない" 0 "^2$" scalar tfvars_count "${WORK}/fixture.tfvars" kubernetes_cluster.system_node_count
check "tfvars: --optional でもブロックが無ければ落ちる" nonzero "database ブロックがありません" scalar tfvars_scalar --optional "${WORK}/fixture.tfvars" database.tier

# ---------------------------------------------------------------- CI との整合

# スケジュールの ENV_JOB は全クラウド共通で、クラウドは CLOUD で選ぶ。CLOUD を見ない rule が
# 1 本でもあると、CLOUD=gcp のスケジュールが AWS の環境も止める（逆も同じ）。
# ENV_JOB を見る rule を全部拾い、属するジョブごとに CLOUD の条件を照合する。
env_job_rules_select_cloud() {
  local rows
  # shellcheck disable=SC2016  # $ENV_JOB / $CLOUD というリテラルを探す
  rows="$(awk '
    /^[A-Za-z.][^[:space:]]*:[[:space:]]*$/ { job = $1; sub(/:$/, "", job) }
    /\$ENV_JOB ==/ { print job "\t" $0 }
  ' "$CI_FILE")"
  [[ -n "$rows" ]] || { echo "ENV_JOB を見る rule が 1 本も見つからない"; return 1; }
  local job line bad=0 gcp=0
  while IFS=$'\t' read -r job line; do
    if [[ "$job" == *:gcp ]]; then
      gcp=$((gcp + 1))
      # shellcheck disable=SC2016
      [[ "$line" == *'&& $CLOUD == "gcp"'* ]] || { echo "CLOUD=gcp で絞っていない: ${job}: ${line}"; bad=1; }
    else
      # shellcheck disable=SC2016
      [[ "$line" == *'($CLOUD == null || $CLOUD == "" || $CLOUD == "aws")'* ]] \
        || { echo "CLOUD=aws（未指定）で絞っていない: ${job}: ${line}"; bad=1; }
    fi
  done <<<"$rows"
  (( gcp == 2 )) || { echo "env:stop:gcp / env:start:gcp の ENV_JOB の rule が 2 本ではない（${gcp} 本）"; bad=1; }
  (( bad == 0 )) || return 1
  echo "ENV_JOB の rule はすべて CLOUD でクラウドを選んでいる"
}
check "CI: ENV_JOB の rule はすべて CLOUD でクラウドを選ぶ" 0 "すべて CLOUD でクラウドを選んでいる" env_job_rules_select_cloud

# ジョブの timeout で切られると after_script（Slack 通知）が走らない。script と after_script の
# 上限の和を timeout より短くし、イメージの取得・clone の分（2 分以上）を残していることを見る。
script_timeout_leaves_after_script() {
  local job="$1" body timeout script after
  body="$(awk -v j="${job}:" '$0 == j { inj = 1; next } inj && /^[^[:space:]#]/ { inj = 0 } inj' "$CI_FILE")"
  [[ -n "$body" ]] || { echo "${job} が見つからない"; return 1; }
  minutes_of() { sed -nE "s/^[[:space:]]+$1:[[:space:]]*\"?([0-9]+)m\"?[[:space:]]*$/\1/p" <<<"$body"; }
  timeout="$(minutes_of timeout)"; script="$(minutes_of RUNNER_SCRIPT_TIMEOUT)"; after="$(minutes_of RUNNER_AFTER_SCRIPT_TIMEOUT)"
  [[ -n "$timeout" ]] || { echo "${job} に「timeout: <分>m」が無い"; return 1; }
  [[ -n "$script" ]] || { echo "${job} に「RUNNER_SCRIPT_TIMEOUT: <分>m」が無い"; return 1; }
  [[ -n "$after" ]] || { echo "${job} に「RUNNER_AFTER_SCRIPT_TIMEOUT: <分>m」が無い"; return 1; }
  (( script + after + 2 <= timeout )) \
    || { echo "${job}: script ${script} 分 + after_script ${after} 分 が timeout ${timeout} 分に対して 2 分の余裕を残していない"; return 1; }
  echo "${job}: script ${script} 分 + after_script ${after} 分 < timeout ${timeout} 分"
}
check "CI: env:stop:gcp は timeout の前に script を切り、通知を走らせる" 0 "env:stop:gcp: script [0-9]+ 分" script_timeout_leaves_after_script env:stop:gcp
check "CI: env:start:gcp は timeout の前に script を切り、通知を走らせる" 0 "env:start:gcp: script [0-9]+ 分" script_timeout_leaves_after_script env:start:gcp

# RUNNER_SCRIPT_TIMEOUT で切られたときの CI_JOB_STATUS は timedout（failed ではない）。
# 「failed のときだけ」に戻すと、通知がいちばん要る打ち切りの回だけ黙る。
notify_on_any_non_success() {
  local body
  body="$(awk '/^\.env_gcp_notify:/ { inj = 1; next } inj && /^[^[:space:]#]/ { inj = 0 } inj' "$CI_FILE")"
  [[ -n "$body" ]] || { echo ".env_gcp_notify が見つからない"; return 1; }
  # shellcheck disable=SC2016  # ${CI_JOB_STATUS} というリテラルを探す
  grep -qF '[ "${CI_JOB_STATUS}" != "success" ]' <<<"$body" \
    || { echo ".env_gcp_notify が success 以外の全部で通知していない"; return 1; }
  # shellcheck disable=SC2016
  if grep -qE 'CI_JOB_STATUS\}?"? *== *"?(failed|timedout|canceled)|CI_JOB_STATUS\}?"? *= *"?(failed|timedout|canceled)' <<<"$body"; then
    echo ".env_gcp_notify が CI_JOB_STATUS の特定の値だけを見ている"; return 1
  fi
  echo "success 以外で通知する"
}
check "CI: 失敗通知は success 以外の全部で出す" 0 "^success 以外で通知する$" notify_on_any_non_success

# ---------------------------------------------------------------- 集計

# macOS の UTF-8 ロケールの sort / uniq は日本語の check 名を同一とみなすため C ロケールで比べる。
dups="$(LC_ALL=C sort <<<"$check_names" | LC_ALL=C uniq -d | sed '/^$/d')"
if [[ -n "$dups" ]]; then
  printf '\033[0;31mERROR\033[0m check 名が重複している:\n'; indent "$dups"; fail=$((fail+1))
fi
printf '\n%d passed, %d failed\n' "$pass" "$fail"
if (( pass + fail != EXPECTED_CHECKS )); then
  printf '\033[0;31mERROR\033[0m check の実行件数が想定と違う（%d 件 / 期待 %d）\n' "$((pass+fail))" "$EXPECTED_CHECKS" >&2
  exit 1
fi
(( fail == 0 ))
