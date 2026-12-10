#!/usr/bin/env sh
# HashiCorp の配布物を「事前に確認した実物」に固定した状態が崩れていないかを見る（HCSEC-2026-64）。
#
# タグ・配布元の SHA256SUMS・署名は、配布元が差し替えられていると本物の証明にならない（HCSEC-2026-64 は
# 侵害の証拠が見つかっていないが調査中）。調査が終わるまで「今の値」を正とせず、digest や
# SHA-256 を .gitlab-ci.yml に直書きして固定した。固定は書き戻しても CI は緑のまま通るので、ここで形を見る。
#   1. terraform init がすべて -lockfile=readonly を持つ（同じ行か次の行）
#   2. hashicorp/terraform イメージがすべて <TERRAFORM_VERSION>@sha256:<64桁> で、digest が 1 つ
#   3. TERRAFORM_LINUX_AMD64_SHA256 が 64 桁の 16 進で 1 つだけある
#   4. Terraform の zip を取る箇所の数だけ、直書きの SHA-256 との照合行（sha256sum --strict -c -）がある
# 版を上げるときは、事前に確認した記録と照合した値で digest と SHA-256 を一緒に書き換えること。
#
# 使い方: sh scripts/ci/check-hashicorp-pins.sh [リポジトリのルート（既定: .）]
# テスト: scripts/tests/check-hashicorp-pins.spec.sh
set -eu

die() { echo "ERROR: $*" >&2; exit 1; }

ROOT="${1:-.}"
CI_FILE="${ROOT}/.gitlab-ci.yml"
HEX64='[0-9a-f]\{64\}'

[ -r "${CI_FILE}" ] || die "${CI_FILE} を読めません。リポジトリのルートを指定してください。"

failed=0
ng() { echo "ERROR: $*" >&2; failed=1; }

