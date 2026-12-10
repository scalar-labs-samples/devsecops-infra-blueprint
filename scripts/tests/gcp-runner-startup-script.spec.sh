#!/bin/bash
# terraform/modules/gcp/gitlab-runner/startup_script.sh.tpl の Runner 登録が
# 「Runner 単位で冪等」かつ「按分が毎起動追従する」ことを確認する。
# 使用方法: ./scripts/tests/gcp-runner-startup-script.spec.sh
#
# 前提: gcloud / gitlab-runner はスタブするため GCP 認証もトークンも不要。
# テンプレートのレンダリング検査（%{ for } の展開・呼び出し側のガード）には terraform が要る。
# REQUIRE_TERRAFORM=1 を渡すと、terraform が無い場合に skip ではなく失敗する（CI 用）。
#
# 直した不具合:
#   1. 旧実装は `grep -q "^\[\[runners\]\]" config.toml` で登録済みを一括判定していたため、
#      1本でも登録済みだと2本目以降が永久に登録されなかった。正常系（空の config.toml から
#      2本登録）だけでは再現しないため、「1本目だけ登録済み」から始めるケースを必ず含める。
#   2. --limit は register の引数なので、冪等判定で register をスキップした Runner には
#      届かなかった。既存 Runner の limit が古いまま残るケースを必ず含める。
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
TPL="${ROOT}/terraform/modules/gcp/gitlab-runner/startup_script.sh.tpl"

PRIMARY="my-infra-test-gitlab-runner-token"
EXTRA="other-project-gcp-test-runner-token"

pass=0
fail=0

# check がまるごと消えても spec は「0 failed」で緑になる。並行 MR の合流で
# 片側の check 群が丸ごと落ちる形が実際にあり（setup-gcp-test.spec.sh）、
# そのとき何も鳴らない。実行件数を固定して検出する。
# check を増減したらこの数も更新すること（7 の分は RENDER_CHECKS も）。
readonly EXPECTED_CHECKS=16
# 7（レンダリング検査）の check 数。terraform が無くて 7 を実行しなかったときは
# この分を「未実行」として件数に足す。
readonly RENDER_CHECKS=5
checks_run=0
render_not_run=0

# FAIL 行に出るのは check 名だけなので、同じ名前が 2 つあるとログからは
# どちらが落ちたか分からない。件数の固定と同じく実行時に検出して落とす。
check_names=""

check() {
  local name="$1" want="$2" got="$3"
  check_names+="${name}"$'\n'
  checks_run=$((checks_run + 1))
  if [ "$want" = "$got" ]; then
    printf 'ok   - %s\n' "$name"
    pass=$((pass + 1))
  else
    printf 'FAIL - %s\n       want: %s\n       got : %s\n' "$name" "$want" "$got"
    fail=$((fail + 1))
  fi
}

