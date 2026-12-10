#!/bin/bash
#
# 夜間停止・起動のパイプラインスケジュール（env:stop:gcp / env:start:gcp）を登録し、有効にする。
# AWS 版の setup スクリプト Phase 11 に当たる。オーケストレータがサブシェル内で source し step_main を呼ぶ。
#
# スケジュールは GitLab 側にしか無く、Terraform は持たない。時刻は infra の
# instance_schedule（Runner VM の停止・起動）と組で決まる。ジョブは Runner VM の上で動くので、
# 停止は VM の停止より前、起動は VM の起動より後でなければならない（spec で照合している）。
# GitLab のスケジュールは定刻から遅れて始まる（実測で最大 11 分）。停止の 2 本目を VM の停止に
# 寄せすぎると、止め直す仕事があるときに途中で VM ごと落ちる。

# cron <TAB> ENV_JOB <TAB> 説明。cron と ENV_JOB と CLOUD=gcp の組でスケジュールを見分ける。
# 説明は人が画面で読むためのもので、照合には使わない（書き換えられても二重に作らない）。
# 説明は他のスケジュールと同じ「[<クラウド> <環境>] 何をするか（いつ）」の形に揃える。
desired_schedules() {
  printf '%s\t%s\t%s\n' \
    "0 21 * * 1-5" stop "[GCP ${GCP_ENVIRONMENT}] 環境停止（平日 21:00 JST）" \
    "30 21 * * 1-5" stop "[GCP ${GCP_ENVIRONMENT}] 環境停止・再試行（平日 21:30 JST）" \
    "0 9 * * 1-5" start "[GCP ${GCP_ENVIRONMENT}] 環境起動（平日 9:00 JST）"
}

readonly SCHEDULE_REF="main"
# 一覧は 1 ページで読み切る。ページを跨いだら取りこぼしを「未登録」と取り違えるため止める。
readonly SCHEDULE_PAGE_SIZE=100

# 全スケジュールを変数込みで 1 行 1 件の JSON にして出す。一覧の API は variables を返さないため、
# id ごとに個別に取り直す。取得に失敗したら止める（「無い」と判定して二重に作らない）。
# JSON は環境変数ではなく標準入力で python に渡す（Linux は環境変数 1 本 128KB が上限）。
fetch_schedules() {
  local list ids id one
  list="$(gitlab_api "projects/${GITLAB_PROJECT_ID}/pipeline_schedules?per_page=${SCHEDULE_PAGE_SIZE}")" \
    || die "パイプラインスケジュールの一覧を取得できませんでした（TF_HTTP_PASSWORD の PAT に api スコープと Maintainer 以上の権限があるか確認してください）"
  ids="$(MAX="$SCHEDULE_PAGE_SIZE" python3 -c '
import json, os, sys
items = json.load(sys.stdin)
if len(items) >= int(os.environ["MAX"]):
    sys.exit("PAGE_FULL")
for s in items:
    print(s["id"])
' <<<"$list")" || die "スケジュールが ${SCHEDULE_PAGE_SIZE} 件以上あり、1 ページで読み切れません。取りこぼしを未登録と取り違えるため止めます"
  for id in $ids; do
    one="$(gitlab_api "projects/${GITLAB_PROJECT_ID}/pipeline_schedules/${id}")" \
      || die "パイプラインスケジュール ${id} を取得できませんでした"
    python3 -c 'import json, sys; print(json.dumps(json.load(sys.stdin)))' <<<"$one"
  done
}

