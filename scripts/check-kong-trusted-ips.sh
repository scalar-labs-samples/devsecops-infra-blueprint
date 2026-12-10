#!/usr/bin/env sh
# Kong の KONG_TRUSTED_IPS（描画結果）が、正の値と一致しているかを検査する。
#
# KONG_TRUSTED_IPS は「入口の L7 LB が Kong に接続する元」の範囲。広すぎる（VPC 全体など）と
# クライアントが付けた X-Forwarded-For の左端の嘘が送信元になり、ip-restriction・レート制限・
# アクセスログが黙って誤る。狭すぎると全員が LB の IP に見える。どちらも apply は通る。
#
#   GCP test: Google のプロキシの範囲（35.191.0.0/16,130.211.0.0/22）と一致するかを見る。
#     overlay に /32（LB の静的 IP）が混ざっていたら落とす（固定値の写し）。AWS など他のクラウドを足すときは、
#     そのクラウドの正（ネットワークの CIDR など）との照合をここに足す。
#
# 使い方: sh scripts/check-kong-trusted-ips.sh [REPO_ROOT]
#   引数は検査対象のリポジトリの根（省略すると現在のディレクトリ）。
set -eu

ROOT="${1:-.}"

TEST_KONG_DIR="${ROOT}/kubernetes/test/kong"
# Google のプロキシ（ヘルスチェック・LB のプロキシ）の公開値。ここと overlay は同じ固定値の写しで、「正との一致」
# ではなく回帰の固定にとどまる。GCP の LB 用ファイアウォールルールの source_ranges を作るとき、
# それを正にして、overlay とこの値をそこから照合する。
GOOGLE_PROXY_RANGES="130.211.0.0/22,35.191.0.0/16"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

if ! command -v kubectl >/dev/null 2>&1; then
  die "kubectl が見つかりません（kubectl kustomize で描画するため必要です）"
fi

WORK_DIR=$(mktemp -d)
cleanup() { rm -rf "${WORK_DIR}"; }
trap cleanup EXIT
trap 'cleanup; exit 1' HUP INT TERM

# 描画結果から KONG_TRUSTED_IPS の値を取り出す。ちょうど 1 件でなければ落とす
# （0 件＝patch が当たっていない・2 件以上＝どちらが効くか分からない）。
# 値は CIDR を昇順・カンマ区切りにそろえて返す。
rendered_trusted_ips() {
  dir="$1"
  [ -d "${dir}" ] || die "${dir} がありません（パス構成が変わっていませんか）"
  out="${WORK_DIR}/rendered.yaml"
  kubectl kustomize "${dir}" > "${out}" || die "${dir} を kubectl kustomize で描画できませんでした"
  count=$(grep -cE -- '^[[:space:]]*- name:[[:space:]]*KONG_TRUSTED_IPS[[:space:]]*$' "${out}" || true)
  [ "${count}" = "1" ] || die "${dir} の描画結果の KONG_TRUSTED_IPS が ${count} 件です（期待は 1 件。overlay の trusted-ips patch が当たっているか確認すること）"
  raw=$(awk '
    /^[[:space:]]*- name:[[:space:]]*KONG_TRUSTED_IPS[[:space:]]*$/ { want = 1; next }
    want && /^[[:space:]]+value:/ {
      sub(/^[[:space:]]+value:[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      gsub(/^"|"$/, "")
      print
      exit
    }
  ' "${out}")
  [ -n "${raw}" ] || die "${dir} の KONG_TRUSTED_IPS の値を取り出せませんでした（書式が変わっていませんか）"
  echo "${raw}" | tr ',' '\n' | sort | paste -sd, -
}

compare() {
  label="$1"; actual="$2"; expected="$3"; source="$4"
  if [ "${actual}" != "${expected}" ]; then
    die "${label} の KONG_TRUSTED_IPS が '${actual}' です（${source} の値は '${expected}'）。Kong の接続元の判定だけがずれます。両方を同じにすること"
  fi
}

gcp_actual=$(rendered_trusted_ips "${TEST_KONG_DIR}/overlays/gcp")
compare "GCP test（kubernetes/test/kong/overlays/gcp）" "${gcp_actual}" "${GOOGLE_PROXY_RANGES}" "Google のプロキシの範囲"

echo "OK: KONG_TRUSTED_IPS が GCP test（${gcp_actual}）は Google のプロキシの範囲と一致しています"
