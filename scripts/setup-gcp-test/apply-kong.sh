#!/bin/bash
#
# GCP test の Kong Gateway（GatewayClass / Gateway / GatewayConfiguration）を適用する。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。
#
# 第2段（Konnect 接続）。overlays/gcp が components/konnect を読み込み、
# konnect-auth.yaml（Vault の secret/test/kong.konnect_pat 経由）も
# 同じ kubectl apply -k で適用する。前提の C-2（Vault + ClusterSecretStore）は
# 完了済み。
#
# プラグインは kubernetes/test/kong/components/plugins* に載っていて、上の overlay の
# kubectl apply -k で入る（以前は plugins/ から名指しで apply -f していた）。ただし初回は 2 段で当てる:
# 1 段目はプラグイン（ラベル example.io/apply-stage=plugins）を除き、DataPlane が Ready になってから 2 段目で全体を当てる
# （injection-protection がライセンス受領前の DataPlane に届くのを避ける）。GCP は
# components/plugins・plugins-enterprise・plugins-otel（opentelemetry。Alloy が前提で、GCP test の monitoring は有効）を読む。
# plugins-rate-limiting（全ルートの上限）は読まない（AWS だけ。GCP の全ルートに掛ける理由が無く、e2e・負荷試験の 429 を避ける）。
# e2e-test-secret.yaml も対象外（Keycloak e2e は本ステップのスコープ外）。
# ⚠️ file-log の JSON はヘッダ・クエリを伏せずに stdout へ出す（伏せるのは Alloy の経路だけ）。GKE は stdout を
#    Cloud Logging の _Default にも取り込むので、除外を apply してからこのステップを実行する。
#    何かを当てる前に kong_proxy_excluded_from_default でその除外を照会し、無い・無効・照会できないときは止める。
#    除外されるのは proxy の stdout / stderr を _Default へ複製する分だけで、別の Sink を足すとそちらには効かない。
#    kubectl logs は伏せ字なしのまま見える。
#
# 環境を破棄するときの順序（逆順にすると外部 LB が孤児になる）:
#   1. Kong を消す: kong_destroy_command（Control Plane の CR を消して待ち、overlay ごと delete -k。
#      Konnect 側の Control Plane も消える。Konnect の Gateway Manager で消えたことを確かめる）
#   2. gcloud compute forwarding-rules list で転送ルールが消えたことを確認
#   3. そのうえで terraform destroy（gcp-test-k8s）
# 先に Operator（Helm）を消すと DataPlane Deployment と ingress Service を GC する
# 主体が居なくなり、GKE の転送ルールと外部 IP が残って課金され続ける。
# Terraform は state に無いので何も検知しない。
# 1 で Gateway だけを消すと、Konnect の CR（finalizer 付き）と ExternalSecret が残る。
# destroy が Operator と ESO を先に消すと finalizer を外す主体が居なくなり、kong ns の削除と
# ESO の CRD 削除が止まる。Konnect の Control Plane も残り、建て直しの apply-kong が
# 同名で 409 Conflict になる。
# Gateway だけを作り直す（Konnect の Control Plane は残す）ときは kong_gateway_reset_command。
#
# 1 と 3 の間、k8s root の素の plan / apply は google_dns_record_set.kong の precondition で
# 止まる（destroy は止まらない）。apply が要るなら -var kong_wildcard_record_enabled=false で
# A レコードを外して apply する（Kong を戻したら素の apply で戻す）。
#
# 初回構築も同じ形になる。init-vault が -var kong_wildcard_record_enabled=false 付きの apply を
# 案内し、このスクリプトの後の apply-kubernetes-ci（CI の素の apply）で戻す。
#
# setup-gcp-test.sh に destroy ステップは無く、破棄は素の terraform destroy で行われる。
# つまりこのコメントを読まない経路が既定なので、docs/gcp/design/gateway.md の「LB を Terraform の外に置くことの帰結」にも残す必要がある。

readonly KONG_OVERLAY="${REPO_ROOT}/kubernetes/test/kong/overlays/gcp"
# apply -k のあとに「入ったか」を確かめる対象（API 層の WAF と file-log と opentelemetry。AWS の verify_phase6 と同じ）。
# 名前は metadata.name（KongClusterPlugin）。当てるのは overlay なので、ここは確認だけに使う。
readonly KONG_NAMED_PLUGINS=(bot-detection injection-protection request-size-limiting response-transformer file-log opentelemetry)
# 上のうち、全ルートに一律で掛ける API 層の WAF の検査。ルートでの上書きを検出する Kyverno のポリシー
# （terraform/policies/kong/restrict-kong-plugin-override.yaml）の対象の一覧と揃える
# （突き合わせる検査は無いので、手で揃える）。file-log は WAF の検査ではないので入れない。
# shellcheck disable=SC2034  # ポリシーの一覧と揃えるための記録（このスクリプトの中では使わない）
readonly KONG_WAF_PLUGINS=(bot-detection injection-protection request-size-limiting response-transformer)
# _Default の除外（terraform/environments/gcp/test/infra/kong-access-logs.tf の
# google_logging_project_exclusion.kong_proxy_from_default）のうち、proxy コンテナを指す OR の項。
# 除外の名前ではなく効き目（この項が最上位の OR の 1 つとして入っていること）で見る。
# tf 側の filter と一致することは setup-gcp-test.spec.sh が照合する。
readonly KONG_PROXY_EXCLUSION_TERM='(resource.type="k8s_container" AND resource.labels.namespace_name="kong" AND resource.labels.container_name="proxy")'
# modules/gcp/kubernetes-cluster の name_prefix（"my-infra-${var.environment}"）+ "-cluster"
# の写し。infra 層は cluster_name を output しているが、terraform output に寄せると
# 「apply-kong を単独で実行する」経路（list で途中から再開する使い方）が
# infra の作業ディレクトリの init 済みを新たに要求することになるため、ここでは写しのままにする。
# 写しが古くなったときに気づけるよう、get-credentials が落ちたら導出元を名指しする。
# 環境名の写しを root と照合する機構で入るので、入ったらそちらに乗せる。
readonly KONG_CLUSTER="my-infra-${GCP_ENVIRONMENT}-cluster"

