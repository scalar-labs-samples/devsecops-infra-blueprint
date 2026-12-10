#!/bin/bash
#
# GitLab Runner の作成・格納・検査。AWS 版の setup スクリプト（AWS）と setup-gcp-test.sh（GCP）が source する。
# 設計: docs/gcp/design/ci.md（Runner）。
#
# GitLab API を叩く処理と時刻の比較はクラウドに依らないので、ここに 1 本だけ置く。
# クラウドごとに違うもの（token の置き場・登録済みの判定・インスタンスの時刻・反映の操作）は
# 呼び出し側のスクリプトに書く。実体は同じディレクトリの gitlab_runner.py。
#
# 呼び出し側が用意するもの:
#   関数 log / ok / warn / err / die    出力と中断（両スクリプトとも同名で持っている）
#   変数 GLR_API_URL                    GitLab API のベース URL（例 https://gitlab.com/api/v4）
#   変数 GLR_PAT                        GitLab の PAT（api スコープ）。環境変数の名前はここで決めない
#                                       （AWS: GITLAB_ACCESS_TOKEN / GCP: TF_HTTP_PASSWORD）。
#                                       export しない。python3 の 1 回の起動にだけ環境変数で渡す。
#
# Runner の認証 token（glrt-）はこのライブラリの関数の戻り値にも標準出力にも出ない。
# 「作成 → 格納コマンドの標準入力 → 失敗時の削除」は python3 の 1 プロセスの中で完結する。
# 単体では実行しない。

GLR_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly GLR_LIB_DIR

# GitLab を叩く python3。PAT は環境変数でこの 1 回の起動にだけ渡す（ps の引数に出ない）。
glr_py() {
  [[ -n "${GLR_API_URL:-}" ]] || die "GLR_API_URL が未設定です（gitlab-runner.sh を使う側が設定する）"
  [[ -n "${GLR_PAT:-}" ]] || die "GLR_PAT が未設定です（gitlab-runner.sh を使う側が PAT を渡す）"
  GITLAB_API_URL="$GLR_API_URL" GITLAB_API_TOKEN="$GLR_PAT" python3 "${GLR_LIB_DIR}/gitlab_runner.py" "$@"
}

# GitLab を叩かない python3（tfvars の読み取りと時刻の比較）。PAT を渡さない。
glr_py_offline() {
  python3 "${GLR_LIB_DIR}/gitlab_runner.py" "$@"
}

# 環境ルートの var.gitlab_runner を JSON で標準出力に出す。<dir> は infra 層（variables.tf と
# terraform.tfvars がある場所）。HCL の解釈は Terraform 自身にさせ、tfvars を awk で読まない。
# 読めなければ 0 件として続けずに止める（primary だけ登録して緑になる、元の不具合と同じ形になるため）。
glr_read_config() {
  glr_py_offline read-config --dir "$1"
}

# 対象 Runner の一覧（primary + extra_runners）を作る。
#   glr_targets <tsv|json> <config JSON> <primary のプロジェクト ID> <description> <タグ（カンマ区切り）> \
#     (--primary-store <名前> | --primary-store-key <config のキー>)
# tsv は「置き場<TAB>プロジェクト ID<TAB>description<TAB>タグ」を 1 行 1 Runner で、primary が先頭。
glr_targets() {
  local fmt="$1" config="$2" project="$3" desc="$4" tags="$5"
  shift 5
  printf '%s' "$config" | glr_py_offline targets --format "$fmt" \
    --primary-project "$project" --description "$desc" --tags "$tags" "$@"
}

# Runner を作る前の事前検査。PAT のスコープと、全プロジェクトでの Maintainer 以上を確かめ、
# 足りないものを全部列挙して非 0 で止まる。
#   glr_check_access <プロジェクト ID>...
glr_check_access() {
  local ids
  ids="$(IFS=,; printf '%s' "$*")"
  if (( ${DRY_RUN:-0} )); then
    printf '\033[0;90m[ DRY ]\033[0m PAT のスコープとプロジェクトの権限を確認する（project=%s）\n' "$ids"
    return 0
  fi
  glr_py access --projects "$ids"
}

# プロジェクトの表示名（パス + ID）。手動モードで「どのプロジェクトの画面で作るか」を案内するのに使う。
# パスを引けなくても ID だけは出す（案内のために止まらない）。
glr_project_label() {
  glr_py project-label --project "$1"
}

# Runner を GitLab に作り、token を格納コマンドの標準入力にだけ渡す。格納に失敗したら
# Runner を削除してから非 0 で止まる。
#   glr_create_runner <プロジェクト ID> <タグ> <description> <置き場の名前> [オプション...] -- <格納コマンド...>
# オプション:
#   --store-json-field <キー> --store-json-base <JSON>
#     渡す内容を JSON にして、指定のキーに token を入れる（aws ssm put-parameter --cli-input-json 用）。
#   --store-via-file
#     標準入力でなく権限 600 の一時ファイルで渡す。格納コマンドの引数の @@FILE@@ が file://<パス> になる。
#     標準入力を読めないコマンド向け: aws ssm put-parameter --cli-input-json file:///dev/stdin は、
#     正しい JSON でも "Invalid JSON received" になる（AWS CLI v2.31 / macOS で実測）。
#     引数に載るのはパスだけで token は載らない。一時ファイルは成否に関わらず消える。
glr_create_runner() {
  local project="$1" tags="$2" desc="$3" store="$4"
  shift 4
  if (( ${DRY_RUN:-0} )); then
    printf '\033[0;90m[ DRY ]\033[0m GitLab に Runner を作成して格納する（project=%s store=%s）\n' "$project" "$store"
    return 0
  fi
  glr_py create --project "$project" --tags "$tags" --description "$desc" --store "$store" "$@"
}

