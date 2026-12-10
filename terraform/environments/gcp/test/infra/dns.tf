# Kong 公開ドメインの権威ゾーン。AWS test（terraform/environments/aws/test/infra/dns.tf）と
# 同じ層の分け方にする: ゾーンは infra 層、レコードは Kong の LB アドレスに依存するため
# kubernetes 層（ゾーン名は kong_zone_name output 経由で読ませる）。
#
# 親ゾーン example.com は AWS Route53（AWS test / staging の親ゾーンと同じ、アカウント
# AWS アカウント）にあるため、NS 委任は apply 後に手動で行う（README「人手の作業」）。
#
# ⚠️ 委任は「外から到達できるか」ではなく「名前で引けるか」だけを決める。Kong の L4 LB は
# インターネット向けで送信元制限を持たない（kubernetes/test/kong の overlay に
# loadBalancerSourceRanges は無い）ため、HTTPRoute が attach された時点で、委任前でも
# LB の IP に Host ヘッダーを付ければ到達する。GCP test で公開口が実際に開くのは
# 委任のときではなく kubernetes 層の apply のとき（AWS test と同じ公開の仕方）。
#
# CI の apply SA が dns.managedZones.create を持つのは global/gcp の ci_apply_permissions
# 経由。あの層は CI から apply しないため、このファイルより先にローカル apply が要る。
resource "google_dns_managed_zone" "kong" {
  name        = "my-infra-${local.environment}-kong"
  dns_name    = "${var.base_domain}."
  description = "Kong 外部公開用の権威ゾーン"
  visibility  = "public"

  labels = {
    environment = local.environment
    managed_by  = "terraform"
    project     = "infra"
    component   = "kong-external-dns"
  }

  # ゾーンを作り直すとネームサーバーが変わり、親ゾーン側の委任を手で入れ直すまで
  # 名前解決が止まる。環境を作り直してもゾーンだけは残す（AWS test と同じ判断）。
  # 意図して消すときは、このブロックを外すコミットを経由させる。
  lifecycle {
    prevent_destroy = true
  }

  # module.database と同じ理由（API 有効化前に作ろうとして落ちるのを防ぐ）。
  depends_on = [google_project_service.required]
}