# Gateway を作り直すときのコマンド（環境の破棄には使わない。それは kong_destroy_command）。
# 描画結果から決める。KonnectGatewayControlPlane が集合に入っていると
# delete -k は Konnect（SaaS）側の Control Plane ごと消す（CR 削除で Operator が
# Konnect API の delete を呼ぶ）。ID が変わるため再 apply では戻らない。
# overlays/gcp は components/konnect を読み込むため、人の記憶ではなく
# 描画結果から決める。描画できない・空のときは Konnect の有無を判定できていないので
# 安全側（Gateway だけ）に倒す。
kong_gateway_reset_command() {
  local rendered
  if ! rendered="$(kubectl kustomize "${KONG_OVERLAY}" 2>/dev/null)" \
     || [[ -z "${rendered//[[:space:]]/}" ]] \
     || grep -q -- '^kind: KonnectGatewayControlPlane$' <<<"${rendered}"; then
    echo "kubectl delete gateway kong -n kong"
    return 0
  fi
  echo "kubectl delete -k ${KONG_OVERLAY}"
}

# 環境を破棄するときのコマンド。Operator と ESO が居るうちに overlay ごと消し、Konnect の CR の
# finalizer を Operator に外させる（冒頭の破棄の順序）。Konnect の Control Plane も消えるが、
# 破棄の後は作り直すので残す理由が無く、残すと建て直しで同名の 409 Conflict になる。
# Control Plane の CR を先に消して待つ。delete -k は認証の Secret・KonnectAPIAuthConfiguration と
# 同時に削除を投げるので、Operator が Konnect の delete を呼ぶ前に認証が消えると、Konnect 側に
# Control Plane が残りうる（破棄の時点では何も鳴らず、建て直しで 409 になる）。
kong_destroy_command() {
  echo "kubectl delete konnectgatewaycontrolplane --all -n kong --wait --timeout=5m && kubectl delete -k ${KONG_OVERLAY}"
}

# 既定は 300 秒 / 10 秒。spec が待ち時間を潰して失敗経路（下の診断）まで到達できるよう
# env で上書きできるようにしている（common.sh の TRANSIENT_WAIT と同じ趣旨）。
readonly GATEWAY_WAIT_TIMEOUT="${GATEWAY_WAIT_TIMEOUT:-300}"
readonly GATEWAY_WAIT_INTERVAL="${GATEWAY_WAIT_INTERVAL:-10}"
# 名指しのプラグインを当てた後、KIC が設定を送るのを待つ秒数と、失敗が増えないかを見る秒数。
# 拒否された設定は約 3 秒ごとに送り直される（GCP test で実測）ので、見る側はその数倍にする。
readonly KONG_SYNC_SETTLE="${KONG_SYNC_SETTLE:-10}"
readonly KONG_SYNC_OBSERVE="${KONG_SYNC_OBSERVE:-15}"
# Konnect への送信間隔（3 分ちょうど。GCP test で実測）と待ちの上限・間隔。上限は間隔の 2 回分に余裕を足す。
readonly KONG_KONNECT_SYNC_PERIOD="${KONG_KONNECT_SYNC_PERIOD:-180}"
readonly KONG_KONNECT_SYNC_TIMEOUT="${KONG_KONNECT_SYNC_TIMEOUT:-400}"
readonly KONG_KONNECT_POLL_INTERVAL="${KONG_KONNECT_POLL_INTERVAL:-15}"
# KIC（KGO に同梱）のメトリクスの Service。Helm の release 名 kong-operator から付く名前で、
# AWS test / GCP test とも同じ（scripts/setup-test.sh の verify_kong_config_accepted と同じ）。
# kong-operator が 1 レプリカ（chart の既定）であることが前提。staging は 2 レプリカ（values-staging.yaml）で、
# この確認は走らない（staging で見るときは Lease の holder の Pod を直接見る）。push するのはリーダーだけなので、
# 2 レプリカにすると Service 経由のメトリクスがリーダー以外に当たり、正しく判定できない。
readonly KONG_OPERATOR_METRICS="kong-operator-kong-operator-metrics:8080"
readonly KONG_OPERATOR_DEPLOY="deploy/kong-operator-kong-operator-controller-manager"

# KIC が DataPlane に設定を送って拒否された回数（db-less の push の success="false" の合計）。
# Event（KongConfigurationApplyFailed）は client-go の抑制で同じ対象について 25 件ほどで
# 出なくなるので使わない（GCP test で実測）。メトリクスを取れなければ非 0 を返す。
kong_failed_pushes() {
  local metrics
  metrics="$(kubectl get --raw "/api/v1/namespaces/kong/services/${KONG_OPERATOR_METRICS}/proxy/metrics")" || return 1
  # 取れた本文が別物（名前の違う Service 等）でないことを、カウンタの宣言で確かめる
  grep -q '^# TYPE ingress_controller_configuration_push_count counter' <<<"$metrics" || return 1
  awk '/^ingress_controller_configuration_push_count\{/ && /protocol="db-less"/ && /success="false"/ { s += $NF }
       END { print s + 0 }' <<<"$metrics"
}

