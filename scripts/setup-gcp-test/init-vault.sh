#!/bin/bash
#
# k8s 層の Vault を初期化し、root token で k8s 層を apply するところまでを人に案内する。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。
#
# 初期化と root token の扱いは意図して人の手に残している。Recovery Key と root token が
# 画面に出るため、このスクリプトの出力に通さない。ここは手順を出して待ち、終わったら
# 結果を確かめるだけ（④ は state、⑥ は Secret の版、⑤ は外から見えないので本人に聞く）。
# 手順は docs/gcp/setup/test/vault.md の手順 1〜6。
#
# 素の apply は通らないので、手順 3 の apply は 2 つを -var で外す（どちらも
# apply-kubernetes-ci の素の apply で戻る）:
#   kong_wildcard_record_enabled=false  Kong 未適用で、A レコードの precondition が plan で止める
#   vault_consumers_enabled=false       KV と DB ロールが空で、Vault を読む helm release（main.tf の
#                                       vault_consumer_charts）が timeout する

# GCP auth method は手順 3 の apply が作る。CI がログインに使う経路なので、完了の判定に使う。
# 写し元は terraform/modules/gcp/vault-auth の vault_gcp_auth_backend.gcp（count 付き）。
readonly VAULT_AUTH_ADDRESS_RE='^module\.gcp_vault_auth\.vault_gcp_auth_backend\.gcp\[0\]$'

# Recovery Key の保管先。Terraform 管理外で、名前の正本は vault.md 手順 6。
readonly RECOVERY_KEYS_SECRET="my-infra-${GCP_ENVIRONMENT}-vault-recovery-keys"

vault_auth_applied() {
  grep -qE "$VAULT_AUTH_ADDRESS_RE" <<<"$1"
}

# Vault の PVC の名前。terraform/modules/kubernetes/vault の namespace と helm release 名（vault）から、
# chart の StatefulSet の volumeClaimTemplates（data）で決まる。spec が main.tf と突き合わせる。
readonly VAULT_NAMESPACE="vault"
readonly VAULT_PVC="data-vault-0"

