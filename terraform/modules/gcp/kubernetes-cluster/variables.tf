# ============================================================
# 共通変数
# ============================================================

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

variable "network" {
  description = "GKE クラスターを配置する VPC ネットワーク（modules/gcp/network の network_self_link output を渡すこと）"
  type        = string
}

variable "subnetwork" {
  description = "GKE ノードを配置するサブネット（modules/gcp/network の private_subnet_self_link output を渡すこと）"
  type        = string
}

# ============================================================
# GKE クラスター設定変数
# ============================================================

variable "kubernetes_version" {
  description = "GKE クラスターの Kubernetes マイナーバージョン（例: 1.35）。min_master_version に渡す下限値で、release_channel で提供中の版であること。パッチ版は maintenance_window の時間帯に自動で上がる。マイナー版は block_minor_upgrades = true（既定）の間は自動で上がらず、人が上げる（サポート終了日が来ると GKE が自動で上げる）。除外はノードの自動マイナーアップグレードも止め、ノードプールは version を宣言していないため、この値を上げて apply してもコントロールプレーンだけが上がる。ノードプールは gcloud container node-pools upgrade で別に上げる。apply 前に gcloud container get-server-config --region <REGION> --format=\"yaml(channels)\" で、指定値がチャンネルで提供中か確認すること。"
  type        = string
}

variable "release_channel" {
  description = "GKE のリリースチャンネル（RAPID / REGULAR / STABLE / EXTENDED）。明示しないと作成時の版を提供するチャンネルに GKE が自動で登録するため、常に渡す。kubernetes_version はこのチャンネルで提供中の版であること。既定は STABLE。"
  type        = string
  default     = "STABLE"
  nullable    = false

  validation {
    condition     = contains(["RAPID", "REGULAR", "STABLE", "EXTENDED"], var.release_channel)
    error_message = "release_channel は RAPID / REGULAR / STABLE / EXTENDED のいずれかを指定してください。"
  }
}

variable "maintenance_window" {
  description = <<-EOT
    GKE が自動アップグレードを行ってよい時間帯（1 クラスタに 1 つ）。start_time / end_time は RFC 3339（UTC）で、
    最初の発生日と時刻を表し、recurrence（RFC 5545 の RRULE）で繰り返す。既定は平日夜（月〜金の UTC 13:00〜21:00、
    JST 22:00〜翌 06:00）で、夜間停止（ノード 0 台）の時間帯に重ねる。
    パッチ版は test と staging が同じチャンネル・同じウィンドウだと同じ夜に上がり得る。test を先行させたい
    環境の root では、曜日をずらした値を渡す（このモジュールの変更は要らない。ただし GCP test の root は
    この変数を公開しておらず既定を受けるため、渡す環境の root で kubernetes_cluster 変数に足して main.tf で渡す）。
    GKE はウィンドウの合計時間に下限がある（公式: 除外と合わせて 92 日の間に 48 時間以上の空き。連続長の条件は公式で未確認）。
    既定（平日 5 夜 × 8 時間）は GCP test の実クラスタで受け付けられた。
  EOT
  type = object({
    start_time = string
    end_time   = string
    recurrence = string
  })
  default = {
    start_time = "2026-01-05T13:00:00Z" # 月曜 22:00 JST
    end_time   = "2026-01-05T21:00:00Z" # 火曜 06:00 JST（月曜 22:00 からの 8 時間。他の曜日は recurrence が繰り返す）
    recurrence = "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR"
  }
  nullable = false

  validation {
    condition     = can(timeadd(var.maintenance_window.start_time, "0s")) && can(timeadd(var.maintenance_window.end_time, "0s")) && timecmp(var.maintenance_window.end_time, var.maintenance_window.start_time) > 0
    error_message = "maintenance_window の start_time / end_time は RFC 3339 で、end_time が start_time より後であること。"
  }

  validation {
    condition     = can(regex("^FREQ=", var.maintenance_window.recurrence))
    error_message = "maintenance_window の recurrence は RFC 5545 の RRULE（FREQ= で始まる。例: FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR）であること。"
  }
}

