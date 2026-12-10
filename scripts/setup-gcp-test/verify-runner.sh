#!/bin/bash
#
# GitLab Runner が実際にジョブを取れる状態になったか確認する。
# オーケストレータがサブシェル内で source し step_main を呼ぶ。

# terraform apply が成功しても Runner は死んでいることがある。startup-script は
# apply の完了後に VM 上で走るため、その失敗は terraform に一切出ない。
# apt のバージョン解決が失敗して Runner が `Never contacted` のまま
# 放置され、GitLab の画面を見るまで誰も気づかなかった。
#
# 判定は「GitLab 側が online と言っているか」だけでは足りない。次を、primary と
# tfvars の gitlab_runner.extra_runners の全プロジェクトについて、プロジェクトごとに見る
# （判定の中身は scripts/lib/gitlab-runner.sh）。
#   置き場の token に対応する Runner（同じプロジェクト・description・タグの最大 id）に、
#   今の VM の作成時刻以降にできた online の manager がある。
# 「どれか 1 本が online」では、相乗りの Runner が復活していなくても成功してしまう。
# `online` は「2 時間以内に接触」なので、作り直した直後は前の VM の Runner でも online のまま
# 残る。`contacted_at` はジョブの来ない Runner では健全でも数十分進まない（実測）ので使わない。
# 待ちの上限と間隔。環境変数で縮められるのは spec が失敗系を数秒で回すためで、通常は変えない。
readonly RUNNER_WAIT_TIMEOUT="${RUNNER_WAIT_TIMEOUT:-600}"
readonly RUNNER_WAIT_INTERVAL="${RUNNER_WAIT_INTERVAL:-20}"

# Runner VM の名前は modules/gcp/gitlab-runner の local.instance_name と同じ規約。
runner_instance_name() { printf 'my-infra-%s-gitlab-runner\n' "$GCP_ENVIRONMENT"; }

# Runner VM の「状態<TAB>作成時刻<TAB>最後に起動した時刻」。
# creationTimestamp は VM を作り直したときだけ変わる。lastStartTimestamp は停止・起動のたびに
# 変わる（夜間停止で毎日）。manager は停止・起動では作り直されないので、検査の基準には
# 前者を使い、後者は「置き場への書き込みが起動より後か」を見るのにだけ使う。
runner_vm_info() {
  gcloud compute instances describe "$(runner_instance_name)" --zone="$1" \
    --project="$GCP_PROJECT_ID" --format='value(status,creationTimestamp,lastStartTimestamp)'
}

# 置き場（Secret）の最新の有効な version の書き込み時刻。stderr は潰さない
# （認証切れを「version が無い」と取り違えない）。value(createTime) は表示でオフセットを落とし
# （T02:15:53。実測）、時刻の比較が受け付けないので、UTC の Z 付きで出させる。
secret_latest_version_time() {
  gcloud secrets versions list "$1" --project="$GCP_PROJECT_ID" \
    --filter="state=ENABLED" --sort-by="~createTime" --limit=1 \
    --format="value(createTime.date(tz=UTC,format='%Y-%m-%dT%H:%M:%S%Ez'))"
}

# VM が最後に起動した時刻より後に token が入った置き場を列挙する（名前を 1 行ずつ。1 つでもあれば 1）。
#   stores_written_after_last_start <最後に起動した時刻> <targets の tsv>
# startup-script は起動のたびに token を読んで登録するので、最後の起動より後に入った token は
# まだ誰も読んでいない。待っても登録されないので、呼び出し側が案内して止まる。
#
# 戻り値: 0 = 無い / 1 = ある / 2 = 読めない。"$( )" で受けるので die（exit 1）を使わない。
# 使うと「読めなかった」が「ある」（1）と区別できず、認証切れが反映の案内に化ける。
stores_written_after_last_start() {
  local last_start="$1" targets="$2" store written_at
  local -a written=()
  while IFS=$'\t' read -r store _ _ _; do
    written_at="$(secret_latest_version_time "$store")" \
      || { err "置き場 ${store} の version を読めませんでした（理由は直前の gcloud の出力）。Secret が無いなら apply-infra を先に流してください。認証切れなら gcloud auth を確認してください"; return 2; }
    [[ -n "$written_at" ]] \
      || { err "置き場 ${store} に有効な version がありません。先に bootstrap-runner-token を流してください"; return 2; }
    written+=("${store}=${written_at}")
  done <<<"$targets"
  glr_stores_newer_than "$last_start" "${written[@]}"
}

