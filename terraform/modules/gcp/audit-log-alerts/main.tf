# ============================================================
# 監査ログのログベースアラート 6 本（L-1〜L-5 と通知の送信失敗 N-1）と Slack の通知チャネル
# ============================================================
# AWS では GuardDuty が CloudTrail を読んで不審なクラウド API の操作を Slack に届けている。
# GCP には同じものが無いので、Cloud Audit Logs の管理系の書き込み（Admin Activity）に決めた
# 操作が現れたら Slack に通知する。
#
# 見るのは Admin Activity（_Required に入り、無効にできない）だけなので、データアクセスログ
# が無くても鳴る。
#
# 所有者: Terraform（呼び出す root の state）。Slack のトークンの値だけは Terraform の外
# （手で Secret Manager に登録）にある。
#
# フィルタの根拠:
#   確認済み（GCP test の実ログ 30 日分で、メソッド名と形を読んだ）: IAM の SetIAMPolicy、
#     プロジェクトの SetIamPolicy（serviceData.policyDelta.bindingDeltas）、GKE の UpdateCluster
#   実機で確認済み（GCP test で実際に操作して実ログに当てた。陰性対照も確認）: L-1〜L-5 の全部。
#     ログのフィルタが当たることまでで、Slack への到達は別（README の確かめ方）。
#
# 検知しない経路（L-2 は 4 ロールの付与と SA の IAM ポリシーの変更だけを見る）: roles/iam.securityAdmin・
# roles/resourcemanager.projectIamAdmin・roles/iam.serviceAccountKeyAdmin など他の強いロールの付与、
# フォルダ・組織の IAM の変更、カスタムロールへの権限の追加。見たいロールが増えたら L-2 (a) の role の列に足す。
# L-5 は認可済みネットワークの 0.0.0.0/0 を文字列の完全一致で見る。0.0.0.0/1 + 128.0.0.0/1 のような分割や /8 程度の
# 広い範囲の追加は鳴らない（公開 IP を有効にする操作は ipv4Enabled=true で鳴るので、抜けるのは公開 IP が既に有効な
# インスタンスに広い範囲を足す場合だけ）。この抜けは受け入れる。
#
# 重大度（severity）: 認証情報の持ち出し・権限昇格・DB の公開に直結する L-1・L-2・L-5 は CRITICAL、
# 破壊だが戻せる（破棄のスケジュール中は Restore できる）L-3 は ERROR、誤報を許容した広い条件の L-4 は WARNING、
# 通知経路の故障の N-1 は ERROR。
#
# 通知が黙って止まる場合（トークンの失効・ボットのチャンネルからの退出）は、下の N-1（メール）で知らせる。
# enable_alerts = false のままの放置は見ない。「通知が来ない」は「操作が無い」を意味しない。
#
# ⚠️ ログのフィルタは、繰り返しのフィールド（bindingDeltas・diffs）の条件を要素ごとにでなく、
#    ログ 1 件の中のどれかの要素で満たす。例: 1 件の SetIamPolicy で viewer を ADD し editor を
#    REMOVE すると、「ADD かつ role が editor」を満たして鳴る。誤報の側に倒れるので許容する。

