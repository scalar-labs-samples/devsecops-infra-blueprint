#!/bin/bash
# scripts/lib/gitlab-runner.sh / gitlab_runner.py のガードをわざと 1 つずつ壊し、
# gitlab-runner.spec.sh が気づくかを確かめる。
#
# 使用方法: ./scripts/tests/gitlab-runner.mutation.sh
#
# spec は「通るように書く」ことができてしまう。ガードを 1 つずつ壊して spec が FAIL になることを
# 見る。壊したのに spec が通った変異（MISS）は、その spec が何も見ていないということ。
#
# 作業ツリーは書き換えない。必要なファイルを一時ディレクトリに写し、そこで壊して spec を回す
# （spec は自分の位置から ROOT を決めるので、写した先のライブラリを見る）。
# shellcheck disable=SC2016
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

FILES=(scripts/lib/gitlab-runner.sh scripts/lib/gitlab_runner.py
  scripts/tests/gitlab-runner.spec.sh scripts/tests/fake-gitlab.py scripts/tests/fake-gitlab.sh)
restore() {
  local f
  for f in "${FILES[@]}"; do
    mkdir -p "${WORK}/$(dirname "$f")"
    cp "${ROOT}/${f}" "${WORK}/${f}"
  done
}

caught=0; missed=0; inapplicable=0
# 置換前の文字列は完全一致なので、整形やコメントの追加でその変異は静かに SKIP になる。
# 極端には全件 SKIP でも「検知 0 / 見逃し 0」で緑になる。適用できた件数を数えて固定する。
readonly EXPECTED_MUTATIONS=42

# 基準: 壊していない状態で spec が通ること。通らないと、全変異が「検知」に見えてしまう。
restore
if ! bash "${WORK}/scripts/tests/gitlab-runner.spec.sh" >"${WORK}/baseline.log" 2>&1; then
  echo "ERROR: 壊していない状態で spec が落ちます。変異の結果を信用できないので中止します"
  tail -20 "${WORK}/baseline.log"
  exit 1
fi

# mutate <名前> <対象ファイル（リポジトリ相対）>  標準入力に置換の組を書く:
#   <<<<
#   置換前（完全一致・1 箇所だけにあること）
#   ====
#   置換後
#   >>>>
mutate() {
  local name="$1" file="$2" spec
  spec="$(cat)"
  restore
  local applied
  applied="$(python3 - "${WORK}/${file}" "$spec" <<'PYEOF'
import re, sys, pathlib
path, spec = pathlib.Path(sys.argv[1]), sys.argv[2]
text = path.read_text(encoding="utf-8")
blocks = re.findall(r"<<<<\n(.*?)\n====\n(.*?)\n?>>>>", spec, re.S)
if not blocks:
    print("no-blocks"); sys.exit(0)
for before, after in blocks:
    n = text.count(before)
    if n != 1:
        print("count=%d" % n); sys.exit(0)
    text = text.replace(before, after, 1)
path.write_text(text, encoding="utf-8")
print("yes")
PYEOF
)"
  if [[ "$applied" != "yes" ]]; then
    printf '\033[0;33mSKIP\033[0m %s（変異を適用できない: %s）\n' "$name" "$applied"
    inapplicable=$((inapplicable + 1)); return
  fi
  if bash "${WORK}/scripts/tests/gitlab-runner.spec.sh" >"${WORK}/run.log" 2>&1; then
    printf '\033[0;31mMISS\033[0m %s\n' "$name"; missed=$((missed + 1))
  else
    printf '\033[0;32mCAUGHT\033[0m %s\n' "$name"; caught=$((caught + 1))
  fi
}

PY=scripts/lib/gitlab_runner.py
SH=scripts/lib/gitlab-runner.sh

mutate "検査の成否を「どれか 1 本」に戻す（欠けたプロジェクトがあっても成功）" $PY <<'EOF'
<<<<
            all_ok = False
====
            pass
