#!/usr/bin/env sh
# terraform/modules 配下の tftest（*.tftest.hcl）を持つモジュールを走査し、それぞれで
#   terraform init -backend=false → terraform version → terraform test
# を回す。.gitlab-ci.yml の terraform_module_test ジョブが呼ぶ。
#
# 対象は列挙せず走査で決める。terraform test が読むのはモジュール直下と <モジュール>/tests/ だけで、
# それ以外（tests/sub/x.tftest.hcl 等、.tf の無いディレクトリ）の tftest は黙って無視されるので、孤児として ERROR にする。
#
# 落とす条件:
#   - 走査先が無い / tftest が 1 つも無い（パスが変わった・走査が壊れた）
#   - 孤児の tftest がある
#   - 回したモジュールが 0 件（tftest はあったが全部孤児）
#   - tftest を持つモジュールが helm / kubernetes / aws を使うのに、versions.tf で上限（< か ~>）が無い
#     （root と違う major で緑になるのを防ぐ。数値の照合まではしない）
#   - どれかのモジュールの init / test が失敗した（1 件で止めず、全部回してから落とす）
# 行末の「# gate:<名前>」は、変異テスト（scripts/tests/check-terraform-module-tests.mutation.sh）がその行を
# 消して検知を確かめる目印。動かしたら変異テストも直すこと。
# provider の版の方針は .gitlab-ci.yml の terraform_module_test のコメント参照。
#
# 使い方: sh scripts/check-terraform-module-tests.sh [MODULES_DIR]   （既定: terraform/modules）
#   引数を取るのは変異テストが一時ディレクトリの木を渡すため。terraform は PATH から引く。

set -eu

MODULES_DIR="${1:-terraform/modules}"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

[ -d "${MODULES_DIR}" ] || die "${MODULES_DIR} が無い。パスが変わった可能性がある（リポジトリルートから実行すること）"

LIST_FILE="$(mktemp)"
trap 'rm -f "${LIST_FILE}" "${LIST_FILE}.sorted"' EXIT

FAILED=""
FOUND=0

# モジュール = 直下に .tf があるディレクトリ。tftest は <モジュール>/ か <モジュール>/tests/ にあるものだけ拾われる。
module_of() { # $1 = tftest のパス。モジュールのディレクトリを出す
  dir="$(dirname "$1")"
  if [ "$(basename "${dir}")" = "tests" ]; then
    dirname "${dir}"
  else
    echo "${dir}"
  fi
}
# モジュールが使う helm / kubernetes / aws の provider に、上限（< か ~>）付きの version 制約があるか。
# 使う = ルートの .tf に resource / data / ephemeral "<provider>_..." か provider "<provider>" がある。
# 1 ブロック（"<名前> = {" から次の "}" まで）に source = hashicorp/<provider> と、< か ~> を含む version が
# 別の行・入れ子なしで書かれていれば OK。1 行宣言・入れ子は安全側に NG。required_providers の内側かどうかは見ない。
# コメントは行頭の # と、行頭から始まる /* */ だけ読み飛ばす。
check_bounds() { # $1 = モジュールのディレクトリ。NG があれば 1
  rc_bounds=0
  for prov in helm kubernetes aws; do
    grep -qE "^[[:space:]]*((resource|data|ephemeral)[[:space:]]+\"${prov}_|provider[[:space:]]+\"${prov}\")" "$1"/*.tf || continue
    cat "$1"/*.tf | awk -v src="hashicorp/${prov}" '
      /^[[:space:]]*#/ { next } # gate:linecomment
      inblk { if ($0 ~ /\*\//) inblk = 0; next }; /^[[:space:]]*\/\*/ { if ($0 !~ /\*\//) inblk = 1; next } # gate:blockcomment
      /^[[:space:]]*[A-Za-z0-9_-]+[[:space:]]*=[[:space:]]*\{/ { bsrc = 0; bver = 0; next }
      index($0, "source") && index($0, "\"" src "\"") { bsrc = 1; next }
      /^[[:space:]]*version[[:space:]]*=[[:space:]]*"[^"]*"/ {
        match($0, /"[^"]*"/); if (substr($0, RSTART, RLENGTH) ~ /(<|~>)/) bver = 1; next
      }
      /^[[:space:]]*\}/ { if (bsrc && bver) ok = 1; bsrc = 0; bver = 0 }
      END { exit ok ? 0 : 1 }' || {
      echo "ERROR: $1 は ${prov} provider を使うが、versions.tf に上限（< か ~>）付きの version が無い（root と同じ major に縛る。source と version は別の行・入れ子なしの標準形で書く）。" >&2
      rc_bounds=1
    }
  done
  return "${rc_bounds}"
}
has_tf() { [ -n "$(find "$1" -maxdepth 1 -type f -name '*.tf')" ]; }

# find の失敗（権限など）を「0 件」に丸めない。パイプに入れず、いったんファイルへ書く
find "${MODULES_DIR}" -type f -name '*.tftest.hcl' ! -path '*/.terraform/*' > "${LIST_FILE}.sorted" \
  || die "${MODULES_DIR} の走査（find）に失敗した"
sort "${LIST_FILE}.sorted" > "${LIST_FILE}"

: > "${LIST_FILE}.sorted"
while read -r TFTEST; do
  FOUND=$((FOUND + 1))
  MODULE="$(module_of "${TFTEST}")"
  has_tf "${MODULE}" || {
    echo "ERROR: ${TFTEST} は terraform test が拾わない場所にある（${MODULE} に .tf が無い。tftest は <モジュール>/ か <モジュール>/tests/ に置くこと）。" >&2
    FAILED="${FAILED} ${TFTEST}(orphan)" # gate:orphan
    continue
  }
  echo "${MODULE}" >> "${LIST_FILE}.sorted"
done < "${LIST_FILE}"

[ "${FOUND}" -ne 0 ] || die "${MODULES_DIR} に *.tftest.hcl が 1 つも無い。パスが変わった可能性がある" # gate:zero

sort -u "${LIST_FILE}.sorted" > "${LIST_FILE}"

CHECKED=0
# < /dev/null は、ループ内のコマンドが stdin からモジュールの一覧を食う事故の予防
while read -r MODULE; do
  echo "=== terraform test: ${MODULE}"
  check_bounds "${MODULE}" || FAILED="${FAILED} ${MODULE}(bound)" # gate:bound
  if ! { terraform -chdir="${MODULE}" init -backend=false -input=false -no-color < /dev/null \
    && terraform -chdir="${MODULE}" version \
    && terraform -chdir="${MODULE}" test -no-color < /dev/null; }; then
    FAILED="${FAILED} ${MODULE}"
  fi
  CHECKED=$((CHECKED + 1))
done < "${LIST_FILE}"

# 一覧が空だとループが 0 周して緑になる。回したモジュール数を門にして「0 件＝合格」を作らない
[ "${CHECKED}" -ne 0 ] || die "terraform test を実行したモジュールが 0 件。tftest は ${FOUND} 件見つかったが、どれも孤児だった" # gate:checked
[ -z "${FAILED}" ] || die "terraform test が失敗した対象:${FAILED}" # gate:failed
echo "OK: terraform test 完了 ${CHECKED} モジュール（tftest ${FOUND} ファイル）"
