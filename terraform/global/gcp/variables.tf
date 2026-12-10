# ============================================================
# 共通変数
# ============================================================

variable "project_id" {
  description = "GCP プロジェクト ID"
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "project_id は GCP のプロジェクト ID 形式（英小文字始まり、英小文字・数字・ハイフンで 6〜30 文字、末尾はハイフン不可）で指定してください。"
  }
}

variable "region" {
  description = "GCP リージョン（例: asia-northeast1）"
  type        = string
  default     = "asia-northeast1"
}

# ============================================================
# Workload Identity Federation 変数
# ============================================================

variable "gitlab_project_path" {
  description = "GitLab プロジェクトパス。WIF の attribute_condition で使用する。例: your-group/your-project"
  type        = string
}

variable "ci_plan_sa_roles" {
  description = "plan 用 SA に付与する IAM ロールのリスト。read-only 権限のみ付与すること。"
  type        = list(string)
  default = [
    "roles/viewer",
    # roles/storage.objectViewer は付けない。全ブランチから使える SA に Velero バックアップ
    # （K8s Secret 入り）を読ませないため。Terraform はオブジェクトを読まない。
    # infra plan: google_storage_bucket の refresh が
    # serviceusage.services.use で 403。roles/viewer は services.get しか持たない。
    "roles/serviceusage.serviceUsageConsumer",
  ]
}

variable "ci_plan_permissions" {
  description = "plan 用 SA のカスタムロールに入れる個別権限。予定義ロールが過大な領域だけをここで賄う。plan が 403 で落ちたら、エラーが要求した権限を1つずつ足すこと。read-only の権限のみ入れること。"
  type        = list(string)

  default = [
    # infra plan: 踏み台の google_iap_tunnel_instance_iam_binding の refresh。
    # roles/iap.admin は setIamPolicy と OAuth ブランド設定まで引き込むため使わない。
    "iap.tunnelInstances.getIamPolicy",
    # infra の velero バケットの IAM（modules/gcp/storage）の refresh。roles/viewer に無い。
    # この層は CI から apply しない（scripts/setup-gcp-test.sh の bootstrap-global）ため、
    # infra の apply より先にローカル apply すること。逆順にすると以後の
    # terraform_gcp_infra_plan が refresh で 403 になる。
    "storage.buckets.getIamPolicy",
  ]
}

variable "ci_apply_sa_roles" {
  description = "apply 用 SA に付与する IAM ロールのリスト。main ブランチからのみ使用可能。roles/editor は最小権限違反のため使用禁止。各 Phase に必要なロールを個別に列挙すること。"
  type        = list(string)
  default = [
    "roles/compute.networkAdmin", # VPC / サブネット / Cloud NAT / ルート
    "roles/container.admin",      # GKE クラスター / ノードプール
    "roles/cloudsql.admin",       # Cloud SQL
    "roles/cloudkms.admin",       # Cloud KMS
    # roles/secretmanager.admin は入れない。versions.access で全 Secret の中身が読めるため。
    # 代わりの権限は ci_apply_permissions に列挙する。
    "roles/storage.admin",           # GCS バケット
    "roles/iam.serviceAccountAdmin", # Service Account 作成
    # roles/dns.admin はここに入れない: responsePolicies 系と gkeClusters.bindDNSResponsePolicy を
    # 含み、VPC 内の名前解決を任意の宛先へ上書きできる（gcloud iam roles describe で実測、全 49 権限）。
    # 公開ゾーンとレコードの CRUD だけを ci_apply_permissions に列挙する。
    # Firewall と VM は予定義ロールを使わない。compute.securityAdmin は Cloud Armor と
    # 組織ファイアウォールポリシー、compute.instanceAdmin.v1 は backupdr やスナップショット系まで
    # 引き込むため。必要な権限だけを ci_apply_permissions に列挙する。
    # roles/iam.serviceAccountUser はここに入れない: プロジェクト内の全 SA に actAs でき
    # 権限昇格の経路になる。デフォルト Compute SA 1 本に絞って main.tf で付与する。
    # roles/iam.workloadIdentityPoolAdmin は除外: WIF Pool / Provider は bootstrap リソースのため
    # CI 経由での管理不可（ローカル apply 専任）。CI に WIF 書き換え権限を持たせない。
    "roles/resourcemanager.projectIamAdmin", # プロジェクト IAM バインディング
    "roles/serviceusage.serviceUsageAdmin",  # API 有効化
    "roles/dataproc.editor",                 # Dataproc クラスター作成
  ]
}