# 今の Vault のデータの始まり（Vault の PVC が使う PD の作成時刻、UTC の ISO 8601）を出す。
# Recovery Key の Secret は Terraform 管理外で destroy でも消えず、前の環境の版が有効なまま残る。
# それを今の Recovery Key と数えると、新しい Recovery Key の保管漏れに気づけない。今の PD より前に入った
# 版は今の Vault のものではないので数えない。PD で切るのは、環境の建て直し（クラスタごと新しい）と、
# 同じクラスタで Vault のデータだけを作り直した場合（PD だけ新しい）の両方で境目が動くため。
# 「案内の前にあった版を覚える」形は、中断して流し直すと覚えた中身が変わって判定がずれた。
#
# 選ぶのは、PVC 名と namespace が一致し、かつ今の GKE クラスタより後に作られた PD だけ。
# クラスタより前の PD は前の環境の孤児（k8s 層を destroy せずにクラスタを消すと残る）で、今の Vault ではない。
# PD は description の JSON（GKE の PD CSI が付ける pvc/name と pvc/namespace）で完全一致で選ぶ。
# gcloud の --filter の部分一致（description:"..."）は将来一致しなくなると警告が出るので使わない。
#
# PD が無いとき: ② の前なら今の Vault の Recovery Key はまだ無いので、今の時刻を返す（有効な版は全部前のもの）。
# ② の後（require）なら PVC の名前か description の形が変わったので止める（今の時刻を返すと、⑥ を流しても
# 「有効な版が無い」と言い続けて抜けられない）。
# 残る経路: Velero などで Vault の PVC を復元すると、データと Recovery Key は前のまま PD だけ新しくなり、
# 有効な版を前のものと扱う（⑥ の案内が今も使える版の無効化を出す）。復元の後は、控えがあるかを先に確かめる。
#   vault_era_start [require]
vault_era_start() {
  local need="${1:-}" cluster_start out n
  cluster_start="$(gcloud container clusters describe "my-infra-${GCP_ENVIRONMENT}-cluster" --region="$GCP_REGION" \
    --project="$GCP_PROJECT_ID" --format='value(createTime.date(tz=UTC,format="%Y-%m-%dT%H:%M:%SZ"))')" \
    || die "GKE クラスタ my-infra-${GCP_ENVIRONMENT}-cluster の作成時刻を読めませんでした。前の環境の Vault の PD と見分けられません"
  [[ "$cluster_start" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
    || die "GKE クラスタの作成時刻の形が想定と違います（${cluster_start:-空}）。前の環境の Vault の PD と見分けられません"
  out="$( set -o pipefail
    gcloud compute disks list --project="$GCP_PROJECT_ID" --format='json(name,zone,creationTimestamp,description)' \
      | CLUSTER_START="$cluster_start" PVC="$VAULT_PVC" NS="$VAULT_NAMESPACE" python3 -c '
import json, os, sys, datetime
for d in json.load(sys.stdin):
    try:
        desc = json.loads(d.get("description") or "{}")
    except ValueError:
        continue
    if not isinstance(desc, dict):
        continue
    if desc.get("kubernetes.io/created-for/pvc/name") != os.environ["PVC"] \
            or desc.get("kubernetes.io/created-for/pvc/namespace") != os.environ["NS"]:
        continue
    t = datetime.datetime.fromisoformat(d["creationTimestamp"]).astimezone(datetime.timezone.utc)
    t = t.strftime("%Y-%m-%dT%H:%M:%SZ")
    if t > os.environ["CLUSTER_START"]:
        print("\t".join([t, d.get("name", ""), (d.get("zone") or "").rsplit("/", 1)[-1]]))
' )" || die "Vault の PD の作成時刻を読めませんでした（gcloud compute disks list）。前の環境の Recovery Key と見分けられません"
  n="$(grep -c . <<<"$out")" || true
  if (( n == 0 )); then
    [[ "$need" == require ]] \
      && die "Vault の PVC（${VAULT_NAMESPACE}/${VAULT_PVC}）の PD が今のクラスタに見つかりません。② の後なのに無いのは、PVC の名前か PD の description の形が変わったためです（kubectl get pvc -n ${VAULT_NAMESPACE} で名前を確かめてください）"
    date -u +%Y-%m-%dT%H:%M:%SZ
    return 0
  fi
  if (( n > 1 )); then
    err "Vault の PVC（${VAULT_NAMESPACE}/${VAULT_PVC}）の PD が今のクラスタに ${n} 個あります（作成時刻 / 名前 / ゾーン）:"
    printf '         %s\n' "${out//$'\n'/$'\n'         }" >&2
    die "どれが今の Vault か分からないので、前の環境の Recovery Key と見分けられません。kubectl get pv で今の PVC が使っている PD を確かめ、残りを gcloud compute disks delete <名前> --zone=<ゾーン> --project=${GCP_PROJECT_ID} で消してから再実行してください"
  fi
  out="${out%%$'\t'*}"
  [[ "$out" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
    || die "Vault の PD の作成時刻の形が想定と違います（${out}）。前の環境の Recovery Key と見分けられません"
  printf '%s\n' "$out"
}

# Recovery Key の Secret の有効な版を「版<TAB>作成時刻（UTC）」で 1 行ずつ出す（値は読まない）。
# Secret が無い（NOT_FOUND）は 4 を返す。それ以外の失敗（認証切れ等）は stderr を出して非 0 で返し、無いと混ぜない。
recovery_keys_enabled_versions() {
  local err out rc=0
  err="$(mktemp)" || return 1
  out="$(gcloud secrets versions list "$RECOVERY_KEYS_SECRET" --project="$GCP_PROJECT_ID" \
    --filter="state=ENABLED" --sort-by=~createTime --format='value(name,createTime.date(tz=UTC,format="%Y-%m-%dT%H:%M:%SZ"))' 2>"$err")" || rc=$?
  if (( rc != 0 )); then
    if grep -q NOT_FOUND "$err"; then rc=4; else cat "$err" >&2; fi
  fi
  rm -f "$err"
  if (( rc == 0 )) && [[ -n "$out" ]]; then printf '%s\n' "$out"; fi
  return "$rc"
}

# 有効な版のうち、今の Vault の PD より後（after）か前（before）に入った版を、新しい順に出す。
# 境目は呼ぶたびに読み直す（Enter の前後で PD の有無が変わる）。Secret が無ければ何も出さずに 0。
# それ以外の失敗は非 0。
# require を付けると、② の後として Vault の PD が無ければ止める（vault_era_start）。
#   recovery_keys_versions_era <after|before> [require]
recovery_keys_versions_era() {
  local era="$1" out rc=0 cut
  cut="$(vault_era_start "${2:-}")" || return 1
  out="$(recovery_keys_enabled_versions)" || rc=$?
  if (( rc == 4 )); then return 0; fi
  (( rc == 0 )) || return "$rc"
  awk -F '\t' -v cut="$cut" -v era="$era" '
    NF == 0 { next }
    NF < 2 { print "版の作成時刻を読めません: " $0 > "/dev/stderr"; bad = 1; next }
    (era == "after" && $2 > cut) || (era == "before" && $2 <= cut) { print $1 }
    END { exit bad }' <<<"$out"
}

# Recovery Key の Secret に、今の Vault の PD より後に入った有効な版があるか。stored / missing を出す。
# Secret が無い（NOT_FOUND）は missing。それ以外の失敗は非 0 で返し、missing と混ぜない。
#   recovery_keys_state [require]
recovery_keys_state() {
  local out
  out="$(recovery_keys_versions_era after "${1:-}")" || return
  if [[ -n "$out" ]]; then echo stored; else echo missing; fi
}

# vault operator init の既定の share 数。⑥ の案内（5 つを 1 行 1 個で）と揃える。
readonly RECOVERY_KEY_SHARES=5

# 版の中身が Recovery Key 5 個の形か。ok か、違う理由を 1 行出す。値は変数に入れず、パイプの中で数えるだけ。
# 貼り間違い（2 つが 1 行につながる・1 つ足りない）は版があるだけでは気づけない（実際に起きた）。
# 読めなければ非 0（形が違うとは言わない）。
recovery_keys_shape() {
  ( set -o pipefail
    gcloud secrets versions access "$1" --secret="$RECOVERY_KEYS_SECRET" --project="$GCP_PROJECT_ID" \
      | awk -v want="$RECOVERY_KEY_SHARES" '
          NF { n++; if ($0 !~ /^[A-Za-z0-9+\/]+=*$/) bad++; len[length($0)] = 1 }
          END {
            for (l in len) kinds++
            uneven = "行の長さが揃っていません（2 つの鍵が 1 行につながった可能性）"
            if (bad) print "base64 でない行があります（「Recovery Key 1:」ごと貼った可能性）"
            else if (n != want) print "行数が " n + 0 " です（" want " 行のはず）" (kinds > 1 ? "。" uneven : "")
            else if (kinds > 1) print uneven
            else print "ok"
          }' )
}

# ⑥ の案内。Secret が残っていれば create を出さず、前の環境の版（改行区切り）が有効なら無効化を先に出す。
# 中身が Recovery Key の形でない今の版も無効化を出す（残すと壊れた版が ENABLED のまま残る）。
# 結果は STORE_KEYS_STEPS に入れる（bash 3.2 には mapfile が無い）。
#   build_store_keys_steps <Secret があれば 1> <前の環境の有効な版> [中身が違う今の版]
build_store_keys_steps() {
  local exists="$1" old="$2" bad="${3:-}" v
  STORE_KEYS_STEPS=("⑥ 【ローカル PC】Recovery Key を Secret Manager に保管する（手順 6）:")
  if (( exists )); then
    STORE_KEYS_STEPS+=("    # ${RECOVERY_KEYS_SECRET} は前の環境から残っている（Terraform 管理外）。create は要らない")
  else
    STORE_KEYS_STEPS+=(
      "    gcloud secrets create ${RECOVERY_KEYS_SECRET} \\"
      "      --project=${GCP_PROJECT_ID} --replication-policy=automatic"
    )
  fi
  if [[ -n "$old" ]]; then
    STORE_KEYS_STEPS+=("    # 前の環境の版が有効のまま。今の Vault では使えないので無効にする")
    while IFS= read -r v; do
      [[ -n "$v" ]] && STORE_KEYS_STEPS+=("    gcloud secrets versions disable ${v} --secret=${RECOVERY_KEYS_SECRET} --project=${GCP_PROJECT_ID}")
    done <<<"$old"
  fi
  if [[ -n "$bad" ]]; then
    STORE_KEYS_STEPS+=(
      "    # 版 ${bad} は中身が Recovery Key ${RECOVERY_KEY_SHARES} 個の形ではない。無効にしてから入れ直す"
      "    # 手元に控えが無ければ、無効にする前に中身をクリップボードに取り（画面に出さない）、下の versions add に"
      "    # 貼ってからつながった所で改行し、1 行 1 個にして Ctrl+D。終わったら pbcopy < /dev/null で空にする:"
      "    #   gcloud secrets versions access ${bad} --secret=${RECOVERY_KEYS_SECRET} --project=${GCP_PROJECT_ID} | pbcopy"
      "    gcloud secrets versions disable ${bad} --secret=${RECOVERY_KEYS_SECRET} --project=${GCP_PROJECT_ID}"
    )
  fi
  STORE_KEYS_STEPS+=(
    "    gcloud secrets versions add ${RECOVERY_KEYS_SECRET} \\"
    "      --project=${GCP_PROJECT_ID} --data-file=-"
    "    # 5 つの Recovery Key を 1 行 1 個で貼り付けて Ctrl+D"
  )
}

# ⑥ の案内を STORE_KEYS_STEPS に組む。Secret の有無、前の環境の有効な版、今の最新の版の形を読む。
# 形は初期化済みの経路と初回の経路（中断して流し直すと、貼り間違えた版が残っている）の両方で見る。
# 読めなければ止める。形が違う今の版は STORE_KEYS_BAD に入れる（案内の文面を分けるため）。
prepare_store_keys_steps() {
  local rc=0 old cur newest shape bad=""
  recovery_keys_enabled_versions >/dev/null || rc=$?
  (( rc == 0 || rc == 4 )) || die "Recovery Key の Secret（${RECOVERY_KEYS_SECRET}）を読めませんでした（gcloud の認証と Secret Manager の権限を確認してください）"
  old="$(recovery_keys_versions_era before)" \
    || die "Recovery Key の Secret（${RECOVERY_KEYS_SECRET}）の版を読めませんでした（直前に出たエラーを確認してください。Secret Manager の版か、境目に使う GKE クラスタ・Vault の PD を読めていません）"
  cur="$(recovery_keys_versions_era after)" \
    || die "Recovery Key の Secret（${RECOVERY_KEYS_SECRET}）の版を読めませんでした（直前に出たエラーを確認してください）"
  newest="${cur%%$'\n'*}"
  if [[ -n "$newest" ]]; then
    shape="$(recovery_keys_shape "$newest")" \
      || die "Recovery Key の Secret（${RECOVERY_KEYS_SECRET}）の版 ${newest} を読めませんでした。形は確かめられていません（Secret Manager の権限を確認してください）"
    [[ "$shape" == "ok" ]] || bad="$newest"
  fi
  STORE_KEYS_BAD="$bad"
  build_store_keys_steps "$(( rc == 0 ))" "$old" "$bad"
}

# 取得に失敗したら die する recovery_keys_state。"$(recovery_keys_state_or_die)" || return 1 の形で呼ぶ。
# 呼ばれるのは初期化済みの経路と Enter の後だけ（どちらも ② の後）なので、Vault の PD を必須にする。
recovery_keys_state_or_die() {
  recovery_keys_state require \
    || die "Recovery Key の Secret（${RECOVERY_KEYS_SECRET}）の版を取得できませんでした。保管済みかは判定できていません（直前に出たエラーを確認してください。Secret Manager の版か、境目に使う GKE クラスタ・Vault の PD を読めていません）"
}

# ⑥ の Secret に版が入るまで待ち直す（Recovery Key は二度と表示されないため、⑥ を飛ばして進ませない）。
# die して再実行させると、冒頭の判定で済みに見えて ⑤ を聞かずに抜けるので、ここで待つ。
wait_recovery_keys_stored() {
  local keys newest shape
  while :; do
    keys="$(recovery_keys_state_or_die)" || return 1
    if [[ "$keys" == "stored" ]]; then
      newest="$(recovery_keys_versions_era after require | head -n 1)"
      shape="$(recovery_keys_shape "$newest")" \
        || die "Recovery Key の Secret（${RECOVERY_KEYS_SECRET}）の版 ${newest} を読めませんでした。形は確かめられていません（Secret Manager の権限を確認してください）"
      if [[ "$shape" == "ok" ]]; then
        ok "Recovery Key は版 ${newest} に ${RECOVERY_KEY_SHARES} 個の形で保管されています（値は表示しない）"
        return 0
      fi
      warn "Recovery Key の版 ${newest} の中身が違います: ${shape}"
      warn "無効にしてから ⑥ の versions add を流し直して Enter（貼った中身はこの版に残っている。Vault の作り直しは要らない）。"
      warn "手元に控えが無ければ、無効にする前に中身をクリップボードに取り（画面に出さない）、versions add に貼って 1 行 1 個に直す:"
      warn "  gcloud secrets versions access ${newest} --secret=${RECOVERY_KEYS_SECRET} --project=${GCP_PROJECT_ID} | pbcopy"
      warn "  （貼り終えたら pbcopy < /dev/null でクリップボードを空にする）"
      warn "  gcloud secrets versions disable ${newest} --secret=${RECOVERY_KEYS_SECRET} --project=${GCP_PROJECT_ID}"
    else
      warn "Recovery Key の Secret（${RECOVERY_KEYS_SECRET}）に有効な版がありません。⑥ を流してから Enter"
    fi
    ask '       終わったら Enter: ' >/dev/null || return 1
  done
}

# root token の revoke は token が無いと外から確かめられないので、本人に答えさせる。
# 済みと答えるまで先へ進まない（ここで止めて再実行すると、state では済みに見えて二度と聞かれない）。
confirm_root_token_revoked() {
  local reply
  while :; do
    reply="$(ask '       ⑤ で root token を revoke し、TF_VAR_vault_bootstrap_token / VAULT_TOKEN / TF_HTTP_PASSWORD を unset しましたか（y/N）: ')" || return 1
    [[ "$reply" == [yY] ]] && return 0
    warn "⑤ を流してから y を入力してください（root token が有効なまま残ります）"
  done
}

step_main() {
  local state keys
  local -r next_step="init-vault 完了。put-vault-secrets に進めます"

  # 単独ステップで実行されても PAT 無しの 401 を「未初期化」と取り違えないよう、自分で見る。
  # GITLAB_USERNAME は案内の export にそのまま入る（空のまま貼ると backend の認証が通らない）。
  require_env TF_HTTP_PASSWORD GITLAB_USERNAME

  # state と版の読み取りは --dry-run でも実際に流す（どちらの分岐へ進むかを確かめるため）。
  state="$(k8s_state_list)" || return 1
  if vault_auth_applied "$state"; then
    # ④ まで済んでいても ⑥ が抜けている・貼り間違えていることがある。前の環境の版は数えない。
    keys="$(recovery_keys_state_or_die)" || return 1
    if [[ "$keys" == "stored" ]]; then
      local newest shape
      newest="$(recovery_keys_versions_era after require | head -n 1)"
      shape="$(recovery_keys_shape "$newest")" \
        || die "Recovery Key の Secret（${RECOVERY_KEYS_SECRET}）の版 ${newest} を読めませんでした。形は確かめられていません（Secret Manager の権限を確認してください）"
      if [[ "$shape" == "ok" ]]; then
        ok "Vault は初期化済み（GCP auth method が ${TF_STATE_K8S} にあり、Recovery Key も版 ${newest} に保管済み）。案内しない"
        log "Vault のデータを失った・作り直したときは vault.md の「この手順が要るとき」を見て手で流す"
        ok "$next_step"
        return 0
      fi
      warn "Recovery Key の版 ${newest} の中身が違います: ${shape}"
    fi

    prepare_store_keys_steps
    # 形が違うだけなら貼った中身はその版に残っている。「控えが無ければ作り直す」は版が無いときだけ
    # （作り直しは Vault のデータを捨てる）。
    local -a why_lines
    if [[ -n "$STORE_KEYS_BAD" ]]; then
      why_lines=(
        "Vault は初期化済み（GCP auth method が ${TF_STATE_K8S} にある）だが、${RECOVERY_KEYS_SECRET} の"
        "版 ${STORE_KEYS_BAD} の中身が Recovery Key ${RECOVERY_KEY_SHARES} 個の形ではない（貼り間違い）。"
        "貼った中身はその版に残っているので、Vault の作り直しは要らない。⑥ で 1 行 1 個に直して入れ直す。"
      )
    else
      why_lines=(
        "Vault は初期化済み（GCP auth method が ${TF_STATE_K8S} にある）だが、${RECOVERY_KEYS_SECRET} に"
        "今の Vault の PD より後に入った有効な版が無い。vault.md 手順 6 が抜けている。"
        "手元に控えが無ければ Recovery Key は取り戻せないので、"
        "vault.md の「この手順が要るとき」を見て Vault を作り直す。"
      )
    fi
    pause_for_human "【ローカル PC】Recovery Key を Secret Manager に保管する" \
      "${why_lines[@]}" \
      "" \
      "${STORE_KEYS_STEPS[@]}" \
      "" \
      "⑤ 【ローカル PC】root token の revoke（vault.md 手順 4〜5）が済んでいなければ、ここで流す。" \
      "" \
      "終わったら Enter。${RECOVERY_KEYS_SECRET} に版が入ったかをこのスクリプトが確かめ、⑤ を済ませたかを聞く。"
    if (( DRY_RUN )); then
      printf '\033[0;90m[ DRY ]\033[0m Secret の版の確認を飛ばす\n'
      return 0
    fi
    wait_recovery_keys_stored || return 1
    # ⑥ が抜けた環境は ⑤ も抜けていることが多い。ここで聞かないと、どの経路でも聞かれない。
    confirm_root_token_revoked || return 1
    hr
    ok "$next_step"
    return 0
  fi

  local -r state_base="${GITLAB_API_URL}/projects/${GITLAB_PROJECT_ID}/terraform/state"

  prepare_store_keys_steps

  pause_for_human "【ローカル PC・端末 3 つ】Vault を初期化し、root token で k8s 層を apply する" \
    "手順の正本: docs/gcp/setup/test/vault.md 手順 1〜6（ここに並べるのは初回分）。" \
    "このスクリプトとは別の端末で、社内ネットワークから実行する。root token と Recovery Key を" \
    "このスクリプトの出力に混ぜないため。" \
    "" \
    "① 【ローカル PC・端末 A】k8s 層の backend と infra state の参照を環境変数で渡す（リポジトリの root から）:" \
    "    cd terraform/environments/gcp/${GCP_ENVIRONMENT}/kubernetes" \
    "    export TF_HTTP_ADDRESS=${state_base}/${TF_STATE_K8S}" \
    "    export TF_HTTP_LOCK_ADDRESS=\"\$TF_HTTP_ADDRESS/lock\"" \
    "    export TF_HTTP_UNLOCK_ADDRESS=\"\$TF_HTTP_ADDRESS/lock\"" \
    "    export TF_HTTP_LOCK_METHOD=POST TF_HTTP_UNLOCK_METHOD=DELETE TF_HTTP_RETRY_WAIT_MIN=5" \
    "    export TF_HTTP_USERNAME=${GITLAB_USERNAME}" \
    "    printf 'GitLab PAT (api): '; read -rs TF_HTTP_PASSWORD; echo; export TF_HTTP_PASSWORD" \
    "    export TF_VAR_tf_state_address=${state_base}/${TF_STATE_INFRA}" \
    "    # TF_VAR_tf_state_password は渡さない（渡すと PAT が k8s 層の state に平文で残る。README）" \
    "    gcloud container clusters get-credentials my-infra-${GCP_ENVIRONMENT}-cluster \\" \
    "      --region=${GCP_REGION} --project=${GCP_PROJECT_ID}" \
    "    terraform init -input=false -reconfigure" \
    "" \
    "② 【端末 A】Vault の Pod だけを立てる（手順 1）。先に Kyverno・Kong Operator・ESO を作るので数分かかる。" \
    "   Vault の StatefulSet は updateStrategy が OnDelete で Helm が Ready を待たないため、Pod を作った時点で終わる:" \
    "    terraform apply -target=module.kubernetes_vault.helm_release.this" \
    "" \
    "③ 【ローカル PC・端末 B と C】② が終わってから、別の端末 B で port-forward を張り、さらに別の端末 C で初期化する（手順 2）。それまでは namespace vault が無く、" \
    "   port-forward は NotFound で落ちる。vault-0 が Running になるまで port-forward も落ちるので、そのときは少し待つ:" \
    "    kubectl port-forward -n vault svc/vault 8200:8200      # 端末 B（張ったままにする）" \
    "    # 以下は端末 C で" \
    "    export VAULT_ADDR=http://localhost:8200" \
    "    vault status       # Initialized が true なら init しない（init は 1 回しかできない）" \
    "    vault operator init" \
    "    → Recovery Key 5 個と Initial Root Token は二度と表示されない。⑥まで手元に控える" \
    "" \
    "④ 【端末 A】root token で全体を apply する（手順 3）。①で cd と export をした端末 A（kubernetes ディレクトリ）で流す。" \
    "   別の端末だと TF_HTTP_* が無く、リポジトリ直下なら No configuration files で落ちる。③の port-forward は張ったまま:" \
    "    printf 'root token: '; read -rs TF_VAR_vault_bootstrap_token; echo; export TF_VAR_vault_bootstrap_token" \
    "    terraform apply -var kong_wildcard_record_enabled=false -var vault_consumers_enabled=false" \
    "    → 2 つの -var は Kong 未適用と Vault が空の間だけ外すもの。apply-kubernetes-ci の素の apply で戻る" \
    "" \
    "⑤ 【端末 C】④ の Apply complete! を見てから、audit log を有効にし root token を revoke する（手順 4〜5。③で VAULT_ADDR を export した端末 C で）。" \
    "   先に revoke すると ④ が通らない:" \
    "    printf 'root token: '; read -rs VAULT_TOKEN; echo; export VAULT_TOKEN" \
    "    vault audit enable file file_path=/vault/data/audit.log" \
    "    vault token revoke -self" \
    "    unset VAULT_TOKEN" \
    "    # 端末 A でも: unset TF_VAR_vault_bootstrap_token TF_HTTP_PASSWORD" \
    "" \
    "${STORE_KEYS_STEPS[@]}" \
    "" \
    "終わったら Enter。GCP auth method が ${TF_STATE_K8S} に入ったか、Recovery Key の Secret に版があるかを" \
    "このスクリプトが確かめ、⑤ を済ませたかを聞く。"

  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m state での確認を飛ばす\n'
    return 0
  fi

  # 確かめに通らなければ待ち直す（die して再実行させると、途中まで済んだ state で判定が変わる）。
  while :; do
    state="$(k8s_state_list)" || return 1
    vault_auth_applied "$state" && break
    warn "GCP auth method（module.gcp_vault_auth）が ${TF_STATE_K8S} にありません。④の apply が終わっていないか、-target のまま止まっています（vault.md 手順 3）。④を終えてから Enter"
    ask '       終わったら Enter: ' >/dev/null || return 1
  done
  wait_recovery_keys_stored || return 1
  confirm_root_token_revoked || return 1

  hr
  ok "$next_step"
}
