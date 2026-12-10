#!/usr/bin/env sh
# scripts/check-ci-environment-explicit.sh をわざと壊した入力にかけ、意図したガードで
# 落ちること・落ちてはいけない入力で落ちないことを確かめる（負のテスト）。
#
# 使い方: sh scripts/tests/check-ci-environment-explicit.mutation.sh
#
# 実ファイルは書き換えない。変異は一時ディレクトリのコピーに当てる。
# 落ちた理由まで照合するのは、別のガードが先に落ちているだけで緑になるのを防ぐため。
# m_* は run に関数名で渡して間接呼び出しする（SC2329）。sed/printf の単引用符内の ${} は
# 検査対象の文字列そのものなので展開させない（SC2016）。
# shellcheck disable=SC2329,SC2016
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "${HERE}/../.." && pwd)
SUT="${REPO_ROOT}/scripts/check-ci-environment-explicit.sh"
EXPECTED_CASES=24

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
cases=0
fail=0

# run <名前> <期待 rc> <期待メッセージ(空なら照合しない)> <変異コマンド...>
# 変異コマンドは $CI（.gitlab-ci.yml の複製）と $SD（scripts の複製）を書き換える。
run() {
  name=$1; want_rc=$2; want_msg=$3; shift 3
  CI="${WORK}/ci.yml"; SD="${WORK}/scripts"
  rm -rf "${SD}" "${CI}"; cp "${REPO_ROOT}/.gitlab-ci.yml" "${CI}"; mkdir "${SD}"
  cp "${REPO_ROOT}"/scripts/*.sh "${SD}/"
  export CI SD
  "$@"
  out=$(sh "${SUT}" "${CI}" "${SD}" 2>&1); rc=$?
  cases=$((cases + 1))
  ok=1
  [ "${want_rc}" = "ok" ] && [ "${rc}" -ne 0 ] && ok=0
  [ "${want_rc}" = "ng" ] && [ "${rc}" -eq 0 ] && ok=0
  if [ -n "${want_msg}" ] && ! printf '%s' "${out}" | grep -qF -- "${want_msg}"; then ok=0; fi
  if [ "${ok}" -eq 1 ]; then echo "PASS ${name}"; else echo "FAIL ${name} (rc=${rc})"; echo "${out}" | sed 's/^/    /'; fail=1; fi
}

m_noop() { :; }
m_value() { sed 's/^  ENVIRONMENT:$/  ENVIRONMENT: "staging"/' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
m_nokey() { grep -vE '^  ENVIRONMENT:$' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
m_no_scoped_web() { grep -vF 'ENVIRONMENT =~ /^(test|staging)$/' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
m_bare_web() { sed "s|^    - if: '\$CI_PIPELINE_SOURCE == \"web\" && \$CLOUD == \"gcp\"'\$|    - if: '\$CI_PIPELINE_SOURCE == \"web\"'|" "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
m_ci_default() { awk '{ print } /^shellcheck:$/ { j = 1 } j && /^  script:$/ { print "    - echo \"${ENVIRONMENT:-test}\""; j = 0 }' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
m_script_default() { printf 'ENVIRONMENT="${ENVIRONMENT:-staging}"\n' >> "${SD}/env-gcp.sh"; }
m_script_nocolon() { printf 'ENVIRONMENT="${ENVIRONMENT-staging}"\n' >> "${SD}/env-gcp.sh"; }
m_no_scripts() { rm -f "${SD}"/*.sh; }
m_no_workflow() { sed 's/^workflow:$/workflow_renamed:/' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
m_no_sched_env() { awk 'p && /ENVIRONMENT: "staging"/ { p = 0; next } { print } /CI_PIPELINE_SOURCE == "schedule"/ && /- if:/ { p = 1 }' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
m_mr_env_test() { awk 'p && /ENVIRONMENT: "staging"/ { sub(/staging/, "test"); p = 0 } { print } /- if: .\$CI_PIPELINE_SOURCE == "merge_request_event".$/ { p = 1 }' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
# 絞り込みを素通りする rule（条件付きの web、無条件の when）を足す
m_web_main() { awk '{ print } /CLOUD == "gcp"/ && /- if:/ { print "    - if: '"'"'$CI_PIPELINE_SOURCE == \"web\" && $CI_COMMIT_BRANCH == \"main\"'"'"'" }' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
m_when_always() { awk '{ print } /CLOUD == "gcp"/ && /- if:/ { print "    - when: always" }' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
# CLOUD=gcp の rule にも staging を入れる（空の GCP 手動起動が staging に向く）
m_gcp_staging() { awk '{ print } /CLOUD == "gcp"/ && /- if:/ { print "      variables:"; print "        ENVIRONMENT: \"staging\"" }' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
m_value_child() { awk '{ print } /^  ENVIRONMENT:$/ { print "    value: \"staging\"" }' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
# MR の rule を variables なしで先頭に重複させる（最初に当たった rule が使われ、ENVIRONMENT が入らない）
m_dup_mr() { awk '{ print } /^  rules:$/ && !d { print "    - if: '"'"'$CI_PIPELINE_SOURCE == \"merge_request_event\"'"'"'"; d = 1 }' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
# web の 2 本を入れ替える（順序の照合が効くことの確認）
m_swap_web() { awk '/ENVIRONMENT =~/ && /- if:/ { h = $0; next } { print } h && /CLOUD == "gcp"/ && /- if:/ { print h; h = "" }' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
m_job_env() { awk '{ print } /^shellcheck:$/ { print "  variables:"; print "    ENVIRONMENT: \"staging\"" }' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
m_script_unquoted() { printf 'ENVIRONMENT=${1:-test}\n' >> "${SD}/env-gcp.sh"; }
# include: を workflow: より前に移しても、workflow: の範囲が次のトップレベルのキーで切れ、ジョブの rules を拾わない
m_include_first_ok() { awk '/^include:/ { inc = 1 } /^stages:/ { inc = 0 } inc { b = b $0 "\n"; next } { r = r $0 "\n" } END { printf "%s%s", b, r }' "${CI}" > "${CI}.n" && mv "${CI}.n" "${CI}"; }
# chmod 000 は root で動く CI イメージでは読めてしまうので、ディレクトリに差し替える
m_unreadable() { rm -f "${CI}"; mkdir "${CI}"; }
m_comment_ok() { printf '# 昔は ${ENVIRONMENT:-staging} だった\n' >> "${SD}/env-gcp.sh"; }
m_gcp_ok() { printf 'x="${GCP_ENVIRONMENT:-test}"\n' >> "${SD}/env-gcp.sh"; }

run 'baseline'                     ok 'OK'                              m_noop
run 'ENVIRONMENT に値を戻す'        ng '値を持っています'                 m_value
run 'ENVIRONMENT のキーを消す'      ng 'description だけ'                     m_nokey
run 'test|staging の web rule 削除'  ng 'workflow:rules に次の rule'       m_no_scoped_web
run '条件のない web rule'           ng '許した形と一致しません'           m_bare_web
run 'web && main の rule を足す'     ng '許した形と一致しません'           m_web_main
run 'when: always を足す'           ng '許した形と一致しません'           m_when_always
run 'gcp の rule に staging'        ng 'が 4 箇所あります'                m_gcp_staging
run 'ENVIRONMENT に value: の子'      ng 'description: 以外の子'            m_value_child
run 'MR の rule を先頭に重複'        ng '許した形と一致しません'          m_dup_mr
run 'web の 2 本を入れ替える'        ng '許した形と一致しません'          m_swap_web
run 'ジョブで ENVIRONMENT を固定'    ng 'ジョブの variables'               m_job_env
run '引用符なしの \${1:-test}'      ng '既定の環境へ倒す書き方'           m_script_unquoted
run 'include: が先でも範囲が切れる'  ok 'OK'                              m_include_first_ok
run 'CI に :-test を戻す'           ng '既定の環境へ倒す書き方'           m_ci_default
run 'scripts に :-staging を戻す'   ng '既定の環境へ倒す書き方'           m_script_default
run 'scripts に :- 無しの既定を戻す' ng '既定の環境へ倒す書き方'           m_script_nocolon
run 'scripts が空'                 ng '.sh が1本もありません'            m_no_scripts
run 'workflow: が見つからない'      ng 'workflow:rules に次の rule'       m_no_workflow
run 'schedule の staging を消す'      ng "'\$CI_PIPELINE_SOURCE == \"schedule\"' の rule"  m_no_sched_env
run 'MR の既定を test にする'        ng "merge_request_event\"' の rule"  m_mr_env_test
run '読めない .gitlab-ci.yml'       ng 'を読めません'                    m_unreadable
run 'コメント行の :- は許す'         ok 'OK'                              m_comment_ok
run 'GCP_ENVIRONMENT:- は許す'       ok 'OK'                              m_gcp_ok

if [ "${cases}" -ne "${EXPECTED_CASES}" ]; then
  echo "FAIL ケース数が ${EXPECTED_CASES} 件ではありません（${cases} 件）。変異が当たらなくなっていないか確認すること" >&2
  fail=1
fi
[ "${fail}" -eq 0 ] && echo "check-ci-environment-explicit.mutation: OK (${cases} cases)"
exit "${fail}"
