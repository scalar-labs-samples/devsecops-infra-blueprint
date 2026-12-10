# ScalarDB Analytics Server の内部 LoadBalancer 用に IP を予約する。
# IP を先に決めておくと、Dataproc の analytics_server_host を infra 層の apply 1 回で渡せる。
# 予約 IP を使う内部 LoadBalancer Service は kubernetes 層のモジュールが作る。
# 有効化は、infra を先に true で apply し、その後 kubernetes 層を true にする。
# 無効化は kubernetes 層を先に false で apply してから infra を false にする。逆順だと Service が
# 使用中の IP を消しに行き、Dataproc が有効なら analytics_server_host が "" に戻って再作成も走る。
resource "google_compute_address" "scalardb_analytics_server" {
  count = var.scalardb_analytics_enabled ? 1 : 0

  name         = "my-infra-${local.environment}-scalardb-analytics"
  project      = var.project_id
  region       = var.region
  address_type = "INTERNAL"
  purpose      = "GCE_ENDPOINT"
  subnetwork   = module.network.private_subnet_self_link
  description  = "ScalarDB Analytics Server の内部 LoadBalancer（Dataproc からの経路）"

  lifecycle {
    # GSA は workload_identities に静的に足すもので、このフラグに連動しない。IP だけ予約して
    # GSA が無い（または別の KSA に紐付いた）まま有効化すると、Pod は起動しメータリングの
    # 書き込みだけが実行時に失敗する。kubernetes 層の整合ガードより前に、infra の plan で止める。
    precondition {
      condition = (
        try(var.workload_identities["scalardb_analytics"].namespace, "") == "scalardb-analytics"
        && try(var.workload_identities["scalardb_analytics"].service_account, "") == "scalardb-analytics-server"
      )
      error_message = "scalardb_analytics_enabled = true には workload_identities.scalardb_analytics = { namespace = \"scalardb-analytics\", service_account = \"scalardb-analytics-server\" }（メータリング用 GSA）が要ります。"
    }
  }
}
