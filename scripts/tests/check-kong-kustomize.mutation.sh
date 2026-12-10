#!/usr/bin/env sh
# scripts/check-kong-kustomize.sh のガードをわざと 1 つずつ壊し、
# 検査が ERROR で落ちるかを確かめる（負のテスト）。
#
# 使い方: sh scripts/tests/check-kong-kustomize.mutation.sh
#
# 検査は「通るように書く」ことができてしまうため、正常系が通ることだけでは
# 何かを見ている保証にならない。壊したのに通った箇所（MISS）は、その検査が
# 何も見ていないということ。
#
# 実ファイルは書き換えない。kubernetes/test/kong を一時ディレクトリに複製し、
# 複製側を壊して scripts/check-kong-kustomize.sh に引数で渡す。
# 変異が空振りしたまま「検出できた」と誤報しないよう、複製が pristine と
# 実際に差分を持つことを確認してから判定する。
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "${HERE}/../.." && pwd)
SUT="${REPO_ROOT}/scripts/check-kong-kustomize.sh"
SRC="${REPO_ROOT}/kubernetes/test/kong"

# 変異の総数を固定する。壊し方が陳腐化して適用されなくなっても
# 「検知 0 / 見逃し 0」で緑になることを防ぐ。
EXPECTED_MUTATIONS=71

for p in "${SUT}" "${SRC}"; do
  if [ ! -e "${p}" ]; then
    echo "ERROR: ${p} がありません（リポジトリルートから実行してください）" >&2
    exit 1
  fi
done
if ! command -v kubectl >/dev/null 2>&1; then
  echo "ERROR: kubectl が見つかりません（kubectl kustomize で描画するため必要です）" >&2
  exit 1
fi

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
trap 'rm -rf "${WORK}"; exit 1' HUP INT TERM

PRISTINE="${WORK}/pristine"
cp -R "${SRC}" "${PRISTINE}"

# sed -i は GNU と BSD で書式が違うため使わない
edit() { f="$1"; shift; sed "$@" "${f}" > "${f}.new" && mv "${f}.new" "${f}"; }
insert_after() {
  f="$1"; pat="$2"; text="$3"
  awk -v pat="${pat}" -v text="${text}" \
    '{ print } $0 ~ pat { print text }' "${f}" > "${f}.new" && mv "${f}.new" "${f}"
}

caught=0
missed=0
T=""

# 変異前に呼ぶ。壊す対象を pristine から作り直す
reset_tree() {
  rm -rf "${WORK}/tree"
  cp -R "${PRISTINE}" "${WORK}/tree"
  T="${WORK}/tree"
  unset TF_ENVS_DIR
}

# 陽性対照: 壊していないツリーは通らなければならない。
# ここが落ちるならハーネス側が壊れており、以降の MISS/OK 判定は信用できない。
reset_tree
if ! baseline=$(sh "${SUT}" "${T}" 2>&1); then
  echo "ERROR: 壊していないツリーで検査が落ちました（ハーネスまたは検査が壊れています）" >&2
  echo "${baseline}" >&2
  exit 1
fi
echo "=== 陽性対照: 壊していないツリーは通過 ==="
echo

# try <名前> <変異を行うシェル関数名>
try() {
  name="$1"; mutate="$2"
  reset_tree
  "${mutate}"
  if diff -r "${PRISTINE}" "${T}" >/dev/null 2>&1; then
    printf 'BUG  %-52s ← 変異がツリーに適用されていない\n' "${name}"
    missed=$((missed + 1))
    return
  fi
  if out=$(sh "${SUT}" "${T}" 2>&1); then
    printf 'MISS %-52s ← 壊したのに検査が通った\n' "${name}"
    echo "${out}" | sed 's/^/       /'
    missed=$((missed + 1))
  else
    # 絶対パスを basename に潰してから切る。mktemp のパスが桁を食うと、
    # どのガードが火を吹いたのかが行に残らず「落ちた」しか分からなくなる。
    printf 'OK   %-52s 検知: %s\n' "${name}" \
      "$(echo "${out}" | grep -E 'ERROR|error' | head -1 | sed 's#/[^ ]*/##g' | cut -c1-110)"
    caught=$((caught + 1))
  fi
}

