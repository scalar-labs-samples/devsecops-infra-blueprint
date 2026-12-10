variable "enabled" {
  description = "Service を読むかどうか。false なら API を叩かず、address は空・diagnosis は「無効で呼ばれている」を返す。呼び出し側は DNS レコードを作る条件（base_domain が非空）と同じ式を渡すこと。"
  type        = bool
}

variable "address_kind" {
  description = "LB アドレスの種類。AWS の NLB はホスト名（hostname）、GKE の L4 LB は IP（ipv4）を status に入れる。どちらを読むかで実在検査の形も変わる。"
  type        = string

  validation {
    condition     = contains(["ipv4", "hostname"], var.address_kind)
    error_message = "address_kind は ipv4 か hostname のどちらか（指定値: ${var.address_kind}）。"
  }
}

variable "namespace" {
  description = "Kong の DataPlane ingress Service が居る namespace。"
  type        = string
  default     = "kong"
}

variable "gateway_name" {
  description = "対象の Gateway 名（gateway.networking.k8s.io/gateway-name ラベルの値）。kubernetes/<env>/kong の Gateway の metadata.name と一致させること。"
  type        = string
  default     = "kong"
}

variable "failure_hint" {
  description = "diagnosis の末尾に足す環境固有の案内（手順書の該当フェーズなど）。空なら何も足さない。"
  type        = string
  default     = ""
}