# Konnect への同期の記録を「送信回数 拒否回数 不達回数 直近の拒否リソース数 記録の有無」で返す。
# DataPlane（PCRE）が受け付けても Konnect が拒否することがある。拒否は
# failure_reason が network 以外（Konnect の 400 は other）。不達（network）は Konnect の障害でも
# 起きるので拒否と分ける。拒否リソース数は Konnect 宛てのゲージで、実際に送ったときだけ更新される。
konnect_sync_state() {
  local metrics
  metrics="$(kubectl get --raw "/api/v1/namespaces/kong/services/${KONG_OPERATOR_METRICS}/proxy/metrics")" || return 1
  grep -q '^# TYPE ingress_controller_configuration_push_count counter' <<<"$metrics" || return 1
  awk '/^ingress_controller_configuration_push_count\{/ && /protocol="deck"/ { sent += $NF }
       /^ingress_controller_configuration_push_count\{/ && /protocol="deck"/ && /success="false"/ && !/failure_reason="network"/ { rejected += $NF }
       /^ingress_controller_configuration_push_count\{/ && /protocol="deck"/ && /failure_reason="network"/ { unreached += $NF }
       /^ingress_controller_configuration_push_broken_resource_count\{/ && /dataplane="https:\/\/[^"]*konghq\.com\// { broken += $NF; seen = 1 }
       END { print sent + 0, rejected + 0, unreached + 0, broken + 0, seen + 0 }' <<<"$metrics"
}

# 前提: gcp-test-k8s の apply で Kong Operator（KGO / chart 1.3.0・イメージ 2.2.0）と
# Gateway API CRD が導入済みであること。この2つが無いと apply -k は
# 「no matches for kind」で落ちるが、メッセージだけでは「まだ k8s 層が apply されて
# いない」と判断しづらいため先に見る。
#
# Operator Deployment 自体の Ready 判定は、chart が付ける label 名を確認できていない
# ため入れない（誤った label で「未準備」と誤診するほうが害が大きい）。CRD の存在と
# kong namespace の存在で代替する。Operator が実際に落ちていれば、この後の
# Gateway Accepted/Programmed の wait_until がタイムアウトで検出する。
kong_operator_ready() {
  kubectl get crd gatewayconfigurations.gateway-operator.konghq.com >/dev/null 2>&1 \
    && kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1 \
    && kubectl get namespace kong >/dev/null 2>&1
}

gateway_condition_true() {
  local type="$1"
  kubectl get gateway kong -n kong \
    -o jsonpath="{.status.conditions[?(@.type==\"${type}\")].status}" 2>/dev/null \
    | grep -qx True
}

# Vault → ClusterSecretStore → ExternalSecret 経由で konnect_pat が引けているか。
# ここが False のまま先に進んでも Control Plane / DataPlane の wait が
# タイムアウトするだけで、原因が Vault 側か Konnect 側かの切り分けができない。
konnect_api_auth_valid() {
  kubectl get konnectapiauthconfiguration konnect-api-auth -n kong \
    -o jsonpath='{.status.conditions[?(@.type=="APIAuthValid")].status}' 2>/dev/null \
    | grep -qx True
}

# k8s オブジェクト名は AWS と共通。Konnect 側の名前
# （overlays/gcp/control-plane-patch.yaml の my-infra-gcp-test）とは別軸。
control_plane_programmed() {
  kubectl get konnectgatewaycontrolplane "my-infra-${GCP_ENVIRONMENT}-control-plane" -n kong \
    -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null \
    | grep -qx True
}

# Control Plane が Programmed にならないときの診断。前の環境の Control Plane が Konnect に残っていると
# 同名で 409 Conflict になる。Konnect で消しても Operator は失敗の後
# 間隔を空けて試し直すので、すぐには作られない。annotate で試し直させる（KGO v2.2.0 の
# KonnectGatewayControlPlane の監視は For() に predicate が無く、annotation の変更でも
# すぐ再調整が走る。controller/konnect/watch_konnectcontrolplane.go）。
control_plane_diagnosis() {
  local cr="my-infra-${GCP_ENVIRONMENT}-control-plane" msg name
  msg="$(kubectl get konnectgatewaycontrolplane "$cr" -n kong \
    -o jsonpath='{.status.conditions[?(@.type=="Programmed")].message}' 2>/dev/null)" || msg=""
  if [[ "$msg" == *'"status":409'* ]]; then
    name="$(kubectl get konnectgatewaycontrolplane "$cr" -n kong \
      -o jsonpath='{.spec.createControlPlaneRequest.name}' 2>/dev/null)" || name=""
    err "Konnect に同名の Control Plane（${name:-名前を読めませんでした}）が残っています（409 Conflict。前の環境の残り）"
    err "Konnect の画面（Gateway Manager）でそれを消してから、Operator に試し直させて再実行してください:"
    err "  kubectl annotate konnectgatewaycontrolplane ${cr} -n kong example.io/requeue=\"\$(date +%s)\" --overwrite"
    return 0
  fi
  err "Control Plane の Programmed の理由: ${msg:-（読めませんでした）}"
}

# app ノード上で 1/1 Ready か。node-role: app に居ることまで見るのは、
# nodeSelector が外れていても別ノードで Running になり得るため。
#
# status.phase=Running では判定にならない。CrashLoopBackOff の再起動間や
# readinessProbe 未成立の Pod も phase は Running になるため containerStatuses を見る。
#
# ノードのラベル確認で `kubectl get node <名前> -l <セレクタ>` と書かないこと。
# kubectl は実行前に "name cannot be provided when a selector is specified" で
# 拒否するため、条件が成立していても常に偽になる（wait_until は stderr を捨てるので
# 画面には「タイムアウト」しか出ず、nodeSelector / toleration を疑う方向へ誤診する）。
#
# items[0] 固定にしないこと。再実行やロールアウト中は Terminating の旧 Pod と
# 新しい Pod が並ぶので、items[0] が古いほうを掴むと判定が実行ごとに揺れる。
# 全 Pod を見て「1つでも app ノード上で Ready」なら真にする。
#
# セレクタは gateway-operator.konghq.com/managed-by=dataplane ではなく
# gateway.networking.k8s.io/gateway-name=kong を使う。前者は実クラスタ（KGO
# chart 1.3.0 / operator 2.2.0）の DataPlane Pod には付与されず 0 件になり、
# この関数が常に偽を返してタイムアウトする。
# 後者は下の INGRESS_SELECTOR と同じ根拠（GEP-1762）で実測済み。
#
# INGRESS_SELECTOR と違い dataplane-service-type との AND を取らず gateway-name 単独
# なのは、GEP-1762 のこのラベルが Gateway に応じて生成した全リソースに付くため。
# ただし Kong Operator 2.x の ControlPlane は KIC のインメモリインスタンスで独立した
# Pod を持たないため、kong namespace で gateway-name=kong に当たる Pod は実質
# DataPlane だけになる（実 GCP test クラスタで1件のみ返ることを確認済み、）。
dataplane_running_on_app_node() {
  local pods pod ready node
  pods="$(kubectl get pods -n kong -l gateway.networking.k8s.io/gateway-name=kong \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null)"
  [[ -n "$pods" ]] || return 1

  while read -r pod; do
    [[ -n "$pod" ]] || continue

    ready="$(kubectl get pod "$pod" -n kong \
      -o jsonpath='{.status.containerStatuses[*].ready}' 2>/dev/null)"
    [[ -n "$ready" && "$ready" != *false* ]] || continue

    node="$(kubectl get pod "$pod" -n kong -o jsonpath='{.spec.nodeName}' 2>/dev/null)"
    [[ -n "$node" ]] || continue

    if kubectl get nodes -l node-role=app -o name 2>/dev/null | grep -qx "node/${node}"; then
      return 0
    fi
  done <<<"$pods"
  return 1
}

# ingress Service のセレクタ。gateway.networking.k8s.io/gateway-name は KGO 2.2.0 で
# DataPlane の Service / Pod へ伝播するようになったラベル（GEP-1762）。
# operator を 2.2.0 未満に下げるとこのセレクタは 0 件になり、EXTERNAL-IP 待ちが
# 「条件は成立しているのにタイムアウト」に見える（判定が常に偽になる形）。
readonly INGRESS_SELECTOR='gateway.networking.k8s.io/gateway-name=kong,gateway-operator.konghq.com/dataplane-service-type=ingress'
# gateway-name を外したセレクタ。上が 0 件でこちらが 1 件以上なら、原因は
# LB の未割り当てではなく gateway-name ラベルの不在（= operator の版）だと切り分けられる。
readonly INGRESS_SELECTOR_WITHOUT_GATEWAY_NAME='gateway-operator.konghq.com/dataplane-service-type=ingress'

ingress_external_ip() {
  probe kubectl get svc -n kong -l "$INGRESS_SELECTOR" \
    -o jsonpath='{.items[0].status.loadBalancer.ingress[0].ip}'
}

# probe は使わない。probe は取得失敗でも空を返して成功するため、数えた結果の 0 件と
# 数えられなかったことが同じ「0」になる。取得できなければ非 0 で返す。
ingress_service_count() {
  local out
  out="$(kubectl get svc -n kong -l "$1" -o name 2>/dev/null)" || return 1
  printf '%s\n' "$out" | grep -c '^service/' || true
}

# EXTERNAL-IP が付かないまま待ちが尽きたときに、原因がセレクタ側かを切り分ける。
ingress_selector_diagnosis() {
  local matched fallback
  if ! matched="$(ingress_service_count "$INGRESS_SELECTOR")" \
    || ! fallback="$(ingress_service_count "$INGRESS_SELECTOR_WITHOUT_GATEWAY_NAME")"; then
    err "ingress Service を数えられませんでした（0 件ではなく取得失敗です）"
    err "kubectl の認証 / API 到達性を確認してから、この診断をやり直してください"
    return 0
  fi
  err "セレクタに一致した ingress Service: ${matched} 件（gateway-name を外すと ${fallback} 件）"
  if (( matched == 0 && fallback > 0 )); then
    err "gateway.networking.k8s.io/gateway-name が Service に伝播していません"
    err "このラベルは Kong Operator 2.2.0（GEP-1762 伝播）で入ったものです。operator の版を確認してください"
  fi
}

ingress_has_external_ip() {
  [[ -n "$(ingress_external_ip)" ]]
}

# バックエンドサービスベース（l4-rbs 有効）で作られたか。
#
# この MR で唯一その場で直せない性質なので、手動チェックリストではなく完了条件に置く。
# kubectl apply -k は冪等なので、2回目以降の実行では Service が既に存在し、
# annotation を後から足しても効かないまま他の条件だけが成立して「完了」になる。
#
# probe は使わない。probe は取得失敗でも空を返して成功するため、認証切れ /
# compute.forwardingRules.list 権限不足 / API 一時障害が「backendService が空」と
# 同じになる。ここを丸めると、正しく l4-rbs で立っている Gateway に対して
# 「Gateway ごと作り直せ」という破壊的な指示を出すことになる（診断ではなく手順の指示）。
forwarding_rule_backend() {
  gcloud compute forwarding-rules list --project "$GCP_PROJECT_ID" \
    --filter="IPAddress=$1" --format='value(backendService)' 2>/dev/null
}

ingress_is_backend_service_based() {
  local ip backend
  ip="$(ingress_external_ip)"
  [[ -n "$ip" ]] || return 1
  backend="$(forwarding_rule_backend "$ip")" || return 1
  [[ -n "$backend" ]]
}

# LB 方式の待ちが尽きたときに、target pool ベースだと確定したのか、
# そもそも確定できなかったのかを分ける。作り直しの指示は前者でしか出さない。
lb_mode_diagnosis() {
  local ip backend
  ip="$(ingress_external_ip)"
  if [[ -z "$ip" ]]; then
    err "ingress Service の EXTERNAL-IP を取得できませんでした（LB 方式は確定していません）"
    err "kubectl の認証 / API 到達性を確認してから、この診断をやり直してください"
    return 0
  fi
  if ! backend="$(forwarding_rule_backend "$ip")"; then
    err "転送ルールを取得できませんでした（target pool ベースと確定したわけではありません）"
    err "gcloud の認証 / compute.forwardingRules.list 権限を確認してから、この診断をやり直してください"
    return 0
  fi
  if [[ -n "$backend" ]]; then
    err "転送ルールは backendService を持っています（判定と食い違うため、待ち時間の不足を疑ってください）"
    return 0
  fi
  err "転送ルールに backendService がありません。target pool ベースで作られています"
  err "cloud.google.com/l4-rbs は Service 作成時にしか効かないため、後から足しても変換されません"
  err "Gateway ごと作り直してください: $(kong_gateway_reset_command) してから再実行"
}

# ブロックはしない。Enforce ポリシーが admission で弾いていれば Pod が
# そもそも作られず上の wait_until がタイムアウトで拾うため、ここは診断用。
#
# reason=PolicyViolation では絞らない。DataPlane Pod は KGO が作る Deployment 経由で
# 生成されるため、admission で弾かれたときに kong namespace に現れるのは ReplicaSet の
# FailedCreate であり、Kyverno の PolicyViolation は policy リソース（cluster-scoped）
# 側に出る。「PolicyViolation が 0 件」を根拠にすると、弾かれていても「違反なし」と
# 報告して調査を Kyverno から遠ざける。判定は不在ではなく内容で行う。
#
# probe は使わない。probe は空を返して成功するため、「取得できた上での 0 件」と
# 「取得に失敗して空」が同じになり、認証切れでも「違反はありません」と肯定報告する。
warn_if_policy_violations() {
  local events
  if ! events="$(kubectl get events -n kong --field-selector type=Warning \
    --sort-by=.lastTimestamp --no-headers 2>/dev/null)"; then
    warn "kong namespace の Warning イベントを取得できませんでした（0 件ではなく取得失敗です）"
    warn "kubectl の認証 / API 到達性を確認してから、この診断をやり直してください"
    return 0
  fi

  if [[ -z "$events" ]]; then
    ok "kong namespace に Warning イベントはありません"
    return 0
  fi

  warn "kong namespace の Warning イベント:"
  printf '%s\n' "$events" | sed 's/^/       /' >&2
  if grep -qE 'FailedCreate|PolicyViolation|admission webhook' <<<"$events"; then
    warn "admission で弾かれている可能性があります"
    warn "disallow-privileged-containers / disallow-host-namespaces は kong ns に効いています"
    warn "cluster-scoped 側も見ること: kubectl get events -A --field-selector reason=PolicyViolation"
  fi
}

# file-log の JSON は cookie・apikey・クエリを伏せずに stdout へ出し、GKE はそれを _Default（30 日。1 件ずつ消せない）へ
# 取り込む。除外が無いまま当てると取り返しがつかないので、何かを当てる前にここで照会する。
# 戻り値: 0 = 有効な除外がある / 1 = 無い（無効化・項の欠け・NOT や AND で絞られた形を含む）/ 2 = 照会できなかった。
# 照会の失敗（認証切れ・logging.sinks.get が無い）を「無い」に丸めないため、2 を分ける。
kong_proxy_excluded_from_default() {
  local sink
  # stderr は捨てない（権限不足か認証切れかは gcloud のメッセージでしか分からない）。
  sink="$(gcloud logging sinks describe _Default --project "$GCP_PROJECT_ID" --format=json)" || return 2
  # 項は引数で渡す（readonly の変数は VAR=値 cmd の前置代入で渡せず、bash がその場で拒否する）。
  # python の想定外の例外は既定で 1（＝無い）になるので、すべて 2 へ寄せる。
  python3 -c '
import json, sys

def top_level_or_terms(f):
    # 括弧と引用符の外にある " OR " で割る。Cloud Logging のクエリでは OR が AND より強く結合するので
    # （a AND b OR c は a AND (b OR c)）、最上位に OR 以外の結合（AND・暗黙の AND になる空白）があれば
    # 項が一致しても絞られている。その形は「OR だけで並んだ filter ではない」として空を返す。
    # NOT・- を前に付けた項は文字列が変わるので、下の完全一致に当たらない。
    terms, depth, quoted, start, i = [], 0, False, 0, 0
    while i < len(f):
        c = f[i]
        if c == "\x22":
            quoted = not quoted
        elif not quoted and c == "(":
            depth += 1
        elif not quoted and c == ")":
            depth -= 1
        elif not quoted and depth == 0 and f.startswith(" OR ", i):
            terms.append(f[start:i].strip()); start = i + 4; i += 4; continue
        elif not quoted and depth == 0 and c.isspace() and f[start:i].strip():
            return []
        i += 1
    terms.append(f[start:].strip())
    return terms

def main():
    term = sys.argv[1]
    sink = json.load(sys.stdin)
    if not isinstance(sink, dict):
        return 2
    for e in sink.get("exclusions") or []:
        if e.get("disabled"):
            continue
        if term in top_level_or_terms(e.get("filter") or ""):
            return 0
    return 1

try:
    rc = main()
except Exception:
    rc = 2
sys.exit(rc)
' "$KONG_PROXY_EXCLUSION_TERM" <<<"$sink"
}

assert_kong_proxy_excluded_from_default() {
  local rc=0
  kong_proxy_excluded_from_default || rc=$?
  case "$rc" in
    0) ok "_Default に Kong の proxy のログの除外があります（file-log の伏せ字なしの JSON は _Default に残りません）" ;;
    1)
      err "_Default に Kong の proxy のログの有効な除外がありません"
      err "このまま file-log を当てると、cookie・apikey・クエリが伏せ字なしで _Default に入り 30 日残ります"
      err "gcp-test-infra を apply して除外（kong-access-logs.tf の kong_proxy_from_default）を作ってから再実行してください"
      err "確認: gcloud logging sinks describe _Default --project ${GCP_PROJECT_ID} --format='yaml(exclusions)'"
      return 1 ;;
    *)
      # 1 以外の失敗（照会の失敗・読めない応答・python3 が起動できない 127 など）を「無い」の案内に流さない。
      err "Cloud Logging の _Default sink の除外を確かめられませんでした（終了コード ${rc}。除外が無いと確定したわけではありません）"
      err "上の gcloud のメッセージを見て、認証と logging.sinks.get の権限を確認してから再実行してください"
      return 1 ;;
  esac
}