m01() { edit "${T}/base/gateway-configuration.yaml" \
  's/^  name: kong-configuration$/  name: kong-configuration-renamed/'; }
m03() { cp "${T}/base/gateway-class.yaml" "${T}/base/unlisted.yaml"; }
m04() { edit "${T}/base/kustomization.yaml" '/^  - gateway\.yaml$/d'; }
m05() {
  # 旧形式（patches[].target:）へ書き戻し、かつ target.name を typo させる。
  # この形式は未マッチでも kustomize が exit 0 のまま patch を捨てる。
  # 対象は末尾ではなく名指しする（末尾追記だと patch を1つ足しただけで
  # 壊す対象が黙って移り、検出力が落ちたことに誰も気づけない）。
  insert_after "${T}/overlays/gcp/kustomization.yaml" \
    '^  - path: gateway-configuration-ingress-patch\.yaml$' \
    '    target:\n      group: gateway-operator.konghq.com\n      version: v2beta1\n      kind: GatewayConfiguration\n      name: kong-configuratio'
}
m06() { insert_after "${T}/base/gateway.yaml" '^    - name: http$' '      hostname: kong.example.com'; }
m08() {
  # spec.extensions は components/konnect の patch が入れる
  awk '
    /^  extensions:$/ { skip = 1; next }
    skip && /^  [A-Za-z]/ { skip = 0 }
    skip { next }
    { print }
  ' "${T}/components/konnect/gateway-configuration-extensions-patch.yaml" > "${T}/x" \
    && mv "${T}/x" "${T}/components/konnect/gateway-configuration-extensions-patch.yaml"
}
m09() {
  edit_src="${T}/base/gateway-configuration.yaml"
  sed 's/^  name: kong-configuration$/  name: kong-configuration-2/' "${edit_src}" \
    > "${T}/base/gateway-configuration-2.yaml"
  insert_after "${T}/base/kustomization.yaml" '^  - gateway-configuration\.yaml$' \
    '  - gateway-configuration-2.yaml'
}
m10() { edit "${T}/base/gateway-configuration.yaml" \
  -e '/^              env:$/d' -e '/KONG_ADMIN_LISTEN/d' -e '/0\.0\.0\.0:8444 ssl/d'; }
