# Kong の ingress Service から LB アドレスを 1 つに特定し、失敗理由を diagnosis で返す。
# output の precondition は count = 0 の呼び出し側でも評価されるため、判定は文字列で返し
# 評価は呼び出し側リソースの precondition に委ねる（Terraform 1.14.8 実測）。

# gateway-name はセレクタに入れず locals で絞る（未伝播と Kong 不在を件数で区別するため）。
data "kubernetes_resources" "ingress_svc" {
  count = var.enabled ? 1 : 0

  api_version    = "v1"
  kind           = "Service"
  namespace      = var.namespace
  label_selector = "gateway-operator.konghq.com/dataplane-service-type=ingress"
}

locals {
  # KGO 2.2.0 以降が伝播するラベル（GEP-1762）。
  gateway_name_label = "gateway.networking.k8s.io/gateway-name"

  all_ingress_svcs = var.enabled ? data.kubernetes_resources.ingress_svc[0].objects : []
  ingress_svcs = [
    for svc in local.all_ingress_svcs :
    svc if try(svc.metadata.labels[local.gateway_name_label], "") == var.gateway_name
  ]

  # プロビジョニング前は ingress 要素が無い。"" に倒して diagnosis で理由を出す。
  address = var.address_kind == "ipv4" ? try(local.ingress_svcs[0].status.loadBalancer.ingress[0].ip, "") : try(local.ingress_svcs[0].status.loadBalancer.ingress[0].hostname, "")

  # cidrhost だけだと IPv6 も通るので regex を併用する。
  address_ok = var.address_kind == "ipv4" ? (can(regex("^[0-9]{1,3}(\\.[0-9]{1,3}){3}$", local.address)) && can(cidrhost("${local.address}/32", 0))) : can(regex("^[a-z0-9.-]+\\.[a-z]{2,}$", local.address))

  hint = var.failure_hint == "" ? "" : " ${var.failure_hint}"

  counts = "（gateway-name=${var.gateway_name} で ${length(local.ingress_svcs)} 件 / gateway-name を問わない ingress Service は ${length(local.all_ingress_svcs)} 件）"

  diagnosis = (
    !var.enabled
    ? "kong-ingress-address モジュールが enabled = false で呼ばれているのに、LB アドレスを使うリソースが計画されています。呼び出し側の enabled とレコードの count のゲートが食い違っています。"
    : length(local.ingress_svcs) != 1
    ? "Kong の ingress Service を 1 件に特定できません${local.counts}。両方 0 件なら Kong 未適用か意図的な削除の途中です。絞り込み後だけ 0 件なら、${local.gateway_name_label} ラベルが伝播していない（Kong Gateway Operator が 2.2.0 未満）か、gateway_name = ${var.gateway_name} が実際の Gateway 名と違います。2 件以上なら Gateway 再作成中で、どちらを掴むか保証されません。${local.hint}"
    : !local.address_ok
    ? "Kong の LB アドレスが ${var.address_kind} の形になっていません（値: \"${local.address}\"）。空ならプロビジョニング待ちです。kubectl get svc -n ${var.namespace} の EXTERNAL-IP が付いてから apply してください。${local.hint}"
    : ""
  )
}
