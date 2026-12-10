# VerticalPodAutoscaler オブジェクトを入れるローカル chart。VPA 本体と CRD は入れない。
# 設計: docs/gcp/design/policy-and-scaling.md（VPA）

locals {
  chart_dir = "${path.module}/../../../charts/vpa"

  # helm provider 2.17.0 は plan で chart を描画しない（manifest experiment なし）。
  # chart の version を上げずに template / values を変えても plan に差分が出るよう、内容のハッシュを values に載せる。
  # chart はこのキーを使わない。
  chart_hash = sha1(join("", [for f in sort(fileset(local.chart_dir, "**")) : filesha1("${local.chart_dir}/${f}")]))

  # 同じ理由で chart の fail は apply まで評価されないので、同じ検査を plan 時にここでも行う。
  # Helm と同じく後の values ファイルが同じ名前の対象をキー単位で上書きする。
  values_docs  = [for f in concat(["${local.chart_dir}/values.yaml"], var.extra_values_files) : yamldecode(file(f))]
  target_names = distinct(flatten([for d in local.values_docs : keys(try(d.targets, {}))]))
  targets = {
    for n in local.target_names : n => merge([for d in local.values_docs : try(d.targets[n], {})]...)
  }
  target_refs = [
    for n, t in local.targets : "${try(t.namespace, "")}/${try(t.kind, "")}/${try(t.targetName, null) != null ? t.targetName : n}"
  ]

  incomplete_targets = sort([for n, t in local.targets : n if try(t.namespace, "") == "" || try(t.kind, "") == ""])
  unmapped_namespaces = sort(distinct([
    for t in values(local.targets) : t.namespace if try(t.namespace, "") != "" && !contains(keys(var.namespaces), try(t.namespace, ""))
  ]))
  duplicate_refs = sort(distinct([for r in local.target_refs : r if length([for x in local.target_refs : x if x == r]) > 1]))
  # 上の検査はキーで、chart は enabledNamespaces（name）で照合する。有効な分は両者が同じでないと、plan は通り apply の fail で落ちる。
  # 新規作成で name が unknown のときは判定が apply に回る（chart の fail と同じ時点）。
  renamed_namespaces = sort([for k, v in var.namespaces : k if v.enabled && v.name != k])

  target_namespaces  = [for k, v in var.namespaces : v.name if v.enabled]
  skipped_namespaces = [for k, v in var.namespaces : k if !v.enabled]
}

# count を付けない。vpa を無効にしている間も values の書き間違いを plan で止めるため。
resource "terraform_data" "guard" {
  lifecycle {
    precondition {
      condition     = length(local.targets) > 0
      error_message = "charts/vpa の values から VPA の対象を 1 つも読めません（targets キーの消失や書式の変更）。"
    }
    precondition {
      condition     = length(local.incomplete_targets) == 0
      error_message = "charts/vpa の対象 ${join(", ", local.incomplete_targets)} に namespace か kind がありません。"
    }
    precondition {
      condition     = length(local.unmapped_namespaces) == 0
      error_message = "charts/vpa の対象の namespace ${join(", ", local.unmapped_namespaces)} が namespaces（呼び出し側の vpa_target_namespaces）にありません。行を足してください。"
    }
    precondition {
      condition     = length(local.duplicate_refs) == 0
      error_message = "charts/vpa の対象が重複しています: ${join(", ", local.duplicate_refs)}。1 つの Pod に VPA を 2 つ当てた挙動は未定義です。"
    }
    precondition {
      condition     = length(local.renamed_namespaces) == 0
      error_message = "namespaces のキー ${join(", ", local.renamed_namespaces)} が name（add-on module の namespace output）と違います。VPA は charts/vpa の targets[].namespace に置かれるので、キーと name をその名前に揃えてください。"
    }
    precondition {
      condition     = !var.enabled || var.crd_installed
      error_message = "VerticalPodAutoscaler CRD が入っていないのに enabled = true です。GCP は infra 層の enable_vertical_pod_autoscaling = true を先に apply してください。"
    }
  }
}

resource "kubernetes_namespace" "this" {
  count = var.enabled ? 1 : 0

  metadata {
    name = var.namespace
  }
}

resource "helm_release" "this" {
  count = var.enabled ? 1 : 0

  name      = "vpa"
  chart     = local.chart_dir
  namespace = kubernetes_namespace.this[0].metadata[0].name

  atomic          = true
  cleanup_on_fail = true
  timeout         = 300

  # chart 自身の values.yaml が既定値になるので、ここでは重ねる分だけ渡す。
  values = concat(
    [for f in var.extra_values_files : file(f)],
    [yamlencode({
      enabledNamespaces = local.target_namespaces
      skippedNamespaces = local.skipped_namespaces
      chartHash         = local.chart_hash
    })],
  )

  depends_on = [kubernetes_namespace.this, terraform_data.guard]
}
