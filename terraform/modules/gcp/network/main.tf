locals {
  name_prefix = "my-infra-${var.environment}"
  labels = {
    environment = var.environment
    managed_by  = "terraform"
    project     = "infra"
  }

  # bastion GSA は production で余白 1 文字。
  known_environments     = toset(concat(["test", "staging", "production"], [var.environment]))
  bastion_sa_account_ids = { for env in local.known_environments : env => "my-infra-${env}-bastion" }
  bastion_sa_account_id_violations = [
    for env, name in local.bastion_sa_account_ids :
    "${env} → \"${name}\"（${length(name)} 文字）"
    if !(can(regex("^[a-z][-a-z0-9]*[a-z0-9]$", name)) && length(name) >= 6 && length(name) <= 30)
  ]
}

# ============================================================
# VPC Network
# ============================================================

resource "google_compute_network" "main" {
  name                    = "${local.name_prefix}-network"
  auto_create_subnetworks = false
  project                 = var.project_id
}

# ============================================================
# Subnetworks
# ============================================================

# GKE ノードプール用サブネット（Secondary IP Range で Pod/Service アドレスを管理）
resource "google_compute_subnetwork" "private" {
  name          = "${local.name_prefix}-subnet-private"
  network       = google_compute_network.main.id
  ip_cidr_range = var.private_subnet_cidr
  region        = var.region
  project       = var.project_id

  # GKE VPC-native クラスター用 Secondary IP Range
  secondary_ip_range {
    range_name    = "${local.name_prefix}-pods"
    ip_cidr_range = var.gke_pods_cidr
  }

  secondary_ip_range {
    range_name    = "${local.name_prefix}-services"
    ip_cidr_range = var.gke_services_cidr
  }

  # Private Google Access: Cloud API（GCR/AR 等）に外部 IP なしでアクセス可能にする
  private_ip_google_access = true

  # VPC Flow Logs（Cloud Logging の compute.googleapis.com/vpc_flows）。
  # AWS の VPC Flow Logs（traffic_type = ALL）に揃えてサンプリング 1.0（GCP の一次サンプリングは別で、全接続は保証されない）。保持は呼び出し側の Log Sink が決める。
  dynamic "log_config" {
    for_each = var.enable_vpc_flow_logs ? [1] : []
    content {
      aggregation_interval = var.flow_logs_aggregation_interval
      flow_sampling        = var.flow_logs_sampling
      metadata             = "INCLUDE_ALL_METADATA"
    }
  }
}

# Cloud SQL の PSC（Private Service Connect）コンシューマエンドポイント
# （google_compute_address.psc_consumer）を配置するサブネット。
# AWS の RDS サブネットグループに相当する枠として確保していたが、PSA から PSC へ
# 移行したことで実際の consumer を持つようになった。
resource "google_compute_subnetwork" "data" {
  name          = "${local.name_prefix}-subnet-data"
  network       = google_compute_network.main.id
  ip_cidr_range = var.data_subnet_cidr
  region        = var.region
  project       = var.project_id

  private_ip_google_access = true

  dynamic "log_config" {
    for_each = var.enable_vpc_flow_logs ? [1] : []
    content {
      aggregation_interval = var.flow_logs_aggregation_interval
      flow_sampling        = var.flow_logs_sampling
      metadata             = "INCLUDE_ALL_METADATA"
    }
  }
}

# ============================================================
# Cloud Router
# ============================================================

# Cloud NAT の前提リソース。BGP は使用しない（NAT 用途のみ）
resource "google_compute_router" "main" {
  name    = "${local.name_prefix}-router"
  network = google_compute_network.main.id
  region  = var.region
  project = var.project_id
}

# ============================================================
# Cloud NAT
# ============================================================

# 出口 IP を固定するための静的 IP。MANUAL_ONLY の nat_ips に渡す。
# AUTO_ONLY のエフェメラル IP のままだと、コントロールプレーンの許可リストや
# CI の到達元 IP 制限に載せた値が NAT の再割り当てで変わりうる。
resource "google_compute_address" "nat" {
  name         = "${local.name_prefix}-nat-ip"
  region       = var.region
  project      = var.project_id
  address_type = "EXTERNAL"
}

