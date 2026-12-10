#!/bin/bash
#
# setup-gcp-test.sh の共通関数。各 phase スクリプトがサブシェル内で source する。
# 単体では実行しない。

# ---------------------------------------------------------------- 出力

log()  { printf '\033[0;34m[ INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[0;32m[  OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[0;33m[ WARN]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[0;31m[ERROR]\033[0m %s\n' "$*" >&2; }
hr()   { printf '%s\n' "----------------------------------------------------------------"; }

die() { err "$*"; exit 1; }

# ---------------------------------------------------------------- 実行

# 実コマンドはすべてこれを通す。--dry-run では表示だけして実行しない。
run() {
  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m %s\n' "$*"
    return 0
  fi
  "$@"
}

# 読み取り専用の問い合わせ。副作用が無いので --dry-run でも実際に実行する。
# ここでダミーを返すと分岐が常に同じ結果になり、dry-run の検証価値が消える。
#
# 注意: stderr と終了コードを捨てるため、**空の結果が判定を変える場所では使わない**。
# 認証が切れているだけなのに「無効」「存在しない」と判定してしまう。
# 診断や、空なら die する前提の箇所だけに使うこと。
probe() { "$@" 2>/dev/null || true; }

# ---------------------------------------------------------------- 前提確認

require_cmd() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "${cmd} が見つかりません。インストールしてから再実行してください"
  done
}

require_tty() {
  (exec 3</dev/tty) 2>/dev/null || die "手動作業の停止ポイントがあるため端末から実行すること"
}

# 端末から1行読む。stdin がリダイレクトされていても必ず人間に尋ねる。
# silent を渡すとエコーしない（トークンの貼り付け用）。
ask() {
  local prompt="$1" silent="${2:-}" reply
  require_tty
  printf '%s' "$prompt" >/dev/tty
  if [[ "$silent" == "silent" ]]; then
    read -r -s reply </dev/tty
    printf '\n' >/dev/tty
  else
    read -r reply </dev/tty
  fi
  printf '%s' "$reply"
}

# 案内の 1 行が command / note / text のどれか。字下げの深さでは決めない（説明の続きも
# コマンドと同じ深さで字下げしているため、全部が色付きになった）。
# command: 4 文字以上の字下げで、先頭の語が ASCII だけ、かつ 2 語目が無いか ASCII で始まる。
#   「license_key の JSON を…」「gcp/test/kubernetes を apply する」は 2 語目が日本語なので text。
# note: 4 文字以上の字下げで # から始まる。⚠️ ★ → や日本語で始まる行は text。
guidance_line_kind() {
  local LC_ALL=C
  local line="$1" body first rest second
  [[ "$line" == "    "* ]] || { echo text; return 0; }
  body="${line#"${line%%[![:space:]]*}"}"
  [[ "$body" == "#"* ]] && { echo note; return 0; }
  first="${body%%[[:space:]]*}"
  rest="${body#"$first"}"
  rest="${rest#"${rest%%[![:space:]]*}"}"
  second="${rest%%[[:space:]]*}"
  if [[ "$first" =~ ^[\ -~]+$ ]] && { [[ -z "$second" ]] || [[ "${second:0:1}" =~ ^[\ -~]$ ]]; }; then
    echo command
  else
    echo text
  fi
}

# 案内の行を 7 文字字下げして stderr に出す。端末のときだけ、コマンドの行を水色、# の行を灰色にする
# （説明とコマンドが同じ字下げに並び、どれを流すのか見分けにくかった。通しで指摘）。
# 色の制御文字はコピーに入らず、端末でなければ（ログ・spec）付けない。
#   print_guidance <行...>
print_guidance() {
  local line color cmd="" note="" reset=""
  if [[ -t 2 ]]; then cmd=$'\033[0;36m'; note=$'\033[0;90m'; reset=$'\033[0m'; fi
  for line in "$@"; do
    color=""
    if [[ -n "$cmd" ]]; then
      case "$(guidance_line_kind "$line")" in
        command) color="$cmd" ;;
        note)    color="$note" ;;
      esac
    fi
    if [[ -n "$color" ]]; then
      printf '       %s%s%s\n' "$color" "$line" "$reset" >&2
    else
      printf '       %s\n' "$line" >&2
    fi
  done
}

