# ============================================================
# Velero（クラスターバックアップ）
# ============================================================
# chart: vmware-tanzu/velero
# バックアップ対象: 全 Namespace の K8s リソース + Volume（CSI スナップショット経由）
# スケジュール: 日次（デフォルト 01:00 UTC）
# ストレージバックエンド固有の設定は values-storage-{var.object_storage.backend}.yaml を参照
# リストア: velero restore create --from-backup <backup-name>

locals {
  snapshot_controller_namespace = "snapshot-controller"

  velero_values = concat(
    [
      templatefile("${path.module}/../../../charts/velero/values.yaml", {
        SCHEDULE = var.schedule
        TTL      = var.ttl
      }),
      # 新しい backend を追加する際は values-storage-*.yaml の新規作成に加え、
      # object_storage.config が渡すキーをそのテンプレートに合わせて見直すこと。
      # config のキーはテンプレート側の参照名に合わせて大文字化して渡す（素通し）。
      # 必要なキーの欠落はテンプレート側の未定義変数参照として plan が検出する。
      # merge() は後勝ちなので、config を先・モジュール所有キーを後に置く
      # （素通しが BUCKET_NAME / PLUGIN_VERSION を上書きできないようにする）。
      templatefile("${path.module}/../../../charts/velero/values-storage-${var.object_storage.backend}.yaml", merge(
        { for k, v in var.object_storage.config : upper(k) => v },
        { BUCKET_NAME = var.object_storage.name },
        { PLUGIN_VERSION = var.plugin_version },
      )),
    ],
    [for f in var.extra_values_files : file(f)],
    # kubectl.labels は helm フックの upgrade-crds Job に付く（upgrade のたびに Pod が作られる）。
    [yamlencode({
      podLabels = merge({ app = "velero" }, var.pod_labels)
      kubectl   = { labels = merge({ app = "velero-upgrade-crds" }, var.pod_labels) }
    })]
  )

  # velero namespace に置かれる Secret を 2 種類に保つための検査（下の precondition）。
  #
  #   sh.helm.release.v1.velero.v*  Helm release Secret
  #   velero-repo-credentials       Kopia リポジトリの暗号鍵。deployNodeAgent とは無関係に
  #                                 Velero サーバーが起動時に必ず作る（v1.18.1 の
  #                                 pkg/cmd/server/server.go の run() が initRepoManager() を
  #                                 無条件に呼び、pkg/repository/keys/keys.go の
  #                                 EnsureCommonRepositoryKey が無ければ Create する）。
  #                                 中身は固定文字列 static-passw0rd。
  #
  # 防ぐのは 3 種類目、chart が作る認証情報 Secret（templates/secret.yaml は
  # credentials.useSecret && !existingSecret のとき作る）。このモジュールは
  # Workload Identity / IRSA でクラウドへ渡す前提なので、静的な認証情報 Secret は
  # どの環境でも要らない。
  #
  # 「useSecret: true と書いた行」を探す拒否リストにはしない。chart 12.0.2 の既定が
  # true なので、values-storage-*.yaml の useSecret: false を消すと true はどこにも
  # 現れないまま Secret ができて素通りする。helm と同じ後勝ちで実効値を出し、
  # false であることを要求する。
  velero_use_secret_settings = [
    for v in local.velero_values : yamldecode(v).credentials.useSecret
    if can(yamldecode(v).credentials.useSecret)
  ]

  velero_use_secret_effective = (
    length(local.velero_use_secret_settings) > 0
    ? local.velero_use_secret_settings[length(local.velero_use_secret_settings) - 1]
    : true # どの values も設定していなければ chart の既定 true が効く
  )

  # 解釈できなかった values を「合格」に流さない。実効値の判定ができないこと自体を落とす。
  velero_unparsable_values = [for v in local.velero_values : v if !can(yamldecode(v))]
}