# Runner VM の状態と時刻を読み、RUNNER_VM_CREATED / RUNNER_VM_LAST_START に置く。
# VM が無い・止まっているときは待たずに止まる（戻り値 1）。作成時刻を読めないまま 600 秒待って
# 「登録されていない」と出すと、原因（VM が無い・止まっている）を取り違える。
runner_vm_read() {
  local zone="$1" info status
  if ! info="$(runner_vm_info "$zone" 2>/dev/null)"; then
    err "Runner VM（$(runner_instance_name)）を読めませんでした。理由:"
    # 診断のためだけの再実行。probe は stderr を捨てるので使わない（理由が空になる）。
    runner_vm_info "$zone" 2>&1 | tail -3 >&2 || true
    err "VM が無いなら apply-infra を先に流してください。認証切れなら gcloud auth を確認してください"
    return 1
  fi
  IFS=$'\t' read -r status RUNNER_VM_CREATED RUNNER_VM_LAST_START <<<"$info"
  if [[ "$status" != "RUNNING" ]]; then
    err "Runner VM は ${status:-状態不明} です（夜間停止中を含む）。待たずに止まります"
    err "起動してから流し直してください: gcloud compute instances start $(runner_instance_name) --zone=${zone} --project=${GCP_PROJECT_ID}"
    return 1
  fi
  [[ -n "$RUNNER_VM_CREATED" ]] || die "Runner VM の creationTimestamp を読めませんでした（応答: ${info}）"
  [[ -n "$RUNNER_VM_LAST_START" ]] || die "Runner VM の lastStartTimestamp を読めませんでした（応答: ${info}）"
}

# 反映の案内（停止・起動）の後に VM を読み直し、全置き場の token より後に起動したかを見る。
#   runner_vm_restarted <ゾーン> <targets の tsv>
# 停止だけして起動を忘れた・停止・起動せずに進んだときに、600 秒待ってから「登録されていない」と
# 出さず、その場で止まる（戻り値 1）。
runner_vm_restarted() {
  local zone="$1" targets="$2" rc=0
  runner_vm_read "$zone" || return 1
  stores_written_after_last_start "$RUNNER_VM_LAST_START" "$targets" >/dev/null || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) err "VM の最終起動（${RUNNER_VM_LAST_START}）がまだ token の書き込みより前です。停止・起動してから流し直してください"
       return 1 ;;
    *) return 1 ;;
  esac
}

# 落ちた時に原因を出す。startup-script は失敗理由と直し方をログに書いている。
# どのプロジェクトが欠けているかは glr_verify_wait がこの前に出している。
#   dump_runner_diagnosis <ゾーン>   ゾーンは step_main が tfvars から読んだ値
dump_runner_diagnosis() {
  local zone="$1" instance
  instance="$(runner_instance_name)"

  err "Runner が online になりませんでした。VM 上のログを確認します"
  hr
  # ゾーンは tfvars が真実源（step_main が読んで渡す）。config.sh に写すと、tfvars を変えたときに
  # --zone が実体を指さなくなり、probe が終了コードを潰すのでログが黙って空になる。
  # 該当行が 1 行も無いと grep が 1 を返し、pipefail と set -e でここで落ちて後ろの案内が消える。
  # 取れなければ「取れなかった」と言う（空のまま終わらない。AWS の dump_runner_diagnosis と同じ）。
  # guest agent の Cloud Logging への書き込み失敗（VM の SA に logging 権限が無い）は 1 行が数 KB あり、
  # 起動スクリプトの行を 20 行の窓から押し出すので除く（実測）。
  local lines
  lines="$(probe gcloud compute instances get-serial-port-output "$instance" \
    --zone="$zone" --project="$GCP_PROJECT_ID" \
    | grep -aiE 'ERROR:|WARN:|Registering runner|gitlab-runner-helper-images all' \
    | grep -av 'Cloud Logging Client Error' \
    | tail -20 || true)"
  if [[ -n "$lines" ]]; then
    printf '%s\n' "$lines" >&2
  else
    err "シリアルポートのログから起動スクリプトの行を取得できませんでした（起動直後はまだ記録されていないことがあります）"
  fi
  hr
  err "上に ERROR / WARN が出ていれば、そのメッセージに直し方が書いてあります"
  err "何も出ていない場合は startup-script がまだ走っている可能性があります（初回は 539MB の取得に数分かかります）"
  hr
  err "Runner のタグを確認してください（必要: ${RUNNER_TAGS[*]}）"
  err "タグは glrt- トークンでは変更できません。片方だけなら Runner を作り直すこと"
  err "再実行: ./setup-gcp-test.sh verify-runner"
}