locals {
  name_prefix = "my-infra-${var.environment}"
  # Slack のメッセージの先頭。AWS（GuardDuty）と同じチャンネルに届くので、クラウドと環境を入れる
  title_prefix = "[GCP/${var.environment}]"

  admin_activity = "log_id(\"cloudaudit.googleapis.com/activity\")"

  audit_alerts = {
    "L-1" = {
      severity = "CRITICAL"
      summary  = "サービスアカウントキーの作成"
      filter   = <<-EOT
        ${local.admin_activity}
        AND protoPayload.serviceName="iam.googleapis.com"
        AND protoPayload.methodName=("google.iam.admin.v1.CreateServiceAccountKey" OR "google.iam.admin.v1.UploadServiceAccountKey")
      EOT
      detail   = "サービスアカウントのキーが作られた（または公開鍵がアップロードされた）。認証情報を持ち出して外から使う経路。心当たりが無ければ、キーを無効化して作成者（principalEmail）を調べる。"
    }
    "L-2" = {
      severity = "CRITICAL"
      summary  = "IAM の権限昇格（ロール付与・SA の IAM 変更）"
      filter   = <<-EOT
        ${local.admin_activity}
        AND (
          (
            protoPayload.serviceName="cloudresourcemanager.googleapis.com"
            AND protoPayload.methodName="SetIamPolicy"
            AND protoPayload.serviceData.policyDelta.bindingDeltas.action="ADD"
            AND protoPayload.serviceData.policyDelta.bindingDeltas.role=("roles/owner" OR "roles/editor" OR "roles/iam.serviceAccountTokenCreator" OR "roles/iam.serviceAccountUser")
          )
          OR
          (
            protoPayload.serviceName="iam.googleapis.com"
            AND protoPayload.methodName="google.iam.admin.v1.SetIAMPolicy"
          )
        )
      EOT
      detail   = "(a) プロジェクトの IAM ポリシーに owner・editor・serviceAccountTokenCreator・serviceAccountUser が付与された、または (b) サービスアカウントのリソースの IAM ポリシーが変更された。権限昇格の経路。心当たりが無ければ付与を外し、変更者（principalEmail）を調べる。Terraform の apply が Workload Identity の binding を足したときも (b) で鳴る。変更者が apply 用の SA で、その pipeline の変更と一致するなら想定どおり。"
    }
    "L-3" = {
      severity = "ERROR"
      summary  = "KMS 鍵のバージョンの無効化・破棄のスケジュール"
      filter   = <<-EOT
        ${local.admin_activity}
        AND protoPayload.serviceName="cloudkms.googleapis.com"
        AND (
          protoPayload.methodName:"DestroyCryptoKeyVersion"
          OR (
            protoPayload.methodName:"UpdateCryptoKeyVersion"
            AND protoPayload.request.cryptoKeyVersion.state="DISABLED"
          )
        )
      EOT
      detail   = "KMS 鍵のバージョンが無効化された、または破棄がスケジュールされた。データを読めなくする破壊の経路。破棄のスケジュール中なら RestoreCryptoKeyVersion で戻せる。"
    }
    "L-4" = {
      severity = "WARNING"
      summary  = "GKE の承認済みネットワークの変更"
      # GCP test のクラスタで実測した。UpdateCluster の監査ログの request.update に入る項目は
      # 呼び方で違う: gcloud は desiredControlPlaneEndpointsConfig.ipEndpointsConfig.authorizedNetworksConfig に入るが、
      # 旧来の desiredMasterAuthorizedNetworksConfig（REST の v1 で送った場合）は request.update が空（{}）で記録され、
      # 変更の中身が読めない。Terraform provider がどちらで送るかは確かめていないので、どちらでも鳴るよう、
      # 「中身が読める項目」に加えて「ノードプール・通知・ノードの版の更新ではない UpdateCluster」も対象にする。
      # 実ログに当てた結果: 4 件の変更（gcloud 1、REST 3）すべてに一致し、直近 30 日の他の UpdateCluster
      # （ノードプールの autoscaling・ノードの版・通知の設定）には一致しなかった。ラベルの変更は SetLabels で別のメソッド。
      # request.name / request.clusterId のどちらかを要るのは、長時間操作の完了時のログ（operation.last=true）を除くため。
      # 完了時のログは request を持たず、下の「どれでもない UpdateCluster」に当たる。GCP test の
      # 30 日分で実測: UpdateCluster は開始 55 件（request.name あり）・完了 55 件（request なし）の組で、この条件を外すと
      # 完了の 55 件すべて（ノードプールの更新なども含む）に一致した。条件ありでは 4 件（承認済みネットワークの変更）だけ。
      # clusterId は、name の代わりに旧来の projectId / zone / clusterId でクラスタを指す要求（v1 で受け付けられる）を
      # 落とさないため。旧来の形の実ログは未確認。
      # desiredMaintenancePolicy（メンテナンスウィンドウ）は除く。フィールド名は公式の記述による推定で、実ログでは未確認。
      # 限界: 後者の条件は、上の 4 項目以外の設定変更（コントロールプレーンの版・リリースチャンネルなど）でも鳴る。
      #   誤報は許容し、出たら除外する項目をここに足す。GCP test の 30 日分で実測: request.name ありの
      #   UpdateCluster 52 件は、ノードプールの autoscaling 45・request.update が空 3・通知 2・承認済みネットワーク 1・
      #   ノードの版 1 で、コントロールプレーンの版・リリースチャンネルの変更は 0 件。自動アップグレードは別メソッド
      #   （ClusterManagerInternal.UpdateClusterInternal、14 件）で、このフィルタに当たらない。
      filter = <<-EOT
        ${local.admin_activity}
        AND protoPayload.serviceName="container.googleapis.com"
        AND protoPayload.methodName="google.container.v1.ClusterManager.UpdateCluster"
        AND (protoPayload.request.name:* OR protoPayload.request.clusterId:*)
        AND (
          protoPayload.request.update.desiredControlPlaneEndpointsConfig:*
          OR protoPayload.request.update.desiredMasterAuthorizedNetworksConfig:*
          OR protoPayload.request.update.desiredPrivateClusterConfig:*
          OR protoPayload.request.update.desiredEnablePrivateEndpoint:*
          OR (
            NOT protoPayload.request.update.desiredNodePoolId:*
            AND NOT protoPayload.request.update.desiredNotificationConfig:*
            AND NOT protoPayload.request.update.desiredNodeVersion:*
            AND NOT protoPayload.request.update.desiredMaintenancePolicy:*
          )
        )
      EOT
      detail = "GKE クラスタの承認済みネットワーク、またはコントロールプレーンのエンドポイントの設定が変更された。クラスタへの入口を広げる経路。Terraform の apply による変更なら、その pipeline と一致するか確かめる。"
    }
    "L-5" = {
      severity = "CRITICAL"
      summary  = "Cloud SQL の公開 IP の有効化・認可済みネットワークの変更"
      # GCP test の使い捨てインスタンスで実測した。API を直接呼んだ操作（gcloud・Terraform の patch）の
      # 監査ログには request.body（SqlInstancesPatchRequest）が入り、ipConfiguration の値がそのまま読める。
      # 拒否された要求（400）も同じ形で記録されるので、通らなかった試みでも鳴る（狙いどおり）。
      # 実ログに当てた結果: ipv4Enabled=true と 0.0.0.0/0 の 2 件に一致し、192.0.2.0/24 の追加と
      # バックアップ時刻の変更には一致しなかった。
      # 限界: インスタンスの起動・停止・メンテナンスの版の更新は request が無く（metadata.intents のみ）、
      #   この条件には当たらない（それらは IP 設定を変えない）。
      filter = <<-EOT
        ${local.admin_activity}
        AND protoPayload.serviceName="cloudsql.googleapis.com"
        AND protoPayload.methodName=("cloudsql.instances.update" OR "cloudsql.instances.create")
        AND (
          protoPayload.request.body.settings.ipConfiguration.ipv4Enabled=true
          OR protoPayload.request.body.settings.ipConfiguration.authorizedNetworks.value="0.0.0.0/0"
        )
      EOT
      detail = "Cloud SQL の公開 IP の有効化、または認可済みネットワークへの 0.0.0.0/0 の追加が要求された（拒否された試みも含む）。データベースを外から読む経路。0.0.0.0/0 が入っていないか、公開 IP が有効になっていないかを確かめる。"
    }
  }
}

