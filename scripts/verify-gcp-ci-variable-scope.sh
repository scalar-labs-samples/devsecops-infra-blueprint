#!/bin/bash
#
# GCP の WIF 変数4本の environment scope を GitLab API で確かめる（読み取りだけ）。
#
# 4本は環境ごとの scope（gcp-<環境>-*）で登録する。
# * の値が1件でも残っていると environment: の無いジョブにも値が届き、
# scripts/check-ci-plan-needs.sh が止める宣言漏れが実機で見えなくなる。
# 切り替え（手順 4）と、staging の値の登録の後に流す。
#
# 落とすもの:
#   - 4本のどれかに scope が * の値がある
#   - scope が gcp-<環境>-* の形でない値がある（完全一致の gcp-test では gcp-test-infra に届かない）
#   - 引数の環境について、4本のどれかに gcp-<環境>-* の値が無い
#   - API が読めない・4本が1件も無い（読めなかったことを合格にしない）
#   - 親 group（プロジェクトの namespace から最上位まで）のどれかに4本のどれかがある（scope を問わない）。
#     プロジェクト変数は group 変数より優先されるが、プロジェクト側に一致する scope が無いジョブ
#     （environment: の無いジョブ）には group の * の値が届き、宣言漏れが実機で見えなくなる。
#     * 以外の scope でも、4本の持ち主がプロジェクトと group の二か所になるので落とす
# 親 group の変数は group の Owner でないと読めない（Maintainer では 403）。読めない group は WARN で
# 「未確認」と名指しし、判定はプロジェクト変数だけで行う（OK の行にも group 側が未確認であることを出す）。
# インスタンス変数は見ない（gitlab.com では管理者しか登録できない）。
# 値は出さない（key と scope だけを出す）。
#
# 使い方: scripts/verify-gcp-ci-variable-scope.sh [環境名 ...]   既定は test
#   例: scripts/verify-gcp-ci-variable-scope.sh test staging
# 終了コード: 0 = OK（読めなかった group があれば WARN つき）/ 1 = 落とすものがある・プロジェクト変数を読めない
# glab の認証を使う（変数を読むので対象プロジェクトの Maintainer 以上。親 group まで確かめるには各 group の Owner）。
# 任意の環境変数: GITLAB_PROJECT_ID（既定は 12345678。自分のプロジェクト ID に置き換える）
#
set -euo pipefail

readonly WIF_KEYS="GOOGLE_WORKLOAD_IDENTITY_PROVIDER GOOGLE_PLAN_SERVICE_ACCOUNT GOOGLE_PLAN_REFRESH_SERVICE_ACCOUNT GOOGLE_APPLY_SERVICE_ACCOUNT"
project="${GITLAB_PROJECT_ID:-12345678}"

