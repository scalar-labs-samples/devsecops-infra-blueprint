#!/usr/bin/env sh
# scripts/check-kyverno-test-log.sh のガードをわざと 1 つずつ壊し、検査が ERROR で落ちるかを確かめる（負のテスト）。
#
# 使い方: sh scripts/tests/check-kyverno-test-log.mutation.sh <LOG>
#   LOG は kyverno test terraform/policies/tests --remove-color の出力（CI では直前のステップが作る）。
#   実ファイルは書き換えず、複製を壊して検査に渡す。
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "${HERE}/../.." && pwd)
SUT="${REPO_ROOT}/scripts/check-kyverno-test-log.sh"
SRC="${1:-}"

# 壊し方が陳腐化して適用されなくなっても「検知 0 / 見逃し 0」で緑にしない
EXPECTED_MUTATIONS=8

if [ -z "${SRC}" ] || [ ! -r "${SRC}" ]; then
  echo "ERROR: kyverno test の出力ファイルを引数に渡すこと（読めません: ${SRC}）" >&2
  exit 1
fi

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
trap 'rm -rf "${WORK}"; exit 1' HUP INT TERM

L="${WORK}/log"

# sed -i は GNU と BSD で書式が違うため使わない
edit() { sed "$@" "${L}" > "${L}.new" && mv "${L}.new" "${L}"; }
edit_awk() { awk "$1" "${L}" > "${L}.new" && mv "${L}.new" "${L}"; }

caught=0
missed=0

# 陽性対照: 壊していない出力は通らなければならない
cp "${SRC}" "${L}"
if ! baseline=$(sh "${SUT}" "${L}" 2>&1); then
  echo "ERROR: 壊していない出力で検査が落ちました（ハーネスまたは検査が壊れています）" >&2
  echo "${baseline}" >&2
  exit 1
fi
echo "=== 陽性対照: 壊していない出力は通過（${baseline}） ==="
echo

# 期待した ERROR で落ちたかまで見る（別のガードが代わりに落としても、狙ったガードを外したことに気づけるように）
try() {
  name="$1"; mutate="$2"; expect="$3"
  cp "${SRC}" "${L}"
  "${mutate}"
  if cmp -s "${SRC}" "${L}"; then
    printf 'BUG  %-40s ← 変異が出力に適用されていない\n' "${name}"
    missed=$((missed + 1))
    return
  fi
  if out=$(sh "${SUT}" "${L}" 2>&1); then
    printf 'MISS %-40s ← 壊したのに検査が通った\n' "${name}"
    echo "${out}" | sed 's/^/       /'
    missed=$((missed + 1))
  elif ! echo "${out}" | grep -qF "${expect}"; then
    printf 'MISS %-40s ← 期待した「%s」以外の ERROR で落ちた\n' "${name}" "${expect}"
    echo "${out}" | sed 's/^/       /'
    missed=$((missed + 1))
  else
    printf 'OK   %-40s 検知: %s\n' "${name}" "$(echo "${out}" | grep -E 'ERROR' | head -1 | cut -c1-110)"
    caught=$((caught + 1))
  fi
}

# m01・m05 は 1 件目の結果の行だけを書き換える（sed の 0,/re/ は BSD に無いので awk）
m01() { edit_awk '!d && /│ Ok +│$/ { sub(/│ Ok +│$/, "│ Excluded │"); d = 1 } { print }'; }
m02() { edit '/^Test Summary:/d'; }
m03() { edit 's/│/|/g'; }
m04() { edit -E 's/and 0 tests failed$/and 1 tests failed/'; }
m05() { edit_awk '!d && /│ Ok +│$/ { d = 1; next } { print }'; }
m06() { : > "${L}"; }
m07() { edit -E 's/^Test Summary: [0-9]+ tests passed/Test Summary: 0 tests passed/'; }
m08() { cat "${L}" "${L}" > "${L}.new" && mv "${L}.new" "${L}"; }

try "01 1 件を REASON Excluded にする"     m01 "REASON が Ok でないケースがある: Excluded"
try "02 Test Summary の行を消す"             m02 "の行がありません"
try "03 表の罫線の文字を変える"            m03 "結果の行から数えた Ok（0 件）"
try "04 Summary の failed を 1 にする"       m04 "1 件が失敗しています"
try "05 結果の行を 1 行消す"                m05 "結果の行から数えた Ok"
try "06 出力を空にする"                      m06 "の行がありません"
try "07 Summary の passed を 0 にする"       m07 "ケースが 0 件です"
try "08 2 回分の出力をつなげる"             m08 "Test Summary の行が複数あります"

echo
printf '=== 検知 %d 件 / 見逃し %d 件 ===\n' "${caught}" "${missed}"

applied=$((caught + missed))
if [ "${applied}" -ne "${EXPECTED_MUTATIONS}" ]; then
  echo "ERROR: 変異の実行数が想定と違います（${applied} 件 / 期待 ${EXPECTED_MUTATIONS} 件）" >&2
  echo "       壊し方を増減したら EXPECTED_MUTATIONS も更新すること" >&2
  exit 1
fi
if [ "${missed}" -ne 0 ]; then
  exit 1
fi
