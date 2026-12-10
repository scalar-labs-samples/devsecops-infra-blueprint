#!/bin/bash
#
# env-gcp.sh の共通関数。各ステップがサブシェル内で参照する。
# 単体では実行しない。setup-gcp-test/lib の common.sh / config.sh を読んだ後に source する。
#
# ここで定義する値は各ステップがサブシェル内で参照する。shellcheck からは
# 未使用に見えるため SC2034 をファイル単位で無効にしている。
# shellcheck disable=SC2034

# クラスタ名・DB 名の接頭辞は modules/gcp/* の local.name_prefix（my-infra-<環境>）と同じ規約。
# .gitlab-ci.yml の gke_get_credentials も同じ写しを持つ（setup-gcp-test.spec.sh が照合する）。
env_name_prefix() { printf 'my-infra-%s\n' "$GCP_ENVIRONMENT"; }
env_cluster_name() { printf '%s-cluster\n' "$(env_name_prefix)"; }

# system プールの名前は modules/gcp/kubernetes-cluster の google_container_node_pool.system の
# リテラル。台数の出どころが node_groups ではなく kubernetes_cluster.system_node_count に
# なるため、このプールだけ名前で区別する。
readonly ENV_SYSTEM_POOL="system"

# 上書きできるのは spec が待ち時間を縮めるため。運用で変える値ではない。
: "${ENV_GKE_IDLE_TIMEOUT:=1800}"
: "${ENV_GKE_IDLE_INTERVAL:=20}"
# 起動は 13 分かかった実測がある（停止中に飛ばしたメンテナンスが起動時に当たる日はさらに伸びる）。
: "${ENV_SQL_TIMEOUT:=1800}"
: "${ENV_SQL_INTERVAL:=20}"

# ---------------------------------------------------------------- tfvars

