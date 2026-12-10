#!/bin/bash
#
# Vault に kong / scalardb / keycloak / gitlab-observability / kubecost / kong-oidc-kubecost /
# scalardb-analytics の7系統を登録する（scalardb-analytics は k8s 層で有効なときだけ）。AWS 版の setup スクリプト phase3 相当。オーケストレータがサブシェル内で
# source し step_main を呼ぶ。
#
# Vault の operator ロール（terraform/modules/gcp/vault-auth の vault_gcp_auth_backend_role.operator）は
# bound_service_accounts が踏み台の SA のみで、人間には踏み台 SA への
# roles/iam.serviceAccountTokenCreator が付与されていない（自己バインドのみ。
# gcp/test/infra の google_service_account_iam_member.vault_gcp_auth_token_creator 参照）。
# そのため人間は踏み台に入って踏み台自身の ambient credential（メタデータサーバー）で
# ログインする必要がある。AWS が SSM セッション内でしか Vault を触れないのと同じ理由で、
# ここも自動化できず pause_for_human になる。
#
# scalardb-analytics-metering（メータリングの静的キー）は登録しない。GCP は Workload Identity
# で認証するため。HMAC キーに切り替わった場合だけここに足す。

# 踏み台の名前解決（bastion_instance_name / bastion_zone）は common.sh に置いてある
# （create-db-roles.sh も同じ解決を使うため）。

# 登録する系統。verify で人間が貼り付けた vault kv list の出力と突き合わせる。
VAULT_COMPONENTS=(kong scalardb keycloak gitlab-observability kubecost kong-oidc-kubecost scalardb-analytics)

# vault kv list の出力（表形式・-format=json・1行にまとめたもの のどれでもよい）から、
# VAULT_COMPONENTS のうち含まれていないものを1行ずつ返す。部分一致にすると
# scalardb-analytics だけが在っても scalardb が在ることになるため、名前単位で完全一致を見る。
vault_kv_list_missing() {
  local pasted="$1" component token found
  local -a tokens=()
  read -r -a tokens <<<"$(tr -c 'A-Za-z0-9_-' ' ' <<<"$pasted")"
  for component in "${VAULT_COMPONENTS[@]}"; do
    found=0
    for token in ${tokens[@]+"${tokens[@]}"}; do
      [[ "$token" == "$component" ]] && { found=1; break; }
    done
    (( found )) || printf '%s\n' "$component"
  done
}

# module.kubernetes_vault（k8s 層。terraform/environments/gcp/test/kubernetes）が
# apply 済みか。この後の手順は Vault Service への port-forward と Vault 自身の
# 初期化・unseal が済んでいる前提で書かれている（直前の init-vault が人に流させる）。
# apply-kong と違いここは kubectl で直接確認できない
# （kubeconfig の取得は踏み台の中でしか意味を持たない。ヘッダ①〜③参照）。
# state list で前提の有無だけ確認する。Vault の init/unseal 状態までは見ない。
# state を読めなかったこと（init 失敗・backend 認証切れ）と、読めたうえで
# Vault が居なかったこと（本当に apply 未了）は別の事象なので die を分ける。
# 前者を「apply が先に必要です」と言うと、apply 済みの人が原因のわからない
# 停止に当たる。common.sh の cloudsql_psc_endpoint と同じ形にする。
vault_release_applied() {
  local state
  tf_http_env "$TF_STATE_K8S"
  tf_init_quiet "$TF_K8S_DIR" \
    || die "terraform init（${TF_K8S_DIR}）に失敗しました。TF_HTTP_PASSWORD（PAT）と ${GITLAB_API_URL} への到達性を確認してください"
  state="$(terraform -chdir="$TF_K8S_DIR" state list 2>/dev/null)" \
    || die "terraform state list（${TF_STATE_K8S}）の取得に失敗しました。apply の有無は判定できていません"
  grep -q '^module\.kubernetes_vault\.helm_release\.this' <<<"$state"
}

