# Gateway API（standard channel）CRD
#
# kong-operator chart は Gateway API CRD（Gateway, HTTPRoute, ReferenceGrant 等）を
# 同梱しているが、Helm は CRD を helm install 時にしか入れず upgrade では更新しない仕様のため、
# chart をバージョンアップしても同梱 CRD が古いまま残り続ける。
# disaster-recovery.sh の EKS 再作成手順では helm template --include-crds で
# この古い同梱 CRD を --force-conflicts で強制投入してしまうため、kong-operator の
# 要求バージョンと食い違いクラッシュする事故が実際に起きた。
# そのため、公式リリースの CRD を明示バージョンで常に上書きし直す。
#
# kong モジュールより先に適用すること（重要）:
# CRD は namespace を持たない cluster スコープのリソースなので kong-operator の
# インストールより先に用意できる。先に正しい CRD を入れておけば、Helm は
# 「CRD が既に存在するなら install 時も何もしない」仕様のため、chart 同梱の
# 古い CRD がそもそも投入されず、kong-operator は初回起動から正しい CRD の上で
# 動く。呼び出し側で module.kubernetes_kong の depends_on にこのモジュールを
# 含めること。
#
# 環境ごとの役割の違い:
#   test:    このモジュールが CRD 管理の唯一の手段（従来通り）。
#   staging: GatewayClass/Gateway/HTTPRoute と同じ ArgoCD Application
#            (kubernetes/staging/base/apps/app-gateway-api-crds.yaml) が継続的な「正」。
#            このモジュールは terraform apply のたびに走る起動直前の安全網としてのみ
#            併用する（kubectl apply --server-side は冪等なので二重適用でも壊れない）。
#            理由の詳細は同 YAML のコメントを参照。
resource "null_resource" "gateway_api_crds" {
  count = var.enabled ? 1 : 0

  # triggers を version だけにすると、disaster-recovery.sh が外部で CRD を
  # 古いバージョンに書き戻しても gateway_api_version 自体は変わらないため
  # Terraform が差分なしと判断し local-exec を再実行しない（直したい事故を
  # 再現してしまう）。kubectl apply --server-side は冪等なので、常に実行して
  # 実クラスターの状態に依存しないようにする。
  # 副作用: timestamp() は毎回値が変わるため、実際には何も変わっていなくても
  # terraform plan は常にこのリソースの置換を表示する（意図した挙動であり、
  # 「差分が消えないバグ」ではない）。
  triggers = {
    always_run = timestamp()
  }

  provisioner "local-exec" {
    command = <<-EOT
      kubectl apply --kubeconfig ${var.kubeconfig_path} --server-side --force-conflicts -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v${var.gateway_api_version}/standard-install.yaml
      kubectl wait --kubeconfig ${var.kubeconfig_path} --for=condition=established --timeout=60s \
        crd/referencegrants.gateway.networking.k8s.io \
        crd/httproutes.gateway.networking.k8s.io \
        crd/gateways.gateway.networking.k8s.io \
        crd/gatewayclasses.gateway.networking.k8s.io
    EOT
  }
}