resource "helm_release" "velero" {
  count = var.enabled ? 1 : 0

  name       = "velero"
  repository = "https://vmware-tanzu.github.io/helm-charts"
  chart      = "velero"
  namespace  = var.namespace
  version    = var.chart_version

  create_namespace = true

  atomic          = true
  cleanup_on_fail = true
  timeout         = 600

  # atomic = true + cleanup_on_fail = true の組み合わせで install/upgrade 失敗時に自動ロールバックする。
  # ただし Helm は CRD を削除しない仕様のため、ロールバック後も CRD が残存する。
  # 再 apply 時に "CRD already exists" エラーで詰まった場合は以下を実行してから再試行すること:
  #
  #   kubectl get crd -o name | grep velero.io | xargs kubectl delete

  values = local.velero_values

  lifecycle {
    precondition {
      condition     = length(local.velero_unparsable_values) == 0
      error_message = "velero に渡す values に YAML として解釈できないものがあります。credentials.useSecret の実効値を判定できないため plan を止めます（extra_values_files に複数ドキュメントの YAML を渡していないか確認してください）。"
    }

    precondition {
      condition     = local.velero_use_secret_effective == false
      error_message = "velero の values の実効 credentials.useSecret が false ではありません（chart 12.0.2 の既定は true）。true だと chart が velero namespace に認証情報 Secret を作りますが、このモジュールは Workload Identity / IRSA で渡す前提です。静的な認証情報が必要になった場合は、GCP test では terraform/environments/gcp/test/kubernetes/ci-plan-rbac.tf の ci_plan_refresh_release_namespaces から \"velero\" を外すかどうかも先に判断してください（plan(refresh) SA がこの namespace の Secret を namespace 単位で読むため）。"
    }
  }

  dynamic "set" {
    for_each = var.service_account_annotations
    content {
      name  = "serviceAccount.server.annotations.${replace(set.key, ".", "\\.")}"
      value = set.value
    }
  }
}

# ============================================================
# CSI スナップショット前提コンポーネント
# ============================================================
# VolumeSnapshot* CRD（chart の crds/ にあり uninstall でも消えない）と snapshot-controller を導入する。
# EKS マネージドアドオン aws-ebs-csi-driver はこれらを同梱しないため別途必要。
# VolumeSnapshotClass は CRD 登録後でないと terraform plan が失敗するため、
# このリリースを先に apply する必要がある。
#
# ⚠️ このリリースと helm_release.velero は、DR 中だけ scripts/disaster-recovery.sh も
# 同じ名前で helm install する（DR では Vault が無く k8s terraform を回せないため）。
# version / namespace / set の値を変えたら、DR スクリプトが同じ値を読めるかを確認すること
# ―― スクリプト側は require_hcl_attr でこのファイルと variables.tf から読んでおり、
# 書式（locals の名前・resource ラベル・属性名）を変えると die して DR が止まる。
resource "helm_release" "snapshot_controller" {
  count = var.enabled ? 1 : 0

  name       = "snapshot-controller"
  repository = "https://piraeus.io/helm-charts/"
  chart      = "snapshot-controller"
  # kube-system に置くと GCP の plan(refresh) SA に kube-system の全 Secret 読み取りが要る
  namespace        = local.snapshot_controller_namespace
  create_namespace = true
  version          = "4.0.0"

  atomic          = true
  cleanup_on_fail = true
  timeout         = 300

  set {
    name  = "controller.replicaCount"
    value = "1"
  }

  # chart 4.0.0 の既定は resources: {} / nodeSelector: {}（helm show values で実測）。
  # そのままだと BestEffort で node 逼迫時に最初に退去し、app プール（GCP test は Spot）
  # にも載りうる。VolumeSnapshot の作成主体なので velero 本体と同じ system プールに置く。
  # node-role: system ラベルは AWS test / staging（tfvars の node group labels）と
  # GCP test（modules/gcp/kubernetes-cluster の system プール）の双方にある。
  set {
    name  = "controller.nodeSelector.node-role"
    value = "system"
  }

  set {
    name  = "controller.resources.requests.cpu"
    value = "10m"
  }

  set {
    name  = "controller.resources.requests.memory"
    value = "32Mi"
  }

  set {
    name  = "controller.resources.limits.cpu"
    value = "100m"
  }

  set {
    name  = "controller.resources.limits.memory"
    value = "128Mi"
  }

  # scripts/disaster-recovery.sh の --set controller.podLabels.* と同値に保つ。
  dynamic "set" {
    for_each = merge({ app = "snapshot-controller" }, var.pod_labels)
    content {
      name  = "controller.podLabels.${replace(set.key, ".", "\\.")}"
      value = set.value
      type  = "string"
    }
  }
}

