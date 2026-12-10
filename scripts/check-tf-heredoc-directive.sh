#!/usr/bin/env sh
# Terraform の <<- ヒアドキュメントの中に、シェルのヒアドキュメントとテンプレート指令（%{）が
# 同居していたら落とす。
#
# <<- は全行の最小インデントを除去するが、行頭に %{~ があると除去されなくなる（Terraform
# 1.14.8 で実測）。中にシェルのヒアドキュメントがあると終端が行頭に来なくなり、後続の
# コマンドがすべて本文として書き出されて exit 0 で終わる。bash -n も通るため、以前の
# Kyverno ポリシー適用はこの形で kubectl を 1 回も実行していなかった。
# %{~ だけでなく %{ 全般を禁止するのは、除去の規則が指令の書き方で変わり、安全な形を
# 目で判別できないため。シェルのヒアドキュメントを使わずに environment で渡せば済む。
#
# 使い方: sh scripts/check-tf-heredoc-directive.sh [走査するディレクトリ（既定: terraform）]
set -eu

ROOT="${1:-terraform}"

if [ ! -d "${ROOT}" ]; then
  echo "ERROR: ${ROOT} が見つかりません（リポジトリルートから実行してください）" >&2
  exit 1
fi

files=$(find "${ROOT}" -type f -name '*.tf' | sort)
if [ -z "${files}" ]; then
  echo "ERROR: ${ROOT} 配下に .tf が1つも見つかりませんでした" >&2
  exit 1
fi

# 出力: 違反ごとに "VIOLATION <file>:<開始行>"、最後に "SUMMARY <<- の数> <シェルのヒアドキュメントを含む数>"。
# 閉じない <<- は "UNTERMINATED <file>:<開始行>"。
# shellcheck disable=SC2086  # files は find の出力で、パスに空白を含まない前提（terraform/ 配下）
result=$(awk '
  FNR == 1 {
    if (inb) { print "UNTERMINATED " prev ":" start }
    inb = 0
  }
  !inb && match($0, /<<-[A-Za-z_][A-Za-z0-9_]*[[:space:]]*$/) {
    marker = substr($0, RSTART + 3)
    sub(/[[:space:]]+$/, "", marker)
    inb = 1; start = FNR; prev = FILENAME; shell = 0; directive = 0; total++
    next
  }
  inb {
    line = $0
    if (line ~ "^[[:space:]]*" marker "[[:space:]]*$") {
      if (shell) with_shell++
      if (shell && directive) print "VIOLATION " FILENAME ":" start
      inb = 0
      next
    }
    # <<< はヒアストリングなので除外する
    if (line ~ /(^|[^<])<<-?[[:space:]]*["\047]?[A-Za-z_][A-Za-z0-9_]*/) shell = 1
    # %%{ はエスケープされたリテラル
    gsub(/%%\{/, "", line)
    if (line ~ /%\{/) directive = 1
  }
  END {
    if (inb) print "UNTERMINATED " prev ":" start
    printf "SUMMARY %d %d\n", total, with_shell
  }
' ${files})

summary=$(printf '%s\n' "${result}" | sed -n 's/^SUMMARY //p')
total=${summary% *}
with_shell=${summary#* }

# 1件も見つからないのは、走査先の取り違えか正規表現の陳腐化。合格にしない
if [ "${total}" -eq 0 ]; then
  echo "ERROR: ${ROOT} 配下に <<- のヒアドキュメントが1つも見つかりませんでした（走査先か検査の正規表現が壊れています）" >&2
  exit 1
fi

status=0
for kind in UNTERMINATED VIOLATION; do
  for loc in $(printf '%s\n' "${result}" | sed -n "s/^${kind} //p"); do
    case "${kind}" in
      UNTERMINATED) echo "ERROR: ${loc} の <<- が閉じていません（終端の行を検査が認識できない書式です）" >&2 ;;
      VIOLATION) echo "ERROR: ${loc} の <<- にシェルのヒアドキュメントとテンプレート指令（%{）が同居しています。値は local-exec の environment で渡し、シェルのヒアドキュメントをやめること" >&2 ;;
    esac
    status=1
  done
done

if [ "${status}" -eq 0 ]; then
  echo "OK: <<- ${total} 件を検査（うちシェルのヒアドキュメントを含むもの ${with_shell} 件）。テンプレート指令との同居なし"
fi
exit "${status}"
