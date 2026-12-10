#!/bin/bash
#
# Cloud SQL を止める（activationPolicy=NEVER）。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。

# RDS と違い、止めた Cloud SQL は自分では起きない（公式: "remains stopped ... until you start
# it again"）。朝の start-cloudsql が走らなければ止まったままになる。
step_main() {
  if ! sql_set_policy NEVER; then
    warn "$(env_name_prefix)- で始まる Cloud SQL がありません（環境が未構築）。停止は飛ばします"
    return 0
  fi
  ok "Cloud SQL を止めた"
}
