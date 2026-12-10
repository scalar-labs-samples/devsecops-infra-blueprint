locals {
  # GSA 名の検査を var.environment 以外にも広げるため、prefix を環境軸で持つ。
  known_environments = toset(concat(["test", "staging", "production"], [var.environment]))
  name_prefixes      = { for env in local.known_environments : env => "my-infra-${env}" }
  name_prefix        = local.name_prefixes[var.environment]
  labels = {
    environment = var.environment
    managed_by  = "terraform"
    project     = "infra"
  }

  # ノードプールに付ける明示ネットワークタグ。GKE 自動生成タグ（gke-<cluster>-<hash>）は
  # クラスター再作成でハッシュが変わり、firewall rule が誰にも当たらなくなるため使わない。
  # ノード SA の名前とは別に持つ（SA 名を変えてもタグが変わってノードプールが再作成されないように）。
  node_network_tag = "${local.name_prefix}-gke-node"

  # ノード SA の account_id は全環境ぶんを plan で検査する（production は 30 文字でちょうど）。
  node_sa_suffix      = "gke-node"
  node_sa_account_ids = { for env in local.known_environments : env => "${local.name_prefixes[env]}-${local.node_sa_suffix}" }
  node_sa_account_id_violations = [
    for env, name in local.node_sa_account_ids :
    "${env} → \"${name}\"（${length(name)} 文字）"
    if !(can(regex("^[a-z][-a-z0-9]*[a-z0-9]$", name)) && length(name) >= 6 && length(name) <= 30)
  ]

  # 契約キー（snake_case）は account_id に使えないため短い別名に変換する。別名に使えるのは
  # 30 - len(name_prefix) - 4 文字で、test 11 / staging 8 / production 5。
  # 共通側に足すと全環境の GSA 名が変わる。環境限定の短縮は上書き側に置くが、上書き側も
  # その環境に GSA が既にあれば destroy + create になる。どちらも対象が未作成のうちだけ無コスト。
  # staging は scalardb がちょうど 30 文字で余白 0。staging の root はまだ無く実在 GSA も
  # 無いため、production と同じ別名を今のうちに足すのが唯一の無コストな機会（レビュー r1 F2）。
  # staging root を作った後にこれをやると既存 GSA の destroy + create になる。
  workload_identity_gsa_aliases = {
    external_secrets   = "eso"
    scalardb_analytics = "sda" # そのままだと test でも 30 文字を超える
  }
  workload_identity_gsa_alias_overrides = {
    staging = {
      scalardb = "sdb"
    }
    production = {
      # velero-wi は production だけ 31 文字。staging は 28 文字（余白 2）で収まるため
      # 別名を置かない。上の余白の式（30 - prefix - 4）で staging は 8 文字まで。
      scalardb = "sdb"
      velero   = "vlr"
    }
  }

  # 全環境ぶんの解決結果。account_id も検査もここだけを引くので解決式は 1 本のまま。
  # production は environment の validation が未解錠でどの root からも plan されず、
  # ここに含めないと上書きの綴りも文字数も一度も評価されない。
  workload_identity_gsa_names = {
    for env in local.known_environments : env => {
      for key in keys(var.workload_identities) :
      key => "${local.name_prefixes[env]}-${lookup(
        merge(
          local.workload_identity_gsa_aliases,
          lookup(local.workload_identity_gsa_alias_overrides, env, {}),
        ),
        key,
        replace(key, "_", "-"),
      )}-wi"
    }
  }

  # 検査の判定式は precondition と error_message の両方から引くため local に出す。
  workload_identity_gsa_name_violations = {
    for key in keys(var.workload_identities) : key => [
      for env, names in local.workload_identity_gsa_names :
      "${env} → \"${names[key]}\"（${length(names[key])} 文字）"
      if !(can(regex("^[a-z][-a-z0-9]*[a-z0-9]$", names[key])) && length(names[key]) >= 6 && length(names[key]) <= 30)
    ]
  }
  workload_identity_gsa_name_collisions = [
    for env, names in local.workload_identity_gsa_names : env
    if length(distinct(values(names))) != length(names)
  ]
  # known_environments から環境が抜ける／上書きの環境キーを綴り違えると、その環境の名前は
  # 一度も評価されない。検査が黙って狭くなる方向を塞ぐ。
  workload_identity_gsa_unchecked_override_envs = setsubtract(
    keys(local.workload_identity_gsa_alias_overrides),
    local.known_environments,
  )
}