m53() { edit "${T}/base/gateway-configuration.yaml" -e '/KONG_PROXY_ACCESS_LOG/,+1d'; }
m54() { edit "${T}/base/gateway-configuration.yaml" '/KONG_PROXY_ACCESS_LOG/{n;s|"off"|"/dev/stdout"|;}'; }
m11() { edit "${T}/base/gateway.yaml" 's|example\.io/kong-gateway|example.io/kong-gw|'; }
m12() { edit "${T}/components/konnect/kustomization.yaml" '/^  - konnect-extension\.yaml$/d'; }
m13() { rm -f "${T}/base/gateway-class.yaml"; }
m15() {
  # 検査を書いていないクラウドを足す。aws / gcp は case に節があるので、
  # 「未定義なら落ちる」を確かめるにはどちらでもない名前を使う必要がある。
  mkdir -p "${T}/overlays/azure"
  cat > "${T}/overlays/azure/kustomization.yaml" <<'AZURE'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization

resources:
  - ../../base
AZURE
}
m16() { rm -f "${T}/overlays/gcp/kustomization.yaml"; }
m17() { mv "${T}/overlays" "${T}/overlays-renamed"; }
m18() { cp "${T}/overlays/gcp/gateway-configuration-ingress-patch.yaml" "${T}/overlays/gcp/unlisted.yaml"; }
m19() {
  # overlay が1つでも残ると found_overlay=0 に到達しないため、全部消す
  rm -rf "${T}"/overlays/*/
}
m20() { cp "${T}/base/gateway-class.yaml" "${T}/base/unlisted.yml"; }
m21() { edit "${T}/overlays/gcp/gateway-configuration-ingress-patch.yaml" '/l4-rbs/d'; }
m22() { edit "${T}/overlays/gcp/gateway-configuration-ingress-patch.yaml" \
  's|^  name: kong-configuration$|  name: kong-configuratio|'; }
m23() {
  # gcp overlay が components: の参照を外す。Konnect 系がまるごと描画から消える
  # （aws の m26 と同じ壊し方の gcp 版）。
  edit "${T}/overlays/gcp/kustomization.yaml" '/^  - \.\.\/\.\.\/components\/konnect$/d'
}
m24() {
  # gcp overlay の patches から control-plane-patch.yaml を外す。CR は component 経由で
  # 残るが Konnect 側の名前が当たらず、事前チェックの cp_name 抽出が空になる
  # （aws の m27 と同じ壊し方の gcp 版）。
  edit "${T}/overlays/gcp/kustomization.yaml" '/^  - path: control-plane-patch\.yaml$/d'
}
m25() { cp "${T}/components/konnect/konnect-extension.yaml" "${T}/components/konnect/unlisted.yaml"; }
m29() {
  # 選択肢 B（component 側に AWS の名前を残す）へ逆戻りさせる。
  # 描画結果は変わらないので、宣言そのものを見る検査でしか気づけない
  insert_after "${T}/components/konnect/control-plane.yaml" \
    '^    cluster_type: CLUSTER_TYPE_K8S_INGRESS_CONTROLLER$' '    name: my-infra-test'
}
m30() {
  # 固有検査を書いていない component を足す。konnect は case に節があるので別名を使う。
  mkdir -p "${T}/components/untested-feature"
  cat > "${T}/components/untested-feature/kustomization.yaml" <<'COMPONENT'
apiVersion: kustomize.config.k8s.io/v1alpha1
kind: Component
COMPONENT
}
m31() { mv "${T}/base" "${T}/base-renamed"; }
m32() { mv "${T}/components" "${T}/components-renamed"; }
m33() {
  # component が1つでも残ると found_component=0 に到達しないため、全部消す。
  # 現構成では components: を読む overlay があるので kustomize が先に落ちる。
  # found_component=0 は「どの overlay も component を読まない」構成のための後詰め。
  rm -rf "${T}"/components/*/
}
m34() {
  # control-plane を apply -f 時代へ戻す（component の resources と gcp の patch から外し、
  # ファイルごと消す）。描画から KonnectGatewayControlPlane が消えることを検知できないと、
  # 「apply -k に吸収した」という前提が黙って崩れる。
  rm -f "${T}/components/konnect/control-plane.yaml" \
        "${T}/overlays/gcp/control-plane-patch.yaml"
  edit "${T}/components/konnect/kustomization.yaml" '/^  - control-plane\.yaml$/d'
  edit "${T}/overlays/gcp/kustomization.yaml" '/^  - path: control-plane-patch\.yaml$/d'
}
m35() {
  # gcp overlay の Konnect Control Plane 名を patch から削る。CR 自体は component 経由で
  # 残るが spec.createControlPlaneRequest.name が空になり、期待値との一致検査
  # （aws の m28 と同じ壊し方の gcp 版）が落ちる。
  edit "${T}/overlays/gcp/control-plane-patch.yaml" '/^    name: my-infra-gcp-test$/d'
}
m36() {
  # KonnectExtension の参照先だけを改名する。KonnectGatewayControlPlane は残るので
  # 描画も apply も成功し、DataPlane が Konnect に繋がらないことに気づくのは
  # Gateway の wait がタイムアウトしたとき。描画の中で閉じている参照なので静的に見る。
  edit "${T}/components/konnect/konnect-extension.yaml" \
    's/^          name: my-infra-test-control-plane$/          name: my-infra-test-control-plane-renamed/'
}
m37() {
  # 参照の抽出が書式変更で 0 件になったときに「空 == 空」で合格しないこと。
  # konnectNamespacedRef を1段浅くすると抽出は当たらなくなる。
  edit "${T}/components/konnect/konnect-extension.yaml" \
    's/^        konnectNamespacedRef:$/        konnectNamespacedRefRenamed:/'
}
m38() {
  # konnect-auth.yaml を kustomize の集合から外す（旧 apply -f 時代は
  # ファイル不在で kubectl が即エラーだったが、apply -k では抜けても
  # 描画とスキーマ検証は成功し、wait のタイムアウトでしか気づけない）。
  rm -f "${T}/components/konnect/konnect-auth.yaml"
  edit "${T}/components/konnect/kustomization.yaml" '/^  - konnect-auth\.yaml$/d'
}
m39() {
  # 消えても apply は通り、送信元 IP が SNAT で化けて ip-restriction だけが効かなくなる。
  edit "${T}/base/gateway-configuration.yaml" '/^          externalTrafficPolicy: Local$/d'
}
m40() {
  # base は Local のまま、overlay が Cluster に上書きする（描画結果で見ないと気づけない）。
  insert_after "${T}/overlays/gcp/gateway-configuration-ingress-patch.yaml" \
    '^        ingress:$' '          externalTrafficPolicy: Cluster'
}
m41() {
  # patches から HPA の patch を外す。ファイルは残るので drift 検査とは別に、描画結果で気づく必要がある
  # （外れても DataPlane は動き続け、負荷で増えないことにしか気づけない）。
  edit "${T}/overlays/gcp/kustomization.yaml" '/^  - path: gateway-configuration-hpa-patch\.yaml$/d'
}
m42() {
  # 指標を Pod 全体の Resource に書き換える（コンテナが増えたとき分母が崩れる）。
  edit "${T}/overlays/gcp/gateway-configuration-hpa-patch.yaml" \
    -e 's/^            - type: ContainerResource$/            - type: Resource/' \
    -e '/^              containerResource:$/s/containerResource/resource/' \
    -e '/^                container: proxy$/d'
}
m44() {
  # patch の metadata.name が typo で、GatewayConfiguration に当たらない。
  edit "${T}/overlays/gcp/gateway-configuration-hpa-patch.yaml" \
    's/^  name: kong-configuration$/  name: kong-configuration-typo/'
}
m45() {
  # maxReplicas を上げる（app ノード 1 台に収まる前提が崩れても apply は通る）。
  edit "${T}/overlays/gcp/gateway-configuration-hpa-patch.yaml" \
    's/^          maxReplicas: 2$/          maxReplicas: 3/'
}
m46() {
  # 閾値を staging（70%）からずらす。
  edit "${T}/overlays/gcp/gateway-configuration-hpa-patch.yaml" \
    's/^                  averageUtilization: 70$/                  averageUtilization: 80/'
}
m47() {
  # minReplicas を上げる（平常時から 2 replica になる）。
  edit "${T}/overlays/gcp/gateway-configuration-hpa-patch.yaml" \
    's/^          minReplicas: 1$/          minReplicas: 2/'
}
m48() {
  # cpu の指標を残したまま memory の Resource 指標を足す（HPA は指標ごとの最大を採るので、
  # requests を大きく超えて使う memory で平常時から maxReplicas に張り付く）。
  cat >> "${T}/overlays/gcp/gateway-configuration-hpa-patch.yaml" <<'YAML'
            - type: Resource
              resource:
                name: memory
                target:
                  type: Utilization
                  averageUtilization: 80
YAML
}
m49() {
  # cpu を 80% にし、memory を 70% で足す（行ごとの grep では averageUtilization: 70 が残って通る）。
  edit "${T}/overlays/gcp/gateway-configuration-hpa-patch.yaml" \
    's/^                  averageUtilization: 70$/                  averageUtilization: 80/'
  cat >> "${T}/overlays/gcp/gateway-configuration-hpa-patch.yaml" <<'YAML'
            - type: Resource
              resource:
                name: memory
                target:
                  type: Utilization
                  averageUtilization: 70
YAML
}
m51() {
  # l4-rbs の値を enabled 以外にする（行末を閉じないと enabled-xxx も通る）。
  edit "${T}/overlays/gcp/gateway-configuration-ingress-patch.yaml" \
    's/l4-rbs: "enabled"$/l4-rbs: "enabled-typo"/'
}
m50() {
  # 2 本目も proxy の ContainerResource（memory）にする（種別では区別できない足し方）。
  cat >> "${T}/overlays/gcp/gateway-configuration-hpa-patch.yaml" <<'YAML'
            - type: ContainerResource
              containerResource:
                name: memory
                container: proxy
                target:
                  type: Utilization
                  averageUtilization: 70
YAML
}

