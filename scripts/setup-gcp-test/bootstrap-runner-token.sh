#!/bin/bash
#
# GitLab Runner のトークンを Secret Manager に登録する。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。

# 対象は primary（config.sh の RUNNER_TOKEN_SECRET_ID）と、tfvars の
# gitlab_runner.extra_runners に列挙した相乗り Runner の全部。置き場（Secret）に有効な version が
# 無い Runner だけ、GitLab API で Runner を作って token を Secret に格納する。
#
# Secret コンテナだけを先に作り、本 apply の前にトークンを入れておく。
# こうすると Runner VM は初回起動でトークンを拾えるため、VM の再起動が要らない。
#
# modules/gcp/gitlab-runner のコメントは「apply → 登録 → 再起動」を手順としているが、
# AWS 版の setup スクリプト phase0 は KMS だけを -target で先に作ってから SSM に put しており、
# 再起動を挟んでいない。GCP でも同じ形にできる。
readonly SECRET_TARGET="module.gitlab_runner.google_secret_manager_secret.runner_token"
# 相乗り分は for_each のリソース。インスタンスを指さずリソース全体を指すと全要素が対象になる。
readonly SECRET_TARGET_EXTRA="module.gitlab_runner.google_secret_manager_secret.extra_runner_token"

# 置き場の登録状態。0 = 有効な version がある / 1 = 無い（Secret コンテナが無い場合を含む）/
# 2 = 読めない。AWS の ssm_token_registered と同じ 3 値。
# 「読めない」を「無い」に混ぜると、認証切れのまま Runner を作り始め、格納で落ちて巻き戻す。
# コンテナの有無は secrets list で見る（versions list は「コンテナが無い」と「読めない」を
# どちらも非 0 で返し、区別するにはエラー文言を読むしかない）。
# --dry-run で認証が無いときは読めないので、未登録として進める（流れを見せるのが目的）。
secret_token_state() {
  local names versions
  # value(name) は表示で名前だけに縮む（生の値は projects/<番号>/secrets/<名前>。実測）。
  # basename() でどちらの形でも名前だけにし、--filter の部分一致を完全一致で絞る。
  # 一覧が空だと gcloud は「filter keys were not present」の WARNING を stderr に出す（更地で必ず出る）。
  # 警告だけを止め、エラーは残す（--verbosity=error）。
  if ! names="$(gcloud secrets list --project="$GCP_PROJECT_ID" --filter="name:$1" --format="value(name.basename())" --verbosity=error)"; then
    (( DRY_RUN )) && return 1
    err "Secret Manager を読めませんでした（gcloud の認証を確認してください）: $1"
    return 2
  fi
  grep -qxF -- "$1" <<<"$names" || return 1
  if ! versions="$(gcloud secrets versions list "$1" --project="$GCP_PROJECT_ID" \
    --filter="state=ENABLED" --format="value(name)")"; then
    (( DRY_RUN )) && return 1
    err "Secret ${1} の version を読めませんでした（gcloud の認証を確認してください）"
    return 2
  fi
  [[ -n "$versions" ]]
}

# 有効な version があるか（格納の後の待ちに使う。読めないも「まだ無い」として待つ）。
# wait_until に渡すため関数にしている（bash -c だと shellcheck が中を見られない）。
secret_has_enabled_version() { secret_token_state "$1" 2>/dev/null; }

# Secret コンテナ自体が存在するか。同じく終了コードで判定するため probe を通さない。
secret_exists() {
  gcloud secrets describe "$1" --project="$GCP_PROJECT_ID" --format="value(name)" >/dev/null 2>&1
}

