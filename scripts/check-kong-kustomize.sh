#!/usr/bin/env sh
# kubernetes/test/kong の base + components/<機能> + overlays/<cloud> 構成が
# 壊れていないかを、kustomize の「描画結果」に対して検査する。
#
# ビルドが通ることだけでは不足する。patch が対象に当たらなくても kustomize が
# exit 0 のまま黙って patch を捨てる場合があり（patches[].target: 形式が該当）、
# NLB annotation や spec.extensions が消えても apply はエラーにならない。
# 気づくのは疎通が切れたときになるため、描画結果に必要な設定が残っているかまで見る。
#
# ここに検査を集めているのは、.gitlab-ci.yml のインラインに置くと
#   - 検出力を落とす編集（case の *) を消す、パターンを緩める）を誰も検出できない
#   - shellcheck ジョブ（scripts/ 配下が対象）の検査対象から外れる
#   - 変異テストで「わざと壊して落ちること」を再実行可能な形で残せない
# の 3 つが起きるため。変異テストは scripts/tests/check-kong-kustomize.mutation.sh。
#
# 使い方: sh scripts/check-kong-kustomize.sh [KONG_DIR]
#   KONG_DIR の既定値は kubernetes/test/kong。引数を取るのは変異テストが
#   ツリーの複製を渡すためで、実ファイルを壊さずに負のテストを回せるようにしている。
set -eu

KONG_DIR="${1:-kubernetes/test/kong}"
BASE_DIR="${KONG_DIR}/base"
COMPONENTS_DIR="${KONG_DIR}/components"
OVERLAYS_DIR="${KONG_DIR}/overlays"

if ! command -v kubectl >/dev/null 2>&1; then
  echo "ERROR: kubectl が見つかりません（kubectl kustomize で描画するため必要です）" >&2
  exit 1
fi
for d in "${BASE_DIR}" "${COMPONENTS_DIR}" "${OVERLAYS_DIR}"; do
  if [ ! -d "${d}" ]; then
    echo "ERROR: ${d} がありません（base + components/<機能> + overlays/<cloud> のパス構成が変わっています）" >&2
    exit 1
  fi
done

WORK_DIR=$(mktemp -d)
cleanup() { rm -rf "${WORK_DIR}"; }
trap cleanup EXIT
trap 'cleanup; exit 1' HUP INT TERM

# 描画結果に必ず現れる設定。1 つでも欠けたら落とす。
#
# grep には -- を必ず置く。パターンがハイフンで始まると grep がオプションとして
# 解釈して非ゼロ終了し、has 側は「無い」と誤診し、lacks 側は「無い＝合格」に化ける
# （fail-open）。YAML の描画結果を対象にする以上、`- name:` のような行頭ハイフンの
# パターンを書きたくなるのは自然なので、両方に置いておく。
assert_rendered_has() {
  FILE="$1"; shift
  for pattern in "$@"; do
    if ! grep -qE -- "${pattern}" "${FILE}"; then
      echo "ERROR: ${FILE} の描画結果に '${pattern}' がありません（base/overlay の分割が壊れています）" >&2
      exit 1
    fi
  done
  return 0
}

# 描画結果に現れてはいけない設定。
assert_rendered_lacks() {
  FILE="$1"; shift
  for pattern in "$@"; do
    if grep -qE -- "${pattern}" "${FILE}"; then
      echo "ERROR: ${FILE} の描画結果に '${pattern}' が現れています（書いてはいけない設定です）" >&2
      exit 1
    fi
  done
  return 0
}

