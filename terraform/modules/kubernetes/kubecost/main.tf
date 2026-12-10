# 入口は port-forward（break-glass）と、var.kong_gateway を渡したときの Kong + Keycloak（kong-gateway.tf）。

locals {
  values = concat(
    [
      templatefile("${path.module}/../../../charts/kubecost/values.yaml", {
        CLUSTER_ID    = var.cluster_id
        STORAGE_CLASS = var.storage_class
      }),
    ],
    [for f in var.extra_values_files : file(f)]
  )

  # alert-configs は put-kubecost-alerts が作る。values に書くと二重所有と webhook の平文ダンプになる。
  values_with_alert_configs = [
    for v in local.values : v if try(yamldecode(v).global.notifications.alertConfigs, null) != null
  ]
}

resource "kubernetes_namespace" "this" {
  count = var.enabled ? 1 : 0

  metadata {
    name   = var.namespace
    labels = local.kong_gateway_labels
  }
}

# aggregator の API（/v3/alerts/global/slack）が Slack webhook を返すので、ns の外から届かないようにする。
# port-forward は Pod のネットワーク内から入るため NetworkPolicy の影響を受けない。
# Kong から公開するときの許可は kong-gateway.tf の kubecost-ingress-kong-frontend（frontend だけ）。
# CNI が NetworkPolicy を強制するクラスタでだけ効く（GKE は Dataplane V2、AWS は infra 層の enable_network_policy = true が要る）。
resource "kubernetes_network_policy" "ingress_same_namespace" {
  count = var.enabled ? 1 : 0

  metadata {
    name      = "kubecost-ingress-same-namespace"
    namespace = kubernetes_namespace.this[0].metadata[0].name
  }

  spec {
    pod_selector {}
    policy_types = ["Ingress"]

    ingress {
      from {
        pod_selector {}
      }
    }
  }
}

resource "helm_release" "this" {
  count = var.enabled ? 1 : 0

  name       = "kubecost"
  repository = "https://kubecost.github.io/kubecost"
  chart      = "kubecost"
  namespace  = kubernetes_namespace.this[0].metadata[0].name
  version    = var.chart_version

  atomic          = true
  cleanup_on_fail = true
  timeout         = 600

  values = local.values

  dynamic "set" {
    for_each = var.set_values
    content {
      name  = set.key
      value = set.value
      type  = "string"
    }
  }

  dynamic "set" {
    for_each = var.service_account_annotations
    content {
      name  = "finopsagent.serviceAccount.annotations.${replace(set.key, ".", "\\.")}"
      value = set.value
      type  = "string"
    }
  }

  # frontend（Secret を書ける kubecost SA を aggregator と共有）と local-store は API を呼ばない。
  # chart に automount を切るキーが無いので描画後に足す。名前は release 名 "kubecost" 由来。
  postrender {
    binary_path = "${path.module}/scripts/disable-token-automount.py"
    args        = ["kubecost-frontend", "kubecost-local-store"]
  }

  lifecycle {
    precondition {
      condition     = length(local.values_with_alert_configs) == 0
      error_message = "kubecost の values に global.notifications.alertConfigs があります。Slack 通知は setup-gcp-test.sh put-kubecost-alerts で設定してください。"
    }
  }

  depends_on = [kubernetes_namespace.this]
}
