#!/bin/bash
# startup_script.sh.tpl のガードをわざと1つずつ壊し、
# gcp-runner-startup-script.spec.sh が気づくかを確かめる。
#
# 使用方法: ./scripts/tests/gcp-runner-startup-script.mutation.sh
#
# 前提: gcloud / gitlab-runner は spec 側でスタブされるため GCP 認証は不要。
#       レンダリング検査を伴う変異があるため terraform は必須。
#
# テストは「通るように書く」ことができてしまう。それではガードが本当に効いて
# いるか分からないため、ガードを1つずつ壊してテストが FAIL になることを見る。
# 壊したのにテストが通った箇所（MISS）は、そのテストが何も見ていないということ。
#
# 置換対象はテンプレートと spec の中身そのものなので、変数を展開させてはいけない。
# 単引用符は意図したものなので、ファイル全体で SC2016 を止める。
# shellcheck disable=SC2016
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
SPEC="${HERE}/gcp-runner-startup-script.spec.sh"
TPL="terraform/modules/gcp/gitlab-runner/startup_script.sh.tpl"
# spec 自身の件数ガード・重複検出を守る変異があるため、spec も書き換え対象に含める。
SPEC_REL="scripts/tests/gcp-runner-startup-script.spec.sh"
TARGETS=("$TPL" "$SPEC_REL")

# spec の 7（レンダリング検査）でしか捕まらない変異があるため、terraform 無しでは
# 「壊したのに緑」が正しく MISS として出せない。skip させずにここで止める。
if ! command -v terraform >/dev/null 2>&1; then
  echo "ERROR: terraform が必要（レンダリング検査を伴う変異があるため）。" >&2
  exit 1
fi
export REQUIRE_TERRAFORM=1

BACKUP=$(mktemp -d)
# 退避名はパス由来にする。basename だと同名ファイルを足したときに restore が別のファイルを書き戻す。
for t in "${TARGETS[@]}"; do cp "${ROOT}/${t}" "${BACKUP}/${t//\//_}"; done
restore() {
  local t
  for t in "${TARGETS[@]}"; do cp "${BACKUP}/${t//\//_}" "${ROOT}/${t}"; done
}
trap 'restore; rm -rf "$BACKUP"' EXIT

caught=0; missed=0

# 置換前の文字列は完全一致なので、terraform fmt を通したりコメントを1行足したり
# すると、その変異は静かに SKIP になる。全件 SKIP でも「検知 0 / 見逃し 0」で
# 緑になってしまうため、適用できた件数を数えて固定する。
readonly EXPECTED_MUTATIONS=7

try() {
  local name="$1" target="$2" before="$3" after="$4"
  restore
  local file="${ROOT}/${target}"
  local sum_before sum_after
  sum_before=$(cksum < "$file")
  local prc=0 dup
  dup="$(python3 - "$file" "$before" "$after" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]); t = p.read_text(encoding="utf-8")
n = t.count(sys.argv[2])
if n > 1:
    print(n)
    sys.exit(3)
p.write_text(t.replace(sys.argv[2], sys.argv[3], 1), encoding="utf-8")
PY
)" || prc=$?
  # 置換対象が複数箇所にあるときは適用しない。先頭だけ壊して回すと、狙いと違う場所を
  # 壊して「見逃し」になるか、無関係な検査に偶然検知される。壊していないので検知でも
  # 見逃しでもないが、緑にしないため見逃し側に数える。
  if (( prc == 3 )); then
    printf '\033[0;31mDUP \033[0m %-52s ← 置換対象が %s に %s 箇所ある（一意になるまで伸ばすこと）\n' "$name" "$target" "$dup"
    missed=$((missed+1))
    return
  fi
  # python3 自体が落ちた場合も中身は変わらない。「対象コードが見つからない」と
  # 言うと、原因を変異の陳腐化だと誤らせてテンプレート側を疑わせる。
  if (( prc != 0 )); then
    printf '\033[0;33mSKIP\033[0m %-52s（変異を適用できない: python3 が失敗）\n' "$name"
    return
  fi
  sum_after=$(cksum < "$file")
  # grep ではなく実際に中身が変わったかで判定する。複数行の置換対象でも取りこぼさない。
  if [ "$sum_before" = "$sum_after" ]; then
    printf '\033[0;33mSKIP\033[0m %-52s（対象コードが見つからない）\n' "$name"
    return
  fi
  local out
  local rc=0
  # 検知の判定は spec の終了コードで行う。出力の "0 failed" を見ると、
  # check がまるごと消えて件数ガードで落ちた場合（"0 failed" と出たまま exit 1）を
  # 「壊したのにテストが通った」と誤報する。
  out=$(bash "$SPEC" 2>&1) || rc=$?
  if (( rc == 0 )); then
    printf '\033[0;31mMISS\033[0m %-52s ← 壊したのにテストが通った\n' "$name"
    missed=$((missed+1))
  else
    local n
    n=$(grep -c '^FAIL - ' <<<"$out")
    printf '\033[0;32mOK  \033[0m %-52s 検知（%s 件が FAIL）\n' "$name" "$n"
    caught=$((caught+1))
  fi
}

