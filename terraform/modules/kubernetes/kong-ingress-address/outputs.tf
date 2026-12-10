output "address" {
  description = "Kong の LB アドレス（address_kind = ipv4 なら IP、hostname ならホスト名）。特定できないときは空文字。空のまま DNS に書かないよう、必ず diagnosis を precondition で見ること。"
  value       = local.address
}

output "diagnosis" {
  description = "アドレスを信用してよいなら空文字。そうでなければ理由と件数を含む診断文。呼び出し側は LB アドレスを使うリソースの lifecycle.precondition で「空であること」を条件にし、error_message にこの値を渡す。"
  value       = local.diagnosis
}