variable "ci_apply_permissions" {
  description = "apply 用 SA のカスタムロールに入れる個別権限。予定義ロールが過大な領域だけをここで賄う。apply が 403 で落ちたらエラーが要求した権限を足すこと。リソース種別を増やすときは create だけでなく delete / update も同時に揃える。"
  type        = list(string)

  # 予定義ロールの中身を先回りで写さない（使わない権限が混ざり最小権限でなくなる）。
  #
  # ただし Terraform はリソースの一生を管理するため、create だけでは足りない。
  # 403 は作成時にしか出ないので片側だけ埋まりやすく、destroy や tfvars 変更で必ず止まる
  # （Dataproc 無効化で compute.firewalls.delete が無く中断した）。
  # そのため create を持つ種別に限り delete / update も揃えておく。
  # 種別自体を増やすときは、実際に 403 で要求されたことを根拠にする。
  # 例外: LB・Cloud Armor は、リソースが入る前に権限だけを先に入れる（global 層は CI から
  # apply せず、逆順だと terraform_gcp_k8s_apply が 403 で落ちるため）。根拠は 403 ではなく、リソースごとの
  # 公式の必要権限。足りなければリソースを入れる apply の 403 で足す。
  # 例外: Secret Manager は、roles/secretmanager.admin の代わりに、その中身から Terraform が使う分だけ
  # 先に入れた。根拠は 403 ではない。足りなければ 403 が要求した権限を足す（versions.access は足さない）。
  default = [
    # infra apply: my-infra-test-fw-internal ほか firewall 4 本
    # delete は Dataproc 無効化で実際に要求された。update はルール書き換え用。
    "compute.firewalls.create",
    "compute.firewalls.delete",
    "compute.firewalls.update",

    # infra apply: my-infra-test-bastion / -gitlab-runner
    "compute.instances.create",
    "compute.instances.delete",
    "compute.instances.update",
    "compute.instances.setLabels",
    "compute.instances.setMetadata",
    "compute.instances.setServiceAccount",
    "compute.instances.setTags",
    # machine_type は tfvars で変えられる。GCE は停止 → 変更 → 起動を要求する。
    "compute.instances.setMachineType",
    "compute.instances.stop",
    "compute.instances.start",

    "compute.disks.create",
    "compute.disks.delete",

    # Runner VM・踏み台 VM のインスタンススケジュール（環境 infra の instance_schedule.tf）。
    # 403 の実測ではなく公式の必要権限の表を根拠にする（作成・削除と、VM への付け外し）。
    # https://cloud.google.com/compute/docs/instances/schedule-instance-start-stop
    # update は時刻の変更（resourcePolicies.patch）に要る。apply SA の予定義ロールには無い。
    # この層は CI から apply しないため、instance_schedule.tf を main へマージする前に
    # ローカル apply しておくこと（dns.managedZones.* と同じ順序）。
    "compute.resourcePolicies.create",
    "compute.resourcePolicies.delete",
    "compute.resourcePolicies.get",
    "compute.resourcePolicies.update",
    "compute.resourcePolicies.use",
    "compute.instances.addResourcePolicies",
    "compute.instances.removeResourcePolicies",

    # infra apply: 踏み台の google_iap_tunnel_instance_iam_binding
    # roles/iap.admin は Cloud Armor と OAuth ブランド設定まで引き込むため使わない。
    "iap.tunnelInstances.getIamPolicy",
    "iap.tunnelInstances.setIamPolicy",

    # infra apply: google_project_iam_custom_role（Vault unseal 鍵の
    # cryptoKeys.get 用カスタムロール）。get は作成前の既存/削除済みチェックで実際に
    # 403 になった。同じ理由で create / update / delete も揃える。
    "iam.roles.create",
    "iam.roles.get",
    "iam.roles.update",
    "iam.roles.delete",

    # Kong 公開ドメインの Cloud DNS ゾーン（環境 infra の dns.tf）と、その中のレコード
    # （kubernetes 層のワイルドカード A / CAA）。roles/dns.admin を避けた理由は
    # ci_apply_sa_roles 側の注記を参照。レコードの作成・削除・更新は provider が
    # changes.create にまとめて投げ、完了まで changes.get でポーリングする。
    # 種別を増やす方針どおり create / delete / update を揃える。get / list は
    # plan / refresh が読むぶんで、apply SA も refresh を回すため必要。
    # この層は CI から apply しない（scripts/setup-gcp-test.sh の bootstrap-global）ため、
    # 環境 infra に dns.tf を入れる変更を main へマージする前にローカル apply しておくこと。
    # 逆順にすると terraform_gcp_infra_apply が dns.managedZones.create の 403 で落ちる。
    "dns.managedZones.create",
    "dns.managedZones.delete",
    "dns.managedZones.get",
    "dns.managedZones.list",
    "dns.managedZones.update",
    "dns.changes.create",
    "dns.changes.get",
    "dns.changes.list",
    "dns.resourceRecordSets.create",
    "dns.resourceRecordSets.delete",
    "dns.resourceRecordSets.get",
    "dns.resourceRecordSets.list",
    "dns.resourceRecordSets.update",

    # ⚠️ この層は CI から apply しない。environments/gcp/test/infra の flow-logs.tf を main に入れる前に
    #    ローカルで apply する。逆順だと terraform_gcp_infra_apply が logging.buckets.create の 403 で落ちる。
    # VPC フローログ用の Cloud Logging バケットと Sink
    # （environments/gcp/test/infra/flow-logs.tf）。create / delete / update を揃える。
    # undelete は入れない（Terraform は呼ばない）。バケット ID には random_id の接尾辞が付き、
    # teardown 後の再構築は別の ID になるので、削除後 7 日の ID 予約に当たらない
    # （environments/gcp/test/infra/flow-logs.tf）。
    "logging.buckets.create",
    "logging.buckets.delete",
    "logging.buckets.get",
    "logging.buckets.list",
    "logging.buckets.update",
    "logging.sinks.create",
    "logging.sinks.delete",
    "logging.sinks.get",
    "logging.sinks.list",
    "logging.sinks.update",

    # ⚠️ 上と同じく、environments/gcp/test/infra の kong-access-logs.tf を main に入れる前にローカルで apply する。
    # Kong の proxy のログを _Default から外す除外（google_logging_project_exclusion。_Default の Sink の除外を
    # 作る API）。
    "logging.exclusions.create",
    "logging.exclusions.delete",
    "logging.exclusions.get",
    "logging.exclusions.list",
    "logging.exclusions.update",

    # Cloud Logging のバケットの作成は長時間操作（LRO）で、provider が完了を待つのに
    # logging.operations.get を使う。無いと、バケットは作られるのに terraform_gcp_infra_apply が
    # 「Error waiting for Bucket to create ... 403 logging.operations.get denied」で落ち、
    # バケットが state に入らないまま残る（kong-access-logs の初回 apply）。
    # MR の plan は作成を実行しないので、この権限不足は apply まで見えない。
    "logging.operations.get",

    # 監査ログのログベースアラートのポリシーと通知チャネル（Slack と、通知の送信失敗を知らせるメール）
    # （権限だけ先に足す。使うのは環境 infra 層の modules/gcp/audit-log-alerts）。
    # global を main から apply してから、モジュールを入れる変更をマージする（逆順だと terraform_gcp_infra_apply が 403 で落ちる）。
    # 403 の実測ではなく、リソースごとの公式の必要権限を根拠にする。足りなければ apply の 403 が要求した権限を足すこと。
    # verification 系（monitoring.notificationChannels.sendVerificationCode など）は足さない。GCP test で
    # メールの通知チャネルを作って読んだところ verificationStatus が付かなかった（検証が要らない種別。Monitoring API の
    # NotificationChannel の説明では、機能しないとされるのは UNVERIFIED のときだけ）。
    # ⚠️ provider は検証の API を呼ばないので、検証が要る種別を足しても 403 は出ず、作られるが届かないチャネルになる。
    #    メールが実際に届くかは、鳴らして受信を見るまで分からない。GCP test の手順は、アラートを入れる変更で
    #    terraform/environments/gcp/test/infra/README.md の「通知が止まったときの検知（N-1）」に入る。
    # create を持つ種別なので delete / update も揃える。
    # ⚠️ 限界: プロジェクト全体のアラートポリシー・通知チャネルに効く（リソースで絞れない）。apply 用 SA は
    #    Terraform の管理外のポリシー・チャネルも変更・削除できる。
    # ⚠️ monitoring.notificationChannels.* は custom role での対応が TESTING（
    #    gcloud iam list-testable-permissions で確認。alertPolicies.* は SUPPORTED）。使えるが、Google が予告なく
    #    挙動を変えうる。通知チャネルの apply が 403 になったら、まずこの権限が custom role で効いているかを見る。
    "monitoring.alertPolicies.create",
    "monitoring.alertPolicies.delete",
    "monitoring.alertPolicies.get",
    "monitoring.alertPolicies.list",
    "monitoring.alertPolicies.update",
    "monitoring.notificationChannels.create",
    "monitoring.notificationChannels.delete",
    "monitoring.notificationChannels.get",
    "monitoring.notificationChannels.list",
    "monitoring.notificationChannels.update",
    # ログベースのアラートポリシー（condition_matched_log）は、monitoring.alertPolicies.* だけでは作れない。
    # terraform_gcp_infra_apply が「Permission 'logging.notificationRules.create' denied」の 403 で
    # 落ちた（実測）。ポリシーの create / update / delete / get / list が Cloud Logging 側の権限も要求する。
    # custom role での対応は SUPPORTED（gcloud iam list-testable-permissions で確認）。
    # 403 で実測したのは create だけ。create を持つ種別は delete / update も揃える方針なので get / list も含めて 5 本足す。
    # plan 側は足さない: roles/viewer が logging.notificationRules.get / list を持つ（gcloud iam roles describe で確認）。
    # ⚠️ 限界: プロジェクト全体の通知ルールに効く（リソースで絞れない）。apply 用 SA は Terraform の管理外の
    #    通知ルールも変更・削除できる。上の monitoring.* と同じ限界。
    # ⚠️ この層は CI から apply しない。main へ入れたら global/gcp をローカル apply してから、infra の apply を再実行する。
    "logging.notificationRules.create",
    "logging.notificationRules.delete",
    "logging.notificationRules.get",
    "logging.notificationRules.list",
    "logging.notificationRules.update",

    # 入口の L7 LB（グローバル外部 Application LB）と Cloud Armor（権限だけ先に足す。
    # 使うのは環境 infra / kubernetes 層の modules/gcp/edge で、別の作業で入る）。
    # roles/compute.securityAdmin は Cloud Armor と組織ファイアウォールポリシーまで引き込むため使わず（上の注記）、
    # 使う種別だけを create / delete / update（と LB が互いを参照するための use）まで揃える。
    # 403 の実測ではなく、リソースごとの公式の必要権限を根拠にしている。足りなければ modules/gcp/edge の apply が
    # 403 で要求した権限を足すこと。plan 側は roles/viewer が compute.*.get / list を持つので足さない。
    # この層は CI から apply しない。modules/gcp/edge を main へマージする前にローカル apply しておくこと
    # （逆順だと terraform_gcp_k8s_apply が 403 で落ちる）。
    # ⚠️ 限界: 下の compute.* はプロジェクト全体の同じ種別に効く（リソース名・ラベルで絞っていない）。GKE が作る
    #    LB の backendServices / forwardingRules なども delete / update できる。カスタムロールの権限は
    #    リソースで絞れず、絞るなら IAM Condition 付きの別ロールにする必要がある。LB の名前が決まった段階で、
    #    LB 用の権限を別のカスタムロール + resource.name の接頭辞の条件に分けて絞る（AWS の apply_edge の
    #    専用タグ条件に対応する）。それまでの間、GCP はプロジェクトが環境ごとに別なので、環境をまたいで
    #    消せる経路はない。
    # グローバル静的 IP
    "compute.globalAddresses.create",
    "compute.globalAddresses.delete",
    "compute.globalAddresses.get",
    "compute.globalAddresses.use",
    "compute.globalAddresses.setLabels",
    # ヘルスチェック（port_specification = USE_FIXED_PORT 8100）
    "compute.healthChecks.create",
    "compute.healthChecks.delete",
    "compute.healthChecks.get",
    "compute.healthChecks.update",
    "compute.healthChecks.use",
    "compute.healthChecks.useReadOnly",
    # バックエンドサービス（standalone NEG を参照し、Cloud Armor のポリシーを付ける）
    "compute.backendServices.create",
    "compute.backendServices.delete",
    "compute.backendServices.get",
    "compute.backendServices.update",
    "compute.backendServices.use",
    "compute.backendServices.setSecurityPolicy",
    "compute.networkEndpointGroups.get",
    "compute.networkEndpointGroups.use",
    # URL マップ・ターゲット HTTP プロキシ・転送ルール
    "compute.urlMaps.create",
    "compute.urlMaps.delete",
    "compute.urlMaps.get",
    "compute.urlMaps.update",
    "compute.urlMaps.use",
    "compute.targetHttpProxies.create",
    "compute.targetHttpProxies.delete",
    "compute.targetHttpProxies.get",
    "compute.targetHttpProxies.setUrlMap",
    "compute.targetHttpProxies.use",
    "compute.globalForwardingRules.create",
    "compute.globalForwardingRules.delete",
    "compute.globalForwardingRules.get",
    "compute.globalForwardingRules.setTarget",
    # Cloud Armor のセキュリティポリシー（preview → enforce の切り替えは update）
    "compute.securityPolicies.create",
    "compute.securityPolicies.delete",
    "compute.securityPolicies.get",
    "compute.securityPolicies.update",
    "compute.securityPolicies.use",
    # グローバルのオペレーションの完了待ち
    "compute.globalOperations.get",

    # Secret Manager（roles/secretmanager.admin の代わり）。admin の中身から、Terraform が使うリソース
    # （Secret・版・Secret の IAM）の分だけ選んだ。versions.access（中身を読む）と versions.destroy（取り消せない
    # 削除）は入れない。読む必要がある Secret（Slack のトークン）には、環境 infra 層が Secret ごとに
    # secretAccessor を付ける。
    # 適用順: 環境 infra 層を main から apply してから、この層をローカル apply する。逆だと、
    # audit_log_alerts.enabled = true のとき terraform_gcp_infra_apply が Slack のトークンの読み取りで 403 になる。
    # 更地の再構築（global が先・infra が後）では、Secret を -target で先に作ると、本 apply の plan が付与より先に
    # ephemeral を開いて 403 になり、再実行でも直らない。scripts/setup-gcp-test/bootstrap-alert-token.sh は
    # token_reader も -target に入れ、版の登録の後に apply SA で版を読めるまで待つ。-target を使わずに
    # Secret と付与を同じ apply で作る経路は、読み取りが IAM の反映前に走りうる（再実行で通る）。
    # ⚠️ 限界: apply SA は自分に secretAccessor を付け直せる（projectIamAdmin 下の setIamPolicy、
    # serviceAccountAdmin で別 SA を impersonate）。防げるのは、コードの誤りによる読み取りまで。
    "secretmanager.secrets.create",
    "secretmanager.secrets.delete",
    "secretmanager.secrets.get",
    "secretmanager.secrets.list",
    "secretmanager.secrets.update",
    "secretmanager.secrets.getIamPolicy",
    "secretmanager.secrets.setIamPolicy",
    "secretmanager.versions.add",
    "secretmanager.versions.disable",
    "secretmanager.versions.enable",
    "secretmanager.versions.get",
    "secretmanager.versions.list",
  ]
}