# ============================================================
# GKE クラスター
# ============================================================
# remove_default_node_pool = true: 作成時のデフォルトプールを除去し、
# System Pool / App Pool を google_container_node_pool として明示管理する。
#   一時的なデフォルトプールはノードの SA を指定しないので、作るプリンシパルにデフォルト Compute SA の
#   actAs が要る（global/gcp の ci_apply_default_compute_user。無いと拒否されることで実測）。
# deletion_protection: Provider v5 以降のデフォルトは true。
#   Test 環境は false を指定すること（Staging は true 推奨）。
# VPC-native（ip_allocation_policy）: Routes-based は非推奨のため必須。
#   Phase 2 で作成した Secondary IP Range（Pod / Service）を指定する。
# Dataplane V2（datapath_provider = ADVANCED_DATAPATH）: eBPF ベース。
#   Google 推奨。NetworkPolicy が組み込みで有効になる。
# Workload Identity: workload_identity_config を設定しないと Pod から GCP
#   サービスへの認証（IRSA 相当）が機能しない。ノードプール側の
#   workload_metadata_config { mode = "GKE_METADATA" } も必須。

resource "google_container_cluster" "main" {
  name     = "${local.name_prefix}-cluster"
  location = var.region
  project  = var.project_id

  remove_default_node_pool = true
  initial_node_count       = 1

  network    = var.network
  subnetwork = var.subnetwork

  min_master_version = var.kubernetes_version

  # チャンネルを明示する。省略すると、作成時の版を提供するチャンネルに GKE が登録する
  # （GCP test は作成時の 1.35.6 が REGULAR に無く STABLE に入った）。版の上げ下げで勝手に
  # チャンネルが変わらないよう固定する。
  release_channel {
    channel = var.release_channel
  }

  # アップグレードの時間帯と範囲。パッチ版は夜間のウィンドウで自動、
  # マイナー版は no_minor_upgrades の除外で止めて人が上げる。ウィンドウは 1 クラスタに 1 つ。
  maintenance_policy {
    recurring_window {
      start_time = var.maintenance_window.start_time
      end_time   = var.maintenance_window.end_time
      recurrence = var.maintenance_window.recurrence
    }

    dynamic "maintenance_exclusion" {
      for_each = var.block_minor_upgrades ? [1] : []
      content {
        exclusion_name = "no-minor-until-end-of-support"
        # start_time は provider 側で必須。固定値にして plan のたびに差分を出さない
        # （過去の日時は、GCP test の gcloud では受け付けられた）。end_time は渡さず、
        # end_time_behavior でサポート終了に追従させる。GKE が終了日を算出して返すが、
        # provider は差分にしない（使い捨てクラスタの apply → 再 plan が No changes. で確認済み）。
        start_time = "2026-11-01T00:00:00Z"

        exclusion_options {
          scope             = "NO_MINOR_UPGRADES"
          end_time_behavior = "UNTIL_END_OF_SUPPORT"
        }
      }
    }
  }

  deletion_protection = var.deletion_protection

  ip_allocation_policy {
    cluster_secondary_range_name  = var.pods_secondary_range_name
    services_secondary_range_name = var.services_secondary_range_name
  }

  datapath_provider = "ADVANCED_DATAPATH"

  # VPA 本体（recommender / updater / admission）は GKE のコントロールプレーン側で動く。
  # 無効のときもブロックを残し、enabled = false を明示する。
  vertical_pod_autoscaling {
    enabled = var.enable_vertical_pod_autoscaling
  }

  workload_identity_config {
    workload_pool = "${var.project_id}.svc.id.goog"
  }

  # enable_private_nodes はノード側のみをプライベートにする（コントロールプレーン
  # エンドポイントの公開・非公開は enable_private_endpoint が別に制御する）。
  # enable_private_endpoint はここでは false 固定。踏み台なしで社内から kubectl できることを
  # 要件にしているため。Staging で内部エンドポイント専用にするかは
  # 未決で、この false 固定を変える判断はまだしていない。
  dynamic "private_cluster_config" {
    for_each = var.enable_private_nodes ? [1] : []
    content {
      enable_private_nodes    = true
      enable_private_endpoint = false
      master_ipv4_cidr_block  = var.master_ipv4_cidr_block
    }
  }

  # 条件付き（dynamic）にしない。ブロックが消えると許可リストだけでなく
  # gcp_public_cidrs_access_enabled も一緒に消え、無言で全許可に戻るため。
  # master_authorized_networks は 1 件以上必須（variables.tf の validation）。
  master_authorized_networks_config {
    # 許可リストに CIDR を並べただけでは、GCE の公開 IP と Google Prod IP からの
    # アクセスは既定で許可されたままになる。明示しない限り気づけないため常に渡す。
    gcp_public_cidrs_access_enabled = var.gcp_public_cidrs_access_enabled

    dynamic "cidr_blocks" {
      for_each = var.master_authorized_networks
      content {
        cidr_block   = cidr_blocks.value.cidr_block
        display_name = cidr_blocks.value.display_name
      }
    }
  }

  resource_labels = local.labels

  # application-layer secrets encryption。etcd の Secret を指定した KMS 鍵で包む。
  # enable_database_encryption が false（既定）ならブロックごと出さず、既存クラスタの plan は変わらない。
  # 有無は bool で決める。鍵 ID を count / for_each の判定に使うと、鍵を同じ apply で作る
  # root（staging 初回）で plan が Invalid count argument になる（鍵 ID は apply 後確定）。
  # key_name は IAM 付与のあとに待つ time_sleep の triggers から引き、付与と伝播待ちが
  # クラスタ作成より先に終わる順にする（値で参照するので depends_on は要らない）。
  dynamic "database_encryption" {
    for_each = var.enable_database_encryption ? [1] : []
    content {
      state    = "ENCRYPTED"
      key_name = time_sleep.gke_secrets_iam[0].triggers["key"]
    }
  }

  lifecycle {
    prevent_destroy = false
  }
}