step_main() {
  local name zone

  # preflight を通さない単独ステップ実行が想定ユースケース（setup-gcp-test.sh ヘッダ）
  # なので、この step が自分で PAT の有無を見る。無いまま進むと state の読み取りが
  # 401 になり、下の「apply が先に必要です」に化ける。verify-runner と同型。
  require_env TF_HTTP_PASSWORD

  name="$(bastion_instance_name)"
  zone="$(bastion_zone "$name")" || return 1
  ok "踏み台: ${name}（${zone}）"

  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m 前提確認（Vault Helm release の apply 済み）を飛ばす\n'
  elif ! vault_release_applied; then
    err "Vault（module.kubernetes_vault、${TF_STATE_K8S}）の apply を確認できません"
    err "k8s 層の apply が先に必要です。init-vault（Vault の初期化と root token での apply）を先に流してください"
    return 1
  else
    ok "前提を確認しました（Vault Helm release の apply 済み）"
  fi

  # ⑪は ScalarDB Analytics が有効なときだけ案内する（無効の間はライセンスを要求しない。有効にしたら⑪だけ流す）
  local -a analytics_lines=()
  if analytics_enabled; then
    analytics_lines=(
      ""
      "⑪ 【踏み台】ScalarDB Analytics（カタログ DB の認証・ライセンス・データソース登録用の読み取りロール。"
      "   db_password / source_db_password は次の create-db-roles で、ロール analytics / analytics_reader"
      "   のパスワードに同じ値を使うので export したまま残す。メータリングのキーは書かない: GCP は"
      "   Workload Identity で認証する。⑤〜⑩を流してある環境で後から有効にしたときは、③のログインと④の kv_json の定義の後に⑪だけ流す）:"
      "    # db_password は流すたびに作り直す。Server が動いているなら create-db-roles の⑧の後の手順で Server に読ませる"
      "    export ANALYTICS_DB_PASSWORD=\$(openssl rand -base64 32 | tr '+/=' '-_A' | head -c 32)"
      "    # source_db_password は Vault に既にあれば使い回す。同じ値が登録済みのデータソース（カタログ DB）にも"
      "    # 保存されていて、作り直すと Spark が app-db を読めなくなる（register は登録済みなら飛ばすので直らない）。"
      "    # 作るのはパスかキーが無いときだけ（Vault 1.20 で実測した文言）。読めない（403・接続不可など）ときは作らずに止める。"
      "    # 値は標準出力だけから取り、標準エラー（失敗の文言・警告）は別に取って判定にだけ使う"
      "    # （変数が未設定のままなので、下の kv_json が空の変数を拒否し、vault kv put は何も書かない）。"
      "    # Vault を初期化し直したなどで新しい値になったら、register-analytics-datasource の unregister --cascade から流し直す"
      "    SRC_ERR=\$(mktemp); SRC_OUT=\$(vault kv get -field=source_db_password secret/${GCP_ENVIRONMENT}/scalardb-analytics 2>\"\$SRC_ERR\"); SRC_RC=\$?; \\"
      "    SRC_MSG=\$(cat \"\$SRC_ERR\"); rm -f \"\$SRC_ERR\"; \\"
      "    case \"\$SRC_RC:\$SRC_MSG\" in \\"
      "      0:*) export ANALYTICS_SOURCE_DB_PASSWORD=\"\$SRC_OUT\" ;; \\"
      "      *:'No value found at '*|*:'Field \"source_db_password\" not present in secret'*) \\"
      "        export ANALYTICS_SOURCE_DB_PASSWORD=\$(openssl rand -base64 32 | tr '+/=' '-_A' | head -c 32) ;; \\"
      "      *) unset ANALYTICS_SOURCE_DB_PASSWORD; echo \"⚠️ Vault を読めないので source_db_password を作らない: \$SRC_MSG\" ;; \\"
      "    esac; unset SRC_OUT SRC_MSG SRC_RC SRC_ERR"
      ""
      "    license_key は Analytics Server 用の JSON 1 行（{\"organization_name\": で始まる値だけ）を貼る。"
      "    ライセンスページの「ScalarDB Analytics server」の license_key= の右辺。Spark 用の設定は"
      "    「spark.sql.catalog...license.key <値>」と空白区切りで書くが、その行をそのまま貼るとキー名ごと入り、"
      "    サーバーが起動しない（値の形は minikube で 3.19.0 が起動することを確かめた。2026-10-08）:"
      "    printf \"Analytics license_key (JSON 1行): \"; read -rs ANALYTICS_LICENSE_KEY; echo; export ANALYTICS_LICENSE_KEY"
      "    # ⚠️ 必ず検証する。JSON として読めて product_name が ScalarDB Analytics であること（署名は出さない）:"
      "    printf '%s' \"\$ANALYTICS_LICENSE_KEY\" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d[\"product_name\"], d[\"expiration_date_time\"])'"
      ""
      "    証明書は ScalarDB と同じトライアル証明書でよい。別の証明書を受領している場合だけ貼り替える（⑥と同じ扱い）:"
      "    printf \"証明書（.properties の 1 行）を貼り付けて Enter: \"; read -r CERT_LINE"
      "    export ANALYTICS_CERT_PEM=\"\$(printf '%b' \"\$CERT_LINE\")\"; unset CERT_LINE"
      "    printf '%s\\n' \"\$ANALYTICS_CERT_PEM\" | openssl x509 -noout -subject -enddate   # ⚠️ 必ず検証する"
      ""
      "    ANALYTICS_DB_USERNAME=analytics ANALYTICS_SOURCE_DB_USERNAME=analytics_reader kv_json \\"
      "        db_username=ANALYTICS_DB_USERNAME \\"
      "        db_password=ANALYTICS_DB_PASSWORD \\"
      "        license_key=ANALYTICS_LICENSE_KEY \\"
      "        license_check_cert_pem=ANALYTICS_CERT_PEM \\"
      "        source_db_username=ANALYTICS_SOURCE_DB_USERNAME \\"
      "        source_db_password=ANALYTICS_SOURCE_DB_PASSWORD \\"
      "      | vault kv put secret/${GCP_ENVIRONMENT}/scalardb-analytics -"
      "    unset ANALYTICS_LICENSE_KEY ANALYTICS_CERT_PEM"
      "    # 確認は登録できたキー名だけを見る（値は出さない）。6 キー: db_username db_password license_key"
      "    # license_check_cert_pem source_db_username source_db_password"
      "    vault kv get -format=json secret/${GCP_ENVIRONMENT}/scalardb-analytics \\"
      "      | python3 -c 'import json,sys; print(sorted(json.load(sys.stdin)[\"data\"][\"data\"]))'"
    )
  else
    local -a without_analytics=() component
    for component in "${VAULT_COMPONENTS[@]}"; do
      [[ "$component" == scalardb-analytics ]] || without_analytics+=("$component")
    done
    VAULT_COMPONENTS=("${without_analytics[@]}")
    ok "ScalarDB Analytics は無効（helm_charts.scalardb_analytics.enabled = false）。⑪（scalardb-analytics）は案内しない"
    log "tfvars で有効にしたら、k8s 層の apply（apply-kubernetes-ci）の前に、このステップの③（Vault のログイン）と④（kv_json の定義）と⑪だけを流す（⑤〜⑩は流し直さない。⑥⑦のパスワードが作り直される）"
  fi

  pause_for_human "【踏み台】Vault にシークレットを登録する（① だけローカル PC）" \
    "① 【ローカル PC】IAP 経由で踏み台に入る:" \
    "    gcloud compute ssh ${name} --tunnel-through-iap \\" \
    "      --project=${GCP_PROJECT_ID} --zone=${zone}" \
    "" \
    "② 【踏み台】踏み台側で kubectl・vault CLI を用意（初回のみ。OS Login のユーザーで sudo が使える）。" \
    "   GCE の debian-12 イメージには gcloud だけが Google の署名付き apt リポジトリ" \
    "   （cloud-sdk-bookworm）から入っているので、kubectl と認証プラグインも同じ apt から入れる:" \
    "    sudo apt-get update && sudo apt-get install -y kubectl google-cloud-cli-gke-gcloud-auth-plugin unzip" \
    "" \
    "   vault CLI は apt に無いため zip を取る。HashiCorp の署名で検証した SHA256SUMS の値と" \
    "   一致したときだけ入れる（不一致なら sha256sum が FAILED を出してそこで止まる）:" \
    "    VAULT_WORK=\$(mktemp -d) && cd \"\$VAULT_WORK\" \\" \
    "      && curl -fsSLO https://releases.hashicorp.com/vault/1.21.2/vault_1.21.2_linux_amd64.zip \\" \
    "      && echo 'd2005a053a2ab75318d395ca8151aef9116fde67f75dc8f43a4fa9def6f3fc9e  vault_1.21.2_linux_amd64.zip' | sha256sum -c - \\" \
    "      && unzip -oq vault_1.21.2_linux_amd64.zip vault && sudo install -m 0755 vault /usr/local/bin/vault; \\" \
    "      cd - >/dev/null; rm -rf \"\$VAULT_WORK\"; unset VAULT_WORK" \
    "    vault version   # → Vault v1.21.2" \
    "" \
    "③ 【踏み台】kubeconfig を取得して Vault にログインする（GCP auth・type=iam。ambient な踏み台 SA の身元で" \
    "   自 SA へ signJwt するため、この手順は踏み台の中でしか成立しない）。セッションを入り直したときも" \
    "   このブロックを頭から流す（kubeconfig が無いと port-forward が落ちる。region クラスタなので --region）:" \
    "    gcloud container clusters get-credentials my-infra-${GCP_ENVIRONMENT}-cluster \\" \
    "      --region=${GCP_REGION} --project=${GCP_PROJECT_ID}" \
    "    kubectl port-forward svc/vault -n vault 8200:8200 >\"\$HOME/vault-port-forward.log\" 2>&1 &" \
    "    export VAULT_ADDR=http://localhost:8200" \
    "    for i in \$(seq 1 30); do curl -sf --connect-timeout 1 \$VAULT_ADDR/v1/sys/health >/dev/null 2>&1 && break; sleep 1; done" \
    "    # 届かなければ port-forward が落ちた理由を出す（kubeconfig が無いと localhost:8080 への接続エラーになる）" \
    "    curl -sf --connect-timeout 1 \$VAULT_ADDR/v1/sys/health >/dev/null || cat \"\$HOME/vault-port-forward.log\"" \
    "    vault login -method=gcp role=operator-${GCP_ENVIRONMENT}" \
    "    → token_policies に operator-policy が入っていること" \
    "" \
    "④ 【踏み台】値の渡し方を用意する。トークン・パスワードは read -rs で入力し、vault kv put には JSON を stdin で渡す。" \
    "   key=値 の形でコマンドラインに載せると、シェル履歴に残るうえ、実行中は" \
    "   他のユーザーからも ps（/proc/*/cmdline）で見えてしまう。次の関数を1回だけ定義する" \
    "   （引数 key=環境変数名 ごとに環境変数の値を読んで JSON にする。未設定・空の変数があると" \
    "   何も出さずに失敗し、vault 側も Failed to parse で止まるので何も書き込まれない）:" \
    "    kv_json() { python3 -c 'import json,os,sys; p=[a.split(\"=\",1) for a in sys.argv[1:]]; p or sys.exit(\"kv_json: no key=ENV given\"); m=[v for k,v in p if not os.environ.get(v)]; m and sys.exit(\"kv_json: unset or empty env: \"+\" \".join(m)); print(json.dumps({k: os.environ[v] for k,v in p}))' \"\$@\"; }" \
    "" \
    "⑤ 【踏み台】Kong:" \
    "    printf \"Konnect PAT (kpat_...): \"; read -rs KONNECT_PAT; echo; export KONNECT_PAT" \
    "    kv_json konnect_pat=KONNECT_PAT | vault kv put secret/${GCP_ENVIRONMENT}/kong -" \
    "    unset KONNECT_PAT" \
    "    # 確認は登録できたキー名だけを見る（値は出さない）" \
    "    vault kv get -format=json secret/${GCP_ENVIRONMENT}/kong \\" \
    "      | python3 -c 'import json,sys; print(sorted(json.load(sys.stdin)[\"data\"][\"data\"]))'" \
    "" \
    "⑥ 【踏み台】ScalarDB（db_type=postgresql-gcp のため truststore_pass は不要。mysql 専用の値なので" \
    "   ここでは登録しない。db_password は次の create-db-roles で同じ値を使うので export したまま残す）:" \
    "    # URL-safe にすること: + は JDBC URL でスペースになり認証失敗する（tr で除去済み）" \
    "    export SCALARDB_DB_PASSWORD=\$(openssl rand -base64 32 | tr '+/=' '-_A' | head -c 32)" \
    "" \
    "    license_key の JSON を貼り付ける（1 行。Scalar ライセンスページの .properties から）:" \
    "    printf \"ScalarDB license_key (JSON 1行): \"; read -rs SCALARDB_LICENSE_KEY; echo; export SCALARDB_LICENSE_KEY" \
    "" \
    "    license_check_cert_pem は .properties の 1 行（\\\\n リテラル込み）を PEM に戻して変数に持つ" \
    "    （ファイルには書き出さない）:" \
    "    printf \"証明書（.properties の 1 行）を貼り付けて Enter: \"; read -r CERT_LINE" \
    "    export SCALARDB_CERT_PEM=\"\$(printf '%b' \"\$CERT_LINE\")\"; unset CERT_LINE" \
    "" \
    "    ⚠️ 必ず検証する。壊れていても Vault には登録できてしまい、ScalarDB Cluster が" \
    "       起動しなくなって初めて気づくことになる:" \
    "    printf '%s\\n' \"\$SCALARDB_CERT_PEM\" | openssl x509 -noout -subject -enddate" \
    "" \
    "    SCALARDB_DB_USERNAME=scalardb kv_json \\" \
    "        db_username=SCALARDB_DB_USERNAME \\" \
    "        db_password=SCALARDB_DB_PASSWORD \\" \
    "        license_key=SCALARDB_LICENSE_KEY \\" \
    "        license_check_cert_pem=SCALARDB_CERT_PEM \\" \
    "      | vault kv put secret/${GCP_ENVIRONMENT}/scalardb -" \
    "    unset SCALARDB_LICENSE_KEY SCALARDB_CERT_PEM" \
    "    # 確認は登録できたキー名だけを見る（値は出さない）" \
    "    vault kv get -format=json secret/${GCP_ENVIRONMENT}/scalardb \\" \
    "      | python3 -c 'import json,sys; print(sorted(json.load(sys.stdin)[\"data\"][\"data\"]))'" \
    "" \
    "⑦ 【踏み台】Keycloak（admin_password は初回起動時のみ Cloud SQL に書き込まれる。2回目以降は" \
    "   Vault を変更しても反映されない。db_password は次の create-db-roles で使うので export したまま残す）:" \
    "    export KEYCLOAK_DB_PASSWORD=\$(openssl rand -base64 32 | tr '+/=' '-_A' | head -c 32)" \
    "    export KEYCLOAK_ADMIN_PASSWORD=\$(openssl rand -base64 32 | tr '+/=' '-_A' | head -c 32)" \
    "    kv_json db_password=KEYCLOAK_DB_PASSWORD admin_password=KEYCLOAK_ADMIN_PASSWORD \\" \
    "      | vault kv put secret/${GCP_ENVIRONMENT}/keycloak -" \
    "    unset KEYCLOAK_ADMIN_PASSWORD" \
    "    # 確認は登録できたキー名だけを見る（値は出さない）" \
    "    vault kv get -format=json secret/${GCP_ENVIRONMENT}/keycloak \\" \
    "      | python3 -c 'import json,sys; print(sorted(json.load(sys.stdin)[\"data\"][\"data\"]))'" \
    "" \
    "⑧ 【踏み台】GitLab Observability（Alloy の GitLab Observability 送信用。Settings > Access Tokens、" \
    "   api スコープの PAT）:" \
    "    printf \"GitLab PAT (glpat-...): \"; read -rs GITLAB_PAT; echo; export GITLAB_PAT" \
    "    kv_json token=GITLAB_PAT | vault kv put secret/${GCP_ENVIRONMENT}/gitlab-observability -" \
    "    unset GITLAB_PAT" \
    "    # 確認は登録できたキー名だけを見る（値は出さない）" \
    "    vault kv get -format=json secret/${GCP_ENVIRONMENT}/gitlab-observability \\" \
    "      | python3 -c 'import json,sys; print(sorted(json.load(sys.stdin)[\"data\"][\"data\"]))'" \
    "" \
    "⑨ 【踏み台】kubecost（Slack incoming webhook。put-kubecost-alerts が読む）:" \
    "    # kubecost 専用チャンネルの webhook にする（alert-configs はプロジェクトの Viewer 以上が読める）" \
    "    printf \"Slack incoming webhook URL: \"; read -rs KUBECOST_SLACK_WEBHOOK_URL; echo" \
    "    export KUBECOST_SLACK_WEBHOOK_URL" \
    "    kv_json slack_webhook_url=KUBECOST_SLACK_WEBHOOK_URL | vault kv put secret/${GCP_ENVIRONMENT}/kubecost -" \
    "    unset KUBECOST_SLACK_WEBHOOK_URL" \
    "    # 確認は登録できたキー名だけを見る（値は出さない）" \
    "    vault kv get -format=json secret/${GCP_ENVIRONMENT}/kubecost \\" \
    "      | python3 -c 'import json,sys; print(sorted(json.load(sys.stdin)[\"data\"][\"data\"]))'" \
    "" \
    "⑩ 【踏み台】kong-oidc-kubecost（kubecost UI を Kong + Keycloak で公開する OIDC client の資格情報。" \
    "   keycloak-config-cli が auth ns へ同期して client の secret にし、Kong の openid-connect が" \
    "   kubecost ns へ同期した同じ値で Keycloak に認証する。client_id は realm の部品" \
    "   （realm-config/clients/kong-kubecost.yaml.tpl）の clientId と同じ値にする）:" \
    "    export KUBECOST_OIDC_CLIENT_ID=kong-kubecost" \
    "    export KUBECOST_OIDC_CLIENT_SECRET=\$(openssl rand -base64 32 | tr '+/=' '-_A' | head -c 32)" \
    "    kv_json client_id=KUBECOST_OIDC_CLIENT_ID client_secret=KUBECOST_OIDC_CLIENT_SECRET \\" \
    "      | vault kv put secret/${GCP_ENVIRONMENT}/kong-oidc-kubecost -" \
    "    unset KUBECOST_OIDC_CLIENT_ID KUBECOST_OIDC_CLIENT_SECRET" \
    "    # 確認はキー名と client_id の値を見る（client_secret は出さない）。client_id が kong-kubecost で" \
    "    # ないと Kong からのログインが失敗する（keycloak-config-cli は client_id を読まず、apply では気づけない）" \
    "    vault kv get -format=json secret/${GCP_ENVIRONMENT}/kong-oidc-kubecost \\" \
    "      | python3 -c 'import json,sys; d=json.load(sys.stdin)[\"data\"][\"data\"]; print(sorted(d), \"client_id=\" + d.get(\"client_id\", \"\"))'" \
    "" \
    "    ★ 値を変えた（ローテーションした）ときは、auth ns の Secret を同期し直してから" \
    "      gcp/test/kubernetes を apply する。Keycloak に secret を書くのは keycloak-config-cli の Job だけで、" \
    "      Job は realm の変更か、完了 1 時間後に消えた後の apply でしか作り直されない。放置すると" \
    "      Kong 側だけが新しい値になり、全員のログインが失敗する:" \
    "        kubectl -n auth annotate externalsecret keycloak-config-cli-kong-kubecost force-sync=\"\$(date +%s)\" --overwrite" \
    "        kubectl -n auth get jobs -o name | grep keycloak-config-cli- | xargs -r kubectl -n auth delete" \
    "        # この後 gcp/test/kubernetes を apply すると Job が作り直され、新しい値で client を更新する" \
    ${analytics_lines[@]+"${analytics_lines[@]}"}

  local last_label="⑩" analytics_note=""
  if (( ${#analytics_lines[@]} )); then
    last_label="⑪"
    analytics_note="
         ANALYTICS_DB_PASSWORD / ANALYTICS_SOURCE_DB_PASSWORD も同様に export 済み。"
  fi

  hr
  log "verify: ${#VAULT_COMPONENTS[@]}系統すべてが Vault に登録されているか（踏み台のセッション内で確認する）"
  print_guidance_stdin <<VERIFY
       ⑤〜${last_label} の続きで、踏み台のセッションのまま次を実行し、すべて表示されることを確認する:
           vault kv list secret/${GCP_ENVIRONMENT}
           → ${VAULT_COMPONENTS[*]}

       ★ SCALARDB_DB_PASSWORD / KEYCLOAK_DB_PASSWORD は同じ踏み台セッションに export 済み。${analytics_note}
         続けて create-db-roles を実行するならそのまま使い回せる。
         セッションを閉じて入り直した場合だけ、Vault は踏み台からしか読めないため
         create-db-roles の案内どおり vault kv get -field=db_password で読み直す。
VERIFY

  # 「エラーが出ない」で完了を主張しない。完全な自動検証は踏み台の外からできないが、
  # 人間が実際に見た vault kv list の出力をこちらへ打ち返させることはできる。
  # Enter を押しただけでは通らない。
  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m 人間の確認を待たずに進む\n'
  else
    local kv_list_output missing
    kv_list_output="$(ask '       vault kv list の出力を貼り付け（1行にまとめてよい）: ')"
    missing="$(vault_kv_list_missing "$kv_list_output")"
    [[ -z "$missing" ]] \
      || die "vault kv list に含まれていません: $(tr '\n' ' ' <<<"$missing")（⑤〜${last_label}のどれかが未登録です）"
  fi

  hr
  ok "put-vault-secrets 完了"
}
