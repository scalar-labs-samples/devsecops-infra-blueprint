locals {
  # 呼び出し側が RBAC 等で同じ namespace を指すときは output "namespace" を参照する。
  namespace = "kong"
}

resource "kubernetes_namespace" "this" {
  count = var.enabled ? 1 : 0

  metadata {
    # HTTPRoute はアプリ namespace が所有する方針のため、kong ns には
    # example.io/kong-gateway ラベルを意図的に付与しない。
    name = local.namespace
    # ノードプールのラベル。Kyverno が nodeSelector / toleration を注入する。
    labels = merge(
      var.node_pool == null ? {} : { "example.io/node-pool" = var.node_pool },
      var.namespace_labels,
    )
  }
}

resource "helm_release" "this" {
  count = var.enabled ? 1 : 0

  name       = "kong-operator"
  repository = "https://charts.konghq.com"
  chart      = "kong-operator"
  namespace  = kubernetes_namespace.this[0].metadata[0].name
  version    = var.chart_version

  atomic          = true
  cleanup_on_fail = true
  timeout         = 600

  # chart同梱のGateway API CRD（crds/gwapi-crds.yaml）はバージョンが古く、
  # gateway-api-crdsモジュールが先に入れる新しいCRD保護用ValidatingAdmissionPolicyに
  # よってhelm install時のCRD適用が拒否される（新規インストール時のみ発生。
  # helm upgradeはCRDを一切更新しないため既存環境では表面化しない）。
  # CRDはgateway-api-crdsモジュール側が唯一の管理元のため、ここでは適用しない。
  skip_crds = true

  values = concat(
    [file("${path.module}/../../../charts/kong/values.yaml")],
    [for f in var.extra_values_files : file(f)],
    [yamlencode({ podLabels = var.pod_labels })]
  )

  # namespace 参照で暗黙依存が確立されているが、意図を明示するため残す
  # Gateway API CRD がこのモジュールの外（呼び出し側）で管理されている前提。
  # 環境ごとに CRD 管理方式が異なる（test: gateway-api-crds モジュール, staging: ArgoCD）ため、
  # 呼び出し側が module "kubernetes_kong" 自体の depends_on で順序を保証すること。
  depends_on = [kubernetes_namespace.this]
}
