#!/usr/bin/env sh
# scripts/check-terraform-module-tests.sh の spec と変異テスト。
#
# spec: 偽の terraform（PATH 先頭のスタブ）と一時ディレクトリの木で、次を確かめる。
#   正常 / 走査先が無い / tftest が 0 件 / 孤児 / 全部孤児 / 1 モジュールが落ちても残りを回す /
#   provider の上限（上限付き・下限だけ・宣言なし・コメントを挟んだ宣言・隣ブロック / コメントの version・順序違い・ephemeral）
# 変異: 検査スクリプトの複製から「# gate:<名前>」の付いた 1 行を消し、spec が落ちる（検知）ことを確かめる。
#   消せた行数が想定と違えば ERROR（目印が動いて、変異が静かに SKIP されるのを防ぐ）。
#
# 使い方: sh scripts/tests/check-terraform-module-tests.mutation.sh   （リポジトリルートから。CI の shellcheck ジョブも流す）

set -eu

TARGET="scripts/check-terraform-module-tests.sh"
EXPECTED_GATES="orphan zero checked failed bound linecomment blockcomment"

[ -r "${TARGET}" ] || {
  echo "ERROR: ${TARGET} を読めない（リポジトリルートから実行すること）" >&2
  exit 1
}

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# 偽の terraform。-chdir=<dir> と先頭のサブコマンドを読み、呼ばれたことを ${WORK}/calls に残す。
# test は <dir>/FAIL があれば失敗する。
mkdir -p "${WORK}/bin"
cat > "${WORK}/bin/terraform" <<'STUB'
#!/usr/bin/env sh
dir=""
sub=""
for a in "$@"; do
  case "${a}" in
    -chdir=*) dir="${a#-chdir=}" ;;
    init | version | test) [ -n "${sub}" ] || sub="${a}" ;;
  esac
done
echo "${sub} ${dir}" >> "${CALLS_FILE}"
if [ "${sub}" = "test" ] && [ -e "${dir}/FAIL" ]; then
  exit 1
fi
exit 0
STUB
chmod +x "${WORK}/bin/terraform"

mk_module() { # $1=木の根 $2=モジュール名 $3=tftest の相対パス
  mkdir -p "$1/$2/$(dirname "$3")"
  echo 'variable "x" {}' > "$1/$2/main.tf"
  : > "$1/$2/$3"
}

PASSED=0
FAILED_CASES=0
# 1 つの spec を流し、期待（終了コードと出力に含まれる文字列）と合うかを数える
check() { # $1=名前 $2=期待rc $3=期待する出力の断片 $4=スクリプト $5=木の根
  CALLS_FILE="${WORK}/calls"
  : > "${CALLS_FILE}"
  export CALLS_FILE
  rc=0
  out="$(PATH="${WORK}/bin:${PATH}" sh "$4" "$5" 2>&1)" || rc=$?
  if [ "${rc}" -eq "$2" ] && printf '%s\n' "${out}" | grep -qF -- "$3"; then
    PASSED=$((PASSED + 1))
  else
    FAILED_CASES=$((FAILED_CASES + 1))
    echo "  spec 不一致: $1（rc=${rc} 期待 $2、出力に「$3」${out:+を探した}）" >&2
  fi
}
ran() { grep -qxF "test $1" "${WORK}/calls"; } # そのモジュールで terraform test が呼ばれたか

