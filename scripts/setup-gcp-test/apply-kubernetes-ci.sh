#!/bin/bash
#
# CI の素の k8s 層 apply とスキーマ投入を人に案内し、結果を確かめる。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。
#
# init-vault で -var で外した 2 つ（A レコードと Vault を読む release）は、ここの素の apply で戻る。
# apply は CI の terraform_gcp_k8s_apply に任せる（Vault への GCP auth ログインを CI が持つため）。
# 成否は 2 つの経路で確かめる:
#   state            release と A レコードが入ったか
#   パイプラインの API  schema:load:gcp が成功したか（Job は 300 秒で消え、記録はジョブのログだけ）

# init-vault で外した release（main.tf の vault_consumer_charts）の state アドレス。「chart 名 正規表現」の組。
# 写し元は main.tf の module 名と各モジュールの resource 名（count 付き）。monitoring は Vault の KV を読む alloy で見る。
# tfvars で enabled = false の chart は素の apply でも入らないので確かめない。tfvars は main のもの
# （apply するのは main。手元の checkout が古いと、main で有効にした chart の欠けを見落とす）。
readonly CONSUMER_ADDRESS_RES=(
  'scalardb ^module\.kubernetes_scalardb\.helm_release\.this\[0\]$'
  'scalardb_analytics ^module\.kubernetes_scalardb_analytics\.helm_release\.this\[0\]$'
  'keycloak ^module\.kubernetes_keycloak\.helm_release\.this\[0\]$'
  'monitoring ^module\.kubernetes_monitoring\.helm_release\.alloy\[0\]$'
)
# init-vault で外した Kong 宛ての A レコード（常に戻る）。
readonly KONG_RECORD_RE='^google_dns_record_set\.kong\[0\]$'

# ジョブの終了時刻（GitLab の時計）と比べる開始時刻（手元の時計）の余裕。手元の時計が
# 数分ずれていても今回のジョブを古いと言わないため。前に建てた環境のパイプラインは日単位で古い。
readonly STALE_MARGIN_SEC=600

# CI のジョブ名。写し元は .gitlab-ci.yml。
readonly K8S_APPLY_JOB="terraform_gcp_k8s_apply"
readonly SCHEMA_LOAD_JOB="schema:load:gcp"

# 素の apply の後に state にあるべきアドレス（の正規表現）を 1 行ずつ出す。
# tfvars を読めなければ非 0（理由は出済み）。
expected_address_res() {
  local tfvars="$1" entry chart enabled
  for entry in "${CONSUMER_ADDRESS_RES[@]}"; do
    chart="${entry%% *}"
    enabled="$(chart_enabled_in "$tfvars" "$chart")" \
      || { err "${tfvars#"${REPO_ROOT}/"}: ${enabled}"; return 1; }
    if [[ "$enabled" == "true" ]]; then printf '%s\n' "${entry#* }"; fi
  done
  printf '%s\n' "$KONG_RECORD_RE"
}

# state に無いアドレスを 1 行ずつ出す。tfvars を読めなければ非 0。
#   missing_addresses <state> <tfvars>
missing_addresses() {
  local state="$1" res re
  res="$(expected_address_res "$2")" || return 1
  while IFS= read -r re; do
    grep -qE "$re" <<<"$state" || printf '%s\n' "$re"
  done <<<"$res"
}

