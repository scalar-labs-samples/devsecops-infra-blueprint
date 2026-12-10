#!/usr/bin/env sh
# kyverno test の出力（--remove-color）を読み、全ケースが REASON Ok で合格したかを確かめる。
# namespaceSelector で外れたケースは期待値が fail でも REASON Excluded の合格に数えられ、
# ポリシーのラベル名を変えてもテストが緑のままになるため。
#
# 使い方: sh scripts/check-kyverno-test-log.sh <LOG>
set -eu

LOG="${1:-}"

die() { echo "ERROR: $*" >&2; exit 1; }

[ -n "${LOG}" ] || die "kyverno test の出力ファイルを引数に渡すこと"
[ -r "${LOG}" ] || die "${LOG} を読めません"

# 書式が変わって読めなくなったら黙って通さず落とす
summary=$(grep -E '^Test Summary: [0-9]+ tests passed and [0-9]+ tests failed$' "${LOG}") \
  || die "${LOG} に「Test Summary: N tests passed and M tests failed」の行がありません（CLI の出力書式が変わった可能性）"
[ "$(echo "${summary}" | wc -l | tr -d ' ')" -eq 1 ] || die "${LOG} に Test Summary の行が複数あります（テストのディレクトリを 1 つずつ渡していないか）"
passed=$(echo "${summary}" | awk '{print $3}')
failed=$(echo "${summary}" | awk '{print $7}')
[ "${failed}" -eq 0 ] || die "kyverno test で ${failed} 件が失敗しています"
[ "${passed}" -gt 0 ] || die "kyverno test のケースが 0 件です"

# 結果の行（│ <ID> │ ... │ <RESULT> │ <REASON> │）を REASON ごとに数える
counts=$(awk -F'│' '
  $2 ~ /^ *[0-9]+ *$/ {
    r = $(NF - 1); gsub(/^ +| +$/, "", r); n[r]++
  }
  END { for (r in n) print r " " n[r] }
' "${LOG}")

ok=$(echo "${counts}" | awk '$1 == "Ok" {print $2}')
ok="${ok:-0}"
others=$(echo "${counts}" | awk '$1 != "Ok" && $1 != "" {printf "%s %s 件 ", $1, $2}')

[ -z "${others}" ] || die "REASON が Ok でないケースがある: ${others}（Excluded なら、tests の values.yaml の namespace ラベルがポリシーの namespaceSelector と合っているか確認すること）"
[ "${ok}" -eq "${passed}" ] || die "結果の行から数えた Ok（${ok} 件）が Test Summary の passed（${passed} 件）と合いません（CLI の表の書式が変わった可能性）"

echo "OK: kyverno test の ${passed} 件すべてが REASON Ok で合格"