# terraform.tfvars のブロック内から、引用符の有無を問わずスカラーを1つ読む。
#
#   tfvars_scalar [--optional] <ファイル> <ブロック>.<キー>
#   tfvars_scalar [--optional] <ファイル> <ブロック>.<サブブロック>.<キー>
#
# common.sh の tfvars_value は引用符付きの値しか読めず、ネストも1段まで。
# 台数（total_max_node_count = 1）を読むためにこちらを使う。
# --optional はキーが 0 件のとき空を返す。ブロックが無い・2件以上ある、は常に die する。
tfvars_scalar() {
  local optional=0
  if [[ "${1:-}" == "--optional" ]]; then optional=1; shift; fi
  local tfvars="$1" path="$2" rel="${1#"${REPO_ROOT}/"}"
  [[ -r "$tfvars" ]] || die "${rel} を読めません（${path} を確認できません）"

  local block sub="" key rest
  block="${path%%.*}"
  rest="${path#*.}"
  [[ "$rest" != "$path" ]] || die "tfvars_scalar は 'ブロック.キー' か 'ブロック.サブブロック.キー' で呼ぶこと: ${path}"
  if [[ "$rest" == *.* ]]; then
    sub="${rest%%.*}"
    key="${rest#*.}"
  else
    key="$rest"
  fi
  [[ "$key" != *.* ]] || die "tfvars_scalar が読めるネストは2段までです: ${path}"

  # 1行目にブロック（とサブブロック）が見つかったかを出し、2行目以降に該当行を出す。
  # 「ブロックが無い」と「キーが無い」は直す場所が違うので分けて報告する。
  local out
  out="$(awk -v b="$block" -v s="$sub" -v k="$key" '
    BEGIN { open = "[[:space:]]*=[[:space:]]*\\{[[:space:]]*(#.*)?$" }
    !inb && $0 ~ "^" b open { inb = 1; foundb = 1; if (s == "") { ins = 1; depth = 1 }; next }
    inb && /^\}/ { inb = 0; ins = 0; next }
    inb && s != "" && !ins && $0 ~ "^[[:space:]]+" s open { ins = 1; founds = 1; depth = 1; next }
    # サブブロックの中の入れ子（labels = { … } / taints = [ { … } ]）は、行内の括弧を文字単位で数えた
    # 深さで追う。内側の閉じ括弧でサブブロックを閉じると、その後ろのキーが読めなくなる。
    # ブロック直下のキー（s が空）も同じ深さで追い、入れ子の同名キーを拾わない。
    # 引用符の中と # コメントは数えない（コメント行の { や、}, { を 1 行に書く形で深さがずれる）。
    # 括弧の集合は [[{] と []}] と書く（alpine の busybox awk は括弧内の \ を文字として扱うため、[\{\[] では動かない）。
    # HCL の // と /* */ コメントは扱わない（このリポジトリの tfvars に無い。書くと深さがずれるので使わない）。
    ins {
      c = $0; gsub(/"[^"]*"/, "\"\"", c); sub(/[[:space:]]*#.*/, "", c)
      if (c ~ /^[[:space:]]*$/) next
      if (depth == 1 && c ~ "^[[:space:]]+" k "[[:space:]]*=") lines = lines $0 "\n"
      t = c; o = gsub(/[[{]/, "", t); t = c; cl = gsub(/[]}]/, "", t)
      depth += o - cl
      if (depth <= 0) ins = 0
      next
    }
    END { printf "%d %d\n%s", foundb, (s == "" ? 1 : founds), lines }
  ' "$tfvars")" || die "${rel} を読めませんでした（awk が失敗しました。ファイルの権限を確認してください）"

  local found lines
  found="$(head -n 1 <<<"$out")"
  lines="$(tail -n +2 <<<"$out")"
  [[ "${found%% *}" == "1" ]] || die "${rel} に ${block} ブロックがありません"
  [[ "${found##* }" == "1" ]] || die "${rel} の ${block} ブロックに ${sub} がありません"

  local count=0
  [[ -z "$lines" ]] || count="$(grep -c '' <<<"$lines")"
  if (( count == 0 && optional )); then
    return 0
  fi
  (( count == 1 )) || die "${rel} の ${path} が ${count} 件です（1件だけ書かれている前提）"

  # 最初の = より後ろを取り、行末コメントと引用符を外す。
  # 値の形（数値か、決まった語か）は呼び出し側が照合する。
  local value
  value="$(sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]*(#.*)?$//; s/^"([^"]*)"$/\1/' <<<"$lines")"
  [[ -n "$value" ]] || die "${rel} の ${path} の値が空です: ${lines}"
  printf '%s\n' "$value"
}

# tfvars_scalar の結果が非負整数であることまで見る。
tfvars_count() {
  local value
  value="$(tfvars_scalar "$@")" || exit 1
  [[ "$value" =~ ^[0-9]+$ ]] || die "${1#"${REPO_ROOT}/"} の $2 が整数ではありません: ${value}"
  printf '%s\n' "$value"
}

# ---------------------------------------------------------------- GKE

# クラスタが在れば 0。gcloud 自体の失敗（認証切れ等）は「無い」に丸めず die する。
gke_cluster_exists() {
  local name found
  name="$(env_cluster_name)"
  found="$(gcloud container clusters list --project="$GCP_PROJECT_ID" --region="$GCP_REGION" \
    --filter="name=${name}" --format="value(name)")" \
    || die "GKE クラスタの一覧を取得できませんでした（gcloud の認証と project を確認してください）"
  [[ "$found" == "$name" ]]
}

# ノードプールを「名前<TAB>true|false（オートスケール有効か）」で1行ずつ出す。
gke_pools() {
  local json
  json="$(gcloud container node-pools list --project="$GCP_PROJECT_ID" --region="$GCP_REGION" \
    --cluster="$(env_cluster_name)" --format=json)" \
    || die "ノードプールの一覧を取得できませんでした（gcloud の認証と project を確認してください）"
  local rows
  rows="$(python3 -c '
import json, sys
for p in json.load(sys.stdin):
    enabled = bool((p.get("autoscaling") or {}).get("enabled"))
    print(p["name"], "true" if enabled else "false", sep="\t")
' <<<"$json")" || die "ノードプールの一覧を解釈できませんでした"
  [[ -n "$rows" ]] || die "クラスタ $(env_cluster_name) にノードプールが1つもありません"
  printf '%s\n' "$rows"
}

# クラスタに進行中の操作が無ければ 0。wait_until に渡す。
gke_cluster_idle() {
  local running
  running="$(gcloud container operations list --project="$GCP_PROJECT_ID" --region="$GCP_REGION" \
    --filter="status!=DONE AND targetLink~/clusters/$(env_cluster_name)" --format="value(name)")" || return 1
  [[ -z "$running" ]]
}

# GKE はクラスタ単位で同時に1操作しか受け付けない（自動アップグレードも数に入る）。
# 重なると "Cluster is running incompatible operation" で落ちるため、毎回空くのを待つ。
gke_wait_idle() {
  wait_until "GKE クラスタの操作が空く" "$ENV_GKE_IDLE_TIMEOUT" "$ENV_GKE_IDLE_INTERVAL" gke_cluster_idle \
    || die "GKE クラスタの操作が終わりません（gcloud container operations list で進行中の操作を確認してください。認証切れでも同じ表示になります）"
}

gke_resize() {
  local pool="$1" nodes="$2"
  gke_wait_idle
  log "ノードプール ${pool} を ${nodes} 台（ゾーンあたり）にする"
  run gcloud container clusters resize "$(env_cluster_name)" --project="$GCP_PROJECT_ID" \
    --region="$GCP_REGION" --node-pool="$pool" --num-nodes="$nodes" --quiet
}

# ---------------------------------------------------------------- Cloud SQL

# この環境の Cloud SQL を「名前<TAB>activationPolicy<TAB>state」で1行ずつ出す。0 件なら何も出さない。
sql_instances() {
  gcloud sql instances list --project="$GCP_PROJECT_ID" \
    --filter="name~^$(env_name_prefix)-" \
    --format="value(name,settings.activationPolicy,state)" \
    || die "Cloud SQL の一覧を取得できませんでした（gcloud の認証と project を確認してください）"
}

# activationPolicy ごとに、操作が終わったときの state。
# API リファレンスの state の列挙には STOPPED が無く、RUNNABLE の説明に "or has been stopped by
# owner" とあるが、実際の API は止めたインスタンスに STOPPED を返す（実測）。
sql_settled_state() {
  case "$1" in
    ALWAYS) echo RUNNABLE ;;
    NEVER) echo STOPPED ;;
    *) die "activationPolicy=$1 の完了状態を知りません" ;;
  esac
}

