#!/bin/bash
#
# Cloud SQL（app-db）に scalardb / keycloak / analytics_reader のロールと DB を、カタログ DB
# （analytics-catalog-db）に analytics のロールと DB を作り（analytics_reader と analytics は k8s 層で
# ScalarDB Analytics が有効なときだけ）、そのユーザーで実際にログインできることまで確認する。AWS 版の setup スクリプト phase4 相当。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。
#
# put-vault-secrets.sh と違い、この手順は2つの異なる identity を跨ぐ。
#
#   ① Cloud SQL の管理者パスワード（Secret Manager）とサーバー CA を読む → 人間自身の identity
#   ② 踏み台から Cloud SQL へ直接 psql で接続する                      → 踏み台の ambient SA（VPC 内到達性のみ）
#
# ①を踏み台の中でやってはいけない。踏み台の SA には
# roles/secretmanager.secretAccessor が付いておらず（terraform/modules/gcp/database の
# google_secret_manager_secret_iam_member.db_master_reader 参照。gcp/test は secret_readers に誰も渡していない）、
# 実測で PERMISSION_DENIED になる。
# サーバー CA も cloudsql.instances.get が無く読めない（実測）。
# 読めるのは roles/owner を持つ人間自身の identity のみ（同モジュールのコメント参照）。
# 踏み台に入るとその中の gcloud は踏み台 VM の ambient SA を見るため、ここだけは
# ローカル PC の自分自身のログインで実行する。
#
# ②は Cloud SQL が PSC 単独構成になり VPC 内アドレスしか持たないため。
# 踏み台は同じ VPC 内にあり、PSC 内部アドレスの 5432 へ直接届く（実測）。
# GKE / kubectl を経由しないのは、Pod 経由だと展開後の平文パスワードが Pod の
# env/args として Kubernetes API（etcd）に残る期間ができるため。
#
# analytics_reader は AWS には無い GCP 独自のロール。データソース登録の資格情報は
# カタログ DB と Dataproc のエグゼキュータにも置かれるため、所有者ロール scalardb（DDL・DML 可）
# は登録に使わず、読み取りだけのロールを作る。権限は「scalardb が所有するスキーマ」を実体から
# 引いて付ける（スキーマ名を決め打ちしない。メタデータ用スキーマも、後から増える namespace も同じ扱い）。

# Cloud SQL インスタンス名は terraform/modules/gcp/database の
# local.name_prefix-each.key（my-infra-<環境>-app-db）と同じ規約。
cloudsql_instance_name() { printf 'my-infra-%s-app-db\n' "$GCP_ENVIRONMENT"; }
analytics_catalog_instance_name() { printf 'my-infra-%s-analytics-catalog-db\n' "$GCP_ENVIRONMENT"; }

# cloudsql_psc_endpoint / cloudsql_server_ca は common.sh（register-analytics-datasource も使う）。

