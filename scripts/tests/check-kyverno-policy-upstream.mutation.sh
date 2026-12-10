#!/usr/bin/env sh
# scripts/check-kyverno-policy-upstream.sh のガードをわざと 1 つずつ壊し、
# 検査が ERROR で落ちるかを確かめる（負のテスト）。
#
# 使い方: sh scripts/tests/check-kyverno-policy-upstream.mutation.sh
#
# 実ファイルは書き換えない。terraform/policies を一時ディレクトリに複製し、
# 複製側を壊して検査に引数で渡す。
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "${HERE}/../.." && pwd)
SUT="${REPO_ROOT}/scripts/check-kyverno-policy-upstream.sh"
SRC="${REPO_ROOT}/terraform/policies"

# 壊し方が陳腐化して適用されなくなっても「検知 0 / 見逃し 0」で緑にしない
EXPECTED_MUTATIONS=8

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

caught=0
missed=0
T=""
D=""

reset_tree() {
  rm -rf "${WORK}/tree"
  cp -R "${PRISTINE}" "${WORK}/tree"
  T="${WORK}/tree"
  D="${T}/pod-security-baseline"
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

m01() { edit "${D}/disallow-host-path.yaml" 's/- Audit$/- Deny/'; }
m02() { cp "${D}/disallow-host-path.yaml" "${D}/my-policy.yaml"; }
m03() { rm "${D}/restrict-sysctls.yaml"; }
m04() { rm "${D}/SHA256SUMS"; }
m05() { : > "${D}/SHA256SUMS"; }
m06() { edit "${D}/SHA256SUMS" '1s/  / /'; }
m07() { edit "${D}/SHA256SUMS" '/ restrict-sysctls.yaml$/d'; }
m08() { rm -rf "${D}"; }

try "01 公式のファイルを書き換える"             m01
try "02 SHA256SUMS に無いファイルを足す"        m02
try "03 SHA256SUMS に載っているファイルを消す"  m03
try "04 SHA256SUMS を消す"                      m04
try "05 SHA256SUMS を空にする"                  m05
try "06 SHA256SUMS の書式を崩す"                m06
try "07 SHA256SUMS から 1 行消す"               m07
try "08 ディレクトリごと消す"                   m08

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