>>>>
EOF
mutate "検査を online だけにする（manager の created_at を見ない）" $PY <<'EOF'
<<<<
        if m.get("status") == "online" and parse_time(m["created_at"]) >= instance_created
====
        if m.get("status") == "online"
>>>>
EOF
mutate "検査を contacted_at にする（ジョブの来ない健全な Runner で落ちる）" $PY <<'EOF'
<<<<
        if m.get("status") == "online" and parse_time(m["created_at"]) >= instance_created
====
        if m.get("status") == "online" and parse_time(m["contacted_at"]) >= instance_created
>>>>
EOF
mutate "対応する Runner を最大 id でなく最小 id で選ぶ" $PY <<'EOF'
<<<<
    sel = max(candidates, key=lambda d: d["id"])
====
    sel = min(candidates, key=lambda d: d["id"])
>>>>
EOF
mutate "別の置き場を名指しする Runner を除かない" $PY <<'EOF'
<<<<
        if m and m.group(1) != store:
            continue  # 別の置き場を名指しする Runner は対象外
====
        pass
>>>>
EOF
mutate "タグを集合でなく並びで比べる" $PY <<'EOF'
<<<<
        if set(d.get("tag_list") or []) != want_tags:
====
        if (d.get("tag_list") or []) != target["tags"]:
>>>>
EOF
mutate "一覧を type=project_type で取らない（インスタンス Runner が混ざる）" $PY <<'EOF'
<<<<
paginate("/projects/%s/runners" % pid, {"type": "project_type"})
====
paginate("/projects/%s/runners" % pid, {})
>>>>
EOF
mutate "ページ送りを辿らない" $PY <<'EOF'
<<<<
        nxt = (hdrs.get("X-Next-Page") or "").strip()
====
        nxt = ""
>>>>
EOF
mutate "時刻のオフセットを無視する（文字列順に近い比べ方）" $PY <<'EOF'
<<<<
    return sec - offset
====
    return sec
>>>>
EOF
mutate "オフセットの無い時刻を UTC とみなして受け付ける" $PY <<'EOF'
<<<<
r"^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?\s*(Z|[+-]\d{2}:?\d{2})$"
====
r"^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?\s*(Z|[+-]\d{2}:?\d{2}|)$"
>>>>
EOF
mutate "検査対象が 0 件でも合格にする" $PY <<'EOF'
<<<<
    if not targets:
        raise InputError("検査対象が 0 件です（一覧が空のまま合格にしない）")
====
>>>>
EOF
mutate "paused を待てば直る失敗として扱う" $PY <<'EOF'
<<<<
    if any_permanent:
        return 2  # 全プロジェクトの結果を出してから、待たずに止める
====
>>>>
EOF
mutate "paused な Runner を見ない" $PY <<'EOF'
<<<<
    if sel.get("paused") or sel.get("active") is False:
====
    if False:
>>>>
EOF
mutate "GitLab API を読めなかったプロジェクトを成功として扱う" $PY <<'EOF'
<<<<
            ok, lines, stale, versions, permanent = False, ["GitLab API を読めません: %s" % e], [], [], False
====
            ok, lines, stale, versions, permanent = True, ["Runner id ? の manager が online です"], [], [], False
>>>>
EOF
mutate "検査で 401/403 を待てば直る側に戻す（上限まで待ってからインスタンス側の原因と案内する）" $PY <<'EOF'
<<<<
        return self.status in (401, 403) or (self.status == 404 and self.path.startswith("/projects/"))
====
        return self.status == 404 and self.path.startswith("/projects/")
>>>>
EOF
mutate "Runner の個別取得の 404 も待っても直らない側に入れる（消えかけの Runner で止まる）" $PY <<'EOF'
<<<<
        return self.status in (401, 403) or (self.status == 404 and self.path.startswith("/projects/"))
====
        return self.status in (401, 403, 404)
>>>>
EOF
mutate "見えないプロジェクト（一覧の 404）を待てば直る側に戻す" $PY <<'EOF'
<<<<
        return self.status in (401, 403) or (self.status == 404 and self.path.startswith("/projects/"))