step_main() {
  local instance ip ca_pem

  # この step も put-vault-secrets と同じく単独実行で Terraform state を読む
  # （cloudsql_psc_endpoint）。preflight を通さない経路では PAT が無いまま init に
  # 入って 401 になるため、先に環境変数として不足を名指しする。
  require_env TF_HTTP_PASSWORD

  instance="$(cloudsql_instance_name)"
  ip="$(cloudsql_psc_endpoint "app-db")" || return 1
  ca_pem="$(cloudsql_server_ca "$instance")" || return 1
  ok "Cloud SQL: ${instance}（PSC 内部アドレス: ${ip}）"

  # ⑥〜⑨（ScalarDB Analytics）は k8s 層で有効なときだけ案内し、確かめる（put-vault-secrets の⑪と同じ判定）。
  # 無効の間は Vault に scalardb-analytics が無いので、⑦が読めずに止まる。
  local analytics_on=0 catalog_instance catalog_ip catalog_ca_pem
  if analytics_enabled; then
    analytics_on=1
    catalog_instance="$(analytics_catalog_instance_name)"
    catalog_ip="$(cloudsql_psc_endpoint "analytics-catalog-db")" || return 1
    catalog_ca_pem="$(cloudsql_server_ca "$catalog_instance")" || return 1
    ok "Cloud SQL: ${catalog_instance}（PSC 内部アドレス: ${catalog_ip}）"
  else
    ok "ScalarDB Analytics は無効（helm_charts.scalardb_analytics.enabled = false）。⑥〜⑨（analytics / analytics_reader）は案内しない"
    log "tfvars で有効にしたら、k8s 層の apply（apply-kubernetes-ci）の前に、put-vault-secrets の⑪ → このステップの順で流し直す（⑤は Vault の値に揃え直すだけなので流し直してよい）"
  fi

  local bastion zone
  bastion="$(bastion_instance_name)"
  zone="$(bastion_zone "$bastion")" || return 1
  ok "踏み台: ${bastion}（${zone}）"

  # CA は踏み台で1行ずつ printf の引数として貼らせる。ヒアドキュメントにすると、
  # pause_for_human が付ける行頭の空白ごと貼られて終端行が一致せず、後続のコマンドまで
  # 本文に飲み込まれる（bash で再現）。
  local -a ca_args=()
  local ca_line
  while IFS= read -r ca_line; do
    ca_args+=("      '${ca_line}' \\")
  done <<<"$ca_pem"

  local -a catalog_ca_args=()
  if (( analytics_on )); then
    while IFS= read -r ca_line; do
      catalog_ca_args+=("      '${ca_line}' \\")
    done <<<"$catalog_ca_pem"
  fi

  local conn_admin="host=${ip} port=5432 dbname=postgres user=dbadmin sslmode=verify-ca sslrootcert=\${HOME}/app-db-server-ca.pem"
  local conn_admin_scalardb="host=${ip} port=5432 dbname=scalardb user=dbadmin sslmode=verify-ca sslrootcert=\${HOME}/app-db-server-ca.pem"
  local conn_catalog="host=${catalog_ip:-} port=5432 dbname=postgres user=dbadmin sslmode=verify-ca sslrootcert=\${HOME}/analytics-catalog-db-server-ca.pem"

  local -a catalog_secret_lines=()
  if (( analytics_on )); then
    catalog_secret_lines=(
      ""
      "カタログ DB（ScalarDB Analytics）の管理者パスワードも同じ理由でローカル PC から取る。"
      "⑦の ScalarDB Analytics 用の手順で別の変数に入力する直前に流す（続けて流すと、上の app-db の"
      "パスワードを貼る前にクリップボードが上書きされる）:"
      ""
      "    gcloud secrets versions access latest \\"
      "      --secret=my-infra-${GCP_ENVIRONMENT}-analytics-catalog-db-master-password \\"
      "      --project=${GCP_PROJECT_ID} | pbcopy"
      "    pbpaste | grep -q . || echo \"⚠️ クリップボードが空です（gcloud が失敗した。上のエラーを確認する）\""
    )
  fi

  pause_for_human "【ローカル PC】Cloud SQL 管理者パスワードを取得する（踏み台の中では読めない）" \
    "踏み台の SA には roles/secretmanager.secretAccessor が付いていない。" \
    "自分自身の gcloud ログイン（roles/owner 相当）でローカル PC から実行すること:" \
    "" \
    "    gcloud secrets versions access latest \\" \
    "      --secret=my-infra-${GCP_ENVIRONMENT}-app-db-master-password \\" \
    "      --project=${GCP_PROJECT_ID} | pbcopy" \
    "    pbpaste | grep -q . || echo \"⚠️ クリップボードが空です（gcloud が失敗した。上のエラーを確認する）\"" \
    "" \
    "成功すると画面には何も出ないが、それでクリップボードにコピーされている（macOS の pbcopy。値を画面と" \
    "スクロールバックに残さないため）。次の手順（踏み台のシェル）の read -rs で ⌘V で貼る" \
    "（コマンドラインに直接書くとシェル履歴に平文で残るため、export への直書きはしない）。" \
    "貼り終えたらローカル PC で pbcopy < /dev/null を流してクリップボードを空にする。" \
    ${catalog_secret_lines[@]+"${catalog_secret_lines[@]}"}

  pause_for_human "【踏み台】ロールと DB を作る（① だけローカル PC）" \
    "① 【ローカル PC】IAP 経由で踏み台に入る（put-vault-secrets.sh の①と同じ）:" \
    "    gcloud compute ssh ${bastion} --tunnel-through-iap \\" \
    "      --project=${GCP_PROJECT_ID} --zone=${zone}" \
    "" \
    "② 【踏み台】踏み台に PostgreSQL クライアントを入れる（初回のみ。OS Login のユーザーで sudo が使える）:" \
    "    sudo apt-get update && sudo apt-get install -y postgresql-client" \
    "    psql --version   # → 15 以上であること（⑤で使う \\getenv は psql 15 から）" \
    "" \
    "③ 【踏み台】Cloud SQL のサーバー CA を踏み台に置く（接続先が本物の Cloud SQL かを verify-ca で検証する。" \
    "   CA 証明書は公開情報。踏み台の SA は読めないので、ローカル PC で取った値をここに出している）:" \
    "    printf '%s\\n' \\" \
    "${ca_args[@]}" \
    "      > ~/app-db-server-ca.pem" \
    "    openssl x509 -in ~/app-db-server-ca.pem -noout -subject   # → CN = Cloud SQL Server CA" \
    "" \
    "④ 【踏み台】パスワードを踏み台のシェル変数として export する（このコマンドの実行結果を" \
    "   手でコマンドへ貼り付ける必要はない。以降は変数参照だけで進む）。" \
    "   put-vault-secrets.sh と同じ踏み台セッションを続けているなら SCALARDB_DB_PASSWORD /" \
    "   KEYCLOAK_DB_PASSWORD は export 済みなので、次の read -rs DBADMIN_PASSWORD の行だけ" \
    "   実行して⑤へ進んでよい:" \
    "" \
    "    printf \"Cloud SQL 管理者パスワード: \"; read -rs DBADMIN_PASSWORD; echo; export DBADMIN_PASSWORD; [ -n \"\$DBADMIN_PASSWORD\" ] || echo \"⚠️ DBADMIN_PASSWORD が空です（ローカル PC のクリップボードが空だった。取得からやり直す）\"" \
    "" \
    "   セッションを閉じて入り直した場合は、下の export SCALARDB_DB_PASSWORD /" \
    "   export KEYCLOAK_DB_PASSWORD の2行より前に、put-vault-secrets.sh ③ と同じ手順で" \
    "   Vault へ到達すること（次に並ぶ get-credentials 〜 vault login がその手順）。" \
    "   vault バイナリは踏み台に残ったままなので \"command not found\" にはならず、" \
    "   到達手順を飛ばすと既定の https://127.0.0.1:8200 へ繋ぎに行って失敗し、" \
    "   その2行は必ず空を返す:" \
    "" \
    "    gcloud container clusters get-credentials my-infra-${GCP_ENVIRONMENT}-cluster \\" \
    "      --region=${GCP_REGION} --project=${GCP_PROJECT_ID}" \
    "    kubectl port-forward svc/vault -n vault 8200:8200 >\"\$HOME/vault-port-forward.log\" 2>&1 &" \
    "    export VAULT_ADDR=http://localhost:8200" \
    "    for i in \$(seq 1 30); do curl -sf --connect-timeout 1 \$VAULT_ADDR/v1/sys/health >/dev/null 2>&1 && break; sleep 1; done" \
    "    # 届かなければ port-forward が落ちた理由を出す（kubeconfig が無いと localhost:8080 への接続エラーになる）" \
    "    curl -sf --connect-timeout 1 \$VAULT_ADDR/v1/sys/health >/dev/null || cat \"\$HOME/vault-port-forward.log\"" \
    "    vault login -method=gcp role=operator-${GCP_ENVIRONMENT}" \
    "" \
    "    export SCALARDB_DB_PASSWORD=\$(vault kv get -field=db_password secret/${GCP_ENVIRONMENT}/scalardb)" \
    "    export KEYCLOAK_DB_PASSWORD=\$(vault kv get -field=db_password secret/${GCP_ENVIRONMENT}/keycloak)" \
    "    : \"\${DBADMIN_PASSWORD:?空です}\"" \
    "    : \"\${SCALARDB_DB_PASSWORD:?Vault から読めていません（直前の port-forward / VAULT_ADDR / vault login を確認してください）}\"" \
    "    : \"\${KEYCLOAK_DB_PASSWORD:?Vault から読めていません（直前の port-forward / VAULT_ADDR / vault login を確認してください）}\"" \
    "" \
    "⑤ 【踏み台】管理者として scalardb / keycloak を作る（踏み台から Cloud SQL の PSC 内部アドレスへ" \
    "   直接 psql で接続する）。ロール/DB が既に在ると CREATE 行はエラーになるが無視してよい" \
    "   （ON_ERROR_STOP を付けていないので、1つの statement が失敗しても後続は実行される）。" \
    "   ALTER と GRANT は常に実行し、Vault の値へパスワードを揃えること — 再実行時にロールだけ" \
    "   残っているとパスワードは PostgreSQL から取り出せないため、揃え直さない限り後続のログインが失敗する。" \
    "   dbadmin は Cloud SQL の cloudsqlsuperuser であって実際の superuser ではないため、" \
    "   OWNER 指定の CREATE DATABASE には対象ロールへの GRANT（membership）が要る" \
    "   （無いと 'must be member of role' で CREATE DATABASE が落ちる。GRANT ALL の後に" \
    "   REVOKE して dbadmin にロールを残さない）。" \
    "   パスワードは psql の \\getenv で環境変数から読み、SQL 文にもコマンドラインにも展開しない" \
    "   先頭の [ -n ] で、どれかの変数が空なら何も流さない。空文字の変数は \\getenv を通り、ALTER ROLE ... PASSWORD ''" \
    "   が既存のパスワードを消す（構文エラーで止まるのは未定義のときだけ。PostgreSQL 15 で実測）。" \
    "   このコマンドは書き換えずにそのまま貼り付けてよい:" \
    "" \
    "    for v in SCALARDB_DB_PASSWORD KEYCLOAK_DB_PASSWORD DBADMIN_PASSWORD; do [ -n \"\${!v}\" ] || echo \"⚠️ \$v が空なので⑤の SQL は流さない（空のまま流すと既存のパスワードが消える）\"; done" \
    "    [ -n \"\$SCALARDB_DB_PASSWORD\" ] && [ -n \"\$KEYCLOAK_DB_PASSWORD\" ] && [ -n \"\$DBADMIN_PASSWORD\" ] && printf '%s\\n' \\" \
    "      '\\getenv scalardb_pw SCALARDB_DB_PASSWORD' \\" \
    "      '\\getenv keycloak_pw KEYCLOAK_DB_PASSWORD' \\" \
    "      'CREATE ROLE scalardb LOGIN;' \\" \
    "      \"ALTER ROLE scalardb PASSWORD :'scalardb_pw';\" \\" \
    "      'GRANT scalardb TO dbadmin;' \\" \
    "      'CREATE DATABASE scalardb OWNER scalardb;' \\" \
    "      'GRANT ALL PRIVILEGES ON DATABASE scalardb TO scalardb;' \\" \
    "      'REVOKE scalardb FROM dbadmin;' \\" \
    "      'CREATE ROLE keycloak LOGIN;' \\" \
    "      \"ALTER ROLE keycloak PASSWORD :'keycloak_pw';\" \\" \
    "      'GRANT keycloak TO dbadmin;' \\" \
    "      'CREATE DATABASE keycloak OWNER keycloak;' \\" \
    "      'GRANT ALL PRIVILEGES ON DATABASE keycloak TO keycloak;' \\" \
    "      'REVOKE keycloak FROM dbadmin;' \\" \
    "      | PGPASSWORD=\"\$DBADMIN_PASSWORD\" psql -X -P pager=off \\" \
    "          \"${conn_admin}\""

  (( analytics_on )) && pause_for_human "【踏み台】ScalarDB Analytics のロールと DB を作る（カタログ DB の analytics と、app-db の読み取り専用ロール）" \
    "同じ踏み台のセッションで続ける（入り直した場合は④の DBADMIN_PASSWORD の入力と Vault 到達手順を先にやる）。" \
    "" \
    "⑥ 【踏み台】カタログ DB のサーバー CA を踏み台に置く（app-db とは別のインスタンスなので CA も別。③と同じ理由）:" \
    "    printf '%s\\n' \\" \
    "${catalog_ca_args[@]}" \
    "      > ~/analytics-catalog-db-server-ca.pem" \
    "    openssl x509 -in ~/analytics-catalog-db-server-ca.pem -noout -subject   # → CN = Cloud SQL Server CA" \
    "" \
    "⑦ 【踏み台】パスワードを環境変数に入れる。ANALYTICS_DB_PASSWORD / ANALYTICS_SOURCE_DB_PASSWORD は" \
    "   put-vault-secrets の⑪と同じセッションなら export 済み。入り直したときは Vault から読む" \
    "   （④の vault login の後）。最後の行で空の変数を名指しする（貼る対話シェルでは :? が後続を止めないので、" \
    "   ⚠️ が出たら⑧⑨に進まない。⑧⑨は先頭の [ -n ] で空なら何も流さないが、Vault から読み直して埋めるまで先へ進めない）:" \
    "    export ANALYTICS_DB_PASSWORD=\$(vault kv get -field=db_password secret/${GCP_ENVIRONMENT}/scalardb-analytics)" \
    "    export ANALYTICS_SOURCE_DB_PASSWORD=\$(vault kv get -field=source_db_password secret/${GCP_ENVIRONMENT}/scalardb-analytics)" \
    "    printf \"カタログ DB 管理者パスワード: \"; read -rs CATALOG_DBADMIN_PASSWORD; echo; export CATALOG_DBADMIN_PASSWORD" \
    "    for v in ANALYTICS_DB_PASSWORD ANALYTICS_SOURCE_DB_PASSWORD CATALOG_DBADMIN_PASSWORD DBADMIN_PASSWORD; do [ -n \"\${!v}\" ] || echo \"⚠️ \$v が空です（ANALYTICS_* は Vault から読めていない。port-forward / VAULT_ADDR / vault login を確認する。DBADMIN_PASSWORD は④の read -rs を打ち直す）\"; done" \
    "" \
    "⑧ 【踏み台】カタログ DB に analytics ロールと DB を作る（AWS の create_db_role と同じ結果。ロール/DB が既に在る" \
    "   と CREATE 行はエラーになるが無視してよい。ALTER は常に実行して Vault の値へ揃える）:" \
    "" \
    "    for v in ANALYTICS_DB_PASSWORD CATALOG_DBADMIN_PASSWORD; do [ -n \"\${!v}\" ] || echo \"⚠️ \$v が空なので⑧の SQL は流さない（空のまま流すと既存のパスワードが消える）\"; done" \
    "    [ -n \"\$ANALYTICS_DB_PASSWORD\" ] && [ -n \"\$CATALOG_DBADMIN_PASSWORD\" ] && printf '%s\\n' \\" \
    "      '\\getenv analytics_pw ANALYTICS_DB_PASSWORD' \\" \
    "      'CREATE ROLE analytics LOGIN;' \\" \
    "      \"ALTER ROLE analytics PASSWORD :'analytics_pw';\" \\" \
    "      'GRANT analytics TO dbadmin;' \\" \
    "      'CREATE DATABASE analytics OWNER analytics;' \\" \
    "      'GRANT ALL PRIVILEGES ON DATABASE analytics TO analytics;' \\" \
    "      'REVOKE analytics FROM dbadmin;' \\" \
    "      | PGPASSWORD=\"\$CATALOG_DBADMIN_PASSWORD\" psql -X -P pager=off \\" \
    "          \"${conn_catalog}\"" \
    "" \
    "   ★ Analytics Server が既に動いているとき（put-vault-secrets の⑪を流し直した後）は、⑧で替わったパスワードを" \
    "     Server に読ませる。ESO の同期（1h ごと）と Pod の再起動を待たないと、Server は古い値で新しい接続を張って失敗する:" \
    "    kubectl -n scalardb-analytics annotate externalsecret scalardb-analytics-server-secret force-sync=\"\$(date +%s)\" --overwrite" \
    "    kubectl -n scalardb-analytics get externalsecret scalardb-analytics-server-secret -o jsonpath='{.status.refreshTime}{\"\\n\"}'   # → 今の時刻になってから次へ" \
    "    kubectl -n scalardb-analytics rollout restart deployment/scalardb-analytics-server" \
    "" \
    "⑨ 【踏み台】app-db に読み取り専用ロール analytics_reader を作る。書き込みと DDL は付けない。" \
    "   ★ パスワードが登録済みの値から変わったとき（Vault を初期化し直した等）は、この後" \
    "     register-analytics-datasource の unregister --cascade から登録し直す。カタログ DB に古い値が残り、" \
    "     Spark が app-db を読めなくなる。" \
    "   scalardb が所有するスキーマ（ScalarDB の namespace・coordinator・メタデータ用スキーマ）の" \
    "   USAGE と SELECT を付け、後から scalardb が作るスキーマ・テーブルにも既定権限で付ける" \
    "   （スキーマ投入をやり直しても SELECT できる）。既定権限の設定には scalardb への所属が要る" \
    "   ので、GRANT scalardb TO dbadmin の後に REVOKE して残さない（⑤と同じ）。" \
    "   接続先は scalardb データベース。⑤で作ってある必要がある:" \
    "" \
    "    for v in ANALYTICS_SOURCE_DB_PASSWORD DBADMIN_PASSWORD; do [ -n \"\${!v}\" ] || echo \"⚠️ \$v が空なので⑨の SQL は流さない（空のまま流すと既存のパスワードが消える）\"; done" \
    "    [ -n \"\$ANALYTICS_SOURCE_DB_PASSWORD\" ] && [ -n \"\$DBADMIN_PASSWORD\" ] && printf '%s\\n' \\" \
    "      '\\getenv reader_pw ANALYTICS_SOURCE_DB_PASSWORD' \\" \
    "      'CREATE ROLE analytics_reader LOGIN;' \\" \
    "      \"ALTER ROLE analytics_reader PASSWORD :'reader_pw';\" \\" \
    "      'GRANT CONNECT ON DATABASE scalardb TO analytics_reader;' \\" \
    "      'GRANT scalardb TO dbadmin;' \\" \
    "      'ALTER DEFAULT PRIVILEGES FOR ROLE scalardb GRANT USAGE ON SCHEMAS TO analytics_reader;' \\" \
    "      'ALTER DEFAULT PRIVILEGES FOR ROLE scalardb GRANT SELECT ON TABLES TO analytics_reader;' \\" \
    "      'SELECT format(\$\$GRANT USAGE ON SCHEMA %I TO analytics_reader\$\$, nspname) FROM pg_namespace WHERE nspowner = \$\$scalardb\$\$::regrole \\gexec' \\" \
    "      'SELECT format(\$\$GRANT SELECT ON ALL TABLES IN SCHEMA %I TO analytics_reader\$\$, nspname) FROM pg_namespace WHERE nspowner = \$\$scalardb\$\$::regrole \\gexec' \\" \
    "      'REVOKE scalardb FROM dbadmin;' \\" \
    "      | PGPASSWORD=\"\$DBADMIN_PASSWORD\" psql -X -P pager=off \\" \
    "          \"${conn_admin_scalardb}\""

  hr
  log "verify: scalardb / keycloak それぞれのユーザーで実際にログインできるか（踏み台のセッション内で確認する）"
  print_guidance_stdin <<VERIFY
       「エラーが出ない」ではなく、current_user / current_database が
       期待どおり返ることを見る。admin ではなく④で export した各ロール自身の
       パスワードで接続すること（admin で通ってもそのユーザーで入れる確認にならない）。

           PGPASSWORD="\$SCALARDB_DB_PASSWORD" psql -X -P pager=off \\
             "host=${ip} port=5432 dbname=scalardb user=scalardb sslmode=verify-ca sslrootcert=\${HOME}/app-db-server-ca.pem" \\
             -tA -c "SELECT 'LOGIN:' || current_user || '/' || current_database();"
           → LOGIN:scalardb/scalardb が返ること

           PGPASSWORD="\$KEYCLOAK_DB_PASSWORD" psql -X -P pager=off \\
             "host=${ip} port=5432 dbname=keycloak user=keycloak sslmode=verify-ca sslrootcert=\${HOME}/app-db-server-ca.pem" \\
             -tA -c "SELECT 'LOGIN:' || current_user || '/' || current_database();"
           → LOGIN:keycloak/keycloak が返ること

VERIFY
  (( analytics_on )) && print_guidance_stdin <<VERIFY
           PGPASSWORD="\$ANALYTICS_DB_PASSWORD" psql -X -P pager=off \\
             "host=${catalog_ip} port=5432 dbname=analytics user=analytics sslmode=verify-ca sslrootcert=\${HOME}/analytics-catalog-db-server-ca.pem" \\
             -tA -c "SELECT 'LOGIN:' || current_user || '/' || current_database();"
           → LOGIN:analytics/analytics が返ること

           PGPASSWORD="\$ANALYTICS_SOURCE_DB_PASSWORD" psql -X -P pager=off \\
             "host=${ip} port=5432 dbname=scalardb user=analytics_reader sslmode=verify-ca sslrootcert=\${HOME}/app-db-server-ca.pem" \\
             -tA -c "SELECT 'READER:' || current_user || '/' || current_database() || ':defacl=' || coalesce((SELECT string_agg(defaclobjtype::text || ':' || substring(defaclacl::text from 'analytics_reader=([A-Za-z*]*)/'), ',' ORDER BY defaclobjtype) FROM pg_default_acl WHERE defaclrole = 'scalardb'::regrole AND defaclnamespace = 0 AND defaclacl::text LIKE '%analytics_reader=%'), '') || ':write=' || (has_database_privilege(current_user, current_database(), 'CREATE') OR EXISTS (SELECT 1 FROM pg_namespace WHERE (nspowner = 'scalardb'::regrole OR nspname = 'public') AND has_schema_privilege(current_user, nspname, 'CREATE')) OR EXISTS (SELECT 1 FROM pg_tables WHERE tableowner = 'scalardb' AND has_table_privilege(current_user, format('%I.%I', schemaname, tablename), 'INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')));"
           → READER:analytics_reader/scalardb:defacl=n:U,r:r:write=false が返ること
             （defacl は既定権限に付いている権限の文字そのもの。スキーマ(n)は USAGE(U)だけ、テーブル(r)は SELECT(r)だけ。
              write=false は、DB・scalardb 所有の全スキーマ・public の CREATE と、scalardb 所有の全テーブルの
              INSERT/UPDATE/DELETE/TRUNCATE/REFERENCES/TRIGGER がどれも無い印）

       ★ SELECT できて INSERT できないこと（陰性対照）と、スキーマ投入をやり直した後も SELECT できることは、
         スキーマ投入（schema:load:gcp。apply-kubernetes-ci の後）で表ができてから、同じ接続（analytics_reader）で確かめる:
           \\set ON_ERROR_STOP off
           SELECT format('%I.%I', schemaname, tablename) AS t FROM pg_tables WHERE tableowner = 'scalardb' ORDER BY 1 LIMIT 1 \\gset
           SELECT count(*) FROM :t;          -- 数が返る
           INSERT INTO :t DEFAULT VALUES;    -- ERROR: permission denied for table ... になる
         schema:load:gcp を押し直した後も SELECT count(*) FROM :t が通ること。

VERIFY
  print_guidance_stdin <<VERIFY
       password authentication failed → Vault の値と DB のパスワードが不一致（⑤をやり直す）
       database does not exist        → ⑤の CREATE DATABASE が未実行
       no password supplied           → SCALARDB_DB_PASSWORD / KEYCLOAK_DB_PASSWORD が空
                                         （export し忘れ、または④と別セッション。④を打ち直す）
       certificate verify failed      → ③の CA ファイルが壊れているか、別インスタンスの CA
       root certificate file ... does not exist → ③が未実行

       確認が済んだら、踏み台のシェルに残したパスワード変数を消す（CA ファイルは公開情報なので残してよい）:
           unset DBADMIN_PASSWORD SCALARDB_DB_PASSWORD KEYCLOAK_DB_PASSWORD \\
                 CATALOG_DBADMIN_PASSWORD ANALYTICS_DB_PASSWORD ANALYTICS_SOURCE_DB_PASSWORD
VERIFY

  # 「エラーが出ない」で完了を主張しない。完全な自動検証は踏み台の外からできないが、
  # 人間が実際に見た値をこちらへ打ち返させることはできる。Enter を押しただけでは通らない。
  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m 人間の確認を待たずに進む\n'
  else
    local scalardb_login keycloak_login
    scalardb_login="$(ask '       scalardb: SELECT が返した文字列を貼り付け: ')"
    [[ "$scalardb_login" == "LOGIN:scalardb/scalardb" ]] \
      || die "scalardb のログイン確認が一致しませんでした（入力: '${scalardb_login}'）。⑤をやり直すか、Vault の値と DB のパスワードを揃え直してから create-db-roles を再実行してください"
    keycloak_login="$(ask '       keycloak: SELECT が返した文字列を貼り付け: ')"
    [[ "$keycloak_login" == "LOGIN:keycloak/keycloak" ]] \
      || die "keycloak のログイン確認が一致しませんでした（入力: '${keycloak_login}'）。⑤をやり直すか、Vault の値と DB のパスワードを揃え直してから create-db-roles を再実行してください"
  fi
  if (( ! DRY_RUN && analytics_on )); then
    local analytics_login reader_check
    analytics_login="$(ask '       analytics: SELECT が返した文字列を貼り付け: ')"
    [[ "$analytics_login" == "LOGIN:analytics/analytics" ]] \
      || die "analytics のログイン確認が一致しませんでした（入力: '${analytics_login}'）。⑧をやり直すか、Vault の値と DB のパスワードを揃え直してから create-db-roles を再実行してください"
    reader_check="$(ask '       analytics_reader: SELECT が返した文字列を貼り付け: ')"
    [[ "$reader_check" == "READER:analytics_reader/scalardb:defacl=n:U,r:r:write=false" ]] \
      || die "analytics_reader の確認が一致しませんでした（入力: '${reader_check}'）。⑨をやり直してから create-db-roles を再実行してください（defacl が n:U,r:r でなければ既定権限が足りないか多すぎ、write が true なら書き込み・DDL の権限が付いています）"
  fi

  hr
  ok "create-db-roles 完了"
}
