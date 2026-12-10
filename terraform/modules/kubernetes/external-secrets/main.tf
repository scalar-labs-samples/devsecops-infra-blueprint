locals {
  # 呼び出し側が RBAC 等で同じ namespace を指すときは output "namespace" を参照する。
  namespace = "external-secrets"
}

resource "kubernetes_namespace" "this" {
  count = var.enabled ? 1 : 0

  metadata {
    name = local.namespace
  }
}

resource "helm_release" "this" {
  count = var.enabled ? 1 : 0

  name       = "external-secrets"
  repository = "https://charts.external-secrets.io"
  chart      = "external-secrets"
  namespace  = kubernetes_namespace.this[0].metadata[0].name
  version    = var.chart_version

  atomic          = true
  cleanup_on_fail = true
  timeout         = 600

  values = concat(
    [file("${path.module}/../../../charts/external-secrets/values.yaml")],
    [for f in var.extra_values_files : file(f)],
    # global.podLabels は controller / webhook / cert-controller の 3 つに付く。
    [yamlencode({ global = { podLabels = merge({ app = "external-secrets" }, var.pod_labels) } })]
  )

  dynamic "set" {
    for_each = var.service_account_annotations
    content {
      name  = "serviceAccount.annotations.${replace(set.key, ".", "\\.")}"
      value = set.value
    }
  }

  # namespace 参照で暗黙依存が確立されているが、意図を明示するため残す
  depends_on = [kubernetes_namespace.this]
}

# ============================================================
# ESO CRD Bundle パッチ
# ============================================================
# ESO Helm チャートは CRD を templates/ に bundle.yaml として配置しているため、
# helm upgrade 時に既存 CRD が更新されず ExternalSecret CRD が欠落することがある。
# （Helm の仕様: crds/ ディレクトリ以外の CRD は upgrade 時に再適用されない）
# インストール後に bundle.yaml を直接 apply することで CRD の欠落を防ぐ。
# 参照: https://github.com/external-secrets/external-secrets/issues/923

resource "null_resource" "eso_crd_bundle" {
  count = var.enabled ? 1 : 0

  provisioner "local-exec" {
    command = <<-EOT
      kubectl apply --kubeconfig ${var.kubeconfig_path} --server-side --force-conflicts -f https://raw.githubusercontent.com/external-secrets/external-secrets/v${var.chart_version}/deploy/crds/bundle.yaml --timeout=60s
    EOT
  }

  # version が変わったときのみ再実行する。
  # CRD が手動削除された場合など強制再実行が必要なときは以下を実行:
  #   terraform taint null_resource.eso_crd_bundle[0]
  triggers = {
    version = var.chart_version
  }

  depends_on = [helm_release.this]
}
