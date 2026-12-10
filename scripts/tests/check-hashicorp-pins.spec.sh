#!/usr/bin/env sh
# scripts/ci/check-hashicorp-pins.sh が、固定の書き戻しを 1 箇所ずつ止めることを固定する。
# .gitlab-ci.yml を複製して 1 箇所ずつ壊し、止まる（rc != 0）ことと、元のままなら通ることを見る。
# 使い方: sh scripts/tests/check-hashicorp-pins.spec.sh
# CI の lint ジョブの image（busybox sh）で走るよう POSIX sh で書く。
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "${HERE}/../.." && pwd)
SUT="${ROOT}/scripts/ci/check-hashicorp-pins.sh"
CI="${ROOT}/.gitlab-ci.yml"

# check がまるごと消えても「0 failed」で緑になるため、実行件数を固定する。
EXPECTED_CHECKS=14

[ -r "${SUT}" ] || { echo "ERROR: ${SUT} を読めません" >&2; exit 1; }
[ -r "${CI}" ] || { echo "ERROR: ${CI} を読めません" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
trap 'rm -rf "${WORK}"; exit 1' HUP INT TERM

pass=0
fail=0

# check <名前> <期待 rc: 0 か nonzero> <出力に含むべき ERE> <.gitlab-ci.yml を標準入力から読んで壊した版を出すコマンド（空なら無加工）>
check() {
  name="$1"; want_rc="$2"; want_re="$3"; mut="$4"
  rm -rf "${WORK}/r"; mkdir "${WORK}/r"
  if [ -n "${mut}" ]; then ${mut} < "${CI}" > "${WORK}/r/.gitlab-ci.yml"; else cp "${CI}" "${WORK}/r/.gitlab-ci.yml"; fi
  if [ -n "${mut}" ] && cmp -s "${CI}" "${WORK}/r/.gitlab-ci.yml"; then
    echo "FAIL ${name}: sed の式が .gitlab-ci.yml に当たらず、壊せていません（${mut}）"; fail=$((fail + 1)); return
  fi
  rc=0
  out=$(sh "${SUT}" "${WORK}/r" 2>&1) || rc=$?
  ok=1
  if [ "${want_rc}" = 0 ]; then [ "${rc}" -eq 0 ] || ok=0; else [ "${rc}" -ne 0 ] || ok=0; fi
  printf '%s\n' "${out}" | grep -qE -- "${want_re}" || ok=0
  if [ "${ok}" -eq 1 ]; then
    printf 'PASS %s (rc=%d)\n' "${name}" "${rc}"; pass=$((pass + 1))
  else
    printf 'FAIL %s (rc=%d, 期待 rc=%s, 含む /%s/)\n' "${name}" "${rc}" "${want_rc}" "${want_re}"
    printf '%s\n' "${out}" | sed 's/^/       | /'
    fail=$((fail + 1))
  fi
}

# 壊し方。どれも標準入力の .gitlab-ci.yml を読み、壊した版を標準出力に出す。
m_no_lockfile() { sed '/^        -lockfile=readonly$/d'; }
m_no_digest() { sed 's/@sha256:42ecfb25[0-9a-f]*//'; }
m_split_digest() { awk '/@sha256:42ecfb25/ && !d { sub(/@sha256:42ecfb25/, "@sha256:00000000"); d = 1 } { print }'; }
m_sha_empty() { sed 's/^\(  TERRAFORM_LINUX_AMD64_SHA256: \)"[0-9a-f]*"$/\1""/'; }
m_sha_nonhex() { sed 's/^\(  TERRAFORM_LINUX_AMD64_SHA256: "\)[0-9a-f]\{4\}/\1zzzz/'; }
m_no_strict() { sed 's/sha256sum --strict -c -$/sha256sum -c -/'; }
m_or_true() { sed 's/\(sha256sum --strict -c -\)$/\1 || true/'; }
m_var_latest() { awk '{ print } /^variables:$/ { print "  TF_IMAGE: \"hashicorp/terraform:latest\"" }'; }
m_var_other_digest() { awk '{ print } /^variables:$/ { print "  TF_IMAGE: \"hashicorp/terraform:1.14.8@sha256:0000000000000000000000000000000000000000000000000000000000000000\"" }'; }
m_var_quoted() { awk '{ print } /^variables:$/ { print "  TF_IMAGE: \"hashicorp/terraform:1.14.8@sha256:42ecfb253183ec823646dd7859c5652039669409b44daa72abf57112e622849a\"" }'; }
m_script_tag() { awk '{ print } /^variables:$/ { print "  # (dummy)" } /^    - curl -sfLO "https:\/\/releases\.hashicorp\.com\/terraform\/.*_linux_amd64\.zip"/ && !d { print "    - docker run hashicorp/terraform:1.14.7 version"; d = 1 }'; }
m_arm64_zip() { awk '{ print } /^    - curl -sfLO "https:\/\/releases\.hashicorp\.com\/terraform\/.*_linux_amd64\.zip"/ { print "    - curl -sfLO \"https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_arm64.zip\"" }'; }
m_fetch_sums() { awk '{ print } /^    - curl -sfLO "https:\/\/releases\.hashicorp\.com\/terraform\// { print "    - curl -sfLO \"https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_SHA256SUMS\"" }'; }

check "01 今の .gitlab-ci.yml は通る" 0 '^OK:' ''
check "02 継続行の -lockfile=readonly を消すと止まる" nonzero 'に -lockfile=readonly が無い' m_no_lockfile
check "03 イメージの digest を消す（タグだけ）と止まる" nonzero 'hashicorp/terraform:.*@sha256:<64桁>' m_no_digest
check "04 イメージの digest が場所で違うと止まる" nonzero 'digest が場所によって違います' m_split_digest
check "05 TERRAFORM_LINUX_AMD64_SHA256 を空にすると止まる" nonzero '64 桁の 16 進ではありません|1 つではありません' m_sha_empty
check "06 TERRAFORM_LINUX_AMD64_SHA256 が 16 進でないと止まる" nonzero '64 桁の 16 進ではありません' m_sha_nonhex
check "07 照合行から --strict を外すと止まる" nonzero '照合.*か所しかありません' m_no_strict
check "08 照合行に || true を足すと止まる" nonzero '照合.*か所しかありません' m_or_true
check "09 SHA256SUMS を配布元から取ると止まる" nonzero 'SHA256SUMS を配布元から取っています' m_fetch_sums
check "10 変数定義の hashicorp/terraform:latest を止める" nonzero 'hashicorp/terraform:.*@sha256:<64桁>' m_var_latest
check "11 変数定義の digest が他と違えば止める" nonzero 'digest が場所によって違います' m_var_other_digest
check "12 引用符で囲んだ正しい値は通す" 0 '^OK:' m_var_quoted
check "13 script 行の hashicorp/terraform:<タグだけ> を止める" nonzero 'hashicorp/terraform:.*@sha256:<64桁>' m_script_tag
check "14 arm64 の zip を照合なしで取る行を足したら止める" nonzero 'Terraform の zip を .* か所で取る' m_arm64_zip

echo
echo "=== ${pass} passed / ${fail} failed ==="
if [ $((pass + fail)) -ne "${EXPECTED_CHECKS}" ]; then
  echo "ERROR: check の実行数が想定と違います（$((pass + fail)) 件 / 期待 ${EXPECTED_CHECKS} 件）" >&2
  exit 1
fi
[ "${fail}" -eq 0 ]