====
        return self.status in (401, 403)
>>>>
EOF
mutate "API の URL のスキームを見ない（file:// や平文の http に PAT を送る）" $PY <<'EOF'
<<<<
    if not u.hostname or not (u.scheme == "https" or (u.scheme == "http" and u.hostname in ("127.0.0.1", "localhost"))):
====
    if False:
>>>>
EOF
mutate "ループバック以外の http も受け付ける（PAT を平文で送る）" $PY <<'EOF'
<<<<
(u.scheme == "http" and u.hostname in ("127.0.0.1", "localhost"))
====
u.scheme == "http"
>>>>
EOF
mutate "古い Runner の一覧に、選んだ Runner 自身も含める" $PY <<'EOF'
<<<<
    stale = sorted(d["id"] for d in candidates if d["id"] != sel["id"])
====
    stale = sorted(d["id"] for d in candidates)
>>>>
EOF
mutate "成立しないプロジェクトでも古い Runner の一覧を出す" $PY <<'EOF'
<<<<
            "その Runner が置き場の token でないなら（格納と削除の両方に失敗して残った Runner など）、GitLab から消してから流し直してください",
        ], [], []
====
            "その Runner が置き場の token でないなら（格納と削除の両方に失敗して残った Runner など）、GitLab から消してから流し直してください",
        ], [d["id"] for d in candidates if d["id"] != sel["id"]], []
>>>>
<<<<
            print("NG %s %s" % (head, lines[0]))
====
            print("NG %s %s" % (head, lines[0]))
            if stale:
                print("STALE %s ids=%s" % (head, ",".join(str(i) for i in stale)))