variable "block_minor_upgrades" {
  description = "マイナー版の自動アップグレードを、サポート終了まで止めるか（no_minor_upgrades の除外、end_time_behavior = UNTIL_END_OF_SUPPORT）。パッチ版は止めない。true の間、マイナー版は人が手動で上げる（GCP test → staging の順）。サポート終了日が来ると、設定に関係なく GKE が自動で上げる。既定は true。"
  type        = bool
  default     = true
  nullable    = false
}

variable "deletion_protection" {
  description = "GKE クラスターの削除保護。Provider v5 以降のデフォルトは true。Test 環境は false（使い捨て）、Staging は true を指定すること。"
  type        = bool
  default     = false
}

variable "enable_database_encryption" {
  description = "GKE の Secret を database_encryption_key_id の KMS 鍵で暗号化するか。IAM 付与・待ち・クラスタの database_encryption を作るかは、鍵 ID ではなくこの bool で決める（鍵を同じ apply で作ると、鍵 ID は plan 時に未確定で count に使えない。AWS の enable_secrets_encryption と同じ理由）。クラスタ作成時に決める前提で、既存クラスタへの後付けや外す変更が in-place か置き換えかは未確認なので、GCP test の plan で確かめてから使うこと。false の既定のままだと、GCP staging でも渡し忘れて plan が通り、暗号化なしで立つ。staging の root を作るときに必ず true にする（AWS のような必須化は、その root と同時に入れる）。"
  type        = bool
  default     = false
  nullable    = false
}

variable "database_encryption_key_id" {
  description = "GKE の application-layer secrets encryption に使う KMS 鍵の完全リソース ID（projects/<p>/locations/<region>/keyRings/<r>/cryptoKeys/<k>）。enable_database_encryption = true のとき必須で、false のときは null にする。modules/gcp/kms の crypto_key_ids から、Secret 暗号化用に足した鍵（GCP staging の設計では \"gke-secrets\"。kms の既定 crypto_keys には無いので呼び出し側で足す）を渡す。enable_database_encryption = true のとき、GKE のサービスエージェントにこの鍵だけの cryptoKeyEncrypterDecrypter を付ける。鍵はクラスタと同じリージョンに置く。"
  type        = string
  default     = null

  validation {
    condition     = var.database_encryption_key_id == null || can(regex("^projects/[^/]+/locations/[^/]+/keyRings/[^/]+/cryptoKeys/[^/]+$", var.database_encryption_key_id))
    error_message = "database_encryption_key_id は projects/<p>/locations/<region>/keyRings/<r>/cryptoKeys/<k> の形式で指定してください（バージョンは含めない）。"
  }

  validation {
    condition     = var.database_encryption_key_id == null || can(regex("/locations/${var.region}/", var.database_encryption_key_id))
    error_message = "database_encryption_key_id の鍵はクラスタと同じリージョン（var.region）に置いてください。"
  }

  # 有無は bool、値は鍵 ID。食い違うと、鍵を渡したのに暗号化されない／鍵なしで有効化、になる。
  # 鍵 ID が apply 後確定のときは判定が保留され、apply 時に評価される。
  validation {
    condition     = var.enable_database_encryption == (var.database_encryption_key_id != null)
    error_message = "enable_database_encryption = true のときだけ database_encryption_key_id を渡してください（true で鍵なし、または false で鍵ありは、暗号化の有無が食い違います）。"
  }
}

variable "pods_secondary_range_name" {
  description = "GKE Pod 用 Secondary IP Range 名（modules/gcp/network の gke_pods_range_name output を渡すこと）。VPC-native クラスターに必須。"
  type        = string
}

variable "services_secondary_range_name" {
  description = "GKE Service 用 Secondary IP Range 名（modules/gcp/network の gke_services_range_name output を渡すこと）。VPC-native クラスターに必須。"
  type        = string
}

# ============================================================
# ノード SA 変数
# ============================================================

variable "instance_creator_members" {
  description = "ノードプールを作成するプリンシパルのリスト（例: [\"serviceAccount:ci-apply@project.iam.gserviceaccount.com\"]）。モジュールが作るノード専用 SA への roles/iam.serviceAccountUser（actAs）を付与する。CI apply SA 等、ノードプール作成権限が必要なプリンシパルを渡すこと。渡し忘れても plan は通り、CI の apply だけが権限エラーで落ちる（既定値が [] なのは Owner 権限の人間が手元から apply する場合は actAs が暗黙に効くため。modules/gcp/network と同じ形）。ノード SA はモジュールが常に作る（ノードプールがデフォルト Compute Engine SA = Editor 相当を選べる経路は持たない）。"
  type        = list(string)
  default     = []
}