# 貼られた文字列からパイプライン ID を取り出す。URL でも数字だけでもよい。
pipeline_id_from() {
  if [[ "$1" =~ /pipelines/([0-9]+) ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  elif [[ "$1" =~ ^[[:space:]]*([0-9]+)[[:space:]]*$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    return 1
  fi
}

# パイプラインのジョブ一覧を全ページ出す（1 ページ 1 行の JSON 配列）。main のパイプラインは
# 3 クラウド分のジョブを持ち、再実行分も含めると 1 ページ（100 件）に収まるとは限らない。
pipeline_jobs() {
  local pipeline_id="$1" page=1 body
  while :; do
    body="$(gitlab_api "projects/${GITLAB_PROJECT_ID}/pipelines/${pipeline_id}/jobs?per_page=100&page=${page}&include_retried=true")" \
      || return 1
    printf '%s\n' "$body"
    [[ "$body" == "[]" ]] && return 0
    page=$(( page + 1 ))
    (( page <= 20 )) || return 1
  done
}

# ジョブ一覧（pipeline_jobs の出力を標準入力で受ける）から、ジョブの状態を出す。
# 同名のジョブは最後に作られたもの（再実行後）を見る。該当が無ければ "missing" を出す。
# 第 2 引数（epoch 秒）を渡すと、それより前に終わった success を "stale" と出す
# （前に建てた環境のときのパイプラインを貼られても通さないため）。
# 解析できなかったときは非 0 で返す（「未成功」と混ぜない）。
# JSON は環境変数ではなく標準入力で渡す（ページ数が増えると引数の長さ制限に当たる）。
#   pipeline_job_status <ジョブ名> [<この時刻以降に終わったこと>] < ジョブ一覧
pipeline_job_status() {
  python3 -c '
import json, sys
from datetime import datetime
jobs = []
for line in sys.stdin:
    if line.strip():
        jobs += json.loads(line)
named = [j for j in jobs if j.get("name") == sys.argv[1]]
if not named:
    print("missing"); sys.exit(0)
job = max(named, key=lambda j: j["id"])
if job["status"] == "success" and len(sys.argv) > 2:
    finished = datetime.fromisoformat(job["finished_at"].replace("Z", "+00:00")).timestamp()
    if finished < int(sys.argv[2]):
        print("stale"); sys.exit(0)
print(job["status"])
' "$@"
}

# 貼られたパイプラインが、ここで案内した形（main で、このステップの間に作ったもの）か。
# 合わなければ理由を 1 行出して非 0。パイプラインの JSON は標準入力で受ける。
#   pipeline_problem <main の先頭の sha> <この時刻以降に作られたこと（epoch 秒）> < パイプラインの JSON
# - ref が main 以外: apply SA の WIF は main 限定
# - source が web / push 以外: terraform_gcp_k8s_apply と schema:load:gcp は main の Run pipeline と push にしか出ない
# - main の先頭でなく、このステップの開始前に作られた: 古いコミットで apply すると後の変更を巻き戻す。
#   開始後に作られたものは、作られた時点の main の先頭で走る（待つ間に main が進んでも弾かない）。
#   ただし CI の apply は押した時点で main の先頭でなければ失敗する（.apply_guard）。ここまで
#   来たパイプラインの apply が成功しているなら、そのガードは通っている
pipeline_problem() {
  python3 -c '
import json, sys
from datetime import datetime
try:
    p = json.load(sys.stdin)
    ref, source, sha = p["ref"], p["source"], p["sha"]
    created = datetime.fromisoformat(p["created_at"].replace("Z", "+00:00")).timestamp()
except Exception:
    print("パイプラインの JSON を解析できません（API の形式が変わった可能性があります）"); sys.exit(1)
if ref != "main":
    print("%s のパイプラインです。main で Run pipeline を作ってください" % ref); sys.exit(1)
if source not in ("web", "push"):
    print("source が %s です。terraform_gcp_k8s_apply と schema:load:gcp は main の Run pipeline（web）と push にしか出ないので、Run pipeline で作ってください" % source); sys.exit(1)
if sha != sys.argv[1] and created < int(sys.argv[2]):
    print("このステップを始める前に作られた、main の先頭（%s）でないコミット %s のものです。main で Run pipeline を作り直してください（古いコミットの apply は後の変更を巻き戻す）" % (sys.argv[1][:8], sha[:8])); sys.exit(1)
' "$1" "$2"
}

# 貼られたパイプラインと state を確かめる。人が直せるもの（貼り間違い・ジョブの失敗・state の欠け）は
# 理由を warn して非 0 で返し、呼び出し側で聞き直す。API や state を読めないときは die する（未成功と混ぜない）。
#   verify_pipeline <貼られた文字列> <この時刻以降に作られた・終わったこと（epoch 秒）> <k8s 層の tfvars>
verify_pipeline() {
  local reply="$1" started_at="$2" tfvars="$3" pipeline_id pipeline branch main_sha problem jobs status job state missing
  pipeline_id="$(pipeline_id_from "$reply")" \
    || { warn "パイプラインの URL か ID として読めません: ${reply}"; return 1; }

  # main の先頭を先に取る。ここが通れば PAT は効いているので、次のパイプライン取得の失敗は ID の違いと言える。
  branch="$(gitlab_api "projects/${GITLAB_PROJECT_ID}/repository/branches/main")" \
    || die "main ブランチの先頭を取得できませんでした（PAT の api スコープを確認してください）"
  main_sha="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["commit"]["id"])' <<<"$branch")" \
    || die "main ブランチの先頭のコミットを読めませんでした（API の形式が変わった可能性があります）"
  pipeline="$(gitlab_api "projects/${GITLAB_PROJECT_ID}/pipelines/${pipeline_id}")" \
    || { warn "パイプライン ${pipeline_id} を取得できませんでした（ID を確認してください）"; return 1; }
  problem="$(pipeline_problem "$main_sha" "$started_at" <<<"$pipeline")" \
    || { warn "パイプライン ${pipeline_id}: ${problem}"; return 1; }

  jobs="$(pipeline_jobs "$pipeline_id")" \
    || die "パイプライン ${pipeline_id} のジョブ一覧を取得できませんでした（成否は判定できていません）"
  for job in "$K8S_APPLY_JOB" "$SCHEMA_LOAD_JOB"; do
    status="$(pipeline_job_status "$job" "$started_at" <<<"$jobs")" \
      || die "パイプライン ${pipeline_id} のジョブ一覧を解析できませんでした（API の形式が変わった可能性があります）"
    if [[ "$status" == "stale" ]]; then
      warn "パイプライン ${pipeline_id} の ${job} は、このステップを始める前に終わったものです。今回流したパイプラインを貼るか、同じパイプラインで ${job} をやり直してください"
      return 1
    fi
    if [[ "$status" != "success" ]]; then
      warn "パイプライン ${pipeline_id} の ${job} が success ではありません（${status}）。②③を見直し、成功させてから URL を貼ってください"
      return 1
    fi
    ok "${job}: success（パイプライン ${pipeline_id}）"
  done

  state="$(k8s_state_list)" || exit 1
  missing="$(missing_addresses "$state" "$tfvars")" || exit 1
  if [[ -n "$missing" ]]; then
    warn "${TF_STATE_K8S} に次が入っていません: $(tr '\n' ' ' <<<"$missing")（素の apply ではなく -var 付きのまま流した可能性があります）。${K8S_APPLY_JOB} を変数なしでやり直してから URL を貼ってください"
    return 1
  fi
  ok "release と A レコードが ${TF_STATE_K8S} に入りました"
}

step_main() {
  local started_at tfvars rc=0
  # これより前に終わったジョブ・作られたパイプラインは今回の apply とは見なさない。
  started_at=$(( $(date +%s) - STALE_MARGIN_SEC ))

  require_env TF_HTTP_PASSWORD

  # state の読み取りは --dry-run でも実際に流す（どちらの分岐へ進むかを確かめるため）。
  tfvars="$(gcp_tfvars_path "$TF_K8S_DIR")" || return 1
  tfvars="$(main_tfvars_copy "$tfvars")" || return 1
  step_main_with "$tfvars" "$started_at" || rc=$?
  rm -f "$tfvars"
  return "$rc"
}

# step_main の本体。main の tfvars の写しを受け取る（消すのは step_main）。
step_main_with() {
  local tfvars="$1" started_at="$2" state missing
  local -r next_step="apply-kubernetes-ci 完了。register-analytics-datasource に進めます"
  state="$(k8s_state_list)" || return 1
  missing="$(missing_addresses "$state" "$tfvars")" || return 1
  if [[ -z "$missing" ]]; then
    ok "k8s 層は素の apply 済み（release と A レコードが ${TF_STATE_K8S} にある）。案内しない"
    log "スキーマ投入は state からは確かめられない。入れ直すときは main のパイプラインで ${SCHEMA_LOAD_JOB} を押す"
    ok "$next_step"
    return 0
  fi

  pause_for_human "【GitLab の画面】CI で k8s 層を素の apply にし、スキーマを入れる" \
    "init-vault で外した A レコードと、Vault を読む release（scalardb / keycloak / monitoring。有効なら scalardb_analytics）を、CI の素の apply で入れる。" \
    "" \
    "① 【GitLab の画面】GitLab の Build > Pipelines > Run pipeline で、ブランチ main のパイプラインを作る。" \
    "   変数は CLOUD=gcp だけを入れる（ENVIRONMENT を選ばなくても作られ、AWS・Azure のジョブは出ない）。" \
    "   TF_VAR_* は入れない（TF_VAR_kong_wildcard_record_enabled=false は A レコードを外したままにし、" \
    "   TF_VAR_vault_consumers_enabled=false は CI が vault_login_jwt を渡すので validation で止まる）" \
    "" \
    "② 【GitLab の画面】terraform_gcp_infra_apply → ${K8S_APPLY_JOB} の順に押す（k8s 側は infra apply を needs に持つ）。" \
    "   helm release の timeout は最大 20 分。scalardb / keycloak が timeout で落ちたら、" \
    "   put-vault-secrets の KV と create-db-roles のロールを確かめてから ${K8S_APPLY_JOB} をやり直す" \
    "   apply は押した時点で main の先頭でなければ「main の先頭 … ではありません」で失敗する。" \
    "   その間に main が進んだら、① からパイプラインを作り直して押す" \
    "" \
    "③ 【GitLab の画面】${K8S_APPLY_JOB} が成功したら、同じパイプラインの ${SCHEMA_LOAD_JOB} を押す（ScalarDB のスキーマ投入）" \
    "" \
    "終わったら Enter。パイプラインの URL か ID を聞くので、2 つのジョブが成功したかと、" \
    "release と A レコードが ${TF_STATE_K8S} に入ったかをこのスクリプトが確かめる。"

  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m パイプラインと state での確認を飛ばす\n'
    return 0
  fi

  # 確かめが通るまで聞き直す。die して再実行させると、release が state に入っていれば冒頭の判定で
  # 済みに見え、スキーマ投入の成否を確かめずに抜ける。
  local reply
  while :; do
    reply="$(ask '       パイプラインの URL か ID: ')" || return 1
    verify_pipeline "$reply" "$started_at" "$tfvars" && break
  done

  hr
  ok "$next_step"
}
