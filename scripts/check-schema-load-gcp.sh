#!/usr/bin/env sh
# schema:load:gcp が gcp/staging を名指しで扱えているかを静的に検査する。
#
# GCP_ENVIRONMENT は今 test 固定のため、staging 向けの rules と参照先は実行されないまま腐りやすい。
# 実行時に初めて「存在しないディレクトリを見て落ちる」「実行し忘れ防止が効かない」と分かるのを避ける。
#
# 見るもの（.gitlab-ci.yml の schema:load:gcp ジョブ）:
#   1. rules に GCP_ENVIRONMENT == "staging" の行が push / web の 2 本あり、どちらも allow_failure: false
#   2. before_script の先頭が GCP_ENVIRONMENT=staging のとき理由付きで止まる（staging の schema-loader は RDS 専用で
#      Cloud SQL に流せない。整うまで、押された Job が不明瞭に落ちる／RDS 用 Job が GCP に流れるのを防ぐ）
#
# 変異テストは scripts/tests/check-schema-load-gcp.mutation.sh。
# 使い方: sh scripts/check-schema-load-gcp.sh [CI_YAML_PATH]
set -eu

CI_YAML="${1:-.gitlab-ci.yml}"
[ -r "${CI_YAML}" ] || { echo "ERROR: ${CI_YAML} を読めません" >&2; exit 1; }

job=$(awk '/^schema:load:gcp:/ {f=1; next} f && /^[^ #]/ {exit} f {print}' "${CI_YAML}")
if [ -z "${job}" ]; then
  echo "ERROR: ${CI_YAML} に schema:load:gcp ジョブが見つかりません" >&2
  exit 1
fi

status=0
echo "INFO: schema:load:gcp は gcp/staging を検査します"

# 1. rules（コメント行を除いて数える）
code=$(printf '%s\n' "${job}" | grep -v '^[[:space:]]*#')
# staging の rules は push と web を 1 本ずつ（どちらかが欠ける／同じ種類が 2 本あるのを落とす）
for kind in push web; do
  n=$(printf '%s\n' "${code}" | grep -c -- "- if: .*\$GCP_ENVIRONMENT == \"staging\".*\$CI_PIPELINE_SOURCE == \"${kind}\"" || true)
  if [ "${n}" -ne 1 ]; then
    echo "ERROR: schema:load:gcp の rules に GCP_ENVIRONMENT == \"staging\" の ${kind} の行が ${n} 本です（1 本が必要）" >&2
    status=1
  fi
done
# staging の if 行ごとに、main 限定・when: manual・allow_failure: false が揃っていること。
# さらに staging の行は、最初の staging ではない行より前にあること（rules は先に当たった行が使われる。
# 後ろだと、先に当たる汎用の行が allow_failure: true で、staging の実行し忘れ防止が黙って消える）。
bad=$(printf '%s\n' "${code}" | awk '
  function close_rule() { if (inrule && !(ok && manual && onmain)) bad++ }
  /- if: / {
    close_rule()
    inrule = ($0 ~ /\$GCP_ENVIRONMENT == "staging"/)
    if (inrule && other) bad++
    if (!inrule) other = 1
    ok = 0; manual = 0; onmain = ($0 ~ /\$CI_COMMIT_BRANCH == "main"/); next
  }
  inrule && /allow_failure: false/ { ok = 1 }
  inrule && /when: manual/ { manual = 1 }
  END { close_rule(); print bad + 0 }')
if [ "${bad}" -ne 0 ]; then
  echo "ERROR: schema:load:gcp の staging の rules に、main 限定・when: manual・allow_failure: false のいずれかが無い行、または staging ではない行より後ろにある行があります（push で自動実行される／実行し忘れ防止が効きません）" >&2
  status=1
fi

# 2. staging で止まる分岐。before_script の先頭（gke の認証・infra state の init より前）にあり、
#    exit 1 を伴うこと。後ろにあると、存在しない gcp/staging を見る失敗が先に出る。
#    置き場を用意して外すときは、この検査も一緒に直す。
guard=$(printf '%s\n' "${code}" | awk -v cond_line='if [ "${GCP_ENVIRONMENT}" = "staging" ]; then' '
  { t = $0; sub(/^[ ]+/, "", t) }
  /^  before_script:/ { inb = 1; next }
  inb && /^  [a-z_]+:/ { exit }
  inb && /!reference \[\.gcp_kubectl_base, before_script\]/ { exit }
  inb && t == cond_line { cond = 1; next }
  inb && cond && t == "fi" { exit }
  inb && cond && index(t, "gcp/staging 用の schema-loader は未整備です") > 0 { msg = 1 }
  inb && cond && msg && t == "exit 1" { print "OK"; exit }
')
if [ "${guard}" != "OK" ]; then
  echo "ERROR: schema:load:gcp の before_script の先頭に、GCP_ENVIRONMENT=staging で理由付きの exit 1 をする分岐がありません（RDS 専用の Job が GCP に流れる／存在しないパスで落ちます）" >&2
  status=1
fi

[ "${status}" -eq 0 ] && echo "OK: schema:load:gcp は gcp/staging の rules と停止分岐を持っています"
exit "${status}"