# try が複数箇所の置換対象を適用する形に退化しても、全変異が 1 箇所である限り
# 結果は変わらず緑のまま。毎回、必ず複数箇所ある文字列（改行）を渡して、適用せずに
# 見逃し側へ数えることを見る（件数だけだと、適用して MISS になった場合と区別できない）。
try "自己診断" "$TPL" $'\n' '' >/dev/null
if (( missed != 1 )) || ! cmp -s "${ROOT}/${TPL}" "${BACKUP}/${TPL//\//_}"; then
  echo "ERROR: 自己診断が通りませんでした。複数箇所にある置換対象を適用しています" >&2
  exit 1
fi
missed=0

echo "=== わざと壊して、テストが気づくかを見る ==="
echo

# 本 MR が直した不具合その1。config.toml 全体で判定すると2本目が登録されない。
try "冪等判定を [[runners]] の一括判定に戻す" \
    "$TPL" \
    '  if [ -f "$CONFIG_TOML" ] && [[ "$(cat "$CONFIG_TOML")" == *"$token"* ]]; then' \
    '  if grep -q "^\[\[runners\]\]" "$CONFIG_TOML" 2>/dev/null; then'

# 本 MR が直した不具合その2。register をスキップした Runner に按分が届かなくなる。
try "登録済み Runner への limit 追従をやめる" \
    "$TPL" \
    'sync_runner_limits "${runner_limit}"' \
    ''

# 按分が効かないと1プロジェクトのバーストが他方を待たせる。
# shellcheck disable=SC1003  # 末尾の \ はテンプレートの行継続そのもの。引用符のエスケープではない
try "--limit を渡すのをやめる" \
    "$TPL" \
    '    --limit "${runner_limit}" \' \
    ''

# primary を素で呼ぶと register 失敗時に set -e が走り、相乗り分の登録も
# limit / concurrent の追従も config.toml の権限設定も実行されない。
try "primary の register から || ガードを外す" \
    "$TPL" \
    'register_runner "${runner_token_secret_id}" || echo "ERROR: failed to register runner for ${runner_token_secret_id}. $RESTART_HINT" >&2' \
    'register_runner "${runner_token_secret_id}"'

# 失敗を握りつぶすと「未登録」と「権限不足・Secret 不在」が区別できなくなる。
try "Secret 読み取りの失敗を握りつぶす" \
    "$TPL" \
    '    --project="${project_id}" 2>"$GCLOUD_ERR"' \
    '    --project="${project_id}" 2>"$GCLOUD_ERR" || true'

# 並行 MR の合流で check 群がまるごと落ちる形。FAIL は 1 件も出ないので、
# 出力の "0 failed" を見ている限り緑のまま通る。件数ガードだけが検出できる。
try "spec から check を1件落とす" \
    "$SPEC_REL" \
    'check "古い limit が残らない" "0" "$(grep -c '"'"'limit = 9'"'"' "$CONFIG_TOML")"
' \
    ''

# 同名の check を作る形。FAIL 行に出るのは check 名だけなので、同名だとログからは
# どちらが落ちたか分からない。spec 側の重複検出だけが検出できる。check 名の記録
# そのものを外した場合も、この変異が MISS に変わって鳴る。
try "check 名を別の check と同名にする" \
    "$SPEC_REL" \
    'check "古い limit が残らない"' \
    'check "登録済みの Runner にも limit が入る"'

echo
applied=$((caught + missed))
printf '検知 %d / 見逃し %d（適用できた変異 %d、期待 %d）\n' \
  "$caught" "$missed" "$applied" "$EXPECTED_MUTATIONS"

if (( applied != EXPECTED_MUTATIONS )); then
  printf '\033[0;31m変異の適用数が期待と違う。置換対象のコードが変わっている。\033[0m\n'
  exit 1
fi
(( missed == 0 ))