# 望む状態との差を 1 行 1 件で出す（区切りはタブ）。
#   ok       <id> <説明> <所有者>     一致して有効
#   activate <id> <説明> <所有者>     一致しているが無効
#   create   <cron> <ENV_JOB> <説明>  無い
#   dup      <cron> <ENV_JOB> <id,…>  一致するものが 2 本以上ある（停止・起動が二重に走る）
#   owner    <id> <説明> <所有者> <状態>  所有者のアカウントが active でない（スケジュールが動かない）
#   extra    <id> <説明> <cron>       CLOUD=gcp の ENV_JOB スケジュールで、望む一覧に無い
#   nocloud  <id> <説明>              説明に GCP とあるのに CLOUD=gcp が無い（AWS の env:stop / env:start が起動する）
plan_schedules() {
  local schedules="$1" tz="$2"
  DESIRED="$(desired_schedules)" TZ_WANT="$tz" REF="$SCHEDULE_REF" python3 -c '
import json, os, sys
want_tz, ref = os.environ["TZ_WANT"], os.environ["REF"]
schedules = [json.loads(l) for l in sys.stdin if l.strip()]

def vars_of(s):
    return {v["key"]: v.get("value") for v in s.get("variables") or []}

# 空の説明はタブ区切りの読み取りで後ろの列を詰めてしまうため、必ず何か入れる。
def desc_of(s):
    return s.get("description") or "(説明なし)"

def ref_ok(s):
    return s.get("ref") in (ref, "refs/heads/" + ref)

matched = set()
for line in os.environ["DESIRED"].splitlines():
    cron, job, desc = line.split("\t")
    hits = [s for s in schedules
            if ref_ok(s) and s.get("cron") == cron and s.get("cron_timezone") == want_tz
            and vars_of(s).get("ENV_JOB") == job and vars_of(s).get("CLOUD") == "gcp"]
    if not hits:
        print("create", cron, job, desc, sep="\t")
        continue
    if len(hits) > 1:
        print("dup", cron, job, ",".join(str(s["id"]) for s in hits), sep="\t")
    for s in hits:
        matched.add(s["id"])
        owner = s.get("owner") or {}
        name = owner.get("username") or "(不明)"
        print("ok" if s.get("active") else "activate", s["id"], desc_of(s), name, sep="\t")
        # スケジュールは所有者の権限で動く。所有者が外れると、有効のままでもパイプラインが作られない。
        if owner.get("state") != "active":
            print("owner", s["id"], desc_of(s), name, owner.get("state") or "(不明)", sep="\t")

for s in schedules:
    v = vars_of(s)
    if s["id"] in matched or "ENV_JOB" not in v:
        continue
    if v.get("CLOUD") == "gcp":
        print("extra", s["id"], desc_of(s), s.get("cron") or "", sep="\t")
    elif "GCP" in desc_of(s).upper():
        print("nocloud", s["id"], desc_of(s), sep="\t")
' <<<"$schedules"
}

# 書き込み。--dry-run では内容だけ出す（run() を通すと PAT がコマンド行ごと表示されるため使わない）。
schedule_write() {
  local method="$1" path="$2" body="$3"
  if (( DRY_RUN )); then
    # 応答は呼び出し側が stdout から読むので、表示は stderr に出す。
    printf '\033[0;90m[ DRY ]\033[0m %s %s %s\n' "$method" "$path" "$body" >&2
    echo '{"id":"<新しい id>"}'
    return 0
  fi
  curl -sf --max-time 20 -X "$method" -H "PRIVATE-TOKEN: ${TF_HTTP_PASSWORD}" \
    -H "Content-Type: application/json" --data "$body" "${GITLAB_API_URL}/${path}"
}

json_body() { python3 -c 'import json, sys; it = iter(sys.argv[1:]); print(json.dumps(dict(zip(it, it))))' "$@"; }