# ============================================================
# 人間向け IAM 変数
# ============================================================
# member は "user:" / "group:" のどちらでも指定できる。

variable "project_viewers" {
  description = "プロジェクトの閲覧（roles/viewer）を許可するメンバー"
  type        = list(string)
  default     = []
  validation {
    condition = alltrue([
      for m in var.project_viewers :
      can(regex("^(user|group|serviceAccount):.+", m))
    ])
    error_message = "各要素は 'user:'、'group:'、'serviceAccount:' のいずれかで始めてください（例: user:foo@example.com）。"
  }
}

variable "terraform_operators" {
  description = "plan 用 SA の impersonate を許可するメンバー"
  type        = list(string)
  default     = []
  validation {
    condition = alltrue([
      for m in var.terraform_operators :
      can(regex("^(user|group|serviceAccount):.+", m))
    ])
    error_message = "各要素は 'user:'、'group:'、'serviceAccount:' のいずれかで始めてください（例: user:foo@example.com）。"
  }
}

variable "terraform_appliers" {
  description = "apply 用 SA の impersonate を許可するメンバー。apply SA は projectIamAdmin を含むため terraform_operators より絞ること"
  type        = list(string)
  default     = []
  validation {
    condition = alltrue([
      for m in var.terraform_appliers :
      can(regex("^(user|group|serviceAccount):.+", m))
    ])
    error_message = "各要素は 'user:'、'group:'、'serviceAccount:' のいずれかで始めてください（例: user:foo@example.com）。"
  }
}