# ============================================================
# ノード専用 SA
# ============================================================
# ノードプールをデフォルト Compute Engine SA（Editor 相当）+ cloud-platform スコープで
# 動かさないための専用 SA。GKE_METADATA（workload_metadata_config）が覆うのは Pod からの
# メタデータアクセスだけで、hostNetwork: true の Pod とノード上のプロセスは覆わない
# （https://docs.cloud.google.com/kubernetes-engine/docs/how-to/protecting-cluster-metadata）。
# ノードに到達できた者が取れるトークンの権限を、この SA の権限まで絞る。
#
# account_id は "<name_prefix>-gke-node"。production で 30 文字ちょうど（GCP の上限）。
resource "google_service_account" "node" {
  account_id   = local.node_sa_account_ids[var.environment]
  display_name = "GKE node SA (${var.environment})"
  project      = var.project_id

  lifecycle {
    precondition {
      condition     = length(local.node_sa_account_id_violations) == 0
      error_message = "ノード SA の account_id が GCP の規約（6〜30 文字、英小文字始まり、英数字とハイフンのみ）を満たさない環境があります: ${join("、", local.node_sa_account_id_violations)}。name_prefix（my-infra-<environment>）か \"-gke-node\" サフィックスを見直してください。"
    }
  }
}

# roles/container.defaultNodeServiceAccount: GKE 公式が既定ノード SA 用に勧める最小ロール
# （ログ・メトリクス書き込みと autoscaling メトリクスのみ。gcloud iam roles describe で
# 実権限を確認済み）。旧 roles/container.nodeServiceAccount は DEPRECATED で、
# storage.objects.get/list（プロジェクト全体の GCS 読み取り）を含むため使わない。
#
# Artifact Registry の読み取りは付けない。このリポジトリのアプリ image は GitLab Container
# Registry から imagePullSecrets で引いており（ノード SA は使われない）、GKE 自身のシステム
# image は Google 管理のレジストリで公開されている。Artifact Registry から引くことになった
# 回に、リポジトリ単位の roles/artifactregistry.reader（google_artifact_registry_repository_iam_member）
# を足すこと。プロジェクトスコープで付けると将来作るリポジトリ全部が読める。
resource "google_project_iam_member" "node_default" {
  project = var.project_id
  role    = "roles/container.defaultNodeServiceAccount"
  member  = "serviceAccount:${google_service_account.node.email}"
}