# ============================================================
# Slack の通知チャネル（トークンは state に残さない）
# ============================================================
# トークンを入れる Secret の「入れ物」だけを Terraform が作り、値は手で登録する。
# 値を Terraform の変数や tfvars に通すと、plan の artifact・CI のログ・state のどこかに残りうる。
#
# 通知チャネルへは sensitive_labels.auth_token_wo（write-only）で渡す。ephemeral で読んだ値は state にも
# plan にも保存されない（GCP test で state に 0 件を確認）。
#
# 版は "latest" ではなく番号で固定する。latest だと、版を足しただけで次の plan から読む値が変わるのに
# auth_token_wo_version が変わらず、通知チャネルへ反映されない（反映された気になる）状態になる。

resource "google_secret_manager_secret" "slack_token" {
  project   = var.project_id
  secret_id = "${local.name_prefix}-slack-alert-token"
  labels = {
    environment = var.environment
    managed_by  = "terraform"
  }

  replication {
    auto {}
    # customer_managed_encryption 未指定（Google 管理鍵）。replication は ForceNew で、後から CMEK を足すと
    # Secret ごと再作成され、手で登録した値が失われる。staging で CMEK にするなら、最初の apply の前に決めること
    # （modules/gcp/database の db_master と同じ注意）。
  }
}

