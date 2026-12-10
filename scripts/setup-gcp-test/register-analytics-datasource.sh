#!/bin/bash
#
# ScalarDB Analytics のカタログ default と、データソース app-data（app-db）を登録する。
# AWS 版の setup スクリプト phase10 相当。オーケストレータがサブシェル内で source し
# step_main を呼ぶ。
#
# AWS の phase10 を写さない理由（3.19 の CLI で書き直している）:
#   - CLI は 3.17.1 ではなく 3.19.0。AWS は 3.17.1 のまま
#   - ユーザーは所有者ロール scalardb ではなく読み取り専用の analytics_reader
#   - provider は --provider-json ではなく --provider-stdin で渡す。AWS の方式はパスワードが
#     kubectl の引数と Pod spec に載り、kubectl get pod -o yaml で読める
#
# ★ データソースを登録すると、app-db に接続するための資格情報（analytics_reader のパスワードを含む）が
#   カタログ DB に保存され、Spark のエグゼキュータが app-db を読むときにも使われる。
#   analytics_reader のパスワードを替えたら、データソースを登録し直す（Vault と DB のロールを替えるだけでは
#   カタログ側の値は古いまま）。
# ★ JDBC URL は sslmode=require で、相手が本物の Cloud SQL かを検証しない。CA を Server と Dataproc の
#   エグゼキュータに配る必要があり、ワークロード接続（modules/kubernetes/scalardb）と合わせて別の作業で直す。
#
# Analytics Server が起動していることが前提（k8s 層で scalardb_analytics が有効）。
# 無効の間は何もせず成功で抜ける（all を通しで流せるように。put-vault-secrets の⑪・create-db-roles の⑥〜⑨も同じ判定で飛ばす）。
# 有効・無効は手元と main の tfvars を照合して決める（食い違う・main を取れないときは止まる）ので、無効でも PAT が要る。
# 登録はスキーマ投入（schema:load:gcp）の後に行う。登録時に app-db の表の形を取り込むため、
# 表を作る前に登録すると取り込まれた表が 0 件になる（作った後に登録し直す）。
#
# 操作は踏み台の中でしかできない（put-vault-secrets と同じ理由で、kubeconfig と Vault への到達が踏み台に
# 閉じている）。パスワードは Vault から踏み台のシェル変数に読み、コマンドラインには載せない。

# Analytics CLI のイメージ。版は k8s 層の helm_charts.scalardb_analytics.image_tag（サーバーの版）と揃え、
# digest まで固定する。同じ文字列を helm_charts.kyverno.allowed_images にも載せる（Pod の image を
# そのまま照合するため）。版の一致と許可リストへの記載は setup-gcp-test.spec.sh が照合する。
readonly ANALYTICS_CLI_IMAGE="ghcr.io/scalar-labs/scalardb-analytics-cli:3.19.0@sha256:cc8ff072071cd6b2bf2c8f3fed7780e4ea466455c4bf1b29339fd43e7314de8e"