# 手動モード: GitLab の UI で人が Runner を作り、token を貼って Secret に格納する。
# どのプロジェクトの画面で作るかと description・タグは、検査が「対応する Runner」を選ぶ条件と
# 同じ値を案内する（違えて作ると、検査は前の Runner を対応する Runner と見なし続ける）。
register_runner_token_manually() {
  local store="$1" project="$2" label tags
  # 案内するタグは verify-runner が照合する値と同じ出どころ（config.sh）から作る。
  tags="$(printf '%s, ' "${RUNNER_TAGS[@]}")"
  if (( DRY_RUN )); then
    label="ID ${project}"
  else
    label="$(glr_project_label "$project")"
  fi
  pause_for_human "【GitLab の画面】GitLab Runner の作成（置き場: ${store}）" \
    "GitLab プロジェクト: ${label}" \
    "  Settings > CI/CD > Runners > New project runner" \
    "  Tags: ${tags%, }" \
    "  Description: ${RUNNER_DESCRIPTION}" \
    "  （glrt- トークンでは後から変更できない。タグは全部入れること）" \
    "  Run untagged jobs: OFF" \
    "表示された glrt- トークンをコピーする（一度しか表示されない）"

  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m glrt- トークンを受け取り Secret Manager に登録する（%s）\n' "$store"
    return 0
  fi

  local token
  token="$(ask '       glrt- トークンを貼り付けて Enter: ' silent)"
  [[ -n "$token" ]] || die "トークンが空です"
  [[ "$token" == glrt-* ]] || die "トークンが glrt- で始まっていません。貼り付けを確認してください"

  # --data-file=- で標準入力から渡す。引数にすると ps とシェル履歴に残る。
  # 末尾に改行を入れない（登録された値がそのまま Runner の登録トークンになる）。
  printf '%s' "$token" | gcloud secrets versions add "$store" \
    --data-file=- --project="$GCP_PROJECT_ID" >/dev/null || die "Secret への登録に失敗しました"
  unset token
}

# 1 本の Runner の token を置き場に入れる。
register_runner_token() {
  local store="$1" project="$2"

  if [[ "$RUNNER_TOKEN_MODE" == "manual" ]]; then
    register_runner_token_manually "$store" "$project" || return 1
  else
    # 作成 → 格納 → 失敗時の削除は 1 つの python3 プロセスで完結し、token はその外に出ない。
    # 格納コマンドは標準入力から token を読む（引数にすると ps とシェル履歴に残る）。
    glr_create_runner "$project" "$(runner_tags_csv)" "$RUNNER_DESCRIPTION" "$store" \
      -- gcloud secrets versions add "$store" --data-file=- --project="$GCP_PROJECT_ID" || return 1
  fi

  wait_until "Runner トークンの登録（${store}）" 60 5 secret_has_enabled_version "$store" || return 1
}

