#!/bin/bash
#
# Kong 公開ドメイン（base_domain）の Cloud DNS ゾーンを親ゾーンへ NS 委任する。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。
#
# 親ゾーン example.com は AWS Route53 にあり、GCP の Terraform からは書けないため
# 人の作業になる。委任しないと <app>.<base_domain> は外から NXDOMAIN のままだが、
# クラスター内は動くので「立ち上がった」ように見える。ここで止めて案内し、再開時に確かめる。
#
# 確認は公開リゾルバではなく親ゾーンのネームサーバーに直接聞く（+norec）。公開リゾルバは
# 委任前の NXDOMAIN をキャッシュするため、委任直後でも古い答えを返し続けることがある。
# base_domain が apex（買ったドメインそのもの）でも、親が TLD のサーバーになるだけで同じ手順で見られる。

# spec が待ち時間を潰して失敗経路まで到達できるよう env で上書きできる。
# リゾルバは社内ネットワークで 8.8.8.8 が塞がれている場合の逃げ道。
readonly NS_CHECK_RESOLVER="${NS_CHECK_RESOLVER:-8.8.8.8}"
readonly DELEGATION_WAIT_TIMEOUT="${DELEGATION_WAIT_TIMEOUT:-300}"
readonly DELEGATION_POLL_INTERVAL="${DELEGATION_POLL_INTERVAL:-15}"

# 小文字化・末尾の . を外す・重複を除いて並べる。Cloud DNS は末尾に . を付けて返す。
normalize_ns() { tr '[:upper:]' '[:lower:]' | sed -e 's/\.$//' -e '/^$/d' | sort -u; }

# dig の応答の rcode。dig は応答さえ受け取れば REFUSED / SERVFAIL でも 0 で終わるので、
# 終了コードとは別にこれを見る。
dig_status() { sed -nE 's/.*->>HEADER<<-.* status: ([A-Z]+),.*/\1/p' | head -1; }

# <name> の NS（ゾーンの頂点でなければ空）。問い合わせに失敗したら止める。空と混ぜない。
zone_nameservers() {
  local name="$1" out status
  out="$(dig +noall +comments +answer NS "$name" @"$NS_CHECK_RESOLVER")" \
    || die "dig で ${name} のネームサーバーを引けませんでした（${NS_CHECK_RESOLVER} に届くか確認してください。塞がれているなら NS_CHECK_RESOLVER で別のリゾルバを指定できます）"
  status="$(dig_status <<<"$out")"
  [[ "$status" =~ ^(NOERROR|NXDOMAIN)$ ]] \
    || die "${NS_CHECK_RESOLVER} が ${name} の NS の問い合わせに ${status:-rcode の無い応答} を返しました。時間をおいて再実行するか、NS_CHECK_RESOLVER で別のリゾルバを指定してください"
  awk -v d="${name}." 'tolower($1) == d && $4 == "NS" { print $5 }' <<<"$out" | normalize_ns
}

# 親ゾーン: <domain> より上で最初に NS を持つ名前。base_domain と親ゾーンの頂点の間に
# ラベルが挟まっていても（app.gcp-test.example.com の親は example.com）、1 ラベルずつ上に辿る。
# 1 行目に親ゾーン名、2 行目以降にその権威ネームサーバーを出す（同じ名前を 2 回引かない）。
parent_zone() {
  local name="$1" ns
  while [[ "$name" == *.* ]]; do
    name="${name#*.}"
    ns="$(zone_nameservers "$name")" || return 1
    if [[ -n "$ns" ]]; then printf '%s\n%s\n' "$name" "$ns"; return 0; fi
  done
  die "${1} より上に NS を持つゾーンが見つかりません（${NS_CHECK_RESOLVER} に問い合わせた結果）。base_domain の綴りを確認してください"
}

# <domain> と親ゾーン <parent> の間で NS を持たなかった名前（parent_zone が飛ばした名前）。
skipped_names() {
  local name="${1#*.}" parent="$2"
  while [[ "$name" != "$parent" && "$name" == *.* ]]; do
    printf '%s\n' "$name"
    name="${name#*.}"
  done
}

# 親ゾーンが <domain> をどこへ委任しているか（未委任なら空）。
# 親のネームサーバーのどれからも答えを得られなければ 1 を返す。空（未委任）と混ぜない。
delegated_nameservers() {
  local domain="$1" parent_ns="$2" ns out
  while IFS= read -r ns; do
    out="$(dig +norec +noall +comments +authority +answer NS "$domain" @"$ns")" || continue
    # REFUSED / SERVFAIL は親ゾーンとしての答えではない。未委任（空）にせず次のサーバーへ。
    [[ "$(dig_status <<<"$out")" =~ ^(NOERROR|NXDOMAIN)$ ]] || continue
    awk -v d="${domain}." 'tolower($1) == d && $4 == "NS" { print $5 }' <<<"$out" | normalize_ns
    return 0
  done <<<"$parent_ns"
  return 1
}

