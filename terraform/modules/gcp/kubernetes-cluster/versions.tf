terraform {
  # master_ipv4_cidr_block / system_node_locations の validation が他の変数
  # （var.enable_private_nodes / var.region）を参照するため 1.9 以上。
  # 呼び出す環境 root は "= 1.14.8" で固定している。
  required_version = ">= 1.9"
}

# google provider の下限は宣言していない。maintenance_exclusion の
# exclusion_options.end_time_behavior を使うため、呼び出す環境 root が固定する版
# （GCP test は 7.46.2、GCP test で apply と再 plan まで確認済み）以上が要る。
# 下限を宣言するなら、フィールドが入った最小版を公式 changelog で確かめてから書く。