run_specs() { # $1=検査スクリプト。不一致の数を FAILED_CASES に積む
  S="$1"
  T="${WORK}/t"

  rm -rf "${T}"
  mkdir -p "${T}"
  mk_module "${T}" a tests/a.tftest.hcl
  mk_module "${T}" b b.tftest.hcl
  check "正常（tests/ と直下の 2 モジュール）" 0 "OK: terraform test 完了 2 モジュール（tftest 2 ファイル）" "${S}" "${T}"
  if ! { ran "${T}/a" && ran "${T}/b"; }; then
    FAILED_CASES=$((FAILED_CASES + 1))
    echo "  spec 不一致: 正常で両モジュールの test が呼ばれていない" >&2
  fi

  check "走査先が無い" 1 "が無い" "${S}" "${WORK}/nonexistent"

  rm -rf "${T}"
  mkdir -p "${T}/empty"
  echo 'variable "x" {}' > "${T}/empty/main.tf"
  check "tftest が 0 件" 1 "1 つも無い" "${S}" "${T}"

  rm -rf "${T}"
  mkdir -p "${T}"
  mk_module "${T}" a tests/a.tftest.hcl
  mk_module "${T}" a tests/sub/x.tftest.hcl
  check "孤児（tests/sub/）と正常が同居" 1 "terraform test が拾わない場所" "${S}" "${T}"
  ran "${T}/a" || {
    FAILED_CASES=$((FAILED_CASES + 1))
    echo "  spec 不一致: 孤児があっても残りのモジュールは回す" >&2
  }

  rm -rf "${T}"
  mkdir -p "${T}/noscript/tests"
  : > "${T}/noscript/tests/x.tftest.hcl"
  check "全部孤児（.tf の無いディレクトリ）" 1 "実行したモジュールが 0 件" "${S}" "${T}"

  rm -rf "${T}"
  mkdir -p "${T}"
  mk_module "${T}" a tests/a.tftest.hcl
  mk_module "${T}" b tests/b.tftest.hcl
  : > "${T}/a/FAIL"
  check "a が落ちる" 1 "失敗した対象: ${T}/a" "${S}" "${T}"
  ran "${T}/b" || {
    FAILED_CASES=$((FAILED_CASES + 1))
    echo "  spec 不一致: a が落ちても b は回す" >&2
  }

  # provider の上限。使う provider に < か ~> の制約があるか（mk_module は provider を使わない main.tf を作る）
  rm -rf "${T}"
  mkdir -p "${T}"
  mk_module "${T}" a tests/a.tftest.hcl
  echo 'resource "helm_release" "x" {}' > "${T}/a/main.tf"
  printf 'terraform {\n  required_providers {\n    helm = {\n      source = "hashicorp/helm"\n      # コメントを挟んでも読む\n      version = ">= 2.0.0, < 3.0.0"\n    }\n  }\n}\n' > "${T}/a/versions.tf"
  check "上限あり（コメントを挟んだ宣言）" 0 "OK: terraform test 完了 1 モジュール" "${S}" "${T}"

  echo 'resource "helm_release" "x" {}' > "${T}/a/main.tf"
  printf 'terraform {\n  required_providers {\n    helm = {\n      source  = "hashicorp/helm"\n      version = ">= 2.0.0"\n    }\n  }\n}\n' > "${T}/a/versions.tf"
  check "下限だけ" 1 "上限（< か ~>）付きの version が無い" "${S}" "${T}"

  rm -f "${T}/a/versions.tf"
  echo 'data "kubernetes_service" "x" {}' > "${T}/a/main.tf"
  check "provider を使うのに宣言が無い" 1 "kubernetes provider を使うが" "${S}" "${T}"

  # fail-open の経路。version が別ブロック・コメントの中にあるだけでは通さない。version が source の前にあるのは通す
  echo 'resource "helm_release" "x" {}' > "${T}/a/main.tf"
  printf 'terraform {\n  required_providers {\n    helm = {\n      source = "hashicorp/helm"\n    }\n    kubernetes = {\n      source  = "hashicorp/kubernetes"\n      version = "~> 2.0"\n    }\n  }\n}\n' > "${T}/a/versions.tf"
  check "version が隣のブロックにしか無い" 1 "helm provider を使うが" "${S}" "${T}"

  printf 'terraform {\n  required_providers {\n    helm = {\n      source = "hashicorp/helm"\n      # version = "< 3.0.0"\n    }\n  }\n}\n' > "${T}/a/versions.tf"
  check "version がコメントの中にしか無い" 1 "helm provider を使うが" "${S}" "${T}"

  printf 'terraform {\n  required_providers {\n    helm = {\n      source = "hashicorp/helm"\n      /*\n      version = "< 3.0.0"\n      */\n    }\n  }\n}\n' > "${T}/a/versions.tf"
  check "version がブロックコメントの中にしか無い" 1 "helm provider を使うが" "${S}" "${T}"

  printf 'terraform {\n  required_providers {\n    helm = {\n      # source = "hashicorp/helm"\n      version = "< 3.0.0"\n    }\n  }\n}\n' > "${T}/a/versions.tf"
  check "source がコメントの中にしか無い" 1 "helm provider を使うが" "${S}" "${T}"

  printf 'terraform {\n  required_providers {\n    helm = { source = "hashicorp/helm", version = "< 3.0.0" }\n  }\n}\n' > "${T}/a/versions.tf"
  check "1 行宣言は読まない（安全側に NG）" 1 "標準形" "${S}" "${T}"

  printf 'terraform {\n  required_providers {\n    helm = {\n      version = "~> 2.17"\n      source  = "hashicorp/helm"\n    }\n  }\n}\n' > "${T}/a/versions.tf"
  check "version が source より前" 0 "OK: terraform test 完了 1 モジュール" "${S}" "${T}"

  echo 'ephemeral "kubernetes_x" "y" {}' > "${T}/a/main.tf"
  printf 'terraform {\n  required_providers {\n    helm = {\n      source  = "hashicorp/helm"\n      version = "< 3.0.0"\n    }\n  }\n}\n' > "${T}/a/versions.tf"
  check "ephemeral で使う provider の宣言が無い" 1 "kubernetes provider を使うが" "${S}" "${T}"
}

