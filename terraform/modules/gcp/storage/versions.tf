terraform {
  # 複数の variable の validation が var.enable_* / var.velero_* を参照している（他の変数を
  # 参照する validation は 1.9+）。replace_triggered_by: 1.2+。
  # 呼び出す環境 root は "= 1.14.8" で固定している。
  required_version = ">= 1.9"
}
