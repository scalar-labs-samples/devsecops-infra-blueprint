#!/bin/bash
#
# kubecost の Slack アラート（Helm 管理外の alert-configs ConfigMap）を作る。
# kubecost を作り直すと消えるので、そのときは再実行する。
# aggregator は起動時に在った ConfigMap しか監視しないので、人が作った後にこのスクリプトが再起動する。
# 3.x のアラートは health だけ（予算の通知は Budgets 機能）。

# put-vault-secrets の vault_release_applied と同じ形。
kubecost_release_applied() {
  local state
  tf_http_env "$TF_STATE_K8S"
  tf_init_quiet "$TF_K8S_DIR" \
    || die "terraform init（${TF_K8S_DIR}）に失敗しました。TF_HTTP_PASSWORD（PAT）と ${GITLAB_API_URL} への到達性を確認してください"
  state="$(terraform -chdir="$TF_K8S_DIR" state list 2>/dev/null)" \
    || die "terraform state list（${TF_STATE_K8S}）の取得に失敗しました。apply の有無は判定できていません"
  grep -q '^module\.kubecost\.helm_release\.this' <<<"$state"
}

# 既定は 600 秒 / 5 秒と 60 秒 / 5 秒。spec が待ち時間を潰して失敗経路まで到達できるよう
# env で上書きできるようにしている（apply-kong の GATEWAY_WAIT_* と同じ趣旨）。
readonly AGGREGATOR_READY_TIMEOUT="${AGGREGATOR_READY_TIMEOUT:-600}"
readonly AGGREGATOR_LOG_TIMEOUT="${AGGREGATOR_LOG_TIMEOUT:-60}"
readonly AGGREGATOR_POLL_INTERVAL="${AGGREGATOR_POLL_INTERVAL:-5}"

# alert-configs が在るか。NotFound と取得失敗（認証切れ等）は直す場所が違うので分ける。
alert_configs_exists() {
  local ctx="$1" out
  if out="$(kubectl --context "$ctx" -n kubecost get configmap alert-configs -o name 2>&1)"; then
    return 0
  fi
  [[ "$out" == *NotFound* ]] && return 1
  die "kubecost ns の ConfigMap を取得できませんでした（kubeconfig と権限を確認してください）: ${out}"
}

# 削除前と別の UID の Pod が Ready か（削除中の旧 Pod と取り違えないため UID で見る）。
aggregator_pod_replaced() {
  local ctx="$1" old_uid="$2" out
  out="$(kubectl --context "$ctx" -n kubecost get pod kubecost-aggregator-0 \
    -o jsonpath='{.metadata.uid} {.status.conditions[?(@.type=="Ready")].status}')" || return 1
  [[ "${out%% *}" != "$old_uid" && "$out" == *" True" ]]
}

# aggregator は起動時に在った ConfigMap しか監視しない（起動後に作ると
# "No alert-configs configmap found at install time" のまま読まない）。Pod を作り直して読ませる。
# rollout restart は StatefulSet の spec に restartedAt 注釈を書き、helm_release と書き手が
# 2 つになるので使わない（replicas は 1 固定）。
# Ready とログの出る順は保証されないので、ログは Ready の後もしばらく見続ける。
restart_aggregator_to_load_alerts() {
  local ctx="${1:-}" old_uid logs elapsed=0
  [[ -n "$ctx" ]] || die "restart_aggregator_to_load_alerts: kubeconfig の context を引数で渡してください"

  alert_configs_exists "$ctx" \
    || die "kubecost ns に alert-configs がありません。踏み台で⑤を実行してから再実行してください"

  old_uid="$(kubectl --context "$ctx" -n kubecost get pod kubecost-aggregator-0 -o jsonpath='{.metadata.uid}')" \
    || die "aggregator の Pod（kubecost-aggregator-0）を取得できませんでした"
  [[ -n "$old_uid" ]] || die "aggregator の Pod の UID が空です。作り直しを判定できません"

  run kubectl --context "$ctx" -n kubecost delete pod kubecost-aggregator-0 --wait=false \
    || die "aggregator の Pod を削除できませんでした"
  wait_until "aggregator の新しい Pod が Ready" "$AGGREGATOR_READY_TIMEOUT" "$AGGREGATOR_POLL_INTERVAL" \
    aggregator_pod_replaced "$ctx" "$old_uid" \
    || die "aggregator の再起動が ${AGGREGATOR_READY_TIMEOUT} 秒以内に終わりませんでした（kubectl -n kubecost get pods で確認）"

  while :; do
    logs="$(kubectl --context "$ctx" -n kubecost logs pod/kubecost-aggregator-0)" \
      || die "aggregator のログを取得できませんでした。alert-configs を読んだかは判定できていません"
    if grep -q 'Found configmap alert-configs' <<<"$logs"; then
      ok "aggregator が alert-configs を読みました"
      return 0
    fi
    (( elapsed < AGGREGATOR_LOG_TIMEOUT )) || break
    sleep "$AGGREGATOR_POLL_INTERVAL"
    elapsed=$(( elapsed + AGGREGATOR_POLL_INTERVAL ))
  done
  die "aggregator が alert-configs を読んでいません（Ready 後 ${AGGREGATOR_LOG_TIMEOUT} 秒、ログに 'Found configmap alert-configs' が無い）"
}

