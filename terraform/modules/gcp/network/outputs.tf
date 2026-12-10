# ============================================================
# VPC Network
# ============================================================

output "network_id" {
  description = "VPC Network ID"
  value       = google_compute_network.main.id
}

output "network_self_link" {
  description = "VPC Network self link（他モジュールからの参照用）"
  value       = google_compute_network.main.self_link
}

# ============================================================
# Subnetworks
# ============================================================

output "private_subnet_id" {
  description = "private サブネット ID（GKE ノードプール配置先）"
  value       = google_compute_subnetwork.private.id
}

output "private_subnet_cidr" {
  description = "private サブネットの CIDR。契約①の platform.network.cluster_cidr に渡す。var.private_subnet_cidr ではなく実リソースの ip_cidr_range を返すため、本モジュールが CIDR を加工しても契約の値が乖離しない。"
  value       = google_compute_subnetwork.private.ip_cidr_range
}

output "private_subnet_self_link" {
  description = "private サブネット self link"
  value       = google_compute_subnetwork.private.self_link
}

output "data_subnet_id" {
  description = "data サブネット ID（Cloud SQL の PSC コンシューマエンドポイントを配置する）。"
  value       = google_compute_subnetwork.data.id
}

output "data_subnet_cidr" {
  description = "data サブネットの CIDR。契約①の platform.network.database_egress_cidrs に渡す（DB 宛 egress の destination）。var.data_subnet_cidr ではなく実リソースの ip_cidr_range を返すため、本モジュールが CIDR を加工しても契約の値が乖離しない。PSC コンシューマの内部アドレスはこのレンジから払い出される。将来 Memorystore / Filestore 等を同サブネットに PSC 接続する場合はレンジ全体が egress に含まれるため、粒度の再検討が必要になる。"
  value       = google_compute_subnetwork.data.ip_cidr_range
}

output "gke_pods_range_name" {
  description = "GKE Pod 用 Secondary IP Range 名（kubernetes-cluster モジュールで使用）"
  value       = "${local.name_prefix}-pods"
}

output "gke_services_range_name" {
  description = "GKE Service 用 Secondary IP Range 名（kubernetes-cluster モジュールで使用）"
  value       = "${local.name_prefix}-services"
}

# ============================================================
# Cloud NAT
# ============================================================

output "nat_external_ip" {
  description = "Cloud NAT の出口 IP（MANUAL_ONLY の静的 IP）。GKE コントロールプレーンの許可リスト（master_authorized_networks）に /32 で追加する。"
  value       = google_compute_address.nat.address
}

# ============================================================
# Private Service Connect（Cloud SQL コンシューマ）
# ============================================================

output "psc_consumer_addresses" {
  description = "PSC コンシューマの内部アドレスのマップ（キー: psc_consumer_endpoints と同じ論理名）。契約①の platform_secrets.database_endpoints に渡す、アプリが実際に接続する先。google_compute_address ではなく google_compute_forwarding_rule のキーを基準にする: アドレスの払い出しは forwarding rule の作成と独立しており、address だけを見ると forwarding rule が無くても（未確立でも）非空の値を返してしまう。"
  value       = { for k, v in google_compute_forwarding_rule.psc_consumer : k => google_compute_address.psc_consumer[k].address }
}

# ============================================================
# 踏み台 VM
# ============================================================

output "bastion_instance_name" {
  description = "踏み台 VM 名。gcloud compute ssh --tunnel-through-iap の --instance に使用する。"
  value       = google_compute_instance.bastion.name
}

output "bastion_zone" {
  description = "踏み台 VM のゾーン。gcloud compute ssh の --zone に使用する。"
  value       = google_compute_instance.bastion.zone
}

output "bastion_service_account_email" {
  description = "踏み台専用 SA のメールアドレス。Vault の GCP auth method（operator role）が bound_service_accounts として参照する。"
  value       = google_service_account.bastion.email
}
