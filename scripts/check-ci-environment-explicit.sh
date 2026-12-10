#!/usr/bin/env sh
# ENVIRONMENT を「選ばせる」形が崩れていないかを静的に検査する。
#
# 守りたい不変条件は4つ。どれが崩れても、手動起動で ENVIRONMENT を選び忘れたときに
# パイプラインが緑のまま staging に対して走る。
#   1) .gitlab-ci.yml のトップレベルの ENVIRONMENT が値を持たない（子は description: だけ）
#      （値があるとフォームに最初から入り、指定し忘れを防げない）
#   2) workflow: の行が許した形と順序つきで一致する。手動起動を test / staging に絞る rule と CLOUD=gcp の
#      rule、ENVIRONMENT: "staging" を入れる MR・main への push・定期実行の rule だけで、ほかの rule
#      （web && main、when: always など）は 1 行も無い。rule を足すときはこの検査も直す
#      （staging を消すと ENVIRONMENT を持たないスケジュールのジョブが空のタグで Runner を探す）
#   3) ジョブの variables / rules:variables で ENVIRONMENT を固定していない
#      （job-level は workflow の値より強く、MR・push でそのジョブだけ別の環境を向く）
#   4) .gitlab-ci.yml と scripts/ に、空の ENVIRONMENT を既定の環境へ倒す書き方
#      （${ENVIRONMENT:-…} / ${ENVIRONMENT-…} / ${ENVIRONMENT:=…} / ENVIRONMENT="${1:-…}"・引用符なしも）がない。
#      見るのはパラメータ展開の形だけ。[ -z "$ENVIRONMENT" ] && ENVIRONMENT=staging のような代入や、
#      別の変数を経由して入れる形は拾わない
#
# 見ていないもの:
#   - 各ジョブの rules が実際に作るジョブの集合。それは CI Lint の merged_yaml と
#     実際のパイプラインで確かめる（この検査は文字列の存在しか見ない）。
#   - project / group / instance の CI/CD 変数と dotenv レポートの ENVIRONMENT。どれも
#     workflow:rules:variables より優先され、リポジトリの差分なしに守りを崩す
#     （MR・push・ENVIRONMENT を持たない定期実行で、workflow が入れる staging が CI/CD 変数の値に
#     置き換わる）。CI/CD 変数に ENVIRONMENT を足さないこと。手動起動の空欄は ENVIRONMENT="" の
#     パイプライン変数として送られ、CI/CD 変数より強いので、こちらは今までどおり止まる
#
# 使い方: sh scripts/check-ci-environment-explicit.sh [CI_YAML_PATH] [SCRIPTS_DIR]
#   既定は $0 から解決したリポジトリルートの .gitlab-ci.yml と scripts/。
#   負のテストは scripts/tests/check-ci-environment-explicit.mutation.sh。
set -eu

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
CI_YAML="${1:-${REPO_ROOT}/.gitlab-ci.yml}"
SCRIPTS_DIR="${2:-${REPO_ROOT}/scripts}"
rc=0

{ [ -f "${CI_YAML}" ] && [ -r "${CI_YAML}" ]; } || { echo "ERROR: ${CI_YAML} を読めません" >&2; exit 1; }
[ -d "${SCRIPTS_DIR}" ] || { echo "ERROR: ${SCRIPTS_DIR} がありません" >&2; exit 1; }

# 1) トップレベルの ENVIRONMENT は「キーだけ」の行で、value を持たない
if ! grep -qE '^  ENVIRONMENT:$' "${CI_YAML}"; then
  echo "ERROR: ${CI_YAML} のトップレベルに値を持たない 'ENVIRONMENT:'（description だけ）がありません" >&2
  rc=1
fi
if grep -nE '^  ENVIRONMENT: +[^ #]' "${CI_YAML}" >&2; then
  echo "ERROR: トップレベルの ENVIRONMENT が値を持っています（フォームに最初から入ります）" >&2
  rc=1
