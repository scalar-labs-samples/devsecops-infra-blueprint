# Sink の filter が「data_access のログ名」かつ「有効にしたサービスだけ」になること、
# サービスごとに audit config が 1 件ずつできることを plan で固定する（クラウドには接続しない）。
# audit config が受け付けない名前（sqladmin・iamcredentials。apply で 400）を plan で止めることも固定する。
mock_provider "google" {}

variables {
  project_id  = "example-project"
  bucket_name = "example-audit-logs"
  bucket_id   = "example-audit-logs"
}

run "default_services_filter" {
  command = plan

  assert {
    condition     = length(google_project_iam_audit_config.data_access) == 4
    error_message = "既定の 4 サービスの audit config ができていない"
  }
  assert {
    condition     = startswith(google_logging_project_sink.data_access.filter, "log_id(\"cloudaudit.googleapis.com/data_access\") AND protoPayload.serviceName=(")
    error_message = "filter が data_access のログ名とサービス名の両方で絞られていない"
  }
  assert {
    condition     = strcontains(google_logging_project_sink.data_access.filter, "\"iamcredentials.googleapis.com\"") && !strcontains(google_logging_project_sink.data_access.filter, "compute.googleapis.com")
    error_message = "なりすましの記録（iamcredentials）が入っていない、または有効にしていない compute が入っている"
  }
  assert {
    condition     = !contains(keys(google_project_iam_audit_config.data_access), "iamcredentials.googleapis.com") && contains(keys(google_project_iam_audit_config.data_access), "cloudsql.googleapis.com")
    error_message = "audit config に API が受け付けない iamcredentials が入っている、または Cloud SQL が cloudsql の名前で入っていない"
  }
  assert {
    condition     = google_logging_project_sink.data_access.destination == "storage.googleapis.com/example-audit-logs"
    error_message = "送り先が GCS バケットになっていない"
  }
}

run "filter_follows_services" {
  command = plan
  variables {
    services = ["iam.googleapis.com"]
  }

  assert {
    condition     = !strcontains(google_logging_project_sink.data_access.filter, "storage.googleapis.com") && length(google_project_iam_audit_config.data_access) == 1
    error_message = "services を減らしたのに filter か audit config に残っている"
  }
  assert {
    condition     = strcontains(google_logging_project_sink.data_access.filter, "\"iamcredentials.googleapis.com\"")
    error_message = "iam を有効にしたのに、iamcredentials の記録が filter に入っていない"
  }
}

run "iamcredentials_follows_iam" {
  command = plan
  variables {
    services = ["cloudkms.googleapis.com"]
  }

  assert {
    condition     = !strcontains(google_logging_project_sink.data_access.filter, "iamcredentials")
    error_message = "iam を有効にしていないのに iamcredentials が filter に入っている"
  }
}

run "sqladmin_rejected" {
  command = plan
  variables {
    services = ["sqladmin.googleapis.com"]
  }
  expect_failures = [var.services]
}

run "iamcredentials_rejected" {
  command = plan
  variables {
    services = ["iam.googleapis.com", "iamcredentials.googleapis.com"]
  }
  expect_failures = [var.services]
}

run "empty_bucket_rejected" {
  command = plan
  variables {
    bucket_name = ""
  }
  expect_failures = [var.bucket_name]
}
