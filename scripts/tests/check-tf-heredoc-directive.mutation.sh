#!/usr/bin/env sh
# scripts/check-tf-heredoc-directive.sh をわざと壊した入力にかけ、意図したガードで
# 落ちること・落ちてはいけない入力で落ちないことを確かめる（負のテスト）。
#
# 使い方: sh scripts/tests/check-tf-heredoc-directive.mutation.sh
#
# 実ファイルは書き換えない。変異は一時ディレクトリに作ったコピーに当てる。
# 落ちた理由まで照合するのは、別のガードが先に落ちているだけで緑になるのを防ぐため。
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "${HERE}/../.." && pwd)
SUT="${REPO_ROOT}/scripts/check-tf-heredoc-directive.sh"

# 実在するシェルのヒアドキュメント入りの <<- を1つ借りて変異の土台にする。
# 引用符付きの終端（<<'YAML'）と空白入り（<< KUBECONFIG）も別に試す。
BASE_PLAIN="${REPO_ROOT}/terraform/modules/kubernetes/vault/main.tf"
BASE_QUOTED="${REPO_ROOT}/terraform/modules/kubernetes/velero/main.tf"
BASE_SPACED="${REPO_ROOT}/terraform/environments/gcp/test/kubernetes/main.tf"

# ケースの総数を固定する。土台の書式が変わって変異が当たらなくなっても緑にしないため。
EXPECTED_CASES=12

reason_pattern() {
  case "$1" in
    VIOLATION) echo 'テンプレート指令（%{）が同居しています' ;;
    UNTERM)    echo 'が閉じていません' ;;
    ZERO)      echo 'のヒアドキュメントが1つも見つかりませんでした' ;;
    NOTF)      echo '.tf が1つも見つかりませんでした' ;;
    NODIR)     echo 'が見つかりません（リポジトリルートから' ;;
    *)         echo '' ;;
  esac
}

for p in "${SUT}" "${BASE_PLAIN}" "${BASE_QUOTED}" "${BASE_SPACED}"; do
  if [ ! -r "${p}" ]; then
    echo "ERROR: ${p} を読めません（リポジトリルートから実行してください）" >&2
    exit 1
  fi
done

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
trap 'rm -rf "${WORK}"; exit 1' HUP INT TERM

passed=0
failed=0
cases=0

# $1: ケース名 / $2: 期待（PASS か理由コード）/ $3: 走査するディレクトリ
expect() {
  cases=$((cases + 1))
  out=$(sh "${SUT}" "$3" 2>&1)
  rc=$?
  if [ "$2" = PASS ]; then
    if [ "${rc}" -eq 0 ]; then
      passed=$((passed + 1)); echo "OK     $1"
    else
      failed=$((failed + 1)); echo "FAIL   $1: 通るべき入力で落ちた"; echo "${out}" | sed 's/^/         /'
    fi
    return
  fi
  pat=$(reason_pattern "$2")
  if [ "${rc}" -eq 0 ]; then
    failed=$((failed + 1)); echo "MISS   $1: 壊したのに通った"
  elif printf '%s\n' "${out}" | grep -q -- "${pat}"; then
    passed=$((passed + 1)); echo "OK     $1（${2}）"
  else
    failed=$((failed + 1)); echo "WRONG  $1: ${2} 以外の理由で落ちた"; echo "${out}" | sed 's/^/         /'
  fi
}

# $1: 土台 / $2: この正規表現に当たる最初の行の直後に $3 を挿入 / $4: 出力ディレクトリ
# 挿入できなかったら（土台の書式が変わった）ケースごと失敗にする
inject() {
  mkdir -p "$4"
  awk -v re="$2" -v add="$3" '{ print } !done && $0 ~ re { print add; done = 1 }' "$1" > "$4/main.tf"
  if cmp -s "$1" "$4/main.tf"; then
    echo "ERROR: $1 に変異を挿入できませんでした（'$2' に当たる行がありません）" >&2
    exit 1
  fi
}

new_case() { d="${WORK}/$1"; mkdir -p "${d}"; echo "${d}"; }

echo "=== 陽性対照 ==="
expect "実リポジトリの terraform/" PASS "${REPO_ROOT}/terraform"

echo "=== 違反を検知するか ==="
inject "${BASE_PLAIN}" '<<EOF[[:space:]]*$' '      %{~if true}%{~endif}' "${WORK}/tilde"
expect "%{~ 付き指令" VIOLATION "${WORK}/tilde"

inject "${BASE_PLAIN}" '<<EOF[[:space:]]*$' '      %{if true}%{endif}' "${WORK}/notilde"
expect "~ の無い %{ 指令" VIOLATION "${WORK}/notilde"

inject "${BASE_QUOTED}" "<<'YAML'" '      %{~if true}%{~endif}' "${WORK}/quoted"
expect "引用符付きの終端（<<'YAML'）" VIOLATION "${WORK}/quoted"

inject "${BASE_SPACED}" '<< KUBECONFIG' '%{~if true}%{~endif}' "${WORK}/spaced"
expect "空白入りの開始（<< KUBECONFIG）" VIOLATION "${WORK}/spaced"

d=$(new_case dash)
cat > "${d}/main.tf" <<'TF'
locals {
  s = <<-EOT
    cat > f <<-END
    x
    END
    %{~if true}y%{~endif}
  EOT
}
TF
expect "シェル側も <<-END" VIOLATION "${d}"

echo "=== 通すべき入力を通すか ==="
d=$(new_case escaped)
cat > "${d}/main.tf" <<'TF'
locals {
  s = <<-EOT
    cat > f <<END
    %%{literal}
    END
  EOT
}
TF
expect "エスケープした %%{ はリテラル" PASS "${d}"

d=$(new_case herestring)
cat > "${d}/main.tf" <<'TF'
locals {
  s = <<-EOT
    cat <<< x
    %{~if true}y%{~endif}
  EOT
}
TF
expect "ヒアストリング <<< はシェルのヒアドキュメントではない" PASS "${d}"

echo "=== 走査できなかったときに落ちるか ==="
d=$(new_case unterminated)
printf 'locals {\n  s = <<-EOT\n    a\n}\n' > "${d}/main.tf"
expect "閉じない <<-" UNTERM "${d}"

d=$(new_case zero)
printf 'locals {\n  s = "a"\n}\n' > "${d}/main.tf"
expect "<<- が 0 件" ZERO "${d}"

d=$(new_case notf)
printf 'x\n' > "${d}/README.md"
expect ".tf が 0 件" NOTF "${d}"

expect "走査先が無い" NODIR "${WORK}/does-not-exist"

echo "---"
echo "合格 ${passed} / 失敗 ${failed} / 全 ${cases} 件"
if [ "${cases}" -ne "${EXPECTED_CASES}" ]; then
  echo "ERROR: ケース数が想定と違います（${cases} 件 / 期待 ${EXPECTED_CASES}）。ケースを増減したら EXPECTED_CASES を直すこと" >&2
  exit 1
fi
[ "${failed}" -eq 0 ]
