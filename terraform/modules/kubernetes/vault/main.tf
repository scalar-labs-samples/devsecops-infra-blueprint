locals {
  # 呼び出し側が RBAC 等で同じ namespace を指すときは output "namespace" を参照する。
  namespace = "vault"

  server_pod_labels = merge({ app = "vault" }, var.pod_labels)
  # Azure Workload Identity のラベルは Vault の SA を使う server だけに付ける。
  injector_pod_labels = merge({ app = "vault-agent-injector" }, local.non_wi_pod_labels)
  non_wi_pod_labels = {
    for k, v in var.pod_labels : k => v if !startswith(k, "azure.workload.identity/")
  }
}

resource "kubernetes_namespace" "this" {
  count = var.enabled ? 1 : 0

  metadata {
    name = local.namespace
  }
}

locals {
  # seal スタンザ（クラウド差）。raft の設定は extra_values_files 側に1か所だけ残し、seal だけを
  # charts/vault/seal-<seal_type>.hcl.tftpl から ${seal_stanza} として差し込む。server.ha.raft.config は
  # 1 本の文字列で、values のマージでは seal だけを差し替えられないため
  #。断片が無い seal_type は空にし、下の precondition が止める。
  # test（standalone）の seal は values-<seal_type>.yaml に直書きのまま。中身のずれは precondition が止める。
  seal_fragment_path = "${path.module}/../../../charts/vault/seal-${var.unseal.seal_type}.hcl.tftpl"
  seal_stanza        = var.enabled && fileexists(local.seal_fragment_path) ? trimspace(templatefile(local.seal_fragment_path, var.unseal.config)) : ""

  # 以下の templatefile / yamldecode は enabled = false のとき評価しない（変更前は helm_release の中にあり、
  # 無効なモジュールでは評価されなかった。unseal.config を埋めていない root でも plan が落ちないようにする）。
  extra_values_rendered = [
    for f in var.enabled ? var.extra_values_files : [] :
    templatefile(f, merge(var.unseal.config, { seal_stanza = local.seal_stanza }))
  ]

  values = var.enabled ? concat(
    [
      file("${path.module}/../../../charts/vault/values.yaml"),
      templatefile("${path.module}/../../../charts/vault/values-${var.unseal.seal_type}.yaml", var.unseal.config),
    ],
    local.extra_values_rendered
  ) : []

  # 以下は seal の渡し忘れを plan で止めるための値。
  # decode は try で包まない（読めない values を「設定なし」として通さない）。コメントだけの values
  # （values-test.yaml）は yamldecode が失敗するので外す。
  values_decoded = [for v in local.values : yamldecode(v) if length(regexall("(?m)^[^#\\s]", v)) > 0]

  # 後のファイルが勝つ values のマージに合わせ、最後に書かれた値を実効値とする。
  # server.ha.enabled がどこにも無ければ chart の既定（false）。
  ha_enabled = try(reverse([
    for d in local.values_decoded : d.server.ha.enabled if try(d.server.ha.enabled, null) != null
  ])[0], false)
  # chart は ha.enabled かつ ha.raft.enabled のときだけ ha.raft.config を使い、raft が無効なら ha.config
  # （既定は consul storage で seal を持たない）を使う。この構成は raft だけを使うので、HA なら raft を必須にする。
  raft_enabled = try(reverse([
    for d in local.values_decoded : d.server.ha.raft.enabled if try(d.server.ha.raft.enabled, null) != null
  ])[0], false)
  server_config = try(reverse(compact([
    for d in local.values_decoded :
    local.ha_enabled ? try(d.server.ha.raft.config, null) : try(d.server.standalone.config, null)
  ]))[0], "")

  # 行頭の seal ブロックだけを数える（HCL のコメント中の seal "…" を数えず、seal と " の間の空白の揺れを許す）。
  seal_block_pattern = "(?m)^\\s*seal\\s+\""

  # 断片がある seal_type では、断片を描画した seal が実効の config にそのまま入っていること。
  # HA は差し込みなので自明に入る。test（standalone）は values-<seal_type>.yaml の直書きと断片の中身のずれを止める。
  # 空白の違い（字下げ・= の揃え）は無視する。
  seal_stanza_in_server_config = local.seal_stanza == "" || strcontains(
    replace(local.server_config, "/\\s+/", " "),
    replace(local.seal_stanza, "/\\s+/", " "),
  )

  # raft の config は seal を直書きせず seal_stanza で受ける（直書きに戻すと別クラウドで使えなくなる）。
  # seal_stanza を空で描画しても raft の config に seal が残るファイルを直書きとみなす。
  # ファイル中の語を探す判定にしないのは、コメントに seal_stanza と書いてあるだけで通ってしまうため。
  extra_raft_files_with_literal_seal = [
    for f in var.enabled ? var.extra_values_files : [] : f
    if length(regexall(local.seal_block_pattern, try(yamldecode(templatefile(f, merge(var.unseal.config, { seal_stanza = "" }))).server.ha.raft.config, ""))) > 0
  ]
}

