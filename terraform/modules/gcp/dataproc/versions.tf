terraform {
  # variable validation の他オブジェクト参照（var.analytics_server_host）: 1.9+。
  # 呼び出す環境 root は "= 1.14.8" で固定している。
  required_version = ">= 1.9"
}