# インスタンスに終わっていない操作が無ければ 0。
sql_instance_idle() {
  local running
  running="$(gcloud sql operations list --instance="$1" --project="$GCP_PROJECT_ID" \
    --filter="status!=DONE" --format="value(name)")" || return 1
  [[ -z "$running" ]]
}

# 全インスタンスが指定の activationPolicy で、操作が終わった state で、進行中の操作も無ければ 0。
# wait_until に渡す。
#
# state だけでは起動の完了を判定できない。ALWAYS にした直後から state は RUNNABLE を返すが、
# 起動の操作が終わるまで接続は拒否される（実測: RUNNABLE になってから接続できるまで
# 13 分。その間に立った Keycloak が connection refused で再起動を繰り返した）。
sql_all_in_policy() {
  local want="$1" settled rows name policy state
  settled="$(sql_settled_state "$want")" || return 1
  rows="$(sql_instances)" || return 1
  [[ -n "$rows" ]] || return 1
  while IFS=$'\t' read -r name policy state; do
    [[ "$policy" == "$want" && "$state" == "$settled" ]] || return 1
    sql_instance_idle "$name" || return 1
  done <<<"$rows"
}

# 全インスタンスの activationPolicy を揃える。既にその値のものは触らない。
sql_set_policy() {
  local want="$1" rows name policy state
  # 呼び出し元が if の条件に置くと set -e が効かない。一覧の失敗を「0 台」に丸めないため明示的に抜ける。
  rows="$(sql_instances)" || exit 1
  if [[ -z "$rows" ]]; then
    return 1
  fi
  while IFS=$'\t' read -r name policy state; do
    if [[ "$policy" == "$want" ]]; then
      # 前回の操作が終わっていなければ、下の wait_until がその完了を待つ。
      ok "${name}: 既に activationPolicy=${want}"
      continue
    fi
    log "${name}: activationPolicy を ${policy} から ${want} にする"
    # 完了は下の wait_until でまとめて待つ（1台ずつ待つと台数ぶん直列に伸びる）。
    run gcloud sql instances patch "$name" --project="$GCP_PROJECT_ID" \
      --activation-policy="$want" --async --quiet
  done <<<"$rows"
  local settled
  settled="$(sql_settled_state "$want")" || exit 1
  if ! wait_until "Cloud SQL が全台 ${settled}" "$ENV_SQL_TIMEOUT" "$ENV_SQL_INTERVAL" sql_all_in_policy "$want"; then
    err "Cloud SQL の状態（名前 / activationPolicy / state）:"
    sql_instances >&2 || true
    die "Cloud SQL が ${ENV_SQL_TIMEOUT} 秒以内に ${settled} になりませんでした（gcloud sql operations list --instance=<名前> を確認してください）"
  fi
}