# ============================================================
# プライベートクラスター変数
# ============================================================

variable "enable_private_nodes" {
  description = "true にするとノードがパブリック IP を持たなくなる（egress は Cloud NAT に集約される）。コントロールプレーンエンドポイントの公開・非公開はこの変数と無関係（main.tf の private_cluster_config で enable_private_endpoint = false 固定）。true にすると tcp:9443 の firewall rule（google_compute_firewall.control_plane_to_nodes）が作られる。"
  type        = bool
  default     = false
}

variable "enable_vertical_pod_autoscaling" {
  description = "true にすると GKE 組み込みの VPA（Vertical Pod Autoscaler）が有効になり、VerticalPodAutoscaler CRD が入る。クラスタは作り直されず in-place 更新になるが、GKE は有効化・無効化で Pod が作り直されることがあると書いている。VPA オブジェクトは k8s 層の vpa chart（terraform/charts/vpa）が作る。無効化するときは先に k8s 層の chart を消すこと（逆順だと CRD が先に消え release を消せなくなる）。"
  type        = bool
  default     = false
}

variable "master_ipv4_cidr_block" {
  description = "プライベートクラスター有効時のコントロールプレーン IP 範囲（/28 のみ有効）。enable_private_nodes = true の場合は必須。変更にはクラスター再作成が伴う（ForceNew）。"
  type        = string
  default     = null

  # null のまま enable_private_nodes = true にすると、firewall の source_ranges が [null] になり
  # plan は通って apply で落ちる。
  validation {
    condition     = !var.enable_private_nodes || var.master_ipv4_cidr_block != null
    error_message = "enable_private_nodes = true のときは master_ipv4_cidr_block（/28）が必須です。"
  }

  # 逆方向。false のときは private_cluster_config ブロックごと作られないため、
  # 値を書いても無言で捨てられる。
  validation {
    condition     = var.enable_private_nodes || var.master_ipv4_cidr_block == null
    error_message = "enable_private_nodes = false のときは master_ipv4_cidr_block を指定しないでください（無言で捨てられます）。"
  }

  # /28 以外やホストビットの立った指定は plan では通り GKE API が apply で弾く。
  validation {
    condition = var.master_ipv4_cidr_block == null || try(
      var.master_ipv4_cidr_block == "${cidrhost(var.master_ipv4_cidr_block, 0)}/28",
    false)
    error_message = "master_ipv4_cidr_block は /28 かつホストビットを立てずに指定してください（例: 172.16.0.0/28）。"
  }
}

variable "master_authorized_networks" {
  description = "コントロールプレーンへのアクセスを許可する CIDR リスト。default を置かず必須にしている: 未指定を許すと呼び出し側が到達制御を意識せずクラスターを作れてしまうため。Staging では VPC CIDR 等に絞ること。"
  type = list(object({
    cidr_block   = string
    display_name = string
  }))

  validation {
    condition     = length(var.master_authorized_networks) > 0
    error_message = "master_authorized_networks は 1 つ以上指定してください（0 件は全許可と同義になります）。"
  }

  validation {
    condition     = alltrue([for n in var.master_authorized_networks : can(cidrhost(n.cidr_block, 0))])
    error_message = "master_authorized_networks の cidr_block は有効な CIDR 形式で指定してください。"
  }

  # cidrhost() はホストビットの立った指定（203.0.113.10/24）も通すが GKE API は apply で弾く。
  # /32 を /24 と打ち間違えるとロックアウトに直結するため正規化一致まで見る。
  validation {
    condition = alltrue([
      for n in var.master_authorized_networks :
      try(n.cidr_block == "${cidrhost(n.cidr_block, 0)}/${split("/", n.cidr_block)[1]}", false)
    ])
    error_message = "master_authorized_networks の cidr_block はホストビットを立てずに指定してください（例: 203.0.113.10/32）。"
  }
}