# ヒアドキュメントで書いた案内を print_guidance に通す。行頭の 7 文字の字下げは外して渡す。
#   print_guidance_stdin <<EOF ... EOF
print_guidance_stdin() {
  local line
  local -a lines=()
  while IFS= read -r line; do lines+=("${line#       }"); done
  (( ${#lines[@]} )) && print_guidance "${lines[@]}"
  return 0
}

# 人間の作業を待つ。中断しても同じステップ名で再開できることを伝える。
pause_for_human() {
  local title="$1"
  shift
  hr
  warn "手動作業が必要: ${title}"
  print_guidance "$@"
  hr
  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m 人間の作業を待たずに進む\n'
    return 0
  fi
  ask '       終わったら Enter: ' >/dev/null
}

require_env() {
  local name
  for name in "$@"; do
    [[ -n "${!name:-}" ]] || die "環境変数 ${name} が未設定です"
  done
}

# ---------------------------------------------------------------- 待ち合わせ

# GCP は API 有効化も IAM バインディングも反映が遅延する。
# 「作った直後に使うと 403」が正常系として起きるため、条件成立まで待つ。
#
#   wait_until <説明> <上限秒> <間隔秒> <コマンド...>
wait_until() {
  local what="$1" timeout="$2" interval="$3"
  shift 3

  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m wait_until %s\n' "$what"
    return 0
  fi

  local elapsed=0
  while (( elapsed < timeout )); do
    if "$@" >/dev/null 2>&1; then
      if (( elapsed > 0 )); then
        ok "${what}（${elapsed}秒待機）"
      else
        ok "$what"
      fi
      return 0
    fi
    sleep "$interval"
    elapsed=$(( elapsed + interval ))
    log "${what} を待機中... ${elapsed}/${timeout}秒"
  done

  err "${what} が ${timeout} 秒以内に成立しませんでした"
  return 1
}

# ---------------------------------------------------------------- 踏み台

# 踏み台のインスタンス名は terraform/modules/gcp/network の local.name_prefix（my-infra-<環境>）
# と同じ規約。put-vault-secrets.sh / create-db-roles.sh の両方が使うためここに置く。
bastion_instance_name() { printf 'my-infra-%s-bastion\n' "$GCP_ENVIRONMENT"; }

# ゾーンは実行時に実体から引く（tfvars に書かれていないため。bastion_zone 変数は未設定で
# coalesce の既定 "<region>-a" になり、スクリプト側で組み立てると実体とずれ得る）。
# 0 件・複数件はどちらも「読めなかった」であって「存在しない」ではない。空のまま進むと
# 後続の pause_for_human が空のゾーンを案内し、人間が gcloud のエラーで初めて気づく。
bastion_zone() {
  local name="$1" zones count
  zones="$(gcloud compute instances list --project="$GCP_PROJECT_ID" \
    --filter="name=${name}" --format='value(zone.basename())')" \
    || die "踏み台インスタンスの一覧取得に失敗しました（gcloud の認証を確認してください）"

  count=0
  [[ -n "$zones" ]] && count="$(grep -c '' <<<"$zones")"
  (( count == 1 )) \
    || die "踏み台インスタンス ${name} が ${count} 件です（1件だけ存在する前提。apply-infra が完了しているか確認してください）"

  printf '%s\n' "$zones"
}

# ---------------------------------------------------------------- Cloud SQL の接続先

# create-db-roles と register-analytics-datasource が使う。
# PSC 単独構成では Cloud SQL インスタンス自身は VPC 内の IP を
# 持たない（ip_configuration から private_network / ipv4_enabled を外し psc_config の
# みにしたため）。到達先は consumer 側 forwarding rule に紐づく内部アドレスで、
# terraform/environments/gcp/test/infra の platform 契約（platform_secrets.database_endpoints、
# 実体は module.network.psc_consumer_addresses）にしか無い。gcloud sql instances
# describe の ipAddresses には出てこないため、そちらは見に行かない。
cloudsql_psc_endpoint() {
  local key="$1" json ip

  # apply-infra / bootstrap-runner-token と同じく、この step 単体で実行されても
  # 読めるように自分で init する（他 step が同じプロセス内で先に init 済みでも
  # -reconfigure は副作用がなく安全）。init しないと、apply-infra を経ていない
  # まっさらな checkout では直後の terraform output がバックエンド未初期化で
  # 毎回落ちる（実測）。
  #
  # ここは run() で包まない。apply-infra 側は init を run() で --dry-run 時に
  # 飛ばしても、その後の書き込み（apply）も同じ --dry-run で止まるため辻褄が合うが、
  # この関数の直後の terraform output は読み取り専用として --dry-run でも常に
  # 実行する（この後の die 分岐・案内文の実値がそれに依存する）。init だけ --dry-run で
  # 飛ばすと、その output が「未 init」で必ず落ちて --dry-run 自体が機能しなくなる。
  # この関数は "$(cloudsql_psc_endpoint ...)" の形でコマンド置換の中から呼ばれるため、
  # init の進捗メッセージ（"Initializing the backend..." 等）を標準出力へ出すと
  # 戻り値の $ip にそのまま混入する（実機の --dry-run で実際に混入して
  # PSC アドレスの表示・接続文字列の途中に埋め込まれることを確認）。標準エラーへ流す。
  tf_http_env "$TF_STATE_INFRA"
  tf_init_quiet "$TF_INFRA_DIR" \
    || die "terraform init（${TF_INFRA_DIR}）に失敗しました"

  json="$(terraform -chdir="$TF_INFRA_DIR" output -json platform_secrets)" \
    || die "terraform output（${TF_INFRA_DIR}）の取得に失敗しました（apply-infra が完了しているか確認してください）"

  ip="$(python3 -c '
import json, sys
d = json.load(sys.stdin)
print(d.get("database_endpoints", {}).get(sys.argv[1], ""))
' "$key" <<<"$json")" \
    || die "platform_secrets.database_endpoints を解析できませんでした（terraform output の形式が変わった可能性があります）"

  [[ -n "$ip" ]] \
    || die "platform_secrets.database_endpoints に ${key} のアドレスがありません（PSC 接続が未確立か、apply-infra が完了していない可能性があります）"

  printf '%s\n' "$ip"
}

# sslmode=verify-ca に渡すサーバー CA。sslmode=require は暗号化するだけで相手が本物の
# Cloud SQL かを検証しない。test の ssl_mode は ALLOW_UNENCRYPTED_AND_ENCRYPTED で
# サーバー側も強制しないため、検証はクライアント側で行う。PSC の内部アドレスは
# サーバー証明書の名前に入らないので verify-full は通らない（実測）。
# ワークロード接続（modules/kubernetes/scalardb）と、ScalarDB Analytics のデータソース登録の JDBC URL
# （register-analytics-datasource）・Analytics Server のカタログ DB 接続（NonValidatingFactory）は
# 相手を検証しないままで揃っていない。
cloudsql_server_ca() {
  local instance="$1" pem
  pem="$(gcloud sql instances describe "$instance" --project="$GCP_PROJECT_ID" \
    --format='value(serverCaCert.cert)')" \
    || die "Cloud SQL ${instance} のサーバー CA の取得に失敗しました（gcloud の認証を確認してください）"

  [[ "$pem" == "-----BEGIN CERTIFICATE-----"*"-----END CERTIFICATE-----" ]] \
    || die "Cloud SQL ${instance} のサーバー CA が PEM として読めません（serverCaCert.cert が空か、形式が変わった可能性があります）"

  printf '%s\n' "$pem"
}

# ---------------------------------------------------------------- tfvars の chart 有効化

# apply-kubernetes-ci と analytics_enabled が使う。
# tfvars の helm_charts.<chart>.enabled を true / false で出す。1 行形式（{ enabled = true, ... }）と
# ブロック形式の両方を読む。1 件に決まらなければ理由を出して非 0（読めないのを無効と取り違えない）。
#   chart_enabled_in <tfvars> <chart>
chart_enabled_in() {
  python3 -c '
import re, sys
path, chart = sys.argv[1], sys.argv[2]
lines = open(path).read().splitlines()
start = [i for i, l in enumerate(lines) if re.match(r"^helm_charts\s*=\s*\{\s*$", l)]
if len(start) != 1:
    print("helm_charts ブロックが %d 件です" % len(start)); sys.exit(1)
body = []
for l in lines[start[0] + 1:]:
    if re.match(r"^\}", l):
        break
    body.append(l)
head = [i for i, l in enumerate(body) if re.match(r"^  %s\s*=\s*\{" % re.escape(chart), l)]
if len(head) != 1:
    print("helm_charts.%s が %d 件です" % (chart, len(head))); sys.exit(1)
first = body[head[0]].split("#")[0]
if re.search(r"\}\s*$", first):
    found = re.findall(r"[{,]\s*enabled\s*=\s*(\w+)", first)
else:
    found = []
    for l in body[head[0] + 1:]:
        if re.match(r"^  \}", l):
            break
        m = re.match(r"^    enabled\s*=\s*(\w+)", l)
        if m:
            found.append(m.group(1))
if len(found) != 1 or found[0] not in ("true", "false"):
    print("helm_charts.%s.enabled を true / false の 1 件として読めません（%s）" % (chart, found)); sys.exit(1)
print(found[0])
' "$1" "$2"
}

# main にある tfvars（apply するのは main）を一時ファイルに書き、そのパスを出す。消すのは呼び出し側。
# 取れなければ非 0（理由は出済み）。中身は repo にある tfvars なので、消し損ねても秘密は残らない。
#   main_tfvars_copy <手元の tfvars のパス>
main_tfvars_copy() {
  local rel="${1#"${REPO_ROOT}/"}" file
  # mktemp -t は macOS では TMPDIR を見ないので、置き場を明示する。
  file="$(mktemp "${TMPDIR:-/tmp}/infra-gcp-main-tfvars-XXXXXX")" || { err "一時ファイルを作れませんでした"; return 1; }
  if ! gitlab_api "projects/${GITLAB_PROJECT_ID}/repository/files/$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$rel")/raw?ref=main" >"$file"; then
    rm -f "$file"
    err "main の ${rel} を取得できませんでした（PAT の api スコープ・${GITLAB_API_URL} への到達・main にそのファイルがあるかを確認してください。main と照合できていません）"
    return 1
  fi
  printf '%s\n' "$file"
}

# k8s 層の helm_charts.scalardb_analytics.enabled が true か。put-vault-secrets の⑪、create-db-roles の⑥〜⑨、
# register-analytics-datasource は無効の間は飛ばす（ライセンスが無くても GCP test を作り直せるように）。
# tfvars を読めないときは無効と取り違えずに止める。
# apply するのは main なので、手元の値が main と違えば止める（pull していない checkout で
# 「無効」と読んで飛ばし、main の apply で Vault の値もロールも無いまま Server が入るのを防ぐ）。
analytics_enabled() {
  local tfvars rel enabled main_copy main_enabled
  tfvars="$(gcp_tfvars_path "$TF_K8S_DIR")" || exit 1
  rel="${tfvars#"${REPO_ROOT}/"}"
  enabled="$(chart_enabled_in "$tfvars" scalardb_analytics)" \
    || die "${rel}: ${enabled}"
  main_copy="$(main_tfvars_copy "$tfvars")" || exit 1
  main_enabled="$(chart_enabled_in "$main_copy" scalardb_analytics)" \
    || { rm -f "$main_copy"; die "main の ${rel}: ${main_enabled}"; }
  rm -f "$main_copy"
  [[ "$enabled" == "$main_enabled" ]] \
    || die "手元の ${rel} は helm_charts.scalardb_analytics.enabled = ${enabled}、main は ${main_enabled} です。apply するのは main なので、main を取り込んでから流し直してください"
  [[ "$enabled" == "true" ]]
}

# ---------------------------------------------------------------- GitLab API

# GitLab API を叩く（パイプラインスケジュールと、パイプライン・ジョブ・main の先頭の参照用）。
# PAT は curl の -H の引数に載るため ps に映る。
# Runner の作成・検査は scripts/lib/gitlab-runner.sh（python3 に環境変数で渡し、引数に載せない）。
#   gitlab_api <パス>   例: gitlab_api "projects/123/pipelines/456"
gitlab_api() {
  curl -sf --max-time 20 -H "PRIVATE-TOKEN: ${TF_HTTP_PASSWORD}" "${GITLAB_API_URL}/$1"
}

# ---------------------------------------------------------------- GitLab Runner

# GitLab Runner の共有ライブラリ（scripts/lib/gitlab-runner.sh）に接続情報を渡す。
# PAT は export しない。ライブラリが python3 の 1 回の起動にだけ環境変数で渡すので、
# プロセスの引数（ps）にも子プロセスの環境にも残らない。
# Runner 用に権限を絞った PAT を分けたいときは GITLAB_RUNNER_PAT。無ければ backend と同じ PAT。
gcp_glr_init() {
  [[ -n "${GITLAB_RUNNER_PAT:-}" ]] || require_env TF_HTTP_PASSWORD
  # shellcheck disable=SC2034  # 2 つとも scripts/lib/gitlab-runner.sh が読む
  GLR_API_URL="$GITLAB_API_URL"
  # shellcheck disable=SC2034
  GLR_PAT="${GITLAB_RUNNER_PAT:-$TF_HTTP_PASSWORD}"
}

# Runner のタグをカンマ区切りで返す。作成に渡す値と検査が照合する値を同じ配列（RUNNER_TAGS）から作る。
runner_tags_csv() { local IFS=,; printf '%s\n' "${RUNNER_TAGS[*]}"; }

# 環境ルートの var.gitlab_runner（JSON）。tfvars は terraform console に読ませる
# （HCL の解釈を Terraform 自身にさせる）。読めなければ止まる。
gcp_runner_config() {
  glr_read_config "$TF_INFRA_DIR" \
    || die "${TF_INFRA_DIR#"${REPO_ROOT}/"} の gitlab_runner を読めませんでした（上の理由を直してから流し直してください）"
}

# gcp_runner_config の JSON からスカラー値を 1 つ取る。無い・空なら止まる（空のまま照合を黙って消さない）。
#   gcp_runner_config_value <config JSON> <キー>
gcp_runner_config_value() {
  python3 -c '
import json, sys
v = json.loads(sys.argv[1]).get(sys.argv[2])
if v is None or v == "":
    sys.exit("var.gitlab_runner.%s が無いか空です" % sys.argv[2])
print(v)' "$1" "$2" || die "gitlab_runner の値を読めませんでした（上の理由を直してから流し直してください）"
}

# 対象 Runner の一覧（primary + tfvars の gitlab_runner.extra_runners）。形式は tsv か json。
# config（gcp_runner_config の JSON）を渡さなければ読む。
# 読めなければ止まる。「0 件として続ける」にすると primary だけ登録して緑になる。
gcp_runner_targets() {
  local fmt="$1" config="${2:-}"
  [[ -n "$config" ]] || config="$(gcp_runner_config)" || return 1
  glr_targets "$fmt" "$config" "$GITLAB_PROJECT_ID" "$RUNNER_DESCRIPTION" "$(runner_tags_csv)" \
    --primary-store "$RUNNER_TOKEN_SECRET_ID" \
    || die "対象 Runner の一覧を作れませんでした（上の理由を直してから流し直してください）"
}

# ---------------------------------------------------------------- tfvars

# terraform.tfvars からスカラー値を1つ読む。
#
#   tfvars_value <ファイル> <キー>               トップレベルのキー
#   tfvars_value <ファイル> <ブロック>.<キー>    ブロック内のキー（gitlab_runner.zone）
#
# 名前をスクリプト側で組み立てると、tfvars を変えた瞬間に黙ってずれる。
# Secret 名で言えば、ずれた名前を見に行って「未登録」と判定し、Terraform が作った
# 本物の Secret は空のまま残る（VM がトークンを拾えず verify-runner が時間切れになる）。
#
# キーは tfvars 全体で一意とは限らない（disk_type は database と node_groups の
# 両方にある）。ブロック名を付けない呼び方は「このキーはファイル内で一意だ」と
# 主張する形になるので、一意でないキーはブロック名を付けて呼ぶこと。
# どちらの形でも該当行が1件でなければ die する。どれを読んだか分からないまま
# 進むのは、読めずに止まるより悪い（間違った値のまま最後まで動いてしまう）。
tfvars_value() {
  local tfvars="$1" key="$2" rel="${1#"${REPO_ROOT}/"}"
  [[ -r "$tfvars" ]] || die "${rel} を読めません（${key} を確認できません）"

  # ブロック指定なら、そのブロックの中身だけに絞ってから探す。
  # ブロックが見つからないことを「キーが 0 件」に丸めない（呼び出し側が直すべき
  # 場所が、tfvars なのか呼び方なのかで変わる）。
  local scope="$rel" block="" body=""
  if [[ "$key" == *.* ]]; then
    block="${key%%.*}"
    key="${key#*.}"
    scope="${rel} の ${block} ブロック"
    body="$(awk -v b="$block" '
      $0 ~ "^" b "[[:space:]]*=[[:space:]]*\\{[[:space:]]*$" { inb = 1; next }
      inb && /^\}/ { inb = 0 }
      inb { print }
    ' "$tfvars")" \
      || die "${rel} を読めませんでした（awk が失敗しました。ファイルの権限を確認してください）"
    [[ -n "$body" ]] \
      || die "${rel} に ${block} ブロックがありません（トップレベルの '${block} = {' から '}' までを前提にしています）"
  fi

  # grep はマッチ 0 件で 1、読み取り失敗で 2 以上を返す。`|| true` で両方を
  # 「無い」に丸めると、読めなかっただけの状態を「そう書かれていない」と
  # 断言することになる。終了コードで切り分ける。
  local lines rc=0
  if [[ -n "$block" ]]; then
    lines="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" <<<"$body")" || rc=$?
  else
    lines="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" "$tfvars")" || rc=$?
  fi
  (( rc <= 1 )) || die "${rel} を読めませんでした（grep が ${rc} で終了。ファイルの権限を確認してください）"

  local count=0
  if [[ -n "$lines" ]]; then
    count="$(grep -c '' <<<"$lines")"
  fi
  (( count == 1 )) \
    || die "${scope} の ${key} が ${count} 件です（1件だけ書かれている前提。ブロックを跨いで同名のキーがあるなら 'ブロック名.${key}' の形で呼ぶこと）"

  local value

  # 最初の = にアンカーする。`.*=` は貪欲なので、行末コメントに引用符付きの =
  # があるとそちらの値を黙って返す（`v = "17.7.1" # 旧版 = "16.0.0"` が 16.0.0 になる）。
  # 置換は成立してしまうため、この形は下のガードでも捕まらない。
  # 末尾に許すのはコメントだけで、それ以外が続く行は書式変更として die する。
  # \s は BSD の grep / sed が解釈しない（macOS では行がそのまま返る）。
  value="$(sed -E 's/^[^=]*=[[:space:]]*"([^"]*)"[[:space:]]*(#.*)?$/\1/' <<<"$lines")"
  # 置換が成立しなかった（行がそのまま返った）＝書式が変わった。
  # 置換は成立したが値が空（`k = ""`）は書式の問題ではないので、文言を分ける。
  # 丸めると、空を踏んだ人が tfvars の書式を疑って的外れな場所を探すことになる。
  [[ "$value" != "$lines" ]] \
    || die "${scope} の ${key} の値を読めませんでした（書式が変わった可能性があります）: ${lines}"
  [[ -n "$value" ]] \
    || die "${scope} の ${key} の値が空です（このスクリプトは空の値を受け付けません）: ${lines}"
  printf '%s\n' "$value"
}

# ---------------------------------------------------------------- API

# root の locals.required_apis から API 名を取り出す。
#
# config.sh に写すと Terraform 側に API を足した時に片方だけ古くなる。
# 1つも取れなければ die する（黙って0件で進むと「確認した」ことになってしまう）。
tf_required_apis() {
  local dir="$1" list
  list="$(sed -n '/required_apis = \[/,/^  \]/p' "${dir}/main.tf" \
    | grep -oE '"[a-z0-9.-]+\.googleapis\.com"' | tr -d '"')"

  [[ -n "$list" ]] || die "${dir}/main.tf から required_apis を読めませんでした（書式が変わった可能性があります）"
  printf '%s\n' "$list"
}

# ---------------------------------------------------------------- CI SA 名

# global/gcp の google_service_account.<name> が持つ account_id。
tf_sa_account_id() {
  local dir="$1" name="$2" account_id
  account_id="$(sed -n "/^resource \"google_service_account\" \"${name}\" {$/,/^}$/p" "${dir}/main.tf" 2>/dev/null \
    | sed -n 's/^ *account_id *= *"\([a-z0-9-]*\)".*/\1/p' | head -1)"

  [[ -n "$account_id" ]] || die "${dir}/main.tf から google_service_account.${name} の account_id を読めませんでした（書式が変わった可能性があります）"
  printf '%s\n' "$account_id"
}

# 環境 root の local.<name>（ci_plan_sa_email / ci_plan_refresh_sa_email / ci_apply_sa_email）
# が組み立てに使う SA 名。
tf_local_ci_sa_account_id() {
  local dir="$1" local_name="$2" account_id
  account_id="$(sed -n "s/^ *${local_name} *= *\"\\([a-z0-9-]*\\)@\${var\\.project_id}\\.iam\\.gserviceaccount\\.com\".*/\\1/p" \
    "${dir}/main.tf" 2>/dev/null | head -1)"

  [[ -n "$account_id" ]] || die "${dir}/main.tf から local.${local_name} を読めませんでした（書式が変わった可能性があります）"
  printf '%s\n' "$account_id"
}