# 踏み台のシェルに貼る関数。ヒアドキュメントは引用してあるので展開されない（中の $ はそのまま踏み台に渡る）。
# --overrides はコンテナ定義を丸ごと置き換え、kubectl run -i が付ける stdin: true も消えるので自分で書く
# （無いと --provider-stdin が空になる。minikube で実測）。ラベルは namespace の deny-all を
# 抜けるためのもので、modules/kubernetes/scalardb-analytics の allow-cli-egress / allow-cli-to-analytics と同じ値。
# spec が同じ関数を stub の kubectl で実際に動かして、冪等性（登録済みなら作らない）と
# 秘密の伏せ字を確かめる。
# python は 1 行に書く。案内は全行に字下げを付けて出すので、複数行の python を画面から貼ると
# 行頭の空白ごと入って IndentationError になり、--overrides が空のまま CLI が動く（踏んだ）。
# spec が表示された案内（字下げ込み）をそのまま bash に流して確かめる。
analytics_helpers_text() {
  cat <<'HELPERS'
analytics_cli() {
  local n="analytics-cli-$$-$RANDOM"
  kubectl run "$n" --rm -i -q --restart=Never -n scalardb-analytics \
    --image="$ANALYTICS_CLI_IMAGE" \
    --overrides="$(python3 -c 'import json, sys; n, image, args = sys.argv[1], sys.argv[2], sys.argv[3:]; print(json.dumps({"metadata": {"labels": {"app.kubernetes.io/name": "scalardb-analytics-cli", "app": "analytics-cli", "team": "infra", "env": "test"}}, "spec": {"volumes": [{"name": "client-props", "configMap": {"name": "analytics-cli-server-props"}}], "containers": [{"name": n, "image": image, "stdin": True, "stdinOnce": True, "args": ["-c", "/etc/client/server.properties"] + args, "volumeMounts": [{"name": "client-props", "mountPath": "/etc/client"}]}]}}))' "$n" "$ANALYTICS_CLI_IMAGE" "$@")"
}
analytics_provider_json() {
  : "${ANALYTICS_SOURCE_DB_PASSWORD:?空です}" "${APP_DB_HOST:?空です}"
  python3 -c 'import json, os; print(json.dumps({"type": "scalardb", "configs": {"scalar.db.storage": "jdbc", "scalar.db.contact_points": "jdbc:postgresql://%s:5432/scalardb?ssl=true&sslmode=require" % os.environ["APP_DB_HOST"], "scalar.db.username": "analytics_reader", "scalar.db.password": os.environ["ANALYTICS_SOURCE_DB_PASSWORD"], "scalar.db.jdbc.connection_pool.min_idle": "5", "scalar.db.jdbc.connection_pool.max_total": "10"}}))'
}
analytics_mask() { sed -E 's/("(scalar\.db\.)?password"[[:space:]]*:[[:space:]]*")[^"]*"/\1***"/g'; }
analytics_listed() {
  local needle="$1" out; shift
  out="$(analytics_cli "$@" </dev/null)" || return 1
  grep -Eq "\"name\"[[:space:]]*:[[:space:]]*\"${needle}\"" <<<"$out"
}
HELPERS
}