# AWS NAT Gateway 相当。MANUAL_ONLY + 静的 IP で出口 IP を固定する。
# private サブネット（GKE ノード・踏み台・Runner）のアウトバウンド SNAT を担当する
# data サブネット（Cloud SQL PSC コンシューマ）は VPC 内部通信のみのため NAT 不要
resource "google_compute_router_nat" "main" {
  name                               = "${local.name_prefix}-nat"
  router                             = google_compute_router.main.name
  region                             = var.region
  project                            = var.project_id
  nat_ip_allocate_option             = "MANUAL_ONLY"
  nat_ips                            = [google_compute_address.nat.self_link]
  source_subnetwork_ip_ranges_to_nat = "LIST_OF_SUBNETWORKS"

  # 枯渇の軸は IP あたりの VM 数ではなく VM あたりのポート数。private nodes 化でノード上の
  # 全 Pod の egress が VM 単位の割り当てを共有する（Pod IP は NIC の alias range）。
  # *.googleapis.com は Private Google Access で NAT を通らないが、kyverno.allowed_images の
  # ghcr.io / docker.io / quay.io / registry.k8s.io 宛は NAT を通る。
  # 動的割り当ては endpoint independent mapping が無効であることが前提（GCP 既定 false）。
  # 既定に依存せず明示する。min / max は 2 の冪であること。
  enable_dynamic_port_allocation      = true
  enable_endpoint_independent_mapping = false
  min_ports_per_vm                    = 64
  max_ports_per_vm                    = 8192

  subnetwork {
    name                    = google_compute_subnetwork.private.self_link
    source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
  }

  # private nodes 化で全ノードの egress が NAT に集約されるため、image pull 失敗時の
  # 切り分け先を NAT に一本化する。ERRORS_ONLY なら正常フローはログに出ない。
  log_config {
    enable = true
    filter = "ERRORS_ONLY"
  }
}

# ============================================================
# Firewall Rules
# ============================================================

# ============================================================
# 踏み台 VM
# ============================================================
# SSH ポートを外部公開せず IAP TCP フォワーディング経由でアクセスする。
# gcloud compute ssh --tunnel-through-iap INSTANCE --zone ZONE
# Azure の az vm run-command / AWS の SSM Session Manager に相当。

# 踏み台専用 SA（デフォルト SA = Editor 相当は使わない、AVD-GCP-0044）。
# VM 内の kubectl は SSH した人ではなくこの SA として認証されるため、
# 付与するロールがそのまま iap_members 全員の実効権限になる。
resource "google_service_account" "bastion" {
  account_id   = "${local.name_prefix}-bastion"
  display_name = "Bastion SA (${var.environment})"
  project      = var.project_id

  lifecycle {
    precondition {
      condition     = length(local.bastion_sa_account_id_violations) == 0
      error_message = "Bastion SA の account_id が GCP の規約（6〜30 文字、英小文字始まり、英数字とハイフンのみ）を満たさない環境があります: ${join("、", local.bastion_sa_account_id_violations)}。name_prefix（my-infra-<environment>）か \"-bastion\" サフィックスを見直してください。"
    }
  }
}

# kubectl での GKE アクセスに必要な最小ロール。cluster-admin 相当は付与しない。
# ただし container.developer はプロジェクト内の全クラスターの Kubernetes API オブジェクトへの
# フルアクセスで、**全 namespace の Secret 読み取りを含む**。このリポジトリは DB 認証情報や
# registry 認証情報を Kubernetes Secret に置いているため、iap_members は実質
# 「クラスター内の全 Secret を読める人」のリストになる。デフォルト SA（Editor 相当）よりは
# 狭いが十分に広い。staging 以降は container.clusterViewer + namespace 単位の RBAC へ絞ること。
resource "google_project_iam_member" "bastion_container_developer" {
  project = var.project_id
  role    = "roles/container.developer"
  member  = "serviceAccount:${google_service_account.bastion.email}"
}