echo "=== わざと壊して、検査が気づくかを見る ==="
echo

# --- 入口 L7 化の下準備: 送信元 IP の設定 -------------------------------------------------
m55() {
  # overlay の patches から trusted_ips の patch を外す（ファイルは残るのでドリフト検査も外す）
  rm -f "${T}/overlays/gcp/gateway-configuration-trusted-ips-patch.yaml"
  awk '
    /^  - path: gateway-configuration-trusted-ips-patch\.yaml$/ { skip = 1; next }
    skip && /^    / { next }
    { skip = 0; print }
  ' "${T}/overlays/gcp/kustomization.yaml" > "${T}/x" && mv "${T}/x" "${T}/overlays/gcp/kustomization.yaml"
}
m57() { edit "${T}/overlays/gcp/gateway-configuration-trusted-ips-patch.yaml" \
  's|35\.191\.0\.0/16,130\.211\.0\.0/22|35.191.0.0/16|'; }
m58() { edit "${T}/base/gateway-configuration.yaml" \
  -e '/name: KONG_REAL_IP_RECURSIVE/,+1d'; }
m59() { edit "${T}/base/gateway-configuration.yaml" 's/"3610s"/"75s"/'; }
m62() { edit "${T}/base/gateway-configuration.yaml" 's/"X-Forwarded-For"/"X-Real-IP"/'; }
m60() { edit "${T}/base/gateway-configuration.yaml" '/app\.kubernetes\.io\/component: dataplane/d'; }