fi
# 子キーは description: だけ（value: / options: を足すとフォームに最初から値が入る）
env_child=$(awk '
    /^  ENVIRONMENT:$/ { p = 1; next }
    p && /^[[:space:]]*(#|$)/ { next }
    p && /^    / { if ($0 !~ /^    description: /) print NR ": " $0; next }
    p { p = 0 }' "${CI_YAML}")
if [ -n "${env_child}" ]; then
  printf '%s\n' "${env_child}" >&2
  echo "ERROR: トップレベルの ENVIRONMENT が description: 以外の子を持っています（value: / options: はフォームに最初から値を入れます）" >&2
  rc=1
fi

# workflow: から次のトップレベルのキーまで（include: の位置に依存しない）
wf_block() {
  awk '/^workflow:/ { p = 1; print; next } p && /^[^ #]/ { exit } p' "${CI_YAML}"
}

# 2) workflow: の行（コメント・空行を除く）を、許した形と順序つきで全文照合する。
# 集合で比べると、同じ rule を variables なしで先頭に重複させる形を通してしまう
# （GitLab は最初に当たった rule を使うので、MR で ENVIRONMENT が入らなくなる）。
ALLOWED=$(mktemp)
trap 'rm -f "${ALLOWED}"' EXIT
cat > "${ALLOWED}" <<'EOF'
workflow:
  rules:
    - if: '$CI_PIPELINE_SOURCE == "merge_request_event"'
      variables:
        ENVIRONMENT: "staging"
    - if: '$CI_COMMIT_BRANCH == "main" && $CI_PIPELINE_SOURCE == "push"'
      variables:
        ENVIRONMENT: "staging"
    - if: '$CI_PIPELINE_SOURCE == "web" && $ENVIRONMENT =~ /^(test|staging)$/'
    - if: '$CI_PIPELINE_SOURCE == "web" && $CLOUD == "gcp"'
    - if: '$CI_PIPELINE_SOURCE == "schedule"'
      variables:
        ENVIRONMENT: "staging"
EOF
for pat in \
  "\$CI_PIPELINE_SOURCE == \"web\" && \$ENVIRONMENT =~ /^(test|staging)\$/" \
  "\$CI_PIPELINE_SOURCE == \"web\" && \$CLOUD == \"gcp\""; do
  if ! wf_block | grep -qxF -- "    - if: '${pat}'"; then
    echo "ERROR: workflow:rules に次の rule がありません: ${pat}" >&2
    rc=1
  fi
done
if ! wf_block | grep -vE '^[[:space:]]*(#|$)' | diff "${ALLOWED}" - >&2; then
  echo "ERROR: workflow: が許した形と一致しません（余計な rule・重複・順序の入れ替え。ENVIRONMENT が空でも作られる rule を足すなら、この検査の ALLOWED も直す）" >&2
  rc=1
fi
# MR・main への push・定期実行の rule は、直後の 2 行で ENVIRONMENT: "staging" を入れる。
# 入れるのはこの 3 本だけ（web の rule に足すと、CLOUD=gcp の空の手動起動が staging に向く）。
for cond in \
  "\$CI_PIPELINE_SOURCE == \"merge_request_event\"" \
  "\$CI_COMMIT_BRANCH == \"main\" && \$CI_PIPELINE_SOURCE == \"push\"" \
  "\$CI_PIPELINE_SOURCE == \"schedule\""; do
  if ! wf_block | awk -v want="    - if: '${cond}'" '
      $0 == want { n = NR; next }
      n && NR == n + 1 && $0 != "      variables:" { n = 0 }
      n && NR == n + 2 { if ($0 == "        ENVIRONMENT: \"staging\"") found = 1; n = 0 }
      END { exit found ? 0 : 1 }'; then
    echo "ERROR: workflow:rules の '${cond}' の rule が ENVIRONMENT: \"staging\" を入れていません" >&2
    rc=1
  fi
done
n_env=$(wf_block | grep -cxF '        ENVIRONMENT: "staging"' || true)
if [ "${n_env}" -ne 3 ]; then
  echo "ERROR: workflow: の ENVIRONMENT: \"staging\" が ${n_env} 箇所あります（MR・main への push・定期実行の 3 箇所だけ）" >&2
  rc=1
fi

# 3) ジョブ側で ENVIRONMENT を固定していない（トップレベルと workflow の外。コメント行は見ない）
job_env=$(awk '
    /^workflow:/ { wf = 1; next }
    wf && /^[^ #]/ { wf = 0 }
    !wf && /^   +ENVIRONMENT:/ { print NR ": " $0 }' "${CI_YAML}")
if [ -n "${job_env}" ]; then
  printf '%s\n' "${job_env}" >&2
  echo "ERROR: ジョブの variables で ENVIRONMENT を固定しています（workflow の値より強く、そのジョブだけ別の環境を向く）" >&2
  rc=1
fi

# 4) 既定の環境へ倒す書き方。コメント行は見ない。GCP_ENVIRONMENT などは対象外。
# 対象の .sh が 0 本なら落とす（パスや構成が変わって何も見ていないのに合格させない）。
n_sh=$(find "${SCRIPTS_DIR}" -type f -name '*.sh' ! -path '*/tests/*' | wc -l)
if [ "${n_sh}" -eq 0 ]; then
  echo "ERROR: ${SCRIPTS_DIR} に検査対象の .sh が1本もありません" >&2
  rc=1
fi
# grep の rc は 0=ヒット / 1=ヒット無し / 2 以上=読めなかった。読めないファイルを
# 「ヒット無し＝合格」にしないため、1 ファイルずつ rc を見る（CI は root で動くので
# 権限では起きにくいが、find と grep の間で消えた・壊れたファイルを素通りさせない）。
PATTERN='\$\{ENVIRONMENT:?[-=]|ENVIRONMENT="?\$\{1:?[-=][^$]'
hits=""
for f in "${CI_YAML}" $(find "${SCRIPTS_DIR}" -type f -name '*.sh' ! -path '*/tests/*' ! -name 'check-ci-environment-explicit.sh' | sort); do
  out=$(grep -nE "${PATTERN}" "${f}") && grc=0 || grc=$?
  if [ "${grc}" -ge 2 ]; then
    echo "ERROR: ${f} を読めません（grep rc=${grc}）" >&2
    rc=1
    continue
  fi
  # コメント行は見ない
  out=$(printf '%s\n' "${out}" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  [ -n "${out}" ] && hits="${hits}$(printf '%s\n' "${out}" | sed "s|^|${f}:|")
"
done
if [ -n "${hits}" ]; then
  echo "${hits}" >&2
  echo "ERROR: 空の ENVIRONMENT を既定の環境へ倒す書き方が残っています（\${ENVIRONMENT:?} にする）" >&2
  rc=1
fi

[ "${rc}" -eq 0 ] && echo "check-ci-environment-explicit: OK"
exit "${rc}"