variable "gcp_public_cidrs_access_enabled" {
  description = "true にすると master_authorized_networks の CIDR に加えて GCE の公開 IP と Google Prod IP からのアクセスも許可される（gcloud の --enable-google-cloud-access に対応、GKE の既定は許可扱い）。false にしても許可リストに明示した CIDR や GKE 自身の IP レンジ（ノード/Pod、Google 予約 IP）には影響しない。既定値は安全側の false。provider がフィールドの既定値を明記していないため apply 後に実値を確認すること（README 参照）。"
  type        = bool
  default     = false
}

variable "control_plane_to_node_ports" {
  description = "コントロールプレーンからノード/Pod へ到達させる TCP ポート（enable_private_nodes = true のとき firewall rule を作る）。GKE が既定で許可する 443 / 10250 は書かない。既定の 9443 は Kyverno の admission / cleanup webhook と Kong Operator の CRD conversion webhook の Pod 実ポート。chart のアップグレードでポートが変わるとリソース作成が全部弾かれるため、chart 更新時は EndpointSlice から Pod の実ポートを取り直して更新すること。更新は環境 root ではなくこの既定値を書き換える（webhook のポートは chart で決まり環境ごとに変わらないため、現時点で root 配線は持たせていない）。環境ごとに違う値が必要になった時点で root 配線を足す。"
  type        = list(number)
  default     = [9443]

  validation {
    condition     = length(var.control_plane_to_node_ports) > 0
    error_message = "control_plane_to_node_ports は 1 つ以上指定してください。"
  }

  # 範囲だけでなく整数であることも見る。list(number) は 9443.5 のような非整数を受け取れてしまい、
  # 範囲の条件だけだと plan を通って apply で GCP API に弾かれる。
  validation {
    condition = alltrue([
      for p in var.control_plane_to_node_ports : p > 0 && p < 65536 && floor(p) == p
    ])
    error_message = "control_plane_to_node_ports は 1〜65535 の整数で指定してください。"
  }
}

# ============================================================
# System Node Pool 変数
# ============================================================

variable "system_node_count" {
  description = "System Node Pool の 1 ゾーンあたりのノード数。system_node_locations を 1 ゾーンに限定した場合、この値がそのままクラスター全体の台数になる（total 指定と同じセマンティクス）。リージョナルクラスターで system_node_locations を未指定にすると実台数 = この値 × ゾーン数（通常 3）になるため、system_node_locations と合わせて指定すること。"
  type        = number
  default     = 1

  # ノード数なので整数であることも見る（control_plane_to_node_ports と同じ理由）。
  validation {
    condition     = var.system_node_count >= 1 && floor(var.system_node_count) == var.system_node_count
    error_message = "system_node_count は 1 以上の整数で指定してください。"
  }
}

variable "system_machine_type" {
  description = "System Node Pool のマシンタイプ（例: e2-standard-4）。デフォルトは GCP test の構成に合わせてある。Staging / Production では想定外のサイズが適用されないよう環境側で明示指定すること。"
  type        = string
  default     = "e2-standard-4"
}

variable "system_node_locations" {
  description = "System Node Pool を配置するゾーンのリスト。1 ゾーンを指定することで Persistent Disk（zonal リソース）とノードのゾーンを一致させ、PV のマウント失敗を防ぐ。未指定（null）時はクラスターのリージョン全ゾーン（通常 3 ゾーン）にノードが展開される。Vault の raft 3 台のようにゾーンごとに 1 台ずつ置きたい構成は null のまま system_node_count = 1 にする（ゾーンごとに 1 台なので、各 PD とノードのゾーンが一致する）。一度設定したゾーンは unset しても元に戻らない（GCP 公式 Note: node_locations will not revert to the cluster's default set of zones upon being unset）。入れたら外せない前提で指定すること。"
  type        = list(string)
  default     = null

  # system_node_count は per-zone のため、複数ゾーンを指定すると実台数が倍化する。
  validation {
    condition     = var.system_node_locations == null || length(var.system_node_locations) == 1
    error_message = "system_node_locations は 1 ゾーンのみ指定してください（複数ゾーンを列挙すると system_node_count が per-zone セマンティクスに戻り、standalone の Vault の zonal PD とノードのゾーンが一致しなくなります）。raft 3 台などゾーンごとに 1 台ずつ置きたい場合は、リストを指定せず null にしてください（全ゾーンに system_node_count 台ずつ展開され、PD とノードのゾーンが一致します）。"
  }

  # 一度設定すると unset しても戻らないため、別リージョンのゾーン名やリージョン名の誤記は plan で止める。
  validation {
    condition = var.system_node_locations == null || alltrue([
      for z in var.system_node_locations : can(regex("^${var.region}-[a-z]$", z))
    ])
    error_message = "system_node_locations には region（${var.region}）配下のゾーン名を指定してください（例: asia-northeast1-b）。"
  }
}