# ノードプールにノード SA をアタッチするため、作成するプリンシパルに actAs が必要。
# global/gcp は CI apply SA に SA への actAs を与えていない
# （プロジェクト内の全 SA に actAs できる roles/iam.serviceAccountUser を避けるため）。
# ノードを専用 SA に移した以上、この SA の actAs をここで明示的に渡さないと
# plan は通って CI の apply だけが権限エラーで落ちる。modules/gcp/network と同じ形。
resource "google_service_account_iam_member" "node_sa_creator" {
  for_each = toset(var.instance_creator_members)

  service_account_id = google_service_account.node.name
  role               = "roles/iam.serviceAccountUser"
  member             = each.value
}

# 付与直後の actAs は伝播前で通らない。CI の apply ジョブは再試行しないため作成時のみ待つ
# （根拠と限界は modules/gcp/dataproc の iam_propagation）。
# triggers: SA の作り直し・付与先の変更でバインディングが作り直されたときに待ち直す。
resource "time_sleep" "node_sa_propagation" {
  create_duration = "120s"

  triggers = {
    service_account = google_service_account.node.email
    creators        = join(",", sort(var.instance_creator_members))
  }

  depends_on = [
    google_project_iam_member.node_default,
    google_service_account_iam_member.node_sa_creator,
  ]
}

# ============================================================
# Secret 暗号化鍵の権限
# ============================================================
# GKE のサービスエージェントに、この 1 本の鍵だけの cryptoKeyEncrypterDecrypter を付ける。
# キーリングやプロジェクトに付けると他用途の鍵（vault-unseal 等）まで使えてしまう。
# サービスエージェントが無い更地のプロジェクトで binding が落ちるかは未実測
# （GCP test のクラスタは作り直さず、staging 第 1 段の初回 apply で確かめる）。

data "google_project" "this" {
  count      = var.enable_database_encryption ? 1 : 0
  project_id = var.project_id
}

resource "google_kms_crypto_key_iam_member" "gke_secrets_encrypter" {
  count = var.enable_database_encryption ? 1 : 0

  crypto_key_id = var.database_encryption_key_id
  role          = "roles/cloudkms.cryptoKeyEncrypterDecrypter"
  member        = "serviceAccount:service-${data.google_project.this[0].number}@container-engine-robot.iam.gserviceaccount.com"
}

# 付与の直後は、サービスエージェントがまだ鍵を使えないことがある。クラスタ作成が
# 鍵へのアクセス拒否で落ちるのを避けるため、作成時のみ待つ。
# 120s は IAM 伝播の公式の通常値（下の time_sleep.workload_identity_pool と同じ根拠）。
resource "time_sleep" "gke_secrets_iam" {
  count = var.enable_database_encryption ? 1 : 0

  create_duration = "120s"
  triggers        = { key = google_kms_crypto_key_iam_member.gke_secrets_encrypter[0].crypto_key_id }
}

# ============================================================
# System Node Pool
# ============================================================
# クラスター管理用（CoreDNS 等）。GKE はクラスターに最低 1 つの
# ノードプールが必要なため最小構成で作成する。

