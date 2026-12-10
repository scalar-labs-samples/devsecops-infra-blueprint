# ============================================================
# GKE クラスター
# ============================================================

output "cluster_id" {
  description = "GKE クラスター ID"
  value       = google_container_cluster.main.id
}

output "cluster_name" {
  description = "GKE クラスター名"
  value       = google_container_cluster.main.name
}

output "cluster_endpoint" {
  description = "GKE API サーバーエンドポイント（kubernetes/helm プロバイダーの host に指定）"
  value       = "https://${google_container_cluster.main.endpoint}"
  sensitive   = true
}

output "cluster_ca_certificate" {
  description = "GKE クラスター CA 証明書（base64 エンコード済み。kubernetes プロバイダーの cluster_ca_certificate に指定）"
  value       = google_container_cluster.main.master_auth[0].cluster_ca_certificate
  sensitive   = true
}

output "kubernetes_version" {
  description = "GKE コントロールプレーンの Kubernetes バージョン（master_version）。ノードプールの版は含まない。マイナー版を上げた直後は、ノードプールがこれより古いことがある"
  value       = google_container_cluster.main.master_version
}

# ============================================================
# Node Pool
# ============================================================

output "node_group_names" {
  description = "App Node Pool 名のマップ（キー: node_groups のキー）"
  value       = { for k, np in google_container_node_pool.app : k => np.name }
}

output "node_network_tag" {
  description = "全ノードプールに付与されるネットワークタグ。モジュール外でノードプールや firewall rule を作る場合は、名前を組み立て直さずこの値を参照すること。"
  value       = local.node_network_tag
}

# ============================================================
# Workload Identity
# ============================================================

output "workload_identity_emails" {
  description = "Workload Identity GSA のメールアドレスマップ（キー: workload_identities のキー）。Pod の iam.gke.io/gcp-service-account アノテーションに指定する。"
  value       = { for k, sa in google_service_account.workload : k => sa.email }
}

output "service_cidr" {
  description = "GKE クラスターの Service CIDR（Secondary IP Range から実際に割り当てられた値）。kubernetes レイヤーの NetworkPolicy で Kubernetes API サーバー egress 許可に使用する。"
  value       = google_container_cluster.main.services_ipv4_cidr
}

output "api_server_cidrs" {
  description = "API サーバー egress 許可用 CIDR。private nodes 無効時は空リスト。"
  # enable_private_nodes = false だと provider は null ではなく "" を返すため compact() で正規化。
  value = compact([try(google_container_cluster.main.private_cluster_config[0].master_ipv4_cidr_block, "")])

  precondition {
    # compact() は "" も null も落とすため、enable_private_nodes = true なのに provider が
    # CIDR を返さなかった異常（本来あるはずの値の欠落）も黙って [] になる。[] は消費側
    # （modules/kubernetes/scalardb）で「NetworkPolicy の許可ルールを作らない」に倒れるため、
    # plan は緑のまま実行時（ScalarDB のメンバーシップ探索）にしか壊れない。
    condition     = !var.enable_private_nodes || length(compact([try(google_container_cluster.main.private_cluster_config[0].master_ipv4_cidr_block, "")])) > 0
    error_message = "enable_private_nodes = true なのに control plane の CIDR が取得できませんでした。空のまま返すと NetworkPolicy の API サーバー許可ルールが生成されず、実行時にしか壊れません。"
  }
}

output "vertical_pod_autoscaling_enabled" {
  description = "GKE 組み込みの VPA が有効か（= VerticalPodAutoscaler CRD があるか）。変数ではなくクラスタの属性から取るので、apply 済みの実態を返す。"
  value       = try(google_container_cluster.main.vertical_pod_autoscaling[0].enabled, false)
}