# 環境 root の local.environment。
#
# = の前後を空白1個で固定しない（terraform fmt が隣接キーに合わせて桁を揃える）。
# 値がクォート付きの行だけを拾うので、モジュール呼び出しの
# environment = local.environment には当たらない。
tf_local_environment() {
  local dir="$1" environment
  # 環境 root が無いのと書式が変わったのを同じ文言にしない（環境名の指定違いは前者で止まる）。
  [[ -f "${dir}/main.tf" ]] \
    || die "${dir#"${REPO_ROOT}/"}/main.tf がありません。GCP_ENVIRONMENT=${GCP_ENVIRONMENT} の環境 root がまだ無いか、環境名が違います"
  environment="$(sed -nE 's/^[[:space:]]*environment[[:space:]]*=[[:space:]]*"([^"]+)"[[:space:]]*$/\1/p' \
    "${dir}/main.tf" 2>/dev/null | head -1)"

  [[ -n "$environment" ]] || die "${dir}/main.tf から local.environment を読めませんでした（書式が変わった可能性があります）"
  printf '%s\n' "$environment"
}

# ある root の tfvars ファイルの実パスを返す。この関数が唯一の出どころ。
#
# global だけ tfvars が envs/<GCP_ENVIRONMENT>.tfvars に分かれている。
# 他の root は今までどおり直下の terraform.tfvars。呼び出し側にこの分岐を持たせると
# 新しい root を足すたびに書き忘れるため、解決をここ1箇所に閉じる。
gcp_tfvars_path() {
  local dir="$1" rel="${1#"${REPO_ROOT}/"}"
  local legacy="${dir}/terraform.tfvars"
  local per_env="${dir}/envs/${GCP_ENVIRONMENT}.tfvars"

  # 旧形式の書き戻しを禁止する。envs/ を持つ root に自動ロードされる tfvars が復活すると、
  # -var-file を正しく渡していても自動ロード分が混ざる（以前塞いだ「別環境の値で
  # apply が通る」経路が黙って開く）。
  # 「どちらか片方があれば通す」にすると、書き戻された瞬間に無言で旧挙動へ戻る。
  #
  # 禁止するのは terraform が自動ロードする4形式すべて。1形式だけ塞いでも、残り3形式は
  # 素通りする。*.auto.tfvars は -var-file より先に読まれるだけなので、同じ変数を両方に
  # 書いてあれば無症状で、片方にしか無い変数だけ静かに混ざる（気づけない形）。
  # https://developer.hashicorp.com/terraform/language/values/variables
  if [[ -d "${dir}/envs" ]]; then
    local auto
    for auto in "$legacy" "${dir}/terraform.tfvars.json" \
      "${dir}"/*.auto.tfvars "${dir}"/*.auto.tfvars.json; do
      [[ -f "$auto" ]] || continue
      die "${rel} に ${auto##*/} と envs/ が両方あります。自動ロードされる tfvars は envs/ と併用できません"
    done
  fi

  if [[ -f "$legacy" ]]; then
    printf '%s\n' "$legacy"
    return 0
  fi
  if [[ -f "$per_env" ]]; then
    printf '%s\n' "$per_env"
    return 0
  fi
  die "${rel} に terraform.tfvars も envs/${GCP_ENVIRONMENT}.tfvars もありません"
}

# tfvars ファイルから project_id を読む。
tf_tfvars_project_id() {
  local tfvars="$1" project_id
  project_id="$(sed -n 's/^ *project_id *= *"\([a-z0-9-]*\)".*/\1/p' "$tfvars" 2>/dev/null | head -1)"

  [[ -n "$project_id" ]] || die "${tfvars#"${REPO_ROOT}/"} から project_id を読めませんでした（書式が変わった可能性があります）"
  printf '%s\n' "$project_id"
}

# envs/*.tfvars の project_id が全て相異なることを確かめる。
#
# この層の設計は「state 1本 = GCP project 1つ」で、境界を宣言しているのは
# envs/ のファイル名だけ。test からコピーして project_id を直し忘れると、
# global-gcp-staging state が test project の WIF Pool と CI SA を管理対象にする。
# apply は ALREADY_EXISTS で落ちるが、1つのリソースを2本の state が主張する状態が残る。
#
# assert_ci_sa_identity_matches は GCP_PROJECT_ID との一致しか見ないため、
# GCP_PROJECT_ID を既定のままにしているとこの経路は素通りする。
assert_env_tfvars_projects_unique() {
  local envs_dir="$1" rel="${1#"${REPO_ROOT}/"}"

  [[ -d "$envs_dir" ]] || die "${rel} がありません（envs/ 方式が壊れています）"

  local -a files=()
  local f
  for f in "${envs_dir}"/*.tfvars; do
    [[ -f "$f" ]] && files+=("$f")
  done
  # 0 件は「重複が無い」ではなく「境界の宣言が消えた」。合格にしない。
  (( ${#files[@]} > 0 )) || die "${rel} に *.tfvars が1本もありません"

  local -a seen_project=() seen_file=()
  local project i
  for f in "${files[@]}"; do
    project="$(tf_tfvars_project_id "$f")" || return 1
    for (( i = 0; i < ${#seen_project[@]}; i++ )); do
      [[ "${seen_project[i]}" == "$project" ]] \
        && die "${f#"${REPO_ROOT}/"} と ${seen_file[i]#"${REPO_ROOT}/"} の project_id が同じです（${project}）。1つの project を2本の state が管理してはいけません"
    done
    seen_project+=("$project")
    seen_file+=("$f")
  done

  ok "envs/*.tfvars の project_id は全て相異なります（${#files[@]} 件）"
}

# global/gcp の全リソースが「prevent_destroy が付いている」か「消してもすぐ作り直せる
# type の allowlist にある」かのどちらかであることを確かめる。
#
# 向きが逆だと同じ穴が検査の側にできる。「ID が予約される type の一覧」と照合する形は、
# 一覧に無い type が足された瞬間に無言で対象外になる（以前、google_service_account が
# 「リソース名を列挙する」形で漏れたのと同じ）。allowlist 側は「消してもすぐ作り直せる」
# ことが自明な type だけなので、増えにくく、増えたときは足す人が明示的に判断する。
GLOBAL_RECREATABLE_TYPES="google_project_service google_project_iam_member google_service_account_iam_member"

assert_global_prevent_destroy_covered() {
  local tf="$1" rel="${1#"${REPO_ROOT}/"}"

  [[ -f "$tf" ]] || die "${rel} がありません"

  local report
  report="$(awk -v allow="$GLOBAL_RECREATABLE_TYPES" '
    # Terraform はコメントを設定として読まないので、走査からも落とす。落とさないと
    # lifecycle ブロックをコメントアウトした状態（teardown の最も安い外し方）を
    # 「付いている」と数え、plan -destroy が通る状態で ok を出す。
    # 文字列の中の // や # は消さない（issuer_uri = "https://gitlab.com" /
    # member = "principalSet://..." が途中で切れると resource や } を読み落とす）。
    function uncomment(s,   out, i, c, d, n) {
      out = ""; n = length(s); in_str = 0
      for (i = 1; i <= n; i++) {
        c = substr(s, i, 1); d = substr(s, i, 2)
        if (in_block) { if (d == "*/") { in_block = 0; i++ } ; continue }
        if (in_str) {
          out = out c
          if (c == "\\") { out = out substr(s, i + 1, 1); i++ }
          else if (c == "\"") { in_str = 0 }
          continue
        }
        if (c == "\"") { in_str = 1; out = out c; continue }
        if (c == "#" || d == "//") { return out }
        if (d == "/*") { in_block = 1; i++; continue }
        out = out c
      }
      return out
    }
    BEGIN { n = split(allow, a, " "); for (i = 1; i <= n; i++) { ok_type[a[i]] = 1 } }
    {
      line = uncomment($0)
      if (line ~ /^resource[[:space:]]+"/) {
        split(line, f, /"/)
        type = f[2]; name = f[4]
        total++
        skip = (type in ok_type)
        has = 0
        next
      }
      # guarded は「guard 付き resource の数」。resource の外と allowlist 型では
      # 数えず、同じ resource で 2 回も数えない（plan -destroy に並ぶ件数と揃える）。
      if (type != "" && !skip && !has && line ~ /prevent_destroy[[:space:]]*=[[:space:]]*true/) {
        has = 1; guarded++
      }
      if (line ~ /^}/) {
        if (type != "" && !skip && !has) { missing = missing " " type "." name }
        type = ""
      }
    }
    END { printf "%d %d%s\n", total, guarded, missing }
  ' "$tf")" || die "${rel} を読めませんでした"

  local total="${report%% *}" rest="${report#* }"
  local guarded="${rest%% *}" missing="${rest#"${rest%% *}"}"
  # 0 件は「全部に付いている」ではなく「走査が壊れた」。合格にしない。
  # resource を読めない場合と、読めたが1つも guard されていない場合の両方を落とす
  # （この root は WIF Pool と SA を必ず持つので、後者も書式の破綻を意味する）。
  (( total > 0 )) || die "${rel} から resource を1つも読めませんでした（書式が変わった可能性）"
  (( guarded > 0 )) || die "${rel} から prevent_destroy 付きのリソースを1つも読めませんでした（書式が変わった可能性）"
  [[ -z "${missing// /}" ]] \
    || die "${rel} の${missing} に prevent_destroy がありません。消してもすぐ作り直せる type なら common.sh の GLOBAL_RECREATABLE_TYPES に足すこと"

  ok "消すと元に戻せないリソースには全て prevent_destroy が付いています（${guarded} 件 / resource 全${total} 件）"
}

