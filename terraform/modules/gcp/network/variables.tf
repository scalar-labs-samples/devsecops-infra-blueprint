variable "project_id" {
  description = "GCP プロジェクト ID"
  type        = string
}

variable "region" {
  description = "GCP リージョン（例: asia-northeast1）"
  type        = string
}

variable "environment" {
  description = "環境名（test / staging）"
  type        = string

  validation {
    condition     = contains(["test", "staging"], var.environment)
    error_message = "environment は 'test' または 'staging' のみ指定できます。"
  }
}

variable "private_subnet_cidr" {
  description = "private サブネット CIDR（GKE ノードプール用）。例: 10.0.0.0/20"
  type        = string

  validation {
    condition     = can(cidrhost(var.private_subnet_cidr, 0))
    error_message = "private_subnet_cidr は有効な CIDR 形式で指定してください。"
  }
}

variable "data_subnet_cidr" {
  description = "data サブネット CIDR（Cloud SQL の PSC コンシューマエンドポイント用）。例: 10.0.16.0/24"
  type        = string

  validation {
    condition     = can(cidrhost(var.data_subnet_cidr, 0))
    error_message = "data_subnet_cidr は有効な CIDR 形式で指定してください。"
  }
}

variable "gke_pods_cidr" {
  description = "GKE Pod 用 Secondary IP Range CIDR（private サブネットに紐付け）。例: 10.1.0.0/16"
  type        = string

  validation {
    condition     = can(cidrhost(var.gke_pods_cidr, 0))
    error_message = "gke_pods_cidr は有効な CIDR 形式で指定してください。"
  }
}

variable "gke_services_cidr" {
  description = "GKE Service 用 Secondary IP Range CIDR（private サブネットに紐付け）。例: 10.2.0.0/20"
  type        = string

  validation {
    condition     = can(cidrhost(var.gke_services_cidr, 0))
    error_message = "gke_services_cidr は有効な CIDR 形式で指定してください。"
  }
}

# ============================================================
# Cloud SQL PSC 変数
# ============================================================

variable "psc_consumer_endpoints" {
  description = "PSC コンシューマエンドポイントを作る対象のマップ。キーはインスタンスの論理名（modules/gcp/database の instances と同じキー）、値は対象 Cloud SQL インスタンスの psc_service_attachment_link（同モジュールの psc_service_attachment_link output）。値そのものは forwarding rule の target にのみ使う。依存の向きを network → database に保つため、database モジュールはこの変数を参照しない。default を持たせない: 呼び出し元が渡し忘れると空 map で plan が黙って成功し、Cloud SQL は PSC で作られるのに到達経路が存在しない構成になる。"
  type        = map(string)
}

# ============================================================
# 踏み台 VM 変数
# ============================================================

variable "bastion_machine_type" {
  description = "踏み台 VM のマシンタイプ。kubectl 実行のみのため最小サイズで十分。"
  type        = string
  default     = "e2-micro"
  # 変更すると apply が踏み台 VM を停止・再起動する（allow_stopping_for_update = true）。
  # 踏み台経由の kubectl / psql セッションは切れる。
}

variable "bastion_zone" {
  description = "踏み台 VM を配置するゾーン（例: asia-northeast1-a）。デフォルトは region-a。"
  type        = string
  default     = null
}

variable "bastion_resource_policies" {
  description = "踏み台 VM に付けるリソースポリシーの self_link（インスタンススケジュール）。GCE の制約で 1 個まで。"
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.bastion_resource_policies) <= 1
    error_message = "bastion_resource_policies は 1 個まで（GCE は VM 1 台につきインスタンススケジュール 1 個）。"
  }
}

variable "iap_members" {
  description = "IAP TCP フォワーディング経由で踏み台 VM への SSH を許可するメンバーリスト。例: [\"user:alice@example.com\", \"group:devops@example.com\"]"
  type        = list(string)

  validation {
    condition     = length(var.iap_members) > 0
    error_message = "iap_members は 1 つ以上指定してください。"
  }
}

variable "instance_creator_members" {
  description = "踏み台 VM を作成するプリンシパルのリスト（例: [\"serviceAccount:ci-apply@project.iam.gserviceaccount.com\"]）。踏み台 SA への roles/iam.serviceAccountUser（actAs）を付与する。CI apply SA 等、VM 作成権限が必要なプリンシパルを渡すこと。"
  type        = list(string)
  default     = []
}

variable "enable_vpc_flow_logs" {
  description = "private / data サブネットの VPC Flow Logs を有効にするか。ログは Cloud Logging に出る（保持期間は Log Sink の送り先のバケットで決める）。"
  type        = bool
  default     = false
}

variable "flow_logs_aggregation_interval" {
  description = "VPC Flow Logs の集約間隔。enable_vpc_flow_logs = true のときだけ使う。"
  type        = string
  default     = "INTERVAL_5_SEC"

  validation {
    condition     = contains(["INTERVAL_5_SEC", "INTERVAL_30_SEC", "INTERVAL_1_MIN", "INTERVAL_5_MIN", "INTERVAL_10_MIN", "INTERVAL_15_MIN"], var.flow_logs_aggregation_interval)
    error_message = "flow_logs_aggregation_interval は INTERVAL_5_SEC / 30_SEC / 1_MIN / 5_MIN / 10_MIN / 15_MIN のいずれかにしてください。"
  }
}

variable "flow_logs_sampling" {
  description = "VPC Flow Logs のサンプリング率（0.0〜1.0）。AWS の traffic_type = ALL に揃えて既定は 1.0（二次サンプリングを掛けない。GCP の一次サンプリングは別で、全接続は保証されない）。"
  type        = number
  default     = 1.0

  validation {
    condition     = var.flow_logs_sampling > 0 && var.flow_logs_sampling <= 1
    error_message = "flow_logs_sampling は 0 より大きく 1.0 以下にしてください。"
  }
}