# 置き場の書き込み時刻が、インスタンスの起動スクリプトが最後に走った時刻より新しいものを列挙する。
#   glr_stores_newer_than <時刻> <置き場=時刻>...
# 1 つでもあれば（反映が要る）名前を標準出力に出して 1。読めない時刻は 2。
glr_stores_newer_than() {
  local than="$1" item
  shift
  local -a args=()
  for item in "$@"; do args+=(--store "$item"); done
  glr_py_offline newer --than "$than" ${args[@]+"${args[@]}"}
}

# 時刻 A が B より後なら 0。ISO 8601（オフセット付き）か epoch 秒を時刻として比べる。
glr_time_after() {
  glr_py_offline after "$1" "$2"
}

# 版の照合結果を報告する。manager の版（実測）と tfvars のピンを比べる。
#   glr_report_version_match <実測の版（空文字あり）> <tfvars のピン>
#
# 実測が空のときに「一致しています」と言わないこと。GitLab は登録直後の Runner に version を載せない
# ことがあり（`"version": ""`）、そのとき比較は一度も成立していない。「照合していない」を「一致した」と
# 報告すると、パッケージのピンが無視されていても検査は肯定的な結論だけを出す。
#
# ずれていても warn に留める。Runner 自体は動くので、止めると online の確認まで巻き添えで落ちる。
glr_report_version_match() {
  local actual="$1" pinned="$2"

  if [[ -z "$actual" ]]; then
    warn "Runner の版を取得できませんでした（GitLab の応答に version がありません）"
    warn "版の照合はできていません。tfvars のピン（${pinned}）どおりかは未確認です"
    return 0
  fi

  if [[ "$actual" != "$pinned" ]]; then
    warn "Runner の版が tfvars のピンと違います（実測 ${actual} / tfvars ${pinned}）"
    warn "ピンが無視されて別の版が入った可能性があります。起動スクリプトのログを確認してください"
    return 0
  fi

  ok "Runner の版が tfvars のピンと一致しています（${pinned}）"
}

# 検査が失敗したときの、プロジェクトごとの行（OK / NG / NG-HINT）を出す。
glr_print_results() {
  local line
  while IFS= read -r line; do
    case "$line" in
      OK\ *)      ok "${line#OK }" ;;
      NG\ *)      err "${line#NG }" ;;
      NG-HINT\ *) err "  ${line#NG-HINT }" ;;
    esac
  done <<<"$1"
}

# プロジェクトごとに、置き場の token に対応する Runner を今のインスタンスが登録して online か検査し、
# 全プロジェクトで成り立つまで待つ。
#   glr_verify_wait <spec ファイル> <インスタンスの作成時刻> <上限秒> <間隔秒> <版の報告関数>
# spec ファイルは glr_targets json の出力。<版の報告関数> は manager の版（空文字あり）を 1 つ受け取る。
# 戻り値: 0 = 成立 / 1 = 時間切れ（欠けたプロジェクトを標準エラーに列挙済み）/ 2 = 待っても直らない（待たずに止まる）
glr_verify_wait() {
  local spec="$1" created="$2" timeout="$3" interval="$4" version_cb="$5"
  local elapsed=0 out rc line

  if (( ${DRY_RUN:-0} )); then
    printf '\033[0;90m[ DRY ]\033[0m 全プロジェクトで Runner が online になるのを待つ\n'
    return 0
  fi

  while :; do
    rc=0
    out="$(glr_py verify --spec "$spec" --instance-created "$created")" || rc=$?
    # 2 は時刻を解けない・一覧が空・PAT の失効や権限不足（401/403）・paused など、待っても直らない失敗。
    # 理由は python3 が標準エラーか、プロジェクトごとの行（OK / NG）で出している。
    if (( rc == 2 )); then
      glr_print_results "$out"
      return 2
    fi

    if (( rc == 0 )); then
      while IFS= read -r line; do
        case "$line" in
          OK\ *)      ok "${line#OK }" ;;
          VERSION\ *) "$version_cb" "${line##*value=}" ;;
          STALE\ *)
            warn "古い Runner があります（${line#STALE }）。置き場の token に対応しない Runner です。"
            warn "GitLab の Settings > CI/CD > Runners で、不要なら削除してください（スクリプトは消しません）" ;;
        esac
      done <<<"$out"
      return 0
    fi

    if (( elapsed >= timeout )); then
      glr_print_results "$out"
      err "全プロジェクトで Runner が online になりませんでした（${timeout} 秒待ちました）"
      return 1
    fi
    sleep "$interval"
    elapsed=$(( elapsed + interval ))
    log "Runner の登録を待機中... ${elapsed}/${timeout}秒"
  done
}