# glr_verify_wait に渡す版の報告関数。ピンは step_main が PINNED_RUNNER_VERSION に置く。
report_pinned_version() { glr_report_version_match "$1" "$PINNED_RUNNER_VERSION"; }

step_main() {
  gcp_glr_init

  # 対象の一覧・ゾーン・版のピンは、どれも tfvars を terraform console で 1 回だけ読んだ値から取る
  # （同じファイルを別の読み方で読むと、書き方によって結果が食い違う）。読めなければ止まる。
  # 版のピンを probe で潰すと pinned が空になり、照合そのものが黙って消える。
  local config targets_json targets_tsv zone
  config="$(gcp_runner_config)" || return 1
  targets_json="$(gcp_runner_targets json "$config")" || return 1
  targets_tsv="$(gcp_runner_targets tsv "$config")" || return 1
  zone="$(gcp_runner_config_value "$config" zone)" || return 1
  PINNED_RUNNER_VERSION="$(gcp_runner_config_value "$config" gitlab_runner_version)" || return 1

  # ------------------------------------------------ Runner VM の状態と時刻
  local created last_start
  runner_vm_read "$zone" || return 1
  created="$RUNNER_VM_CREATED"
  last_start="$RUNNER_VM_LAST_START"

  # ------------------------------------------------ 置き場の書き込みが VM の最終起動より新しいか
  # startup-script は起動のたびに走って token を読む。最後の起動より後に token が入った置き場が
  # あれば、その Runner はまだ登録されていない。待っても登録されないので、案内して止まる。
  # 自動では停止・起動しない（primary の実行中ジョブを落とすため）。
  # 初回構築・再構築では token を入れた後に VM ができる（または起動する）ので止まらない。
  local newer rc=0
  newer="$(stores_written_after_last_start "$last_start" "$targets_tsv")" || rc=$?
  case "$rc" in
    0) ;;
    1)
      pause_for_human "【ローカル PC】Runner VM に新しい token を反映する" \
        "VM が最後に起動した（${last_start}）より後に token が入った置き場があります:" \
        "  - ${newer//$'\n'/, }" \
        "startup-script は起動のたびに token を読んで登録するので、VM を停止・起動してください:" \
        "  gcloud compute instances stop  $(runner_instance_name) --zone=${zone} --project=${GCP_PROJECT_ID}" \
        "  gcloud compute instances start $(runner_instance_name) --zone=${zone} --project=${GCP_PROJECT_ID}" \
        "同じ VM に前の Runner の token が残っている場合、前の Runner は GitLab から削除した後の次の起動で" \
        "config.toml から消えます（それまでは新旧 2 本が動き、limit が 2 本分効きます）"
      (( DRY_RUN )) || runner_vm_restarted "$zone" "$targets_tsv" || return 1
      ;;
    *) return 1 ;;
  esac

  # ------------------------------------------------ プロジェクトごとの検査
  # 検査の対象一覧を渡す一時ファイル。EXIT トラップは step_main を抜けた後（サブシェルの終了時）に
  # 走るので、local 変数を参照すると unbound variable で落ちて、成功した検査の終了コードが 1 になる。
  RUNNER_SPEC_FILE="$(mktemp)"
  trap 'rm -f -- "$RUNNER_SPEC_FILE"' EXIT
  printf '%s' "$targets_json" > "$RUNNER_SPEC_FILE"

  log "全プロジェクトで Runner が登録されて online になるのを待ちます（初回は Runner の取得に数分かかります）"
  rc=0
  glr_verify_wait "$RUNNER_SPEC_FILE" "$created" "$RUNNER_WAIT_TIMEOUT" "$RUNNER_WAIT_INTERVAL" report_pinned_version || rc=$?
  case "$rc" in
    0) ;;
    1) dump_runner_diagnosis "$zone"; return 1 ;;
    *) return 1 ;; # 待っても直らない（時刻を解けない・PAT の権限不足等）。理由は出済み
  esac

  hr
  ok "verify-runner 完了。CI の GCP ジョブが流れる状態です"
}