# 無効のまま作り、変数を 2 つ付けてから有効にする。ENV_JOB だけ付いて CLOUD が無いまま
# 有効になると、AWS の env:stop / env:start が起動して AWS の環境を止めてしまう。
create_schedule() {
  local cron="$1" job="$2" desc="$3" tz="$4" base out id body
  base="projects/${GITLAB_PROJECT_ID}/pipeline_schedules"
  body="$(DESC="$desc" CRON="$cron" TZ_WANT="$tz" REF="$SCHEDULE_REF" python3 -c '
import json, os
print(json.dumps({"description": os.environ["DESC"], "ref": os.environ["REF"], "cron": os.environ["CRON"],
                  "cron_timezone": os.environ["TZ_WANT"], "active": False}, ensure_ascii=False))')"
  out="$(schedule_write POST "$base" "$body")" || die "スケジュール「${desc}」を作成できませんでした"
  id="$(python3 -c 'import json, sys; print(json.load(sys.stdin)["id"])' <<<"$out")" \
    || die "スケジュール「${desc}」の作成結果から id を読めませんでした: ${out}"

  schedule_write POST "${base}/${id}/variables" "$(json_body key ENV_JOB value "$job")" >/dev/null \
    || die "スケジュール ${id}（${desc}）に ENV_JOB を付けられませんでした。無効のまま残っているので、GitLab の画面で消してから再実行してください"
  schedule_write POST "${base}/${id}/variables" "$(json_body key CLOUD value gcp)" >/dev/null \
    || die "スケジュール ${id}（${desc}）に CLOUD を付けられませんでした。無効のまま残っているので、GitLab の画面で消してから再実行してください"
  schedule_write PUT "${base}/${id}" '{"active": true}' >/dev/null \
    || die "スケジュール ${id}（${desc}）を有効にできませんでした"
  ok "作成して有効にした: ${id} ${desc}（${cron}）"
}

step_main() {
  require_env TF_HTTP_PASSWORD

  local tz schedules plan action a b c d
  tz="$(tfvars_value "${TF_INFRA_DIR}/terraform.tfvars" instance_schedule.time_zone)" || return 1

  schedules="$(fetch_schedules)" || return 1
  plan="$(plan_schedules "$schedules" "$tz")" || die "スケジュールの差分を計算できませんでした"

  while IFS=$'\t' read -r action a b c d; do
    case "$action" in
      ok)       ok "登録済み・有効: ${a} ${b}（所有者: ${c}）" ;;
      activate)
        log "有効にする: ${a} ${b}（所有者: ${c}）"
        schedule_write PUT "projects/${GITLAB_PROJECT_ID}/pipeline_schedules/${a}" '{"active": true}' >/dev/null \
          || die "スケジュール ${a}（${b}）を有効にできませんでした"
        ;;
      create)   create_schedule "$a" "$b" "$c" "$tz" ;;
      extra)    warn "一覧に無い GCP のスケジュールがあります: ${a} ${b}（${c}）。意図したものでなければ GitLab の画面で消してください" ;;
      dup)      warn "同じ組（${a} ${b}）のスケジュールが複数あります: ${c}。停止・起動が二重に走るので、1 本を残して GitLab の画面で消してください" ;;
      owner)    warn "スケジュール ${a}（${b}）の所有者 ${c} が ${d} です。このままではパイプラインが作られないので、GitLab の画面で Take ownership してください" ;;
      nocloud)  warn "説明に GCP とあるのに CLOUD=gcp が無いスケジュールがあります: ${a} ${b}。AWS の env:stop / env:start が起動します" ;;
      "")       ;;
      *)        die "想定外の差分です: ${action} ${a} ${b} ${c} ${d}" ;;
    esac
  done <<<"$plan"

  if (( DRY_RUN )); then
    warn "--dry-run のため登録後の確認はしません"
    return 0
  fi

  # 書いた結果を読み直す。書き込みの応答だけでは、変数が付いて有効になったことまでは分からない。
  # 取得は別の代入にする。plan_schedules "$(fetch_schedules)" と入れ子にすると取得の失敗が伝わらず、
  # 空の一覧から「揃っていない」と的外れな結論を出す。
  schedules="$(fetch_schedules)" || return 1
  plan="$(plan_schedules "$schedules" "$tz")" || die "スケジュールの差分を計算できませんでした"
  # 所有者が active でないものも「揃っていない」に入れる。有効でも動かないので、完了とは言えない。
  if grep -qE '^(create|activate|owner)'$'\t' <<<"$plan"; then
    err "登録後も揃っていないスケジュールがあります:"
    grep -E '^(create|activate|owner)'$'\t' <<<"$plan" >&2
    return 1
  fi

  hr
  ok "enable-schedules 完了。夜間停止・起動のスケジュール 3 本が有効です"
}