resource "google_container_node_pool" "system" {
  name     = "system"
  cluster  = google_container_cluster.main.name
  location = var.region
  project  = var.project_id

  # system_node_locations を 1 ゾーンに限定すると、node_count = 1 が total 1 台になる。
  # Persistent Disk（zonal リソース）とノードのゾーンを一致させるために使用する。
  # 未指定時はクラスターのリージョン全ゾーンに展開される（per-zone セマンティクス）。
  # 注意: 一度設定したゾーンは unset しても元に戻らない（GCP 公式 Note）。
  node_locations = var.system_node_locations

  node_count = var.system_node_count

  node_config {
    machine_type = var.system_machine_type
    # 専用ノード SA（下の google_service_account.node）。デフォルト Compute Engine SA（Editor 相当）は使わない。
    # service_account は ForceNew（変更するとノードプールが再作成される）。
    service_account = google_service_account.node.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]

    # 旧 v0.1 / v1beta1 メタデータエンドポイントの無効化を明示する（AVD-GCP-0048）。
    # Google 側で停止済みだが、trivy はこのフィールドの有無を見る。
    # この明示は plan の差分を作らない（GKE の既定で同じ値が既に入っているため）。ノードプールの再作成の
    # 理由は service_account の付け替えだけ（CI の plan で確認済み）。trivy が見るフィールドの有無のために置く。
    metadata = {
      disable-legacy-endpoints = "true"
    }

    # Workload Identity を機能させるにはノードプール側でも GKE_METADATA が必須
    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    # node-role: system は共通 values の nodeSelector / nodeAffinity を満たすために必要。
    # AWS は tfvars の labels フィールドで付与しているが GCP はモジュール側で固定付与する。
    labels = merge(local.labels, { node-role = "system" })

    # コントロールプレーン → ノードの firewall rule（google_compute_firewall.control_plane_to_nodes）
    # の宛先。private / public どちらでも無害なので常に付ける（後から付けるとノードプール再作成になるため）。
    tags = [local.node_network_tag]
  }

  management {
    auto_repair = true
    # パッチ版はウィンドウで自動。マイナー版は、クラスターの no_minor_upgrades の除外
    # （block_minor_upgrades = true）の間は自動で上がらない。ノードプールは version を宣言していない
    # ので、マイナー版は gcloud で別に上げる。
    auto_upgrade = true
  }

  upgrade_settings {
    max_surge       = 1
    max_unavailable = 0
  }

  # cluster にはクラスター「名」しか渡っておらず、名前は再作成でも変わらない。
  # そのためクラスターが置換されてもノードプールは差分なしと判定され、
  # 実体が消えた後のプールを更新しにいって 404 で apply が止まる。
  # id を参照して置換を伝播させ、destroy → cluster 置換 → create の順に並べる。
  lifecycle {
    replace_triggered_by = [google_container_cluster.main.id]
  }

  # ノード SA のロールと actAs が伝播してからノードを作る（time_sleep.node_sa_propagation 参照）。
  depends_on = [time_sleep.node_sa_propagation]
}

# ============================================================
# App Node Pool
# ============================================================
# ScalarDB 等のワークロード用。for_each で複数プール対応。
# min/max_node_count（per-zone）または total_min/max_node_count（total）を指定するとオートスケール有効。
# spot = true: Spot VM（AWS Spot 相当）。コスト優先の Test 環境向け。