# ============================================================
# App Node Pool 変数
# ============================================================

variable "node_groups" {
  description = "App Node Pool の設定マップ。マップキーがノードプール名になる（例: app）。台数制御は per-zone と total のいずれか一方を使う（排他）。per-zone: min_node_count / max_node_count（実台数 = 値 × ゾーン数）。total: total_min_node_count / total_max_node_count / location_policy（AWS ASG と同じセマンティクス。Spot プールには location_policy = \"ANY\" を指定してキャパシティを分散する）。どちらも未指定の場合は node_count で固定台数（per-zone）。この場合 node_count は必須（validation で強制）。node_role は node-role ラベルの値になる。Helm chart の nodeSelector / nodeAffinity と一致させること（共通 values で node-role: app が既定）。labels は node-role と共通ラベル（main.tf の local.labels のキー）以外の追加ラベル（例: workload-type）、taints は {key, value, effect} のリスト（effect は NO_SCHEDULE / PREFER_NO_SCHEDULE / NO_EXECUTE）。どちらも既定は空で、渡さなければ従来どおり taint もラベルも付かない。既存のプールに後から labels / taints を足すときは、in-place か置換（ノード入れ替え）かを実 state の plan で確認すること。"
  type = map(object({
    machine_type         = string
    node_count           = optional(number)
    min_node_count       = optional(number)
    max_node_count       = optional(number)
    total_min_node_count = optional(number)
    total_max_node_count = optional(number)
    location_policy      = optional(string)
    disk_size_gb         = optional(number, 100)
    disk_type            = optional(string, "pd-standard")
    spot                 = optional(bool, false)
    node_role            = optional(string, "app")
    # 専用プール用。labels は node-role と共通ラベル（main.tf の local.labels のキー）以外の追加ラベル（例: workload-type）。
    # taint はプール全ノードに付き、toleration の無い Pod はこのプールに載らない。
    labels = optional(map(string), {})
    taints = optional(list(object({
      key    = string
      value  = string
      effect = string
    })), [])
  }))

  validation {
    condition     = length(var.node_groups) > 0
    error_message = "node_groups は 1 つ以上定義してください。"
  }

  # per-zone（min/max_node_count）と total（total_min/max_node_count）は排他。
  # 有効な組合せ:
  #   (A) per-zone: min と max が両方 null でない、total_min と total_max が両方 null
  #   (B) total: total_min と total_max が両方 null でない、min と max が両方 null
  #   (C) 静的: min / max / total_min / total_max が全て null（node_count で固定）
  validation {
    condition = alltrue([
      for np in values(var.node_groups) :
      (
        # (A) per-zone
        (np.min_node_count != null && np.max_node_count != null && np.total_min_node_count == null && np.total_max_node_count == null) ||
        # (B) total
        (np.total_min_node_count != null && np.total_max_node_count != null && np.min_node_count == null && np.max_node_count == null) ||
        # (C) 静的
        (np.min_node_count == null && np.max_node_count == null && np.total_min_node_count == null && np.total_max_node_count == null)
      )
    ])
    error_message = "per-zone（min_node_count / max_node_count）と total（total_min_node_count / total_max_node_count）は排他です。どちらか一方のみ指定するか、両方省略して node_count を使ってください。"
  }

  # location_policy は autoscaling block の中でしか使われないため、
  # 静的モードで指定しても無言で捨てられる。値の妥当性と併せて弾く。
  validation {
    condition = alltrue([
      for np in values(var.node_groups) :
      np.location_policy == null || (
        contains(["ANY", "BALANCED"], np.location_policy) &&
        (np.min_node_count != null || np.total_min_node_count != null)
      )
    ])
    error_message = "location_policy は \"ANY\" または \"BALANCED\" のみ指定でき、オートスケール（per-zone / total）有効時にのみ指定できます。"
  }

  # 静的モードで node_count を省略すると GKE 側のデフォルト台数に依存する。
  validation {
    condition = alltrue([
      for np in values(var.node_groups) :
      (np.min_node_count != null || np.total_min_node_count != null) || np.node_count != null
    ])
    error_message = "オートスケール（per-zone / total）を指定しない場合は node_count を明示してください。"
  }

  # autoscaling 有効時の node_count は main.tf で null に潰されるため書いても効かない。
  # per-zone から total へ移行する際の消し忘れを plan で止める。
  validation {
    condition = alltrue([
      for np in values(var.node_groups) :
      (np.min_node_count == null && np.total_min_node_count == null) || np.node_count == null
    ])
    error_message = "オートスケール（per-zone / total）を指定する場合は node_count を指定しないでください（指定しても無視されます）。"
  }

  # 大小関係は plan では通り apply 時に GKE API エラーになるため、ここで弾く。
  validation {
    condition = alltrue([
      for np in values(var.node_groups) :
      (np.min_node_count == null || np.max_node_count == null || np.min_node_count <= np.max_node_count) &&
      (np.total_min_node_count == null || np.total_max_node_count == null || np.total_min_node_count <= np.total_max_node_count)
    ])
    error_message = "min_node_count <= max_node_count、total_min_node_count <= total_max_node_count である必要があります。"
  }

  validation {
    condition = alltrue([
      for np in values(var.node_groups) :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", np.node_role))
    ])
    error_message = "node_role は Kubernetes ラベル値として有効な文字列（英小文字・数字・ハイフン、先頭と末尾は英小文字または数字）で指定してください。"
  }

  # node-role は node_role で指定する。labels に書くと node_role を黙って上書きしかねない。
  # 共通ラベル（local.labels のキー）との衝突は variable から local を参照できないため、
  # main.tf の google_container_node_pool.app の precondition で弾く。
  validation {
    condition = alltrue([
      for np in values(var.node_groups) : !contains(keys(np.labels), "node-role")
    ])
    error_message = "labels に node-role は指定できません。node_role で指定してください。"
  }

  # GKE の taint effect は Kubernetes の表記（NoSchedule）ではなく API の列挙値。誤記は apply 時の API エラーになる。
  validation {
    condition = alltrue([
      for np in values(var.node_groups) : alltrue([
        for t in np.taints : contains(["NO_SCHEDULE", "PREFER_NO_SCHEDULE", "NO_EXECUTE"], t.effect)
      ])
    ])
    error_message = "taints の effect は NO_SCHEDULE / PREFER_NO_SCHEDULE / NO_EXECUTE のいずれかで指定してください（Kubernetes の NoSchedule 表記ではない）。"
  }

  # 同じ key・effect の組が重複すると GKE が拒否する。
  validation {
    condition = alltrue([
      for np in values(var.node_groups) :
      length(np.taints) == length(distinct([for t in np.taints : "${t.key}/${t.effect}"]))
    ])
    error_message = "taints に同じ key と effect の組を重複して指定しないでください。"
  }
}

# ============================================================
# Workload Identity 変数
# ============================================================

variable "workload_identities" {
  description = "Workload Identity の設定マップ。マップキーを main.tf の workload_identity_gsa_aliases（全環境共通）と workload_identity_gsa_alias_overrides（環境限定）で解決した名前が GSA 名のサフィックスになる（例: external_secrets → eso、scalardb_analytics → sda、staging / production のみ scalardb → sdb）。GSA 名は my-infra-<env>-<解決名>-wi で 30 文字までのため、解決名に使えるのは test 11 / staging 8 / production 5 文字。超えるキーは全環境ぶん plan で落ちる。各ワークロードの KSA と紐付ける GSA を作成する。"
  type = map(object({
    namespace       = string
    service_account = string
    roles           = optional(list(string), [])
  }))
  default = {}

  # account_id の規約と名前の一意性は main.tf の google_service_account.workload で、
  # var.environment 以外の環境も含めて検査する。
}