# VM に専用 SA をアタッチするため、VM を作成するプリンシパルに actAs が必要。
# global/gcp は CI apply SA にデフォルト Compute SA の actAs しか与えていない
# （プロジェクト内の全 SA に actAs できる roles/iam.serviceAccountUser を避けるため）。
# 踏み台を専用 SA に移した以上、この SA の actAs をここで明示的に渡さないと
# plan は通って CI の apply だけが権限エラーで落ちる。gitlab-runner モジュールと同じ形。
resource "google_service_account_iam_member" "bastion_sa_creator" {
  for_each = toset(var.instance_creator_members)

  service_account_id = google_service_account.bastion.name
  role               = "roles/iam.serviceAccountUser"
  member             = each.value
}

# 付与直後の actAs は伝播前で通らない。CI の apply ジョブは再試行しないため作成時のみ待つ
# （根拠と限界は modules/gcp/dataproc の同名リソース）。
resource "time_sleep" "bastion_sa_creator" {
  create_duration = "120s"

  triggers = {
    service_account = google_service_account.bastion.email
    creators        = join(",", sort(var.instance_creator_members))
  }

  depends_on = [google_service_account_iam_member.bastion_sa_creator]
}

resource "google_compute_instance" "bastion" {
  name         = "${local.name_prefix}-bastion"
  machine_type = var.bastion_machine_type
  zone         = coalesce(var.bastion_zone, "${var.region}-a")
  project      = var.project_id

  tags = ["bastion"]

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-12"
      size  = 20
      type  = "pd-standard"
    }
  }

  network_interface {
    subnetwork = google_compute_subnetwork.private.id
    # external IP なし（IAP 経由のみ）
  }

  # SA の差し替えは GCP が停止中のインスタンスにしか許さない。この指定が無いと
  # plan は通って apply だけが失敗する（provider が停止を拒否する）。
  # 属性はリソースに残るため、以後 machine_type の変更など停止を要する差分でも
  # apply が踏み台を停止・再起動する。踏み台は Cloud SQL への唯一の入口なので、
  # そういう差分を含む apply は踏み台経由のセッションが切れる前提で流すこと。
  # 外すと将来の SA ローテーションで同じ罠を踏むため残す。
  allow_stopping_for_update = true

  service_account {
    email  = google_service_account.bastion.email
    scopes = ["cloud-platform"]
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  metadata = {
    enable-oslogin = "TRUE"
  }

  labels = local.labels

  resource_policies = var.bastion_resource_policies

  lifecycle {
    prevent_destroy = false
  }

  # bastion_sa_creator と兄弟リソースなので、張らないと両者が並行に適用される。
  # SA の差し替え（停止 → 更新 → 起動）が actAs の付与より先に走ると、plan は通って
  # apply だけが権限エラーで落ち、踏み台が停止したまま残る。gitlab-runner と同じ順序保証。
  # time_sleep 経由で付与 → 伝播待ち → 作成／差し替え の順になる。
  depends_on = [time_sleep.bastion_sa_creator]
}

# IAP TCP フォワーディング用 ingress（踏み台 VM への SSH アクセス）
# 35.235.240.0/20 は GCP の IAP サービス固定レンジ
resource "google_compute_firewall" "iap_ssh" {
  name    = "${local.name_prefix}-fw-iap-ssh"
  network = google_compute_network.main.id
  project = var.project_id

  direction = "INGRESS"
  priority  = 1000

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  source_ranges = ["35.235.240.0/20"]
  target_tags   = ["bastion"]
}

# VPC 内部通信（GKE ノード間・Pod 間・Cloud SQL PSC・Dataproc 等）
# AWS の Security Group intra-VPC ルールに相当
# gke_pods_cidr を含めないと Secondary Range から割り当てられた Pod → DB/Service 間の通信がブロックされる
# gke_services_cidr は意図的に除外: VPC-native では Service（ClusterIP）宛通信の送信元 IP は
# 常に Pod IP（gke_pods_cidr）になるため、IP レベルで gke_services_cidr が送信元になることはない
resource "google_compute_firewall" "internal" {
  name    = "${local.name_prefix}-fw-internal"
  network = google_compute_network.main.id
  project = var.project_id

  direction = "INGRESS"
  priority  = 1000

  allow {
    protocol = "tcp"
  }

  allow {
    protocol = "udp"
  }

  allow {
    protocol = "icmp"
  }

  source_ranges = [
    google_compute_subnetwork.private.ip_cidr_range,
    google_compute_subnetwork.data.ip_cidr_range,
    var.gke_pods_cidr,
  ]
}