resource "google_container_node_pool" "app" {
  for_each = var.node_groups

  name     = each.key
  cluster  = google_container_cluster.main.name
  location = var.region
  project  = var.project_id

  # オートスケール有効時（per-zone / total どちらでも）は node_count を省略し GCP に管理を委ねる。
  # オートスケール無効時は node_count（per-zone セマンティクス）を固定値として使用する。
  # ignore_changes は使わない（オートスケール無効時にサイレントで無視されるため）。
  # オートスケール時の node_count 指定は validation で弾くため、ここで値が捨てられることはない。
  node_count = (each.value.min_node_count != null || each.value.total_min_node_count != null) ? null : each.value.node_count

  dynamic "autoscaling" {
    for_each = (
      each.value.min_node_count != null ||
      each.value.total_min_node_count != null
    ) ? [1] : []
    content {
      # per-zone 指定（min/max_node_count）と total 指定（total_min/max_node_count）は排他。
      # variables.tf の validation で同時指定を弾いているため、どちらか一方のみ非 null になる。
      min_node_count       = each.value.min_node_count
      max_node_count       = each.value.max_node_count
      total_min_node_count = each.value.total_min_node_count
      total_max_node_count = each.value.total_max_node_count
      # "ANY" は Spot VM の空きゾーンを優先し、プリエンプションリスクを低減する。
      # per-zone 指定時は null（GCP 側デフォルト "BALANCED" が適用される）。
      location_policy = each.value.location_policy
    }
  }

  node_config {
    machine_type    = each.value.machine_type
    disk_size_gb    = each.value.disk_size_gb
    disk_type       = each.value.disk_type
    spot            = each.value.spot
    service_account = google_service_account.node.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]

    # system プールと同じ（AVD-GCP-0048。理由は system プール側のコメント）。
    metadata = {
      disable-legacy-endpoints = "true"
    }

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    # node-role は共通 values の nodeSelector / nodeAffinity（required）を満たすために必要。
    # デフォルト "app"。AWS の Karpenter NodePool と同じく、scalar / test-tools などの専用プールも node-role は app のままにし、
    # workload-type ラベルと taint（labels / taints）で分ける。node_role を変えるのは、chart 側の nodeSelector が別の値を要求するときだけ。
    # labels（workload-type 等）は共通ラベルと node_role を上書きできない
    # （node-role は variables.tf の validation、共通ラベルは下の lifecycle.precondition で弾き、merge も固定側を後ろに置く）。
    labels = merge(each.value.labels, local.labels, { node-role = each.value.node_role })

    # taint は渡したときだけ付く（既定は空 = 付かない）。GKE は taint を自動では付けない。
    dynamic "taint" {
      for_each = each.value.taints
      content {
        key    = taint.value.key
        value  = taint.value.value
        effect = taint.value.effect
      }
    }

    # system プールと同じタグ。node_groups にプールを追加する限り自動的に付く。
    # モジュール外でノードプールを作った場合は node_network_tag output を参照して付けること。
    tags = [local.node_network_tag]
  }

  management {
    auto_repair = true
    # パッチ版はウィンドウで自動。マイナー版は、クラスターの no_minor_upgrades の除外
    # （block_minor_upgrades = true）の間は自動で上がらない。ノードプールは version を宣言していない
    # ので、マイナー版は gcloud で別に上げる。
    auto_upgrade = true
  }

  upgrade_settings {
    max_surge       = 1
    max_unavailable = 0
  }

  # system プールと同じ理由（google_container_node_pool.system の lifecycle を参照）。
  lifecycle {
    replace_triggered_by = [google_container_cluster.main.id]

    # labels が共通ラベル（local.labels）を黙って潰すのを防ぐ。キーの写しを持たないよう、条件もエラー文もここで local を直接見る。
    precondition {
      condition     = length(setintersection(keys(each.value.labels), keys(local.labels))) == 0
      error_message = "node_groups.${each.key}.labels に共通ラベル（${join(" / ", sort(keys(local.labels)))}）は指定できません。"
    }
  }

  depends_on = [time_sleep.node_sa_propagation]
}

# ============================================================
# Firewall: コントロールプレーン → ノード（webhook 到達性）
# ============================================================
# private nodes 化すると、コントロールプレーンがノードへ自発的に接続できるポートは
# 443 / 10250 に GKE 既定で限定される。それ以外で待ち受ける webhook は
# control_plane_to_node_ports で明示的に開ける（既定 9443）。開け忘れると
# failurePolicy: Fail の Kyverno によりリソース作成が全部弾かれる。
#
# enable_private_nodes = false のときは master_ipv4_cidr_block が null になり
# source_ranges に渡せないため、private_cluster_config と同じ条件で作成有無を分ける。
resource "google_compute_firewall" "control_plane_to_nodes" {
  count = var.enable_private_nodes ? 1 : 0

  name    = "${local.name_prefix}-fw-cp-to-nodes"
  network = var.network
  project = var.project_id

  description = "GKE control plane (${var.master_ipv4_cidr_block}) -> nodes: webhook ports ${join(",", var.control_plane_to_node_ports)}. Managed by terraform (modules/gcp/kubernetes-cluster)."

  direction = "INGRESS"
  priority  = 1000

  allow {
    protocol = "tcp"
    ports    = [for p in var.control_plane_to_node_ports : tostring(p)]
  }

  source_ranges = [var.master_ipv4_cidr_block]
  target_tags   = [local.node_network_tag]
}

