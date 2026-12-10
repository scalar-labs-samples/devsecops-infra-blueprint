#!/bin/bash
#
# Cloud SQL を起こす（activationPolicy=ALWAYS）。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。

# ノードより先に起こす。Pod が先に立つと DB 接続エラーで再起動を繰り返す。
# 停止中に飛ばされたメンテナンスは起動時に適用されるため、普段より長くかかる日がある。
step_main() {
  sql_set_policy ALWAYS \
    || die "$(env_name_prefix)- で始まる Cloud SQL がありません（起こす対象が無い。環境が未構築ならスケジュールを止めてください）"
  ok "Cloud SQL を起こした"
}
