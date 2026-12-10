#!/bin/bash
# scripts/verify-gcp-ci-variable-scope.sh（WIF 変数4本の environment scope の確認）の判定を固定する。
# 使い方: bash scripts/tests/verify-gcp-ci-variable-scope.spec.sh
#
# glab はスタブする（PATH の先頭に置く）。スタブは叩かれた API のパスで応答を選ぶ:
#   projects/<id>/variables → FAKE_JSON のファイルを出して FAKE_RC で終わる
#   projects/<id>           → namespace が g1/g2/g3 のプロジェクト（FAKE_PROJECT_RC が 0 以外なら何も出さずに失敗）
#   groups/<path>/variables → ${WORK}/groups/<path>.json を出す（無ければ []）。<path>.rc があれば、実物の glab の
#                             403 と同じく標準出力にエラーの JSON、標準エラーに「glab: 403 Forbidden (HTTP 403)」を出してその値で終わる
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SUT="${HERE}/../verify-gcp-ci-variable-scope.sh"

# check がまるごと消えても「0 failed」で緑になるため、実行件数を固定する。
EXPECTED_CHECKS=18

[ -r "${SUT}" ] || { echo "ERROR: ${SUT} を読めません" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT

mkdir "${WORK}/bin" "${WORK}/groups"
cat > "${WORK}/bin/glab" <<'STUB'
#!/bin/sh
case "$*" in
  *projects/*/variables*)
    [ -n "${FAKE_JSON}" ] && cat "${FAKE_JSON}"
    exit "${FAKE_RC:-0}" ;;
  *groups/*/variables*)
    g=$(printf '%s' "$*" | sed -n 's#.*groups/\([^/?]*\)/variables.*#\1#p')
    if [ -e "${FAKE_GROUPS}/${g}.rc" ]; then
      printf '{"message":"403 Forbidden"}'
      echo "glab: 403 Forbidden (HTTP 403)" >&2
      exit "$(cat "${FAKE_GROUPS}/${g}.rc")"
    fi
    if [ -e "${FAKE_GROUPS}/${g}.json" ]; then cat "${FAKE_GROUPS}/${g}.json"; else printf '[]'; fi
    exit 0 ;;
  *projects/*)
    [ "${FAKE_PROJECT_RC:-0}" = 0 ] || exit "${FAKE_PROJECT_RC}"
    printf '{"id":123,"namespace":{"full_path":"g1/g2/g3"}}'
    exit 0 ;;
esac
exit 99
STUB
chmod +x "${WORK}/bin/glab"

# 値は出してはいけないので、どの場合も出力に含まれないことを見る。
SECRET=projects/123/locations/global/workloadIdentityPools/secret-pool

# var <key> <scope> → 変数1件の JSON
var() { printf '{"key":"%s","value":"%s","environment_scope":"%s","masked":true}' "$1" "${SECRET}" "$2"; }

KEYS="GOOGLE_WORKLOAD_IDENTITY_PROVIDER GOOGLE_PLAN_SERVICE_ACCOUNT GOOGLE_PLAN_REFRESH_SERVICE_ACCOUNT GOOGLE_APPLY_SERVICE_ACCOUNT"

# page <scope> [<scope> ...] → 4本それぞれに、渡した scope の値を持つ配列
page() {
  local out="" k s
  for k in ${KEYS}; do
    for s in "$@"; do out="${out}${out:+,}$(var "$k" "$s")"; done
  done
  printf '[%s]' "$out"
}

# group <full_path> <JSON> [<rc>] → 次の check の1回だけ、その group の変数の応答を差し替える
group() {
  local f="${WORK}/groups/${1//\//%2F}"
  printf '%s' "$2" > "${f}.json"
  [ -z "${3:-}" ] || printf '%s' "$3" > "${f}.rc"
}

pass=0
fail=0

# check <名前> <期待 rc: 0 か nonzero> <出力に含むべき ERE> <JSON の中身> <glab の rc> [引数 ...]
check() {
  local name="$1" want_rc="$2" want_re="$3" body="$4" grc="$5"
  shift 5
  printf '%s' "$body" > "${WORK}/vars.json"
  local rc=0 out
  out=$(PATH="${WORK}/bin:${PATH}" FAKE_JSON="${WORK}/vars.json" FAKE_RC="$grc" FAKE_GROUPS="${WORK}/groups" \
    bash "${SUT}" "$@" 2>&1) || rc=$?
  rm -f "${WORK}/groups/"*
  local ok=1
  if [ "$want_rc" = 0 ] && [ "$rc" -ne 0 ]; then ok=0; fi
  if [ "$want_rc" = nonzero ] && [ "$rc" -eq 0 ]; then ok=0; fi
  printf '%s\n' "$out" | grep -Eq -- "$want_re" || ok=0
  printf '%s\n' "$out" | grep -qF -- "${SECRET}" && ok=0
  if [ "$ok" = 1 ]; then
    pass=$((pass + 1)); echo "OK   ${name}"
  else
    fail=$((fail + 1)); echo "FAIL ${name}（rc=${rc}）"; printf '%s\n' "$out" | sed 's/^/       /'
  fi
}

check "4本とも gcp-test-* だけなら通る" 0 "^OK: " "$(page 'gcp-test-*')" 0
check "test と staging の両方がそろえば通る" 0 "test / staging の値がそろっています" \
  "$(page 'gcp-test-*' 'gcp-staging-*')" 0 test staging
check "--paginate で配列が続けて来ても読む" 0 "^OK: " "$(page 'gcp-test-*')$(printf '[%s]' "$(var OTHER '*')")" 0
check "* が残っていれば落とす（切り替えの前・再登録）" nonzero "scope \* の値があります" "$(page '*' 'gcp-test-*')" 0
check "完全一致の gcp-test は落とす" nonzero "gcp-test が gcp-<環境>-\* の形ではありません" "$(page 'gcp-test')" 0
check "引数の環境の値が無ければ落とす" nonzero "gcp-staging-\* の値がありません" "$(page 'gcp-test-*')" 0 test staging
check "1本だけ欠けていれば落とす" nonzero "GOOGLE_APPLY_SERVICE_ACCOUNT が1件もありません" \
  "[$(var GOOGLE_WORKLOAD_IDENTITY_PROVIDER 'gcp-test-*'),$(var GOOGLE_PLAN_SERVICE_ACCOUNT 'gcp-test-*'),$(var GOOGLE_PLAN_REFRESH_SERVICE_ACCOUNT 'gcp-test-*')]" 0
check "空の配列は合格にしない" nonzero "が1件もありません" "[]" 0
check "API が読めなければ落とす" nonzero "を読めませんでした" "" 1
check "JSON でなければ落とす" nonzero "JSON として読めません" "<html>" 0
check "環境名の形を確かめる" nonzero "環境名は英小文字と数字だけ" "$(page 'gcp-test-*')" 0 'test-*'

# 親 group（g1/g2/g3 → g1/g2 → g1）。プロジェクト側に一致する scope が無いジョブには group の * が届く。
group g1/g2/g3 "[$(var GOOGLE_WORKLOAD_IDENTITY_PROVIDER '*')]"
check "直上の group に * の値があれば落とす" nonzero "group g1/g2/g3 の GOOGLE_WORKLOAD_IDENTITY_PROVIDER に scope \* の値があります" \
  "$(page 'gcp-test-*')" 0
group g1 "[$(var GOOGLE_APPLY_SERVICE_ACCOUNT '*')]"
check "最上位の group まで辿る" nonzero "group g1 の GOOGLE_APPLY_SERVICE_ACCOUNT に scope \* の値があります" "$(page 'gcp-test-*')" 0
group g1/g2 "[$(var GOOGLE_PLAN_SERVICE_ACCOUNT 'gcp-test-*')]"
check "group に * 以外の scope でもあれば落とす（持ち主が二か所）" nonzero "group g1/g2 に GOOGLE_PLAN_SERVICE_ACCOUNT（scope gcp-test-\*）があります" \
  "$(page 'gcp-test-*')" 0
group g1/g2 "[$(var OTHER_KEY '*')]"
check "group の4本以外の変数は見ない" 0 "^OK: " "$(page 'gcp-test-*')" 0
group g1/g2 "" 1
check "読めない group は WARN で名指しし、OK に未確認の件数を出す" 0 "WARN: group g1/g2 の変数を読めませんでした（未確認）: glab: 403 Forbidden" "$(page 'gcp-test-*')" 0
group g1/g2 "" 1
check "読めない group があっても OK の行に未確認を出す" 0 "^OK: .*（読めなかった group 1 件は未確認）" "$(page 'gcp-test-*')" 0
FAKE_PROJECT_RC=1 check "プロジェクトの namespace が読めなければ落とす" nonzero "namespace を読めませんでした" "$(page 'gcp-test-*')" 0

total=$((pass + fail))
echo
echo "=== ${pass} passed / ${fail} failed（${total} 件） ==="
if [ "$total" -ne "$EXPECTED_CHECKS" ]; then
  echo "ERROR: 実行件数が ${total} 件です（期待 ${EXPECTED_CHECKS} 件）" >&2
  exit 1
fi
[ "$fail" -eq 0 ]
