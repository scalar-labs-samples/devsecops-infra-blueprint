#!/usr/bin/env sh
# scripts/check-kyverno-policy-tests.sh のガードをわざと 1 つずつ壊し、
# 検査が ERROR で落ちるかを確かめる（負のテスト）。
#
# 使い方: sh scripts/tests/check-kyverno-policy-tests.mutation.sh
#
# 実ファイルは書き換えない。terraform/policies を一時ディレクトリに複製し、
# 複製側を壊して検査に引数で渡す。
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "${HERE}/../.." && pwd)
SUT="${REPO_ROOT}/scripts/check-kyverno-policy-tests.sh"
SRC="${REPO_ROOT}/terraform/policies"

# 壊し方が陳腐化して適用されなくなっても「検知 0 / 見逃し 0」で緑にしない
EXPECTED_MUTATIONS=24

for p in "${SUT}" "${SRC}"; do
  if [ ! -e "${p}" ]; then
    echo "ERROR: ${p} がありません" >&2
    exit 1
  fi
done

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
trap 'rm -rf "${WORK}"; exit 1' HUP INT TERM

PRISTINE="${WORK}/pristine"
cp -R "${SRC}" "${PRISTINE}"

# sed -i は GNU と BSD で書式が違うため使わない
edit() { f="$1"; shift; sed "$@" "${f}" > "${f}.new" && mv "${f}.new" "${f}"; }

# results から <policy> の n 番目のケース（- policy: 〜 result: の 1 ブロック）を消す
drop_case() {
  f="$1"; policy="$2"; nth="$3"
  awk -v p="- policy: ${policy}" -v nth="${nth}" '
    $0 == p { seen++; if (seen == nth) { skip = 1; next } }
    skip && /^  result: / { skip = 0; next }
    !skip { print }
  ' "${f}" > "${f}.new" && mv "${f}.new" "${f}"
}

caught=0
missed=0
T=""
TEST_YAML=""

reset_tree() {
  rm -rf "${WORK}/tree"
  cp -R "${PRISTINE}" "${WORK}/tree"
  T="${WORK}/tree"
  TEST_YAML="${T}/tests/pod-security-baseline/kyverno-test.yaml"
  EXC_TEST_YAML="${T}/tests/exceptions-falco/kyverno-test.yaml"
}

# 陽性対照: 壊していないツリーは通らなければならない
reset_tree
if ! baseline=$(sh "${SUT}" "${T}" 2>&1); then
  echo "ERROR: 壊していないツリーで検査が落ちました（ハーネスまたは検査が壊れています）" >&2
  echo "${baseline}" >&2
  exit 1
fi
echo "=== 陽性対照: 壊していないツリーは通過 ==="
echo

try() {
  name="$1"; mutate="$2"
  reset_tree
  "${mutate}"
  if diff -r "${PRISTINE}" "${T}" >/dev/null 2>&1; then
    printf 'BUG  %-44s ← 変異がツリーに適用されていない\n' "${name}"
    missed=$((missed + 1))
    return
  fi
  if out=$(sh "${SUT}" "${T}" 2>&1); then
    printf 'MISS %-44s ← 壊したのに検査が通った\n' "${name}"
    echo "${out}" | sed 's/^/       /'
    missed=$((missed + 1))
  else
    printf 'OK   %-44s 検知: %s\n' "${name}" \
      "$(echo "${out}" | grep -E 'ERROR' | head -1 | sed 's#/[^ ]*/##g' | cut -c1-110)"
    caught=$((caught + 1))
  fi
}

# pod-security-baseline/ の 10 本は exceptions-pod にも載っているので、テストは全部消す
m01() { rm -rf "${T}/tests/"*; }
m02() { edit "${T}/pod-security-baseline/disallow-host-path.yaml" 's/^  name: disallow-host-path$/  name: new-policy/' \
  && mv "${T}/pod-security-baseline/disallow-host-path.yaml" "${T}/pod-security-baseline/new-policy.yaml" \
  && cp "${PRISTINE}/pod-security-baseline/disallow-host-path.yaml" "${T}/pod-security-baseline/"; }
# disallow-host-path のケースの並びは Deployment fail / Pod fail / Deployment pass / Pod pass
m03() { drop_case "${TEST_YAML}" disallow-host-path 1; }
m04() { drop_case "${TEST_YAML}" disallow-host-path 4; }
m05() { rm "${T}/pod-security-baseline/restrict-sysctls.yaml"; }
m06() { edit "${TEST_YAML}" -e '/^policies:$/,/^resources:/{/^- /d;}' -e 's/^policies:$/policies: [..\/..\/pod-security-baseline\/disallow-capabilities.yaml]/'; }
m07() { edit "${TEST_YAML}" 's/^  result: /  result:  /; s/^- policy: /-   policy: /'; }
m08() { edit "${T}/pod-security-baseline/disallow-selinux.yaml" 's/^  name: disallow-selinux$/    name: disallow-selinux/'; }
m09() { edit "${TEST_YAML}" '/^  kind: /d'; }
m10() { for n in 4 3 2 1; do drop_case "${TEST_YAML}" restrict-sysctls "${n}"; done; }
# restrict-sysctls の並びも同じなので、2 番目と 4 番目が Pod
m11() { drop_case "${TEST_YAML}" restrict-sysctls 4; drop_case "${TEST_YAML}" restrict-sysctls 2; }