resource "helm_release" "this" {
  count = var.enabled ? 1 : 0

  name       = "vault"
  repository = "https://helm.releases.hashicorp.com"
  chart      = "vault"
  namespace  = kubernetes_namespace.this[0].metadata[0].name
  version    = var.chart_version

  atomic          = true
  cleanup_on_fail = true
  timeout         = 600

  values = local.values

  dynamic "set" {
    for_each = var.service_account_annotations
    content {
      name  = "server.serviceAccount.annotations.${replace(set.key, ".", "\\.")}"
      value = set.value
      # Kubernetes annotation は文字列必須。値が数値/真偽値に見える形（将来のクラウド追加時）
      # でも helm provider の自動型変換で壊れないよう明示する。
      type = "string"
    }
  }

  dynamic "set" {
    for_each = local.server_pod_labels
    content {
      name  = "server.extraLabels.${replace(set.key, ".", "\\.")}"
      value = set.value
      # Azure の azure.workload.identity/use = "true" のように値が "true"/"false" になりうる。
      # type を明示しないと helm provider が bool に自動変換し、Kubernetes label
      # （文字列必須）として不正な値を送ってしまう（helm --set の auto 型と同じ挙動）。
      type = "string"
    }
  }

  dynamic "set" {
    for_each = local.injector_pod_labels
    content {
      name  = "injector.extraLabels.${replace(set.key, ".", "\\.")}"
      value = set.value
      type  = "string"
    }
  }

  # データ永続化ボリュームの StorageClass。クラウドごとに識別子が異なるため
  # 無印 values.yaml や per-seal-type values に直書きせず、platform 契約経由でここから注入する。
  set {
    name  = "server.dataStorage.storageClass"
    value = var.storage_class
  }

  # namespace 参照で暗黙依存が確立されているが、意図を明示するため残す
  depends_on = [kubernetes_namespace.this]

  lifecycle {
    # seal の渡し忘れを plan で止める。HA は raft 必須 → 実効の server の config（HA なら raft、そうでなければ
    # standalone）に seal_type の seal がちょうど 1 つ → その中身が断片と一致 → raft の config に直書きが無い。
    precondition {
      condition     = !local.ha_enabled || local.raft_enabled
      error_message = "server.ha.enabled=true なのに server.ha.raft.enabled が true でない。chart は raft が無効だと server.ha.config（seal を持たない consul 用の既定）を使う。HA では raft を有効にすること。"
    }
    precondition {
      condition = (
        length(regexall(local.seal_block_pattern, local.server_config)) == 1 &&
        length(regexall("(?m)^\\s*seal\\s+\"${var.unseal.seal_type}\"", local.server_config)) == 1
      )
      error_message = "Vault の実効の server の config（ha.enabled=${local.ha_enabled}）に seal \"${var.unseal.seal_type}\" がちょうど 1 つ無い。HA なら charts/vault/seal-${var.unseal.seal_type}.hcl.tftpl があるか、raft の config が $${indent(8, seal_stanza)} を差し込んでいるかを確認すること。"
    }
    precondition {
      condition     = local.seal_stanza_in_server_config
      error_message = "Vault の実効の server の config（ha.enabled=${local.ha_enabled}）の seal が charts/vault/seal-${var.unseal.seal_type}.hcl.tftpl の描画結果と一致しない。test の values-${var.unseal.seal_type}.yaml の seal を直したら断片も同じ中身に直すこと（逆も同じ）。"
    }
    precondition {
      condition     = length(local.extra_raft_files_with_literal_seal) == 0
      error_message = "server.ha.raft.config に seal を直書きしている（seal_stanza で受けること）: ${join(", ", local.extra_raft_files_with_literal_seal)}"
    }
  }
}

# ============================================================
# ClusterSecretStore（ESO → Vault 接続設定）
# kubernetes_manifest は plan 時に CRD の存在を検証するため、
# ESO CRD インストール前に plan が通らない。null_resource + kubectl で回避する。
# 前提: Vault 初期化 + Kubernetes auth 有効化 + eso-role 設定済みであること
# ============================================================

locals {
  # ClusterSecretStore と、アプリごとの SecretStore（app-onboarding）が使う接続先。
  in_cluster_address = "http://vault.${local.namespace}.svc.cluster.local:8200"

  # spec.conditions は未設定だと全 namespace から参照可能。allowed_namespaces が空のときは
  # 何も出力せず既定のままにする。
  # インデントは heredoc の <<- による除去後に provider と同階層（2スペース）になる値。
  # namespaces は jsonencode の flow 形式で出力し、ネストしたブロック形式のインデント事故を避ける。
  cluster_secret_store_conditions = length(var.allowed_namespaces) == 0 ? "" : join("\n", [
    "  conditions:",
    "    - namespaces: ${jsonencode(var.allowed_namespaces)}",
  ])
}

resource "null_resource" "cluster_secret_store" {
  count = var.enabled ? 1 : 0

  provisioner "local-exec" {
    command = <<-EOT
      kubectl apply --kubeconfig ${var.kubeconfig_path} -f - <<EOF
      apiVersion: external-secrets.io/v1
      kind: ClusterSecretStore
      metadata:
        name: ${var.secret_store_name}
      spec:
      ${local.cluster_secret_store_conditions}
        provider:
          vault:
            server: "${local.in_cluster_address}"
            path: "secret"
            version: "v2"
            auth:
              kubernetes:
                mountPath: "${var.vault_kubernetes_auth_backend_path}"
                role: "eso-role"
                serviceAccountRef:
                  name: "external-secrets"
                  namespace: "external-secrets"
      EOF
    EOT
  }

  # secret_store_name を変更すると新しい名前で作り直されるが、旧名前のリソースは削除されない
  # （孤児化する）。変更時は apply 後に手動削除すること:
  #   kubectl delete clustersecretstore <旧名前> --kubeconfig <kubeconfig パス>
  triggers = {
    vault_release      = length(helm_release.this) > 0 ? helm_release.this[0].id : ""
    eso_release        = var.eso_helm_release_id
    secret_store_name  = var.secret_store_name
    allowed_namespaces = join(",", var.allowed_namespaces)
    auth_backend_path  = var.vault_kubernetes_auth_backend_path
  }

  depends_on = [helm_release.this, terraform_data.eso_dependency]
}

resource "terraform_data" "eso_dependency" {
  input = var.eso_helm_release_id
}
