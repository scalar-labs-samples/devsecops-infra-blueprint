#!/usr/bin/env sh
# terraform/policies/ のうち公式から無改変で置いたディレクトリが、取得時から変わっていないかを
# SHA256SUMS で照合する。ルールを変えたいときはファイルを書き換えず、module の上書きか
# 自作ポリシー（別ディレクトリ）で行う、という README の約束を CI で守らせるため。
#
# 使い方: sh scripts/check-kyverno-policy-upstream.sh [POLICY_DIR]
#   POLICY_DIR の既定値は terraform/policies。わざと壊した複製を渡して確かめるため。
set -eu

POLICY_DIR="${1:-terraform/policies}"

# 公式から無改変で置くディレクトリ。SHA256SUMS ごと消されても黙って通らないよう、ここに明示する。
UPSTREAM_DIRS="pod-security-baseline"

die() { echo "ERROR: $*" >&2; exit 1; }

[ -n "${UPSTREAM_DIRS}" ] || die "UPSTREAM_DIRS が空です（照合対象が無いまま通さない）"
[ -d "${POLICY_DIR}" ] || die "${POLICY_DIR} がありません"

for d in ${UPSTREAM_DIRS}; do
  dir="${POLICY_DIR}/${d}"
  sums="${dir}/SHA256SUMS"
  [ -d "${dir}" ] || die "${dir} がありません（ディレクトリを消したなら UPSTREAM_DIRS からも外すこと）"
  [ -r "${sums}" ] || die "${sums} を読めません（取得時に README の手順で作ること）"
  [ -s "${sums}" ] || die "${sums} が空です"

  # 1 行 = 「64 桁の hex、空白 2 つ、*.yaml のファイル名」。それ以外の行は書式違反として落とす
  rc=0
  bad=$(grep -vE '^[0-9a-f]{64}  [A-Za-z0-9._-]+\.yaml$' "${sums}") || rc=$?
  case "${rc}" in
    0) die "${sums} に書式の違う行があります: ${bad}" ;;
    1) ;;
    *) die "${sums} を読めませんでした（grep が ${rc} で終了）" ;;
  esac

  # sha256sum -c は載っているファイルしか見ないので、ディレクトリ側との過不足を先に見る
  listed=$(awk '{print $2}' "${sums}" | sort)
  actual=$(find "${dir}" -maxdepth 1 -type f -name '*.yaml' | sed 's#.*/##' | sort)
  if [ "${listed}" != "${actual}" ]; then
    echo "SHA256SUMS に載っているファイル:" >&2
    echo "${listed}" | sed 's/^/  /' >&2
    echo "${dir} にある *.yaml:" >&2
    echo "${actual}" | sed 's/^/  /' >&2
    die "${sums} とディレクトリの *.yaml が一致しません（公式から取り直したなら SHA256SUMS も作り直すこと）"
  fi

  if ! out=$(cd "${dir}" && sha256sum -c SHA256SUMS 2>&1); then
    echo "${out}" | grep -v ': OK$' >&2 || true  # 診断の表示だけ。判定は sha256sum の終了コード
    die "${dir} のファイルが取得時の sha256 と違います。公式のファイルは書き換えず、module の上書きか自作ポリシーで変えること"
  fi
  echo "OK: ${dir} の $(echo "${listed}" | wc -l | tr -d ' ') 本は取得時の sha256 と一致"
done