# ============================================================
# Workload Identity（IRSA 相当）
# ============================================================
# KSA（Kubernetes Service Account）と紐付ける GSA（Google Service Account）を
# ワークロードごとに作成する（ScalarDB / Vault 等、複数対応）。
# Pod に roles/iam.workloadIdentityUser を付与することで、KSA が GSA を
# impersonate して GCP API を呼び出せるようになる。

resource "google_service_account" "workload" {
  for_each = var.workload_identities

  account_id   = local.workload_identity_gsa_names[var.environment][each.key]
  display_name = "Workload Identity SA for ${each.key} (${var.environment})"
  project      = var.project_id

  # 別名解決後の account_id を plan で検査する。validate は tfvars を見ず、check は
  # Warning 止まり。validation だと var 由来の local を参照できず解決式の写しが要る。
  # 判定は var.environment だけでなく known_environments 全部に対して行うので、
  # 未解錠の production で名前が溢れる／衝突する変更は test の plan で落ちる。
  lifecycle {
    precondition {
      condition     = length(local.workload_identity_gsa_name_violations[each.key]) == 0
      error_message = "workload_identities[\"${each.key}\"] の GSA 名が GCP の account_id 規約（6〜30 文字、英小文字始まり、英数字とハイフンのみ）を満たさない環境があります: ${join("、", local.workload_identity_gsa_name_violations[each.key])}。main.tf の workload_identity_gsa_alias_overrides にその環境ぶんの短い別名を追加してください。workload_identity_gsa_aliases（共通側）に足すと全環境の GSA 名が変わり既存が置き換わります。上書き側もその環境に GSA が既にあれば destroy + create になるため、対象環境がまだ未作成であることを確認してください。"
    }

    # 1 件ずつの検査は 2 キーが同じ別名に落ちる組み合わせを通し、apply が Already exists で落ちる。
    precondition {
      condition     = length(local.workload_identity_gsa_name_collisions) == 0
      error_message = "workload_identities の複数のキーが同一の GSA 名に解決されています（別名解決後またはハイフン化後の重複）。該当環境: ${join("、", local.workload_identity_gsa_name_collisions)}。account_id は GCP プロジェクト内で一意である必要があるため、別名を付け替えてください。"
    }

    precondition {
      condition     = length(local.workload_identity_gsa_unchecked_override_envs) == 0
      error_message = "workload_identity_gsa_alias_overrides の環境名 ${join("、", local.workload_identity_gsa_unchecked_override_envs)} が known_environments にありません。綴り誤りか known_environments からの脱落で、その上書きは当たらず、その環境の GSA 名も検査されません。"
    }
  }
}

# PROJECT.svc.id.goog はクラスター作成完了の直後にはまだ引けない。プロジェクトで初めて
# Workload Identity を有効化した時ほど遅い。depends_on だけでは初回 apply が
# 400 Identity Pool does not exist で落ちるため作成時のみ待つ。
# 120s は IAM 伝播の公式の通常値（modules/gcp/dataproc と同じ根拠）。
resource "time_sleep" "workload_identity_pool" {
  create_duration = "120s"

  depends_on = [google_container_cluster.main]
}

# member は project_id からしか組み立てないため、クラスターへの依存が生まれない。
resource "google_service_account_iam_member" "workload_identity" {
  for_each = var.workload_identities

  service_account_id = google_service_account.workload[each.key].name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project_id}.svc.id.goog[${each.value.namespace}/${each.value.service_account}]"

  depends_on = [time_sleep.workload_identity_pool]
}

resource "google_project_iam_member" "workload_roles" {
  for_each = {
    for pair in flatten([
      for key, wi in var.workload_identities : [
        for role in wi.roles : {
          key  = "${key}-${role}"
          sa   = google_service_account.workload[key].email
          role = role
        }
      ]
    ]) : pair.key => pair
  }

  project = var.project_id
  role    = each.value.role
  member  = "serviceAccount:${each.value.sa}"
}