# CI SA の identity（名前と project）の単一真実源は terraform 側。
#
# 使い方: assert_ci_sa_identity_matches <global_dir> <infra_dir> [tfvars を持つ他の root...]
#
# 名前は global/gcp の account_id が真実源で、同じ名前を config.sh の
# CI_PLAN_SA / CI_PLAN_REFRESH_SA / CI_APPLY_SA と環境 root の
# local.ci_plan_sa_email / local.ci_plan_refresh_sa_email / local.ci_apply_sa_email も
# 独立に持つ。kubernetes root の ci-plan-rbac.tf も plan(refresh) SA の名前を写しで持つが、
# ここでは照合しない（SA の実在は同ファイルの data "google_service_account" が plan で確かめる）。
# project は各 root の terraform.tfvars が真実源で、config.sh の GCP_PROJECT_ID が
# 独立に持つ（環境変数で上書きもできる）。project を持つ root は増えるため、
# global と infra 以外は呼び出し側が明示的に並べる（推測させない）。
#
# どちらの軸がずれても、このスクリプトは意図と違う SA を impersonate し、Terraform は
# 別の SA へ actAs を渡す。GCP を叩くまで分からないため手前で照合する。
assert_ci_sa_identity_matches() {
  local global_dir="$1" infra_dir="$2"
  shift 2
  local plan_id apply_id plan_refresh_id local_apply_id local_plan_id local_plan_refresh_id dir tfvars dir_project

  plan_id="$(tf_sa_account_id "$global_dir" ci_plan)" || return 1
  apply_id="$(tf_sa_account_id "$global_dir" ci_apply)" || return 1
  plan_refresh_id="$(tf_sa_account_id "$global_dir" ci_plan_refresh)" || return 1
  local_apply_id="$(tf_local_ci_sa_account_id "$infra_dir" ci_apply_sa_email)" || return 1
  local_plan_id="$(tf_local_ci_sa_account_id "$infra_dir" ci_plan_sa_email)" || return 1
  local_plan_refresh_id="$(tf_local_ci_sa_account_id "$infra_dir" ci_plan_refresh_sa_email)" || return 1

  # project を先に見る。CI_PLAN_SA / CI_APPLY_SA は GCP_PROJECT_ID から組み立てられて
  # いるため、下の名前の照合は project 部分が常に一致する（名前しか見ていない）。
  for dir in "$global_dir" "$infra_dir" "$@"; do
    tfvars="$(gcp_tfvars_path "$dir")" || return 1
    dir_project="$(tf_tfvars_project_id "$tfvars")" || return 1
    [[ "$dir_project" == "$GCP_PROJECT_ID" ]] \
      || die "config.sh の GCP_PROJECT_ID（${GCP_PROJECT_ID}）が ${tfvars#"${REPO_ROOT}/"} の project_id（${dir_project}）と食い違っています"
  done

  [[ "$CI_PLAN_SA" == "${plan_id}@${GCP_PROJECT_ID}.iam.gserviceaccount.com" ]] \
    || die "config.sh の CI_PLAN_SA が global/gcp の account_id（${plan_id}）と食い違っています: ${CI_PLAN_SA}"
  [[ "$CI_APPLY_SA" == "${apply_id}@${GCP_PROJECT_ID}.iam.gserviceaccount.com" ]] \
    || die "config.sh の CI_APPLY_SA が global/gcp の account_id（${apply_id}）と食い違っています: ${CI_APPLY_SA}"
  [[ "$CI_PLAN_REFRESH_SA" == "${plan_refresh_id}@${GCP_PROJECT_ID}.iam.gserviceaccount.com" ]] \
    || die "config.sh の CI_PLAN_REFRESH_SA が global/gcp の account_id（${plan_refresh_id}）と食い違っています: ${CI_PLAN_REFRESH_SA}"
  [[ "$local_apply_id" == "$apply_id" ]] \
    || die "${infra_dir#"${REPO_ROOT}/"}/main.tf の local.ci_apply_sa_email（${local_apply_id}）が global/gcp の account_id（${apply_id}）と食い違っています"
  [[ "$local_plan_id" == "$plan_id" ]] \
    || die "${infra_dir#"${REPO_ROOT}/"}/main.tf の local.ci_plan_sa_email（${local_plan_id}）が global/gcp の account_id（${plan_id}）と食い違っています"
  [[ "$local_plan_refresh_id" == "$plan_refresh_id" ]] \
    || die "${infra_dir#"${REPO_ROOT}/"}/main.tf の local.ci_plan_refresh_sa_email（${local_plan_refresh_id}）が global/gcp の account_id（${plan_refresh_id}）と食い違っています"

  ok "CI SA は terraform と一致: ${plan_id} / ${plan_refresh_id} / ${apply_id} @ ${GCP_PROJECT_ID}"
}