# ============================================================
# Private Service Connect（Cloud SQL 用コンシューマエンドポイント）
# ============================================================
# Cloud SQL は PSC 単独構成のため、依存は
# modules/gcp/database の psc_service_attachment_link（値）だけで表現する。
# database モジュール側はこの network モジュールを一切参照しないため、
# 依存の向きは「network → database」の一方向になる。

# コンシューマ側の内部アドレス。Cloud SQL インスタンスごとに1つ作る。
resource "google_compute_address" "psc_consumer" {
  for_each = var.psc_consumer_endpoints

  name         = "${local.name_prefix}-psc-${each.key}"
  region       = var.region
  project      = var.project_id
  subnetwork   = google_compute_subnetwork.data.id
  address_type = "INTERNAL"
}

# サービスアタッチメント（Cloud SQL 側）への forwarding rule。
# target は database モジュールの output（psc_service_attachment_link）を
# 呼び出し元経由でそのまま受け取ったもの。
resource "google_compute_forwarding_rule" "psc_consumer" {
  for_each = var.psc_consumer_endpoints

  name    = "${local.name_prefix}-psc-fwd-${each.key}"
  region  = var.region
  project = var.project_id

  network    = google_compute_network.main.id
  ip_address = google_compute_address.psc_consumer[each.key].id

  load_balancing_scheme = ""
  target                = each.value
}

# PSC 接続の確立は postcondition ではなく check（Warning 止まり）で見る。
#
# このモジュールは共有 root（現状の呼び出し元は environments/gcp/test/infra の
# 1箇所のみ）から呼ばれる前提で、その root は他の GCP 系変更の
# terraform_gcp_infra_plan と main push のドリフト検出を共有している。
# postcondition（lifecycle）は評価に失敗すると plan 自体を止める。PSC 接続は
# producer 側（Cloud SQL）の自動承認を経由するため、forwarding rule 作成直後は
# ACCEPTED に達さず PENDING のままの
# ことがある。postcondition のままだと、この間 terraform_gcp_infra_apply
# （needs: terraform_gcp_infra_plan）まで止まり、この root に無関係な変更の
# plan も巻き添えで赤くなる。check の assert 失敗は Warning に留まり exit 0 で
# 進むため、この共有 root を塞がない。強制力は「apply 後チェックリスト」
# （README）の手動確認に委ねる。
check "psc_connection_status" {
  assert {
    condition = alltrue([
      for k, v in google_compute_forwarding_rule.psc_consumer : v.psc_connection_status == "ACCEPTED"
    ])
    error_message = "PSC 接続が ACCEPTED になっていないインスタンスがあります: ${join(", ", [
      for k, v in google_compute_forwarding_rule.psc_consumer : "${k}(${v.psc_connection_status})"
      if v.psc_connection_status != "ACCEPTED"
    ])}。Cloud SQL 側の allowed_consumer_projects を確認するか、少し待って terraform plan を再実行してください。"
  }
}

# ============================================================
# IAP IAM バインディング
# ============================================================
# iap_members に指定したアカウントに IAP TCP フォワーディング・OS Login・SA 利用権限を付与する。
# iap_members は必須（validation で空リスト不可）のため count は不要。

resource "google_iap_tunnel_instance_iam_binding" "bastion" {
  project  = var.project_id
  zone     = google_compute_instance.bastion.zone
  instance = google_compute_instance.bastion.name
  role     = "roles/iap.tunnelResourceAccessor"
  members  = var.iap_members
}

# OS Login による SSH ログインに必要。付与しないとトンネルは張れても SSH 認証で弾かれる。
resource "google_project_iam_member" "bastion_os_login" {
  for_each = toset(var.iap_members)

  project = var.project_id
  role    = "roles/compute.osLogin"
  member  = each.value
}

# 踏み台 VM が SA を持つため、OS Login 時に SA の利用権限が必要。
resource "google_service_account_iam_member" "bastion_sa_user" {
  for_each = toset(var.iap_members)

  service_account_id = google_service_account.bastion.name
  role               = "roles/iam.serviceAccountUser"
  member             = each.value
}