# CSI スナップショット用 VolumeSnapshotClass
# Velero が VolumeSnapshot を作成する際に使用するクラス
# driver は呼び出し元から渡す（AWSでは aws-ebs-csi-driver アドオンが提供する ebs.csi.aws.com を指定）
resource "null_resource" "velero_volume_snapshot_class" {
  count = var.enabled ? 1 : 0

  triggers = {
    # name をキーに含めることで、この値の変更（"velero-csi-aws-ebs" -> "velero-csi" の
    # 移行を含む）自体が force replace を発火させる。command 文字列内のリテラル変更だけでは
    # このリソースは diff を持たず、provisioner が再実行されないため。
    name            = "velero-csi"
    driver          = var.csi_snapshot_driver
    deletionPolicy  = "Delete"
    kubeconfig_path = var.kubeconfig_path
  }

  provisioner "local-exec" {
    command = <<-EOT
      kubectl apply --kubeconfig ${self.triggers.kubeconfig_path} -f - <<'YAML'
      apiVersion: snapshot.storage.k8s.io/v1
      kind: VolumeSnapshotClass
      metadata:
        name: ${self.triggers.name}
        labels:
          velero.io/csi-volumesnapshot-class: "true"
      driver: ${self.triggers.driver}
      deletionPolicy: ${self.triggers.deletionPolicy}
      YAML
    EOT
  }

  # triggers へのキー追加・変更はこのリソースの force replace を招き、destroy 側は
  # 旧 state の self を参照するため kubeconfig_path が無い場合がある。掃除目的の
  # 処理なので、失敗しても apply 全体を止めないようにする。
  # self.triggers.kubeconfig_path が無いと式の評価自体がエラーになり on_failure が
  # 効かないため、try() で欠落時は空文字にフォールバックさせる（この場合 kubectl
  # コマンド自体が失敗するが、それは on_failure = continue で吸収される）。
  #
  # 削除対象は self.triggers.name（force replace 前の旧 state の値）。旧 state に
  # name キーが無い場合は "velero-csi-aws-ebs"
  # にフォールバックする。固定値ではなく state 実名を参照することで、移行後に
  # destroy / enabled=false / driver 変更等で再度 force replace が起きても、
  # そのとき実際にクラスターに存在する名前を消せる（固定だと移行後は恒久的に
  # no-op になり、"velero-csi" が孤児として残る）。
  #
  # TODO: このフォールバックは 移行用の一時的な経過措置。aws/staging・aws/test
  # 双方で name キー入りの state に force replace 済みになった後は、
  # try(self.triggers.name, "velero-csi-aws-ebs") を self.triggers.name に戻してよい
  # （旧 state を持つ環境が無くなればフォールバックは到達しないコードになるため）。
  provisioner "local-exec" {
    when       = destroy
    on_failure = continue
    command    = "kubectl --kubeconfig ${try(self.triggers.kubeconfig_path, "")} delete volumesnapshotclass ${try(self.triggers.name, "velero-csi-aws-ebs")} --ignore-not-found --timeout=60s"
  }

  # GCP は kubeconfig_path に毎 apply 置換される terraform_data の output を渡すため、
  # 無視しないと毎回置換され VolumeSnapshotClass が消されて作り直される。
  # 代償: パスだけ変えても state の値は古いまま残り、destroy 時の kubectl は旧パスを読む。
  lifecycle {
    ignore_changes = [triggers["kubeconfig_path"]]
  }

  depends_on = [helm_release.snapshot_controller]
}