step_main() {
  # gke-gcloud-auth-plugin は get-credentials が書く kubeconfig が exec credential として
  # 参照する。無いと以後の kubectl がすべて認証エラーで落ち、kong_operator_ready が
  # 偽になって「k8s 層が未 apply」という誤った方向へ誘導される。
  require_cmd kubectl gke-gcloud-auth-plugin

  # 照会は読み取りだけなので --dry-run でも行う（dry-run が通ったのに本番で止まる、を避ける）。
  # Gateway の apply より前に置く。後ろに置くと、base の KONG_PROXY_ACCESS_LOG=off だけが当たって
  # アクセスログが一切出ない状態で止まる。
  assert_kong_proxy_excluded_from_default || return 1

  if ! run gcloud container clusters get-credentials "$KONG_CLUSTER" \
    --region "$GCP_REGION" --project "$GCP_PROJECT_ID"; then
    err "クラスター ${KONG_CLUSTER} の認証情報を取得できませんでした"
    err "この名前は modules/gcp/kubernetes-cluster の name_prefix + \"-cluster\" の写しです"
    err "module 側の命名を変えたなら apply-kong.sh の KONG_CLUSTER も合わせること"
    return 1
  fi

  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m 前提確認（Gateway API CRD・kong namespace）を飛ばす\n'
  elif ! kong_operator_ready; then
    err "Gateway API CRD / kong namespace が確認できません"
    err "${TF_STATE_K8S}（kyverno → gateway-api-crds → kong Operator）が先に apply されている必要があります"
    err "初回構築なら init-vault を先に流してください（Kong 未適用でも通るよう -var kong_wildcard_record_enabled=false 付きの apply を案内します）"
    return 1
  else
    ok "前提を確認しました（Gateway API CRD・kong namespace）"
  fi

  # kubectl kustomize は読み取り専用（クラスターに書き込まない）。--dry-run でも
  # レンダリング結果は見えたほうが overlay の確認になるため run() を通さない。
  log "Kustomize のレンダリング結果（overlays/gcp）を表示します"
  kubectl kustomize "$KONG_OVERLAY"

  # スキーマ検証はクラスターに問い合わせないと行われない（--dry-run=client はローカルの
  # 構造検査だけ）。server-side dry-run は副作用ゼロで、spec.extensions を持たない
  # GatewayConfiguration が v2beta1 のスキーマ上受理されるかをここで確定させる。
  #
  # --force-conflicts が無いと2回目以降の実行で落ちる。直後の本番 apply（無印、
  # client-side）が付けるフィールドマネージャは kubectl-client-side-apply で、
  # この dry-run の既定マネージャ（kubectl）とは別物として扱われるため、1回目の
  # apply が触ったフィールド（ExternalSecret の .spec.data 等）に2回目の dry-run が
  # 触れようとすると所有権競合で拒否される。dry-run なので永続化されず安全（以前の
  # 実 apply で実測）。
  #
  # ただし --force-conflicts を付けた時点で「他のマネージャ（Kong Operator 等）が
  # 所有するフィールドに触ろうとしていないか」という server-side dry-run の検出は
  # 失われ、残るのはスキーマ検証だけになる。本筋は本 apply も --server-side に揃えて
  # マネージャを1つにすること。client-side から SSA への移行は既存クラスタで初回だけ
  # 競合し得るため別 issue に切り出している。
  run kubectl apply --server-side --dry-run=server --force-conflicts -k "$KONG_OVERLAY" || return 1

  # 1 段目: プラグイン（ラベル example.io/apply-stage=plugins）を除いて当てる。injection-protection（Enterprise）は
  # DataPlane が Konnect からライセンスを受け取っていることが前提で、受け取る前に設定が届くと設定全体が拒否されうる
  # （未確認）ので、プラグインは DataPlane が Ready になった後の 2 段目で当てる（下）。
  run kubectl apply -k "$KONG_OVERLAY" -l 'example.io/apply-stage!=plugins' || return 1

  # DataPlane は KonnectExtension → Control Plane の順に依存する（AWS の
  # AWS 版の setup スクリプト phase6 と同じ順）。ここが失敗するなら Gateway の wait まで
  # 進んでもタイムアウトするだけなので、原因を Vault/Konnect 側に絞って先に見る。
  wait_until "Konnect 認証（APIAuthValid=True）" "$GATEWAY_WAIT_TIMEOUT" "$GATEWAY_WAIT_INTERVAL" \
    konnect_api_auth_valid || return 1
  wait_until "Control Plane（Programmed=True）" "$GATEWAY_WAIT_TIMEOUT" "$GATEWAY_WAIT_INTERVAL" \
    control_plane_programmed || { control_plane_diagnosis; return 1; }

  wait_until "Gateway が Accepted=True" "$GATEWAY_WAIT_TIMEOUT" "$GATEWAY_WAIT_INTERVAL" \
    gateway_condition_true Accepted || return 1
  wait_until "Gateway が Programmed=True" "$GATEWAY_WAIT_TIMEOUT" "$GATEWAY_WAIT_INTERVAL" \
    gateway_condition_true Programmed || return 1
  wait_until "DataPlane Pod が app ノード上で Ready" "$GATEWAY_WAIT_TIMEOUT" "$GATEWAY_WAIT_INTERVAL" \
    dataplane_running_on_app_node || return 1
  if ! wait_until "ingress Service に EXTERNAL-IP が付く" \
    "$GATEWAY_WAIT_TIMEOUT" "$GATEWAY_WAIT_INTERVAL" ingress_has_external_ip; then
    ingress_selector_diagnosis
    return 1
  fi

  if ! wait_until "ingress LB がバックエンドサービスベース" \
    "$GATEWAY_WAIT_TIMEOUT" "$GATEWAY_WAIT_INTERVAL" ingress_is_backend_service_based; then
    lb_mode_diagnosis
    return 1
  fi

  # 2 段目: プラグインも含めた全体を当てる（1 段目で入ったものは変化なし）。injection-protection は Enterprise なので、
  # ライセンスを受け取る前の DataPlane に設定が届くと設定全体が拒否されうる（未確認）。そのため DataPlane が
  # Ready になるまで待ってから当てる（以前 apply -k に吸収したときに 1 段に潰れていたのを戻した）。
  # 拒否されたかどうかはこの下の「Kong が設定を受け付けたか」の確認（kong_failed_pushes / konnect_sync_state）が見る。
  # file-log は伏せ字なしの JSON を出す。_Default の除外は step_main の冒頭で確認済み（冒頭の ⚠️）。
  run kubectl apply -k "$KONG_OVERLAY" || return 1
  local plugin

  if (( ! DRY_RUN )); then
    warn_if_policy_violations

    # apply の成功だけでは、同名の別定義が残っていないか分からないので、plugin の種類まで見る。
    for plugin in "${KONG_NAMED_PLUGINS[@]}"; do
      local plugin_type
      if ! plugin_type="$(kubectl get kongclusterplugin "$plugin" -o jsonpath='{.plugin}' 2>/dev/null)"; then
        err "KongClusterPlugin ${plugin} を取得できませんでした（kubectl の認証 / API 到達性を確認してください）"
        return 1
      fi
      if [[ "$plugin_type" != "$plugin" ]]; then
        err "KongClusterPlugin ${plugin} の plugin が '${plugin_type}' です（期待: ${plugin}）"
        return 1
      fi
      ok "KongClusterPlugin ${plugin} を確認しました"
    done

    # CR があっても Kong に載ったとは限らない。injection-protection は skip-validation で
    # admission webhook を通らないので、config が壊れていても apply は成功する。拒否されると
    # Kong は直前の設定のまま動き、KIC は約 3 秒ごとに送り直す。成功の Event やゲージは設定が
    # 変わったときしか更新されない（再実行や、直前の正常な設定に戻したときは古い値が残る）ので、
    # 「失敗した push の回数が増え続けていないか」で見る（いずれも GCP test で実測）。
    local failed_before failed_after
    local k_before k_now sent0 rejected0 unreached0 sent rejected unreached broken seen deadline started logs
    if (( KONG_KONNECT_SYNC_TIMEOUT < KONG_KONNECT_SYNC_PERIOD )); then
      err "KONG_KONNECT_SYNC_TIMEOUT（${KONG_KONNECT_SYNC_TIMEOUT} 秒）が Konnect への送信間隔（${KONG_KONNECT_SYNC_PERIOD} 秒）より短いです。送信を待たずに判定してしまいます"
      return 1
    fi
    started=$SECONDS
    if ! k_before="$(konnect_sync_state)"; then
      err "KIC のメトリクス（${KONG_OPERATOR_METRICS}）を取得できませんでした（kubectl の認証 / services/proxy の権限 / Service 名を確認してください）"
      return 1
    fi
    read -r sent0 rejected0 unreached0 _ _ <<<"$k_before"
    sleep "$KONG_SYNC_SETTLE"
    if ! failed_before="$(kong_failed_pushes)"; then
      err "KIC のメトリクス（${KONG_OPERATOR_METRICS}）を取得できませんでした（kubectl の認証 / services/proxy の権限 / Service 名を確認してください）"
      return 1
    fi
    sleep "$KONG_SYNC_OBSERVE"
    if ! failed_after="$(kong_failed_pushes)"; then
      err "KIC のメトリクス（${KONG_OPERATOR_METRICS}）を取得できませんでした（kubectl の認証 / services/proxy の権限 / Service 名を確認してください）"
      return 1
    fi
    if [[ "$failed_after" != "$failed_before" ]]; then
      err "Kong が設定を拒否し続けています（${KONG_SYNC_OBSERVE} 秒で失敗した push が ${failed_before} → ${failed_after} 回）"
      err "Kong は直前の設定のまま動いており、プラグインの変更もルートの変更も反映されません。理由は次で見る:"
      err "  kubectl get events -A --field-selector reason=KongConfigurationApplyFailed"
      return 1
    fi
    ok "Kong が設定を受け付けています（${KONG_SYNC_OBSERVE} 秒間、失敗した push が増えない）"

    # Konnect への同期は別に見る。上の db-less の確認は Konnect の拒否を拾わない（以前これで見逃した）。
    # 送るのは約 3 分おきなので次の送信まで待ち、拒否（network 以外の失敗）なら止める。不達は
    # Konnect の API 障害でも起きるので警告に留める。待っても送信が無いのは「最後に Konnect が
    # 受け付けた設定と同じ」か「拒否の後の backoff（最大 15 分）」。拒否で止まった後の再実行は
    # 後者になるので、ログで見分けて後者なら止める（警告で通すと再実行で合格してしまう）。
    log "Konnect への次の同期を待ちます（最大 ${KONG_KONNECT_SYNC_TIMEOUT} 秒）"
    deadline=$(( SECONDS + KONG_KONNECT_SYNC_TIMEOUT ))
    while :; do
      if ! k_now="$(konnect_sync_state)"; then
        err "KIC のメトリクス（${KONG_OPERATOR_METRICS}）を取得できませんでした（kubectl の認証 / services/proxy の権限 / Service 名を確認してください）"
        return 1
      fi
      read -r sent rejected unreached broken seen <<<"$k_now"
      (( sent != sent0 || SECONDS >= deadline )) && break
      sleep "$KONG_KONNECT_POLL_INTERVAL"
    done
    if (( sent < sent0 || rejected < rejected0 || unreached < unreached0 )); then
      err "待っている間に kong-operator が再起動しました（Konnect への送信回数が ${sent0} → ${sent} に戻った）。起動し直したのを確かめて apply-kong を流し直してください"
      return 1
    fi
    if (( rejected != rejected0 )); then
      err "Konnect が設定を拒否しています（Konnect への同期の拒否が ${rejected0} → ${rejected} 回）"
      err "DataPlane には載っていますが、Konnect の設定は古いままです。理由は次で見る:"
      err "  kubectl -n kong logs ${KONG_OPERATOR_DEPLOY} | grep 'Failed to send request to Konnect'"
      return 1
    fi
    if (( sent != sent0 )); then
      if (( unreached != unreached0 )); then
        warn "Konnect に届きませんでした（不達が ${unreached0} → ${unreached} 回）。Konnect の障害なら設定の誤りではありません。Konnect の設定は古いままなので、後で apply-kong を流し直して確かめてください"
      else
        ok "Konnect が設定を受け付けています（同期が成功）"
      fi
    elif (( ! seen )); then
      err "Konnect への同期の記録がメトリクスにありません（${KONG_KONNECT_SYNC_TIMEOUT} 秒待っても送信が無い。KonnectExtension と kong-operator のログを確認してください）"
      return 1
    elif (( broken > 0 )); then
      # ゲージはどちらの場合も古い拒否数のまま残るので、待った間のログで分ける。backoff 中は送信の刻み
      # （約 3 分）ごとに 'update skipped due to a backoff' が出て、前者では Konnect の行が出ない（GCP test で実測）。
      # Konnect の行かは logger（controlplane.konnect-config-synchronizer）で見る。msg の文言は版で変わる。
      if ! logs="$(kubectl -n kong logs "$KONG_OPERATOR_DEPLOY" --since="$(( SECONDS - started + 5 ))s")"; then
        err "kong-operator のログ（${KONG_OPERATOR_DEPLOY}）を取得できませんでした（Konnect への送信が無く、直近の同期で拒否された ${broken} 件が残っているので、拒否の後の待ちかをログで見ます）"
        return 1
      fi
      if grep 'konnect-config-synchronizer' <<<"$logs" | grep -q 'update skipped due to a backoff'; then
        err "Konnect が拒否の後の待ち（backoff）中で、設定は古いままです（直近の同期で拒否された ${broken} 件）"
        err "直したなら最大 15 分後に apply-kong を流し直してください。理由は次で見る:"
        err "  kubectl -n kong logs ${KONG_OPERATOR_DEPLOY} | grep 'Failed to send request to Konnect'"
        return 1
      fi
      warn "Konnect への送信が無く、直近の同期で拒否された ${broken} 件が残っています。待った間に backoff の記録は見つかりませんでした（最後に Konnect が受け付けた設定と同じ場合と、backoff の行を拾えていない場合を見分けられません）。kubectl -n kong logs ${KONG_OPERATOR_DEPLOY} --since=30m | grep konnect-config-synchronizer で、最後の行が Successfully synced configuration to Konnect（2026-10-19 に GCP test で実測）かを確かめてください（deploy 指定は 1 Pod しか読まないので、2 レプリカならリーダーの Pod を指定してください）"
    else
      # 送信が上限より遅れた場合とも見分けられないので、受け付けたとは言わない（レビュー）。
      warn "Konnect への送信が ${KONG_KONNECT_SYNC_TIMEOUT} 秒の間にありませんでした（設定に変化が無いか、送信が遅れている）。直近の同期での拒否は 0 件です"
    fi

    # base の image は kong/kong-gateway:3.14 という moving tag で、同じ宣言から
    # AWS test / GCP test / staging に別の digest が降りうる。digest 固定が
    # 入るまでの間、実際に降りてきた digest をここに残して突き合わせられるようにする。
    #
    # probe は使わない。取得できなかったことが空の digest になると、
    # 突き合わせ表に「digest が無い」が事実として載る。
    # items[0] 固定にもしない（ロールアウト中は旧 Pod を掴んで別の digest を出す）。
    local digests
    if ! digests="$(kubectl get pods -n kong \
      -l gateway.networking.k8s.io/gateway-name=kong \
      -o jsonpath='{range .items[*]}{.status.containerStatuses[?(@.name=="proxy")].imageID}{"\n"}{end}' \
      2>/dev/null)" || [[ -z "${digests//[[:space:]]/}" ]]; then
      warn "DataPlane image digest を取得できませんでした（突き合わせ表に貼る値は手動で確認してください）"
    else
      log "DataPlane image digest:"
      printf '%s\n' "$digests" | sed '/^[[:space:]]*$/d;s/^/       /'
    fi

    # Konnect 接続済みが正。wait_until が Programmed=True で通っていれば
    # KonnectExtension 自体は存在するはずだが、DataPlane への反映は非同期なので
    # ここでも取得して食い違いがないか確認する。
    #
    # probe は使わない。取得に失敗しても空が返るため、認証切れでも
    # 「無し = 想定どおり」と誤って肯定報告してしまう（warn_if_policy_violations と同じ形）。
    local konnect
    if ! konnect="$(kubectl get konnectextension -n kong --no-headers 2>/dev/null)"; then
      warn "KonnectExtension を確認できませんでした（無しではなく取得失敗です）"
      warn "kubectl の認証 / API 到達性、または KonnectExtension CRD の有無を確認してください"
    elif [[ -z "${konnect//[[:space:]]/}" ]]; then
      warn "KonnectExtension が存在しません。overlays/gcp が components/konnect を読み込んでいるか確認してください"
    else
      ok "KonnectExtension が存在します（Konnect 接続）"
    fi

    local ip
    ip="$(ingress_external_ip)"
    hr
    ok "apply-kong 完了（Konnect 接続）"
    log "疎通確認（Kong の 404 が返れば正）: curl -sS -w '\\n%{http_code}\\n' http://${ip}/"
    log "Konnect UI（https://cloud.konghq.com/）で Control Plane 'my-infra-gcp-test' と DataPlane ノード登録を確認すること"
    log "環境を破棄するときは terraform destroy より先に（Operator と ESO が居るうちに）: $(kong_destroy_command)"
    log "  → 転送ルールと、Konnect の Gateway Manager の Control Plane 'my-infra-gcp-test' が消えたのを確かめてから destroy する（このファイル冒頭の破棄の順序）"
  fi
}
