terraform {
  # variable validation が自分以外のオブジェクト（local.runner_token_secret_id）を
  # 参照するため 1.9 以上。呼び出す環境 root は "= 1.14.8" で固定している。
  required_version = ">= 1.9"
}
