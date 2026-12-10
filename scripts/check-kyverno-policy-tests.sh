#!/usr/bin/env sh
# terraform/policies/ の全ポリシーに、kyverno test の fail と pass の両方のケースがあるかを検査する。
# kind ごとに見る。求める kind は同じ kyverno-test.yaml の results に出てくる kind の全部で、
# Deployment の 2 件が揃っていても、Pod のケースが 1 件でも（1 本分まるごとでも）欠けたら落とす。
# kyverno test はテストが 0 件でも、テストの無いポリシーがあっても exit 0 で終わるため。
# 例外の式に Kyverno の webhook が受け付けない cel.*・math.*・base64.*・regex.*・proto.* が無いことも見る
# （kyverno test では拾えない）。
# exceptions/ の PolicyException は、どれかのテストの exceptions: に載り、policyRefs の各ポリシーに
# そのテストで result: skip のケースがあることを求める。例外の条件が当たらなくても
# kyverno test は落ちないため。skip がどの例外から来たかを言えるよう、1 テストに例外は 1 件だけ。
#
# 使い方: sh scripts/check-kyverno-policy-tests.sh [POLICY_DIR]
#   POLICY_DIR の既定値は terraform/policies。わざと壊した複製を渡して確かめるため。
set -eu

POLICY_DIR="${1:-terraform/policies}"
TEST_DIR="${POLICY_DIR}/tests"
EXCEPTION_DIR="${POLICY_DIR}/exceptions"

die() { echo "ERROR: $*" >&2; exit 1; }

[ -d "${POLICY_DIR}" ] || die "${POLICY_DIR} がありません"
[ -d "${TEST_DIR}" ] || die "${TEST_DIR} がありません"

WORK_DIR=$(mktemp -d)
cleanup() { rm -rf "${WORK_DIR}"; }
trap cleanup EXIT
trap 'cleanup; exit 1' HUP INT TERM

find "${POLICY_DIR}" \( -path "${TEST_DIR}" -o -path "${EXCEPTION_DIR}" \) -prune -o -type f -name '*.yaml' -print | sort > "${WORK_DIR}/policies"
: > "${WORK_DIR}/exceptions"
if [ -d "${EXCEPTION_DIR}" ]; then
  find "${EXCEPTION_DIR}" -type f -name '*.yaml' | sort > "${WORK_DIR}/exceptions"
fi
find "${TEST_DIR}" -type f -name 'kyverno-test.yaml' | sort > "${WORK_DIR}/tests"
[ -s "${WORK_DIR}/policies" ] || die "${POLICY_DIR} にポリシーが 1 本もありません"
[ -s "${WORK_DIR}/tests" ] || die "${TEST_DIR} に kyverno-test.yaml が 1 つもありません"