# --- プラグインを components に載せた---------------------------------------------------
m63() {
  # metadata.name も unlisted にそろえる（そろえないと名前の一致の検査が先に落ち、ドリフト検査を見られない）
  sed 's/^  name: key-auth$/  name: unlisted/' "${T}/components/plugins/key-auth.yaml" > "${T}/components/plugins/unlisted.yaml"
}
m64() {
  # 列挙から外し、ファイルは残す。「置けば当たる・消せば外れる」をやめた意味が崩れていないこと。
  edit "${T}/components/plugins/kustomization.yaml" '/^  - key-auth\.yaml$/d'
}
m65() {
  # 旧 plugins/ 直下に置く（以前はグロブで適用された。今は黙って無視される）
  cp "${T}/components/plugins/key-auth.yaml" "${T}/plugins/new-plugin.yaml"
}
m66() {
  mkdir -p "${T}/plugins/enterprise"
  cp "${T}/components/plugins-enterprise/openid-connect.yaml" "${T}/plugins/enterprise/openid-connect.yaml"
}
m67() { edit "${T}/overlays/gcp/kustomization.yaml" '/^  - \.\.\/\.\.\/components\/plugins-otel$/d'; }
m69() { edit "${T}/overlays/gcp/kustomization.yaml" '/^  - \.\.\/\.\.\/components\/plugins-enterprise$/d'; }
m70() { edit "${T}/overlays/gcp/kustomization.yaml" '/^  - \.\.\/\.\.\/components\/plugins$/d'; }
m71() {
  # patch を外す（ファイルごと消してドリフト検査とは別に、仮の値が残ったまま描画されることを見る）
  rm -f "${T}/overlays/gcp/openid-connect-issuer-patch.yaml"
  edit "${T}/overlays/gcp/kustomization.yaml" '/^  - path: openid-connect-issuer-patch\.yaml$/d'
}
m72() { edit "${T}/overlays/gcp/openid-connect-issuer-patch.yaml" 's|/realms/infra-test$|/realms/infra-prod|'; }
m73() {
  # レルム名を component に直書きする（patch は残るので描画は変わらない）
  edit "${T}/components/plugins-enterprise/openid-connect.yaml" 's|__KEYCLOAK_REALM__|infra-test|'
}
m74() { edit "${T}/components/plugins/correlation-id.yaml" 's/^  name: correlation-id$/  name: correlation-id-renamed/'; }
m75() {
  # kind だけが違う同名プラグイン（KongClusterPlugin → KongPlugin）。名前だけ見る検査では通る
  edit "${T}/components/plugins/prometheus.yaml" 's/^kind: KongClusterPlugin$/kind: KongPlugin/'
}