# ------------------------------------------------------------
# テンプレートから関数定義だけを取り出して評価する。
# ${...} は Terraform の補間なので、テンプレート変数を先に埋めてから読み込む。
# ------------------------------------------------------------
load_functions() {
  local src
  src=$(sed -n '/^read_token()/,/^}/p; /^register_runner()/,/^}/p; /^sync_runner_limits()/,/^}/p' "$TPL")
  # shellcheck disable=SC2016  # ${...} は Terraform の補間なので、展開せず literal で置換するのが目的
  src=${src//'${project_id}'/my-infra-test}
  # shellcheck disable=SC2016  # 同上
  src=${src//'${gitlab_url}'/https://gitlab.com/}
  # shellcheck disable=SC2016  # 同上
  src=${src//'${runner_limit}'/2}
  # shellcheck disable=SC1090  # 動的生成した関数定義を読み込むのが目的
  eval "$src"
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export PATH="${WORK}/bin:${PATH}"
mkdir -p "${WORK}/bin"

# gcloud スタブ: TOKENS ディレクトリに <secret_id> があればその中身を返す。
cat > "${WORK}/bin/gcloud" <<'STUB'
#!/bin/bash
secret=""
for arg in "$@"; do
  case "$arg" in
    --secret=*) secret="${arg#--secret=}" ;;
  esac
done
if [ -f "${TOKENS}/${secret}" ]; then
  cat "${TOKENS}/${secret}"
  exit 0
fi
exit 1
STUB

# gitlab-runner スタブ: register されたトークンを config.toml へ追記する。
# 本物と同じく limit と [runners.docker] サブテーブルまで書く（sync_runner_limits の検査に要る）。
cat > "${WORK}/bin/gitlab-runner" <<'STUB'
#!/bin/bash
[ "${1:-}" = "register" ] || exit 0
token=""
limit=""
while [ $# -gt 0 ]; do
  [ "$1" = "--token" ] && token="$2"
  [ "$1" = "--limit" ] && limit="$2"
  shift
done
{
  echo '[[runners]]'
  echo "  token = \"${token}\""
  [ -n "$limit" ] && echo "  limit = ${limit}"
  echo '  [runners.docker]'
  echo '    image = "alpine:latest"'
} >> "$CONFIG_TOML"
echo "${token}|limit=${limit}" >> "${REGISTERED_LOG}"
STUB
chmod +x "${WORK}/bin/gcloud" "${WORK}/bin/gitlab-runner"

load_functions

# 関数の外（テンプレート本体）で定義される変数。register_runner から参照される。
# shellcheck disable=SC2034  # eval で読み込んだ read_token / register_runner の中から参照される
GCLOUD_ERR=$(mktemp)
# shellcheck disable=SC2034  # eval で読み込んだ register_runner の中から参照されるため静的には見えない
RESTART_HINT="gcloud compute instances stop my-infra-test-gitlab-runner --zone asia-northeast1-a --project my-infra-test && gcloud compute instances start my-infra-test-gitlab-runner --zone asia-northeast1-a --project my-infra-test"

# 1 シナリオ = 1 作業ディレクトリ。config.toml と登録ログを作り直す。
setup_case() {
  local dir="${WORK}/$1"
  rm -rf "$dir"
  mkdir -p "$dir" "$dir/tokens"
  export TOKENS="$dir/tokens"
  export CONFIG_TOML="$dir/config.toml"
  export REGISTERED_LOG="$dir/registered.log"
  : > "$CONFIG_TOML"
  : > "$REGISTERED_LOG"
}

registered_count() { wc -l < "$REGISTERED_LOG" | tr -d ' '; }

# ------------------------------------------------------------
# 1. 空の config.toml から2本とも登録される
# ------------------------------------------------------------
setup_case fresh
echo -n "glrt-primary" > "${TOKENS}/${PRIMARY}"
echo -n "glrt-extra"   > "${TOKENS}/${EXTRA}"
register_runner "$PRIMARY" >/dev/null 2>&1
register_runner "$EXTRA"   >/dev/null 2>&1
check "空の config.toml から2本登録される" "2" "$(registered_count)"

# ------------------------------------------------------------
# 2. 1本目だけ登録済みの状態から2本目が登録される（旧実装が落ちていたケース）
# ------------------------------------------------------------
setup_case one-registered
echo -n "glrt-primary" > "${TOKENS}/${PRIMARY}"
echo -n "glrt-extra"   > "${TOKENS}/${EXTRA}"
printf '[[runners]]\n  token = "glrt-primary"\n' > "$CONFIG_TOML"
register_runner "$PRIMARY" >/dev/null 2>&1
register_runner "$EXTRA"   >/dev/null 2>&1
check "1本目が登録済みでも2本目が登録される" "glrt-extra|limit=2" "$(cat "$REGISTERED_LOG")"

# ------------------------------------------------------------
# 3. 2本とも登録済みなら register を呼ばない（再起動のたびに増えない）
# ------------------------------------------------------------
setup_case both-registered
echo -n "glrt-primary" > "${TOKENS}/${PRIMARY}"
echo -n "glrt-extra"   > "${TOKENS}/${EXTRA}"
printf '[[runners]]\n  token = "glrt-primary"\n[[runners]]\n  token = "glrt-extra"\n' > "$CONFIG_TOML"
register_runner "$PRIMARY" >/dev/null 2>&1
register_runner "$EXTRA"   >/dev/null 2>&1
check "2本とも登録済みなら register を呼ばない" "0" "$(registered_count)"

# ------------------------------------------------------------
# 4. 追加分のトークンが未登録でも primary は登録され、終了コードは 0
# ------------------------------------------------------------
setup_case extra-missing
echo -n "glrt-primary" > "${TOKENS}/${PRIMARY}"
register_runner "$PRIMARY" >/dev/null 2>&1
register_runner "$EXTRA" >/dev/null 2>&1
rc=$?
check "追加分のトークンが無くても primary は登録される" "glrt-primary|limit=2" "$(cat "$REGISTERED_LOG")"
check "追加分のトークンが無くても終了コードは 0" "0" "$rc"

# ------------------------------------------------------------
# 5. Secret を読めないときに gcloud のエラーがログに残る（未登録と権限不足を切り分けるため）
# ------------------------------------------------------------
setup_case unreadable
out=$(register_runner "$EXTRA" 2>&1)
check "Secret を読めないとき gcloud の出力がログに残る" "1" "$(printf '%s' "$out" | grep -c 'gcloud said:')"
check "Secret を読めなくても register は呼ばれない" "0" "$(registered_count)"

# ------------------------------------------------------------
# 6. 登録済み Runner の limit が runner_limit に追従する
#    （register は冪等判定でスキップされるため、--limit だけでは古い値が残る）
# ------------------------------------------------------------
setup_case limit-drift
# 1本目は --limit が無かった頃に登録されたエントリ、2本目は古い按分のまま
printf '[[runners]]\n  token = "glrt-primary"\n  [runners.docker]\n    image = "alpine:latest"\n[[runners]]\n  token = "glrt-extra"\n  limit = 9\n' > "$CONFIG_TOML"
sync_runner_limits 2
check "登録済みの Runner にも limit が入る" "2" "$(grep -c '^  limit = 2$' "$CONFIG_TOML")"
check "古い limit が残らない" "0" "$(grep -c 'limit = 9' "$CONFIG_TOML")"
check "[runners.docker] サブテーブルを壊さない" "1" "$(grep -c 'image = "alpine:latest"' "$CONFIG_TOML")"

setup_case limit-fresh
echo -n "glrt-primary" > "${TOKENS}/${PRIMARY}"
register_runner "$PRIMARY" >/dev/null 2>&1
sync_runner_limits 2
check "register 直後に sync しても limit が二重にならない" "1" "$(grep -c '^  limit = ' "$CONFIG_TOML")"

# ------------------------------------------------------------
# 7. テンプレートをレンダリングして、関数の「外側」を検査する
#    （%{ for } の展開・primary 呼び出しのガード・sync の呼び出し・bash 構文）
# ------------------------------------------------------------
if ! command -v terraform >/dev/null 2>&1; then
  if [ "${REQUIRE_TERRAFORM:-0}" = "1" ]; then
    printf 'FAIL - terraform が無いためレンダリング検査を実行できない（REQUIRE_TERRAFORM=1）\n'
    fail=$((fail + 1))
    render_not_run=$RENDER_CHECKS
  else
    render_not_run=$RENDER_CHECKS
    printf 'skip - terraform が無いため 7 をスキップ（関数の外側は未検査。CI は REQUIRE_TERRAFORM=1 で回す）\n'
  fi
else
  render_dir="${WORK}/render"
  mkdir -p "$render_dir"
  cat > "${render_dir}/main.tf" <<EOF
output "rendered" {
  value = templatefile("${TPL}", {
    project_id                    = "my-infra-test"
    environment                   = "test"
    gitlab_url                    = "https://gitlab.com/"
    gitlab_runner_version         = "17.7.1"
    zone                          = "asia-northeast1-a"
    instance_name                 = "my-infra-test-gitlab-runner"
    runner_token_secret_id        = "${PRIMARY}"
    concurrent_jobs               = 4
    runner_limit                  = 2
    extra_runner_token_secret_ids = ["${EXTRA}"]
  })
}
EOF
  (
    cd "$render_dir" || exit 1
    terraform init -backend=false -input=false >/dev/null 2>&1 &&
      terraform apply -auto-approve -input=false >/dev/null 2>&1 &&
      terraform output -raw rendered > rendered.sh
  )
  if [ -f "${render_dir}/rendered.sh" ]; then
    rendered="${render_dir}/rendered.sh"
    check "追加分の register_runner が展開される" \
      "1" "$(grep -c "^register_runner \"${EXTRA}\" || echo \"WARN:" "$rendered")"
    # primary を素で呼ぶと register 失敗時に set -e が走り、相乗り分の登録も
    # limit / concurrent の追従も config.toml の権限設定も実行されない。
    check "primary の register が || で受けられている" \
      "1" "$(grep -c "^register_runner \"${PRIMARY}\" || echo \"ERROR:" "$rendered")"
    check "按分の追従が呼ばれている" "1" "$(grep -c '^sync_runner_limits "2"$' "$rendered")"
    check "reset ではなく stop / start を案内している" "0" "$(grep -c 'instances reset' "$rendered")"
    bash -n "$rendered" 2>/dev/null
    check "レンダリング結果が bash として構文エラーにならない" "0" "$?"
  else
    printf 'FAIL - テンプレートのレンダリングに失敗した\n'
    fail=$((fail + 1))
    render_not_run=$RENDER_CHECKS
  fi
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"

# ロケールを固定する。macOS の sort / uniq は UTF-8 ロケールだと別の日本語文字列を
# 同一視し、重複が無くても ERROR になる。
duplicated="$(printf '%s' "$check_names" | LC_ALL=C sort | LC_ALL=C uniq -d)"
if [ -n "$duplicated" ]; then
  # メッセージに FAIL の語を入れない。mutation 側が FAIL 行を数えて件数を報告するため。
  printf 'ERROR - check 名が重複している。落ちた行に出るのは名前だけなので、どちらの check か分からない\n'
  printf '%s\n' "$duplicated" | sed 's/^/       /'
  exit 1
fi

# 7 を実行できなかった分（terraform 無し・レンダリング失敗）は未実行として足す。
# 失敗のほうは上で FAIL を出して fail を数えているので、ここでは件数だけ合わせる。
if [ $((checks_run + render_not_run)) -ne "$EXPECTED_CHECKS" ]; then
  printf 'ERROR - check の実行数が想定と違う（実行 %d 件 + 7 の未実行 %d 件 / 期待 %d 件）\n' \
    "$checks_run" "$render_not_run" "$EXPECTED_CHECKS"
  echo "check を増減したなら EXPECTED_CHECKS を更新すること。減っているなら、合流で check が落ちた可能性がある。"
  exit 1
fi
[ "$fail" -eq 0 ]