# テストが参照しているポリシーの実パスと、テストごとの「テスト番号 ポリシー名」「テスト番号 kind」
# 「テスト番号 ポリシー名 kind 結果」を集める。
# 読み取りはブロック形式（yaml.safe_dump の既定）が前提で、取れなければ書式変更として落とす。
: > "${WORK_DIR}/referenced"
: > "${WORK_DIR}/results"
: > "${WORK_DIR}/expected"
: > "${WORK_DIR}/kinds"
: > "${WORK_DIR}/exc_referenced"
n_test=0
while IFS= read -r test; do
  n_test=$((n_test + 1))
  test_dir=$(dirname "${test}")
  refs=$(awk '/^policies:/{f=1; next} /^[^ -]/{f=0} f && /^- /{sub(/^- /, ""); print}' "${test}")
  [ -n "${refs}" ] || die "${test} の policies: からファイルを読み取れません（ブロック形式の「- <パス>」で書くこと）"
  for ref in ${refs}; do
    # busybox の realpath は存在しないパスでも成功するので、先に読めるかを見る
    [ -r "${test_dir}/${ref}" ] || die "${test} が参照する ${ref} を読めません"
    realpath "${test_dir}/${ref}" >> "${WORK_DIR}/referenced"
    ref_name=$(awk '/^metadata:/{f=1; next} /^[^ ]/{f=0} f && /^  name: /{print $2; exit}' "${test_dir}/${ref}")
    [ -n "${ref_name}" ] || die "${test_dir}/${ref} から metadata.name を読み取れません"
    echo "${n_test} ${ref_name}" >> "${WORK_DIR}/expected"
  done

  # exceptions: は任意。キーがあるのに読み取れないのは書式変更として落とす
  if grep -q '^exceptions:' "${test}"; then
    exc_refs=$(awk '/^exceptions:/{f=1; next} /^[^ -]/{f=0} f && /^- /{sub(/^- /, ""); print}' "${test}")
    [ -n "${exc_refs}" ] || die "${test} の exceptions: からファイルを読み取れません（ブロック形式の「- <パス>」で書くこと）"
    # 2 件載せると、skip がどちらの例外から来たか分からず、片方の条件が外れても skip のまま通る
    [ "$(echo "${exc_refs}" | wc -l | tr -d ' ')" -eq 1 ] || die "${test} の exceptions: に例外が 2 件以上あります（1 テストに 1 件だけ載せること）"
    for ref in ${exc_refs}; do
      [ -r "${test_dir}/${ref}" ] || die "${test} が参照する ${ref} を読めません"
      echo "${n_test} $(realpath "${test_dir}/${ref}")" >> "${WORK_DIR}/exc_referenced"
    done
  fi

  results=$(awk '
    /^results:/ {f=1; next}
    /^[^ -]/ {f=0}
    f && /^- / {p=""; k=""}
    f && /^- policy: / {p=$3}
    f && /^  kind: / {k=$2}
    f && /result:/ {print (p != "" && k != "" && $0 ~ /^  result: [a-z]+$/) ? p " " k " " $2 : "UNREADABLE"}
  ' "${test}")
  case "${results}" in
    "" | *UNREADABLE*) die "${test} の results: から「- policy: <名前>」「  kind: <kind>」「  result: <結果>」の組を読み取れません（kind は result より前に書くこと）" ;;
  esac
  echo "${results}" | sed "s/^/${n_test} /" >> "${WORK_DIR}/results"
  echo "${results}" | awk -v t="${n_test}" '{print t " " $2}' | sort -u >> "${WORK_DIR}/kinds"
done < "${WORK_DIR}/tests"

missing=0
while IFS= read -r policy; do
  name=$(awk '/^metadata:/{f=1; next} /^[^ ]/{f=0} f && /^  name: /{print $2; exit}' "${policy}")
  [ -n "${name}" ] || die "${policy} から metadata.name を読み取れません"

  if ! grep -qxF "$(realpath "${policy}")" "${WORK_DIR}/referenced"; then
    echo "ERROR: ${policy} を policies: に載せているテストがありません" >&2
    missing=1
    continue
  fi
done < "${WORK_DIR}/policies"

# テストごとに、載せた全ポリシー × そのテストに出てくる全 kind × fail / pass を求める
while read -r t name; do
  kinds=$(awk -v t="${t}" '$1 == t {print $2}' "${WORK_DIR}/kinds")
  for kind in ${kinds}; do
    for want in fail pass; do
      if ! grep -qxF "${t} ${name} ${kind} ${want}" "${WORK_DIR}/results"; then
        echo "ERROR: $(sed -n "${t}p" "${WORK_DIR}/tests") の ${name} に kind: ${kind} の result: ${want} のケースがありません" >&2
        missing=1
      fi
    done
  done
done < "${WORK_DIR}/expected"