# main の plan で使う SA などに、この Secret 1 本だけを読ませる（variables.tf の token_reader_members）。
# enable_alerts に関係なく Secret と同じ apply で作る。enable_alerts = true にする MR がマージされた時点で、
# main の plan がトークンを読めるようにしておくため（付与が後だと、その main の plan が 403 で落ちる）。
resource "google_secret_manager_secret_iam_member" "token_reader" {
  for_each = toset(var.token_reader_members)

  project   = var.project_id
  secret_id = google_secret_manager_secret.slack_token.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = each.value
}

ephemeral "google_secret_manager_secret_version" "slack_token" {
  # read_token = false（MR の plan）は読まない。読むのは main の plan・apply・手元
  count = var.enable_alerts && var.read_token ? 1 : 0

  project = var.project_id
  secret  = google_secret_manager_secret.slack_token.secret_id
  version = tostring(var.slack_token_secret_version)

  # token_reader への depends_on は付けない。付けると、付与に未適用の変更がある plan で読み取りが apply まで
  # 遅らされ、main の plan が「読めること」を確かめないまま緑になる。付けなければ、付与が未適用のまま
  # enable_alerts = true にした main の plan は 403 で赤になり、apply の前に分かる（付与は enable_alerts = false の
  # 初回 apply か、GCP test の bootstrap-alert-token → apply-infra の apply で Secret と一緒に入るので、
  # どちらの手順でも通常は起きない）。
}

resource "google_monitoring_notification_channel" "slack" {
  count = var.enable_alerts ? 1 : 0

  project      = var.project_id
  display_name = "${local.title_prefix} セキュリティ通知（Slack）"
  type         = "slack"

  labels = {
    channel_name = var.slack_channel_name
  }

  sensitive_labels {
    # read_token = false（MR の plan）は、トークンを読まず、保存されない目印の値を渡す。provider が認証項目の
    # どれか 1 つを必須にしていて、null にできない。write-only は state にも差分にも残らないので、plan に差分は出ない。
    # ⚠️ read_token = false で apply すると、作成時にこの目印が送られて通知が届かなくなる。false は MR の plan と、setup の保存しない確認用の plan だけが渡す
    auth_token_wo         = var.read_token ? one(ephemeral.google_secret_manager_secret_version.slack_token[*].secret_data) : "plan-only-not-a-token"
    auth_token_wo_version = var.slack_token_secret_version
  }
}

# ============================================================
# ログベースアラート（ログ一致型。メトリクスを経由しない）
# ============================================================

resource "google_monitoring_alert_policy" "audit" {
  for_each = var.enable_alerts ? local.audit_alerts : {}

  project      = var.project_id
  display_name = "${local.title_prefix} ${each.key}: ${each.value.summary}"
  combiner     = "OR"
  enabled      = true
  severity     = each.value.severity

  # display_name は 100 文字までで、実測では UTF-8 のバイト数で数える（GCP test の apply が
  # 「display_name must not be more than 100 characters」の 400 で落ちた。L-4 は 55 文字・125 バイト、L-5 は 51 文字・93 バイトで、
  # 前者だけ落ちた）。Terraform の length は文字数なので、base64 の長さ（バイト数 / 3 の切り上げ × 4）で、
  # 99 バイト以下（33 × 4 = 132 以下）かを見る。summary を足す・変えるときに plan で止める。
  lifecycle {
    precondition {
      condition     = length(base64encode("${local.title_prefix} ${each.key}: ${each.value.summary}")) <= 132
      error_message = "アラートの display_name（${local.title_prefix} ${each.key}: ${each.value.summary}）が 99 バイトを超えます（GCP の上限は 100 で、バイト数で数える）。summary を短くしてください（詳しい説明は detail に書く）。"
    }
  }

  user_labels = {
    environment = var.environment
    alert_id    = lower(each.key)
    team        = "infra"
    managed_by  = "terraform"
  }

  conditions {
    display_name = "${each.key}: ${each.value.summary}"

    condition_matched_log {
      filter = trimspace(each.value.filter)
    }
  }

  alert_strategy {
    # ログ一致型は notification_rate_limit が必須。同じポリシーの通知はこの間隔に 1 通にまとまる
    notification_rate_limit {
      period = "${var.notification_rate_limit_seconds}s"
    }
    auto_close = "${var.auto_close_seconds}s"
  }

  notification_channels = [google_monitoring_notification_channel.slack[0].id]

  documentation {
    mime_type = "text/markdown"
    content   = <<-EOT
      **${local.title_prefix} ${each.key}: ${each.value.summary}**

      ${each.value.detail}

      - プロジェクト: `${var.project_id}`
      - 調べる: Logs Explorer で、このアラートのログ（`logName` が `cloudaudit.googleapis.com%2Factivity`）を開き、`protoPayload.authenticationInfo.principalEmail`（誰が）と `protoPayload.methodName`（何を）を見る
    EOT
  }
}