step_main() {
  local name zone ctx

  require_env TF_HTTP_PASSWORD
  # get-credentials が書く kubeconfig は gke-gcloud-auth-plugin を exec credential として呼ぶ。
  require_cmd kubectl gke-gcloud-auth-plugin

  name="$(bastion_instance_name)"
  zone="$(bastion_zone "$name")" || return 1
  ok "踏み台: ${name}（${zone}）"

  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m 前提確認（kubecost Helm release の apply 済み）を飛ばす\n'
  elif ! kubecost_release_applied; then
    err "kubecost（module.kubecost、${TF_STATE_K8S}）の apply を確認できません"
    err "k8s 層の apply が先に必要です（helm_charts.kubecost.enabled = true の apply）"
    return 1
  else
    ok "前提を確認しました（kubecost Helm release の apply 済み）"
  fi

  # 再起動はローカルから行う（apply-kong と同じ）。人の作業の前に通るかを確かめておく。
  run gcloud container clusters get-credentials "my-infra-${GCP_ENVIRONMENT}-cluster" \
    --region="$GCP_REGION" --project="$GCP_PROJECT_ID" \
    || die "クラスタの認証情報を取得できませんでした（gcloud のログインと、社内ネットワークから GKE に届くかを確認してください）"
  # 人の作業中に手元の context を切り替えられても同じクラスタを見るよう、ここで固定する。
  if (( ! DRY_RUN )); then
    ctx="$(kubectl config current-context)" && [[ -n "$ctx" ]] \
      || die "get-credentials 直後の kubeconfig の current-context を読めませんでした"
  fi

  # ①〜③は put-vault-secrets と同じ手順（Vault は踏み台の SA でしか読めない）。④ は kubecost 固有。
  pause_for_human "【踏み台】kubecost の Slack アラートを設定する（① だけローカル PC）" \
    "前提: put-vault-secrets ⑨ で secret/${GCP_ENVIRONMENT}/kubecost を登録済み。" \
    "put-vault-secrets と同じ踏み台セッションが残っていれば ①〜③ は不要。" \
    "" \
    "① 【ローカル PC】IAP 経由で踏み台に入る:" \
    "    gcloud compute ssh ${name} --tunnel-through-iap \\" \
    "      --project=${GCP_PROJECT_ID} --zone=${zone}" \
    "" \
    "② 【踏み台】踏み台側で kubectl・vault CLI を用意（初回のみ。入っていれば飛ばす）:" \
    "    sudo apt-get update && sudo apt-get install -y kubectl google-cloud-cli-gke-gcloud-auth-plugin unzip" \
    "    VAULT_WORK=\$(mktemp -d) && cd \"\$VAULT_WORK\" \\" \
    "      && curl -fsSLO https://releases.hashicorp.com/vault/1.21.2/vault_1.21.2_linux_amd64.zip \\" \
    "      && echo 'd2005a053a2ab75318d395ca8151aef9116fde67f75dc8f43a4fa9def6f3fc9e  vault_1.21.2_linux_amd64.zip' | sha256sum -c - \\" \
    "      && unzip -oq vault_1.21.2_linux_amd64.zip vault && sudo install -m 0755 vault /usr/local/bin/vault; \\" \
    "      cd - >/dev/null; rm -rf \"\$VAULT_WORK\"; unset VAULT_WORK" \
    "    vault version   # → Vault v1.21.2" \
    "" \
    "③ 【踏み台】kubeconfig を取得し、Vault に port-forward してログインする（入り直したときもこのブロックを頭から流す）:" \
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
    "④ 【踏み台】Vault から webhook を読み、ConfigMap を適用する（名前は aggregator が読む alert-configs 固定。" \
    "   webhook は ps で見えないよう argv に載せず stdin で渡す）。1 つのコマンドに繋いであるので、" \
    "   Vault から読めなければ ConfigMap を作らずに止まる（\${WEBHOOK:?} の行を分けると、対話シェルでは止まらない）:" \
    "    export WEBHOOK=\$(vault kv get -field=slack_webhook_url secret/${GCP_ENVIRONMENT}/kubecost) \\" \
    "      && [ -n \"\$WEBHOOK\" ] \\" \
    "      && ALERTS_JSON=\$(python3 -c 'import json,os; print(json.dumps({\"globalSlackWebhookUrl\": os.environ[\"WEBHOOK\"], \"alerts\": [{\"type\": \"health\", \"window\": \"1h\"}]}))') \\" \
    "      && kubectl create configmap alert-configs -n kubecost \\" \
    "        --from-file=alerts.json=/dev/stdin <<<\"\$ALERTS_JSON\" \\" \
    "        --dry-run=client -o yaml | kubectl apply -f - \\" \
    "      || echo \"適用していません: Vault から webhook を読めていないか、適用に失敗しました（③の port-forward / VAULT_ADDR / vault login を確認してください）\" >&2" \
    "    unset WEBHOOK ALERTS_JSON" \
    "" \
    "終わったら Enter。このスクリプトが aggregator を再起動し、alert-configs を読んだことをログで確認する。"

  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m aggregator の再起動と alert-configs の読み込み確認を飛ばす\n'
  else
    restart_aggregator_to_load_alerts "$ctx"
  fi

  hr
  ok "put-kubecost-alerts 完了。UI の Alerts 画面で health アラートのテスト送信を押し、Slack に届くことを確認する（health は診断の失敗時にだけ通知するので、待っても正常な間は届かない）。kubecost を作り直したら再実行すること"
}