# 例外の式に cel.*・math.*・base64.*・regex.*・proto.* を使わせない。Kyverno v1.19.1 の
# admission webhook が PolicyException の式を検査する CEL 環境は、Kubernetes の base env に変数を
# 足しただけで、これらの拡張（ext.Bindings・Math・Encoders・Regex・Protos）を含まない
# （pkg/cel/compiler/policy_exception.go の getPolicyExceptionEnvSet）。kyverno test と実行時は
# Kyverno の DefaultEnvOptions（pkg/cel/compiler/env.go）で 5 つとも含むので、緑のまま apply で
# 初めて落ちる（cel.bind は undeclared reference to 'cel' で実測）。chart を上げたら 2 つの環境の差を
# 見直す。束縛は 1 要素のリストの all() で書く。
# 行頭（空白の後）が # の行は YAML のコメントとして見ない。行の途中の # は CEL の文字列にも
# 現れるので区切りにしない（'#' の後ろを見逃さないため）。コメント行の除外と名前空間の検索を
# 別の条件にして、(cel.bind( や !math. のように行頭の記号 1 文字の後に続く形も拾う。CEL は . の前の
# 空白を許し、式は行をまたげるので、名前の後ろが空白を挟んだ . か行末なら拾う。excel. 等の語の
# 一部は拾わない。見つけたかは出力の有無で見て、awk の終了コードは読めたかどうかだけに使う
while IFS= read -r exc; do
  rc=0
  awk '!/^[[:space:]]*#/ && /(^|[^A-Za-z0-9_.])(cel|math|base64|regex|proto)[[:space:]]*(\.|$)/ { print FNR ": " $0 }' \
    "${exc}" > "${WORK_DIR}/cel_ns" || rc=$?
  [ "${rc}" -eq 0 ] || die "${exc} を読めません（awk が ${rc} で終了）"
  if [ -s "${WORK_DIR}/cel_ns" ]; then
    echo "ERROR: ${exc} の式に cel.*・math.*・base64.*・regex.*・proto.* のどれかがあります。Kyverno の webhook の CEL 環境に無い拡張なので拒否される（cel.bind で undeclared reference to 'cel'）。束縛は [<値>].all(<名前>, <式>) で書くこと:" >&2
    sed 's/^/  /' "${WORK_DIR}/cel_ns" >&2
    missing=1
  fi
done < "${WORK_DIR}/exceptions"

# 例外ごとに、policyRefs の各ポリシーへ、例外を載せたテストのどれかで skip のケースを求める
while IFS= read -r exc; do
  exc_path=$(realpath "${exc}")
  tests_with_exc=$(awk -v p="${exc_path}" '$2 == p {print $1}' "${WORK_DIR}/exc_referenced")
  if [ -z "${tests_with_exc}" ]; then
    echo "ERROR: ${exc} を exceptions: に載せているテストがありません" >&2
    missing=1
    continue
  fi
  refs=$(awk '/^  policyRefs:/{f=1; next} /^  [^ -]/{f=0} f && /^  - name: /{print $3}' "${exc}")
  [ -n "${refs}" ] || die "${exc} の spec.policyRefs から「  - name: <ポリシー名>」を読み取れません"
  for ref in ${refs}; do
    found=0
    for t in ${tests_with_exc}; do
      if awk -v t="${t}" -v p="${ref}" '$1 == t && $2 == p && $4 == "skip" {ok=1} END {exit !ok}' "${WORK_DIR}/results"; then
        found=1
      fi
    done
    if [ "${found}" -eq 0 ]; then
      echo "ERROR: ${exc} の policyRefs の ${ref} に、この例外を載せたテストで result: skip のケースがありません" >&2
      missing=1
    fi
  done
done < "${WORK_DIR}/exceptions"

[ "${missing}" -eq 0 ] || exit 1
echo "OK: $(wc -l < "${WORK_DIR}/policies" | tr -d ' ') 本のポリシーすべてに kind ごとの fail / pass のケースがあり、$(wc -l < "${WORK_DIR}/exceptions" | tr -d ' ') 件の例外すべてに policyRefs ごとの skip のケースがある"