echo "=== spec（無変異のスクリプト）"
run_specs "${TARGET}"
if [ "${FAILED_CASES}" -ne 0 ]; then
  echo "ERROR: 無変異の検査スクリプトが spec を通らない（${FAILED_CASES} 件）。変異テストに進まない" >&2
  exit 1
fi
SPEC_OK="${PASSED}"
echo "OK: spec ${SPEC_OK} 件"

echo "=== 変異（gate の 1 行を消す）"
CAUGHT=0
MISSED=0
APPLIED=0
for gate in ${EXPECTED_GATES}; do
  MUT="${WORK}/mut-${gate}.sh"
  grep -vF "# gate:${gate}" "${TARGET}" > "${MUT}" || true
  removed=$(($(wc -l < "${TARGET}") - $(wc -l < "${MUT}")))
  if [ "${removed}" -ne 1 ]; then
    echo "ERROR: gate:${gate} の行が 1 行ではない（${removed} 行消えた）。目印を動かしたなら変異テストも直すこと" >&2
    exit 1
  fi
  APPLIED=$((APPLIED + 1))
  FAILED_CASES=0
  run_specs "${MUT}" > /dev/null 2>&1
  if [ "${FAILED_CASES}" -gt 0 ]; then
    CAUGHT=$((CAUGHT + 1))
    echo "OK   [gate:${gate} を消す] 検知（spec ${FAILED_CASES} 件が落ちた）"
  else
    MISSED=$((MISSED + 1))
    echo "MISS [gate:${gate} を消す] 見逃し（spec が全部通った）" >&2
  fi
done

EXPECTED_COUNT=$(echo "${EXPECTED_GATES}" | wc -w | tr -d ' ')
if [ "${APPLIED}" -ne "${EXPECTED_COUNT}" ]; then
  echo "ERROR: 変異の適用数が想定と違う（${APPLIED} 件 / 期待 ${EXPECTED_COUNT}）" >&2
  exit 1
fi
if [ "${MISSED}" -ne 0 ]; then
  echo "ERROR: 検知 ${CAUGHT} / 見逃し ${MISSED}" >&2
  exit 1
fi
echo "OK: 検知 ${CAUGHT} / 見逃し ${MISSED}（spec ${SPEC_OK} 件）"