envs=("$@")
(( ${#envs[@]} > 0 )) || envs=(test)
for e in "${envs[@]}"; do
  [[ "$e" =~ ^[a-z0-9]+$ ]] || { echo "ERROR: 環境名は英小文字と数字だけ: '${e}'" >&2; exit 1; }
done

for c in glab python3; do
  command -v "$c" >/dev/null 2>&1 || { echo "ERROR: ${c} が見つかりません" >&2; exit 1; }
done

# 値を含む JSON はシェル変数にだけ置き、ファイルにもログにも出さない。python3 へは printf（組み込み）の
# パイプで渡す（<<< は bash 5.1 未満で一時ファイルを作り、macOS の /bin/bash 3.2 がそれに当たる）。
# プロジェクトと各 group の応答は、JSON に生では現れない RS（\036）で区切って1本の入力にする。
# 各レコードの先頭行は「project」「group <full_path>」「unreadable <full_path>」のどれか。
# unreadable の2行目には glab の標準エラーの最後の行（403 / 404 / 通信エラーの区別）を置く（値は含まない）。
RS=$'\036'
errf="$(mktemp)"
trap 'rm -f "$errf"' EXIT
if ! json="$(glab api --paginate "projects/${project}/variables?per_page=100")"; then
  echo "ERROR: projects/${project}/variables を読めませんでした（glab の認証と Maintainer 権限を確かめてください）" >&2
  exit 1
fi
input="project"$'\n'"${json}"

if ! ns="$(glab api "projects/${project}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["namespace"]["full_path"])')" || [ -z "$ns" ]; then
  echo "ERROR: projects/${project} の namespace を読めませんでした（親 group の変数を確かめられません）" >&2
  exit 1
fi
while [ -n "$ns" ]; do
  # group の full_path は英数字・. _ - / だけなので、/ だけを %2F にすれば URL に置ける。
  if gjson="$(glab api --paginate "groups/${ns//\//%2F}/variables?per_page=100" 2>"$errf")"; then
    input="${input}${RS}group ${ns}"$'\n'"${gjson}"
  else
    input="${input}${RS}unreadable ${ns}"$'\n'"$(tail -n 1 "$errf")"
  fi
  case "$ns" in */*) ns="${ns%/*}" ;; *) ns="" ;; esac
done

printf '%s' "$input" | python3 -c '
import json, re, sys

keys = sys.argv[1].split()
envs = sys.argv[2].split()

# --paginate はページごとの配列を続けて出すので、先頭から順に1つずつ読む。
def parse(text):
    dec, pos, items = json.JSONDecoder(), 0, []
    while True:
        while pos < len(text) and text[pos].isspace():
            pos += 1
        if pos >= len(text):
            return items
        try:
            obj, pos = dec.raw_decode(text, pos)
        except ValueError:
            print("ERROR: API の応答を JSON として読めません", file=sys.stderr)
            sys.exit(1)
        if not isinstance(obj, list):
            print("ERROR: API の応答が配列ではありません", file=sys.stderr)
            sys.exit(1)
        items.extend(obj)

items, group_hits, unreadable = [], [], []
for rec in sys.stdin.read().split("\x1e"):
    head, _, body = rec.partition("\n")
    kind, _, path = head.partition(" ")
    if kind == "project":
        items = parse(body)
    elif kind == "group":
        for v in parse(body):
            if isinstance(v, dict) and v.get("key") in keys:
                group_hits.append((path, v["key"], str(v.get("environment_scope", ""))))
    elif kind == "unreadable":
        unreadable.append((path, body.strip() or "理由不明"))

scopes = {k: [] for k in keys}
for v in items:
    if isinstance(v, dict) and v.get("key") in scopes:
        scopes[v["key"]].append(str(v.get("environment_scope", "")))

errors = []
for path, k, s in group_hits:
    print("group %s: %s: %s" % (path, k, s))
    if s == "*":
        errors.append("group %s の %s に scope * の値があります（environment: の無いジョブにも届きます）" % (path, k))
    else:
        errors.append("group %s に %s（scope %s）があります（4本はプロジェクト変数だけで持つ）" % (path, k, s))
for k in keys:
    got = sorted(scopes[k])
    print("%s: %s" % (k, ", ".join(got) if got else "（無し）"))
    if not got:
        errors.append("%s が1件もありません" % k)
        continue
    if "*" in got:
        errors.append("%s に scope * の値があります（environment: の無いジョブにも届きます）" % k)
    for s in got:
        if s != "*" and not re.fullmatch(r"gcp-[a-z0-9]+-\*", s):
            errors.append("%s の scope %s が gcp-<環境>-* の形ではありません" % (k, s))
    for e in envs:
        if "gcp-%s-*" % e not in got:
            errors.append("%s に gcp-%s-* の値がありません" % (k, e))

if errors:
    for m in errors:
        print("ERROR: " + m, file=sys.stderr)
    sys.exit(1)
for g, why in unreadable:
    print("WARN: group %s の変数を読めませんでした（未確認）: %s" % (g, why), file=sys.stderr)
print("OK: WIF 変数4本は gcp-<環境>-* の scope だけで、%s の値がそろっています%s" % (
    " / ".join(envs), "（読めなかった group %d 件は未確認）" % len(unreadable) if unreadable else ""))
' "$WIF_KEYS" "${envs[*]}"