# wait_until に渡すため関数にしている。
delegation_matches() {
  local current
  current="$(delegated_nameservers "$1" "$2")" || return 1
  [[ "$current" == "$3" ]]
}

step_main() {
  local ns_json platform_json base_domain expected parent parent_ns current batch
  local -r next_step="delegate-dns 完了。init-vault に進めます"

  require_env TF_HTTP_PASSWORD
  require_cmd dig

  # create-db-roles と同じく、init も output も読み取り専用として --dry-run でも実行する。
  # 案内に貼る値がこの output に依存する。init の進捗は $(...) に混ぜないよう stderr へ。
  tf_http_env "$TF_STATE_INFRA"
  tf_init_quiet "$TF_INFRA_DIR" \
    || die "terraform init（${TF_INFRA_DIR}）に失敗しました。TF_HTTP_PASSWORD（PAT）と ${GITLAB_API_URL} への到達性を確認してください"

  # ドメイン名もネームサーバーも output から取る（人に書き写させない）。
  ns_json="$(terraform -chdir="$TF_INFRA_DIR" output -json kong_zone_nameservers)" \
    || die "terraform output kong_zone_nameservers の取得に失敗しました（apply-infra が完了しているか確認してください）"
  platform_json="$(terraform -chdir="$TF_INFRA_DIR" output -json platform)" \
    || die "terraform output platform の取得に失敗しました（apply-infra が完了しているか確認してください）"

  base_domain="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["dns"]["base_domain"] or "")' <<<"$platform_json")" \
    || die "platform.dns.base_domain を読めませんでした（terraform output の形式が変わった可能性があります）"
  [[ -n "$base_domain" ]] || die "platform.dns.base_domain が空です（infra 層の terraform.tfvars の base_domain を確認してください）"

  expected="$(python3 -c 'import json,sys; print("\n".join(json.load(sys.stdin)))' <<<"$ns_json" | normalize_ns)" \
    || die "kong_zone_nameservers をネームサーバーの配列として読めませんでした（terraform output の形式が変わった可能性があります）"
  [[ -n "$expected" ]] || die "kong_zone_nameservers が空です（Cloud DNS ゾーンが作られていない可能性があります）"

  local zone_out skipped
  zone_out="$(parent_zone "$base_domain")" || return 1
  parent="$(head -n 1 <<<"$zone_out")"
  parent_ns="$(tail -n +2 <<<"$zone_out")"
  skipped="$(skipped_names "$base_domain" "$parent" | tr '\n' ' ')"

  # TLD に登録できるのは買ったドメインそのもの（apex）の委任だけ。間に NS の無い名前を
  # 飛ばして TLD まで来たなら、親ゾーンが未作成か base_domain の綴り違いで、案内しても実行先が無い。
  if [[ "$parent" != *.* && -n "$skipped" ]]; then
    die "${skipped% } が NS を持たず、TLD（${parent}）まで辿りました。TLD に委任を登録できるのは買ったドメインそのもの（apex）だけです。親ゾーンが作られているか、infra 層の terraform.tfvars の base_domain（${base_domain}）の綴りを確認してください"
  fi

  current="$(delegated_nameservers "$base_domain" "$parent_ns")" \
    || die "${parent} のネームサーバー（$(tr '\n' ' ' <<<"$parent_ns")）のどれからも答えを得られませんでした（無応答か REFUSED / SERVFAIL）。委任の有無は判定できていません"

  if [[ "$current" == "$expected" ]]; then
    ok "${base_domain} は Cloud DNS のゾーンへ委任済み。再登録しない"
    ok "$next_step"
    return 0
  fi

  # 未委任なら CREATE にして、別の環境が先に作った委任を黙って上書きしない（手順書と同じ）。
  # 古い委任が残っているときは、人が他の環境と重複していないと確かめた後なので UPSERT で置き換える。
  # 消してから CREATE させると、その間は親が NXDOMAIN を返し、公開リゾルバにキャッシュされる。
  local action=CREATE
  [[ -n "$current" ]] && action=UPSERT
  batch="$(python3 -c '
import json, sys
print(json.dumps({"Comment": "NS delegation", "Changes": [{"Action": sys.argv[2], "ResourceRecordSet": {
    "Name": sys.argv[1], "Type": "NS", "TTL": 300,
    "ResourceRecords": [{"Value": v} for v in json.load(sys.stdin)]}}]}))
' "$base_domain" "$action" <<<"$ns_json")" \
    || die "NS 委任の変更バッチを組み立てられませんでした"

  local -a stale=() skipped_note=() ns_lines=() register=()
  local ns
  while IFS= read -r ns; do ns_lines+=("    ${ns}"); done <<<"$expected"
  if [[ -n "$current" ]]; then
    stale=(
      "⚠ ${base_domain} は既に別のネームサーバーへ委任されている（ゾーンを作り直した後など）:"
      "    $(tr '\n' ' ' <<<"$current")"
      "  別の環境が同じ base_domain を使っていないか確かめてから登録する。下のコマンドは古い委任を上書きする（UPSERT）。"
      ""
    )
  fi
  if [[ -n "$skipped" ]]; then
    skipped_note=(
      "${skipped% } は NS を持たないので飛ばし、${parent} を親ゾーンとした。親ゾーンがこれで合っているか確かめる。"
      ""
    )
  fi
  if [[ "$parent" == *.* ]]; then
    # 対話シェルでは ${var:?} がシェルを終わらせず、その行だけ中止して次の行へ進む。
    # 貼られるのは対話シェルなので、ゾーンが引けなければ登録まで進まないよう 1 つのコマンドに繋ぐ。
    register=(
      "今の構成では親ゾーンは AWS Route53 にある（${parent} を持つ AWS アカウントの認証で、ローカル PC から実行する）:"
      "    PARENT_ZONE_ID=\$(aws route53 list-hosted-zones-by-name --dns-name ${parent} \\"
      "      --query \"HostedZones[?Name=='${parent}.'].Id\" --output text) \\"
      "      && [ -n \"\$PARENT_ZONE_ID\" ] \\"
      "      && aws route53 change-resource-record-sets --hosted-zone-id \"\$PARENT_ZONE_ID\" \\"
      "        --change-batch '${batch}' \\"
      "      || echo \"登録していません: ${parent} のホストゾーンが見つからないか、登録に失敗しました（AWS の認証とアカウントを確認してください）\" >&2"
      "親を Route53 以外の DNS で持つ環境では、そちらに同じ値を登録する。"
    )
  else
    register=(
      "${base_domain} は買ったドメインそのもの（apex）なので、親は TLD（${parent}）。"
      "ドメインを買ったレジストラの管理画面で、ネームサーバーを上の値に変更する。"
    )
  fi

  pause_for_human "【親ゾーンの DNS の管理画面か、その CLI を使えるローカル PC】親ゾーン（${parent}）に ${base_domain} の NS 委任を登録する" \
    ${stale[@]+"${stale[@]}"} \
    ${skipped_note[@]+"${skipped_note[@]}"} \
    "親ゾーンを管理している DNS に、下のネームサーバーを NS レコードとして登録する。" \
    "手順の正本: docs/gcp/setup/domain-setup.md" \
    "" \
    "  ${base_domain}  NS" \
    "${ns_lines[@]}" \
    "" \
    "${register[@]}" \
    "" \
    "終わったら Enter。親ゾーンのネームサーバーに委任が載ったかをこのスクリプトが確かめる。"

  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m 親ゾーンでの委任の確認を飛ばす\n'
    return 0
  fi

  wait_until "親ゾーン（${parent}）の ${base_domain} の NS 委任" \
    "$DELEGATION_WAIT_TIMEOUT" "$DELEGATION_POLL_INTERVAL" \
    delegation_matches "$base_domain" "$parent_ns" "$expected" \
    || {
      current="$(delegated_nameservers "$base_domain" "$parent_ns")" \
        || current="（親ゾーンのネームサーバーのどれからも答えを得られず）"
      die "親ゾーンの委任先が Cloud DNS のゾーンと一致しません（現在: $(tr '\n' ' ' <<<"$current")）。登録先のゾーンと値を確認して、このステップ（delegate-dns）を再実行してください。" \
        "登録を依頼済みで反映を待つだけなら、先に進めてよい（test は HTTP なので後続は委任が無くても動く）。" \
        "その場合は k8s 層の作業から続け、put-vault-secrets 以降は個別のステップで流し、後で delegate-dns を再実行して確かめる"
    }

  hr
  ok "delegate-dns 完了。公開リゾルバが委任前の応答をキャッシュしていると、切れるまで引けないことがある。<app>.${base_domain} の A レコードは k8s 層の apply で入る"
  ok "$next_step"
}