# --- 1. terraform init と -lockfile=readonly
# コメント行は除く。継続行（次の行）に書く形と、同じ行に書く形の両方を受ける。
inits=$(awk '
  /^[ ]*#/ { prev = ""; next }
  prev != "" {
    line = $0; sub(/^[ ]+/, "", line)
    if (line !~ /^-lockfile=readonly([ ]|$)/) print "NG " prevno ": " prev
    else print "OK " prevno
    prev = ""
  }
  /terraform -chdir=[^ ]+ init([ ]|$)/ {
    if ($0 ~ /-lockfile=readonly/) { print "OK " NR; next }
    prev = $0; prevno = NR; next
  }
  END { if (prev != "") print "NG " prevno ": " prev }
' "${CI_FILE}")
[ -n "${inits}" ] || die "${CI_FILE} に terraform -chdir=... init が 1 つも見つかりません。書式が変わったなら、このスクリプトの読み方を直すこと。"
if printf '%s\n' "${inits}" | grep -q '^NG '; then
  ng "${CI_FILE} の terraform init に -lockfile=readonly が無い行があります（lock を書き換えて通らないよう、同じ行か次の行に付けること）:"
  printf '%s\n' "${inits}" | sed -n 's/^NG /  /p' >&2
fi

# --- 2・3. Terraform のバージョン・イメージ・zip の SHA-256
tf_versions=$(sed -n 's/^  TERRAFORM_VERSION: "\([^"]*\)"$/\1/p' "${CI_FILE}")
[ "$(printf '%s\n' "${tf_versions}" | grep -c .)" -eq 1 ] \
  || die "${CI_FILE} の TERRAFORM_VERSION を 1 つに決められません（読めた値: '$(printf '%s' "${tf_versions}" | tr '\n' ' ')'）。"

tf_sha=$(sed -n 's/^  TERRAFORM_LINUX_AMD64_SHA256: "\([^"]*\)"$/\1/p' "${CI_FILE}")
if [ "$(printf '%s\n' "${tf_sha}" | grep -c .)" -ne 1 ]; then
  ng "${CI_FILE} の TERRAFORM_LINUX_AMD64_SHA256 が 1 つではありません（読めた値: '$(printf '%s' "${tf_sha}" | tr '\n' ' ')'）。"
elif ! printf '%s\n' "${tf_sha}" | grep -qx "${HEX64}"; then
  ng "${CI_FILE} の TERRAFORM_LINUX_AMD64_SHA256 が 64 桁の 16 進ではありません（${tf_sha}）。"
fi

# --- 4. 値があっても、zip を取る手順がそれと照合していなければ固定にならない。
# 取る行の数だけ、直書きの値で照合する行があることを見る。
# 取得の行は _linux_amd64 に限らず、配布元（releases.hashicorp.com/terraform/）を指すコメント以外の行を全部数える
# （arm64 や別の zip を足されても、照合の要求に入る）。SHA256SUMS を取る行は下で別に止める。
tf_zip_downloads=$(grep -v '^[ ]*#' "${CI_FILE}" | grep 'releases\.hashicorp\.com/terraform/' | grep -vc '_SHA256SUMS' || true)
# 照合の行は行まるごと一致で数える。前方一致だと「... | sha256sum -c - || true」のように失敗を
# 握りつぶす形でも数えてしまう。--strict は、値が空・形式不正のとき exit 非 0 にするために要る。
# shellcheck disable=SC2016  # ${...} は .gitlab-ci.yml の文字列そのもの。展開させない
tf_zip_checks=$(grep -cxF '    - echo "${TERRAFORM_LINUX_AMD64_SHA256}  terraform_${TERRAFORM_VERSION}_linux_amd64.zip" | sha256sum --strict -c -' "${CI_FILE}" || true)
[ "${tf_zip_downloads}" -ge 1 ] || die "${CI_FILE} に Terraform の zip を取る行が 1 つも見つかりません。導入の仕方が変わったなら、このスクリプトの読み方を直すこと。"
if [ "${tf_zip_checks}" -lt "${tf_zip_downloads}" ]; then
  ng "${CI_FILE} は Terraform の zip を ${tf_zip_downloads} か所で取るのに、TERRAFORM_LINUX_AMD64_SHA256 との照合（echo \"\${TERRAFORM_LINUX_AMD64_SHA256}  terraform_\${TERRAFORM_VERSION}_linux_amd64.zip\" | sha256sum --strict -c -）が ${tf_zip_checks} か所しかありません。"
fi
if grep -v '^[ ]*#' "${CI_FILE}" | grep -q 'releases\.hashicorp\.com/terraform/.*_SHA256SUMS'; then
  ng "${CI_FILE} が Terraform の SHA256SUMS を配布元から取っています。zip と同じサーバーなので照合にならない。TERRAFORM_LINUX_AMD64_SHA256 と照合すること。"
fi

# name:/image: の行だけでなく、変数定義（TF_IMAGE: "hashicorp/terraform:latest"）や script 行
# （docker run hashicorp/terraform:...）も含め、コメント以外で hashicorp/terraform を指す行を全部見る。
tf_images=$(grep -n 'hashicorp/terraform' "${CI_FILE}" | grep -v '^[0-9]*:[ ]*#' || true)
[ -n "${tf_images}" ] || die "${CI_FILE} に hashicorp/terraform のイメージ指定が 1 つも見つかりません。書式が変わったなら、このスクリプトの読み方を直すこと。"
bad=$(printf '%s\n' "${tf_images}" | grep -v "hashicorp/terraform:${tf_versions}@sha256:${HEX64}[\"']*\$" || true)
if [ -n "${bad}" ]; then
  ng "hashicorp/terraform のイメージは hashicorp/terraform:${tf_versions}@sha256:<64桁> で指定すること（タグだけ・版の食い違いは不可）:"
  printf '%s\n' "${bad}" | sed 's/^/  /' >&2
fi
digests=$(printf '%s\n' "${tf_images}" | sed -n 's/.*@sha256:\([0-9a-f]\{64\}\).*/\1/p' | sort -u)
if [ "$(printf '%s\n' "${digests}" | grep -c .)" -gt 1 ]; then
  ng "hashicorp/terraform のイメージの digest が場所によって違います: $(printf '%s' "${digests}" | tr '\n' ' ')"
fi

[ "${failed}" -eq 0 ] || exit 1
echo "OK: terraform init $(printf '%s\n' "${inits}" | grep -c .) か所・terraform イメージ $(printf '%s\n' "${tf_images}" | grep -c .) か所・zip の照合 ${tf_zip_checks} か所がそろっています。"