# ============================================================
# 通知が黙って止まったときの検知（メール）
# ============================================================
# トークンの失効・ボットのチャンネルからの退出・Slack 側の障害で、アラートは鳴っているのに Slack に届かないことがある。
# 「通知が来ない」が「操作が無い」と読まれないよう、Cloud Monitoring が通知の送信失敗を残すログ
# （monitoring.googleapis.com/notification_channel_events、resource.type = stackdriver_notification_channel、
# severity = ERROR。公式: Troubleshoot missing notifications）をメールで知らせる。Slack では知らせられない。
# 対象はこのモジュールの Slack チャネルに絞らず、プロジェクト内のすべての通知チャネル（意図どおり。
# アップグレード通知など、後から入るチャネルが黙って届かなくなるのも同じく困るため）。
#
# 確認済み（GCP test）: ボットを通知先のチャンネルから外して L-1 を鳴らすと、Slack の失敗が
#    このログに ERROR（summary=not_in_channel）で残り、約 1 分半後に N-1 のインシデントが開いて、メールが届いた。
#    トークンの失効は試していない（失敗の種類が違うだけで、同じログの経路と推定）。
# ⚠️ メールの宛先に group は使えない（組織の外の送信元 alerting-noreply@google.com を group が受け付けないと届かない。
#    実測。variables.tf の failure_email）。
# ⚠️ 見ないもの: enable_alerts = false のままの放置、通知チャネルがそもそも作られていない状態。

resource "google_monitoring_notification_channel" "failure_email" {
  count = var.enable_alerts && var.failure_email != "" ? 1 : 0

  project      = var.project_id
  display_name = "${local.title_prefix} 通知の送信失敗（メール）"
  type         = "email"

  labels = {
    email_address = var.failure_email
  }
}

resource "google_monitoring_alert_policy" "notification_failure" {
  count = var.enable_alerts && var.failure_email != "" ? 1 : 0

  project      = var.project_id
  display_name = "${local.title_prefix} N-1: アラートの通知の送信失敗"
  combiner     = "OR"
  enabled      = true
  severity     = "ERROR"

  user_labels = {
    environment = var.environment
    alert_id    = "n-1"
    team        = "infra"
    managed_by  = "terraform"
  }

  conditions {
    display_name = "N-1: 通知の送信失敗"

    condition_matched_log {
      filter = "log_id(\"monitoring.googleapis.com/notification_channel_events\") AND resource.type=\"stackdriver_notification_channel\" AND severity>=ERROR"
    }
  }

  alert_strategy {
    notification_rate_limit {
      period = "${var.notification_rate_limit_seconds}s"
    }
    auto_close = "${var.auto_close_seconds}s"
  }

  # Slack には送らない（Slack が壊れていることを知らせるためのアラート）
  notification_channels = [google_monitoring_notification_channel.failure_email[0].id]

  documentation {
    mime_type = "text/markdown"
    content   = <<-EOT
      **${local.title_prefix} N-1: アラートの通知の送信失敗**

      プロジェクト内のいずれかの通知チャネル（監査ログの Slack を含む）で、通知の送信が失敗した。
      監査ログの Slack なら、トークンの失効、ボットのチャンネルからの退出、Slack 側の障害のどれかで、
      この間 L-1〜L-5 の通知は届かない（操作が無いのではなく、届いていない）。

      - 確認: Logs Explorer で `logName="projects/${var.project_id}/logs/monitoring.googleapis.com%2Fnotification_channel_events"` と `severity>=ERROR` を開き、エントリの `resource.labels` でどの通知チャネルの失敗かを見る（`gcloud beta monitoring channels list` の name と照らす）
      - 監査ログの Slack なら直す: トークンを再発行して Secret Manager に新しい版を登録し、`slack_token_secret_version` を上げて apply する。ボットが通知先のチャンネルに入っているかも見る
    EOT
  }
}
