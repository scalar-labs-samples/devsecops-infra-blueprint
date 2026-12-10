#!/usr/bin/env sh
# scripts/ci/check-main-head.sh（apply 前の main 先頭確認）の判定を固定する。
# 使い方: sh scripts/tests/check-main-head.spec.sh
#
# git はスタブする（PATH の先頭に置く）。スタブは FAKE_OUT を標準出力に出して FAKE_RC で終わり、
# 受け取った引数を FAKE_ARGS_FILE に書く。shellcheck ジョブの image（busybox sh）で走るよう POSIX sh で書く。
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SUT="${HERE}/../ci/check-main-head.sh"

# check がまるごと消えても「0 failed」で緑になるため、実行件数を固定する。
EXPECTED_CHECKS=10

[ -r "${SUT}" ] || { echo "ERROR: ${SUT} を読めません" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
trap 'rm -rf "${WORK}"; exit 1' HUP INT TERM

mkdir "${WORK}/bin"
cat > "${WORK}/bin/git" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" > "${FAKE_ARGS_FILE}"
[ -n "${FAKE_OUT}" ] && printf '%b\n' "${FAKE_OUT}"
exit "${FAKE_RC}"
STUB
chmod +x "${WORK}/bin/git"

HEAD_SHA=0123456789abcdef0123456789abcdef01234567
OLD_SHA=fedcba9876543210fedcba9876543210fedcba98
URL=https://gitlab-ci-token:xxx@gitlab.example.com/g/p.git

pass=0
fail=0

# check <名前> <期待 rc: 0 か nonzero> <出力に含むべき ERE> <出力に含んではいけない ERE（無ければ空）> <FAKE_OUT> <FAKE_RC> <CI_COMMIT_SHA> <CI_REPOSITORY_URL>
check() {
  name="$1"; want_rc="$2"; want_re="$3"; deny_re="$4"
  rc=0
  out=$(PATH="${WORK}/bin:${PATH}" FAKE_OUT="$5" FAKE_RC="$6" FAKE_ARGS_FILE="${WORK}/args" \
    CI_COMMIT_SHA="$7" CI_REPOSITORY_URL="$8" sh "${SUT}" 2>&1) || rc=$?
  ok=1
  if [ "${want_rc}" = 0 ]; then [ "${rc}" -eq 0 ] || ok=0; else [ "${rc}" -ne 0 ] || ok=0; fi
  printf '%s\n' "${out}" | grep -qE -- "${want_re}" || ok=0
  if [ -n "${deny_re}" ] && printf '%s\n' "${out}" | grep -qE -- "${deny_re}"; then ok=0; fi
  if [ "${ok}" -eq 1 ]; then
    printf 'PASS %s (rc=%d)\n' "${name}" "${rc}"; pass=$((pass + 1))
  else
    printf 'FAIL %s (rc=%d, 期待 rc=%s, 含む /%s/, 含まない /%s/)\n' "${name}" "${rc}" "${want_rc}" "${want_re}" "${deny_re}"
    printf '%s\n' "${out}" | sed 's/^/       | /'
    fail=$((fail + 1))
  fi
}

check "01 main の先頭と一致すれば通す" 0 'main の先頭です' 'ERROR' \
  "${HEAD_SHA}\\trefs/heads/main" 0 "${HEAD_SHA}" "${URL}"
# 01 で git に渡した引数が「CI_REPOSITORY_URL の refs/heads/main」であること
if [ "$(cat "${WORK}/args")" = "ls-remote ${URL} refs/heads/main" ]; then
  echo "PASS 02 git ls-remote <CI_REPOSITORY_URL> refs/heads/main を呼ぶ"; pass=$((pass + 1))
else
  echo "FAIL 02 git の引数が想定と違います: $(cat "${WORK}/args")"; fail=$((fail + 1))
fi
check "03 先頭と違えば止め、新しいパイプラインを案内する" nonzero 'main の先頭 0123456789ab.* ではありません' '' \
  "${HEAD_SHA}\\trefs/heads/main" 0 "${OLD_SHA}" "${URL}"
check "04 ls-remote が失敗したら止め、retry と到達性を案内する" nonzero 'git ls-remote が 128 で終了' 'Run pipeline' \
  "" 128 "${HEAD_SHA}" "${URL}"
check "05 ls-remote が 0 行なら止める（main が無い）" nonzero '出力が想定と違います' 'Run pipeline' \
  "" 0 "${HEAD_SHA}" "${URL}"
check "06 sha でない出力なら止める" nonzero '出力が想定と違います' 'Run pipeline' \
  "Username for https://gitlab.example.com\\trefs/heads/main" 0 "${HEAD_SHA}" "${URL}"
check "07 40桁でない sha なら止める" nonzero '40桁ではありません' '' \
  "0123abc\\trefs/heads/main" 0 "0123abc" "${URL}"
check "08 CI_COMMIT_SHA が空なら止める（空同士を一致にしない）" nonzero 'CI_COMMIT_SHA が空です' '' \
  "${HEAD_SHA}\\trefs/heads/main" 0 "" "${URL}"
check "09 CI_REPOSITORY_URL が空なら止める" nonzero 'CI_REPOSITORY_URL が空です' '' \
  "${HEAD_SHA}\\trefs/heads/main" 0 "${HEAD_SHA}" ""
check "10 別の ref の行は main の先頭として使わない" nonzero '出力が想定と違います' '' \
  "${HEAD_SHA}\\trefs/heads/main-old" 0 "${HEAD_SHA}" "${URL}"


echo
echo "=== ${pass} passed / ${fail} failed ==="
if [ $((pass + fail)) -ne "${EXPECTED_CHECKS}" ]; then
  echo "ERROR: check の実行数が想定と違います（$((pass + fail)) 件 / 期待 ${EXPECTED_CHECKS} 件）" >&2
  exit 1
fi
[ "${fail}" -eq 0 ]