# kustomization.yaml の指定したトップレベルキー（resources / patches）配下の
# リスト項目だけを取り出す。トップレベルのキー行でセクションを切り替えるので、
# patches: 配下の `- path: ...` が resources: の列挙として混ざることがない
# （.gitlab-ci.yml の check_drift が overlays/* を対象にできなかった理由がこれ）。
kustomization_list() {
  awk -v key="$2" '
    /^[A-Za-z][A-Za-z0-9_-]*:/ { section = ($0 ~ "^" key ":[[:space:]]*$"); next }
    !section { next }
    /^[[:space:]]*-[[:space:]]/ {
      line = $0
      sub(/^[[:space:]]*-[[:space:]]*/, "", line)
      sub(/^path:[[:space:]]*/, "", line)
      sub(/[[:space:]]*#.*$/, "", line)
      if (line != "") print line
    }
  ' "$1"
}

# 描画結果の env 要素（`- name: X` の次の行の `value:`）の値を取り出す。無ければ空を返す。
# 同じ名前が複数あれば全部を改行区切りで返す（重複は呼び出し側で落とす）。
env_value() {
  awk -v key="$2" '
    $0 ~ "^[[:space:]]*- name:[[:space:]]*" key "[[:space:]]*$" { want = 1; next }
    want && /^[[:space:]]+value:/ {
      sub(/^[[:space:]]+value:[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      gsub(/^"|"$/, "")
      print
      want = 0
      next
    }
    { want = 0 }
  ' "$1"
}

# 入口が L7 LB になったときの送信元 IP の設定が描画結果に残っているか。
# 足し損ねても apply は通り、効かなくなるだけで気づく経路が無い。値は固定する。
# 引数: 描画結果 / 期待する KONG_TRUSTED_IPS / 表示用の名前
assert_edge_env() {
  FILE="$1"; EXPECTED_TRUSTED="$2"; LABEL="$3"
  for pair in "KONG_REAL_IP_HEADER=X-Forwarded-For" \
              "KONG_REAL_IP_RECURSIVE=on" \
              "KONG_NGINX_PROXY_KEEPALIVE_TIMEOUT=3610s" \
              "KONG_TRUSTED_IPS=${EXPECTED_TRUSTED}"; do
    name="${pair%%=*}"
    want="${pair#*=}"
    got=$(env_value "${FILE}" "${name}")
    if [ "${got}" != "${want}" ]; then
      echo "ERROR: ${LABEL} の描画結果の ${name} が '${got}' です（期待値: '${want}'。0 件・2 件以上・別の値のいずれか）" >&2
      exit 1
    fi
  done
  return 0
}

# kustomization.yaml に列挙し忘れたマニフェストは描画結果に現れず黙って無視される。
# ディレクトリ内の実ファイルと突き合わせて検出する。
check_resource_drift() {
  DIR="$1"
  KUSTOMIZATION="${DIR}/kustomization.yaml"
  if [ ! -r "${KUSTOMIZATION}" ]; then
    echo "ERROR: ${KUSTOMIZATION} を読めません" >&2
    exit 1
  fi
  # resources と patches の両方を見る。overlay の patch ファイルは patches: 側にしか
  # 現れないため、resources だけを見ると実ファイル側との差分として誤検知する。
  # マッチ 0 件は「yaml を 1 つも列挙していない」という正常な状態でもありうるので
  # grep はガードする（実ファイルがあれば下の比較で落ちる）。
  listed=$( { kustomization_list "${KUSTOMIZATION}" resources
              kustomization_list "${KUSTOMIZATION}" patches; } \
            | { grep -E '\.ya?ml$' || true; } | sort)
  # kustomize は .yml も読む。find を .yaml だけにすると、拡張子が違うだけの
  # 列挙漏れが listed にも actual にも現れず素通りする。
  actual=$(find "${DIR}" \( -name '*.yaml' -o -name '*.yml' \) \
            ! -name 'kustomization.yaml' ! -name 'kustomization.yml' \
            | sed "s|^${DIR}/||" | sort)
  if [ "${listed}" != "${actual}" ]; then
    echo "ERROR: ${KUSTOMIZATION} と実ファイルに差分があります" >&2
    echo "--- kustomization.yaml に列挙 ---" >&2
    echo "${listed}" >&2
    echo "--- 実ファイル ---" >&2
    echo "${actual}" >&2
    exit 1
  fi
  return 0
}

# Konnect 側の Control Plane 名を取り出す。描画結果と宣言そのものの両方に使う。
konnect_cp_name() {
  awk '
    /^kind:[[:space:]]/ { in_cp = ($0 ~ /^kind:[[:space:]]*KonnectGatewayControlPlane[[:space:]]*$/) }
    !in_cp { next }
    /^  createControlPlaneRequest:[[:space:]]*$/ { in_req = 1; next }
    in_req && /^  [A-Za-z]/ { in_req = 0 }
    in_req && /^    name:[[:space:]]/ {
      sub(/^    name:[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      print
      exit
    }
  ' "$1"
}

# KonnectGatewayControlPlane の metadata.name（k8s 側のオブジェクト名。全クラウド共通で、
# Konnect 側の名前を返す konnect_cp_name とは別軸）。
konnect_cp_object_name() {
  awk '
    /^kind:[[:space:]]/ { in_cp = ($0 ~ /^kind:[[:space:]]*KonnectGatewayControlPlane[[:space:]]*$/) }
    !in_cp { next }
    /^metadata:[[:space:]]*$/ { in_meta = 1; next }
    in_meta && /^[A-Za-z]/ { in_meta = 0 }
    in_meta && /^  name:[[:space:]]/ {
      sub(/^  name:[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      print
      exit
    }
  ' "$1"
}

# KonnectExtension が konnectNamespacedRef で指す Control Plane のオブジェクト名。
konnect_extension_cp_ref() {
  awk '
    /^kind:[[:space:]]/ { in_ext = ($0 ~ /^kind:[[:space:]]*KonnectExtension[[:space:]]*$/) }
    !in_ext { next }
    /^        konnectNamespacedRef:[[:space:]]*$/ { in_ref = 1; next }
    in_ref && /^        [A-Za-z]/ { in_ref = 0 }
    in_ref && /^          name:[[:space:]]/ {
      sub(/^          name:[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      print
      exit
    }
  ' "$1"
}

# GatewayConfiguration の scaling.horizontal ブロック（見出し行から、インデントが
# 8 桁以下に戻る直前まで）。kustomize はキーを辞書順に並べて出すので、描画結果の
# 並びは patch の書き順に依らず決まる。
horizontal_block() {
  awk '
    /^        horizontal:$/ { in_h = 1; print; next }
    in_h && /^ {0,8}[^ ]/ { in_h = 0 }
    in_h { print }
  ' "$1"
}

# 描画結果の KongPlugin / KongClusterPlugin を「kind/name」で 1 行ずつ出す（辞書順）。
# kind が違えば別物（KongPlugin は namespace スコープ、KongClusterPlugin はクラスタスコープ）。
# 片方だけを見ると、もう片方が黙って欠けても気づけない。
# kustomize はキーを辞書順に出すので、kind は metadata より前に来る（出力形式が変わって取り出せなくなれば
# 呼び出し側の期待値との突き合わせで落ちる）。
plugin_names() {
  awk '
    /^---/ { kind = ""; in_meta = 0; next }
    /^kind:[[:space:]]/ { kind = $2; next }
    /^metadata:[[:space:]]*$/ { in_meta = 1; next }
    in_meta && /^[A-Za-z]/ { in_meta = 0 }
    in_meta && /^  name:[[:space:]]/ {
      if (kind == "KongPlugin" || kind == "KongClusterPlugin") print kind "/" $2
      in_meta = 0
    }
  ' "$1" | sort
}

# overlay の描画結果のプラグインが期待する集合と完全に一致するか。ファイルを置くだけで当たる・消すだけで外れる
# 構成をやめたので、足りないことと余ることの両方を落とす。
# 引数: 描画結果 / 期待（空白区切りの kind/name）/ 表示用の名前
assert_plugin_set() {
  FILE="$1"; EXPECTED="$2"; LABEL="$3"
  actual=$(plugin_names "${FILE}")
  expected=$(echo "${EXPECTED}" | tr ' ' '\n' | sort)
  if [ "${actual}" != "${expected}" ]; then
    echo "ERROR: ${LABEL} の描画結果のプラグインが期待と違います（components/plugins*/ の読み込みか kustomization.yaml の列挙を確認）" >&2
    echo "--- 期待 ---" >&2
    echo "${expected}" >&2
    echo "--- 描画結果 ---" >&2
    echo "${actual}" >&2
    exit 1
  fi
  return 0
}

# 描画結果の全プラグインが段階ラベル example.io/apply-stage: plugins を持ち、プラグイン以外は持たないことを見る。
# 初回の適用は kubectl apply -k <overlay> -l 'example.io/apply-stage!=plugins' で Gateway の側を先に当て、プラグインは
# DataPlane が Ready になってから当てる（AWS 版の setup スクリプトの phase6_gateway_apply / apply-kong.sh）。ラベルが落ちた
# プラグインは 1 段目で Gateway と同時に入り（injection-protection が Konnect のライセンス受領前に届く）、
# プラグイン以外に付くと Gateway の側が 1 段目から外れる。どちらも apply は成功して気づけない。
# ラベルは各マニフェストに直接書く（Component の labels: は overlay 全体に付いてしまう）。
# 引数: 描画結果 / 表示用の名前
assert_plugin_stage_label() {
  FILE="$1"; LABEL="$2"
  # 1 オブジェクトごとに「P kind/name」（プラグイン）と「S kind/name」（ラベルあり）を出す。
  awk '
    function flush() {
      if (name != "") {
        if (kind == "KongPlugin" || kind == "KongClusterPlugin") print "P " kind "/" name
        if (staged) print "S " kind "/" name
      }
      kind = ""; name = ""; staged = 0; in_meta = 0; in_labels = 0
    }
    /^---/ { flush(); next }
    /^kind:[[:space:]]/ { kind = $2; next }
    /^metadata:[[:space:]]*$/ { in_meta = 1; in_labels = 0; next }
    in_meta && /^[A-Za-z]/ { in_meta = 0; in_labels = 0 }
    in_meta && /^  labels:[[:space:]]*$/ { in_labels = 1; next }
    in_meta && /^  [A-Za-z]/ { in_labels = 0 }
    in_meta && /^  name:[[:space:]]/ { name = $2 }
    in_meta && in_labels && /^    example\.io\/apply-stage:[[:space:]]*"?plugins"?[[:space:]]*$/ { staged = 1 }
    END { flush() }
  ' "${FILE}" | sort > "${WORK_DIR}/stage-rows"
  sed -n 's/^P //p' "${WORK_DIR}/stage-rows" > "${WORK_DIR}/stage-plugins"
  sed -n 's/^S //p' "${WORK_DIR}/stage-rows" > "${WORK_DIR}/stage-labeled"
  if [ ! -s "${WORK_DIR}/stage-plugins" ]; then
    echo "ERROR: ${LABEL} の描画結果からプラグインを 1 つも取り出せません（段階ラベルを検査できません）" >&2
    exit 1
  fi
  if ! diff "${WORK_DIR}/stage-plugins" "${WORK_DIR}/stage-labeled" >/dev/null; then
    echo "ERROR: ${LABEL} の描画結果で、プラグインと example.io/apply-stage: plugins のラベルを持つオブジェクトが一致しません" >&2
    echo "（プラグインにラベルが無いと初回の適用で Gateway と同時に入り、プラグイン以外に付くと 1 段目から外れる。各マニフェストの metadata.labels を確認）" >&2
    echo "--- プラグイン ---" >&2
    cat "${WORK_DIR}/stage-plugins" >&2
    echo "--- ラベルあり ---" >&2
    cat "${WORK_DIR}/stage-labeled" >&2
    exit 1
  fi
  return 0
}

# openid-connect の issuer のレルム名は components/plugins-enterprise では仮の値（__KEYCLOAK_REALM__）で、
# overlay の patch が置き換える。patch が当たらなくても kustomize は落ちない（target: を書かない形式は
# 未マッチで落ちるが、仮の値を残したまま描画する書き方もできる）。置き換わった値まで見る。
# 引数: 描画結果 / 期待する issuer / 表示用の名前
assert_oidc_issuer() {
  FILE="$1"; EXPECTED_ISSUER="$2"; LABEL="$3"
  assert_rendered_lacks "${FILE}" '__KEYCLOAK_REALM__' '\$\{[A-Z_]+\}'
  got=$(grep -E -- '^  issuer:[[:space:]]' "${FILE}" | sed -e 's/^  issuer:[[:space:]]*//' -e 's/[[:space:]]*$//')
  if [ "${got}" != "${EXPECTED_ISSUER}" ]; then
    echo "ERROR: ${LABEL} の openid-connect の issuer が '${got}' です（期待値: '${EXPECTED_ISSUER}'。0 件・2 件以上・別の値のいずれか）" >&2
    exit 1
  fi
  return 0
}

# Terraform 側のレルム名（terraform/environments/<cloud>/test/kubernetes/main.tf の local.keycloak_realm）を
# 取り出す。issuer の期待値をこの検査に手で書くと、Terraform だけ変えても検査は通ったままになる。
# 0 件・2 件以上・値が取れないときは落とす（取れなかった「空」を期待値にして合格に化けさせない）。
# TF_ENVS_DIR は変異テストが差し替える（既定はリポジトリルートからの相対パス）。
tf_keycloak_realm() {
  tf_file="${TF_ENVS_DIR:-terraform/environments}/$1/test/kubernetes/main.tf"
  if [ ! -f "${tf_file}" ]; then
    echo "ERROR: ${tf_file} がありません（リポジトリルートから実行してください。レルム名の一次情報）" >&2
    exit 1
  fi
  lines=$(grep -E -- '^[[:space:]]*keycloak_realm[[:space:]]*=' "${tf_file}" || true)
  if [ "$(printf '%s\n' "${lines}" | grep -c .)" -ne 1 ]; then
    echo "ERROR: ${tf_file} の keycloak_realm の定義が 1 件ではありません（0 件・2 件以上のいずれか）" >&2
    exit 1
  fi
  realm=$(printf '%s\n' "${lines}" | sed -n 's/^[^"]*"\([A-Za-z0-9_-][A-Za-z0-9_-]*\)".*$/\1/p')
  if [ -z "${realm}" ]; then
    echo "ERROR: ${tf_file} の keycloak_realm からレルム名を取り出せません（\"値\" のリテラルで書くこと）" >&2
    exit 1
  fi
  printf '%s\n' "${realm}"
}

# overlay は列挙せず overlays/*/ を走査する。クラウドを増やしたときに検査対象への
# 追加を忘れても自動で含まれ、かつクラウド固有の検査が未定義なら下の case が落とす。
found_overlay=0
for dir in "${OVERLAYS_DIR}"/*/; do
  # overlays/ が空のとき glob は展開されずリテラルのまま残る。その場合だけ読み飛ばし、
  # 下の found_overlay=0 で落とす。
  [ -d "${dir}" ] || continue
  # kustomization.yaml が無いディレクトリを「overlay ではない」と見なして読み飛ばすと、
  # 既存 overlay の kustomization.yaml が消えたときに検査対象から静かに外れる。
  if [ ! -f "${dir}kustomization.yaml" ]; then
    echo "ERROR: ${dir} に kustomization.yaml がありません（overlay として検査できません）" >&2
    exit 1
  fi
  found_overlay=$((found_overlay + 1))
  cloud=$(basename "${dir}")
  rendered="${WORK_DIR}/kong-${cloud}.rendered.yaml"
  kubectl kustomize "${dir}" > "${rendered}"

  # base 由来（3クラウド共通。落ちても apply はエラーにならず、疎通が切れて初めて気づく）
  assert_rendered_has "${rendered}" \
    'KONG_ADMIN_LISTEN' \
    'KONG_PROXY_ACCESS_LOG' \
    'example\.io/kong-gateway' \
    '^kind: GatewayClass$' \
    '^[[:space:]]+externalTrafficPolicy: Local$' \
    '^[[:space:]]+app\.kubernetes\.io/component: dataplane$'
  # 名前があるだけでは足りない。値が off でなくなると nginx のテキストログと file-log の JSON が
  # 二重に出る。name の次の行の value が "off" であることまで見る。
  if ! grep -A1 -E -- 'name: KONG_PROXY_ACCESS_LOG$' "${rendered}" | grep -q -E -- 'value: "?off"?$'; then
    echo "ERROR: ${rendered} の KONG_PROXY_ACCESS_LOG の値が off ではありません（アクセスログが二重に出ます）" >&2
    exit 1
  fi
  # konnect-auth.yaml（components/konnect）由来。旧 apply -f 時代はファイルが集合から
  # 抜けると kubectl が即エラーだった（fail-fast）。apply -k に入れたことで抜けても
  # apply 自体は成功し、300 秒の wait タイムアウトで初めて気づく形になったため、
  # ここで抜けを検出する。
  assert_rendered_has "${rendered}" \
    '^kind: KonnectAPIAuthConfiguration$' \
    '^kind: ExternalSecret$'
  # listener の hostname は未指定でなければならない（KGO 2.2.0 が HostnameConflict と
  # 誤判定して Accepted=False になる）。base に書き足されたらここで落とす。
  assert_rendered_lacks "${rendered}" '^[[:space:]]+hostname:'
  # 上の grep は「1件でもあれば合格」なので、GatewayConfiguration が2件になると
  # patch の当たらなかった側が annotation 無しで描画されても素通りする（実測）。
  # patch は1件に当てる前提なので、その前提自体を検査する。
  gwconf_count=$(grep -c '^kind: GatewayConfiguration$' "${rendered}" || true)
  if [ "${gwconf_count}" != "1" ]; then
    echo "ERROR: ${cloud} overlay の描画結果の GatewayConfiguration が ${gwconf_count} 件です（1件を前提に patch を当てています）" >&2
    exit 1
  fi

  # CR が居るのに名前を取り出せないのは patch が落ちた状態。合格にしない。
  cp_name=""
  if grep -q -- '^kind: KonnectGatewayControlPlane$' "${rendered}"; then
    cp_name=$(konnect_cp_name "${rendered}")
    if [ -z "${cp_name}" ]; then
      echo "ERROR: ${cloud} overlay の KonnectGatewayControlPlane に spec.createControlPlaneRequest.name がありません（overlays/${cloud}/control-plane-patch.yaml が当たっていません）" >&2
      exit 1
    fi
    # k8s 側のオブジェクト名は KonnectGatewayControlPlane・KonnectExtension の
    # konnectNamespacedRef・apply-kong.sh の wait 先の3箇所に独立に書かれている。
    # 食い違っても apply -k は成功し、Gateway の wait がタイムアウトするだけなので、
    # 症状から名前の不一致に辿り着くまでが遠い。描画結果の中で閉じる2箇所をここで見る。
    cp_object_name=$(konnect_cp_object_name "${rendered}")
    ext_cp_ref=$(konnect_extension_cp_ref "${rendered}")
    if [ -z "${cp_object_name}" ] || [ -z "${ext_cp_ref}" ]; then
      echo "ERROR: ${cloud} overlay の描画結果から Control Plane のオブジェクト名を取り出せません（KonnectGatewayControlPlane の metadata.name='${cp_object_name}' / KonnectExtension の konnectNamespacedRef.name='${ext_cp_ref}'）" >&2
      exit 1
    fi
    if [ "${cp_object_name}" != "${ext_cp_ref}" ]; then
      echo "ERROR: ${cloud} overlay の KonnectExtension が存在しない Control Plane '${ext_cp_ref}' を参照しています（KonnectGatewayControlPlane の名前は '${cp_object_name}'）" >&2
      exit 1
    fi
  fi

  # クラウド固有（overlay の patch が当たらないと消える）。
  # 新しい overlay を足したらここに検査を書くまで CI が通らない。
  case "${cloud}" in
    aws)
      # '^  extensions:$' は kustomize 出力の 2 スペースインデントを前提にしている。
      # 出力形式が変わってパターンが当たらなくなった場合は ERROR 側に倒れる。
      assert_rendered_has "${rendered}" \
        'aws-load-balancer-type: nlb' \
        'aws-load-balancer-scheme: internet-facing' \
        'aws-load-balancer-cross-zone-load-balancing-enabled: "?true"?$' \
        '^  extensions:$' \
        '^kind: KonnectExtension$' \
        '^kind: KonnectGatewayControlPlane$'
      # 期待値を固定する。緩めると GCP の名前が入っていても通る。
      if [ "${cp_name}" != "my-infra-test" ]; then
        echo "ERROR: aws overlay の Konnect Control Plane 名が '${cp_name}' です（期待値: my-infra-test）" >&2
        exit 1
      fi
      # ALB を置くパブリックサブネットの CIDR（AWS test の infra 層の public_subnet_cidrs）。
      # 値の一致は scripts/check-kong-trusted-ips.sh が infra 層と突き合わせる。ここでは描画に残っていることを見る。
      assert_edge_env "${rendered}" "10.1.1.0/24,10.1.2.0/24" "aws overlay"
      # AWS test には metrics-server が無く、HPA が指標を読めない。base や aws overlay に
      # scaling.horizontal が入ると、HPA は <unknown> のまま何もせず、緑のまま残る。
      # インデントは固定しない。出力形式が変わっても「無い＝合格」に化けないように。
      assert_rendered_lacks "${rendered}" '^[[:space:]]+horizontal:$'
      # プラグイン（以前は phase6_plugins が apply -f していた）。opentelemetry は Alloy が居る前提で
      # AWS・GCP とも読み込む（components/plugins-otel）。
      assert_plugin_set "${rendered}" "KongPlugin/basic-auth KongPlugin/key-auth KongPlugin/openid-connect KongClusterPlugin/bot-detection KongClusterPlugin/correlation-id KongClusterPlugin/file-log KongClusterPlugin/injection-protection KongClusterPlugin/prometheus KongClusterPlugin/rate-limiting KongClusterPlugin/request-size-limiting KongClusterPlugin/response-transformer KongClusterPlugin/opentelemetry" "aws overlay"
      assert_plugin_stage_label "${rendered}" "aws overlay"
      realm=$(tf_keycloak_realm aws) || exit 1
      assert_oidc_issuer "${rendered}" "http://keycloak-keycloakx-http.auth.svc.cluster.local:80/realms/${realm}" "aws overlay"
      ;;
    gcp)
      # cloud.google.com/l4-rbs は Service 作成時にしか効かない。消えたまま apply すると
      # target pool ベースで作られ、気づいた時点で Gateway ごと作り直しになる。
      # kustomize は描画時にクォートを外すので値の側を "?enabled"? で受ける。
      assert_rendered_has "${rendered}" \
        'cloud\.google\.com/l4-rbs: "?enabled"?$'
      # 第2段（Konnect 接続）。C-2（Vault + ClusterSecretStore）が完了済みのため
      # components/konnect を読み込む前提で検査する。欠けると DataPlane が1台も立たない。
      assert_rendered_has "${rendered}" \
        '^  extensions:$' \
        '^kind: KonnectExtension$' \
        '^kind: KonnectGatewayControlPlane$'
      # 期待値を固定する。緩めると AWS の名前が入っていても通る（同じ Control Plane への相乗り）。
      if [ "${cp_name}" != "my-infra-gcp-test" ]; then
        echo "ERROR: gcp overlay の Konnect Control Plane 名が '${cp_name}' です（期待値: my-infra-gcp-test）" >&2
        exit 1
      fi
      # Google のプロキシの範囲だけ。LB の静的 IP は LB ができる段 2 で apply-kong.sh が足す。
      assert_edge_env "${rendered}" "35.191.0.0/16,130.211.0.0/22" "gcp overlay"
      assert_plugin_stage_label "${rendered}" "gcp overlay"
      # HPA。patch が当たらなくても kustomize は落ちず、DataPlane は 1 replica のまま
      # 動き続ける（負荷で増えない）。proxy コンテナに限る ContainerResource であることまで見る
      # （Resource にすると将来コンテナが増えたとき分母が崩れる。staging と同じ）。
      # 値も固定する。maxReplicas 2 は「app ノード 1 台に収まり、ノードが増えない」前提、
      # 70% は staging とそろえる閾値。書き換わっても apply は通り、気づく経路が無い。
      # 行ごとの grep では、cpu の指標を残したまま 2 本目（memory など）を足されても通る。
      # HPA は指標ごとの推奨 replica の最大を採るので、memory（base の requests 256Mi に対し、
      # GCP test 実測で約 870Mi）を足すと平常時から maxReplicas に張り付く。ブロック全体を期待値と突き合わせる。
      assert_rendered_has "${rendered}" '^        horizontal:$'
      horizontal_actual=$(horizontal_block "${rendered}")
      horizontal_expected=$(cat <<'YAML'
        horizontal:
          maxReplicas: 2
          metrics:
          - containerResource:
              container: proxy
              name: cpu
              target:
                averageUtilization: 70
                type: Utilization
            type: ContainerResource
          minReplicas: 1
YAML
)
      if [ "${horizontal_actual}" != "${horizontal_expected}" ]; then
        echo "ERROR: gcp overlay の scaling.horizontal が期待値と違います（指標は proxy の cpu 1 本・70%、1〜2 replica）" >&2
        echo "--- 期待値 ---" >&2
        echo "${horizontal_expected}" >&2
        echo "--- 描画結果 ---" >&2
        echo "${horizontal_actual}" >&2
        exit 1
      fi
      # プラグイン。GCP test も monitoring（Alloy）が有効なので opentelemetry を含める。rate-limiting（全ルートに
      # 掛かる上限）は AWS だけ（GCP は読まない。components/plugins-rate-limiting）。AWS の集合との差はこの 1 つだけ。
      assert_plugin_set "${rendered}" "KongPlugin/basic-auth KongPlugin/key-auth KongPlugin/openid-connect KongClusterPlugin/bot-detection KongClusterPlugin/correlation-id KongClusterPlugin/file-log KongClusterPlugin/injection-protection KongClusterPlugin/prometheus KongClusterPlugin/request-size-limiting KongClusterPlugin/response-transformer KongClusterPlugin/opentelemetry" "gcp overlay"
      realm=$(tf_keycloak_realm gcp) || exit 1
      assert_oidc_issuer "${rendered}" "http://keycloak-keycloakx-http.auth.svc.cluster.local:80/realms/${realm}" "gcp overlay"
      ;;
    *)
      echo "ERROR: overlay '${cloud}' のクラウド固有検査が未定義です（${0} の case に追加すること）" >&2
      exit 1
      ;;
  esac
  rm -f "${rendered}"
done

if [ "${found_overlay}" -eq 0 ]; then
  echo "ERROR: ${OVERLAYS_DIR}/ に overlay が1つも見つかりません（パス構成が変わっています）" >&2
  exit 1
fi

# 描画結果を見るだけでは component 内の列挙漏れ（黙って無視される）を拾えない。
# overlay と同じく、機能固有の検査を書くまで新しい component が通らない構造にする。
found_component=0
for dir in "${COMPONENTS_DIR}"/*/; do
  [ -d "${dir}" ] || continue
  if [ ! -f "${dir}kustomization.yaml" ]; then
    echo "ERROR: ${dir} に kustomization.yaml がありません（component として検査できません）" >&2
    exit 1
  fi
  found_component=$((found_component + 1))
  component=$(basename "${dir}")
  case "${component}" in
    konnect)
      # component が Konnect 側の名前を持つと、overlay の patch が落ちても描画は通り、
      # GCP が AWS の Control Plane に相乗りする。描画側の検査では気づけない。
      konnect_cp_decl="${dir}control-plane.yaml"
      if [ ! -r "${konnect_cp_decl}" ]; then
        echo "ERROR: ${konnect_cp_decl} を読めません（Konnect コンポーネントの構成が変わっています）" >&2
        exit 1
      fi
      component_cp_name=$(konnect_cp_name "${konnect_cp_decl}")
      if [ -n "${component_cp_name}" ]; then
        echo "ERROR: ${konnect_cp_decl} が Konnect Control Plane 名 '${component_cp_name}' を持っています（クラウドごとに違う値なので overlays/<cloud>/control-plane-patch.yaml に置くこと。）" >&2
        exit 1
      fi
      ;;
    plugins|plugins-otel|plugins-enterprise|plugins-rate-limiting)
      # ファイル名と metadata.name を揃える（plugins/<名前>.yaml の規約）。
      # 列挙漏れは下の check_resource_drift が、overlay にどれが載るかは overlay 側の assert_plugin_set が見る。
      for f in "${dir}"*.yaml; do
        [ -e "${f}" ] || continue
        case "$(basename "${f}")" in kustomization.yaml) continue ;; esac
        want_name=$(basename "${f}" .yaml)
        if ! grep -q -E -- "^  name: ${want_name}\$" "${f}"; then
          echo "ERROR: ${f} の metadata.name が ${want_name} ではありません（ファイル名と揃えること）" >&2
          exit 1
        fi
      done
      # 仮の値を component が持つこと。レルム名を component に直書きすると、overlay の patch が落ちても
      # 描画は通り、クラウドごとに違いうる値が全 overlay に入る（konnect の Control Plane 名と同じ理由）。
      if [ "${component}" = "plugins-enterprise" ] && ! grep -q -- '__KEYCLOAK_REALM__' "${dir}openid-connect.yaml"; then
        echo "ERROR: ${dir}openid-connect.yaml の issuer に仮の値 __KEYCLOAK_REALM__ がありません（レルム名は overlays/<cloud>/openid-connect-issuer-patch.yaml に置くこと）" >&2
        exit 1
      fi
      ;;
    *)
      echo "ERROR: component '${component}' の機能固有検査が未定義です（${0} の case に追加すること）" >&2
      exit 1
      ;;
  esac
done
if [ "${found_component}" -eq 0 ]; then
  echo "ERROR: ${COMPONENTS_DIR}/ に component が1つも見つかりません（パス構成が変わっています）" >&2
  exit 1
fi

# plugins/ は、Kustomize の外に残った雛形（templates/）だけを置く場所である。
# 以前はここに置けばグロブで適用されたため、同じ癖でここにマニフェストを置くと、描画にも適用にも現れず
# 黙って無視される。templates/ 以外にファイルがあれば落とす（置き場は components/plugins*/）。
PLUGINS_DIR="${KONG_DIR}/plugins"
if [ -d "${PLUGINS_DIR}" ]; then
  stray_files=$(find "${PLUGINS_DIR}" -type f ! -path "${PLUGINS_DIR}/templates/*" | sort)
  if [ -n "${stray_files}" ]; then
    echo "ERROR: ${PLUGINS_DIR}/ に templates/ 以外のファイルがあります（適用されません。components/plugins* に置いて kustomization.yaml に列挙すること）" >&2
    echo "${stray_files}" >&2
    exit 1
  fi
fi

check_resource_drift "${BASE_DIR}"
for dir in "${COMPONENTS_DIR}"/*/; do
  [ -d "${dir}" ] || continue
  check_resource_drift "${dir%/}"
done
for dir in "${OVERLAYS_DIR}"/*/; do
  [ -d "${dir}" ] || continue
  check_resource_drift "${dir%/}"
done

echo "OK: ${KONG_DIR} の描画結果検査とドリフト検査を ${found_overlay} overlay / ${found_component} component で通過"