# 環境名の単一真実源は環境 root の local.environment。
#
# 使い方: assert_gcp_environment_matches <infra_dir>
#
# GCP_ENVIRONMENT は Secret 名（config.sh の RUNNER_TOKEN_SECRET_ID）・Runner タグ
# （RUNNER_TAGS）・VM 名（verify-runner.sh）・KMS の prefix（apply-infra.sh）の
# 起点になっている。TF_INFRA_DIR と TF_STATE_INFRA も同じ起点から組み立てる。
# 環境 root の local.environment とずれると、Terraform とスクリプトが別の環境の名前を見る。
# bootstrap はずれた名前に古い Secret が
# 残っていると「登録済み」と誤判定し、Terraform が作った本物は空のまま
# Runner が登録できない（GCP を叩くまで分からない）。
#
# 起点を1箇所で照合すれば、そこから組み立てている 4 つの写しはまとめて守れる。
assert_gcp_environment_matches() {
  local infra_dir="$1" tf_environment

  tf_environment="$(tf_local_environment "$infra_dir")" || return 1

  [[ "$tf_environment" == "$GCP_ENVIRONMENT" ]] \
    || die "config.sh の GCP_ENVIRONMENT（${GCP_ENVIRONMENT}）が ${infra_dir#"${REPO_ROOT}/"}/main.tf の local.environment（${tf_environment}）と食い違っています"

  ok "環境名は terraform と一致: ${GCP_ENVIRONMENT}"
}

