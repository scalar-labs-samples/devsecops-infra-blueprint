# Runner VM と踏み台 VM を夜間に止め、朝に起こす。
# GKE ノードプールと Cloud SQL は scripts/env-gcp.sh が止める（順序と起動後の確認が要るため）。
#
# 時刻は env:stop:gcp / env:start:gcp のパイプラインスケジュールと組で決める。
# どちらのジョブも Runner VM の上で動くため、停止は「ジョブが終わった後」、
# 起動は「ジョブが来る前」でなければならない。開始は最大 15 分遅れる（公式:
# "might take up to 15 minutes past the scheduled time"）ので、その分を見込んで空ける。
#
# VM を止めるのは Compute Engine のサービスエージェント。compute.instances.start / stop は
# roles/compute.serviceAgent に含まれる（gcloud iam roles describe で 確認）ため、
# ロールの追加は要らない。
#
# desired_status を書かない限り、スケジュールが止めた VM は plan に差分を出さない。
# 時刻の変更は in-place（provider 7.46.2 のソースで確認: instance_schedule_policy を PATCH で更新し、instance_schedule_policy 配下に ForceNew は無い。ForceNew は region・project などトップレベルの属性）。
resource "google_compute_resource_policy" "instance_schedule" {
  count = var.instance_schedule == null ? 0 : 1

  name        = "my-infra-${local.environment}-instance-schedule"
  region      = var.region
  description = "Runner VM と踏み台 VM の夜間停止・朝の起動"

  instance_schedule_policy {
    time_zone = var.instance_schedule.time_zone

    vm_start_schedule {
      schedule = var.instance_schedule.start
    }

    vm_stop_schedule {
      schedule = var.instance_schedule.stop
    }
  }

  # instance_schedule を null にする apply（切り戻し）で、VM から外す前にポリシーを消して
  # "in use" で落ちるのを防ぐ。既定の順序は「ポリシー削除 → VM 更新」（terraform_data で実測）。
  # この CBD が伝わるのは依存先の google_project_service だけで、VM には伝わらない。
  lifecycle {
    create_before_destroy = true
  }

  depends_on = [google_project_service.required]
}

locals {
  instance_schedule_policies = google_compute_resource_policy.instance_schedule[*].self_link
}