step_main() {
  gcp_glr_init

  # 対象の一覧は tfvars が真実源（primary の Secret 名は config.sh）。
  # Secret 名は config.sh の RUNNER_TOKEN_SECRET_ID。モジュールの
  # local.derived_runner_token_secret_id と同じ規約（環境名由来）で、両者の一致は
  # spec の「名前の真実源」の節が照合する。GCP_PROJECT_ID から組み立ててはいけない。既定値では
  # たまたま一致するだけで、別プロジェクトを指したときに黙ってずれる（ずれた名前に
  # 古い Secret が残っていると「登録済み」と誤判定し、Terraform が作った本物は
  # 空のまま Runner が登録できない）。
  local targets
  targets="$(gcp_runner_targets tsv)" || return 1

  # 登録済みの置き場は触らない。AWS の phase0_runner_token と同じ冪等性。
  local -a pending_stores=() pending_projects=()
  local store project rc
  while IFS=$'\t' read -r store project _ _; do
    rc=0
    secret_token_state "$store" || rc=$?
    case "$rc" in
      0) ok "Runner トークンは登録済み: ${store}" ;;
      1) pending_stores+=("$store"); pending_projects+=("$project") ;;
      *) return 1 ;;  # 読めない。理由は出済み。未登録として Runner を作り始めない
    esac
  done <<<"$targets"

  if (( ${#pending_stores[@]} == 0 )); then
    ok "全 Runner のトークンは登録済み。再登録しない"
    ok "bootstrap-runner-token 完了。bootstrap-alert-token に進めます"
    return 0
  fi
  log "トークンが未登録の置き場: ${pending_stores[*]}"

  # ------------------------------------------------ Secret コンテナ
  local missing_container=0
  for store in "${pending_stores[@]}"; do
    secret_exists "$store" || missing_container=1
  done

  if (( missing_container == 0 )); then
    ok "Secret コンテナは作成済み"
  else
    # -target は通常運用の依存関係を壊し得るため限定的に使う。ここでは直後の
    # apply-infra が full apply を行うので収束は担保される（-target で作った分も
    # 含めて plan が No changes になることを apply-infra で確認できる）。
    log "Secret コンテナだけを先に作ります（トークンを本 apply の前に入れるため）"
    tf_http_env "$TF_STATE_INFRA"

    # -target でも API 有効化の反映は先に済ませる。-target は依存の
    # google_project_service を巻き込むため、有効化した直後に同じ API を使う形になり
    # SERVICE_DISABLED で落ちる（IAP で実際に踏んだのと同じ経路）。
    ensure_apis_enabled "$TF_INFRA_DIR" || return 1

    # -reconfigure は apply-infra と揃える。保存済みの backend 設定（-backend-config 付きで
    # init した名残）を捨てて、TF_HTTP_* の向き先に戻すために置いている。
    # 「別の state 名で init 済みなら止まる」ではない。空の backend ブロック +
    # 環境変数という本リポジトリの形では変更検知が働かず、state 名を変えても
    # 黙って新しい address を掴む（v1.14.8 で実測。bootstrap-global.sh の注記も参照）。
    run terraform -chdir="$TF_INFRA_DIR" init -input=false -reconfigure || return 1

    # tf_plan_and_apply を通さない唯一の apply。destroy ゲートを掛けないのは、
    # 対象が Secret コンテナ（primary 1 本と相乗り分）と、その依存である
    # google_project_service だけに限られるため（-target は depends_on の先を巻き込む）。
    # 後者は disable_on_destroy = false なので、required_apis から API を1つ外して
    # destroy が出ても state からエントリが消えるだけで API は有効なまま残る。
    # 「-target で絞れば destroy ゲートは要らない」という一般則ではなく、
    # 巻き込む先まで見た上での判断。
    #
    # -auto-approve を付けるのは、-input=false が承認プロンプトを消さないため。
    # 端末からだと yes を聞かれ、all を stdin リダイレクト付きで回すと
    # `error asking for approval: EOF` で落ちる。他の apply は保存済み plan を
    # 渡すため承認が不要で、ここだけ停止点が増えるのを避ける。
    retry_transient "secret container" 3 \
      tf_as "$CI_APPLY_SA" -chdir="$TF_INFRA_DIR" apply -input=false -auto-approve \
      -target="$SECRET_TARGET" -target="$SECRET_TARGET_EXTRA" || return 1
  fi

  # ------------------------------------------------ Runner の作成とトークンの格納
  # Runner を 1 本も作る前に、PAT のスコープと全プロジェクトでの権限を見て、足りないものを
  # 全部列挙して止まる。途中まで作ってから 403 で止まると、足りないプロジェクトが
  # 1 回に 1 つずつしか分からず、作った Runner も残る。手動モードでも見る: 作った後の
  # verify-runner が同じ PAT・同じ権限で GitLab を読むので、ここで通らなければ人が UI で作っても通らない。
  glr_check_access "${pending_projects[@]}" || return 1

  local i
  for (( i = 0; i < ${#pending_stores[@]}; i++ )); do
    register_runner_token "${pending_stores[i]}" "${pending_projects[i]}" || return 1
  done

  hr
  ok "bootstrap-runner-token 完了。infra の本 apply で Runner VM が初回起動から登録されます"
}