m80() {
  # injection-protection の段階ラベルを消す（初回の適用で Gateway と同時に入る）
  edit "${T}/components/plugins/injection-protection.yaml" '/^    example\.io\/apply-stage: plugins$/d'
}
m81() {
  # プラグイン以外（base の Gateway）に段階ラベルを付ける（初回の 1 段目から外れる）
  edit "${T}/base/gateway.yaml" 's|^metadata:$|metadata:\
  labels:\
    example.io/apply-stage: plugins|'
}
m82() { edit "${T}/overlays/gcp/kustomization.yaml" 's|^  - \.\./\.\./components/plugins-otel$|  - ../../components/plugins-otel\
  - ../../components/plugins-rate-limiting|'; }
m84() {
  # ラベルの値の typo（plugins → plugin）。-l 'example.io/apply-stage!=plugins' に当たらず 1 段目に入る
  edit "${T}/components/plugins-otel/opentelemetry.yaml" 's/^    example\.io\/apply-stage: plugins$/    example.io\/apply-stage: plugin/'
}
m85() {
  # openid-connect（plugins-enterprise）の段階ラベルを消す
  edit "${T}/components/plugins-enterprise/openid-connect.yaml" '/^    example\.io\/apply-stage: plugins$/d'
}

try "01 base の GatewayConfiguration を改名"            m01
try "03 base に kustomization 未列挙の YAML を置く"      m03
try "04 base の kustomization から gateway.yaml を削る"  m04
try "05 旧形式(target:)へ書き戻し + target.name typo"    m05
try "06 base の listener に hostname を書き足す"         m06
try "08 overlay の spec.extensions を削除"               m08
try "09 GatewayConfiguration が2件になる"                m09
try "10 base の KONG_ADMIN_LISTEN を削除"                m10
try "11 base の allowedRoutes セレクタを改名"            m11
try "12 component の resources から KonnectExtension を外す" m12
try "13 base/gateway-class.yaml を削除"                  m13
try "15 検査未定義の overlays/azure を追加"              m15
try "16 overlay の kustomization.yaml を削除"            m16
try "17 overlays/ をリネーム"                            m17
try "18 overlay に kustomization 未列挙の YAML を置く"   m18
try "19 overlays/ から overlay を全部消す"               m19
try "20 base に未列挙の .yml（拡張子違い）を置く"        m20
try "21 gcp overlay の l4-rbs annotation を削除"          m21
try "22 gcp overlay patch の metadata.name を typo"       m22
try "23 gcp overlay から components: の参照を外す"        m23
try "24 gcp overlay の patches から control-plane を外す" m24
try "25 component に kustomization 未列挙の YAML を置く"  m25
try "29 component に Konnect Control Plane 名を書き戻す"  m29
try "30 検査未定義の components/untested-feature を追加" m30
try "31 base/ をリネーム"                                 m31
try "32 components/ をリネーム"                          m32
try "33 components/ から component を全部消す"           m33
try "34 control-plane を kustomize の集合から外す"       m34
try "35 gcp の Konnect Control Plane 名を patch から削る"  m35
try "36 KonnectExtension の参照先だけを改名"              m36
try "37 konnectNamespacedRef を改名して抽出を空にする"    m37
try "38 konnect-auth.yaml を kustomize の集合から外す"    m38
try "39 base の externalTrafficPolicy: Local を削除"      m39
try "40 gcp overlay が externalTrafficPolicy を Cluster に上書き" m40
try "41 gcp overlay の patches から HPA を外す"           m41
try "42 gcp の HPA の指標を Resource に書き換える"        m42
try "44 gcp の HPA patch の metadata.name を typo"        m44
try "45 gcp の HPA の maxReplicas を 3 にする"            m45
try "46 gcp の HPA の閾値を 80% にする"                  m46
try "47 gcp の HPA の minReplicas を 2 にする"            m47
try "48 gcp の HPA に memory の Resource 指標を足す"    m48
try "49 gcp の HPA を cpu 80% + memory 70% にする"     m49
try "50 gcp の HPA に proxy の memory 指標を足す"       m50
try "51 gcp overlay の l4-rbs の値を enabled-typo にする" m51
try "53 base の KONG_PROXY_ACCESS_LOG を削除"             m53
try "54 base の KONG_PROXY_ACCESS_LOG の値を off 以外にする" m54
try "55 gcp overlay の patches から trusted_ips を外す"       m55
try "57 gcp の trusted_ips から 130.211.0.0/22 を落とす"   m57
try "58 base から KONG_REAL_IP_RECURSIVE を消す"           m58
m76() {
  # Terraform 側のレルム名だけを変える（overlay の patch と検査は触らない）。issuer の期待値が
  # main.tf から読まれていなければ、この変異は通ってしまう
  mkdir -p "${T}/_tf/gcp/test/kubernetes" "${T}/_tf/aws/test/kubernetes"
  cp "${REPO_ROOT}/terraform/environments/aws/test/kubernetes/main.tf" "${T}/_tf/aws/test/kubernetes/main.tf"
  sed 's/^\([[:space:]]*keycloak_realm[[:space:]]*=[[:space:]]*\)"infra-test"/\1"infra-renamed"/' \
    "${REPO_ROOT}/terraform/environments/gcp/test/kubernetes/main.tf" > "${T}/_tf/gcp/test/kubernetes/main.tf"
  TF_ENVS_DIR="${T}/_tf"; export TF_ENVS_DIR
}
m79() {
  # gcp 側の keycloak_realm の定義が 0 件
  mkdir -p "${T}/_tf/gcp/test/kubernetes" "${T}/_tf/aws/test/kubernetes"
  cp "${REPO_ROOT}/terraform/environments/aws/test/kubernetes/main.tf" "${T}/_tf/aws/test/kubernetes/main.tf"
  grep -v 'keycloak_realm' "${REPO_ROOT}/terraform/environments/gcp/test/kubernetes/main.tf" > "${T}/_tf/gcp/test/kubernetes/main.tf"
  TF_ENVS_DIR="${T}/_tf"; export TF_ENVS_DIR
}
try "59 base の keepalive を 75s にする"                   m59
try "60 base の Pod ラベル component: dataplane を消す"    m60
try "62 base の KONG_REAL_IP_HEADER を X-Real-IP にする"   m62
try "63 components/plugins に未列挙の YAML を置く"          m63
try "64 components/plugins の列挙から key-auth を外す"     m64
try "65 plugins/ 直下に YAML を置く（旧グロブの癖）"       m65
try "66 plugins/enterprise/ に YAML を置く"                m66
try "67 gcp overlay が plugins-otel を外す"                m67
try "69 gcp overlay が plugins-enterprise を外す"          m69
try "70 gcp overlay が plugins を外す"                     m70
try "71 aws の issuer patch を外して仮の値を残す"          m71
try "72 gcp の issuer のレルム名を別の値にする"            m72
try "73 component に実レルム名を直書きする"                m73
try "74 plugins のファイル名と metadata.name を食い違わせる" m74
try "75 prometheus の kind だけを KongPlugin にする"       m75
try "76 main.tf のレルム名だけを変える（gcp）"            m76
try "79 main.tf から keycloak_realm の定義を消す（gcp）"    m79
try "80 injection-protection の段階ラベルを消す"            m80
try "81 base の Gateway に段階ラベルを付ける"               m81
try "82 gcp overlay が plugins-rate-limiting を読む"        m82
try "84 opentelemetry の段階ラベルの値を typo"              m84
try "85 openid-connect の段階ラベルを消す"                  m85

echo
printf '=== 検知 %d 件 / 見逃し %d 件 ===\n' "${caught}" "${missed}"

applied=$((caught + missed))
if [ "${applied}" -ne "${EXPECTED_MUTATIONS}" ]; then
  echo "ERROR: 変異の実行数が想定と違います（${applied} 件 / 期待 ${EXPECTED_MUTATIONS} 件）" >&2
  echo "       壊し方を増減したら EXPECTED_MUTATIONS も更新すること" >&2
  exit 1
fi
if [ "${missed}" -ne 0 ]; then
  exit 1
fi