# API 1件が有効か。wait_until に渡すため関数にしている。
#
# bash -c に文字列を渡すと shellcheck が中を見られず、変数を埋め込む形になるため
# クォートの取り扱いも危うい。関数ならテストでスタブに差し替えられる。
api_is_enabled() {
  gcloud services list --enabled --project="$GCP_PROJECT_ID" \
    --format="value(config.name)" | grep -qx -- "$1"
}

# API を有効化し、対象プロジェクトで有効と見えるまで待つ。
#
# Terraform 自身も google_project_service で有効化するが、有効化した直後の
# apply が同じ API を使うため間に合わない（IAP がこれで
# SERVICE_DISABLED になった）。先に有効化して待てば、Terraform 側は記録だけになる。
ensure_apis_enabled() {
  local dir="$1"
  local apis=() enabled missing=() api

  # mapfile は bash 4 以降の組み込み。macOS の /bin/bash は 3.2 なので read で回す。
  while IFS= read -r api; do
    [[ -n "$api" ]] && apis+=("$api")
  done < <(tf_required_apis "$dir")

  # tf_required_apis の die はプロセス置換のサブシェル内で止まるだけで、
  # 呼び出し側はそのまま進んでしまう。0件を「確認済み」にしないため二重に弾く。
  (( ${#apis[@]} > 0 )) || die "${dir}/main.tf から required_apis を読めませんでした（書式が変わった可能性があります）"

  log "${dir#"${REPO_ROOT}/"} が要求する API: ${#apis[@]} 件"

  # probe で潰さない。取得に失敗すると空文字列になり、全 API が「未有効」と
  # 判定されて判断そのものが無意味になる（認証切れで実際に起きる）。
  if ! enabled="$(gcloud services list --enabled --project="$GCP_PROJECT_ID" --format="value(config.name)")"; then
    die "有効な API の一覧を取得できませんでした（gcloud の認証を確認してください）"
  fi
  for api in "${apis[@]}"; do
    grep -qx -- "$api" <<<"$enabled" || missing+=("$api")
  done

  if (( ${#missing[@]} == 0 )); then
    ok "必要な API はすべて有効です"
    return 0
  fi

  log "未有効: ${missing[*]}"
  run gcloud services enable "${missing[@]}" --project="$GCP_PROJECT_ID" || return 1

  for api in "${missing[@]}"; do
    wait_until "${api} の反映" 300 15 api_is_enabled "$api" || return 1
  done
}

# ---------------------------------------------------------------- import

# コマンドの結果を、値 / 無い / 読めない、の 3 つに分けて返す。
# 0 = 値を出した、4 = 実体が無い、それ以外 = 読めなかった（理由は stderr に出す）。
# 「無い」と「読めない」を混ぜると、権限切れで確認が黙って飛ぶ。
# 無いときの文言は API で違う（KMS / IAM は NOT_FOUND、Cloud DNS は HTTPError 404。実測）。
#   describe_run <コマンド...>
describe_run() {
  local err out rc=0
  err="$(mktemp)" || return 1
  out="$("$@" 2>"$err")" || rc=$?
  if (( rc != 0 )); then
    if grep -qE 'NOT_FOUND|HTTPError 404' "$err"; then rc=4; else cat "$err" >&2; fi
  fi
  rm -f "$err"
  (( rc == 0 )) && printf '%s\n' "$out"
  return "$rc"
}

#   describe_value <gcloud の引数...>
describe_value() {
  describe_run gcloud "$@"
}

# 実体はあるのに state に無いリソースを取り込む。
#
# GCP は KMS keyring を削除できない。terraform destroy は state から外すだけで
# 実体が残るため、destroy → 再構築のたびに apply が `already exists` で落ちる。
# 毎回手で import させるのは同じ作業の繰り返しなので、ここで吸収する。
#
# 判断は2段。state に無い + 実体がある、の両方が成立したときだけ import する。
# 実体が無ければ何もしない（apply が新規作成する）。
#
# moved ブロックで別名になったリソースは、plan を1回も通していない state に
# 旧アドレスのまま残っている。旧アドレスを「state に無い」と数えて import すると
# moved の解決先が埋まった状態になり、次の plan が「移動先に既にインスタンスがある」で
# 落ちる。--moved-from で渡したアドレスも state 済みとして扱う。
#
#   tf_import_if_missing <dir> <アドレス> <import ID> [--moved-from <旧アドレス>]... <実体確認コマンド...>
tf_import_if_missing() {
  local dir="$1" address="$2" id="$3"
  shift 3

  local -a state_addresses=("$address")
  while [[ "${1:-}" == "--moved-from" ]]; do
    # 空のまま通すと grep -qxF "" が state list の空行に当たり、実体があるのに
    # 「state にあり」と判定して import を黙って飛ばす。set -u の生エラーに任せず
    # 他のガードと同じ文言で落とす。
    [[ -n "${2:-}" ]] || die "--moved-from に旧アドレスが指定されていません（${address} の呼び出しを確認してください）"
    state_addresses+=("$2")
    shift 2
  done

  # --dry-run は init を run 経由で飛ばすため、この後の state list が
  # 「Backend initialization required」で落ちる。die の文言は認証や backend 設定を
  # 疑わせるが、原因は init していないこと。新規クローンで all --dry-run を叩くと
  # 必ずここに当たるため、判定ごと飛ばす。
  if (( DRY_RUN )); then
    printf '\033[0;90m[ DRY ]\033[0m state 未 init のため import 判定を飛ばす: %s\n' "$address"
    return 0
  fi

  # state を読めないまま「state に無い」と判定すると import を試みることになる。
  # 取得失敗は判断できない状態なので止める。
  local state_list
  if ! state_list="$(terraform -chdir="$dir" state list)"; then
    die "state を読めませんでした: ${dir}（backend の設定と認証を確認してください）"
  fi

  local known
  for known in "${state_addresses[@]}"; do
    if grep -qxF -- "$known" <<<"$state_list"; then
      ok "state にあり: ${known}"
      return 0
    fi
  done

  # 実体確認の失敗をすべて「実体なし」と読むと、権限切れで import を飛ばし、apply が
  # `already exists` で落ちる。無い（NOT_FOUND）と読めないを分ける。
  local rc=0
  describe_run "$@" >/dev/null || rc=$?
  if (( rc == 4 )); then
    log "実体なし。apply が新規作成する: ${address}"
    return 0
  fi
  (( rc == 0 )) || die "${address} の実体を確かめられませんでした。import するかは決められていません（直前のエラーを確認してください。gcloud の認証と権限）"

  warn "実体はあるが state に無い: ${address}"
  log "import する: ${id}"
  tf_as "$CI_APPLY_SA" -chdir="$dir" import "$address" "$id" || return 1
  ok "import 完了: ${address}"
}

# ---------------------------------------------------------------- 再試行

# GCP は API 有効化と IAM 付与の反映が遅れるため、正しい設定でも初回だけ落ちる。
# 反映待ちだけが原因なら同じコマンドをもう一度流せば通る。
#
# 無条件の再試行はしない。原因不明の失敗を待ち時間で塗り潰し、
# 「たまに通る」状態を正常だと誤認させるため。既知のメッセージに限って再試行する。
#
# 収録した文言はいずれも GCP test 構築で実際に出たもの。
readonly TRANSIENT_PATTERNS='SERVICE_DISABLED|has not been used in project|Identity Pool does not exist|not authorized to act as service account|does not have serviceusage.services.use|The caller does not have permission'

#   retry_transient <ラベル> <試行回数> <コマンド...>
#
# 出力を tee で拾うためコマンドはパイプライン（＝サブシェル）で動く。
# 呼ぶ側の変数を書き換えるコマンドは渡せない。
retry_transient() {
  local label="$1" attempts="$2"
  shift 2

  # 全体をサブシェルで囲む。RETURN トラップは関数スコープを持たず、設定した関数を
  # 抜けた後もシェルに残って別の関数の return で発火する（set -u で unbound variable に
  # なる）。サブシェル内の EXIT トラップならスコープが閉じ、set +e の影響も漏れない。
  (
  logfile="$(mktemp -t "infra-gcp-retry-XXXXXX")"
  # 出力には state の一部が入る。サブシェルを抜けるときに必ず消す。
  trap 'rm -f "${logfile}"' EXIT
  attempt=1

  while :; do
    set +e
    "$@" 2>&1 | tee "$logfile"
    status="${PIPESTATUS[0]}"
    set -e

    (( status == 0 )) && exit 0

    if (( attempt >= attempts )); then
      err "${label}: ${attempts} 回試して通りませんでした"
      exit "$status"
    fi

    if ! grep -qE -- "$TRANSIENT_PATTERNS" "$logfile"; then
      err "${label}: 反映待ちが原因のパターンに一致しないため再試行しません"
      exit "$status"
    fi

    warn "${label}: 反映待ちが原因に見えます（${attempt}/${attempts}）。一致した文言:"
    grep -oE -- "$TRANSIENT_PATTERNS" "$logfile" | sort -u | sed 's/^/         /' >&2
    warn "${TRANSIENT_WAIT} 秒待って再試行します"
    sleep "$TRANSIENT_WAIT"
    attempt=$(( attempt + 1 ))
  done
  )
}

# ---------------------------------------------------------------- Terraform

# 書き込み先とロック先が同じ state を指していることを確認する。
#
# ずれると lock は成功するのに state のアップロードだけが 500 で落ちる。
# GitLab は不一致のロック ID に 409 ではなく 500 を返すため、
# Terraform 側には `Failed to upload state ... giving up after 3 attempt(s)`
# としか出ず、原因が分からないまま作成済みリソースが state に入らなくなる。
assert_tf_http_consistent() {
  local expected="${TF_HTTP_ADDRESS}/lock"

  [[ -n "$TF_HTTP_ADDRESS" ]] || die "TF_HTTP_ADDRESS が空です"

  if [[ "$TF_HTTP_LOCK_ADDRESS" != "$expected" || "$TF_HTTP_UNLOCK_ADDRESS" != "$expected" ]]; then
    err "state の書き込み先とロック先が食い違っています"
    err "  ADDRESS = ${TF_HTTP_ADDRESS}"
    err "  LOCK    = ${TF_HTTP_LOCK_ADDRESS}"
    err "  UNLOCK  = ${TF_HTTP_UNLOCK_ADDRESS}"
    die "このまま apply すると作成済みリソースを state に記録できなくなります"
  fi
}

# GitLab の HTTP backend 設定を環境変数で組み立てる。
#
# -backend-config="password=..." を使わないのは、その値が
# <root>/.terraform/terraform.tfstate に平文で保存されるため。
# TF_HTTP_* 経由なら backend キャッシュには何も書かれない。
#
# address は必ず local 変数に入れてから export する。1つの export 文で
# `export A="$x" B="$A/lock"` と書くと B には「1つ前の」A が展開され、
# ロック先だけが別の state を指す。ここをまとめて書き直さないこと。
tf_http_env() {
  local state_name="$1"
  local address="${GITLAB_API_URL}/projects/${GITLAB_PROJECT_ID}/terraform/state/${state_name}"

  export TF_HTTP_ADDRESS="$address"
  export TF_HTTP_LOCK_ADDRESS="${address}/lock"
  export TF_HTTP_UNLOCK_ADDRESS="${address}/lock"
  export TF_HTTP_LOCK_METHOD="POST"
  export TF_HTTP_UNLOCK_METHOD="DELETE"
  export TF_HTTP_RETRY_WAIT_MIN="5"
  export TF_HTTP_USERNAME="${GITLAB_USERNAME}"
  # TF_HTTP_PASSWORD は呼び出し元の環境から受け取る（スクリプトに書かない）

  assert_tf_http_consistent
}

# 読み取り用の terraform init。進捗は成功時は捨て、失敗したときだけ標準エラーに出す。
# 成功時の進捗を出すと画面が埋まり、"$(...)" の中から呼ばれると戻り値に混ざる。
# 失敗時まで捨てると、PAT 切れか backend の到達性かを読む手掛かりが消える。
tf_init_quiet() {
  local dir="$1" out
  if ! out="$(terraform -chdir="$dir" init -input=false -reconfigure 2>&1)"; then
    printf '%s\n' "$out" >&2
    return 1
  fi
}

# k8s 層の state のアドレス一覧を出す。"$(k8s_state_list)" || return 1 の形で呼ぶ。
# 読めなかったときは die する。空の一覧として返すと「apply していない」と区別できない。
k8s_state_list() {
  tf_http_env "$TF_STATE_K8S"
  tf_init_quiet "$TF_K8S_DIR" \
    || die "terraform init（${TF_K8S_DIR}）に失敗しました。TF_HTTP_PASSWORD（PAT）と ${GITLAB_API_URL} への到達性を確認してください"
  terraform -chdir="$TF_K8S_DIR" state list 2>/dev/null \
    || die "terraform state list（${TF_STATE_K8S}）の取得に失敗しました。apply の有無は判定できていません"
}

# 指定した SA になりすまして terraform を実行する。SA 名が空なら実行者のまま。
#
# GOOGLE_IMPERSONATE_SERVICE_ACCOUNT を export ではなく env で1コマンドずつ渡す。
# plan と apply で ID が変わるため、環境に残すと取り違える。
tf_as() {
  local sa="$1"
  shift
  if [[ -n "$sa" ]]; then
    run env GOOGLE_IMPERSONATE_SERVICE_ACCOUNT="$sa" terraform "$@"
  else
    run terraform "$@"
  fi
}

# plan を取り、destroy が 0 件であることを確認してから apply する。
#
#   tf_plan_and_apply <dir> <ラベル> [plan 用 SA] [apply 用 SA] [var-file]
#
# plan と apply で ID を分けるのは CI がそうしているため。plan ジョブは
# 閲覧権限しか持たない SA で動くので、apply SA で plan を通しても
# 「CI の plan ジョブでも通る」ことの確認にはならない。
#
# destroy を弾くのは、global 層が CI から apply されずドリフトを誰も検出できないため。
# 未マージブランチや古い state から流すと既存を壊し、次に別のブランチから
# 流した人がさらに巻き戻す。destroy が出た時点で必ず人間に判断させる。
#
# var-file は plan にだけ渡す。apply は plan ファイル（-out）から実行するため
# 変数は既にその中に焼き込まれており、apply 側に -var-file を渡す構文は無い。
tf_plan_and_apply() {
  local dir="$1" label="$2" plan_sa="${3:-}" apply_sa="${4:-}" var_file="${5:-}"
  local -a var_file_args=()
  [[ -n "$var_file" ]] && var_file_args=(-var-file="$var_file")

  # 全体をサブシェルで囲む。RETURN トラップは関数スコープを持たず、設定した関数を
  # 抜けた後もシェルに残って別の関数の return で発火する（set -u で unbound variable に
  # なる）。サブシェル内の EXIT トラップならスコープが閉じる。
  (
  plan_file="$(mktemp -t "infra-gcp-plan-XXXXXX")"
  # plan ファイルには state の中身が入る。サブシェルを抜けるときに消す。
  # destroy ゲートで止めたときだけ、確認できるように残す（下で trap を外す）。
  trap 'rm -f "${plan_file}"' EXIT

  log "${label} の plan を取得します（ID: ${plan_sa:-実行者}）"
  tf_as "$plan_sa" -chdir="$dir" plan -input=false -out="$plan_file" \
    ${var_file_args[@]+"${var_file_args[@]}"} || exit 1

  if (( DRY_RUN )); then
    warn "--dry-run のため apply しません"
    exit 0
  fi

  destroy_list="$(terraform -chdir="$dir" show -json "$plan_file" \
    | python3 -c '
import json, sys
plan = json.load(sys.stdin)
for c in plan.get("resource_changes", []):
    if "delete" in c["change"]["actions"]:
        print(c["address"])
')"

  if [[ -n "$destroy_list" ]]; then
    hr
    err "${label} の plan に destroy が $(printf '%s\n' "$destroy_list" | grep -c .) 件あります"
    err "既存リソースを壊す計画です。ブランチと state を確認してください"
    printf '%s\n' "$destroy_list" | sed 's/^/         /' >&2
    hr
    # 中身を確認できるように plan ファイルを残す。state が入っているので確認後に消すこと。
    trap - EXIT
    err "plan の詳細: terraform -chdir=${dir} show ${plan_file}"
    err "確認したら消すこと（state が入っています）: rm -f ${plan_file}"
    hr
    exit 1
  fi

  ok "${label}: destroy 0 件を確認しました"
  log "${label} を apply します（ID: ${apply_sa:-実行者}）"
  tf_as "$apply_sa" -chdir="$dir" apply -input=false "$plan_file"
  )
}