step_main() {
  # 有効・無効を main の tfvars と照合するので、無効でも PAT が要る
  require_env TF_HTTP_PASSWORD
  if ! analytics_enabled; then
    ok "ScalarDB Analytics は無効（helm_charts.scalardb_analytics.enabled = false）。登録しない"
    log "tfvars で有効にしたら put-vault-secrets の⑪ → create-db-roles の⑥〜⑨ → apply-kubernetes-ci（k8s 層の apply と schema:load:gcp）の後にこのステップを流す"
    ok "register-analytics-datasource 完了。put-kubecost-alerts に進めます"
    return 0
  fi

  local name zone ip
  name="$(bastion_instance_name)"
  zone="$(bastion_zone "$name")" || return 1
  ok "踏み台: ${name}（${zone}）"
  ip="$(cloudsql_psc_endpoint "app-db")" || return 1
  ok "app-db の PSC 内部アドレス: ${ip}"

  local -a helper_lines=()
  local line
  while IFS= read -r line; do
    helper_lines+=("    ${line}")
  done < <(analytics_helpers_text)

  pause_for_human "【踏み台】カタログ default とデータソース app-data を登録する" \
    "① 【ローカル PC → 踏み台】踏み台に入り、kubectl・vault CLI・Vault へのログインを済ませる（put-vault-secrets の①〜③と同じ）:" \
    "    gcloud compute ssh ${name} --tunnel-through-iap \\" \
    "      --project=${GCP_PROJECT_ID} --zone=${zone}" \
    "" \
    "② 【踏み台】接続先とパスワードを変数に入れる。パスワードは Vault から読む（コマンドラインに載せない）:" \
    "    export APP_DB_HOST=${ip}" \
    "    export ANALYTICS_CLI_IMAGE=${ANALYTICS_CLI_IMAGE}" \
    "    export ANALYTICS_SOURCE_DB_PASSWORD=\$(vault kv get -field=source_db_password secret/${GCP_ENVIRONMENT}/scalardb-analytics)" \
    "    [ -n \"\$ANALYTICS_SOURCE_DB_PASSWORD\" ] && echo 'source_db_password: 読めた' \\" \
    "      || echo '⚠️ Vault から読めていません（port-forward / VAULT_ADDR / vault login を確認する）。読めるまで⑤に進まない'" \
    "" \
    "③ 【踏み台】関数を定義する（そのまま貼り付けてよい）。CLI は kubectl run の使い捨て Pod で動かし、接続先は" \
    "   モジュールが作る ConfigMap analytics-cli-server-props（scalardb-analytics namespace）から読む。" \
    "   analytics_listed は一覧に名前があるかを返す（登録済みなら作らないための判定）。" \
    "   analytics_mask は CLI の応答に返るパスワードを伏せる:" \
    "" \
    "${helper_lines[@]}" \
    "" \
    "④ 【踏み台】カタログ default を作る（在れば作らない。何度流しても同じ結果になる）:" \
    "    analytics_listed default catalog list || analytics_cli catalog create --catalog default" \
    "" \
    "⑤ 【踏み台】データソース app-data を登録する（provider は標準入力で渡す。登録内容に app-db のパスワードが" \
    "   含まれ、応答にそのまま返るので analytics_mask を通す）。★ 登録した資格情報はカタログ DB にも保存される。" \
    "   analytics_reader のパスワードを替えたら登録し直す。登録は schema:load:gcp の後に行う" \
    "   （表を作る前だと取り込まれる表が 0 件になる。作った後は登録し直す）。" \
    "   ⚠️ data-source list / namespace list の応答にもパスワードが平文で入る。一覧を見るときも analytics_mask を通す:" \
    "    analytics_listed app-data data-source list --catalog default \\" \
    "      || analytics_provider_json | analytics_cli data-source register \\" \
    "           --catalog default --data-source app-data --provider-stdin 2>&1 | analytics_mask" \
    "" \
    "   ★ 登録し直すとき（analytics_reader のパスワードを替えた・表を作り直した）は、⑤は登録済みなら飛ばすので" \
    "     先に消してから⑤を流す。3.19 の CLI は delete ではなく unregister。取り込んだ namespace があると" \
    "     --cascade 無しでは消えない（Data source is not empty）:" \
    "    analytics_cli data-source unregister --catalog default --data-source app-data --cascade </dev/null 2>&1 | analytics_mask" \
    "" \
    "⑥ 【踏み台】登録後も踏み台のシェルに残さない:" \
    "    unset ANALYTICS_SOURCE_DB_PASSWORD"

  hr
  log "verify: カタログ default とデータソース app-data が一覧に出るか（踏み台のセッション内で確認する）"
  print_guidance_stdin <<VERIFY
       ⑥ の unset の前に次を実行し、出力を貼り付ける:
           echo "catalog=\$(analytics_listed default catalog list && echo yes || echo no) data_source=\$(analytics_listed app-data data-source list --catalog default && echo yes || echo no)"
           → catalog=yes data_source=yes
       続けて、もう一度 ④⑤ を流しても失敗しないこと（登録済みなら飛ばす）も確かめる。

       catalog=no なら、④ の応答を見る。Analytics Server に届いているかは次で確かめる:
           kubectl -n scalardb-analytics get pods
       data_source=no なら、⑤ の応答を見る。権限が足りなければ create-db-roles の⑨（analytics_reader）をやり直す。
       ⑤ の応答が「Provider payload cannot be empty」なら、標準入力が Pod に届いていない。
       ③ の analytics_cli を定義し直す（overrides の stdin: true が要る）。
VERIFY

  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m 人間の確認を待たずに進む\n'
  else
    local reply
    reply="$(ask '       echo の出力を貼り付け: ')"
    [[ "$reply" == "catalog=yes data_source=yes" ]] \
      || die "登録の確認が一致しませんでした（入力: '${reply}'）。④⑤の応答を確かめて、register-analytics-datasource を再実行してください"
  fi

  hr
  ok "register-analytics-datasource 完了。put-kubecost-alerts に進めます"
}
