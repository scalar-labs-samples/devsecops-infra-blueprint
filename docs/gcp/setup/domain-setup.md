# ドメイン公開セットアップ（GCP・Cloud DNS）


GCP test（`gcp-test.example.com`）は、自分のゾーンを Cloud DNS に置く（`terraform/environments/gcp/test/infra/dns.tf`）。外から名前で引けるようにするには、親ゾーン（例: `example.com`）に、このゾーンのネームサーバーを NS レコードとして登録する（委任）。親ゾーン側の NS レコードは Terraform の管理外なので、手で入れる。

以下のコマンドは、親ゾーンを Amazon Route 53 で管理している場合の例。別の DNS サービスで管理しているなら、同じネームサーバーの一覧を、そのサービスの NS レコードとして登録する。

**委任は infra apply の直後に行ってよい。** この時点ではゾーンにワイルドカード A も CAA も無いため、委任しても `<app>.<base_domain>` は引けない（SOA / NS だけが返る）。レコードは kubernetes 層の apply で入り、その瞬間から名前解決が通る。

> ⚠️ **委任は「名前で引けるか」を決めるだけで、公開口は開け閉めしない。** Kong の L4 LB は送信元制限を持たないため、HTTPRoute が attach された時点で委任前でも `curl -H 'Host: <app>.<base_domain>' http://<LB IP>/...` で到達する。公開が実際に始まるのは kubernetes 層の apply のとき。

### 委任する

親ゾーンの Hosted Zone ID を変数に入れる（値は自分のものに置き換える）。

```bash
export PARENT_ZONE_ID=<親ゾーンの Hosted Zone ID>
```

`terraform/environments/gcp/test/infra` で `terraform init` した状態で、output をファイルに落とす。パイプで直接加工しないこと（パイプ先が先に終わると terraform が SIGPIPE で落ち、state lock が残る）。

```bash
terraform output -json platform > /tmp/platform.json
```

```bash
terraform output -json kong_zone_nameservers > /tmp/ns.json
```

```bash
export BASE_DOMAIN=$(jq -r '.dns.base_domain' /tmp/platform.json)
```

変更バッチを生成する。`/tmp/ns.json` はネームサーバーの配列。Cloud DNS のネームサーバーは末尾に `.` が付くが、Route 53 はそのまま受け付ける。

```bash
jq -n --arg name "$BASE_DOMAIN" --slurpfile ns /tmp/ns.json '{Comment:"NS delegation",Changes:[{Action:"CREATE",ResourceRecordSet:{Name:$name,Type:"NS",TTL:300,ResourceRecords:[$ns[0][]|{Value:.}]}}]}' > /tmp/ns-change.json
```

```bash
cat /tmp/ns-change.json
```

```bash
aws route53 change-resource-record-sets --hosted-zone-id "$PARENT_ZONE_ID" --change-batch file:///tmp/ns-change.json
```

委任が効いたかを確かめる。Cloud DNS のネームサーバーが返れば通っている（反映まで数分かかることがある）。

```bash
dig +short NS $BASE_DOMAIN @8.8.8.8
```

### GCP test のゾーンを削除するとき

`google_dns_managed_zone.kong` には `prevent_destroy` が付いている。作り直すとネームサーバーが変わり委任をやり直すまで名前解決が止まるため、環境を作り直してもゾーンだけは残す運用。infra root に `terraform destroy` をかけるとゾーンの手前で止まる。

意図して消す・`base_domain` を変える（`dns_name` の変更はゾーンの作り直しになる）ときは、親ゾーン側の NS レコードを**先に手で消す**（Terraform 管理外なので、残すと存在しないゾーンへの委任が残る）。そのあと `prevent_destroy` を外してゾーンを消す。

```bash
aws route53 list-resource-record-sets --hosted-zone-id "$PARENT_ZONE_ID" --query "ResourceRecordSets[?Name=='$BASE_DOMAIN.' && Type=='NS']" --output json
```

返った NS レコードを、変更バッチの `Action` を `"DELETE"` にして同じ内容で `change-resource-record-sets` に渡すと消える。

