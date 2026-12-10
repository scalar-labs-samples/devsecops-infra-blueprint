#!/usr/bin/env sh
# scripts/check-schema-load-gcp.sh を、.gitlab-ci.yml の複製をわざと壊して ERROR で落ちるか確かめる（負のテスト）。
# 使い方: sh scripts/tests/check-schema-load-gcp.mutation.sh
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "${HERE}/../.." && pwd)
SUT="${REPO_ROOT}/scripts/check-schema-load-gcp.sh"
EXPECTED_MUTATIONS=13

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
trap 'rm -rf "${WORK}"; exit 1' HUP INT TERM

cd "${REPO_ROOT}" || exit 1
# 陽性対照
if ! out=$(sh "${SUT}" 2>&1); then
  echo "ERROR: 壊していない .gitlab-ci.yml で検査が落ちました" >&2
  echo "${out}" >&2
  exit 1
fi

caught=0; missed=0; broken=0
# $1: 名前 $2: 置換前（固定文字列、全出現） $3: 置換後 $4: 出るべき ERROR の一部
mutate() {
  name="$1"; from="$2"; to="$3"; expect="$4"
  f="${WORK}/ci.yml"
  awk -v a="${from}" -v b="${to}" '
    { while ((i = index($0, a)) > 0) { $0 = substr($0, 1, i - 1) b substr($0, i + length(a)) } print }
  ' .gitlab-ci.yml > "${f}"
  if cmp -s .gitlab-ci.yml "${f}"; then
    echo "BROKEN: ${name} — 置換前の文字列が見つかりません" >&2
    broken=$((broken + 1)); return
  fi
  if out=$(sh "${SUT}" "${f}" 2>&1); then
    echo "MISS: ${name} — 検査が通ってしまいました" >&2
    missed=$((missed + 1)); return
  fi
  if echo "${out}" | grep -qF -- "${expect}"; then
    echo "OK: ${name}"; caught=$((caught + 1))
  else
    echo "MISS: ${name} — 想定の ERROR（${expect}）が出ていません" >&2
    echo "${out}" | sed 's/^/    /' >&2
    missed=$((missed + 1))
  fi
}

# shellcheck disable=SC2016 # .gitlab-ci.yml の文字列そのものを置換するため意図的にシェル展開させない
mutate "staging の push の rules を test 向けにする" \
  '$GCP_ENVIRONMENT == "staging" && $CI_COMMIT_BRANCH == "main" && $CI_PIPELINE_SOURCE == "push"' \
  '$GCP_ENVIRONMENT == "test" && $CI_COMMIT_BRANCH == "main" && $CI_PIPELINE_SOURCE == "push"' \
  'の行が 0 本です'
# shellcheck disable=SC2016 # .gitlab-ci.yml の文字列そのものを置換するため意図的にシェル展開させない
mutate "staging の web の rules を test 向けにする" \
  '$GCP_ENVIRONMENT == "staging" && $CI_PIPELINE_SOURCE == "web"' \
  '$GCP_ENVIRONMENT == "test" && $CI_PIPELINE_SOURCE == "web"' \
  'の行が 0 本です'
mutate "staging の rules の allow_failure を true にする" \
  'allow_failure: false' 'allow_failure: true' \
  'allow_failure: false のいずれかが無い行'
mutate "staging で止まる分岐の文言を変える" \
  'gcp/staging 用の schema-loader は未整備です' 'gcp/staging を処理します' \
  'before_script の先頭に'
mutate "staging で止まる分岐の exit 1 を消す（echo だけにする）" \
  'exit 1' 'true' \
  'before_script の先頭に'
# shellcheck disable=SC2016 # .gitlab-ci.yml の文字列そのものを置換するため意図的にシェル展開させない
mutate "staging で止まる分岐の条件を test にする" \
  'if [ "${GCP_ENVIRONMENT}" = "staging" ]; then' 'if [ "${GCP_ENVIRONMENT}" = "test" ]; then' \
  'before_script の先頭に'

# shellcheck disable=SC2016 # .gitlab-ci.yml の文字列そのものを置換するため意図的にシェル展開させない
mutate "staging で止まる分岐の条件を反転する" \
  'if [ "${GCP_ENVIRONMENT}" = "staging" ]; then' 'if [ "${GCP_ENVIRONMENT}" != "staging" ]; then' \
  'before_script の先頭に'