>>>>
EOF
mutate "格納に失敗しても Runner を削除しない" $PY <<'EOF'
<<<<
    if _delete_runner(token, rid):
        eprint("Runner（id %s）を削除しました
====
    if True:
        eprint("Runner（id %s）を削除しました
>>>>
EOF
mutate "格納コマンドのエラー出力に混ざった token を伏せない" $PY <<'EOF'
<<<<
        eprint(_scrub(err_text, token).rstrip()[:1000])
====
        eprint(err_text.rstrip()[:1000])
>>>>
EOF
mutate "応答の token が glrt- で始まるか見ない" $PY <<'EOF'
<<<<
 or not token.startswith("glrt-")
====
>>>>
EOF
mutate "PAT のスコープを見ない" $PY <<'EOF'
<<<<
    if "api" not in scopes:
====
    if False:
>>>>
EOF
mutate "create_runner だけの PAT を通す形に戻す（作成の後の読み取りで落ちる）" $PY <<'EOF'
<<<<
    if "api" not in scopes:
====
    if "api" not in scopes and "create_runner" not in scopes:
>>>>
EOF
mutate "メンバーでない（404）プロジェクトを権限不足として数えず中断する" $PY <<'EOF'
<<<<
            if e.status == 404:
====
            if False:
>>>>
EOF
mutate "terraform console の終了コードを見ない" $PY <<'EOF'
<<<<
    if proc.returncode != 0:
        raise InputError("terraform console が終了コード
====
    if False:
        raise InputError("terraform console が終了コード
>>>>
EOF
mutate "terraform console の標準エラー（validation の違反）を見ない" $PY <<'EOF'
<<<<
    if err.strip():
        raise InputError("terraform console が標準エラーに出力しました
====
    if False:
        raise InputError("terraform console が標準エラーに出力しました
>>>>
EOF
mutate "terraform console の標準出力が 1 行かを見ない（警告が値より前に混ざる）" $PY <<'EOF'
<<<<
    if len(lines) != 1:
====
    if len(lines) < 1:
>>>>
EOF
mutate "primary と extra_runners の重複を見ない" $PY <<'EOF'
<<<<
            if t[key] in seen:
====
            if False:
>>>>
EOF
mutate "extra_runners が無い tfvars（旧形式）を 0 件として続ける" $PY <<'EOF'
<<<<
    if not isinstance(runners, list):
        raise InputError("var.gitlab_runner に extra_runners（list）がありません")
====
    if not isinstance(runners, list):
        runners = []
>>>>
EOF
mutate "置き場の書き込み時刻の比べる向きを逆にする" $PY <<'EOF'
<<<<
        if parse_time(ts) > than:
====
        if parse_time(ts) < than:
>>>>
EOF
mutate "時刻 A が B より後かの向きを逆にする" $PY <<'EOF'
<<<<
    return 0 if parse_time(args.a) > parse_time(args.b) else 1
====
    return 0 if parse_time(args.a) < parse_time(args.b) else 1
>>>>
EOF
mutate "manager の version が null のとき None という文字列を渡す" $PY <<'EOF'
<<<<
    versions = sorted({m.get("version") or "" for m in hits})
====
    versions = sorted({str(m.get("version")) for m in hits})
>>>>
EOF
mutate "--dry-run でも事前検査が GitLab を叩く" $SH <<'EOF'
<<<<
  if (( ${DRY_RUN:-0} )); then
    printf '\033[0;90m[ DRY ]\033[0m PAT のスコープとプロジェクトの権限を確認する（project=%s）\n' "$ids"
    return 0
  fi
====
>>>>
EOF
mutate "一時ファイルを格納の後に消さない（token がディスクに残る）" $PY <<'EOF'
<<<<
            try:
                os.unlink(path)
            except OSError:
                pass
====
            pass
>>>>
EOF
mutate "--store-via-file の目印の有無を Runner を作る前に見ない" $PY <<'EOF'
<<<<
    if args.store_via_file and not any(FILE_PLACEHOLDER in a for a in store_cmd):
====
    if False:
>>>>
EOF
# 実測が空でも else に落ちて「一致しています」と言っていた形。照合が一度も成立していないのに
# 肯定的な結論を出すため、ピンが無視されていても気づけない。
mutate "版を取得できなくても一致と報告する" $SH <<'EOF'
<<<<
  if [[ -z "$actual" ]]; then
    warn "Runner の版を取得できませんでした（GitLab の応答に version がありません）"
    warn "版の照合はできていません。tfvars のピン（${pinned}）どおりかは未確認です"
    return 0
  fi

  if [[ "$actual" != "$pinned" ]]; then
====
  if [[ -n "$actual" && "$actual" != "$pinned" ]]; then
>>>>
EOF
mutate "入力不正（時刻を解けない）でも待ち続ける" $SH <<'EOF'
<<<<
    if (( rc == 2 )); then
      glr_print_results "$out"
      return 2
    fi
====
>>>>
EOF
mutate "PAT を python3 の引数で渡す" $SH <<'EOF'
<<<<
  GITLAB_API_URL="$GLR_API_URL" GITLAB_API_TOKEN="$GLR_PAT" python3 "${GLR_LIB_DIR}/gitlab_runner.py" "$@"
====
  GITLAB_API_URL="$GLR_API_URL" python3 "${GLR_LIB_DIR}/gitlab_runner.py" --pat "$GLR_PAT" "$@"
>>>>
EOF
mutate "--dry-run でも Runner を作る" $SH <<'EOF'
<<<<
  if (( ${DRY_RUN:-0} )); then
    printf '\033[0;90m[ DRY ]\033[0m GitLab に Runner を作成して格納する（project=%s store=%s）\n' "$project" "$store"
    return 0
  fi
====
>>>>
EOF

echo
total=$((caught + missed + inapplicable))
echo "検知 ${caught} / 見逃し ${missed} / 適用できず ${inapplicable}（変異 ${total} 件）"
if (( inapplicable > 0 || caught + missed != EXPECTED_MUTATIONS )); then
  echo "ERROR: 変異の適用数が想定と違います（適用 $((caught + missed)) 件 / 期待 ${EXPECTED_MUTATIONS} 件、適用できず ${inapplicable} 件）"
  exit 1
fi
(( missed == 0 ))