# 例外。falco の skip は exceptions-falco にしか無い
m12() { edit "${EXC_TEST_YAML}" -e '/^exceptions:$/d' -e '/^- ..\/..\/exceptions\/falco.yaml$/d'; }
m13() { edit "${EXC_TEST_YAML}" '/^  result: skip$/s/skip/pass/'; }
m14() { cp "${T}/exceptions/falco.yaml" "${T}/exceptions/new-exception.yaml" \
  && edit "${T}/exceptions/new-exception.yaml" 's/^  name: falco$/  name: new-exception/'; }
m15() { edit "${T}/exceptions/node-exporter.yaml" 's/^  - name: /  -   name: /'; }
m16() { edit "${EXC_TEST_YAML}" 's/^- ..\/..\/exceptions\/falco.yaml$/&\
- ..\/..\/exceptions\/node-exporter.yaml/'; }
m17() { edit "${T}/exceptions/beyla.yaml" 's/\]\.all(s,$/].all(s, cel.bind(t, true, t) \&\&/'; }
# bind 以外の cel.* を、'#' を含む文字列の後ろに置く（cel.bind だけを見る・行の途中の # で切る検査は見逃す）
m18() { edit "${T}/exceptions/falco.yaml" "s/\\]\\.all(s,\$/].all(s, '#' != '' \\&\\& cel.index(0) == 0 \\&\\&/"; }
# cel と . の間で行を折る（同じ行で cel. が隣り合う形だけを見る検査は見逃す）
m19() { edit "${T}/exceptions/node-exporter.yaml" 's/\]\.all(s,$/].all(s, cel\
          .index(0) == 0 \&\&/'; }
# 折り返した行頭に記号 1 文字を置いてから cel（前置きを 2 文字以上と仮定する検査は見逃す）
m20() { edit "${T}/exceptions/chaos-daemon.yaml" 's/\]\.all(s,$/].all(s,\
          (cel.bind(t, true, t)) \&\&/'; }
# cel 以外の、webhook の CEL 環境に無い拡張（cel. だけを見る検査は見逃す）
m21() { edit "${T}/exceptions/beyla.yaml" 's/\]\.all(s,$/].all(s,\
          !math.isNaN(1.0) \&\&/'; }
m22() { edit "${T}/exceptions/falco.yaml" "s/\\]\\.all(s,\$/].all(s, [base64.encode(b'a')].size() == 1 \\&\\&/"; }
m23() { edit "${T}/exceptions/node-exporter.yaml" "s/\\]\\.all(s,\$/].all(s, regex.replace('a', 'a', 'b') == 'b' \\&\\&/"; }
m24() { edit "${T}/exceptions/chaos-daemon.yaml" 's/\]\.all(s,$/].all(s, proto.hasExt(s, google.api.http) || true \&\&/'; }

try "01 テストを全部消す"                       m01
try "02 テストの無いポリシーを足す"             m02
try "03 1 本の Deployment の fail を消す"       m03
try "04 1 本の Pod の pass を消す"              m04
try "05 テストが参照するポリシーを消す"         m05
try "06 policies: をフロー形式にする"           m06
try "07 results の字下げを変える"               m07
try "08 metadata.name の字下げを変える"         m08
try "09 results から kind を消す"               m09
try "10 1 本のケースを全部消す"                 m10
try "11 1 本の Pod のケースを全部消す"          m11
try "12 例外をテストの exceptions: から外す"    m12
try "13 例外の skip のケースを消す"             m13
try "14 テストの無い例外を足す"                 m14
try "15 policyRefs の字下げを変える"            m15
try "16 1 テストに例外を 2 件載せる"            m16
try "17 例外の式に cel.bind を使う"            m17
try "18 例外の式に # の後ろで cel.* を使う"    m18
try "19 例外の式で cel と . の間で行を折る"    m19
try "20 例外の式で行頭の ( の後に cel を置く" m20
try "21 例外の式に math.* を使う"           m21
try "22 例外の式に base64.* を使う"         m22
try "23 例外の式に regex.* を使う"          m23
try "24 例外の式に proto.* を使う"          m24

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