# 汎用: awk プログラムで複製を作って判定する。$1: 名前 $2: awk プログラム $3: 出るべき ERROR の一部
mutate_awk() {
  name="$1"; prog="$2"; expect="$3"
  f="${WORK}/ci.yml"
  awk "${prog}" .gitlab-ci.yml > "${f}"
  if cmp -s .gitlab-ci.yml "${f}"; then
    echo "BROKEN: ${name} — 変異が適用されていません" >&2
    broken=$((broken + 1)); return
  fi
  if out=$(sh "${SUT}" "${f}" 2>&1); then
    echo "MISS: ${name} — 検査が通ってしまいました" >&2
    missed=$((missed + 1)); return
  fi
  if echo "${out}" | grep -qF -- "${expect}"; then
    echo "OK: ${name}"; caught=$((caught + 1))
  else
    echo "MISS: ${name} — 想定の ERROR（${expect}）が出ていません" >&2
    missed=$((missed + 1))
  fi
}

mutate_awk "staging で止まる分岐の exit 1 を if の外（fi の後）へ出す" '
  /未整備です/ { seen = 1 }
  seen && /^ +exit 1$/ && !held { held = $0; next }
  held && /^ +fi$/ && !done { print; print held; done = 1; next }
  { print }' 'before_script の先頭に'

mutate_awk "staging の rules から when: manual を外す" '
  prev ~ /GCP_ENVIRONMENT == "staging"/ && /when: manual/ { prev = $0; next }
  { prev = $0; print }' 'when: manual'

# shellcheck disable=SC2016 # .gitlab-ci.yml の文字列そのものを置換するため意図的にシェル展開させない
mutate "staging の web の行を push にして push が 2 本になる" \
  '$GCP_ENVIRONMENT == "staging" && $CI_PIPELINE_SOURCE == "web" && $CI_COMMIT_BRANCH == "main"' \
  '$GCP_ENVIRONMENT == "staging" && $CI_PIPELINE_SOURCE == "push" && $CI_COMMIT_BRANCH == "main"' \
  'の push の行が 2 本です'

mutate_awk "staging の rules を、汎用の行より後ろへ移す" '
  /^    - if: .*GCP_ENVIRONMENT == "staging"/ { grab = 1 }
  grab && /^    - if: / && !/GCP_ENVIRONMENT == "staging"/ { grab = 0 }
  grab { held = held $0 "\n"; next }
  /^# EMR 起動/ && held != "" { printf "%s", held; held = "" }
  { print }' '後ろにある行'

# shellcheck disable=SC2016 # .gitlab-ci.yml の文字列そのものを置換するため意図的にシェル展開させない
mutate "staging の push の行から main 限定を外す" \
  '$GCP_ENVIRONMENT == "staging" && $CI_COMMIT_BRANCH == "main" && $CI_PIPELINE_SOURCE == "push"' \
  '$GCP_ENVIRONMENT == "staging" && $CI_PIPELINE_SOURCE == "push"' \
  'main 限定'

# 分岐の前に .gcp_kubectl_base の before_script を置く（停止が gke の認証・infra init より後ろになる）
f="${WORK}/ci.yml"
awk '
  /^    # GCP staging 用の schema-loader は未整備。/ && !done { print "    - !reference [.gcp_kubectl_base, before_script]"; done = 1 }
  { print }
' .gitlab-ci.yml > "${f}"
if cmp -s .gitlab-ci.yml "${f}"; then
  echo "BROKEN: 停止分岐を before_script の後ろに回す — 挿入位置が見つかりません" >&2
  broken=$((broken + 1))
elif out=$(sh "${SUT}" "${f}" 2>&1); then
  echo "MISS: 停止分岐を before_script の後ろに回す — 検査が通ってしまいました" >&2
  missed=$((missed + 1))
elif echo "${out}" | grep -qF 'before_script の先頭に'; then
  echo "OK: 停止分岐を before_script の後ろに回す"; caught=$((caught + 1))
else
  echo "MISS: 停止分岐を before_script の後ろに回す — 想定の ERROR が出ていません" >&2
  missed=$((missed + 1))
fi

applied=$((caught + missed))
echo "検知 ${caught} / 見逃し ${missed} / 適用できず ${broken}"
if [ "${broken}" -ne 0 ] || [ "${applied}" -ne "${EXPECTED_MUTATIONS}" ]; then
  echo "ERROR: 変異の適用数が想定と違います（${applied} 件 / 期待 ${EXPECTED_MUTATIONS}）" >&2
  exit 1
fi
[ "${missed}" -eq 0 ] || exit 1
