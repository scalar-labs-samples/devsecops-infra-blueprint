#!/bin/bash
# setup-gcp-test のガードをわざと1つずつ壊し、setup-gcp-test.spec.sh が気づくかを確かめる。
#
# 使用方法:
#   ./scripts/tests/setup-gcp-test.mutation.sh                   全変異を適用して spec を回す
#   MUTATION_JOBS=1 ./scripts/tests/setup-gcp-test.mutation.sh   直列（1 shard として同じ経路を通る）
#   ./scripts/tests/setup-gcp-test.mutation.sh --anchors         置換対象がちょうど 1 箇所かだけ見る（数秒）
#   ./scripts/tests/setup-gcp-test.mutation.sh --match '--help'  名前にその文字列を含む変異だけ spec を回す
#   ./scripts/tests/setup-gcp-test.mutation.sh --diff-base <コミット>
#                                 そのコミットから変わったファイルを対象にする変異だけ spec を回す
#
# --match は直したガードの検出力を数分で確かめるためのもの。件数の照合（EXPECTED_MUTATIONS）を
# 飛ばすので、MR に出す前の確認の代わりにはならない。置換対象の検査は全変異に対して行う。
#
# --diff-base は、CI の setup_test_mutation_gcp が MR の merge base・push 前の main の先頭を渡す。
# 基準から作業ツリーまでに変わった
# ファイルを対象にする変異だけを回す（追跡外の新規ファイルは git diff に出ないので入らない）。
# FULL_RUN_PATHS のファイルが変わっていたとき、差分を取れなかったとき（値が空・すべて 0・
# clone に無い・git が無い）、基準が HEAD と同じで差分が無いときは全件に倒す。どちらになったかと理由はログの先頭に出す。
# 置換対象の検査は --match と同じく全変異に対して行う。
#
# --anchors は spec を1回も回さない。ガードの検出力は見ないので、full の代わりにはならない。
# full も spec を回す前に同じ検査を通す（1 箇所でない変異があれば、複製も spec も始めずに落ちる）。
# 使い分け:
#   コメント / 書式だけを触った  → --anchors（置換対象が消えていないことの確認で足りる）
#   ガード・spec・変異を足し引き → full（検出力そのものが変わるため）
#
# full は変異ごとに spec を丸ごと回すため直列だと十数分かかる。変異は実ファイルを書き換える
# ので同じツリーでは並列に回せない（別の spec が変異中のファイルを読んで落ちる）。そこで
# 親はリポジトリを一時ディレクトリへ複製し、複製側の自分自身を --shard で起動して結果を
# 合算する。本ツリーは読むだけなので、実行中に編集しても巻き戻らないし、途中で
# kill しても変異が残らない（ただし複製は開始時のスナップショットなので、途中の編集は
# その回の対象にならない）。--anchors はファイルを一切書き換えず、並列化もしない。
#
# 複製は tar の除外（.git / .claude / .terraform）以外をそのまま取り込むため、.gitignore
# された追跡外のローカルファイルも ${TMPDIR} に本数ぶんコピーされる（CI は clean checkout
# なので該当しない）。実害は正常終了時の rm -rf で消える一時ファイルの複製に留まる。
#
# 前提: 外部コマンドは spec 側でスタブされるため GCP 認証は不要
#
# テストは「通るように書く」ことができてしまう。それではガードが本当に効いて
# いるか分からないため、ガードを1つずつ壊してテストが FAIL になることを見る。
# 壊したのにテストが通った箇所（MISS）は、そのテストが何も見ていないということ。
#
# shard は自分の複製の対象ファイルを一時的に書き換えるが、終了時に必ず元へ戻す。
# 置換対象はスクリプトの中身そのものなので、変数を展開させてはいけない。
# 単引用符は意図したものなので、ファイル全体で SC2016 を止める。
# shellcheck disable=SC2016
set -uo pipefail

# 打ち間違いを黙って full 実行にしない。
# --shard / --result は親が複製側の自分自身を起動するための内部フラグ。手で渡すと複製ではなく
# 「そのスクリプトが置かれているツリー」を書き換える。shard の終了コードは「完走したか」だけを
# 表し、見逃しの有無は表さない（判定は親が全 shard を合算して行う）。
ANCHORS_ONLY=0
MUTATION_MATCH=""
SHARD_SPEC=""
RESULT_FILE=""
DIFF_MODE=0
DIFF_BASE=""
CHANGED_FILE=""
while (( $# > 0 )); do
  case "$1" in
    --anchors) ANCHORS_ONLY=1; shift ;;
    --match)
      # 空文字は全件に一致し、件数の照合だけが黙って外れる。値を必須にする。
      [[ -n "${2:-}" ]] || { echo "ERROR: --match には変異の名前に含まれる文字列が必要です" >&2; exit 2; }
      MUTATION_MATCH="$2"; shift 2 ;;
    --diff-base)
      # 値の空は受け付ける（CI の変数が無いときに空で渡ってくる。差分を取れないので全件に倒す）。
      # 値そのものが無いのは呼び出し側の書き間違いなので落とす。
      (( $# >= 2 )) || { echo "ERROR: --diff-base には基準のコミットが必要です（空なら全件に倒します）" >&2; exit 2; }
      # - で始まる値は git がオプションとして読む。
      [[ "$2" != -* ]] || { echo "ERROR: --diff-base の値が - で始まっています（${2}）" >&2; exit 2; }
      DIFF_MODE=1; DIFF_BASE="$2"; shift 2 ;;
    --shard|--result|--changed)
      if [[ -z "${2:-}" ]]; then
        echo "ERROR: $1 には値が必要です" >&2; exit 2
      fi
      case "$1" in
        --shard) SHARD_SPEC="$2" ;;
        --result) RESULT_FILE="$2" ;;
        --changed) CHANGED_FILE="$2" ;;
      esac
      shift 2 ;;
    *) echo "不明な引数: $1（使えるのは --anchors / --match 文字列 / --diff-base コミット / --shard i/N / --result FILE）" >&2; exit 2 ;;
  esac
done
readonly ANCHORS_ONLY MUTATION_MATCH DIFF_MODE DIFF_BASE

# 絞り方を重ねると、どちらで何件になったのかがログから読めない。--anchors は spec を回さないので
# 絞る意味が無い。
if (( DIFF_MODE )); then
  [[ -z "$MUTATION_MATCH" ]] || { echo "ERROR: --diff-base と --match は併用できません" >&2; exit 2; }
  (( ! ANCHORS_ONLY )) || { echo "ERROR: --diff-base と --anchors は併用できません" >&2; exit 2; }
fi

SHARD_INDEX=0
SHARD_TOTAL=0
if [[ -n "$SHARD_SPEC" ]]; then
  # 形を検査して落とす。読めない値を既定値に丸めると、担当が空になった shard が 1 件も
  # 変異を回さないまま「完走」し、原因が件数ガードの数字にしか出なくなる。
  if [[ ! "$SHARD_SPEC" =~ ^[1-9][0-9]*/[1-9][0-9]*$ ]]; then
    echo "ERROR: --shard は i/N の形で指定してください（${SHARD_SPEC}）" >&2; exit 2
  fi
  SHARD_INDEX="${SHARD_SPEC%%/*}"
  SHARD_TOTAL="${SHARD_SPEC##*/}"
  (( SHARD_INDEX <= SHARD_TOTAL )) || { echo "ERROR: --shard の i は N 以下にしてください（${SHARD_SPEC}）" >&2; exit 2; }
  (( ANCHORS_ONLY )) && { echo "ERROR: --anchors は並列化しないので --shard と併用できません" >&2; exit 2; }
  [[ -n "$RESULT_FILE" ]] || { echo "ERROR: --shard には --result が必要です（判定は親が結果ファイルから行います）" >&2; exit 2; }
  # 差分は親が 1 回だけ取って --changed で渡す。複製には .git が無いので shard では取れない。
  (( ! DIFF_MODE )) || { echo "ERROR: --shard には --diff-base ではなく --changed を渡してください" >&2; exit 2; }
elif [[ -n "$RESULT_FILE" || -n "$CHANGED_FILE" ]]; then
  # --result だけ渡すと親モードで走って結果ファイルはどこにも書かれない。
  # --changed だけ渡すと親モードで走って黙って全件になる。
  echo "ERROR: --result / --changed は --shard と一緒に指定してください" >&2; exit 2
fi

# 差分で絞るときに見る、変わったファイルの一覧（1 行 1 つ）。親は resolve_diff で、shard は
# 親が書いた --changed のファイルから埋める。DIFF_FILTER が 1 のときだけ try が絞る。
DIFF_FILTER=0
DIFF_CHANGED=""
DIFF_FULL_REASON=""
if [[ -n "$CHANGED_FILE" ]]; then
  # 読めないのを空（= 0 件）に丸めると、shard が何も回さずに完走し、件数の食い違いとしか出ない。
  DIFF_CHANGED="$(cat -- "$CHANGED_FILE")" || { echo "ERROR: --changed の ${CHANGED_FILE} を読めませんでした" >&2; exit 2; }
  DIFF_FILTER=1
fi

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
SPEC="${HERE}/setup-gcp-test.spec.sh"
# 複製したツリーの中の同じ 2 本を起動するため、リポジトリ相対の位置で持つ。
TESTS_REL="scripts/tests"
SELF_NAME="$(basename "$0")"
SPEC_NAME="$(basename "$SPEC")"

TARGETS=(
  scripts/setup-gcp-test.sh
  scripts/setup-gcp-test/lib/config.sh
  scripts/setup-gcp-test/preflight.sh
  scripts/setup-gcp-test/bootstrap-global.sh
  scripts/setup-gcp-test/bootstrap-runner-token.sh
  scripts/setup-gcp-test/bootstrap-alert-token.sh
  scripts/setup-gcp-test/verify-runner.sh
  scripts/setup-gcp-test/apply-infra.sh
  scripts/setup-gcp-test/put-vault-secrets.sh
  scripts/setup-gcp-test/create-db-roles.sh
  scripts/setup-gcp-test/register-analytics-datasource.sh
  scripts/setup-gcp-test/apply-kong.sh
  scripts/setup-gcp-test/put-kubecost-alerts.sh
  scripts/setup-gcp-test/enable-schedules.sh
  scripts/setup-gcp-test/enable-scc.sh
  scripts/setup-gcp-test/delegate-dns.sh
  scripts/setup-gcp-test/init-vault.sh
  scripts/setup-gcp-test/apply-kubernetes-ci.sh
  # module.kubecost の state アドレスの写し元。
  terraform/modules/kubernetes/kubecost/main.tf
  # ステップではないが、SA 名と JWT の寿命という「Vault に受理される条件」を持つ。
  scripts/setup-gcp-test/vault-login-jwt.sh
  scripts/setup-gcp-test/lib/common.sh
  # spec は「この検査が起動する条件」も見る。CI 定義自体を壊して確かめる。
  .gitlab-ci.yml
  # スクリプトが写している名前（keyring / 鍵 / VM 名）の写し元。
  terraform/modules/gcp/kms/main.tf
  terraform/modules/gcp/gitlab-runner/main.tf
  # Secret 名を tfvars に書き戻す変異で使う。
  terraform/environments/gcp/test/infra/terraform.tfvars
  # infra と project_id / region をずらす変異で使う。
  terraform/environments/gcp/test/kubernetes/terraform.tfvars
  # prevent_destroy の被覆はコメントではなく走査で見る。付け忘れを作って確かめる。
  terraform/global/gcp/main.tf
  # bound_service_accounts の単一ソース化を書き戻す変異で使う。module.kubernetes_vault の
  # 有無を state list から見る前提確認を外す変異でも同じファイルを使う。
  terraform/environments/gcp/test/kubernetes/main.tf
  # master_username の default（dbadmin）を写している照合の変異で使う。
  terraform/modules/gcp/database/variables.tf
  # pods/portforward の RBAC を消す変異で使う。
  terraform/environments/gcp/test/kubernetes/ci-plan-rbac.tf
  # apply-kong.sh が待つ Control Plane のオブジェクト名の写し元。
  kubernetes/test/kong/components/konnect/control-plane.yaml
  # provider 側の vault_version_override を外す変異で使う。
  terraform/environments/gcp/test/kubernetes/providers.tf
  # Vault の role 名の写し（aud の導出元）を片方だけ改名する変異で使う。
  terraform/modules/gcp/vault-auth/main.tf
  # CLI の Pod のラベル（NetworkPolicy の podSelector）の照合で、モジュールと AWS 側をずらす変異で使う。
  terraform/modules/kubernetes/scalardb-analytics/main.tf
  scripts/setup-test.sh
  # spec 自身。check がまるごと落ちても緑にならないことを確かめる。
  scripts/tests/setup-gcp-test.spec.sh
)

# 変えたら --diff-base でも全件を流すファイル。変異が検知されるかは壊したファイルだけでなく、
# spec が読んで実行するもの全部で決まる。ここにあるファイルを変えると、別のファイルに当てた
# 変異の検知まで変わりうる。末尾が / のものはその配下すべて。
# 基本の 4 つ（spec・変異テスト本体・入口・lib/）に、spec と入口が source /
# 起動する共通処理 4 つ（fake-gitlab.sh・fake-gitlab.py・gitlab-runner.sh・gitlab_runner.py）と、
# 入口が流すが TARGETS に無いステップ 2 つ（enable-apis.sh・verify-impersonation.sh）を足している。
# 線引き: spec が実行するコード（source するもの・それが python3 などで起動する本体・入口の
# ステップ・ステップが起動する補助）は、TARGETS に無ければここに載せる。scripts/setup-gcp-test/
# と scripts/lib/ の .sh・.py は、TARGETS・ここ・下の DIFF_COVERAGE_EXEMPT のどれかに在ることを
# spec が確かめる（新しく足したファイルは既定で落ちる）。実在も spec が確かめる。
# spec が読むだけのデータは載せない。TARGETS 外の terraform・tfvars・マニフェストに加え、
# TARGETS に在る写し元（kms/main.tf・control-plane.yaml・tfvars など）も意図して載せていない。
# 写し元だけを変えた MR では、写し元に当てた変異だけが選ばれ、照合する側のスクリプトに当てた
# 変異は選ばれない（ずらせば spec の照合が普通は落ちるので、setup_test_spec で止まることが多い）。
# 載せると、それらを触る MR がほぼすべて全件に倒れる。それを変えた MR は差分の変異だけで
# 緑になりうるので、全件の実行で拾う（.gitlab-ci.yml の setup_test_mutation_full。平日 22:30 の定期実行）。
FULL_RUN_PATHS=(
  # 検査そのもの。緩めればどの変異も見逃しうる。
  scripts/tests/setup-gcp-test.spec.sh
  # spec が source する偽の GitLab と、それが起動する本体。
  scripts/tests/fake-gitlab.sh
  scripts/tests/fake-gitlab.py
  # 変異の定義と、変異を当てる仕組みそのもの。
  scripts/tests/setup-gcp-test.mutation.sh
  # 全ステップの入口（オーケストレータ）。
  scripts/setup-gcp-test.sh
  # 全ステップが読む共通処理。入口と spec の両方が source する。
  scripts/setup-gcp-test/lib/
  scripts/lib/gitlab-runner.sh
  # gitlab-runner.sh が python3 で起動する実体。入口の lib/common.sh が glr_read_config 経由で
  # read-config を呼び、spec はその入口を流す。
  scripts/lib/gitlab_runner.py
  # 入口が毎回流すが、変異の対象（TARGETS）に無いステップ。
  scripts/setup-gcp-test/enable-apis.sh
  scripts/setup-gcp-test/verify-impersonation.sh
)

# scripts/setup-gcp-test/ と scripts/lib/ に在るが、GCP の spec が実行しないコード。変えても
# どの変異の検知も変わらないので、TARGETS にも FULL_RUN_PATHS にも載せない。spec が、実在することと、
# TARGETS・FULL_RUN_PATHS のコードから名前で参照されていないことを確かめる（参照されたら載せ替える）。
# shellcheck disable=SC2034  # spec が awk で読む一覧で、このスクリプトからは参照しない
DIFF_COVERAGE_EXEMPT=(
  # AWS の chaos-test.sh・overnight-test.sh が使う。
  scripts/lib/aws-fis.sh
  # chaos-test.sh・overnight-test.sh・check-kong-slo-contract.sh が使う。
  scripts/lib/kong-slo.sh
)

# 変わったファイルの一覧（1 行 1 つ）に FULL_RUN_PATHS のものがあれば、最初の 1 つを出して 0 を返す。
#   full_run_hit <変わったファイルの一覧>
full_run_hit() {
  local f p
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    for p in "${FULL_RUN_PATHS[@]}"; do
      if [[ "$f" == "$p" || ( "$p" == */ && "$f" == "$p"* ) ]]; then
        printf '%s' "$f"
        return 0
      fi
    done
  done <<<"$1"
  return 1
}

# 変異の対象ファイルが、変わったファイルの一覧（1 行 1 つ）に完全一致で在るか。try が絞るときに使う。
#   diff_selects <変わったファイルの一覧> <対象ファイル>
diff_selects() {
  [[ $'\n'"$1"$'\n' == *$'\n'"$2"$'\n'* ]]
}

# 基準が HEAD と同じコミットで、差分も空か。CI では渡す変数の取り違え（CI_COMMIT_SHA を渡す、
# HEAD を既定値にする）でしか起きない。MR には 1 コミット以上あり、push の前後は別のコミット。
# 正しい 0 件と見分けられないので、resolve_diff はこれを全件に倒す。手元の --diff-base HEAD は、
# コミット前の変更があれば差分が空でないので絞る側のまま。git に触れないので自己診断で毎回見る。
#   diff_is_vacuous <変わったファイルの一覧> <基準のコミットの SHA> <HEAD の SHA>
diff_is_vacuous() {
  [[ -z "$1" && "$2" == "$3" ]]
}

# 差分の基準から、変異を絞るか全件に倒すかを決める。絞るときは DIFF_CHANGED に変わったファイルを
# 入れて DIFF_FILTER=1 にし、全件に倒すときは DIFF_FULL_REASON に理由を入れる。
# 「差分が空だった」と「差分を取れなかった」を同じ扱いにしない。空は絞った結果の 0 件で、
# 取れなかったときは必ず全件に倒す（見逃しより遅い方を選ぶ）。
# 比べる先は HEAD ではなく作業ツリー。CI では同じもので、手元ではコミット前の変更も入る
# （変異テストが複製するのも作業ツリー）。追跡外の新規ファイルは入らない（git add すれば入る）。
# リポジトリは自己診断が一時リポジトリを渡すためのもので、本番の呼び出しは省く（ROOT）。
#   resolve_diff <基準のコミット> [リポジトリ]
resolve_diff() {
  local base="$1" repo="${2:-$ROOT}" out err hit rc=0
  DIFF_FILTER=0; DIFF_CHANGED=""; DIFF_FULL_REASON=""
  if [[ -z "$base" ]]; then
    DIFF_FULL_REASON="基準のコミットが空です（CI の変数が無い）"
    return 0
  fi
  if [[ "$base" =~ ^0+$ ]]; then
    DIFF_FULL_REASON="基準のコミットがすべて 0 です（新しいブランチの最初の push など）"
    return 0
  fi
  if ! command -v git >/dev/null 2>&1; then
    DIFF_FULL_REASON="git コマンドがありません"
    return 0
  fi
  # 「clone に無い」と「git リポジトリでない」はどちらも全件に倒すが、直す場所が違うので
  # git の文言をそのまま理由に付ける。読めない基準と、絞る側の経路は、git があるときだけ
  # 一時リポジトリで自己診断する（git diff の失敗の分岐は作れないので入れていない）。
  if ! err="$(git -C "$repo" cat-file -e "${base}^{commit}" 2>&1)"; then
    DIFF_FULL_REASON="基準のコミット ${base} を読めません（GIT_DEPTH の外か、存在しない）: ${err%%$'\n'*}"
    return 0
  fi
  out="$(git -C "$repo" diff --name-only --no-renames "$base" --)" || rc=$?
  if (( rc != 0 )); then
    DIFF_FULL_REASON="git diff が終了コード ${rc} で失敗しました"
    return 0
  fi
  # rev-parse が両方落ちると空どうしで一致し、全件に倒れる（安全側）。
  if diff_is_vacuous "$out" \
      "$(git -C "$repo" rev-parse -q --verify "${base}^{commit}" 2>/dev/null)" \
      "$(git -C "$repo" rev-parse -q --verify HEAD 2>/dev/null)"; then
    DIFF_FULL_REASON="基準のコミット ${base} が HEAD と同じで、差分がありません（CI の変数の取り違えの可能性）"
    return 0
  fi
  if hit="$(full_run_hit "$out")"; then
    DIFF_FULL_REASON="${hit} が変わっています（FULL_RUN_PATHS）"
    return 0
  fi
  DIFF_CHANGED="$out"
  DIFF_FILTER=1
}

# バックアップ名はパスから作る。basename にすると modules/gcp/kms/main.tf と
# modules/gcp/gitlab-runner/main.tf が同じ名前になり、restore が別のファイルを
# 書き戻す（テストは緑のまま実ファイルが壊れて残る）。
restore() {
  local t
  # バックアップを持たないモード（--anchors と親）では戻すものが無い。ここで吸収して、
  # 呼び出し側をモードで分けない。
  [[ -n "$BACKUP" ]] || return 0
  for t in "${TARGETS[@]}"; do
    cp "${BACKUP}/${t//\//_}" "${ROOT}/${t}"
  done
}
# バックアップを持つのは shard だけ。--anchors は置換対象の有無しか見ないので不要で
# （張ると、書き換えないモードなのに終了時に開始時点の内容で上書きすることになり、並行して
# 行った編集が巻き戻る）、親は複製の中でしか変異しないので本ツリーのバックアップを持たない。
BACKUP=""
if [[ -n "$SHARD_SPEC" ]]; then
  # 親の RUN_DIR と同じ prefix にする。親が SIGKILL されて shard もプロセスグループごと
  # 死ぬと EXIT trap が走らずここが残るため、名前で見分けられる必要がある
  # （テンプレート無しの mktemp -d だと /tmp/tmp.XXXXXXXX になり掃除対象と分からない）。
  BACKUP=$(mktemp -d "${TMPDIR:-/tmp}/setup-gcp-test-mutation-backup.XXXXXX")
  for t in "${TARGETS[@]}"; do cp "${ROOT}/${t}" "${BACKUP}/${t//\//_}"; done
fi

RUN_DIR=""
RESULTS=""
SHARD_PIDS=()

# 複製と起動した shard を残さない。親を SIGKILL したときだけはここも走らないので、
# 複製は ${TMPDIR} の setup-gcp-test-mutation* に残る（名前で見分けられるようにしている）。
# shellcheck disable=SC2329  # trap から呼ぶため、直接の呼び出しは無い
cleanup() {
  local pid
  for pid in ${SHARD_PIDS[@]+"${SHARD_PIDS[@]}"}; do kill "$pid" 2>/dev/null; done
  restore
  [[ -n "$BACKUP" ]] && rm -rf "$BACKUP"
  [[ -n "$RUN_DIR" ]] && rm -rf "$RUN_DIR"
  [[ -n "${selftest_repo:-}" ]] && rm -rf "$selftest_repo"
  return 0
}
trap cleanup EXIT
# EXIT の trap は signal で終わったときには走らない。Ctrl-C / kill を exit に変えて、
# 複製と shard の後片付けを必ず cleanup に通す。
trap 'exit 130' INT
trap 'exit 143' TERM

# ------------------------------------------------------------ 親モードの並列実行

# 2 vCPU での実測は 1 並列 4.9 秒/本、2 並列 2.6 秒/本、4 並列 1.9 秒/本、6 並列 2.6 秒/本。
# spec 1 本の CPU 使用率が約 47%（残りはプロセス起動待ち）なのでコア数までは伸びるが、
# 大きく超えると落ちる。CI は 2 vCPU なので .gitlab-ci.yml 側で 4 を明示している。
detect_jobs() {
  local n
  n="$(nproc 2>/dev/null)" || n=""
  [[ -n "$n" ]] || n="$(sysctl -n hw.ncpu 2>/dev/null)" || n=""
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || n=2
  (( n > 8 )) && n=8
  printf '%s' "$n"
}

# 複製元は tar で 1 回だけ固める。shard ごとに cp すると、走っている間に作業ツリーを
# 編集した場合に shard が別の中身を見る（原因の分からない差になる）。除外しないと
# 主リポジトリの .claude（18 GB）や .terraform を抱え込む。除外を誤って spec が読む
# ファイルが欠けた場合は、下の baseline が落ちて分かる。
snapshot_tree() {
  ( cd "$ROOT" && tar -cf "$1" \
      --exclude=./.git --exclude=./.claude \
      --exclude=./.terraform --exclude='*/.terraform' . )
}

# 複製を作り、変異前の spec が通ることを確かめてから shard を起動し、結果ファイルを
# 検収して $RESULTS に集める。判定（EXPECTED_MUTATIONS の照合）は呼び出し側が行う。
run_shards() {
  local jobs="${MUTATION_JOBS:-$(detect_jobs)}"
  # 読めない値を既定値に丸めない。丸めると MUTATION_JOBS=four が黙って別の並列度で
  # 動き、「指定したのに速くならない」の原因が出力から分からなくなる。
  if [[ ! "$jobs" =~ ^[1-9][0-9]*$ ]] || (( jobs > 64 )); then
    echo "ERROR: MUTATION_JOBS は 1〜64 の整数で指定してください（${jobs}）" >&2
    return 1
  fi

  RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/setup-gcp-test-mutation.XXXXXX")" || return 1
  RESULTS="${RUN_DIR}/results"
  : > "$RESULTS"
  printf 'リポジトリを %s 本複製して並列に回します（MUTATION_JOBS で変える）\n\n' "$jobs"

  local tarball="${RUN_DIR}/tree.tar"
  if ! snapshot_tree "$tarball"; then
    echo "ERROR: リポジトリを複製できませんでした" >&2
    return 1
  fi

  local i tree
  for (( i = 1; i <= jobs; i++ )); do
    tree="${RUN_DIR}/w${i}"
    if ! ( mkdir -p "$tree" && tar -xf "$tarball" -C "$tree" ); then
      echo "ERROR: 複製 w${i} を展開できませんでした" >&2
      return 1
    fi
  done

  # 変異前の複製で spec が通ることを先に見る。ここを飛ばすと、複製が不完全な場合や
  # 本ツリーが既に赤い場合に「どの変異でも spec が落ちる」＝全件検知になり、
  # 何も壊していないのに緑で終わる。最も静かな失敗の形なので必ず通す。
  local pids=() nums=() rc=0 k
  for (( i = 1; i <= jobs; i++ )); do
    bash "${RUN_DIR}/w${i}/${TESTS_REL}/${SPEC_NAME}" > "${RUN_DIR}/baseline.${i}" 2>&1 &
    pids+=($!); nums+=("$i")
  done
  SHARD_PIDS=(${pids[@]+"${pids[@]}"})
  for k in "${!pids[@]}"; do
    if ! wait "${pids[$k]}"; then
      echo "ERROR: 複製 w${nums[$k]} で変異前の spec が落ちました（複製が不完全か、本ツリーが既に赤です）" >&2
      # 末尾だけでは FAIL した check の名前が出ない（複製は終了時に消えるので後から読めない）。
      # 色付きの行頭で引く（PASS 行の check 名にある SERVFAIL に当てない）。続く字下げの行は FAIL の詳細。
      awk '/^\033\[0;31mFAIL/ { p = 1; print; next } p && /^       / { print; next } { p = 0 }' \
        "${RUN_DIR}/baseline.${nums[$k]}" >&2
      tail -20 "${RUN_DIR}/baseline.${nums[$k]}" >&2
      rc=1
    fi
  done
  SHARD_PIDS=()
  (( rc == 0 )) || return 1

  # 差分で絞る回は、親が取った一覧を shard に渡す（複製には .git が無い）。
  local changed_args=()
  if (( DIFF_FILTER )); then
    if ! printf '%s\n' "$DIFF_CHANGED" > "${RUN_DIR}/changed"; then
      echo "ERROR: 変わったファイルの一覧を書けませんでした" >&2
      return 1
    fi
    changed_args=(--changed "${RUN_DIR}/changed")
  fi

  pids=(); nums=()
  for (( i = 1; i <= jobs; i++ )); do
    # shard も同じ絞り込みで通し番号を数える（親と shard で番号がずれると担当が食い違う）。
    bash "${RUN_DIR}/w${i}/${TESTS_REL}/${SELF_NAME}" \
      --shard "${i}/${jobs}" --result "${RUN_DIR}/result.${i}" \
      ${MUTATION_MATCH:+--match "$MUTATION_MATCH"} ${changed_args[@]+"${changed_args[@]}"} &
    pids+=($!); nums+=("$i")
  done
  SHARD_PIDS=(${pids[@]+"${pids[@]}"})
  for k in "${!pids[@]}"; do
    if ! wait "${pids[$k]}"; then
      echo "ERROR: shard ${nums[$k]}/${jobs} が完走しませんでした" >&2
      rc=1
    fi
  done
  SHARD_PIDS=()

  # 判定は shard が書いたファイルから読む。stdout の進捗は並列なので順序が混ざり、
  # 集計には使えない。DONE 行が無い / 行数が合わない shard は途中で死んでいる。
  local f want have
  for (( i = 1; i <= jobs; i++ )); do
    f="${RUN_DIR}/result.${i}"
    want="$(awk -F'\t' '$1 == "DONE" { print $2 }' "$f" 2>/dev/null)"
    if [[ ! "$want" =~ ^[0-9]+$ ]]; then
      echo "ERROR: shard ${i}/${jobs} の結果に DONE 行がありません（途中で死んでいます）" >&2
      rc=1
      continue
    fi
    have="$(awk -F'\t' '$1 != "DONE" { n++ } END { print n + 0 }' "$f")"
    if [[ "$want" != "$have" ]]; then
      echo "ERROR: shard ${i}/${jobs} の結果が ${want} 行のはずが ${have} 行です（書き込みが切れています）" >&2
      rc=1
      continue
    fi
    awk -F'\t' '$1 != "DONE"' "$f" >> "$RESULTS"
  done
  return "$rc"
}

# shard の結果を通し番号順に出し、検知 / 見逃しを数える。
shards_report() {
  local total="$1" seen expect status name note bailed=0
  if [[ ! -s "$RESULTS" ]]; then
    echo "ERROR: shard の結果が空です" >&2
    return 1
  fi
  # 1..total を重複なく 1 回ずつ覆っていること。担当の割り当てが壊れて同じ変異を
  # 2 つの shard が回した / 誰も回さなかった、を件数ガードより手前で捕まえる。
  seen="$(cut -f1 "$RESULTS" | sort -n)"
  expect="$(seq 1 "$total")"
  if [[ "$seen" != "$expect" ]]; then
    echo "ERROR: shard が回した変異が 1..${total} の連番になっていません（重複か欠落）" >&2
    printf '        重複: %s\n' "$(printf '%s\n' "$seen" | uniq -d | tr '\n' ' ')" >&2
    printf '        欠落: %s\n' \
      "$(printf '%s\n%s\n' "$seen" "$expect" | sort -n | uniq -u | tr '\n' ' ')" >&2
    return 1
  fi
  while IFS=$'\t' read -r _ status name note; do
    case "$status" in
      OK)   printf '\033[0;32mOK  \033[0m %-52s %s\n' "$name" "$note"; caught=$((caught+1))
            [[ "$note" == "$NOTE_BAILED" ]] && bailed=$((bailed+1)) ;;
      MISS) printf '\033[0;31mMISS\033[0m %-52s %s\n' "$name" "$note"; missed=$((missed+1)) ;;
      SKIP) printf '\033[0;33mSKIP\033[0m %-52s %s\n' "$name" "$note" ;;
      *)    echo "ERROR: shard の結果に読めない状態があります（${status}）" >&2; return 1 ;;
    esac
  done < <(sort -n "$RESULTS")
  # 検知が 1 件以上あるのに、FAIL 行で落ちたものが 1 件も無い。check の FAIL ではなく
  # spec の異常終了（構文エラー・set -u 等）で全変異が落ちている形で、変異前の spec が
  # 通った後に起きるのは変異が spec の外側を壊したときだけだが、緑のまま「検知」と
  # 数えてしまうのでここで止める。
  # 全件（EXPECTED_MUTATIONS 件）を回したときだけ見る。FAIL 行なしで正しく検知する変異
  # （件数ガード・重複検出で落とすもの）が今もあり、変異を絞って回すと
  # その 1 件だけでも「すべて FAIL 行なし」になって誤報する。件数の食い違いは後の照合で落ちる。
  if (( total == EXPECTED_MUTATIONS && caught > 0 && bailed == 0 )); then
    echo "ERROR: 検知 ${caught} 件のどれも spec の FAIL 行で落ちていません（すべて「FAIL 行なし」）。spec が check に辿り着く前に落ちています" >&2
    return 1
  fi
  return 0
}

caught=0; missed=0
# try の呼び出し順の通し番号。親モードでも数えて、shard 全体が 1..N を重複なく
# 覆ったかの照合に使う（担当の割り当てが壊れたことを件数ガードより手前で捕まえる）。
mutation_index=0
recorded=0

# 置換前の文字列はインデントも改行も含む完全一致なので、shfmt を通したり
# コメントを1行足したりすると、その変異は静かに SKIP になる。極端には全件が
# SKIP でも「検知 0 / 見逃し 0」で緑になり、変異テストがあるのに何も検査して
# いない状態が CI から見えなくなる。適用できた件数を数えて固定する。
readonly EXPECTED_MUTATIONS=469

# 置換対象がファイルに何箇所あるかを出す。読めなければ何も出さない（呼び出し側は数字で
# なければ「数えられなかった」として落とす）。
#   anchor_count <ファイル> <置換対象>
anchor_count() {
  python3 - "$1" "$2" <<'PY'
import sys, pathlib
print(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").count(sys.argv[2]))
PY
}

# 壊し方: 名前 / 対象ファイル（リポジトリ相対）/ 置換前 / 置換後
# 置換対象はファイルにちょうど 1 箇所あること。適用は先頭の 1 箇所だけを置換するので、
# 同じ文字列が別の場所に増えると、狙いと違う場所を壊して「見逃し」になるか、無関係な
# 検査に偶然検知される（どちらも実際に起きた）。複数箇所は DUP として落とすので、前後の
# 行を足して一意になるまで伸ばすこと。
#
# 置換対象の箇所数だけを見る。spec は回さない。--anchors と full の親が、try を通して
# 全変異に当てる（検査はここ 1 箇所。shard は箇所数を見ない）。
# 1 箇所でなければ即 missed に数えて全体を落とす（SKIP 扱いにすると下の件数ガードだけが
# 頼りになり、どの変異が陳腐化したのかが出力から消える）。
check_anchor() {
  local name="$1" rel="$2" before="$3"
  local count
  count="$(anchor_count "${ROOT}/${rel}" "$before")"
  case "$count" in
    1) caught=$((caught+1)) ;;
    0)
      printf '\033[0;31mLOST\033[0m %-52s ← 置換対象が %s に見つからない\n' "$name" "$rel"
      missed=$((missed+1)) ;;
    *[!0-9]*|'')
      printf '\033[0;31mLOST\033[0m %-52s ← %s の置換対象を数えられない（python3 が失敗）\n' "$name" "$rel"
      missed=$((missed+1)) ;;
    *)
      printf '\033[0;31mDUP \033[0m %-52s ← 置換対象が %s に %d 箇所ある（一意になるまで伸ばすこと）\n' \
        "$name" "$rel" "$count"
      missed=$((missed+1)) ;;
  esac
}

# 判定に使う結果は親が読むファイルに書く。stdout に出す進捗は並列で順序が混ざるので、
# そちらを数えて判定してはいけない。
#   record <OK|MISS|SKIP> <変異の名前> <補足>
# 検知の補足は 2 通り。親の shards_report が文言で数えるので、字面はここだけに置く。
readonly NOTE_BAILED="検知（最初の FAIL で打ち切り）"
readonly NOTE_NO_FAIL="検知（FAIL 行なし: 件数ガード・重複検出・異常終了）"
record() {
  printf '[shard %s/%s] %-4s %s %s\n' "$SHARD_INDEX" "$SHARD_TOTAL" "$1" "$2" "$3"
  printf '%d\t%s\t%s\t%s\n' "$mutation_index" "$1" "$2" "$3" >> "$RESULT_FILE"
  recorded=$((recorded + 1))
}

try() {
  local name="$1" rel="$2" before="$3" after="$4"
  # restore は TARGETS だけを戻す。TARGETS に無いファイルを変異させると、最後に
  # 適用した変異が作業ツリーに残り、そのまま commit すると検査を無効化した差分が
  # 混入する（実際に踏んだ）。ANCHORS_ONLY 側でも見る（2 秒で回るモードなので、
  # 足した変異の登録漏れはここで落ちるのが一番早い）。
  local t target_registered=0
  for t in "${TARGETS[@]}"; do
    [[ "$t" == "$rel" ]] && { target_registered=1; break; }
  done
  if (( ! target_registered )); then
    # メッセージに FAIL の語を入れない（spec の FAIL 行を数える集計とぶつかる）。
    printf '\033[0;31mERROR\033[0m 変異 "%s" の対象 %s が TARGETS にありません。restore されず作業ツリーに残ります\n' \
      "$name" "$rel" >&2
    exit 1
  fi
  # --anchors と full の親（SHARD_TOTAL=0）は置換対象の箇所数を見る。複数箇所のまま
  # 先頭だけ壊して回すと、結果が OK でも MISS でも狙った場所の検出力については何も
  # 言っていないので、親は 1 件でも落ちたら shard を起動しない。
  (( SHARD_TOTAL > 0 )) || check_anchor "$name" "$rel" "$before"
  (( ANCHORS_ONLY )) && return
  # --match は spec を回す対象だけを絞る。置換対象の検査（上）は全変異に対して済ませている。
  [[ -z "$MUTATION_MATCH" || "$name" == *"$MUTATION_MATCH"* ]] || return 0
  # --diff-base も同じ。対象ファイルが差分に入っている変異だけを数える。
  (( ! DIFF_FILTER )) || diff_selects "$DIFF_CHANGED" "$rel" || return 0
  mutation_index=$((mutation_index + 1))
  # 親モードは通し番号を数えるだけ。回すのは複製側の shard。
  (( SHARD_TOTAL > 0 )) || return 0
  # 担当外は spec を回さない。変異 1 件の所要はほぼ同じなので順番に配れば均等になる。
  (( (mutation_index - 1) % SHARD_TOTAL == SHARD_INDEX - 1 )) || return 0
  restore
  local file="${ROOT}/${rel}"
  # 置換できたかを python 側で判定する。grep -qF は複数行パターンを行ごとの OR と
  # して扱うため、1行でも残っていれば「見つかった」と答える。そのまま進むと、
  # 実際には何も壊していないのに MISS（テストが甘い）と報告され、原因が変異側に
  # あることが出力から分からなくなる。
  local applied
  applied="$(python3 - "$file" "$before" "$after" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]); t = p.read_text(encoding="utf-8")
if sys.argv[2] not in t:
    print("no")
else:
    p.write_text(t.replace(sys.argv[2], sys.argv[3], 1), encoding="utf-8")
    print("yes")
PY
)"
  case "$applied" in
    yes) ;;
    no)
      record SKIP "$name" "（対象コードが見つからない）"
      return ;;
    *)
      # python3 が非ゼロで終わった場合（デコードエラー等）もここに来る。
      # 「対象コードが見つからない」と言うと、原因を変異の陳腐化だと誤らせる。
      record SKIP "$name" "（変異を適用できない: ${applied:-python3 が失敗}）"
      return ;;
  esac
  local out
  local rc=0
  # 検知の判定は spec の終了コードで行う。出力の "0 failed" を見ると、
  # check がまるごと消えて件数ガードで落ちた場合（"0 failed" と出たまま exit 1）を
  # 「壊したのにテストが通った」と誤報する。
  # 変異を入れた後の spec だけ、最初の FAIL で終える。見逃し（MISS）のときは
  # FAIL が出ないので最後まで流れ、所要は変わらない。
  out=$(SPEC_BAIL_ON_FIRST_FAIL=1 bash "$SPEC" 2>&1) || rc=$?
  if (( rc == 0 )); then
    record MISS "$name" "← 壊したのにテストが通った"
  else
    local n
    n=$(grep -c $'^\033\\[0;31mFAIL' <<<"$out")
    # 打ち切りが効いていれば FAIL 行は 1 件までになる。2 件以上なら spec 側の打ち切りが
    # 外れている。検知の判定には影響しない（落ちたことに変わりはない）ので気づきにくく、
    # 所要が元に戻るだけで緑のまま通る。ここで落として気づけるようにする。
    if (( n > 1 )); then
      echo "ERROR: 変異 \"${name}\" で spec が打ち切られていません（${n} 件が出力されました）。SPEC_BAIL_ON_FIRST_FAIL を見ていますか" >&2
      exit 1
    fi
    # FAIL 行が 0 件の検知は、check ではなく件数ガード・重複検出（どちらも ERROR 行）か
    # spec の異常終了で落ちている。打ち切りと同じ文言にすると、spec が壊れて全変異が
    # FAIL 行なしで落ちてもログが正常時と見分けられない。
    if (( n == 0 )); then
      record OK "$name" "$NOTE_NO_FAIL"
    else
      record OK "$name" "$NOTE_BAILED"
    fi
  fi
}

echo "=== わざと壊して、テストが気づくかを見る ==="
echo

# try が箇所数の検査を通さない形や、check_anchor が常に合格を返す形に退化すると、
# --anchors も full の親も全件合格で緑になる。毎回 try 経由でそれを否定する。
# 不在の側は実行時に組み立てた文字列（ソースには書かれていない）、複数箇所の側は改行
# （2 行以上あるファイルには必ず 2 箇所以上ある）で見る。
if (( SHARD_TOTAL == 0 )); then
  try "自己診断" .gitlab-ci.yml "anchor-selftest-${RANDOM}${RANDOM}-$$" '' >/dev/null
  if (( missed != 1 )); then
    echo "ERROR: 置換対象の検査の自己診断が通りませんでした。不在の置換対象を合格にしています" >&2
    exit 1
  fi
  try "自己診断" .gitlab-ci.yml $'\n' '' >/dev/null
  if (( missed != 2 )); then
    echo "ERROR: 置換対象の検査の自己診断が通りませんでした。複数箇所にある置換対象を合格にしています" >&2
    exit 1
  fi
  caught=0; missed=0; mutation_index=0

  # 打ち切りの前提を静的に確かめる。どちらが崩れても検知の判定は変わらず
  # 所要が元に戻るだけなので、緑のまま気づけない。
  #   1) spec の fail 加算がすべて bail_if_requested を伴う（足し忘れた箇所だけ打ち切られない）
  #   2) try が数える FAIL 行の字面が spec に在る（字面が変わると n が常に 0 になり、
  #      try の「FAIL が 2 件以上なら打ち切りが外れている」検査が黙って外れる）
  # 加算の書式（fail_count=$((fail_count+1)) / (( fail_count++ )) / (( ++fail_count )) /
  # fail_count+=1 / let fail_count++、空白の有無）を問わず数える。今の書式だけを数えると、
  # 別の書式で足した加算が打ち切りなしで混ざっても素通りする。変数名が fail だと spec 内の
  # python スタブの fail（リスト）まで数えるため、spec 側は fail_count にしてある。
  fail_incr_re='(^|[^_[:alnum:]])fail_count[[:space:]]*(\+\+|\+=)|(^|[^_[:alnum:]])fail_count[[:space:]]*=[^=]*[^_[:alnum:]]fail_count([^_[:alnum:]]|$)|\+\+[[:space:]]*fail_count([^_[:alnum:]]|$)'
  fail_incr=$(grep -cE "$fail_incr_re" "$SPEC")
  fail_incr_bail=$(grep -E "$fail_incr_re" "$SPEC" | grep -c 'bail_if_requested')
  if (( fail_incr == 0 || fail_incr != fail_incr_bail )); then
    echo "ERROR: spec の fail 加算 ${fail_incr} 箇所のうち bail_if_requested を伴うのが ${fail_incr_bail} 箇所です（打ち切りが効かない箇所があります）" >&2
    exit 1
  fi
  if ! grep -qF "printf '\\033[0;31mFAIL\\033[0m" "$SPEC"; then
    echo "ERROR: spec に try が数える赤い FAIL 行の printf が見つかりません。字面を変えたなら try の grep も合わせること" >&2
    exit 1
  fi

  # shards_report の「検知がすべて FAIL 行なしなら ERROR」の自己診断。このガードが外れても
  # 普段の結果は変わらず（検知はほぼ必ず FAIL 行で落ちる）、spec が check に辿り着く前に
  # 落ちるようになった日にだけ緑で通る。偽の結果ファイルで、全件 FAIL 行なしは落ち、
  # 混在は通ること、変異を絞って回した 1 件が FAIL 行なしなら通ることを毎回確かめる。
  # caught / missed は関数の local に閉じ、本番の集計を汚さない。
  # 全件の偽の結果は EXPECTED_MUTATIONS 件作る（本番と同じ「全件か」の判定を通すため）。
  #   selftest_shards_report <結果ファイル> <件数>
  selftest_shards_report() { local RESULTS="$1" caught=0 missed=0; shards_report "$2" >/dev/null 2>&1; }
  # 全件分の行。1 件目だけ $1、残りは $2 の補足にする。
  selftest_results_whole() {
    local i
    printf '1\tOK\tm1\t%s\n' "$1"
    for (( i = 2; i <= EXPECTED_MUTATIONS; i++ )); do printf '%d\tOK\tm%d\t%s\n' "$i" "$i" "$2"; done
  }
  selftest_results=$(mktemp "${TMPDIR:-/tmp}/setup-gcp-test-mutation-selftest.XXXXXX")
  selftest_results_whole "$NOTE_NO_FAIL" "$NOTE_NO_FAIL" > "$selftest_results"
  if selftest_shards_report "$selftest_results" "$EXPECTED_MUTATIONS"; then
    rm -f "$selftest_results"
    echo "ERROR: 集計の自己診断が通りませんでした。検知がすべて「FAIL 行なし」でも合格にしています" >&2
    exit 1
  fi
  selftest_results_whole "$NOTE_NO_FAIL" "$NOTE_BAILED" > "$selftest_results"
  if ! selftest_shards_report "$selftest_results" "$EXPECTED_MUTATIONS"; then
    rm -f "$selftest_results"
    echo "ERROR: 集計の自己診断が通りませんでした。FAIL 行で落ちた検知があるのに落としています" >&2
    exit 1
  fi
  printf '1\tOK\ta\t%s\n' "$NOTE_NO_FAIL" > "$selftest_results"
  if ! selftest_shards_report "$selftest_results" 1; then
    rm -f "$selftest_results"
    echo "ERROR: 集計の自己診断が通りませんでした。変異を絞って回した 1 件が FAIL 行なしの検知でも落としています" >&2
    exit 1
  fi
  rm -f "$selftest_results"

  # 差分モードの判定の自己診断。full_run_hit が常に「当たらない」に退化すると、共通処理を変えた
  # MR が差分の変異だけで緑になる（所要が縮むだけなので気づけない）。resolve_diff の
  # 「取れなければ全件」が退化すると、基準の無いパイプラインで 0 件のまま緑になる。
  # git に触れない形は毎回、git を使う経路は git があるときだけ見る（下の一時リポジトリ）。
  selftest_diff_fail() { echo "ERROR: 差分モードの自己診断が通りませんでした。$1" >&2; exit 1; }
  selftest_sha=0123456789abcdef0123456789abcdef01234567
  if full_run_hit "scripts/setup-gcp-test/apply-kong.sh" >/dev/null; then
    selftest_diff_fail "ステップ 1 本だけの変更を全件に倒しています"
  fi
  if ! full_run_hit $'scripts/setup-gcp-test/apply-kong.sh\nscripts/setup-gcp-test/lib/common.sh' >/dev/null; then
    selftest_diff_fail "2 行目にある lib/ の配下の変更を全件に倒していません"
  fi
  if ! full_run_hit "scripts/tests/setup-gcp-test.spec.sh" >/dev/null; then
    selftest_diff_fail "spec の変更を全件に倒していません"
  fi
  if full_run_hit "scripts/setup-gcp-test/library.sh" >/dev/null; then
    selftest_diff_fail "lib と名前の頭が同じだけのファイルを全件に倒しています"
  fi
  # 一覧のどの要素も全件に倒すこと（比較の書き方が一部の要素にしか効かない形を捕まえる）。
  for selftest_path in "${FULL_RUN_PATHS[@]}"; do
    [[ "$selftest_path" == */ ]] && selftest_path+="selftest.sh"
    if ! full_run_hit $'README.md\n'"$selftest_path" >/dev/null; then
      selftest_diff_fail "FULL_RUN_PATHS の ${selftest_path} の変更を全件に倒していません"
    fi
  done
  # 絞り込みの一致判定。常に外す形に退化すると、差分の MR がすべて「0 件」で緑になる。
  if ! diff_selects $'README.md\nscripts/setup-gcp-test/apply-kong.sh' "scripts/setup-gcp-test/apply-kong.sh"; then
    selftest_diff_fail "差分に在る対象ファイルの変異を選んでいません"
  fi
  if diff_selects "scripts/setup-gcp-test/apply-kong.sh" "scripts/setup-gcp-test/apply-infra.sh"; then
    selftest_diff_fail "差分に無い対象ファイルの変異を選んでいます"
  fi
  if diff_selects "scripts/setup-gcp-test.sh.orig" "scripts/setup-gcp-test.sh"; then
    selftest_diff_fail "名前の頭が同じだけのファイルで変異を選んでいます"
  fi
  # 基準が HEAD と同じで差分も無いときは全件に倒す。常に「当たらない」に退化すると、変数を
  # 取り違えた CI が 0 件で緑になる。常に「当たる」に退化すると、差分の MR が全件に倒れる。
  if ! diff_is_vacuous "" "$selftest_sha" "$selftest_sha"; then
    selftest_diff_fail "基準が HEAD と同じで差分が無いときに全件に倒していません"
  fi
  if ! diff_is_vacuous "" "" ""; then
    selftest_diff_fail "基準と HEAD のどちらも読めないときに全件に倒していません"
  fi
  if diff_is_vacuous "scripts/setup-gcp-test/apply-kong.sh" "$selftest_sha" "$selftest_sha"; then
    selftest_diff_fail "基準が HEAD でも作業ツリーに差分があるときに全件に倒しています（手元の --diff-base HEAD）"
  fi
  if diff_is_vacuous "" "$selftest_sha" "${selftest_sha%?}0"; then
    selftest_diff_fail "基準が HEAD と別のコミットで差分が無いときに全件に倒しています"
  fi
  for selftest_base in "" 0000000000000000000000000000000000000000; do
    resolve_diff "$selftest_base"
    if (( DIFF_FILTER )) || [[ -z "$DIFF_FULL_REASON" ]]; then
      selftest_diff_fail "基準「${selftest_base}」で全件に倒していません"
    fi
  done
  # git を使う経路（基準を読む・git diff で一覧を取る・絞る）。上の形だけでは、git diff の引数や
  # 出力の読み方が崩れても気づけず、絞り込みが外れて「差分で 0 件」の緑になりうる。CI では
  # setup_test_spec（--anchors）と setup_test_mutation_gcp が git を入れて走るので、毎回ここを通る
  # （どちらの apk add の git も spec の check が見る）。git が無い手元では resolve_diff は全件に
  # 倒れるだけなので、省いたことだけを出して進む。
  # 一時リポジトリを作る操作（selftest_git と基準を読む rev-parse）だけ、利用者の git 設定（署名・
  # テンプレートのフックなど）に左右されないよう global / system の設定を読ませない。resolve_diff の
  # git は本番と同じ条件で動かす。作る操作が落ちたときは、git の stderr を理由に付ける（何を直せば
  # よいかを出す）。
  if command -v git >/dev/null 2>&1; then
    selftest_repo=$(mktemp -d "${TMPDIR:-/tmp}/setup-gcp-test-mutation-gitselftest.XXXXXX")
    selftest_git_err=""
    selftest_git() {
      selftest_git_err=$(GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$selftest_repo" \
        -c user.name=selftest -c user.email=selftest@example.invalid -c commit.gpgsign=false "$@" 2>&1 >/dev/null)
    }
    selftest_git_fail() { rm -rf "$selftest_repo"; selftest_diff_fail "$1"; }
    # git の stderr を 1 行にして付ける。selftest_git が落ちた直後にだけ使う。
    selftest_git_op_fail() {
      local msg="${selftest_git_err//$'\n'/ | }"
      selftest_git_fail "$1（git: ${msg:-stderr に出力なし}）"
    }
    mkdir -p "${selftest_repo}/scripts/setup-gcp-test/lib"
    printf 'a\n' > "${selftest_repo}/README.md"
    printf 'a\n' > "${selftest_repo}/scripts/setup-gcp-test/apply-kong.sh"
    printf 'a\n' > "${selftest_repo}/scripts/setup-gcp-test/lib/common.sh"
    if ! { selftest_git init -q && selftest_git add -A && selftest_git commit -q -m c1; }; then
      selftest_git_op_fail "一時リポジトリを作れませんでした"
    fi
    # 成功時の値に警告を混ぜないよう stderr は取らず、落ちたときだけ取り直して理由に付ける。
    if ! selftest_c1=$(GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$selftest_repo" rev-parse HEAD 2>/dev/null); then
      selftest_git rev-parse HEAD
      selftest_git_op_fail "一時リポジトリの HEAD を読めませんでした"
    fi
    printf 'b\n' >> "${selftest_repo}/README.md"
    printf 'b\n' >> "${selftest_repo}/scripts/setup-gcp-test/apply-kong.sh"
    selftest_git commit -q -am c2 || selftest_git_op_fail "一時リポジトリにコミットできませんでした"
    resolve_diff "$selftest_c1" "$selftest_repo"
    if (( ! DIFF_FILTER )) || [[ "$DIFF_CHANGED" != $'README.md\nscripts/setup-gcp-test/apply-kong.sh' ]]; then
      selftest_git_fail "ステップ 1 本と README を変えたコミットで、その 2 本に絞っていません（${DIFF_FULL_REASON:-一覧: ${DIFF_CHANGED//$'\n'/, }}）"
    fi
    # 比べる先は作業ツリー（手元の --diff-base HEAD）。コミット前の変更も一覧に入ること。
    printf 'c\n' >> "${selftest_repo}/scripts/setup-gcp-test/apply-kong.sh"
    resolve_diff HEAD "$selftest_repo"
    if (( ! DIFF_FILTER )) || [[ "$DIFF_CHANGED" != "scripts/setup-gcp-test/apply-kong.sh" ]]; then
      selftest_git_fail "コミット前の変更を一覧に入れていません（${DIFF_FULL_REASON:-一覧: ${DIFF_CHANGED//$'\n'/, }}）"
    fi
    selftest_git checkout -q -- . || selftest_git_op_fail "一時リポジトリの作業ツリーを戻せませんでした"
    resolve_diff HEAD "$selftest_repo"
    if (( DIFF_FILTER )); then
      selftest_git_fail "基準が HEAD で差分が無いときに全件に倒していません"
    fi
    printf 'b\n' >> "${selftest_repo}/scripts/setup-gcp-test/lib/common.sh"
    resolve_diff HEAD "$selftest_repo"
    if (( DIFF_FILTER )) || [[ "$DIFF_FULL_REASON" != *FULL_RUN_PATHS* ]]; then
      selftest_git_fail "lib/ の変更を git diff から拾って全件に倒していません"
    fi
    resolve_diff "$selftest_sha" "$selftest_repo"
    if (( DIFF_FILTER )) || [[ "$DIFF_FULL_REASON" != *"を読めません"* ]]; then
      selftest_git_fail "clone に無い基準で全件に倒していません"
    fi
    rm -rf "$selftest_repo"
    selftest_repo=""
  else
    echo "（git が無いので、差分モードの git を使う経路の自己診断は省きます）" >&2
  fi
  DIFF_FILTER=0; DIFF_CHANGED=""; DIFF_FULL_REASON=""
fi

# 差分モードの判定（親だけ。shard は --changed で受け取った一覧を使う）。全件に倒れた回は所要が
# 数倍になるので、どちらになったかと理由を、変異を数える前に出す。
if (( DIFF_MODE )); then
  resolve_diff "$DIFF_BASE"
  if (( DIFF_FILTER )); then
    printf '差分モード: 基準 %s から変わったファイル %d 本を対象にする変異だけを回します\n' \
      "$DIFF_BASE" "$(grep -c . <<<"$DIFF_CHANGED")"
  else
    printf '差分モード: 全件に倒します（%s）\n' "$DIFF_FULL_REASON"
  fi
  echo
fi

# ここから下の try は、親では置換対象の箇所数を見て通し番号を数えるだけで、spec を
# 回さない。

# レビューで指摘されたブロッカーそのもの。probe は終了コードを潰すため常に真になる。
try "冪等性判定を probe に戻す（常に登録済み）" \
    scripts/setup-gcp-test/bootstrap-runner-token.sh \
    '    secret_token_state "$store" || rc=$?' \
    '    probe secret_token_state "$store" || rc=$?'

# 名前を部分一致で照合すると、<名前>-old のような別の Secret があるとき、実物では versions list が
# NOT_FOUND になり読めない扱いで止まる。dry-run は読めないを未登録に倒すので、見られるのは実際に流す側。
try "Secret の名前を部分一致で照合する" \
    scripts/setup-gcp-test/bootstrap-runner-token.sh \
    '  grep -qxF -- "$1" <<<"$names" || return 1' \
    '  grep -qF -- "$1" <<<"$names" || return 1'

# コンテナだけあって有効な version が無い置き場を、登録済みと見てしまう形。
try "有効な version の有無を見ずに登録済みとする" \
    scripts/setup-gcp-test/bootstrap-runner-token.sh \
    '  [[ -n "$versions" ]]' \
    '  return 0'

# filter を外すと disabled の version も返り、全部 disabled の置き場を登録済みと見る。
try "有効な version の照合から state=ENABLED の filter を外す" \
    scripts/setup-gcp-test/bootstrap-runner-token.sh \
    '    --filter="state=ENABLED" --format="value(name)")"; then' \
    '    --format="value(name)")"; then'

# 同じく、全部 disabled の置き場の最新の書き込み時刻に disabled の version の時刻を拾う。
try "最新の書き込み時刻から state=ENABLED の filter を外す" \
    scripts/setup-gcp-test/verify-runner.sh \
    '    --filter="state=ENABLED" --sort-by' \
    '    --sort-by'

# 置換前の文字列が行末の継続 `\` まで含むため SC1003（単引用符の中の `\` は
# エスケープではない）が出るが、ここは行全体を literal で持つのが目的なので抑止する。
# shellcheck disable=SC1003
try "-target apply の -auto-approve を外す" \
    scripts/setup-gcp-test/bootstrap-runner-token.sh \
    '      tf_as "$CI_APPLY_SA" -chdir="$TF_INFRA_DIR" apply -input=false -auto-approve \' \
    '      tf_as "$CI_APPLY_SA" -chdir="$TF_INFRA_DIR" apply -input=false \'

try "-target apply の API 反映待ちを外す" \
    scripts/setup-gcp-test/bootstrap-runner-token.sh \
    '    ensure_apis_enabled "$TF_INFRA_DIR" || return 1' \
    '    :'

# Slack トークン（bootstrap-alert-token）。tfvars の版でない有効な版を「登録済み」と数えると、
# apply-infra が tfvars の版を読みに行って落ちる。
try "Slack トークン: tfvars の版でなく、どれかの版の有無で登録済みとする" \
    scripts/setup-gcp-test/bootstrap-alert-token.sh \
    '  awk -F'"'"'\t'"'"' -v v="$version" '"'"'$1 == v { print $2 }'"'"' <<<"$states"' \
    '  awk -F'"'"'\t'"'"' '"'"'{ print $2; exit }'"'"' <<<"$states"'

try "Slack トークン: 登録した版が tfvars より先に進んだ照合を外す" \
    scripts/setup-gcp-test/bootstrap-alert-token.sh \
    '  (( added <= version )) || die' \
    '  true || die'

# plan SA は Slack トークンの Secret を読めない。plan SA に戻すと、enabled = true の作り直しで plan が落ちる。
try "Slack トークン: apply-infra の plan を plan SA に戻す" \
    scripts/setup-gcp-test/apply-infra.sh \
    'tf_plan_and_apply "$TF_INFRA_DIR" "gcp/${GCP_ENVIRONMENT}/infra" "$CI_APPLY_SA" "$CI_APPLY_SA"' \
    'tf_plan_and_apply "$TF_INFRA_DIR" "gcp/${GCP_ENVIRONMENT}/infra" "$CI_PLAN_SA" "$CI_APPLY_SA"'

try "Slack トークン: 次に振られる版が tfvars を超える判定を書き込みの前から外す" \
    scripts/setup-gcp-test/bootstrap-alert-token.sh \
    '    (( next_no <= version )) || die' \
    '    true || die'

# 読み手の付与（token_reader）を -target から外すと、Secret だけが先に出来て、本 apply の plan が付与より先に
# ephemeral を開く。apply SA が versions.access を持たない構成では 403 で止まり、再実行しても直らない。
try "Slack トークン: -target から読み手の付与（token_reader）を外す" \
    scripts/setup-gcp-test/bootstrap-alert-token.sh \
    '-target="$ALERT_TOKEN_TARGET" -target="$ALERT_TOKEN_READER_TARGET" || return 1 ;;' \
    '-target="$ALERT_TOKEN_TARGET" || return 1 ;;'

# 行末の継続 `\` まで literal で持つため SC1003 を抑止する（上の -auto-approve の変異と同じ）。
# shellcheck disable=SC1003
try "Slack トークン: 付与の反映待ちを外す（apply SA で版を読めるまで待たない）" \
    scripts/setup-gcp-test/bootstrap-alert-token.sh \
    '  wait_until "apply SA が ${ALERT_TOKEN_SECRET_ID} の版 ${version} を読める" \' \
    '  true "apply SA が ${ALERT_TOKEN_SECRET_ID} の版 ${version} を読める" \'

try "Slack トークン: tfvars の版まで番号を進めない" \
    scripts/setup-gcp-test/bootstrap-alert-token.sh \
    '    (( added < version && ++tries < version )) || break' \
    '    break'

try "Slack トークン: xoxb- の確認を外す" \
    scripts/setup-gcp-test/bootstrap-alert-token.sh \
    '  [[ "$token" == xoxb-* ]] || die' \
    '  true || die'

try "Slack トークン: Secret の名前を部分一致で照合する" \
    scripts/setup-gcp-test/bootstrap-alert-token.sh \
    '  grep -qxF -- "$secret" <<<"$names" || { echo MISSING; return 0; }' \
    '  grep -qF -- "$secret" <<<"$names" || { echo MISSING; return 0; }'

try "Slack トークン: 読めない secrets list を「コンテナが無い」に倒す" \
    scripts/setup-gcp-test/bootstrap-alert-token.sh \
    '    (( DRY_RUN )) && { echo MISSING; return 0; }
    err "Secret Manager を読めませんでした（gcloud の認証を確認してください）: ${secret}"
    return 2' \
    '    echo MISSING; return 0'

# 行末の継続 `\` まで literal で持つため SC1003 を抑止する（上の -auto-approve の変異と同じ）。
# shellcheck disable=SC1003
try "Slack トークン: enabled を引用符付きでも読む" \
    scripts/setup-gcp-test/bootstrap-alert-token.sh \
    '  [[ "$lines" =~ ^[[:space:]]*${key}[[:space:]]*=[[:space:]]*(${pattern})[[:space:]]*(#.*)?$ ]] \' \
    '  [[ "$lines" =~ ^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\"?(${pattern})\"?[[:space:]]*(#.*)?$ ]] \'

try "tfvars 登録の確認を常に真にする" \
    scripts/setup-gcp-test/preflight.sh \
    '      missing+=("$list")' \
    '      :'

# 片方のリストにだけ足した状態を「両方に登録済み」と報告していた形に戻す。
try "tfvars 確認をファイル全体の1回 grep に戻す" \
    scripts/setup-gcp-test/preflight.sh \
    '    line="$(grep -E "^${list}[[:space:]]*=" "$tfvars" || true)"' \
    '    line="$(cat "$tfvars")"'

try "apply-kong の 1 段目から -l（プラグイン除外）を外す（初回に Gateway と同時に入る）" \
    scripts/setup-gcp-test/apply-kong.sh \
    "  run kubectl apply -k \"\$KONG_OVERLAY\" -l 'example.io/apply-stage!=plugins' || return 1" \
    '  run kubectl apply -k "$KONG_OVERLAY" || return 1'

try "apply-kong の 2 段目（プラグインを含む全体）の apply を外す" \
    scripts/setup-gcp-test/apply-kong.sh \
    '  run kubectl apply -k "$KONG_OVERLAY" || return 1
  local plugin' \
    '  local plugin'

try "terraform の版の照合を外す" \
    scripts/setup-gcp-test/preflight.sh \
    '    if [[ -n "$want" && "$want" != "$have" ]]; then' \
    '    if false; then'

try "Runner のタグの真実源から self-hosted を落とす" \
    scripts/setup-gcp-test/lib/config.sh \
    'readonly RUNNER_TAGS=(self-hosted "gcp/${GCP_ENVIRONMENT}")' \
    'readonly RUNNER_TAGS=("gcp/${GCP_ENVIRONMENT}")'

# Runner のタグ照合・paused の切り分け・version の null 正規化は、検査の実体が
# scripts/lib/gitlab_runner.py に移った。その変異は gitlab-runner.mutation.sh が担う。

try "dry-run の import 判定スキップを外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '  if (( DRY_RUN )); then
    printf '\''\033[0;90m[ DRY ]\033[0m state 未 init のため import 判定を飛ばす: %s\n'\'' "$address"
    return 0
  fi' \
    '  if (( 0 )); then
    printf '\''\033[0;90m[ DRY ]\033[0m state 未 init のため import 判定を飛ばす: %s\n'\'' "$address"
    return 0
  fi'

# 0393bebb で for_each 化されたのに import アドレスが取り残された形そのもの。
try "import アドレスを for_each 化前に戻す" \
    scripts/setup-gcp-test/apply-infra.sh \
    "  local unseal_address='module.kms.google_kms_crypto_key.ephemeral[\"vault-unseal\"]'" \
    "  local unseal_address='module.kms.google_kms_crypto_key.vault_unseal'"

# 踏み台の件数照合を外すと、apply-infra が未完了（0件）でも複数件残留していても
# 空/不定のゾーンのまま案内へ進む。人間は gcloud のエラーで初めて気づくことになる。
# put-vault-secrets.sh / create-db-roles.sh が共有する common.sh 側の解決関数。
try "踏み台ゾーンの件数照合を外す（0件・複数件でも進む）" \
    scripts/setup-gcp-test/lib/common.sh \
    '  (( count == 1 )) \
    || die "踏み台インスタンス ${name} が ${count} 件です（1件だけ存在する前提。apply-infra が完了しているか確認してください）"' \
    '  (( count == 1 )) || :'

# 一覧取得コマンド自体の失敗（認証切れ等）を握り潰すと、count=0 の die は出るが
# 文言が「0件です」になり、本当の原因（認証切れ）が読めなくなる。
try "踏み台一覧取得コマンド自体の失敗を握り潰す" \
    scripts/setup-gcp-test/lib/common.sh \
    '    || die "踏み台インスタンスの一覧取得に失敗しました（gcloud の認証を確認してください）"' \
    '    || true'

# database_endpoints の空文字チェックを外すと、PSC 接続が未確立（forwarding rule
# 未作成）のまま空アドレスへ案内が進み、人間が psql の接続エラーで初めて気づくことになる。
try "PSC 内部アドレスの空文字チェックを外す（空でも進む）" \
    scripts/setup-gcp-test/lib/common.sh \
    '  [[ -n "$ip" ]] \
    || die "platform_secrets.database_endpoints に ${key} のアドレスがありません（PSC 接続が未確立か、apply-infra が完了していない可能性があります）"' \
    '  [[ -n "$ip" ]] || :'

# terraform output コマンド自体の失敗（認証切れ等）を握り潰すと、
# 後続の python3 が空入力を解析しようとして別のエラーに化け、本当の原因が読めなくなる。
try "terraform output コマンド自体の失敗を握り潰す" \
    scripts/setup-gcp-test/lib/common.sh \
    '    || die "terraform output（${TF_INFRA_DIR}）の取得に失敗しました（apply-infra が完了しているか確認してください）"' \
    '    || true'

# apply-infra を経ていないまっさらな checkout では、この関数が自分で init しないと
# 直後の terraform output が「backend initialization required」で必ず落ちる
# （実測）。init 呼び出しを削ると、--dry-run で自分が init するかを見る
# spec.sh の init マーカー検査だけがこれを検知できる。
try "create-db-roles の terraform init 呼び出しを消す" \
    scripts/setup-gcp-test/lib/common.sh \
    '  tf_init_quiet "$TF_INFRA_DIR" \
    || die "terraform init（${TF_INFRA_DIR}）に失敗しました"' \
    '  :'

# 以下の置換前後は、行頭の空白・引用符・行末の継続 \ まで含めて行をそのまま持つ必要がある。
# 引用の層を1つ減らすため、クォート付きヒアドキュメントで変数に入れてから try に渡す。
# $( ) の中にヒアドキュメントを置くと、行末 \ で次の行（終端の M まで）とつながって壊れるので、
# read で読む。末尾の改行は除く。
#   mut_text <変数名> <<'M' ... M
mut_text() { IFS= read -r -d '' "$1" || true; printf -v "$1" '%s' "${!1%$'\n'}"; }

# GRANT を CREATE DATABASE の後ろへ動かすと、dbadmin が対象ロールへの membership を
# 持たないまま OWNER 指定の CREATE DATABASE を実行することになり "must be member of
# role" で落ちる（実測）。案内を貼って psql が受け取った順序を見る
# spec.sh の sql_statement_order() だけがこれを検知できる。
mut_text mut_before <<'M'
    "      'GRANT scalardb TO dbadmin;' \\" \
    "      'CREATE DATABASE scalardb OWNER scalardb;' \\" \
M
mut_text mut_after <<'M'
    "      'CREATE DATABASE scalardb OWNER scalardb;' \\" \
    "      'GRANT scalardb TO dbadmin;' \\" \
M
# mut_text は printf -v による間接代入なので shellcheck からは追えない
# （$mut_before / $mut_after は以降のブロックでも同じ形で使うが、shellcheck は
# 変数名ごとに最初の参照でしか SC2154 を報告しないためここでだけ抑止すればよい）。
# shellcheck disable=SC2154
try "scalardb の GRANT を CREATE DATABASE の後ろへ動かす（順序違反）" \
    scripts/setup-gcp-test/create-db-roles.sh \
    "$mut_before" \
    "$mut_after"

# ALTER に平文パスワードを展開し直すと、psql の stdin（貼り付けた SQL 文）に値が載る。
mut_text mut_before <<'M'
    "      \"ALTER ROLE scalardb PASSWORD :'scalardb_pw';\" \\" \
M
mut_text mut_after <<'M'
    "      \"ALTER ROLE scalardb PASSWORD '\${SCALARDB_DB_PASSWORD}';\" \\" \
M
try "ALTER ROLE を \\getenv ではなく平文の展開に戻す" \
    scripts/setup-gcp-test/create-db-roles.sh \
    "$mut_before" \
    "$mut_after"

# verify-ca を require に戻すと、暗号化はするが接続先が本物の Cloud SQL かを検証しない。
mut_text mut_before <<'M'
  local conn_admin="host=${ip} port=5432 dbname=postgres user=dbadmin sslmode=verify-ca sslrootcert=\${HOME}/app-db-server-ca.pem"
M
mut_text mut_after <<'M'
  local conn_admin="host=${ip} port=5432 dbname=postgres user=dbadmin sslmode=require"
M
try "psql の接続を sslmode=require に戻す（サーバー CA を検証しない）" \
    scripts/setup-gcp-test/create-db-roles.sh \
    "$mut_before" \
    "$mut_after"

# CA をヒアドキュメントで書かせると、行頭の空白ごと貼られて終端行が一致せず、
# 後続のコマンドまで本文に飲み込まれる（bash で再現）。
mut_text mut_before <<'M'
    "    printf '%s\\n' \\" \
    "${ca_args[@]}" \
    "      > ~/app-db-server-ca.pem" \
M
mut_text mut_after <<'M'
    "    cat > ~/app-db-server-ca.pem <<'PEM'" \
    "${ca_args[@]}" \
    "    PEM" \
M
try "CA の書き出しをヒアドキュメントに戻す（貼ると終端しない）" \
    scripts/setup-gcp-test/create-db-roles.sh \
    "$mut_before" \
    "$mut_after"

# CA の取得失敗を握り潰すと、空の CA で PEM 形式の die に化け、本当の原因（認証切れ等）が読めない。
mut_text mut_before <<'M'
    || die "Cloud SQL ${instance} のサーバー CA の取得に失敗しました（gcloud の認証を確認してください）"
M
try "サーバー CA の取得コマンド自体の失敗を握り潰す" \
    scripts/setup-gcp-test/lib/common.sh \
    "$mut_before" \
    '    || true'

# PEM の形を見ないと、空の CA のまま案内へ進み、踏み台で verify-ca が必ず失敗する。
mut_text mut_before <<'M'
  [[ "$pem" == "-----BEGIN CERTIFICATE-----"*"-----END CERTIFICATE-----" ]] \
    || die "Cloud SQL ${instance} のサーバー CA が PEM として読めません（serverCaCert.cert が空か、形式が変わった可能性があります）"
M
try "サーバー CA の PEM 形式チェックを外す（空でも進む）" \
    scripts/setup-gcp-test/lib/common.sh \
    "$mut_before" \
    '  :'

# セッションを入り直した場合の Vault 到達手順（kubeconfig・port-forward・VAULT_ADDR・
# vault login）を外すと、vault kv get は既定の 127.0.0.1:8200 へ繋ぎに行って失敗し、
# SCALARDB_DB_PASSWORD / KEYCLOAK_DB_PASSWORD が空のまま次へ進む（レビュー指摘のブロッカー）。
mut_text mut_before <<'M'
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
M
try "④ からセッション再入時の Vault 到達手順を外す（読み直しが必ず失敗する）" \
    scripts/setup-gcp-test/create-db-roles.sh \
    "$mut_before" \
    ''

# master_username の default を変えると、psql の接続ユーザー（dbadmin リテラル）との
# 照合が崩れる。terraform validate / plan は通ったまま、実行時に role が無く落ちる。
try "modules/gcp/database の master_username 既定値を変える（dbadmin 照合漏れ）" \
    terraform/modules/gcp/database/variables.tf \
    '  default     = "dbadmin"' \
    '  default     = "admin"'

# truststore_pass は db_type=mysql 専用。GCP（postgresql-gcp）に登録しない否定検査を固定する。
mut_text mut_before <<'M'
    "        license_check_cert_pem=SCALARDB_CERT_PEM \\" \
M
mut_text mut_after <<'M'
    "        license_check_cert_pem=SCALARDB_CERT_PEM \\" \
    "        truststore_pass=SCALARDB_TRUSTSTORE_PASS \\" \
M
try "scalardb に truststore_pass を登録する（mysql 専用の値）" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    "$mut_before" \
    "$mut_after"

# 前提確認を無効化すると、k8s 層が未 apply のまま踏み台へ案内が進み、port-forward が
# 「services "vault" not found」で初めて気づくことになる。
try "put-vault-secrets の Vault apply 前提確認を無効化する" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    '  elif ! vault_release_applied; then' \
    '  elif false; then'

# 前提確認が state を「読めなかった」ときに apply 未了と言い切る形（fail-open な
# || return 1）へ戻すと、PAT 切れ・backend 認証切れ・未 init が「k8s 層の apply が
# 先に必要です」に化け、apply 済みの人が原因のわからない停止に当たる。init 側と
# state list 側は別の分岐なので、それぞれ戻して両方が鳴ることを見る。
try "state list の失敗を fail-open に戻す（読めない＝apply 未了と言い切る）" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    '    || die "terraform state list（${TF_STATE_K8S}）の取得に失敗しました。apply の有無は判定できていません"' \
    '    || return 1'

try "terraform init の失敗を fail-open に戻す（読めない＝apply 未了と言い切る）" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    '    || die "terraform init（${TF_K8S_DIR}）に失敗しました。TF_HTTP_PASSWORD（PAT）と ${GITLAB_API_URL} への到達性を確認してください"' \
    '    || return 1'

# preflight を通さない単独ステップ実行が想定ユースケースなので、この require_env を
# 外すと PAT 無しで 401 になり、上の「apply が先に必要です」に化ける。
try "put-vault-secrets から TF_HTTP_PASSWORD の require_env を外す" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    '  require_env TF_HTTP_PASSWORD' \
    '  :'

try "create-db-roles から TF_HTTP_PASSWORD の require_env を外す" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '  require_env TF_HTTP_PASSWORD' \
    '  :'

# 前提確認が写す state アドレスを、root の module 名から外れた旧アドレスに戻すと、
# grep が常に偽になり apply 済みでも「apply が先に必要です」で止まる。
try "前提確認の state アドレスを実在しないモジュール名にずらす" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    "  grep -q '^module\\.kubernetes_vault\\.helm_release\\.this' <<<\"\$state\"" \
    "  grep -q '^module\\.vault\\.helm_release\\.this' <<<\"\$state\""

try "put-kubecost-alerts の kubecost apply 前提確認を無効化する" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '  elif ! kubecost_release_applied; then' \
    '  elif false; then'

try "put-kubecost-alerts: state list の失敗を fail-open に戻す" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    || die "terraform state list（${TF_STATE_K8S}）の取得に失敗しました。apply の有無は判定できていません"' \
    '    || return 1'

try "put-kubecost-alerts: terraform init の失敗を fail-open に戻す" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    || die "terraform init（${TF_K8S_DIR}）に失敗しました。TF_HTTP_PASSWORD（PAT）と ${GITLAB_API_URL} への到達性を確認してください"' \
    '    || return 1'

try "put-kubecost-alerts から TF_HTTP_PASSWORD の require_env を外す" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '  require_env TF_HTTP_PASSWORD' \
    '  :'

try "put-kubecost-alerts の state アドレスを実在しないモジュール名にずらす" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    "  grep -q '^module\\.kubecost\\.helm_release\\.this' <<<\"\$state\"" \
    "  grep -q '^module\\.kubernetes_kubecost\\.helm_release\\.this' <<<\"\$state\""

try "root の module \"kubecost\" だけを改名する（写しが追従しない）" \
    terraform/environments/gcp/test/kubernetes/main.tf \
    'module "kubecost" {' \
    'module "kubernetes_kubecost" {'

try "modules/kubernetes/kubecost の helm_release だけを改名する（写しが追従しない）" \
    terraform/modules/kubernetes/kubecost/main.tf \
    'resource "helm_release" "this" {' \
    'resource "helm_release" "kubecost" {'

# shellcheck disable=SC1003  # 末尾の \ は案内文の行継続そのもの
try "put-kubecost-alerts の ConfigMap 名を変える（aggregator が読まない名前）" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    "      && kubectl create configmap alert-configs -n kubecost \\" \' \
    '    "      && kubectl create configmap kubecost-alerts -n kubecost \\" \'

# shellcheck disable=SC1003  # 末尾の \ は案内文の行継続そのもの
try "put-kubecost-alerts の webhook を argv（--from-literal）に戻す" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    "        --from-file=alerts.json=/dev/stdin <<<\"\$ALERTS_JSON\" \\" \' \
    '    "        --from-literal=alerts.json=\"\$ALERTS_JSON\" \\" \'

# shellcheck disable=SC1003  # 末尾の \ は置換対象の行継続そのもの
try "put-kubecost-alerts: aggregator の Pod を消さない（再起動しない）" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '  run kubectl --context "$ctx" -n kubecost delete pod kubecost-aggregator-0 --wait=false \' \
    '  : \'

try "put-kubecost-alerts: Pod の削除失敗を無視する" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    || die "aggregator の Pod を削除できませんでした"' \
    '    || true'

# shellcheck disable=SC1003  # 末尾の \ は置換対象の行継続そのもの
try "put-kubecost-alerts: alert-configs の有無を確かめずに再起動する" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '  alert_configs_exists "$ctx" \' \
    '  true \'

try "put-kubecost-alerts: ConfigMap の取得失敗を「無い」に丸める" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '  [[ "$out" == *NotFound* ]] && return 1' \
    '  return 1'

# shellcheck disable=SC1003  # 末尾の \ は置換対象の行継続そのもの
try "put-kubecost-alerts: 旧 Pod の取得失敗を丸める" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    "  old_uid=\"\$(kubectl --context \"\$ctx\" -n kubecost get pod kubecost-aggregator-0 -o jsonpath='{.metadata.uid}')\" \\" \
    "  old_uid=\"\$(kubectl --context \"\$ctx\" -n kubecost get pod kubecost-aggregator-0 -o jsonpath='{.metadata.uid}' || true)\" \\"

try "put-kubecost-alerts: 旧 Pod の UID が空でも進む" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '  [[ -n "$old_uid" ]] || die "aggregator の Pod の UID が空です。作り直しを判定できません"' \
    '  :'

try "put-kubecost-alerts: 作り直しの判定で UID を見ない（旧 Pod の Ready を完了と取り違える）" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '  [[ "${out%% *}" != "$old_uid" && "$out" == *" True" ]]' \
    '  [[ "$out" == *" True" ]]'

try "put-kubecost-alerts: 作り直しの判定で Ready を見ない" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '  [[ "${out%% *}" != "$old_uid" && "$out" == *" True" ]]' \
    '  [[ "${out%% *}" != "$old_uid" ]]'

try "put-kubecost-alerts: Ready 待ちの失敗を無視する" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    || die "aggregator の再起動が ${AGGREGATOR_READY_TIMEOUT} 秒以内に終わりませんでした（kubectl -n kubecost get pods で確認）"' \
    '    || true'

try "put-kubecost-alerts: ログに読み込みが無くても成功にする" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    "    if grep -q 'Found configmap alert-configs' <<<\"\$logs\"; then" \
    "    if grep -q '' <<<\"\$logs\"; then"

try "put-kubecost-alerts: ログを 1 回しか見ない（Ready とログの順の入れ替わりで止まる）" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    (( elapsed < AGGREGATOR_LOG_TIMEOUT )) || break' \
    '    break'

# shellcheck disable=SC1003  # 末尾の \ は置換対象の行継続そのもの
try "put-kubecost-alerts: ログの取得失敗を「読んでいない」に丸める" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    logs="$(kubectl --context "$ctx" -n kubecost logs pod/kubecost-aggregator-0)" \' \
    '    logs="$(kubectl --context "$ctx" -n kubecost logs pod/kubecost-aggregator-0 || true)" \'

# shellcheck disable=SC1003  # 末尾の \ は置換対象の行継続そのもの
try "put-kubecost-alerts: ログ取得だけ context を外す（手元の current-context を見る）" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    logs="$(kubectl --context "$ctx" -n kubecost logs pod/kubecost-aggregator-0)" \' \
    '    logs="$(kubectl -n kubecost logs pod/kubecost-aggregator-0)" \'

try "put-kubecost-alerts: context 未指定で呼ばれても止まらない" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '  [[ -n "$ctx" ]] || die "restart_aggregator_to_load_alerts: kubeconfig の context を引数で渡してください"' \
    '  :'

# shellcheck disable=SC1003  # 末尾の \ は置換対象の行継続そのもの
try "put-kubecost-alerts: get-credentials 直後に context を読まない（人の作業後の current-context を使う）" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    ctx="$(kubectl config current-context)" && [[ -n "$ctx" ]] \' \
    '    ctx="" && true \'

try "put-kubecost-alerts: step_main から再起動の呼び出しを外す" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    restart_aggregator_to_load_alerts "$ctx"
  fi' \
    '    :
  fi'

# shellcheck disable=SC1003  # 末尾の \ は置換対象の行継続そのもの
try "put-kubecost-alerts: get-credentials のクラスタ名だけをずらす（片側だけの改名）" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    'get-credentials "my-infra-${GCP_ENVIRONMENT}-cluster" \' \
    'get-credentials "my-infra-${GCP_ENVIRONMENT}-gke" \'

try "ALERTS_JSON に 3.x が読まない budget アラートを戻す" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '{\"type\": \"health\", \"window\": \"1h\"}]' \
    '{\"type\": \"health\", \"window\": \"1h\"}, {\"type\": \"budget\", \"threshold\": 5, \"window\": \"daily\", \"aggregation\": \"cluster\"}]'

try "ALERTS_JSON が WEBHOOK を読まない（固定値を入れる）" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    'os.environ[\"WEBHOOK\"]' \
    '\"https://example.invalid/fixed\"'

# shellcheck disable=SC1003  # 末尾の \ は案内文の行継続そのもの
try "put-kubecost-alerts の vault CLI の版だけを上げる（片側だけ）" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    "      && curl -fsSLO https://releases.hashicorp.com/vault/1.21.2/vault_1.21.2_linux_amd64.zip \\" \' \
    '    "      && curl -fsSLO https://releases.hashicorp.com/vault/1.21.3/vault_1.21.3_linux_amd64.zip \\" \'

# shellcheck disable=SC1003  # 同上
try "put-kubecost-alerts から Vault 読み取り失敗のガードを外す" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    "      && [ -n \"\$WEBHOOK\" ] \\" \' \
    '    "      && : \\" \'

# 非対話の bash -c では :? がシェルを終わらせるので止まる。人が貼る対話シェルでだけ先へ進む。
# shellcheck disable=SC1003  # 同上
try "put-kubecost-alerts の⑤を \${WEBHOOK:?} で止める形に戻す（対話シェルでは止まらない）" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    "      && [ -n \"\$WEBHOOK\" ] \\" \
    "      && ALERTS_JSON=' \
    '    "" \
    "    : \"\${WEBHOOK:?Vault から読めていません}\"" \
    "    ALERTS_JSON='

# shellcheck disable=SC1003  # 末尾の \ は案内文の行継続そのもの
try "put-kubecost-alerts の operator role 名だけをずらす（片側だけの改名）" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    "    vault login -method=gcp role=operator-${GCP_ENVIRONMENT}" \' \
    '    "    vault login -method=gcp role=operator-gcp-${GCP_ENVIRONMENT}" \'

# shellcheck disable=SC1003  # 同上
try "put-kubecost-alerts のクラスタ名だけをずらす（片側だけの改名）" \
    scripts/setup-gcp-test/put-kubecost-alerts.sh \
    '    "    gcloud container clusters get-credentials my-infra-${GCP_ENVIRONMENT}-cluster \\" \' \
    '    "    gcloud container clusters get-credentials infra-${GCP_ENVIRONMENT}-cluster \\" \'

# shellcheck disable=SC1003  # 同上
try "put-vault-secrets から kubecost の登録を外す（VAULT_COMPONENTS だけ残る）" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    '    "    kv_json slack_webhook_url=KUBECOST_SLACK_WEBHOOK_URL | vault kv put secret/${GCP_ENVIRONMENT}/kubecost -" \' \
    '    "    kv_json slack_webhook_url=KUBECOST_SLACK_WEBHOOK_URL" \'

# shellcheck disable=SC1003  # 末尾の \ は案内文の行継続そのもの
try "put-vault-secrets から kong-oidc-kubecost の登録を外す（VAULT_COMPONENTS だけ残る）" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    '    "    kv_json client_id=KUBECOST_OIDC_CLIENT_ID client_secret=KUBECOST_OIDC_CLIENT_SECRET \\" \
    "      | vault kv put secret/${GCP_ENVIRONMENT}/kong-oidc-kubecost -" \' \
    '    "    kv_json client_id=KUBECOST_OIDC_CLIENT_ID client_secret=KUBECOST_OIDC_CLIENT_SECRET" \'

# shellcheck disable=SC1003  # 末尾の \ は案内文の行継続そのもの
try "kong-oidc-kubecost の client_id を realm の部品の clientId からずらす" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    '    "    export KUBECOST_OIDC_CLIENT_ID=kong-kubecost" \' \
    '    "    export KUBECOST_OIDC_CLIENT_ID=kubecost" \'

try "STEPS から put-kubecost-alerts を外す" \
    scripts/setup-gcp-test.sh \
    '  register-analytics-datasource
  put-kubecost-alerts
  enable-scc
' \
    '  register-analytics-datasource
  enable-scc
'

try "STEPS から enable-scc を外す" \
    scripts/setup-gcp-test.sh \
    '  put-kubecost-alerts
  enable-scc
  enable-schedules
)' \
    '  put-kubecost-alerts
  enable-schedules
)'

# delegate-dns。委任の判定を緩めると、クラスター内は動くのに外から NXDOMAIN のまま
# 「完了」と出る。この停止点が防ぎたい状態そのもの。
try "STEPS から delegate-dns を外す" \
    scripts/setup-gcp-test.sh \
    '  apply-infra
  delegate-dns
' \
    '  apply-infra
'

try "delegate-dns: ネームサーバーを小文字に揃えない" \
    scripts/setup-gcp-test/delegate-dns.sh \
    "normalize_ns() { tr '[:upper:]' '[:lower:]' | sed" \
    "normalize_ns() { cat | sed"

# 同じ awk は zone_nameservers にもある。置換は最初の 1 箇所だけなので、次の行まで含めて
# delegated_nameservers の側に当てる。
try "delegate-dns: 委任の応答を名前で絞らない（兄弟の委任を拾う）" \
    scripts/setup-gcp-test/delegate-dns.sh \
    "'tolower(\$1) == d && \$4 == \"NS\" { print \$5 }' <<<\"\$out\" | normalize_ns
    return 0" \
    "'\$4 == \"NS\" { print \$5 }' <<<\"\$out\" | normalize_ns
    return 0"

try "delegate-dns: 親の 1 台目が応答しなければ諦める" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '    out="$(dig +norec +noall +comments +authority +answer NS "$domain" @"$ns")" || continue' \
    '    out="$(dig +norec +noall +comments +authority +answer NS "$domain" @"$ns")" || return 1'

# dig は REFUSED / SERVFAIL でも 0 で終わる。rcode を見ないと空の応答を未委任と読む。
try "delegate-dns: 委任の応答の rcode を見ない（REFUSED を未委任に読む）" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '    [[ "$(dig_status <<<"$out")" =~ ^(NOERROR|NXDOMAIN)$ ]] || continue' \
    '    :'

try "delegate-dns: 親の 1 台目が REFUSED なら諦める" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '    [[ "$(dig_status <<<"$out")" =~ ^(NOERROR|NXDOMAIN)$ ]] || continue' \
    '    [[ "$(dig_status <<<"$out")" =~ ^(NOERROR|NXDOMAIN)$ ]] || return 1'

try "delegate-dns: 親探しの SERVFAIL を「ゾーンではない」と読む" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '  [[ "$status" =~ ^(NOERROR|NXDOMAIN)$ ]] \
    || die' \
    '  [[ "$status" =~ ^(NOERROR|NXDOMAIN)$ ]] \
    || :'

try "delegate-dns: 親ゾーンを上に辿らない（base_domain から 1 ラベル外しただけと決め打つ）" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '    if [[ -n "$ns" ]]; then printf' \
    '    if true; then printf'

try "delegate-dns: 親のどれも応答しないのを未委任（空）に丸める" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '  done <<<"$parent_ns"
  return 1' \
    '  done <<<"$parent_ns"
  return 0'

try "delegate-dns: 1 つ上に NS が無く TLD まで辿っても止めない（実行先の無い登録を案内する）" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '  if [[ "$parent" != *.* && -n "$skipped" ]]; then' \
    '  if false; then'

try "delegate-dns: 飛ばした名前を数えない" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '    printf '"'"'%s\n'"'"' "$name"
    name="${name#*.}"' \
    '    :
    name="${name#*.}"'

try "delegate-dns: apex でも TLD を Route53 で引かせる" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '  if [[ "$parent" == *.* ]]; then' \
    '  if true; then'

try "delegate-dns: 何か委任されていれば委任済みとみなす（集合を比べない）" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '  if [[ "$current" == "$expected" ]]; then' \
    '  if [[ -n "$current" ]]; then'

try "delegate-dns: 未委任でも変更バッチを UPSERT にする（別の環境の委任を黙って上書きする）" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '  local action=CREATE' \
    '  local action=UPSERT'

try "delegate-dns: 古い委任が残っていても CREATE のまま（消してから作らせ、その間 NXDOMAIN になる）" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '  [[ -n "$current" ]] && action=UPSERT' \
    '  :'

# 空でも parent_zone が止めるので、die を warn にしても止まり方は変わらない。
# 守っているのは「どこを直すか（tfvars の base_domain）」の案内なので、ガードごと外す。
try "delegate-dns: base_domain が空のガードを外す（直す場所を案内しない）" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '  [[ -n "$base_domain" ]] || die' \
    '  : || die'

# 案内は貼って動くことまで spec が見る（文字列が出ているかだけでは、貼ると壊れる案内を通す）。
# shellcheck disable=SC1003  # 末尾の \ は案内文の行継続そのもの。引用符のエスケープではない
try "delegate-dns: Route53 の案内から行継続を落とす（貼ると --query が別コマンドになる）" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '      "    PARENT_ZONE_ID=\$(aws route53 list-hosted-zones-by-name --dns-name ${parent} \\"' \
    '      "    PARENT_ZONE_ID=\$(aws route53 list-hosted-zones-by-name --dns-name ${parent}"'

# shellcheck disable=SC1003  # 同上
try "delegate-dns: 親ゾーンが見つからなくても登録コマンドへ進む" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '      "      && [ -n \"\$PARENT_ZONE_ID\" ] \\"' \
    '      "      && : \\"'

# 非対話の bash -c では :? がシェルを終わらせるので止まる。人が貼る対話シェルでだけ登録まで進む。
# shellcheck disable=SC1003  # 同上
try "delegate-dns: Route53 の案内を \${PARENT_ZONE_ID:?} で止める形に戻す（対話シェルでは止まらない）" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '      "      --query \"HostedZones[?Name=='"'"'${parent}.'"'"'].Id\" --output text) \\"
      "      && [ -n \"\$PARENT_ZONE_ID\" ] \\"
      "      && aws route53' \
    '      "      --query \"HostedZones[?Name=='"'"'${parent}.'"'"'].Id\" --output text)"
      "    : \"\${PARENT_ZONE_ID:?${parent} のホストゾーンが見つかりません}\""
      "    aws route53'

# shellcheck disable=SC1003  # 末尾の \ はスクリプトの行継続そのもの。引用符のエスケープではない
try "delegate-dns: 人の作業の後に委任を確かめない" \
    scripts/setup-gcp-test/delegate-dns.sh \
    '    delegation_matches "$base_domain" "$parent_ns" "$expected" \' \
    '    true \'

# ④ の operator role 名・クラスタ名は put-vault-secrets.sh と同じ値の写し。
# 片方だけ変えても §27 の照合が鳴らなければ、真実源を改名した人は気づけない。
# shellcheck disable=SC1003  # 末尾の \ は案内文の行継続そのもの。引用符のエスケープではない
try "create-db-roles ④ の operator role 名だけをずらす（片側だけの改名）" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '    "    vault login -method=gcp role=operator-${GCP_ENVIRONMENT}" \' \
    '    "    vault login -method=gcp role=operator-gcp-${GCP_ENVIRONMENT}" \'

# shellcheck disable=SC1003  # 同上
try "create-db-roles ④ のクラスタ名だけをずらす（片側だけの改名）" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '    "    gcloud container clusters get-credentials my-infra-${GCP_ENVIRONMENT}-cluster \\" \' \
    '    "    gcloud container clusters get-credentials infra-${GCP_ENVIRONMENT}-cluster \\" \'

# 消費者（kong-konnect の ExternalSecret）が GCP test で無効なので、キー名の誤りは静的照合でしか見つからない。
try "kong の登録キー名を ExternalSecret の property とずらす" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    'kv_json konnect_pat=KONNECT_PAT |' \
    'kv_json konnect_token=KONNECT_PAT |'

# key=値 を引数で渡す形に戻すと、実行中の値が /proc/*/cmdline から他ユーザーに見える。
mut_text mut_before <<'M'
    "    kv_json konnect_pat=KONNECT_PAT | vault kv put secret/${GCP_ENVIRONMENT}/kong -" \
M
mut_text mut_after <<'M'
    "    vault kv put secret/${GCP_ENVIRONMENT}/kong konnect_pat=\"\${KONNECT_PAT}\"" \
M
try "vault kv put を key=値 の引数渡しに戻す（ps で見える）" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    "$mut_before" \
    "$mut_after"

# sha256 の照合を消すと、取得した zip をそのまま /usr/local/bin に入れる。
mut_text mut_before <<'M'
    "      && echo 'd2005a053a2ab75318d395ca8151aef9116fde67f75dc8f43a4fa9def6f3fc9e  vault_1.21.2_linux_amd64.zip' | sha256sum -c - \\" \
    "      && unzip -oq vault_1.21.2_linux_amd64.zip vault && sudo install -m 0755 vault /usr/local/bin/vault; \\" \
M
mut_text mut_after <<'M'
    "      && unzip -oq vault_1.21.2_linux_amd64.zip vault && sudo install -m 0755 vault /usr/local/bin/vault; \\" \
M
try "vault zip の sha256 照合を消す" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    "$mut_before" \
    "$mut_after"

# 照合の後を ; で続けると、sha256 が一致しなくても install まで進む。
try "sha256 照合の失敗でも install へ進む（&& を ; にする）" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    '    "      && unzip -oq vault_1.21.2_linux_amd64.zip vault' \
    '    "      ; unzip -oq vault_1.21.2_linux_amd64.zip vault'

# 未設定・空の変数を通すと、空文字のパスワードや空の secret を Vault に書き込む。
mut_text mut_before <<'M'
m=[v for k,v in p if not os.environ.get(v)]; m and sys.exit(\"kv_json: unset or empty env: \"+\" \".join(m)); 
M
try "kv_json の未設定・空の変数チェックを外す" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    "$mut_before" \
    ''

# 部分一致にすると scalardb-analytics だけが在っても scalardb が在ることになる。
try "vault kv list の照合を部分一致にする" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    '      [[ "$token" == "$component" ]] && { found=1; break; }' \
    '      [[ "$token" == *"$component"* ]] && { found=1; break; }'

# verify で照合する系統を減らすと、登録を忘れた系統を完了扱いにする。
try "verify で照合する系統から gitlab-observability を外す" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    'VAULT_COMPONENTS=(kong scalardb keycloak gitlab-observability kubecost kong-oidc-kubecost scalardb-analytics)' \
    'VAULT_COMPONENTS=(kong scalardb keycloak kubecost kong-oidc-kubecost scalardb-analytics)'

# --- ScalarDB Analytics。足したステップのガードを1つずつ壊す。

# 登録する系統から scalardb-analytics を外すと、Vault に入れたかを verify で見なくなる。
try "verify で照合する系統から scalardb-analytics を外す" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    'VAULT_COMPONENTS=(kong scalardb keycloak gitlab-observability kubecost kong-oidc-kubecost scalardb-analytics)' \
    'VAULT_COMPONENTS=(kong scalardb keycloak gitlab-observability kubecost kong-oidc-kubecost)'

# カタログ DB のパスワードと読み取りロールのパスワードを同じ値にすると、
# 資格情報がカタログ DB とエグゼキュータに置かれる前提（別ロール・別パスワード）が崩れる。
try "analytics の source_db_password に db_password と同じ変数を入れる" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    'source_db_password=ANALYTICS_SOURCE_DB_PASSWORD' \
    'source_db_password=ANALYTICS_DB_PASSWORD'

# 再実行のたびに source_db_password を作り直すと、登録済みのデータソースに古い値が残り Spark が読めなくなる。
try "⑪で source_db_password を Vault から使い回さない" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    '0:*) export ANALYTICS_SOURCE_DB_PASSWORD=\"\$SRC_OUT\" ;;' \
    'never:*) export ANALYTICS_SOURCE_DB_PASSWORD=\"\$SRC_OUT\" ;;'

# 値の捕捉に標準エラーを混ぜると、成功時の警告の文面がパスワードになり、Vault と DB に書かれる。
try "⑪で source_db_password の値の捕捉に標準エラーを混ぜる" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    'scalardb-analytics 2>\"\$SRC_ERR\"); SRC_RC' \
    'scalardb-analytics 2>&1); SRC_RC'

# 読めない（403・接続不可）ときにも作ると、一時的な Vault 障害で既存の値を上書きし、同じずれを起こす。
mut_text mut_before <<'M'
*:'No value found at '*|*:'Field \"source_db_password\" not present in secret'*)
M
try "⑪で Vault を読めないときも source_db_password を作る" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    "$mut_before" \
    '*)'

try "analytics のライセンス証明書を Vault に書かない" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    'license_check_cert_pem=ANALYTICS_CERT_PEM' \
    ''

mut_text mut_before <<'M'
    "      'ALTER DEFAULT PRIVILEGES FOR ROLE scalardb GRANT SELECT ON TABLES TO analytics_reader;' \\" \
M
mut_text mut_after <<'M'
    "      'ALTER DEFAULT PRIVILEGES FOR ROLE scalardb GRANT ALL PRIVILEGES ON TABLES TO analytics_reader;' \\" \
M
try "analytics_reader に既定権限で書き込み・DDL まで付ける" \
    scripts/setup-gcp-test/create-db-roles.sh \
    "$mut_before" \
    "$mut_after"

mut_text mut_before <<'M'
    "      'ALTER DEFAULT PRIVILEGES FOR ROLE scalardb GRANT SELECT ON TABLES TO analytics_reader;' \\" \
M
try "analytics_reader の既定権限（テーブル）を外す（スキーマ投入のやり直しで読めなくなる）" \
    scripts/setup-gcp-test/create-db-roles.sh \
    "$mut_before" \
    ''

mut_text mut_before <<'M'
    "      'REVOKE scalardb FROM dbadmin;' \\" \
    "      | PGPASSWORD=\"\$DBADMIN_PASSWORD\" psql -X -P pager=off \\" \
    "          \"${conn_admin_scalardb}\""
M
mut_text mut_after <<'M'
    "      | PGPASSWORD=\"\$DBADMIN_PASSWORD\" psql -X -P pager=off \\" \
    "          \"${conn_admin_scalardb}\""
M
try "analytics_reader の設定の後に dbadmin を scalardb から外さない" \
    scripts/setup-gcp-test/create-db-roles.sh \
    "$mut_before" \
    "$mut_after"

try "analytics_reader の確認を素通しにする" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '[[ "$reader_check" == "READER:analytics_reader/scalardb:defacl=n:U,r:r:write=false" ]]' \
    'true'

try "analytics のログイン確認を素通しにする" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '[[ "$analytics_login" == "LOGIN:analytics/analytics" ]]' \
    'true'

try "カタログ DB の管理者パスワードに app-db の Secret を案内する" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '--secret=my-infra-${GCP_ENVIRONMENT}-analytics-catalog-db-master-password' \
    '--secret=my-infra-${GCP_ENVIRONMENT}-app-db-master-password'

try "カタログ DB の接続に app-db の CA ファイルを使う" \
    scripts/setup-gcp-test/create-db-roles.sh \
    'local conn_catalog="host=${catalog_ip:-} port=5432 dbname=postgres user=dbadmin sslmode=verify-ca sslrootcert=\${HOME}/analytics-catalog-db-server-ca.pem"' \
    'local conn_catalog="host=${catalog_ip:-} port=5432 dbname=postgres user=dbadmin sslmode=verify-ca sslrootcert=\${HOME}/app-db-server-ca.pem"'

try "カタログ DB のアドレスを app-db のものにする" \
    scripts/setup-gcp-test/create-db-roles.sh \
    'catalog_ip="$(cloudsql_psc_endpoint "analytics-catalog-db")"' \
    'catalog_ip="$(cloudsql_psc_endpoint "app-db")"'

# 登録の冪等性。一覧に在るかの判定を常に真にすると、登録していないのに済み扱いにする。
mut_text mut_before <<'M'
  grep -Eq "\"name\"[[:space:]]*:[[:space:]]*\"${needle}\"" <<<"$out"
M
try "analytics_listed の判定を常に真にする（登録済み扱い）" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    "$mut_before" \
    '  true'

mut_text mut_before <<'M'
  grep -Eq "\"name\"[[:space:]]*:[[:space:]]*\"${needle}\"" <<<"$out"
M
try "analytics_listed の判定を名前の一部一致にする" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    "$mut_before" \
    '  grep -q "${needle}" <<<"$out"'

try "analytics_listed が CLI の失敗を握りつぶす" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    'out="$(analytics_cli "$@" </dev/null)" || return 1' \
    'out="$(analytics_cli "$@" </dev/null)" || true'

try "登録の応答のパスワードを伏せない" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    '\1***"/g'"'"'' \
    '&/g'"'"''

try "provider を引数で渡す（パスワードが Pod spec に載る）" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    '--catalog default --data-source app-data --provider-stdin 2>&1 | analytics_mask' \
    '--catalog default --data-source app-data --provider-json "$(analytics_provider_json)" 2>&1 | analytics_mask'

try "データソースの登録に所有者ロール scalardb を使う" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    '"scalar.db.username": "analytics_reader",' \
    '"scalar.db.username": "scalardb",'

try "データソースの登録にカタログ DB のパスワードを使う（読み取りロールのものと取り違える）" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    '"scalar.db.password": os.environ["ANALYTICS_SOURCE_DB_PASSWORD"],' \
    '"scalar.db.password": os.environ["ANALYTICS_DB_PASSWORD"],'

try "Analytics CLI を 3.17.1 のままにする（3.19 のサーバーと版がずれる）" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    'scalardb-analytics-cli:3.19.0@' \
    'scalardb-analytics-cli:3.17.1@'

try "Analytics CLI をタグだけにする（digest で固定しない）" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    'scalardb-analytics-cli:3.19.0@sha256:cc8ff072071cd6b2bf2c8f3fed7780e4ea466455c4bf1b29339fd43e7314de8e"' \
    'scalardb-analytics-cli:3.19.0"'

try "Kyverno の許可リストの CLI の digest を別物にする" \
    terraform/environments/gcp/test/kubernetes/terraform.tfvars \
    '"ghcr.io/scalar-labs/scalardb-analytics-cli:3.19.0@sha256:cc8ff072' \
    '"ghcr.io/scalar-labs/scalardb-analytics-cli:3.19.0@sha256:00000000'

try "CLI の Pod にラベルを付けない（deny-all で DNS も 11051 も止まる）" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    'print(json.dumps({"metadata": {"labels": {"app.kubernetes.io/name": "scalardb-analytics-cli", "app": "analytics-cli", "team": "infra", "env": "test"}}, "spec": {' \
    'print(json.dumps({"spec": {'

try "モジュールの NetworkPolicy が選ぶ CLI のラベルをずらす" \
    terraform/modules/kubernetes/scalardb-analytics/main.tf \
    'analytics_cli_pod_labels = { "app.kubernetes.io/name" = "scalardb-analytics-cli" }' \
    'analytics_cli_pod_labels = { "app.kubernetes.io/name" = "analytics-cli" }'

try "CLI の DNS 許可から UDP を落とす" \
    terraform/modules/kubernetes/scalardb-analytics/main.tf \
    'analytics_cli_dns_ports = [{ port = 53, protocol = "UDP" }, { port = 53, protocol = "TCP" }]' \
    'analytics_cli_dns_ports = [{ port = 53, protocol = "TCP" }]'

try "CLI から Server へのポートから metering（11052）を落とす" \
    terraform/modules/kubernetes/scalardb-analytics/main.tf \
    'analytics_cli_server_ports = [{ port = 11051, protocol = "TCP" }, { port = 11052, protocol = "TCP" }]' \
    'analytics_cli_server_ports = [{ port = 11051, protocol = "TCP" }]'

try "CLI の egress が CLI の Pod を選ばない" \
    terraform/modules/kubernetes/scalardb-analytics/main.tf \
    '      podSelector = { matchLabels = local.analytics_cli_pod_labels }' \
    '      podSelector = {}'

try "Server の ingress が CLI の Pod から受けない" \
    terraform/modules/kubernetes/scalardb-analytics/main.tf \
    'from  = [{ podSelector = { matchLabels = local.analytics_cli_pod_labels } }]' \
    'from  = [{ namespaceSelector = {} }]'

try "AWS の CLI の Pod にラベルを付けない" \
    scripts/setup-test.sh \
    'print(json.dumps({"metadata": {"labels": {"app.kubernetes.io/name": "scalardb-analytics-cli", "app": "analytics-cli", "team": "infra", "env": "test"}}, "spec": {' \
    'print(json.dumps({"spec": {'

try "⑧の後に Analytics Server を再起動しない" \
    scripts/setup-gcp-test/create-db-roles.sh \
    'kubectl -n scalardb-analytics rollout restart deployment/scalardb-analytics-server"' \
    ':"'

try "analytics が無効でも登録の案内に進む" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    'if ! analytics_enabled; then' \
    'if false; then'

# 無効の間は⑪・⑥〜⑨を飛ばす（ライセンスが無くても GCP test を作り直せる）。判定は common.sh の analytics_enabled 1 か所。
try "analytics_enabled を常に偽にする（有効でも⑪・⑥〜⑨を飛ばす）" \
    scripts/setup-gcp-test/lib/common.sh \
    '  [[ "$enabled" == "true" ]]
}' \
    '  false
}'

try "analytics_enabled を常に真にする（無効でも⑪・⑥〜⑨を案内する）" \
    scripts/setup-gcp-test/lib/common.sh \
    '  [[ "$enabled" == "true" ]]
}' \
    '  true
}'

try "analytics_enabled: tfvars を読めないときに無効として扱う" \
    scripts/setup-gcp-test/lib/common.sh \
    '  enabled="$(chart_enabled_in "$tfvars" scalardb_analytics)" \
    || die "${rel}: ${enabled}"' \
    '  enabled="$(chart_enabled_in "$tfvars" scalardb_analytics)" \
    || return 1'

# 手元の tfvars と main の照合。apply するのは main なので、ずれたまま飛ばさない。
try "analytics_enabled: 手元と main の値が違っても止めない" \
    scripts/setup-gcp-test/lib/common.sh \
    '  [[ "$enabled" == "$main_enabled" ]]' \
    '  true'

try "analytics_enabled: main の tfvars を取得できないときに無効として扱う" \
    scripts/setup-gcp-test/lib/common.sh \
    '  main_copy="$(main_tfvars_copy "$tfvars")" || exit 1' \
    '  main_copy="$(main_tfvars_copy "$tfvars")" || return 1'

try "analytics_enabled: main の tfvars を読めないときに手元の値を使う" \
    scripts/setup-gcp-test/lib/common.sh \
    '    || { rm -f "$main_copy"; die "main の ${rel}: ${main_enabled}"; }' \
    '    || main_enabled="$enabled"'

try "apply-kubernetes-ci: main でなく手元の tfvars で欠けを判定する" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    '  tfvars="$(main_tfvars_copy "$tfvars")" || return 1' \
    '  cp "$tfvars" "${TMPDIR:-/tmp}/local-tfvars" && tfvars="${TMPDIR:-/tmp}/local-tfvars"'

try "apply-kubernetes-ci: main の tfvars の写しを消さない" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    '  rm -f "$tfvars"
  return "$rc"' \
    '  return "$rc"'

try "register-analytics-datasource: 無効の判定より後で PAT を求める" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    '  require_env TF_HTTP_PASSWORD
  if ! analytics_enabled; then' \
    '  if ! analytics_enabled; then'

try "put-vault-secrets: 無効でも確認に scalardb-analytics を求める" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    '    VAULT_COMPONENTS=("${without_analytics[@]}")' \
    '    :'

try "create-db-roles: 無効でも⑥〜⑨を案内する" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '(( analytics_on )) && pause_for_human "【踏み台】ScalarDB Analytics' \
    'pause_for_human "【踏み台】ScalarDB Analytics'

try "create-db-roles: 無効でも analytics / analytics_reader の確認 SQL を案内する" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '(( analytics_on )) && print_guidance_stdin <<VERIFY' \
    'print_guidance_stdin <<VERIFY'

try "create-db-roles: 無効でも analytics / analytics_reader の確認を求める" \
    scripts/setup-gcp-test/create-db-roles.sh \
    'if (( ! DRY_RUN && analytics_on )); then' \
    'if (( ! DRY_RUN )); then'

try "登録の確認を素通しにする" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    '[[ "$reply" == "catalog=yes data_source=yes" ]]' \
    'true'

# --overrides がコンテナ定義を置き換えるため、stdin: true が無いと --provider-stdin が空になる（minikube で実測）。
try "analytics_cli の overrides から stdin を外す" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    '"image": image, "stdin": True, "stdinOnce": True,' \
    '"image": image,'

# 案内は全行に字下げを付けて出すので、複数行の python は画面から貼ると IndentationError になり、
# --overrides が空のまま CLI が動く（実際に踏んだ）。spec は貼った ③ を流して見る。
mut_text mut_after <<'M'
    --overrides="$(python3 -c '
import json, sys
n, image, args = sys.argv[1], sys.argv[2], sys.argv[3:]
print(json.dumps({"metadata": {"labels": {"app.kubernetes.io/name": "scalardb-analytics-cli", "app": "analytics-cli", "team": "infra", "env": "test"}}, "spec": {
    "volumes": [{"name": "client-props", "configMap": {"name": "analytics-cli-server-props"}}],
    "containers": [{"name": n, "image": image, "stdin": True, "stdinOnce": True,
                    "args": ["-c", "/etc/client/server.properties"] + args,
                    "volumeMounts": [{"name": "client-props", "mountPath": "/etc/client"}]}]}}))
' "$n" "$ANALYTICS_CLI_IMAGE" "$@")"
M
try "通し: analytics_cli の python を複数行に戻す（貼ると IndentationError）" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    '    --overrides="$(python3 -c '"'"'import json, sys; n, image, args = sys.argv[1], sys.argv[2], sys.argv[3:]; print(json.dumps({"metadata": {"labels": {"app.kubernetes.io/name": "scalardb-analytics-cli", "app": "analytics-cli", "team": "infra", "env": "test"}}, "spec": {"volumes": [{"name": "client-props", "configMap": {"name": "analytics-cli-server-props"}}], "containers": [{"name": n, "image": image, "stdin": True, "stdinOnce": True, "args": ["-c", "/etc/client/server.properties"] + args, "volumeMounts": [{"name": "client-props", "mountPath": "/etc/client"}]}]}}))'"'"' "$n" "$ANALYTICS_CLI_IMAGE" "$@")"' \
    "$mut_after"

try "Analytics のライセンスを JSON として検証させない" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    'd=json.load(sys.stdin); print(d[\"product_name\"], d[\"expiration_date_time\"])' \
    'print(sys.stdin.read()[:0])'

try "登録し直す手順を --cascade 無しにする（namespace があると消えない）" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    'unregister --catalog default --data-source app-data --cascade </dev/null' \
    'unregister --catalog default --data-source app-data </dev/null'

try "unregister の応答を analytics_mask に通さない" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    '--cascade </dev/null 2>&1 | analytics_mask' \
    '--cascade </dev/null'

# 貼る対話シェルでは :? が止めないので、空の変数を名指しする。判定を外すと値が入っていても全部名指しする。
try "⑦の空チェックの判定を外す" \
    scripts/setup-gcp-test/create-db-roles.sh \
    'CATALOG_DBADMIN_PASSWORD DBADMIN_PASSWORD; do [ -n \"\${!v}\" ] || echo' \
    'CATALOG_DBADMIN_PASSWORD DBADMIN_PASSWORD; do echo'

# 空文字の変数は \getenv を通り、ALTER ROLE ... PASSWORD '' が既存のパスワードを消す。
# 関門の条件を 1 つずつ外す（まとめて外すだけだと、1 つの条件が抜けても検知できない）。
try "⑤の空パスワードの関門から SCALARDB_DB_PASSWORD を外す" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '[ -n \"\$SCALARDB_DB_PASSWORD\" ] && [ -n \"\$KEYCLOAK_DB_PASSWORD\" ] && [ -n \"\$DBADMIN_PASSWORD\" ] && printf' \
    '[ -n \"\$KEYCLOAK_DB_PASSWORD\" ] && [ -n \"\$DBADMIN_PASSWORD\" ] && printf'

try "⑤の空パスワードの関門から KEYCLOAK_DB_PASSWORD を外す" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '[ -n \"\$SCALARDB_DB_PASSWORD\" ] && [ -n \"\$KEYCLOAK_DB_PASSWORD\" ] && [ -n \"\$DBADMIN_PASSWORD\" ] && printf' \
    '[ -n \"\$SCALARDB_DB_PASSWORD\" ] && [ -n \"\$DBADMIN_PASSWORD\" ] && printf'

try "⑤の空パスワードの関門から DBADMIN_PASSWORD を外す" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '[ -n \"\$SCALARDB_DB_PASSWORD\" ] && [ -n \"\$KEYCLOAK_DB_PASSWORD\" ] && [ -n \"\$DBADMIN_PASSWORD\" ] && printf' \
    '[ -n \"\$SCALARDB_DB_PASSWORD\" ] && [ -n \"\$KEYCLOAK_DB_PASSWORD\" ] && printf'

try "⑧の空パスワードの関門から ANALYTICS_DB_PASSWORD を外す" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '[ -n \"\$ANALYTICS_DB_PASSWORD\" ] && [ -n \"\$CATALOG_DBADMIN_PASSWORD\" ] && printf' \
    '[ -n \"\$CATALOG_DBADMIN_PASSWORD\" ] && printf'

try "⑧の空パスワードの関門から CATALOG_DBADMIN_PASSWORD を外す" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '[ -n \"\$ANALYTICS_DB_PASSWORD\" ] && [ -n \"\$CATALOG_DBADMIN_PASSWORD\" ] && printf' \
    '[ -n \"\$ANALYTICS_DB_PASSWORD\" ] && printf'

try "⑨の空パスワードの関門から ANALYTICS_SOURCE_DB_PASSWORD を外す" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '[ -n \"\$ANALYTICS_SOURCE_DB_PASSWORD\" ] && [ -n \"\$DBADMIN_PASSWORD\" ] && printf' \
    '[ -n \"\$DBADMIN_PASSWORD\" ] && printf'

try "⑨の空パスワードの関門から DBADMIN_PASSWORD を外す" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '[ -n \"\$ANALYTICS_SOURCE_DB_PASSWORD\" ] && [ -n \"\$DBADMIN_PASSWORD\" ] && printf' \
    '[ -n \"\$ANALYTICS_SOURCE_DB_PASSWORD\" ] && printf'

mut_text mut_before <<'M'
    "      'SELECT format(\$\$GRANT USAGE ON SCHEMA %I TO analytics_reader\$\$, nspname) FROM pg_namespace WHERE nspowner = \$\$scalardb\$\$::regrole \\gexec' \\" \
M
try "⑨で既存スキーマへの USAGE を付けない" \
    scripts/setup-gcp-test/create-db-roles.sh \
    "$mut_before" \
    ''

# 確認の関門の write= を、DB と public の CREATE だけを見る元の狭い判定に戻す（書き込みの既定権限を見逃す）。
try "analytics_reader の確認の write= をテーブルの書き込み権限まで見ないものに戻す" \
    scripts/setup-gcp-test/create-db-roles.sh \
    " OR EXISTS (SELECT 1 FROM pg_tables WHERE tableowner = 'scalardb' AND has_table_privilege(current_user, format('%I.%I', schemaname, tablename), 'INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER'))" \
    ''

try "CLI の Pod を終了後に消さない" \
    scripts/setup-gcp-test/register-analytics-datasource.sh \
    'kubectl run "$n" --rm -i -q' \
    'kubectl run "$n" -i -q'

try "オーケストレータの実行順から register-analytics-datasource を外す" \
    scripts/setup-gcp-test.sh \
    '  apply-kubernetes-ci
  register-analytics-datasource
' \
    '  apply-kubernetes-ci
'

# 旧アドレスのまま state に残っているケースを見なくすると、moved の解決先を
# 埋めてしまう import が走る。
try "moved 前のアドレスを state 判定から外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '    state_addresses+=("$2")
    shift 2' \
    '    shift 2'

# 既定値では導出結果と偶然一致するため、動いているうちは気づけない形。
# 置換前の文字列が行末の継続 `\` まで含むため SC1003 が出るが、行全体を literal で持つのが目的。
# shellcheck disable=SC1003
try "Secret 名を GCP_PROJECT_ID から組み立てる" \
    scripts/setup-gcp-test/lib/common.sh \
    '    --primary-store "$RUNNER_TOKEN_SECRET_ID" \' \
    '    --primary-store "${GCP_PROJECT_ID}-gitlab-runner-token" \'

# config.sh は Terraform の導出を写している。片方だけ規約を変えると、Secret は
# Terraform の名前で作られ、トークンは config.sh の名前に入れに行ってずれる。
try "config.sh の Secret 名を Terraform の規約からずらす" \
    scripts/setup-gcp-test/lib/config.sh \
    'readonly RUNNER_TOKEN_SECRET_ID="my-infra-${GCP_ENVIRONMENT}-gitlab-runner-token"' \
    'readonly RUNNER_TOKEN_SECRET_ID="my-infra-${GCP_ENVIRONMENT}-runner-token"'

# 明示指定を書き戻すと Terraform は tfvars の名前で Secret を作るが、bootstrap は
# 導出した名前を見に行く。以前の二重管理に戻る形。
try "tfvars に Secret 名を書き戻す" \
    terraform/environments/gcp/test/infra/terraform.tfvars \
    '  concurrent_jobs = 4' \
    '  runner_token_secret_id = "my-infra-test-other-token"
  concurrent_jobs = 4'

# 版の照合（actual が空でも一致と言う形）はライブラリへ移った。変異は gitlab-runner.mutation.sh が担う。

# 読めなかっただけの状態を「そう書かれていない」と断言する形。呼び出し側は
# 「そういう値」として使ってしまう（Secret 名なら別名を見に行って空のまま進む）。
try "tfvars を読めない状態をキー不在に丸める" \
    scripts/setup-gcp-test/lib/common.sh \
    '  [[ -r "$tfvars" ]] || die "${rel} を読めません（${key} を確認できません）"' \
    '  [[ -r "$tfvars" ]] || { printf "\\n"; return 0; }'

try "tfvars の件数チェックを外す（先頭行を採る）" \
    scripts/setup-gcp-test/lib/common.sh \
    '  (( count == 1 )) \
    || die "${scope} の ${key} が ${count} 件です（1件だけ書かれている前提。ブロックを跨いで同名のキーがあるなら '"'"'ブロック名.${key}'"'"' の形で呼ぶこと）"' \
    '  lines="$(head -1 <<<"$lines")"'

try "再試行を無条件にする" \
    scripts/setup-gcp-test/lib/common.sh \
    '    if ! grep -qE -- "$TRANSIENT_PATTERNS" "$logfile"; then' \
    '    if false; then'

try "required_apis の 0 件チェックを外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '  [[ -n "$list" ]] || die "${dir}/main.tf から required_apis を読めませんでした（書式が変わった可能性があります）"' \
    '  :'

try "plan の destroy ゲートを外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '  if [[ -n "$destroy_list" ]]; then' \
    '  if false; then'

try "state の書き込み先とロック先の照合を外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '  if [[ "$TF_HTTP_LOCK_ADDRESS" != "$expected" || "$TF_HTTP_UNLOCK_ADDRESS" != "$expected" ]]; then' \
    '  if false; then'

try "不明なステップ名を素通しする" \
    scripts/setup-gcp-test.sh \
    '      die "不明なステップ: ${target}（list で一覧を出せます）"' \
    '      return 0'

# 範囲は末尾まで取る。固定の行数だと、ヘッダーが伸びて set の行が範囲外に出たとき spec の
# 「シェルの設定行が混ざらない」が壊した形でも通り、見逃しになる（ヘッダーが 31 行を超えて起きた）。
try "--help を行番号の範囲で切る形に戻す" \
    scripts/setup-gcp-test.sh \
    'usage() {
  local line
  while IFS= read -r line; do
    [[ "$line" == "#"* ]] || break
    line="${line#\#}"
    printf '\''%s\n'\'' "${line# }"
  done < <(tail -n +2 "${BASH_SOURCE[0]}")
}' \
    'usage() { sed -n '\''2,$p'\'' "${BASH_SOURCE[0]}" | sed '\''s/^# \{0,1\}//'\''; }'

try "run_step の共通コマンド確認を外す" \
    scripts/setup-gcp-test.sh \
    '  require_cmd "${REQUIRED_CMDS[@]}"' \
    '  :'

# 貪欲な `.*=` は行の最後の `= "..."` に当たる。行末コメントに引用符付きの =
# があると別の値を返し、置換は成立するので既存のガードでは捕まらない。
try "tfvars の値の取り出しを貪欲な .*= に戻す" \
    scripts/setup-gcp-test/lib/common.sh \
    '  value="$(sed -E '"'"'s/^[^=]*=[[:space:]]*"([^"]*)"[[:space:]]*(#.*)?$/\1/'"'"' <<<"$lines")"' \
    '  value="$(sed -E '"'"'s/.*=[[:space:]]*"([^"]*)".*/\1/'"'"' <<<"$lines")"'

# 末尾を閉じないと「値の後ろに何か付いている」を書式変更として検出できない。
try "tfvars の値の取り出しで行末を閉じない" \
    scripts/setup-gcp-test/lib/common.sh \
    '  value="$(sed -E '"'"'s/^[^=]*=[[:space:]]*"([^"]*)"[[:space:]]*(#.*)?$/\1/'"'"' <<<"$lines")"' \
    '  value="$(sed -E '"'"'s/^[^=]*=[[:space:]]*"([^"]*)".*/\1/'"'"' <<<"$lines")"'

# ブロックが無いことを「キーが 0 件」に丸めると、直すべきなのが tfvars なのか
# 呼び方なのかが出力から分からなくなる。
try "ブロック不在をキー不在に丸める" \
    scripts/setup-gcp-test/lib/common.sh \
    '    [[ -n "$body" ]] \
      || die "${rel} に ${block} ブロックがありません（トップレベルの '"'"'${block} = {'"'"' から '"'"'}'"'"' までを前提にしています）"' \
    '    :'

# 空文字が state のアドレス一覧に入ると grep -qxF "" が空行に当たり、
# 実体があるのに「state にあり」と判定して import を黙って飛ばす。
try "--moved-from の値欠落ガードを外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '    [[ -n "${2:-}" ]] || die "--moved-from に旧アドレスが指定されていません（${address} の呼び出しを確認してください）"' \
    '    :'

# 相乗りの Secret コンテナは for_each のリソース。primary の 1 本だけを -target にすると、
# 相乗り分のコンテナが作られず token を入れる先が無い。
try "-target apply から相乗りの Secret コンテナを外す" \
    scripts/setup-gcp-test/bootstrap-runner-token.sh \
    '      -target="$SECRET_TARGET" -target="$SECRET_TARGET_EXTRA" || return 1' \
    '      -target="$SECRET_TARGET" || return 1'

# 事前検査が無いと、相乗り先の 1 つで権限が足りないとき途中まで作ってから 403 で止まる。
try "Runner を作る前の PAT・権限の事前検査を外す" \
    scripts/setup-gcp-test/bootstrap-runner-token.sh \
    '  glr_check_access "${pending_projects[@]}" || return 1' \
    '  :'

# 実物の gcloud は名前だけを返す。projects/<番号>/secrets/<名前> の形で照合すると、全置き場が未登録になる。
try "Secret コンテナの名前を projects/…/secrets/ の形で照合する" \
    scripts/setup-gcp-test/bootstrap-runner-token.sh \
    '  grep -qxF -- "$1" <<<"$names" || return 1' \
    '  grep -qxE "projects/[^/]+/secrets/$1" <<<"$names" || return 1'

try "診断で Cloud Logging の書き込み失敗の行を除かない" \
    scripts/setup-gcp-test/verify-runner.sh \
    "    | grep -av 'Cloud Logging Client Error' \\
" \
    ''

# 実物の value(createTime) はオフセットを落とすので、時刻の比較が毎回「解けない」で止まる。
try "Secret の書き込み時刻をオフセット無しで読む" \
    scripts/setup-gcp-test/verify-runner.sh \
    "    --format=\"value(createTime.date(tz=UTC,format='%Y-%m-%dT%H:%M:%S%Ez'))\"" \
    '    --format="value(createTime)"'

# 手動モードで飛ばすと、人が UI で作った後に verify-runner が同じ PAT で 403 になって止まる。
try "手動モードでは事前検査を飛ばす" \
    scripts/setup-gcp-test/bootstrap-runner-token.sh \
    '  glr_check_access "${pending_projects[@]}" || return 1' \
    '  [[ "$RUNNER_TOKEN_MODE" == "manual" ]] || glr_check_access "${pending_projects[@]}" || return 1'

# 元の不具合そのもの: primary だけ登録して、相乗りは放置される。
try "tfvars の相乗り Runner を対象にしない（primary だけ登録する）" \
    scripts/setup-gcp-test/bootstrap-runner-token.sh \
    '  targets="$(gcp_runner_targets tsv)" || return 1' \
    '  targets="$(gcp_runner_targets tsv | head -1)" || return 1'

try "手動モードでも API で Runner を作る" \
    scripts/setup-gcp-test/bootstrap-runner-token.sh \
    '  if [[ "$RUNNER_TOKEN_MODE" == "manual" ]]; then' \
    '  if false; then'

try "RUNNER_TOKEN_MODE の不正値を弾かない" \
    scripts/setup-gcp-test/lib/config.sh \
    '  || die "RUNNER_TOKEN_MODE=${RUNNER_TOKEN_MODE} は auto か manual のどちらかです"' \
    '  || true'

# 作成に渡す description と、検査が対応する Runner を選ぶ条件がずれると、既存の Runner を選べない。
try "Runner の description を既存とずらす" \
    scripts/setup-gcp-test/lib/config.sh \
    'readonly RUNNER_DESCRIPTION="gcp-${GCP_ENVIRONMENT}"' \
    'readonly RUNNER_DESCRIPTION="gcp-runner"'

# VM が止まっているとき、待ち始めると 600 秒後に「登録されていない」と出て原因を取り違える。
try "Runner VM が RUNNING でなくても待ち始める" \
    scripts/setup-gcp-test/verify-runner.sh \
    '  if [[ "$status" != "RUNNING" ]]; then' \
    '  if false; then'

# lastStartTimestamp は夜間停止で毎日変わる。manager は停止・起動では作り直されないので、
# 基準にすると健全な Runner が毎朝落ちる。
try "検査の基準を VM の作成時刻でなく最終起動時刻にする" \
    scripts/setup-gcp-test/verify-runner.sh \
    'glr_verify_wait "$RUNNER_SPEC_FILE" "$created"' \
    'glr_verify_wait "$RUNNER_SPEC_FILE" "$last_start"'

try "最終起動より後に入った token の反映を案内しない" \
    scripts/setup-gcp-test/verify-runner.sh \
    '  newer="$(stores_written_after_last_start "$last_start" "$targets_tsv")" || rc=$?' \
    '  newer=""'

# "$( )" で受ける関数の「読めない」を 1 にすると、反映が要る（1）と区別できない。
try "置き場を読めないときに 2 でなく 1 を返す（反映が要ると取り違える）" \
    scripts/setup-gcp-test/verify-runner.sh \
    '      || { err "置き場 ${store} に有効な version がありません。先に bootstrap-runner-token を流してください"; return 2; }' \
    '      || { err "置き場 ${store} に有効な version がありません。先に bootstrap-runner-token を流してください"; return 1; }'

# EXIT トラップは step_main を抜けた後に走る。local 変数を参照すると unbound variable で
# 落ちて、成功した検査の終了コードが 1 になる。
try "EXIT トラップが local 変数を参照する形に戻す" \
    scripts/setup-gcp-test/verify-runner.sh \
    "  trap 'rm -f -- \"\$RUNNER_SPEC_FILE\"' EXIT" \
    "  local spec_file=\"\$RUNNER_SPEC_FILE\"
  trap 'rm -f -- \"\$spec_file\"' EXIT"

try "検査の対象から相乗りのプロジェクトを外す" \
    scripts/setup-gcp-test/verify-runner.sh \
    '  targets_json="$(gcp_runner_targets json "$config")" || return 1' \
    "  targets_json=\"\$(gcp_runner_targets json \"\$config\" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)[:1]))')\" || return 1"

# ゾーンを写し直すと、ずれたときに get-serial-port-output が probe で潰されて
# 黙って空になる。Runner が online にならなかったときの唯一の診断が消える。
try "Runner のゾーンをスクリプト側に写し直す" \
    scripts/setup-gcp-test/verify-runner.sh \
    '  zone="$(gcp_runner_config_value "$config" zone)" || return 1' \
    '  zone="asia-northeast1-a"'

# 版のピンが空のまま進むと、照合が「取得できなかった」側の警告に紛れて黙って消える。
try "gitlab_runner の値が無い・空でも止めない" \
    scripts/setup-gcp-test/lib/common.sh \
    'if v is None or v == "":' \
    'if False:'

try "GITLAB_RUNNER_PAT を無視して backend の PAT を使う" \
    scripts/setup-gcp-test/lib/common.sh \
    '  GLR_PAT="${GITLAB_RUNNER_PAT:-$TF_HTTP_PASSWORD}"' \
    '  GLR_PAT="$TF_HTTP_PASSWORD"'

# Secret Manager を読めない（認証切れ）を「未登録」に混ぜると、Runner を作り始めて格納で落ちる。
try "Secret の一覧を読めないときに未登録として進む" \
    scripts/setup-gcp-test/bootstrap-runner-token.sh \
    '    err "Secret Manager を読めませんでした（gcloud の認証を確認してください）: $1"
    return 2' \
    '    return 1'

# ログに該当行が無いと grep が 1 を返し、pipefail と set -e で診断の途中で落ちて案内が消える。
try "診断のログが空のとき途中で落ちる形に戻す" \
    scripts/setup-gcp-test/verify-runner.sh \
    '    | tail -20 || true)"' \
    '    | tail -20)"'

try "反映の案内の後に VM を読み直さない" \
    scripts/setup-gcp-test/verify-runner.sh \
    '      (( DRY_RUN )) || runner_vm_restarted "$zone" "$targets_tsv" || return 1' \
    '      :'

try "案内の後も最終起動が古いままなのに進む" \
    scripts/setup-gcp-test/verify-runner.sh \
    '    1) err "VM の最終起動（${RUNNER_VM_LAST_START}）がまだ token の書き込みより前です。停止・起動してから流し直してください"
       return 1 ;;' \
    '    1) return 0 ;;'

# 空の値と書式変更を1つの文言に丸めると、空を踏んだ人が tfvars の書式を疑う。
try "空の値と書式変更の文言を混ぜる" \
    scripts/setup-gcp-test/lib/common.sh \
    '  [[ "$value" != "$lines" ]] \
    || die "${scope} の ${key} の値を読めませんでした（書式が変わった可能性があります）: ${lines}"
  [[ -n "$value" ]] \
    || die "${scope} の ${key} の値が空です（このスクリプトは空の値を受け付けません）: ${lines}"' \
    '  [[ -n "$value" && "$value" != "$lines" ]] \
    || die "${scope} の ${key} の値を読めませんでした（書式が変わった可能性があります）: ${lines}"'

# 並行 MR の合流で check 群がまるごと落ちる形。FAIL は 1 件も出ないので、
# 出力の "0 failed" を見ている限り緑のまま通る。件数ガードだけが検出できる。
try "spec から check を1件落とす" \
    scripts/tests/setup-gcp-test.spec.sh \
    'check "アンカーを読めなければ合格にしない" nonzero "読めませんでした" \
  ci_changes_cover_spec_inputs "${TMPWORK}/ci-renamed.yml" setup_test_spec_changes \
    "$0" "${HERE}/setup-gcp-test.mutation.sh"
' \
    ''

# 今回の事故（0393bebb）と同じ形。モジュールだけを触る MR で spec が起動しない。
# 同じ行は GCP の validate / plan ジョブの changes: にもあるので、setup_test_spec 側の
# 直前のコメント行ごと名指しする（下の「素の ** に戻す」も同じ）。
try "changes: から GCP モジュールを落とす" \
    .gitlab-ci.yml \
    '        # 片方だけ古くなるため、GCP モジュール全体を対象にする（実行は alpine + bash で数秒）。
        - terraform/modules/gcp/**/*
' \
    '        # 片方だけ古くなるため、GCP モジュール全体を対象にする（実行は alpine + bash で数秒）。
'

# 行はあるがディレクトリ再帰にならない形。GitLab は FNM_PATHNAME で照合するため
# 末尾が素の ** だと直下にしか当たらず、上の削除と同じ結果になる。
# 前方一致で判定していると **/* と区別が付かず「覆っています」で素通りする。
try "changes: の末尾を素の ** に戻す" \
    .gitlab-ci.yml \
    '        # 片方だけ古くなるため、GCP モジュール全体を対象にする（実行は alpine + bash で数秒）。
        - terraform/modules/gcp/**/*
' \
    '        # 片方だけ古くなるため、GCP モジュール全体を対象にする（実行は alpine + bash で数秒）。
        - terraform/modules/gcp/**
'

# runner_template_spec 側の同じ腐り方。gitlab-runner にサブディレクトリを作った
# 瞬間に、そこだけ検査が起動しなくなる。
try "runner_template_spec の changes: を素の ** に戻す" \
    .gitlab-ci.yml \
    '        - terraform/modules/gcp/gitlab-runner/**/*
' \
    '        - terraform/modules/gcp/gitlab-runner/**
'

# 生パスの取り出しは、sed の区切り | と交替 (a|b) の | が衝突して一度まるごと
# 死んでいた。落ちても代入が空文字になるだけで、${ROOT} 経由の参照だけで
# paths が非空になるため「覆っています」と合格していた。
try "生パス取り出しの sed の区切りを | に戻す" \
    scripts/tests/setup-gcp-test.spec.sh \
    '    | sed -E '"'"'s#^([[:space:]]*|=")##; s#/$##'"'"' | sort -u)"
' \
    '    | sed -E '"'"'s|^([[:space:]]*|=")||; s|/$||'"'"' | sort -u)"
'

# 取り出しの形ごとに 0 件を落とすガード。合算だけを見ていると、片方が死んでも
# もう片方が非空なら通る（上の変異が緑になる状態そのもの）。
try "取り出しの 0 件ガードを合算だけに戻す" \
    scripts/tests/setup-gcp-test.spec.sh \
    '  if [[ -z "$root_refs" ]]; then
    echo "ERROR: $* から \${ROOT} 経由の terraform / kubernetes 参照を読めませんでした（書式が変わったか、取り出しが壊れています）"
    rc=1
  fi
  if [[ -z "$bare_refs" ]]; then
    echo "ERROR: $* から生パスの terraform / kubernetes 参照を読めませんでした（書式が変わったか、取り出しが壊れています）"
    rc=1
  fi
' \
    '  :
'

# 生パスの参照先が消えたときに黙って候補から外す形。terraform 側のリネームが
# 照合から静かに消え、気づくのは mutation の件数ガードが落ちたときになる。
try "生パス参照の陳腐化を黙って見逃す" \
    scripts/tests/setup-gcp-test.spec.sh \
    '    if [[ ! -e "${ROOT}/${ref}" ]]; then
      echo "ERROR: スクリプトが読む ${ref} がリポジトリにありません（参照が陳腐化しています）"
      rc=1
      continue
    fi
' \
    '    [[ -e "${ROOT}/${ref}" ]] || continue
'

# 形の検査がクォート付き（- "dir/**"）を見ない形。YAML としては等価なので、
# その書き方だけが検査を素通りする。
try "形の検査からクォートを外す" \
    scripts/tests/setup-gcp-test.spec.sh \
    '  bad="$(grep -nE "^[[:space:]]*-[[:space:]]+${q}?[A-Za-z0-9_./*-]+[*][*]${q}?[[:space:]]*$" "$ci")" || true
' \
    '  bad="$(grep -nE "^[[:space:]]*-[[:space:]]+[A-Za-z0-9_./*-]+[*][*][[:space:]]*$" "$ci")" || true
'

# アンカー側のクォート剥がしを外す形。正しい **/* でもどのパスにも当たらず、
# 「覆われていません」という的外れな ERROR になる。
try "アンカーのクォート剥がしを外す" \
    scripts/tests/setup-gcp-test.spec.sh \
    '      sub(/^["\047]/, ""); sub(/["\047]$/, "")
' \
    ''

# スクリプトが写している名前の写し元が変わったのに、写した先が置き去りになる形。
# import は別の keyring を見に行き、診断は別の VM を見に行く。
try "kms の name_prefix を変える" \
    terraform/modules/gcp/kms/main.tf \
    '  name_prefix = "my-infra-${var.environment}"' \
    '  name_prefix = "infra-${var.environment}"'

try "Runner の name_prefix を変える" \
    terraform/modules/gcp/gitlab-runner/main.tf \
    '  name_prefix = "my-infra-${var.environment}"' \
    '  name_prefix = "infra-${var.environment}"'

try "Runner の VM 名の接尾辞を変える" \
    terraform/modules/gcp/gitlab-runner/main.tf \
    '  instance_name = "${local.name_prefix}-gitlab-runner"' \
    '  instance_name = "${local.name_prefix}-runner-vm"'
try "apply SA 名の照合を外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '    || die "config.sh の CI_APPLY_SA が global/gcp の account_id（${apply_id}）と食い違っています: ${CI_APPLY_SA}"' \
    '    || :'

try "plan SA 名の照合を外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '    || die "config.sh の CI_PLAN_SA が global/gcp の account_id（${plan_id}）と食い違っています: ${CI_PLAN_SA}"' \
    '    || :'

try "環境 root の local（apply）との照合だけ外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '    || die "${infra_dir#"${REPO_ROOT}/"}/main.tf の local.ci_apply_sa_email（${local_apply_id}）が global/gcp の account_id（${apply_id}）と食い違っています"' \
    '    || :'

try "環境 root の local（plan）との照合だけ外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '    || die "${infra_dir#"${REPO_ROOT}/"}/main.tf の local.ci_plan_sa_email（${local_plan_id}）が global/gcp の account_id（${plan_id}）と食い違っています"' \
    '    || :'

try "plan(refresh) SA 名の照合を外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '    || die "config.sh の CI_PLAN_REFRESH_SA が global/gcp の account_id（${plan_refresh_id}）と食い違っています: ${CI_PLAN_REFRESH_SA}"' \
    '    || :'

try "環境 root の local（plan_refresh）との照合だけ外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '    || die "${infra_dir#"${REPO_ROOT}/"}/main.tf の local.ci_plan_refresh_sa_email（${local_plan_refresh_id}）が global/gcp の account_id（${plan_refresh_id}）と食い違っています"' \
    '    || :'

try "local の読み取りを apply 固定に戻す（引数を無視する）" \
    scripts/setup-gcp-test/lib/common.sh \
    '  local dir="$1" local_name="$2" account_id' \
    '  local dir="$1" local_name="ci_apply_sa_email" account_id'

try "tfvars との project 照合を外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '      || die "config.sh の GCP_PROJECT_ID（${GCP_PROJECT_ID}）が ${tfvars#"${REPO_ROOT}/"} の project_id（${dir_project}）と食い違っています"' \
    '      || :'

try "project 照合を最初の root だけで打ち切る" \
    scripts/setup-gcp-test/lib/common.sh \
    '  for dir in "$global_dir" "$infra_dir" "$@"; do' \
    '  for dir in "$global_dir"; do'

try "tfvars から project_id を読めなくても通す" \
    scripts/setup-gcp-test/lib/common.sh \
    '  [[ -n "$project_id" ]] || die "${tfvars#"${REPO_ROOT}/"} から project_id を読めませんでした（書式が変わった可能性があります）"' \
    '  :'

try "global の tfvars 解決を外す（envs/<env>.tfvars を見なくする）" \
    scripts/setup-gcp-test/lib/common.sh \
    '  if [[ -f "$per_env" ]]; then' \
    '  if false; then'

try "自動ロード tfvars の書き戻し禁止を丸ごと外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '  if [[ -d "${dir}/envs" ]]; then' \
    '  if false; then'

# 禁止を「terraform.tfvars だけ」に戻す変異。指摘を受ける前の実装そのもので、
# 丸ごと外す変異だけでは 4 形式のうち 3 形式の check が本当に効いているか分からない
# （全部まとめて落ちるため、1 形式しか見ていない実装でも「検知した」と出てしまう）。
try "自動ロードの監視対象を terraform.tfvars 1 形式だけに戻す" \
    scripts/setup-gcp-test/lib/common.sh \
    '    for auto in "$legacy" "${dir}/terraform.tfvars.json" \
      "${dir}"/*.auto.tfvars "${dir}"/*.auto.tfvars.json; do' \
    '    for auto in "$legacy"; do'

try "run_step の CI SA 照合を外す" \
    scripts/setup-gcp-test.sh \
    '  assert_ci_sa_identity_matches "$TF_GLOBAL_DIR" "$TF_INFRA_DIR" "$TF_K8S_DIR"' \
    '  :'
# レビューで指摘されたブロッカーそのもの。kubectl はリソース名とラベルセレクタの
# 同時指定を実行前に拒否するため、この書き方だと判定が永久に偽になる。
try "ノード判定を name+selector 同時指定に戻す" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    if kubectl get nodes -l node-role=app -o name 2>/dev/null | grep -qx "node/${node}"; then' \
    '    if kubectl get node "$node" -l node-role=app --no-headers 2>/dev/null | grep -q .; then'

# status.phase=Running は 1/1 Ready ではない。
try "Ready 判定を捨てて Running だけを見る" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    [[ -n "$ready" && "$ready" != *false* ]] || continue' \
    '    [[ -n "$ready" ]] || continue'

# プラグインは overlay の apply -k（components/plugins）で入る。plugins/ から名指しで apply -f する形に
# 戻ると、overlay と二重管理になる（どちらで入ったか分からず、片方だけ消しても残る）。
try "plugins/ からの名指しの apply -f を足し戻す" \
    scripts/setup-gcp-test/apply-kong.sh \
    '  run kubectl apply -k "$KONG_OVERLAY" || return 1
' \
    '  run kubectl apply -k "$KONG_OVERLAY" || return 1
  run kubectl apply -f "${REPO_ROOT}/kubernetes/test/kong/plugins/templates/ip-restriction.yaml" || return 1
'

# 入ったかの確認の対象から file-log を外すと、JSON のアクセスログが出ないまま完了と言う。
try "入ったかの確認の対象から file-log を外す" \
    scripts/setup-gcp-test/apply-kong.sh \
    'readonly KONG_NAMED_PLUGINS=(bot-detection injection-protection request-size-limiting response-transformer file-log opentelemetry)' \
    'readonly KONG_NAMED_PLUGINS=(bot-detection injection-protection request-size-limiting response-transformer opentelemetry)'

# file-log の伏せ字なしの JSON が _Default に入って 30 日残る形。
try "_Default の除外の確認を外す" \
    scripts/setup-gcp-test/apply-kong.sh \
    '  assert_kong_proxy_excluded_from_default || return 1' \
    '  :'

try "無効にした除外も有効と数える" \
    scripts/setup-gcp-test/apply-kong.sh \
    '        if e.get("disabled"):
            continue' \
    '        if False:
            continue'

# Cloud Logging のクエリでは OR が AND より強い。最上位の空白（AND・暗黙の AND）を見ないと、絞られた除外を有効と数える。
try "最上位の AND で絞った除外も有効と数える" \
    scripts/setup-gcp-test/apply-kong.sh \
    '        elif not quoted and depth == 0 and c.isspace() and f[start:i].strip():
            return []' \
    '        elif False:
            return []'

try "除外の項を完全一致ではなく部分一致で探す" \
    scripts/setup-gcp-test/apply-kong.sh \
    '        if term in top_level_or_terms(e.get("filter") or ""):' \
    '        if term in (e.get("filter") or ""):'

try "_Default を照会できないことを「除外が無い」に丸める" \
    scripts/setup-gcp-test/apply-kong.sh \
    '--format=json)" || return 2' \
    '--format=json)" || return 1'

try "判定の想定外の失敗を「除外が無い」の案内に流す" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    1)
      err "_Default に Kong の proxy のログの有効な除外がありません"' \
    '    1|127)
      err "_Default に Kong の proxy のログの有効な除外がありません"'

try "JSON として読めない応答を「除外が無い」に丸める" \
    scripts/setup-gcp-test/apply-kong.sh \
    'except Exception:
    rc = 2' \
    'except Exception:
    rc = 1'

try "名指しのプラグインの種類を見ない" \
    scripts/setup-gcp-test/apply-kong.sh \
    '      if [[ "$plugin_type" != "$plugin" ]]; then' \
    '      if false; then'

try "API 層の WAF の取得失敗を握りつぶす" \
    scripts/setup-gcp-test/apply-kong.sh \
    '      if ! plugin_type="$(kubectl get kongclusterplugin "$plugin" -o jsonpath='\''{.plugin}'\'' 2>/dev/null)"; then' \
    '      if ! plugin_type="$(kubectl get kongclusterplugin "$plugin" -o jsonpath='\''{.plugin}'\'' 2>/dev/null || echo "$plugin")"; then'

# Kong が設定を拒否していても「完了」と言う形（skip-validation で壊れた config も apply は通る）。
try "失敗した push の回数を比べない" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    if [[ "$failed_after" != "$failed_before" ]]; then' \
    '    if false; then'

try "メトリクスを取らずに 0 回と答える" \
    scripts/setup-gcp-test/apply-kong.sh \
    'kong_failed_pushes() {
' \
    'kong_failed_pushes() {
  echo 0; return 0
'

try "カウンタの宣言を確かめない" \
    scripts/setup-gcp-test/apply-kong.sh \
    "  grep -q '^# TYPE ingress_controller_configuration_push_count counter' <<<\"\$metrics\" || return 1
  awk '/^ingress_controller_configuration_push_count\\{/ && /protocol=\"db-less\"/" \
    "  :
  awk '/^ingress_controller_configuration_push_count\\{/ && /protocol=\"db-less\"/"

try "Konnect への同期の失敗も数える" \
    scripts/setup-gcp-test/apply-kong.sh \
    '/ && /protocol="db-less"/ && /success="false"/' \
    '/ && /success="false"/'

# Konnect が拒否していても「完了」と言う形。
try "Konnect の取得でカウンタの宣言を確かめない" \
    scripts/setup-gcp-test/apply-kong.sh \
    "  grep -q '^# TYPE ingress_controller_configuration_push_count counter' <<<\"\$metrics\" || return 1
  awk '/^ingress_controller_configuration_push_count\\{/ && /protocol=\"deck\"/" \
    "  :
  awk '/^ingress_controller_configuration_push_count\\{/ && /protocol=\"deck\"/"

try "Konnect の拒否回数を比べない" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    if (( rejected != rejected0 )); then' \
    '    if false; then'

try "Konnect に届かなかったのも拒否に数える" \
    scripts/setup-gcp-test/apply-kong.sh \
    ' && /success="false"/ && !/failure_reason="network"/ { rejected += $NF }' \
    ' && /success="false"/ { rejected += $NF }'

try "Konnect への送信を待たずに 1 回だけ見る" \
    scripts/setup-gcp-test/apply-kong.sh \
    '      (( sent != sent0 || SECONDS >= deadline )) && break' \
    '      break'

try "不達を成功と言う" \
    scripts/setup-gcp-test/apply-kong.sh \
    '      if (( unreached != unreached0 )); then' \
    '      if false; then'

try "送信が無いとき直近の拒否リソース数を見ない" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    elif (( broken > 0 )); then' \
    '    elif false; then'

try "Konnect への同期の記録の有無を見ない" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    elif (( ! seen )); then' \
    '    elif false; then'

# 拒否で止まった後の再実行で合格してしまう形。
try "送信が無く拒否が残るとき backoff のログを見ない" \
    scripts/setup-gcp-test/apply-kong.sh \
    "      if grep 'konnect-config-synchronizer' <<<\"\$logs\" | grep -q 'update skipped due to a backoff'; then" \
    '      if false; then'

try "backoff を見るログを取れなくても進む" \
    scripts/setup-gcp-test/apply-kong.sh \
    '      if ! logs="$(kubectl -n kong logs "$KONG_OPERATOR_DEPLOY" --since="$(( SECONDS - started + 5 ))s")"; then' \
    '      if ! logs="$(kubectl -n kong logs "$KONG_OPERATOR_DEPLOY" --since="$(( SECONDS - started + 5 ))s" || true)"; then'

try "待ちの上限が送信間隔より短くても進む" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    if (( KONG_KONNECT_SYNC_TIMEOUT < KONG_KONNECT_SYNC_PERIOD )); then' \
    '    if false; then'

try "待っている間の KIC の再起動を見ない" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    if (( sent < sent0 || rejected < rejected0 || unreached < unreached0 )); then' \
    '    if false; then'

try "gke-gcloud-auth-plugin の前提確認を外す" \
    scripts/setup-gcp-test/apply-kong.sh \
    '  require_cmd kubectl gke-gcloud-auth-plugin' \
    '  require_cmd kubectl'

# クラスターに触れていないのに「確認しました」と出す形。
try "dry-run でも前提を確認したと言う" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    printf '\''\033[0;90m[ DRY ]\033[0m 前提確認（Gateway API CRD・kong namespace）を飛ばす\n'\''' \
    '    ok "前提を確認しました（Gateway API CRD・kong namespace）"'

# l4-rbs は Service 作成時にしか効かない。判定が常に真だと、target pool ベースで
# 作られていても4条件が揃って「完了」と報告される。
try "LB 方式の判定を常に真にする" \
    scripts/setup-gcp-test/apply-kong.sh \
    '  backend="$(forwarding_rule_backend "$ip")" || return 1
  [[ -n "$backend" ]]
}' \
    '  backend="$(forwarding_rule_backend "$ip")" || return 1
  [[ -n "$backend" ]] || return 0
}'

# probe に戻す形。gcloud の取得失敗が「backendService が空」と同じになり、
# 正しく l4-rbs で立っている Gateway に「作り直せ」と指示する。
try "転送ルールの取得失敗を空と同じに丸める" \
    scripts/setup-gcp-test/apply-kong.sh \
    '  backend="$(forwarding_rule_backend "$ip")" || return 1
  [[ -n "$backend" ]]
}' \
    '  backend="$(forwarding_rule_backend "$ip")" || :
  [[ -n "$backend" ]]
}'

# 診断側で取得失敗を素通りさせると、確定していないのに破壊的な手順を出す。
try "取得失敗でも作り直しの手順を出す" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    err "gcloud の認証 / compute.forwardingRules.list 権限を確認してから、この診断をやり直してください"
    return 0' \
    '    err "gcloud の認証 / compute.forwardingRules.list 権限を確認してから、この診断をやり直してください"'

# probe に戻す形。認証切れでも「無し = KonnectExtension は存在しない」と丸めて誤報する。
try "KonnectExtension の取得失敗を無しに丸める" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    if ! konnect="$(kubectl get konnectextension -n kong --no-headers 2>/dev/null)"; then' \
    '    if ! konnect="$(kubectl get konnectextension -n kong --no-headers 2>/dev/null || true)"; then'

# 空の digest を突き合わせ表に貼ると「digest が無い」が事実として表に載る。
try "digest の取得失敗を黙って通す" \
    scripts/setup-gcp-test/apply-kong.sh \
    '      warn "DataPlane image digest を取得できませんでした（突き合わせ表に貼る値は手動で確認してください）"' \
    '      :'

# 全 Pod を見るのをやめると、ロールアウト中に items[0] が旧 Pod を掴んだ実行だけ
# 偽になり、判定が実行ごとに揺れる。
try "Pod 走査を最初の1件で打ち切る" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    [[ -n "$ready" && "$ready" != *false* ]] || continue' \
    '    [[ -n "$ready" && "$ready" != *false* ]] || return 1'

# 取得失敗を 0 件に丸めると、認証切れでも「違反はありません」と肯定報告する。
try "イベントの取得失敗を 0 件と同じ文言にする" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    warn "kong namespace の Warning イベントを取得できませんでした（0 件ではなく取得失敗です）"' \
    '    :'

try "Service を数えられなかったことを 0 件に丸める" \
    scripts/setup-gcp-test/apply-kong.sh \
    '  out="$(kubectl get svc -n kong -l "$1" -o name 2>/dev/null)" || return 1' \
    '  out="$(kubectl get svc -n kong -l "$1" -o name 2>/dev/null)" || out=""'

# gateway-name ラベルは KGO 2.2.0 で入った。版に触れないと、同じ「タイムアウト」
# しか出ないので nodeSelector / Kyverno を疑う方向へ調査が向かう。
try "operator の版のヒントを消す" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    err "このラベルは Kong Operator 2.2.0（GEP-1762 伝播）で入ったものです。operator の版を確認してください"' \
    '    :'

# 診断関数が正しくても、失敗経路から呼ばれなければ人には何も届かない。
try "EXTERNAL-IP 失敗時の診断呼び出しを外す" \
    scripts/setup-gcp-test/apply-kong.sh \
    '    ingress_selector_diagnosis' \
    '    :'

# wait を外すと、Vault 側の konnect_pat が壊れていても Gateway の wait まで
# 進んでしまい、失敗の原因が Konnect/Vault 側にあると分からなくなる。
try "APIAuthValid の wait_until を外す" \
    scripts/setup-gcp-test/apply-kong.sh \
    '  wait_until "Konnect 認証（APIAuthValid=True）" "$GATEWAY_WAIT_TIMEOUT" "$GATEWAY_WAIT_INTERVAL" \
    konnect_api_auth_valid || return 1' \
    '  :'

try "Control Plane の Programmed wait_until を外す" \
    scripts/setup-gcp-test/apply-kong.sh \
    '  wait_until "Control Plane（Programmed=True）" "$GATEWAY_WAIT_TIMEOUT" "$GATEWAY_WAIT_INTERVAL" \
    control_plane_programmed || { control_plane_diagnosis; return 1; }' \
    '  :'

# 名前をリテラルに戻す形。既定環境（test）では展開結果と一致するため、値の比較だけでは
# 検出できない。式であること自体を見ているかを確かめる。
try "Control Plane 名を test リテラルへ書き戻す" \
    scripts/setup-gcp-test/apply-kong.sh \
    '  kubectl get konnectgatewaycontrolplane "my-infra-${GCP_ENVIRONMENT}-control-plane" -n kong' \
    '  kubectl get konnectgatewaycontrolplane "my-infra-test-control-plane" -n kong'

# 写し元（マニフェスト）側だけを改名する形。apply-kong.sh は存在しないオブジェクトを
# 待ち続け、症状は「Control Plane（Programmed=True）がタイムアウト」にしかならない。
try "マニフェストの Control Plane 名だけを改名" \
    kubernetes/test/kong/components/konnect/control-plane.yaml \
    '  name: my-infra-test-control-plane' \
    '  name: my-infra-test-control-plane-renamed'

# 上2つの照合は、マニフェストを覆う changes: が消えると「起動しない検査」になる。
# 置換対象は kustomize_lint 側の同じ行と区別できる形で名指しする。
# ファイル先頭からの最初の一致を置換する実装なので、行だけを渡すと
# setup_test_spec ではなく kustomize_lint の changes: を壊してしまい、
# 「壊したのに spec が通った」という誤った MISS になる（実測）。
try "changes: から Kong のマニフェストを外す" \
    .gitlab-ci.yml \
    '        # スクリプトが存在しないオブジェクトを待つ形を静的に検出できない。
        - kubernetes/test/kong/**/*' \
    '        # スクリプトが存在しないオブジェクトを待つ形を静的に検出できない。
        - kubernetes/test/kong/base/kustomization.yaml'

# ---------------------------------------------------------------- 環境名の照合

# 環境名は Secret 名・VM 名・KMS prefix・state 名・参照先 root の起点。照合が
# 無いと、上書きされた環境名のままスクリプトだけ別環境の名前を見に行く。
try "run_step の環境名照合を外す" \
    scripts/setup-gcp-test.sh \
    '  assert_gcp_environment_matches "$TF_INFRA_DIR"' \
    '  :'

try "環境名の比較を外して常に通す" \
    scripts/setup-gcp-test/lib/common.sh \
    '  [[ "$tf_environment" == "$GCP_ENVIRONMENT" ]] \
    || die "config.sh の GCP_ENVIRONMENT（${GCP_ENVIRONMENT}）が ${infra_dir#"${REPO_ROOT}/"}/main.tf の local.environment（${tf_environment}）と食い違っています"' \
    '  :'

try "root から local.environment を読めなくても通す" \
    scripts/setup-gcp-test/lib/common.sh \
    '  [[ -n "$environment" ]] || die "${dir}/main.tf から local.environment を読めませんでした（書式が変わった可能性があります）"' \
    '  :'

# Secret 名をリテラルで持つ形。展開後の値は既定値では導出結果と一致するため、
# 値どうしの比較では気づけない。式の形を見る check が唯一の検知元。
try "config.sh の Secret 名をリテラルにする" \
    scripts/setup-gcp-test/lib/config.sh \
    'readonly RUNNER_TOKEN_SECRET_ID="my-infra-${GCP_ENVIRONMENT}-gitlab-runner-token"' \
    'readonly RUNNER_TOKEN_SECRET_ID="my-infra-test-gitlab-runner-token"'

# test リテラルへの逆戻り。展開後の値は同じなので、式の形の check だけが検知元。
try "config.sh の infra root を test リテラルに戻す" \
    scripts/setup-gcp-test/lib/config.sh \
    'TF_INFRA_DIR="${REPO_ROOT}/terraform/environments/gcp/${GCP_ENVIRONMENT}/infra"' \
    'TF_INFRA_DIR="${REPO_ROOT}/terraform/environments/gcp/test/infra"'

try "config.sh の k8s state 名を test リテラルに戻す" \
    scripts/setup-gcp-test/lib/config.sh \
    'TF_STATE_K8S="gcp-${GCP_ENVIRONMENT}-k8s"' \
    'TF_STATE_K8S="gcp-test-k8s"'

# 出どころ側が戻る形。両側リテラルだと照合は一致するので、取り出し時点のガードだけが検知元。
try ".gitlab-ci.yml の state 名を test リテラルに戻す" \
    .gitlab-ci.yml \
    '  GCP_TF_STATE_NAME: "gcp-${GCP_ENVIRONMENT}-infra"' \
    '  GCP_TF_STATE_NAME: "gcp-test-infra"'

# Runner タグの 3 通りの壊れ方。CI はリテラル・手元は導出という非対称なので、
# 「片側だけ環境を変える」「CI 側を式に直す」「手元をリテラルに戻す」を別々に見る。
try "config.sh の Runner タグを test リテラルに戻す" \
    scripts/setup-gcp-test/lib/config.sh \
    'readonly RUNNER_TAGS=(self-hosted "gcp/${GCP_ENVIRONMENT}")' \
    'readonly RUNNER_TAGS=(self-hosted "gcp/test")'

try ".gitlab-ci.yml の Runner タグだけ環境をずらす" \
    .gitlab-ci.yml \
    '  GCP_RUNNER_TAG: "gcp/test"' \
    '  GCP_RUNNER_TAG: "gcp/staging"'

# tags: の中で ${} は 1 段しか展開されず未展開のまま残る。「導出に直す」形の
# 変更はジョブを全 stuck にするので、書かれたこと自体を落とす。
try ".gitlab-ci.yml の Runner タグを GCP_ENVIRONMENT の式に直す" \
    .gitlab-ci.yml \
    '  GCP_RUNNER_TAG: "gcp/test"' \
    '  GCP_RUNNER_TAG: "gcp/${GCP_ENVIRONMENT}"'

# CI と手元がそれぞれ内部で整合したまま別の環境を指す形。CI の値どうしの照合も
# 手元の式の形の照合も通るので、導出の入力（config.sh の既定値）を見る check だけが検知元。
try "config.sh の既定 GCP_ENVIRONMENT だけ環境をずらす" \
    scripts/setup-gcp-test/lib/config.sh \
    ': "${GCP_ENVIRONMENT:=test}"' \
    ': "${GCP_ENVIRONMENT:=staging}"'

# パイプライン変数で GCP_ENVIRONMENT だけ上書きされる経路は、ファイル上の値しか読まない
# 静的検査には現れない。CI 側の実行時ガードが消えたことを spec が落とすことを見る。
try ".gcp_terraform_base の Runner タグ実行時ガードを無効化する" \
    .gitlab-ci.yml \
    '      if [ "${GCP_RUNNER_TAG}" != "gcp/${GCP_ENVIRONMENT}" ]; then' \
    '      if false; then'

# 軸を名前から落として identity 軸の check と同名にする形。FAIL 行に出るのは
# check 名だけなので、同名だとログからはどちらが落ちたか分からない。spec 側の
# 重複検出だけが detected にできる。check 名の記録そのものを外した場合も、この
# 変異が MISS に変わって鳴る。
try "環境名の check を identity 軸と同名にする" \
    scripts/tests/setup-gcp-test.spec.sh \
    'check "環境名の食い違いは単独ステップ実行でも GCP を叩く前に落ちる"' \
    'check "GCP_PROJECT_ID の食い違いは単独ステップ実行でも GCP を叩く前に落ちる"'

try "envs/*.tfvars の project_id 重複検出を外す" \
    scripts/setup-gcp-test/lib/common.sh \
    '        && die "${f#"${REPO_ROOT}/"} と ${seen_file[i]#"${REPO_ROOT}/"} の project_id が同じです（${project}）。1つの project を2本の state が管理してはいけません"' \
    '        && :'

try "envs/*.tfvars が 0 件でも合格にする" \
    scripts/setup-gcp-test/lib/common.sh \
    '  (( ${#files[@]} > 0 )) || die "${rel} に *.tfvars が1本もありません"' \
    '  :'

try "envs/ ごと消えていても合格にする" \
    scripts/setup-gcp-test/lib/common.sh \
    '  [[ -d "$envs_dir" ]] || die "${rel} がありません（envs/ 方式が壊れています）"' \
    '  :'

try "bootstrap-global から一意性の確認を外す" \
    scripts/setup-gcp-test/bootstrap-global.sh \
    '  assert_env_tfvars_projects_unique "${TF_GLOBAL_DIR}/envs" || return 1' \
    '  :'

try "preflight が group で渡された行を「登録なし」と誤警告する" \
    scripts/setup-gcp-test/preflight.sh \
    '    elif grep -qF '"'"'"group:'"'"' <<<"$line"; then' \
    '    elif false; then'

try "preflight の行抽出の grep が、行の無い tfvars で set -e に殺される" \
    scripts/setup-gcp-test/preflight.sh \
    '    line="$(grep -E "^${list}[[:space:]]*=" "$tfvars" || true)"' \
    '    line="$(grep -E "^${list}[[:space:]]*=" "$tfvars")"'

try "preflight が tfvars の行末コメントまで値として数える" \
    scripts/setup-gcp-test/preflight.sh \
    '    line="${line%%#*}"' \
    '    :'

try "環境 root が無いことを書式の問題と同じ文言で報告する" \
    scripts/setup-gcp-test/lib/common.sh \
    '  [[ -f "${dir}/main.tf" ]] \
    || die "${dir#"${REPO_ROOT}/"}/main.tf がありません。GCP_ENVIRONMENT=${GCP_ENVIRONMENT} の環境 root がまだ無いか、環境名が違います"' \
    '  :'

try "staging の既定 project を test のままにする" \
    scripts/setup-gcp-test/lib/config.sh \
    '  staging) : "${GCP_PROJECT_ID:=my-infra-staging}" ;;' \
    '  staging) : "${GCP_PROJECT_ID:=my-infra-test}" ;;'

try "未知の環境名にも test の project を既定にする" \
    scripts/setup-gcp-test/lib/config.sh \
    '  *) [[ -n "${GCP_PROJECT_ID:-}" ]] \
    || die "GCP_ENVIRONMENT=${GCP_ENVIRONMENT} の既定 project がありません。GCP_PROJECT_ID を渡すか config.sh の case に足してください" ;;' \
    '  *) : "${GCP_PROJECT_ID:=my-infra-test}" ;;'

# 並行 MR が同じ class のリソースを足したのに lifecycle を書かない形（実際に起きた）。
# git は無衝突でマージするため、走査していなければ誰も気づけない。
try "prevent_destroy 無しの SA が足された状態にする" \
    terraform/global/gcp/main.tf \
    'resource "google_project_iam_member" "ci_plan_refresh" {' \
    'resource "google_service_account" "added_later" {
  account_id = "infra-added-later"
}

resource "google_project_iam_member" "ci_plan_refresh" {'

try "既存の prevent_destroy を1つ外す" \
    terraform/global/gcp/main.tf \
    '  # pool と同じ理由（30 日間 ID 予約）。
  lifecycle {
    prevent_destroy = true
  }' \
    '  #'

try "被覆の走査が 0 件でも合格にする" \
    scripts/setup-gcp-test/lib/common.sh \
    '  (( total > 0 )) || die "${rel} から resource を1つも読めませんでした（書式が変わった可能性）"' \
    '  :'

try "被覆の走査が prevent_destroy 0 件でも合格にする" \
    scripts/setup-gcp-test/lib/common.sh \
    '  (( guarded > 0 )) || die "${rel} から prevent_destroy 付きのリソースを1つも読めませんでした（書式が変わった可能性）"' \
    '  :'

# コメントを落とす処理を外す（走査が行を素で拾う形に戻す）。teardown で lifecycle を
# コメントアウトした状態を「付いている」と数えるようになるので、その形の check が落ちること。
try "被覆の走査でコメント行も数える" \
    scripts/setup-gcp-test/lib/common.sh \
    '      line = uncomment($0)' \
    '      line = $0'

# 行頭のコメントだけ落とす形に弱める（行末に書かれた prevent_destroy を数える）。
try "被覆の走査が行末コメントを数える" \
    scripts/setup-gcp-test/lib/common.sh \
    '        if (c == "#" || d == "//") { return out }' \
    '        if (i == 1 && (c == "#" || d == "//")) { return out }'

# 件数の定義を崩す（同じ resource で 2 回数える / resource の外でも数える）。
try "被覆の件数が同じ resource を 2 回数える" \
    scripts/setup-gcp-test/lib/common.sh \
    '      if (type != "" && !skip && !has && line ~ /prevent_destroy[[:space:]]*=[[:space:]]*true/) {' \
    '      if (type != "" && !skip && line ~ /prevent_destroy[[:space:]]*=[[:space:]]*true/) {'

try "被覆の件数が resource の外の行も数える" \
    scripts/setup-gcp-test/lib/common.sh \
    '      if (type != "" && !skip && !has && line ~ /prevent_destroy[[:space:]]*=[[:space:]]*true/) {' \
    '      if (!skip && !has && line ~ /prevent_destroy[[:space:]]*=[[:space:]]*true/) {'

# 走査の向きを逆に戻す（allowlist ではなく「ID が予約される type の一覧」で照合する）。
# 一覧に無い type が足されても素通りするようになるので、その形の check が落ちること。
try "被覆の走査を type の一覧照合に戻す" \
    scripts/setup-gcp-test/lib/common.sh \
    'GLOBAL_RECREATABLE_TYPES="google_project_service google_project_iam_member google_service_account_iam_member"' \
    'GLOBAL_RECREATABLE_TYPES="google_project_service google_project_iam_member google_service_account_iam_member google_kms_crypto_key"'

try "bootstrap-global から prevent_destroy の被覆確認を外す" \
    scripts/setup-gcp-test/bootstrap-global.sh \
    '  assert_global_prevent_destroy_covered "${TF_GLOBAL_DIR}/main.tf" || return 1' \
    '  :'

try "preflight で tfvars 解決の die を握り潰す（コマンド置換に戻す）" \
    scripts/setup-gcp-test/preflight.sh \
    '  local tfvars
  tfvars="$(gcp_tfvars_path "$TF_GLOBAL_DIR")" || return 1
  warn_if_not_registered "$tfvars" "$account"' \
    '  warn_if_not_registered "$(gcp_tfvars_path "$TF_GLOBAL_DIR")" "$account"'
# --- vault-login-jwt

# max_jwt_exp（既定 900 秒）超は login で必ず拒否されるが、署名までは通るので気づけない。
try "JWT の寿命を max_jwt_exp 既定（900秒）超に戻す" \
    scripts/setup-gcp-test/vault-login-jwt.sh \
    'readonly JWT_TTL_SECONDS=840' \
    'readonly JWT_TTL_SECONDS=1800'

# 直書きに戻すと写しが増えて改名時に取り残される。
try "署名する SA を config.sh でなくリテラルに戻す" \
    scripts/setup-gcp-test/vault-login-jwt.sh \
    '  plan_refresh) readonly SA="$CI_PLAN_REFRESH_SA"; readonly VAULT_ROLE="gitlab-ci-plan-${GCP_ENVIRONMENT}" ;;' \
    '  plan_refresh) readonly SA="infra-terraform-plan-refresh@my-infra-test.iam.gserviceaccount.com"; readonly VAULT_ROLE="gitlab-ci-plan-${GCP_ENVIRONMENT}" ;;'

# 照合を外すと別プロジェクトの ADC で叩いたときに原因の分かりにくい失敗になる。
try "SA identity の照合を外す" \
    scripts/setup-gcp-test/vault-login-jwt.sh \
    'assert_ci_sa_identity_matches "$TF_GLOBAL_DIR" "$TF_INFRA_DIR" "$TF_K8S_DIR" >&2' \
    ':'

# >&2 を落とすと JWT に診断ログが混ざり、成功して見えたまま TF_VAR_vault_login_jwt が壊れる。
try "照合の出力を stderr に寄せるのをやめる" \
    scripts/setup-gcp-test/vault-login-jwt.sh \
    'assert_gcp_environment_matches "$TF_INFRA_DIR" >&2' \
    'assert_gcp_environment_matches "$TF_INFRA_DIR"'

try "impersonate 失敗時の案内先を旧パスの直書きに戻す" \
    scripts/setup-gcp-test/vault-login-jwt.sh \
    '    echo "エラー: ${SA} の impersonate に失敗しました。${GLOBAL_TFVARS} の" >&2' \
    '    echo "エラー: ${SA} の impersonate に失敗しました。terraform/global/gcp/terraform.tfvars の" >&2'

# --- vault-login-jwt の CI 経路

# CI 分岐を消すと、gcloud の入っていない CI イメージで「コマンドが無い」だけの失敗になる。
# gcloud を置かない PATH で走る spec の CI 経路テストがこれを検出する。
try "CI 判定を外して常に gcloud 経路にする" \
    scripts/setup-gcp-test/vault-login-jwt.sh \
    'if [[ -n "${CI:-}" ]]; then
  # CI。GitLab OIDC → STS → IAM Credentials API の3段を curl で直接踏む。' \
    'if false; then
  # CI。GitLab OIDC → STS → IAM Credentials API の3段を curl で直接踏む。'

# role 名を CI 側に書き戻すと aud と二重管理になり、片方だけ変えたときに login が拒否される。
try "CI 側の role 名を --role-only からリテラルに戻す" \
    .gitlab-ci.yml \
    '          VAULT_LOGIN_ROLE="$(scripts/setup-gcp-test/vault-login-jwt.sh "${VAULT_LOGIN_MODE}" --role-only)" || exit 1' \
    '          VAULT_LOGIN_ROLE="gitlab-ci-plan-${GCP_ENVIRONMENT}"'

# export VAR="$(cmd)" は cmd の終了ステータスを返さない。署名に失敗しても素通りする。
try "JWT の取得を export と1行にまとめる（終了ステータスの握り潰し）" \
    .gitlab-ci.yml \
    '          VAULT_LOGIN_JWT="$(scripts/setup-gcp-test/vault-login-jwt.sh "${VAULT_LOGIN_MODE}")" || exit 1' \
    '          export TF_VAR_vault_login_jwt="$(scripts/setup-gcp-test/vault-login-jwt.sh "${VAULT_LOGIN_MODE}")"'

# 空のまま進むと、空の subject_token で STS を叩いて 400 になる（原因が出力から分からない）。
try "OIDC トークンの空チェックを外す" \
    scripts/setup-gcp-test/vault-login-jwt.sh \
    '  [[ -n "${GITLAB_OIDC_TOKEN:-}" ]] || {' \
    '  [[ -n "${GITLAB_OIDC_TOKEN:-}" || 1 ]] || {'

# 未知のオプションを位置引数に吸わせると、タイプミスが GCP_PROJECT_ID の上書きになる。
try "未知のオプションの拒否を外す" \
    scripts/setup-gcp-test/vault-login-jwt.sh \
    '    -*)          echo "エラー: 未知のオプション: ${arg}" >&2; usage; exit 1 ;;' \
    ''

# --- .gcp_terraform_k8s_vault_base の Vault 配線（以前
# .gcp_terraform_k8s_base から Vault 専用ロジックを .gcp_terraform_k8s_vault_base に
# 切り出したため、対象テンプレート名が変わっている）

# 既定を空でなくすと、このテンプレートを継承する全ジョブが Vault に触りにいく。
try "VAULT_LOGIN_MODE の既定を空でなくす" \
    .gitlab-ci.yml \
    '    VAULT_LOGIN_MODE: ""' \
    '    VAULT_LOGIN_MODE: "apply"'

# SA 名からジョブの意図を推測すると、推測が外れた先が write role になる。
try "Vault 分岐を SA 名の比較に戻す" \
    .gitlab-ci.yml \
    '      case "${VAULT_LOGIN_MODE}" in' \
    '      test "${GCP_SERVICE_ACCOUNT}" != "${GOOGLE_PLAN_SERVICE_ACCOUNT}" && VAULT_LOGIN_MODE=apply
      case "${VAULT_LOGIN_MODE}" in'

# 認証しない plan から版の導出を外すと、vault_kubernetes_auth_backend_config が state に
# ある限り provider が nil pointer で panic する（-refresh=false でも防げない）。
# AWS の .terraform_base にも同じ export があるため、次の行まで含めて GCP 側を名指しする。
try "認証しない plan から vault_version_override の導出を外す" \
    .gitlab-ci.yml \
    '      export TF_VAR_vault_version_override="${VAULT_SERVER_VERSION}"
    - !reference [.gcp_shared, terraform_init_k8s]' \
    '      : "${VAULT_SERVER_VERSION}"
    - !reference [.gcp_shared, terraform_init_k8s]'

# 直書きに戻すと tfvars と二重管理になり、Vault を上げたとき片方だけ古くなる。
try "vault_version_override を tfvars 由来から直書きに戻す" \
    .gitlab-ci.yml \
    '      VAULT_SERVER_VERSION="$(sed -n '"'"'s|^ *"hashicorp/vault:\([0-9][0-9.]*\)\(@sha256:[0-9a-f]\{64\}\)\{0,1\}",*$|\1|p'"'"' "${GCP_TF_ROOT_K8S}/terraform.tfvars" | sort -u)"' \
    '      VAULT_SERVER_VERSION="1.21.2"'

# 導出元を infra root に取り違えると、plan 対象と別の tfvars を読む。
# 同じ tfvars は gke_get_credentials も読むので、sed 式の末尾ごと名指しする。
try "vault_version_override の導出元を plan 対象外の root にする" \
    .gitlab-ci.yml \
    '\{0,1\}",*$|\1|p'"'"' "${GCP_TF_ROOT_K8S}/terraform.tfvars" | sort -u)"' \
    '\{0,1\}",*$|\1|p'"'"' "${GCP_TF_ROOT}/terraform.tfvars" | sort -u)"'

# tfvars 側の書式が変わると CI は空で落ちる。spec が事前に落とすことを見る。
try "tfvars の allowed_images から hashicorp/vault のタグを読めなくする" \
    terraform/environments/gcp/test/kubernetes/terraform.tfvars \
    '      "hashicorp/vault:1.21.2",' \
    '      "hashicorp/vault@sha256:0000000000000000000000000000000000000000000000000000000000000000",'

# タグが2つあると CI はどちらを使うか決められず落ちる。spec が事前に落とすことを見る。
try "tfvars の allowed_images に hashicorp/vault のタグを2つ置く" \
    terraform/environments/gcp/test/kubernetes/terraform.tfvars \
    '      "hashicorp/vault:1.21.2",' \
    '      "hashicorp/vault:1.21.2",
      "hashicorp/vault:1.20.0",'

# 認証する側に外から固定値が渡ると、実サーバーの版を見なくなる。
try "Vault に認証するテンプレートの実行時ガードを外す" \
    .gitlab-ci.yml \
    '      if [ -n "${TF_VAR_vault_version_override:-}" ]; then' \
    '      if false; then'

# CI が TF_VAR を渡していても、provider 側が受けていなければ panic は戻る。
try "provider から vault_version_override を外す" \
    terraform/environments/gcp/test/kubernetes/providers.tf \
    '  vault_version_override = var.vault_version_override != "" ? var.vault_version_override : null' \
    ''
# ADC を GOOGLE_APPLICATION_CREDENTIALS に置いたままにすると、vault provider の
# auth_login_gcp.credentials がそれを既定値に取り、jwt と ConflictsWith で plan が落ちる。
try "Vault ジョブの ADC を GOOGLE_APPLICATION_CREDENTIALS に戻す" \
    .gitlab-ci.yml \
    '    GOOGLE_APPLICATION_CREDENTIALS: ""' \
    '    GOOGLE_APPLICATION_CREDENTIALS: /tmp/gcp-credentials.json'

# 渡し先が base の書き出し先とずれると、google provider が資格情報を失う（存在しない
# ファイルを指しても provider は ADC へ落ちずに黙って認証なしで進む経路がある）。
# .gcp_kubectl_base にも同じ行があるので（そちらは下で別に壊す）、直前の行ごと名指しする。
try "GOOGLE_CREDENTIALS を base の書き出し先からずらす" \
    .gitlab-ci.yml \
    '    GOOGLE_APPLICATION_CREDENTIALS: ""
    GOOGLE_CREDENTIALS: /tmp/gcp-credentials.json' \
    '    GOOGLE_APPLICATION_CREDENTIALS: ""
    GOOGLE_CREDENTIALS: /tmp/gcp-adc.json'

# env を空にした以上、gcloud も同じ env からは読めない（--cred-file="" で落ちる）。
try "gcloud auth login を空の env からファイルを読む形に戻す" \
    .gitlab-ci.yml \
    'gcloud auth login --cred-file="${GOOGLE_CREDENTIALS}"' \
    'gcloud auth login --cred-file="${GOOGLE_APPLICATION_CREDENTIALS}"'

# curl -s は HTTP が何であれ 0 を返す。未初期化（501）・sealed（503）を ready と誤判定する。
# この変異は .gcp_terraform_k8s_vault_base（curl）を壊す。AWS staging（.terraform_base）は
# busybox wget で取り出す形なので、下の2つで別に壊す。
try "Vault の readiness を終了コード判定に戻す" \
    .gitlab-ci.yml \
    '            VAULT_HEALTH_CODE="$(curl -s -o /dev/null -w '"'"'%{http_code}'"'"' --connect-timeout 2 http://localhost:8200/v1/sys/health || true)"
            [ "${VAULT_HEALTH_CODE}" = "200" ] && VAULT_READY=true && break' \
    '            curl -s --connect-timeout 2 http://localhost:8200/v1/sys/health > /dev/null 2>&1 && VAULT_READY=true && break'

# wget は 2xx 以外を全部非 0 に丸めるので、standby（429）も sealed（503）も同じ失敗になる。
try "AWS staging の readiness を wget の終了コード判定に戻す" \
    .gitlab-ci.yml \
    '            VAULT_HEALTH_CODE="$(wget -S -O /dev/null -T 2 http://localhost:8200/v1/sys/health 2>&1 | sed -n '"'"'s|^ *HTTP/[0-9.]* \([0-9][0-9][0-9]\) .*|\1|p'"'"' | tail -n 1 || true)"' \
    '            wget -q -O /dev/null -T 2 http://localhost:8200/v1/sys/health && VAULT_HEALTH_CODE=200 || true'

# -q は -S の応答行ごと消すため、コードが常に空になり AWS staging の plan/apply が毎回落ちる。
try "AWS staging の readiness に wget -q を足して応答行を消す" \
    .gitlab-ci.yml \
    'wget -S -O /dev/null -T 2 http://localhost:8200/v1/sys/health' \
    'wget -q -S -O /dev/null -T 2 http://localhost:8200/v1/sys/health'

# -S の応答行は stderr に出る。2>&1 を外すとパイプに何も流れず、コードが常に空になる。
try "AWS staging の readiness で wget の stderr を捨てる" \
    .gitlab-ci.yml \
    'wget -S -O /dev/null -T 2 http://localhost:8200/v1/sys/health 2>&1 |' \
    'wget -S -O /dev/null -T 2 http://localhost:8200/v1/sys/health 2>/dev/null |'

# 以前直した点の逆戻り。AWS staging は raft HA(3レプリカ)で port-forward の約2/3が
# standby(429)に当たるため、= 200 に限定すると動いている経路を誤って落とす回帰になる。
try "AWS staging の readiness を GCP と同じ 200 限定に戻す（HA standby を弾く）" \
    .gitlab-ci.yml \
    '            case "${VAULT_HEALTH_CODE}" in
              200|429|473) VAULT_READY=true; break ;;
            esac' \
    '            [ "${VAULT_HEALTH_CODE}" = "200" ] && VAULT_READY=true && break'

# GCP（values-gcpckms.yaml）は単一ノードなので 200 以外を ready と見なしてはいけない。
# AWS 側の緩和を GCP にも持ち込むと「単一ノード構成では 200 = unsealed かつ active」という
# 前提が崩れる（GCP は standby が存在しないので 429/473 は本来出ないはずの値）。
try "GCP の readiness を AWS と同じ HA 許容（429/473）に緩める" \
    .gitlab-ci.yml \
    '            [ "${VAULT_HEALTH_CODE}" = "200" ] && VAULT_READY=true && break
            sleep 2
          done
          if [ "${VAULT_READY}" = "true" ]; then
            export TF_VAR_vault_address="http://localhost:8200"
            echo "Vault address: ${TF_VAR_vault_address} (via kubectl port-forward)"
          else
            echo "ERROR: Vault not ready via port-forward after 60s' \
    '            case "${VAULT_HEALTH_CODE}" in
              200|429|473) VAULT_READY=true; break ;;
            esac
            sleep 2
          done
          if [ "${VAULT_READY}" = "true" ]; then
            export TF_VAR_vault_address="http://localhost:8200"
            echo "Vault address: ${TF_VAR_vault_address} (via kubectl port-forward)"
          else
            echo "ERROR: Vault not ready via port-forward after 60s'

# 片方だけ上げると、GCP の k8s ジョブだけ別バージョンの Terraform が同じ state を触る。
try "TERRAFORM_VERSION を default.image のタグからずらす" \
    .gitlab-ci.yml \
    '  TERRAFORM_VERSION: "1.14.8"' \
    '  TERRAFORM_VERSION: "1.14.7"'

# 命名規約を変えたときに CI だけ取り残されると get-credentials の NotFound で落ちる。
try "CI のクラスタ名リテラルをモジュールの命名からずらす" \
    .gitlab-ci.yml \
    '      gcloud container clusters get-credentials "my-infra-${GCP_ENVIRONMENT}-cluster" --region "${GCP_REGION}" --project "${GCP_PROJECT_ID}"' \
    '      gcloud container clusters get-credentials "infra-${GCP_ENVIRONMENT}-cluster" --region "${GCP_REGION}" --project "${GCP_PROJECT_ID}"'

# kubeconfig の取得は .gcp_shared の1箇所に寄せてある。参照を外す・写しを戻すと、断片側の
# 検査（クラスタ名・tfvars の読み取り元・cred-file）がその写しを見なくなる。
try ".gcp_kubectl_base が gke_get_credentials の断片を参照しなくなる" \
    .gitlab-ci.yml \
    '    - !reference [.gcp_shared, kubectl_install]
    - !reference [.gcp_shared, gke_get_credentials]
  after_script:' \
    '    - !reference [.gcp_shared, kubectl_install]
  after_script:'

try "get-credentials の写しを断片の外に戻す" \
    .gitlab-ci.yml \
    '    - !reference [.gcp_shared, terraform_init_infra]
  script:' \
    '    - !reference [.gcp_shared, terraform_init_infra]
    - gcloud container clusters get-credentials "my-infra-${GCP_ENVIRONMENT}-cluster" --region "${GCP_REGION}"
  script:'

try ".gcp_kubectl_base の GOOGLE_CREDENTIALS を base の書き出し先からずらす" \
    .gitlab-ci.yml \
    '    # gke_get_credentials が gcloud に渡す資格情報の置き場所（.gcp_terraform_base の書き出し先）。
    GOOGLE_CREDENTIALS: /tmp/gcp-credentials.json' \
    '    # gke_get_credentials が gcloud に渡す資格情報の置き場所（.gcp_terraform_base の書き出し先）。
    GOOGLE_CREDENTIALS: /tmp/gcp-adc.json'

# project_id / region の読み取り元を infra root に戻すと、k8s root の tfvars と
# 食い違ったとき別プロジェクトへ apply する経路が開く。
# 同じ tfvars を読む行は 3 つある（project_id / region / Vault の版）。片方だけ戻しても
# 検知されることを見るため、sed 式の末尾ごと名指しして 1 行ずつ壊す。
try "project_id の読み取り元を infra root に戻す" \
    .gitlab-ci.yml \
    'project_id *= *"\([a-z0-9-]*\)".*/\1/p'"'"' "${GCP_TF_ROOT_K8S}/terraform.tfvars"' \
    'project_id *= *"\([a-z0-9-]*\)".*/\1/p'"'"' "${GCP_TF_ROOT}/terraform.tfvars"'

try "region の読み取り元を infra root に戻す" \
    .gitlab-ci.yml \
    '^ *region *= *"\([a-z0-9-]*\)".*/\1/p'"'"' "${GCP_TF_ROOT_K8S}/terraform.tfvars"' \
    '^ *region *= *"\([a-z0-9-]*\)".*/\1/p'"'"' "${GCP_TF_ROOT}/terraform.tfvars"'

# infra と k8s の tfvars が同じ project_id を指すことが崩れると、成功する向きに倒れる。
try "k8s root の project_id を infra root からずらす" \
    terraform/environments/gcp/test/kubernetes/terraform.tfvars \
    'project_id  = "my-infra-test"' \
    'project_id  = "my-infra-test-other"'

# Role を消しても terraform validate は構文しか見ず、plan もそのまま通る。
try "pods/portforward の RBAC Role を消す" \
    terraform/environments/gcp/test/kubernetes/ci-plan-rbac.tf \
    '  rule {
    api_groups = [""]
    resources  = ["pods/portforward"]
    verbs      = ["create"]
  }' \
    ''

# role 名は Terraform とスクリプト（aud の導出元）の2箇所にある。aud は role 名の後方一致で
# 検証されるため、Terraform 側だけ改名すると validate も plan も通ったまま login だけが落ちる。
try "Vault の plan(refresh) role 名を Terraform 側だけ改名する" \
    terraform/modules/gcp/vault-auth/main.tf \
    '  role                   = "gitlab-ci-plan-${var.environment}"' \
    '  role                   = "gitlab-ci-planrefresh-${var.environment}"'

# k8s root に写し戻すと、infra 側を改名しても plan も validate も通ったまま
# Vault の login だけが実行時に落ちる。
try "bound_service_accounts の SA を infra output から命名規則の直書きに戻す" \
    terraform/environments/gcp/test/kubernetes/main.tf \
    '  gitlab_runner_plan_refresh_service_account = data.terraform_remote_state.infra.outputs.ci_plan_refresh_sa_email' \
    '  gitlab_runner_plan_refresh_service_account = "infra-terraform-plan-refresh@${var.project_id}.iam.gserviceaccount.com"'

# enable-schedules
try "enable-schedules: 有効のまま作る（CLOUD が付く前に動く）" \
    scripts/setup-gcp-test/enable-schedules.sh \
    '"cron_timezone": os.environ["TZ_WANT"], "active": False}' \
    '"cron_timezone": os.environ["TZ_WANT"], "active": True}'

try "enable-schedules: CLOUD を見ずに登録済みとみなす" \
    scripts/setup-gcp-test/enable-schedules.sh \
    'and vars_of(s).get("ENV_JOB") == job and vars_of(s).get("CLOUD") == "gcp"]' \
    'and vars_of(s).get("ENV_JOB") == job]'

try "enable-schedules: タイムゾーンを見ずに登録済みとみなす" \
    scripts/setup-gcp-test/enable-schedules.sh \
    'and s.get("cron") == cron and s.get("cron_timezone") == want_tz' \
    'and s.get("cron") == cron'

# shellcheck disable=SC1003  # 置換対象の行末の \ は行継続の文字そのもの（エスケープではない）
try "enable-schedules: 一覧の取得失敗を空とみなす" \
    scripts/setup-gcp-test/enable-schedules.sh \
    'pipeline_schedules?per_page=${SCHEDULE_PAGE_SIZE}")" \' \
    'pipeline_schedules?per_page=${SCHEDULE_PAGE_SIZE}" || echo '\''[]'\'')" \'

try "enable-schedules: 1 ページちょうどを読み切れたとみなす" \
    scripts/setup-gcp-test/enable-schedules.sh \
    'if len(items) >= int(os.environ["MAX"]):' \
    'if len(items) > int(os.environ["MAX"]):'

try "enable-schedules: 書いた後に読み直さない" \
    scripts/setup-gcp-test/enable-schedules.sh \
    '  if grep -qE '\''^(create|activate|owner)'\''$'\''\t'\'' <<<"$plan"; then' \
    '  if false && grep -qE '\''^(create|activate|owner)'\''$'\''\t'\'' <<<"$plan"; then'

try "enable-schedules: --dry-run でも書き込む" \
    scripts/setup-gcp-test/enable-schedules.sh \
    '  local method="$1" path="$2" body="$3"
  if (( DRY_RUN )); then' \
    '  local method="$1" path="$2" body="$3"
  if false; then'

try "enable-schedules: 2 本目の停止を、遅れと所要を見込むと VM の停止に間に合わない時刻に置く" \
    scripts/setup-gcp-test/enable-schedules.sh \
    '"30 21 * * 1-5" stop' \
    '"40 21 * * 1-5" stop'

try "env:stop:gcp の timeout を、打ち切り後の 2 回目が VM の停止に間に合わない長さにする" \
    .gitlab-ci.yml \
    '  # 停止までに終わる長さにする（実測は 8 分前後。照合は setup-gcp-test.spec.sh）。
  timeout: 30m' \
    '  # 停止までに終わる長さにする（実測は 8 分前後。照合は setup-gcp-test.spec.sh）。
  timeout: 40m'

try "enable-schedules: 同じ組の重複を警告しない" \
    scripts/setup-gcp-test/enable-schedules.sh \
    '    if len(hits) > 1:' \
    '    if False:'

try "enable-schedules: 所有者が active でなくても見ない" \
    scripts/setup-gcp-test/enable-schedules.sh \
    '        if owner.get("state") != "active":' \
    '        if False:'

try "enable-schedules: 読み直しで所有者が active でないものを完了扱いにする" \
    scripts/setup-gcp-test/enable-schedules.sh \
    '  if grep -qE '\''^(create|activate|owner)'\''$'\''\t'\'' <<<"$plan"; then' \
    '  if grep -qE '\''^(create|activate)'\''$'\''\t'\'' <<<"$plan"; then'

try "enable-schedules: 読み直しの取得を入れ子に戻す（取得の失敗が伝わらない）" \
    scripts/setup-gcp-test/enable-schedules.sh \
    '  schedules="$(fetch_schedules)" || return 1
  plan="$(plan_schedules "$schedules" "$tz")" || die "スケジュールの差分を計算できませんでした"
  # 所有者が' \
    '  plan="$(plan_schedules "$(fetch_schedules)" "$tz")" || die "スケジュールの差分を計算できませんでした"
  # 所有者が'

# ---------------------------------------------------------------- init-vault / apply-kubernetes-ci

# 前方一致に緩めると、GCP auth method の role だけが入った途中の state を「初期化済み」と読み、
# 手順 3 の apply が終わっていないのに次へ進む。
try "init-vault: GCP auth method の判定を前方一致に緩める" \
    scripts/setup-gcp-test/init-vault.sh \
    "readonly VAULT_AUTH_ADDRESS_RE='^module\\.gcp_vault_auth\\.vault_gcp_auth_backend\\.gcp\\[0\\]\$'" \
    "readonly VAULT_AUTH_ADDRESS_RE='^module\\.gcp_vault_auth\\.vault_gcp_auth_backend'"

try "init-vault: 初期化済みでも案内する（再実行のたびに手順を出して止まる）" \
    scripts/setup-gcp-test/init-vault.sh \
    '  if vault_auth_applied "$state"; then' \
    '  if false; then'

# PAT 無しで state を読むと 401 になり、「state list の取得に失敗」に化ける。
try "init-vault から TF_HTTP_PASSWORD の require_env を外す" \
    scripts/setup-gcp-test/init-vault.sh \
    '  require_env TF_HTTP_PASSWORD GITLAB_USERNAME' \
    '  require_env GITLAB_USERNAME'

try "init-vault から GITLAB_USERNAME の require_env を外す（案内の export が空になる）" \
    scripts/setup-gcp-test/init-vault.sh \
    '  require_env TF_HTTP_PASSWORD GITLAB_USERNAME' \
    '  require_env TF_HTTP_PASSWORD'

# vault_consumers_enabled=false を外すと、KV が空のまま scalardb / keycloak / monitoring が
# timeout（最大 20 分）してロールバックする手順に戻る。
# 置換前後が行末の継続 \ まで含むため SC1003 を抑止する（行全体を literal で持つのが目的）。
# shellcheck disable=SC1003
try "init-vault: 全体の apply から vault_consumers_enabled=false を外す" \
    scripts/setup-gcp-test/init-vault.sh \
    '    "    terraform apply -var kong_wildcard_record_enabled=false -var vault_consumers_enabled=false" \' \
    '    "    terraform apply -var kong_wildcard_record_enabled=false" \'

# ロック先だけ別の state を指すと、lock は通るのに state の書き込みだけが 500 で落ちる（tf_http_env の注記）。
# shellcheck disable=SC1003  # 行末の継続 \ まで literal で持つ
try "init-vault: 案内する export のロック先を infra の state にずらす" \
    scripts/setup-gcp-test/init-vault.sh \
    '    "    export TF_HTTP_LOCK_ADDRESS=\"\$TF_HTTP_ADDRESS/lock\"" \' \
    '    "    export TF_HTTP_LOCK_ADDRESS=${state_base}/${TF_STATE_INFRA}/lock" \'

# ④ だけ済んで ⑥ が抜けていても「初期化済み」で飛ばし、Recovery Key が手元にしか残らない。
try "init-vault: 済みの判定で Recovery Key の保管を見ない" \
    scripts/setup-gcp-test/init-vault.sh \
    '    keys="$(recovery_keys_state_or_die)" || return 1
    if [[ "$keys" == "stored" ]]; then
      local newest shape' \
    '    keys="$(recovery_keys_state_or_die)" || return 1
    if true; then
      local newest shape'

# 認証切れ・権限不足を「未保管」と読むと、保管済みの環境で ⑥ をやり直させる（create が ALREADY_EXISTS で落ちる）。
try "init-vault: Secret の版の取得失敗を未保管と読む" \
    scripts/setup-gcp-test/init-vault.sh \
    '    if grep -q NOT_FOUND "$err"; then rc=4; else cat "$err" >&2; fi' \
    '    rc=4'

# gcloud の警告（stderr）を版と数えると、版が無いのに保管済みと言う。
try "init-vault: Secret の版の一覧に stderr を混ぜる" \
    scripts/setup-gcp-test/init-vault.sh \
    '    --filter="state=ENABLED" --sort-by=~createTime --format='"'"'value(name,createTime.date(tz=UTC,format="%Y-%m-%dT%H:%M:%SZ"))'"'"' 2>"$err")" || rc=$?' \
    '    --filter="state=ENABLED" --sort-by=~createTime --format='"'"'value(name,createTime.date(tz=UTC,format="%Y-%m-%dT%H:%M:%SZ"))'"'"' 2>&1)" || rc=$?'

# filter を外すと disabled の版も数え、全部 disabled の Secret を保管済みと言う。
try "init-vault: Secret の版の一覧から state=ENABLED の filter を外す" \
    scripts/setup-gcp-test/init-vault.sh \
    '    --filter="state=ENABLED" --sort-by=~createTime --format='"'"'value(name,createTime.date(tz=UTC,format="%Y-%m-%dT%H:%M:%SZ"))'"'"' 2>"$err")" || rc=$?' \
    '    --sort-by=~createTime --format='"'"'value(name,createTime.date(tz=UTC,format="%Y-%m-%dT%H:%M:%SZ"))'"'"' 2>"$err")" || rc=$?'

try "init-vault: Recovery Key の Secret 名を vault.md とずらす" \
    scripts/setup-gcp-test/init-vault.sh \
    'readonly RECOVERY_KEYS_SECRET="my-infra-${GCP_ENVIRONMENT}-vault-recovery-keys"' \
    'readonly RECOVERY_KEYS_SECRET="my-infra-${GCP_ENVIRONMENT}-vault-recovery-key"'

# 渡すと PAT が terraform_remote_state の config として k8s 層の state に平文で残る。
# shellcheck disable=SC1003  # 行末の継続 \ まで literal で持つ
try "init-vault: TF_VAR_tf_state_password を渡させる案内に戻す" \
    scripts/setup-gcp-test/init-vault.sh \
    '    "    # TF_VAR_tf_state_password は渡さない（渡すと PAT が k8s 層の state に平文で残る。README）" \' \
    '    "    export TF_VAR_tf_state_password=\"\$TF_HTTP_PASSWORD\"" \'

# shellcheck disable=SC1003  # 行末の継続 \ まで literal で持つ
try "init-vault: ⑤ の後始末から backend の PAT の unset を外す" \
    scripts/setup-gcp-test/init-vault.sh \
    '    "    # 端末 A でも: unset TF_VAR_vault_bootstrap_token TF_HTTP_PASSWORD" \' \
    '    "    # 端末 A でも: unset TF_VAR_vault_bootstrap_token" \'

try "k8s root: infra state を読むトークンを素の var 参照に戻す" \
    terraform/environments/gcp/test/kubernetes/main.tf \
    '    password = var.tf_state_password != "" ? var.tf_state_password : null' \
    '    password = var.tf_state_password'

# Enter の後の確かめ（spec は ask の答えを流し込んで step_main を最後まで通す）。
try "init-vault: Enter の後に ⑥ の Secret を確かめない" \
    scripts/setup-gcp-test/init-vault.sh \
    '  wait_recovery_keys_stored || return 1
  confirm_root_token_revoked || return 1' \
    '  confirm_root_token_revoked || return 1'

try "init-vault: Enter の後に ⑤ の revoke を聞かない" \
    scripts/setup-gcp-test/init-vault.sh \
    '  wait_recovery_keys_stored || return 1
  confirm_root_token_revoked || return 1' \
    '  wait_recovery_keys_stored || return 1'

# die して再実行させると、冒頭の判定で済みに見えて ⑤ を聞かずに抜ける。
try "init-vault: ⑥ の版が無ければ待ち直さずに止める" \
    scripts/setup-gcp-test/init-vault.sh \
    '      warn "Recovery Key の Secret（${RECOVERY_KEYS_SECRET}）に有効な版がありません。⑥ を流してから Enter"
    fi
    ask '"'"'       終わったら Enter: '"'"' >/dev/null' \
    '      die "Recovery Key の Secret（${RECOVERY_KEYS_SECRET}）に有効な版がありません。⑥ を流してから、このステップを再実行してください"
    fi
    ask '"'"'       終わったら Enter: '"'"' >/dev/null'

try "init-vault: ⑤ に何と答えても済んだことにする" \
    scripts/setup-gcp-test/init-vault.sh \
    '    [[ "$reply" == [yY] ]] && return 0' \
    '    return 0'

# 実行場所の見出しが 1 つ抜けると、その手順だけどこで流すか分からなくなる（以前、④ を別の端末で流した）。
# shellcheck disable=SC1003  # 行末の継続 \ まで literal で持つ
try "put-vault-secrets: ⑤ の見出しから実行場所を外す" \
    scripts/setup-gcp-test/put-vault-secrets.sh \
    '    "⑤ 【踏み台】Kong:" \' \
    '    "⑤ Kong:" \'

# 版があるだけで通すと、貼り間違い（2 つが 1 行につながる）に気づけない（実際に起きた）。
mut_text mut_before <<'M'
      if [[ "$shape" == "ok" ]]; then
        ok "Recovery Key は版
M
mut_text mut_after <<'M'
      if true; then
        ok "Recovery Key は版
M
try "init-vault: ⑥ の版の中身の形を確かめない" \
    scripts/setup-gcp-test/init-vault.sh \
    "$mut_before" \
    "$mut_after"

# ---- 手順の通しで足したガード（--match '通し:' でまとめて回せる）----

# 初期化済みの経路でも版の形を見ないと、貼り間違えた Recovery Key で「済み」になる。
mut_text mut_before <<'M'
      if [[ "$shape" == "ok" ]]; then
        ok "Vault は初期化済み
M
mut_text mut_after <<'M'
      if true; then
        ok "Vault は初期化済み
M
try "通し: init-vault の初期化済みの経路で版の形を見ない" \
    scripts/setup-gcp-test/init-vault.sh \
    "$mut_before" \
    "$mut_after"

# 今のクラスタより前の版（前の環境の残り）も今の Recovery Key と数える。
try "通し: init-vault が前の環境の版を除かない" \
    scripts/setup-gcp-test/init-vault.sh \
    '    (era == "after" && $2 > cut) || (era == "before" && $2 <= cut) { print $1 }' \
    '    (era == "after") || (era == "before" && $2 <= cut) { print $1 }'

# 版の並びを gcloud の既定に頼ると、今の版が 2 つあるときに古いほうを見る。
try "通し: init-vault が版を新しい順に並べない" \
    scripts/setup-gcp-test/init-vault.sh \
    '--filter="state=ENABLED" --sort-by=~createTime --format=' \
    '--filter="state=ENABLED" --format='

# PD がまだ無い（② の前）ときに古い時刻を返すと、前の環境の版を今の Recovery Key と数える。
try "通し: init-vault が Vault の PD が無いときに前の版を除かない" \
    scripts/setup-gcp-test/init-vault.sh \
    '    date -u +%Y-%m-%dT%H:%M:%SZ' \
    '    echo 1970-01-01T00:00:00Z'

# 前の環境の孤児の PD（今のクラスタより前）を今の Vault と取り違えると、前の版を保管済みと数える。
try "通し: init-vault が前の環境の孤児の PD を除かない" \
    scripts/setup-gcp-test/init-vault.sh \
    '    if t > os.environ["CLUSTER_START"]:' \
    '    if True:'

# ② の後で PD が無いのに今の時刻を返すと、⑥ を流しても抜けられない。
# shellcheck disable=SC1003  # 行末の継続 \ まで literal で持つ
try "通し: init-vault が ② の後で PD が無くても止めない" \
    scripts/setup-gcp-test/init-vault.sh \
    '    [[ "$need" == require ]] \' \
    '    [[ "$need" == never ]] \'

# 同じ PVC の PD が複数あるのに 1 つ目で切ると、どの Vault の境目か分からないまま判定する。
try "通し: init-vault が Vault の PD が複数でも止めない" \
    scripts/setup-gcp-test/init-vault.sh \
    '  if (( n > 1 )); then' \
    '  out="$(head -n 1 <<<"$out")"; if false; then'

# namespace を見ないと、別の namespace の同名 PVC（data-vault-0）の PD で切る。
try "通し: init-vault が Vault の PD の namespace を見ない" \
    scripts/setup-gcp-test/init-vault.sh \
    '            or desc.get("kubernetes.io/created-for/pvc/namespace") != os.environ["NS"]:' \
    '            or False:'

# 読めないを「無い（更地）」に混ぜると、primary 版の確認が黙って飛ぶ。
try "通し: apply-infra が unseal 鍵を読めなくても通す" \
    scripts/setup-gcp-test/apply-infra.sh \
    '  (( rc == 0 )) || die "Vault unseal 鍵 ${key} を読めませんでした。' \
    '  (( rc == 0 )) || return 0; die "Vault unseal 鍵 ${key} を読めませんでした。'

try "通し: apply-infra が unseal 鍵の primary 版の状態を見ない" \
    scripts/setup-gcp-test/apply-infra.sh \
    '  if [[ "$state" == "ENABLED" ]]; then' \
    '  if true; then'

# shellcheck disable=SC1003  # 行末の継続 \ まで literal で持つ
try "通し: apply-infra が削除済みのロールを見逃す" \
    scripts/setup-gcp-test/apply-infra.sh \
    '  [[ "$deleted" == "True" ]] \' \
    '  [[ "$deleted" == "never" ]] \'

try "通し: apply-infra がロールを読めなくても通す" \
    scripts/setup-gcp-test/apply-infra.sh \
    '  (( rc == 0 )) || die "カスタムロール ${role_id} を読めませんでした。' \
    '  (( rc == 0 )) || return 0; die "カスタムロール ${role_id} を読めませんでした。'

# 残したゾーン／ロールを取り込まないと、更地の apply が already exists で落ちる。
mut_text mut_before <<'M'
  tf_import_if_missing "$TF_INFRA_DIR" "google_dns_managed_zone.kong" \
    "projects/${GCP_PROJECT_ID}/managedZones/${zone}" \
    gcloud dns managed-zones describe "$zone" --project="$GCP_PROJECT_ID" || return 1
M
try "通し: apply-infra が残した DNS ゾーンを取り込まない" \
    scripts/setup-gcp-test/apply-infra.sh \
    "$mut_before" \
    '  :'

mut_text mut_before <<'M'
  tf_import_if_missing "$TF_INFRA_DIR" "google_project_iam_custom_role.vault_unseal_key_getter" \
    "projects/${GCP_PROJECT_ID}/roles/${role_id}" \
    gcloud iam roles describe "$role_id" --project="$GCP_PROJECT_ID" || return 1
M
try "通し: apply-infra が残したカスタムロールを取り込まない" \
    scripts/setup-gcp-test/apply-infra.sh \
    "$mut_before" \
    '  :'

# 環境の破棄を Gateway だけに戻すと、Konnect の CR の finalizer で destroy が止まる。
mut_text mut_before <<'M'
kong_destroy_command() {
  echo "kubectl delete konnectgatewaycontrolplane --all -n kong --wait --timeout=5m && kubectl delete -k ${KONG_OVERLAY}"
M
mut_text mut_after <<'M'
kong_destroy_command() {
  echo "kubectl delete gateway kong -n kong"
M
try "通し: apply-kong の環境の破棄を Gateway だけに戻す" \
    scripts/setup-gcp-test/apply-kong.sh \
    "$mut_before" \
    "$mut_after"

# Control Plane の CR を先に消さないと、認証が先に消えて Konnect 側に Control Plane が残りうる。
mut_text mut_after <<'M'
kong_destroy_command() {
  echo "kubectl delete -k ${KONG_OVERLAY}"
M
try "通し（2 回目）: apply-kong の環境の破棄で Control Plane の CR を先に消さない" \
    scripts/setup-gcp-test/apply-kong.sh \
    "$mut_before" \
    "$mut_after"

try "通し（2 回目）: apply-infra が戻せない版（DESTROYED・無し）にも restore を案内する" \
    scripts/setup-gcp-test/apply-infra.sh \
    '    DESTROY_SCHEDULED|DISABLED)' \
    '    DESTROY_SCHEDULED|DISABLED|DESTROYED|"")'

try "通し（2 回目）: init-vault が Recovery Key の中身を画面に出す" \
    scripts/setup-gcp-test/init-vault.sh \
    '      "    #   gcloud secrets versions access ${bad} --secret=${RECOVERY_KEYS_SECRET} --project=${GCP_PROJECT_ID} | pbcopy"' \
    '      "    #   gcloud secrets versions access ${bad} --secret=${RECOVERY_KEYS_SECRET} --project=${GCP_PROJECT_ID}"'

try "通し（2 回目）: tf_import_if_missing が実体確認を読めなくても通す" \
    scripts/setup-gcp-test/lib/common.sh \
    '  (( rc == 0 )) || die "${address} の実体を確かめられませんでした。' \
    '  (( rc == 0 )) || return 0; die "${address} の実体を確かめられませんでした。'

try "通し（2 回目）: describe_run が Cloud DNS の HTTPError 404 を「無い」と読まない" \
    scripts/setup-gcp-test/lib/common.sh \
    "    if grep -qE 'NOT_FOUND|HTTPError 404' \"\$err\"; then rc=4; else cat \"\$err\" >&2; fi" \
    "    if grep -qE 'NOT_FOUND' \"\$err\"; then rc=4; else cat \"\$err\" >&2; fi"

try "通し（2 回目）: init-vault が形の違いだけでも Vault の作り直しを案内する" \
    scripts/setup-gcp-test/init-vault.sh \
    '    if [[ -n "$STORE_KEYS_BAD" ]]; then' \
    '    if false; then'

try "通し（2 回目）: create-db-roles の read -rs DBADMIN_PASSWORD が空を名指ししない" \
    scripts/setup-gcp-test/create-db-roles.sh \
    'export DBADMIN_PASSWORD; [ -n \"\$DBADMIN_PASSWORD\" ] || echo' \
    'export DBADMIN_PASSWORD; true || echo'

# app-db 側（カタログ DB 側は Analytics を有効にしたときだけ出るので、件数の check が見る）。
try "通し（2 回目）: create-db-roles が pbcopy の後にクリップボードの空を確かめない" \
    scripts/setup-gcp-test/create-db-roles.sh \
    '    "      --project=${GCP_PROJECT_ID} | pbcopy" \
    "    pbpaste | grep -q . || echo' \
    '    "      --project=${GCP_PROJECT_ID} | pbcopy" \
    "    pbpaste | true || echo'

try "通し: apply-kong が 409 Conflict を見分けない" \
    scripts/setup-gcp-test/apply-kong.sh \
    "  if [[ \"\$msg\" == *'\"status\":409'* ]]; then" \
    '  if false; then'

# 2 語目を見ないと、コマンドと同じ字下げの説明（license_key の JSON を…）まで色が付く。
try "通し: 色分けが 2 語目を見ない" \
    scripts/setup-gcp-test/lib/common.sh \
    '  if [[ "$first" =~ ^[\ -~]+$ ]] && { [[ -z "$second" ]] || [[ "${second:0:1}" =~ ^[\ -~]$ ]]; }; then' \
    '  if [[ "$first" =~ ^[\ -~]+$ ]]; then'

# 中身が違う今の版の無効化を案内しないと、入れ直しても壊れた版が ENABLED のまま残る。
try "通し: init-vault が中身の違う版の無効化を案内しない" \
    scripts/setup-gcp-test/init-vault.sh \
    '    [[ "$shape" == "ok" ]] || bad="$newest"' \
    '    [[ "$shape" == "ok" ]] || :'

# shellcheck disable=SC1003  # 行末の継続 \ まで literal で持つ
try "init-vault: Enter の後に GCP auth method を確かめない" \
    scripts/setup-gcp-test/init-vault.sh \
    '    vault_auth_applied "$state" && break' \
    '    break'

try "init-vault: ⑥ だけの案内の後に版を確かめない" \
    scripts/setup-gcp-test/init-vault.sh \
    '    wait_recovery_keys_stored || return 1
    # ⑥ が抜けた環境は' \
    '    # ⑥ が抜けた環境は'

try "init-vault: ⑥ だけの案内の後に ⑤ の revoke を聞かない" \
    scripts/setup-gcp-test/init-vault.sh \
    '    confirm_root_token_revoked || return 1
    hr' \
    '    hr'

# 余裕が大きすぎると前日のパイプラインを通し、0 だと手元の時計のずれで今回のジョブを古いと言う。
try "apply-kubernetes-ci: 開始時刻の余裕を日単位にする（前日のジョブを通す）" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    'readonly STALE_MARGIN_SEC=600' \
    'readonly STALE_MARGIN_SEC=172800'

try "apply-kubernetes-ci: 開始時刻の余裕を取らない（時計のずれで今回のジョブを古いと言う）" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    'readonly STALE_MARGIN_SEC=600' \
    'readonly STALE_MARGIN_SEC=0'

# shellcheck disable=SC1003  # 行末の継続 \ まで literal で持つ
try "apply-kubernetes-ci: Enter の後にパイプラインの形を確かめない" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    '  problem="$(pipeline_problem "$main_sha" "$started_at" <<<"$pipeline")" \' \
    '  problem="" \'

# shellcheck disable=SC1003  # 行末の継続 \ まで literal で持つ
try "apply-kubernetes-ci: Enter の後に stale のジョブを通す" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    '    if [[ "$status" == "stale" ]]; then' \
    '    if false; then'

# shellcheck disable=SC1003  # 行末の継続 \ まで literal で持つ
try "apply-kubernetes-ci: Enter の後に release と A レコードを確かめない" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    '  if [[ -n "$missing" ]]; then' \
    '  if false; then'

# alloy を外すと、monitoring が戻っていないのに「release が入りました」と言う。
try "apply-kubernetes-ci: monitoring（alloy）の確認を外す" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    "  'monitoring ^module\\.kubernetes_monitoring\\.helm_release\\.alloy\\[0\\]\$'
" \
    ""

# 有効化したのに確かめないと、戻っていない release を見逃して「完了」と言う。
try "apply-kubernetes-ci: scalardb_analytics の確認を外す" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    "  'scalardb_analytics ^module\\.kubernetes_scalardb_analytics\\.helm_release\\.this\\[0\\]\$'
" \
    ""

# enabled = false の chart は素の apply でも入らないので、確かめると永久に「欠け」と言い続ける。
try "apply-kubernetes-ci: 無効な chart も確かめる" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    '    if [[ "$enabled" == "true" ]]; then printf' \
    '    if true; then printf'

# shellcheck disable=SC2016  # $ を literal で持つ
try "apply-kubernetes-ci: tfvars を読めなければ無効と見なす" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    '      || { err "${tfvars#"${REPO_ROOT}/"}: ${enabled}"; return 1; }' \
    '      || enabled=false'

try "apply-kubernetes-ci: ブロック形式で入れ子の enabled も数える" \
    scripts/setup-gcp-test/lib/common.sh \
    '        m = re.match(r"^    enabled\s*=\s*(\w+)", l)' \
    '        m = re.match(r"^\s+enabled\s*=\s*(\w+)", l)'

try "apply-kubernetes-ci: 1 行形式の行末のコメントを剥がさない" \
    scripts/setup-gcp-test/lib/common.sh \
    'first = body[head[0]].split("#")[0]' \
    'first = body[head[0]]'

try "apply-kubernetes-ci: 済んでいなくても案内しない" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    '  if [[ -z "$missing" ]]; then' \
    '  if true; then'

# 失敗した後に再実行して成功しても、最初の失敗を見て止まる（逆に最初の成功を見ると、
# 再実行で失敗したものを成功と言う）。
try "apply-kubernetes-ci: 同名ジョブの最初のものを見る" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    'job = max(named, key=lambda j: j["id"])' \
    'job = min(named, key=lambda j: j["id"])'

try "apply-kubernetes-ci: ジョブが無いのを success と言う" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    '    print("missing"); sys.exit(0)' \
    '    print("success"); sys.exit(0)'

# 前に建てた環境のときのパイプラインを貼られると、今の DB にスキーマが無いまま「完了」と言う。
try "apply-kubernetes-ci: ステップ開始より前に終わったジョブも通す" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    '    if finished < int(sys.argv[2]):' \
    '    if False:'

try "apply-kubernetes-ci: main 以外のパイプラインを通す" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    'if ref != "main":' \
    'if False:'

# schedule 等には apply とスキーマ投入が出ず、「success ではない（missing）」と原因の違う文言で止まる。
try "apply-kubernetes-ci: Run pipeline / push 以外のパイプラインを通す" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    'if source not in ("web", "push"):' \
    'if False:'

# 古いコミットで apply すると、後のコミットで入った変更を巻き戻す（GCP test で実測）。
try "apply-kubernetes-ci: main の先頭でないコミットのパイプラインを通す" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    'if sha != sys.argv[1] and created < int(sys.argv[2]):' \
    'if False:'

# 待つ間に main が進むと、案内どおりに作った成功パイプラインを弾く。
try "apply-kubernetes-ci: main の先頭かだけで比べる（作成時刻を見ない）" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    'if sha != sys.argv[1] and created < int(sys.argv[2]):' \
    'if sha != sys.argv[1]:'

try "apply-kubernetes-ci: 作成時刻だけで比べる（main の先頭でも古いと弾く）" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    'if sha != sys.argv[1] and created < int(sys.argv[2]):' \
    'if created < int(sys.argv[2]):'

# die して再実行させると、release が state にあれば冒頭で済みに見え、スキーマ投入を確かめずに抜ける。
try "apply-kubernetes-ci: 確かめに通らなければ聞き直さずに止める" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    '    verify_pipeline "$reply" "$started_at" "$tfvars" && break' \
    '    verify_pipeline "$reply" "$started_at" "$tfvars" || exit 1; break'

# 変数なしの web はパイプラインが作られない（ENVIRONMENT 必須）ので、案内どおりに作れない。
# shellcheck disable=SC1003  # 行末の継続 \ まで literal で持つ
try "apply-kubernetes-ci: CLOUD=gcp の案内を外す" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    '    "   変数は CLOUD=gcp だけを入れる（ENVIRONMENT を選ばなくても作られ、AWS・Azure のジョブは出ない）。" \' \
    '    "   変数は入れない。" \'

# 変異テストのジョブから GCP の変異テストの呼び出しが消えても、CI は緑のまま何も検知しなくなる。
try ".gitlab-ci.yml: setup_test_mutation_gcp から GCP の変異テストを外す" \
    .gitlab-ci.yml \
    '    - bash scripts/tests/setup-gcp-test.mutation.sh --diff-base "$MUTATION_DIFF_BASE"
' \
    ''

try ".gitlab-ci.yml: setup_test_mutation_aws から AWS の変異テストを外す" \
    .gitlab-ci.yml \
    '    - bash scripts/tests/setup-test.mutation.sh
' \
    ''

# --anchors が消えると、変異テストのジョブが完走しない MR では件数のずれも自己診断（差分モードの
# git を使う経路を含む）も見ない。
try ".gitlab-ci.yml: setup_test_spec から --anchors を外す" \
    .gitlab-ci.yml \
    '    - bash scripts/tests/setup-gcp-test.mutation.sh --anchors
' \
    ''

# MR の変異テストは手動。when: manual が外れると、MR ごとに GCP の変異テストが自動で走り、
# gcp-test を最大 120 分占める（取り消されるだけの形に戻る）。
try ".gitlab-ci.yml: setup_test_mutation_gcp の rules から when: manual を外す" \
    .gitlab-ci.yml \
    '  # rules を写す理由と、手動にする理由は setup_test_mutation_aws と同じ。
  rules:
    - if: '"'"'$CI_PIPELINE_SOURCE == "merge_request_event"'"'"'
      changes: *setup_test_spec_changes
      when: manual
' \
    '  # rules を写す理由と、手動にする理由は setup_test_mutation_aws と同じ。
  rules:
    - if: '"'"'$CI_PIPELINE_SOURCE == "merge_request_event"'"'"'
      changes: *setup_test_spec_changes
'

# 平日 22:30 の全件実行は変異テストの正本。AWS が外れると、AWS の変異テストはどこでも自動で流れない。
try ".gitlab-ci.yml: 全件実行から AWS の変異テストを外す" \
    .gitlab-ci.yml \
    '        for t in setup-gcp-test setup-test gitlab-runner; do
' \
    '        for t in setup-gcp-test gitlab-runner; do
'

# allow_failure を足されると、spec が落ちてもパイプラインは緑になる。
try ".gitlab-ci.yml: setup_test_spec の rules に allow_failure を足す" \
    .gitlab-ci.yml \
    '      changes: &setup_test_spec_changes
' \
    '      allow_failure: true
      changes: &setup_test_spec_changes
'

# rules の先頭の - when: never は、spec のジョブごと消す（CI は緑のまま何も走らない）。
try ".gitlab-ci.yml: setup_test_spec の rules の先頭に when: never を足す" \
    .gitlab-ci.yml \
    '  rules:
    - if: '"'"'$CI_PIPELINE_SOURCE == "merge_request_event"'"'"'
      changes: &setup_test_spec_changes
' \
    '  rules:
    - when: never
    - if: '"'"'$CI_PIPELINE_SOURCE == "merge_request_event"'"'"'
      changes: &setup_test_spec_changes
'

# CLOUD=gcp で k8s の apply が出なくなると、案内どおりに作ったパイプラインに押すボタンが無い。
try ".gitlab-ci.yml: CLOUD=gcp の Run pipeline から terraform_gcp_k8s_apply を外す" \
    .gitlab-ci.yml \
    "    # terraform_gcp_infra_apply と同じ理由。
    - if: '\$CI_PIPELINE_SOURCE == \"web\" && \$CLOUD != null && \$CLOUD != \"\" && \$CLOUD != \"gcp\"'" \
    "    # terraform_gcp_infra_apply と同じ理由。
    - if: '\$CI_PIPELINE_SOURCE == \"web\" && \$CLOUD != null && \$CLOUD != \"\" && \$CLOUD != \"aws\"'"

# 1 ページ目で止めると、ジョブの多い main のパイプラインで schema:load:gcp を「無い」と言う。
try "apply-kubernetes-ci: ジョブ一覧を 1 ページ目で止める" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    '    [[ "$body" == "[]" ]] && return 0' \
    '    return 0'

try "apply-kubernetes-ci: パイプライン ID として読めない入力をそのまま通す" \
    scripts/setup-gcp-test/apply-kubernetes-ci.sh \
    '  else
    return 1
  fi
}' \
    '  else
    printf '\''%s\n'\'' "$1"
  fi
}'

# 進捗を標準出力に出すと、"$(cloudsql_psc_endpoint ...)" の戻り値に混ざる（実機で混入）。
try "tf_init_quiet: init の進捗を標準出力に流す" \
    scripts/setup-gcp-test/lib/common.sh \
    '  if ! out="$(terraform -chdir="$dir" init -input=false -reconfigure 2>&1)"; then' \
    '  if ! terraform -chdir="$dir" init -input=false -reconfigure; then'

try "tf_init_quiet: init の失敗を成功として返す" \
    scripts/setup-gcp-test/lib/common.sh \
    '    printf '\''%s\n'\'' "$out" >&2
    return 1' \
    '    printf '\''%s\n'\'' "$out" >&2
    return 0'

# 読めなかった state を空の一覧として返すと、「apply していない」と区別できない。
try "k8s_state_list: state list の失敗を空の一覧にする" \
    scripts/setup-gcp-test/lib/common.sh \
    '  terraform -chdir="$TF_K8S_DIR" state list 2>/dev/null \
    || die "terraform state list（${TF_STATE_K8S}）の取得に失敗しました。apply の有無は判定できていません"' \
    '  terraform -chdir="$TF_K8S_DIR" state list 2>/dev/null \
    || true'

try "enable-schedules: 一覧の JSON を環境変数で渡す（大きいと Argument list too long）" \
    scripts/setup-gcp-test/enable-schedules.sh \
    '  DESIRED="$(desired_schedules)" TZ_WANT="$tz" REF="$SCHEDULE_REF" python3 -c '\''
import json, os, sys
want_tz, ref = os.environ["TZ_WANT"], os.environ["REF"]
schedules = [json.loads(l) for l in sys.stdin if l.strip()]' \
    '  DESIRED="$(desired_schedules)" SCHEDULES="$schedules" TZ_WANT="$tz" REF="$SCHEDULE_REF" python3 -c '\''
import json, os, sys
want_tz, ref = os.environ["TZ_WANT"], os.environ["REF"]
schedules = [json.loads(l) for l in os.environ["SCHEDULES"].splitlines() if l.strip()]'

try "enable-scc: 脅威検知が実効で有効でも止めない" \
    scripts/setup-gcp-test/enable-scc.sh \
    '    if [[ "$state" == "ENABLED" ]]; then' \
    '    if false; then'

# shellcheck disable=SC1003  # 末尾の \ は置換対象の行継続そのもの
try "enable-scc: 状態の取得の失敗を無視する（空を無効と読む）" \
    scripts/setup-gcp-test/enable-scc.sh \
    '  states="$(scc_service_states)" || die "SCC のサービスの状態を取得できませんでした" \' \
    '  states="$(scc_service_states)" || true \'

try "enable-scc: 一覧が空でも止めない" \
    scripts/setup-gcp-test/enable-scc.sh \
    '  [[ -n "$states" ]] || die "SCC のサービスの状態が 0 件でした（出力の形が変わったか、API の応答が空）"' \
    '  true'

try "enable-scc: 一覧に無いサービスを無効と読む" \
    scripts/setup-gcp-test/enable-scc.sh \
    '  [[ -n "$state" ]] || die "SCC のサービス $1 が一覧にありません（サービス名が変わった可能性があります）"' \
    '  [[ -n "$state" ]] || true'

try "enable-scc: 確かめる脅威検知のサービスから VM を外す" \
    scripts/setup-gcp-test/enable-scc.sh \
    '  CONTAINER_THREAT_DETECTION
  VM_THREAT_DETECTION
)' \
    '  CONTAINER_THREAT_DETECTION
)'

try "enable-scc: 確かめる脅威検知のサービスから Container を外す" \
    scripts/setup-gcp-test/enable-scc.sh \
    '  CONTAINER_THREAT_DETECTION
  VM_THREAT_DETECTION' \
    '  VM_THREAT_DETECTION'

# shellcheck disable=SC1003  # 末尾の \ は置換対象の行継続そのもの
try "enable-scc: Standard が実効で有効でなくても止めない" \
    scripts/setup-gcp-test/enable-scc.sh \
    '  [[ "$state" == "ENABLED" ]] || die "Standard が実効で有効になっていません（${SCC_STANDARD_MARKER_SERVICE}: ${state}）" \' \
    '  true || die "Standard が実効で有効になっていません（${SCC_STANDARD_MARKER_SERVICE}: ${state}）" \'

try "enable-scc: 一覧に無い脅威検知のサービスの die をコマンド置換の外へ伝えない" \
    scripts/setup-gcp-test/enable-scc.sh \
    '    state="$(scc_state_of "$svc" "$states")" || exit 1' \
    '    state="$(scc_state_of "$svc" "$states")" || true'

try "enable-scc: Standard の印を見るサービスを Artifact Analysis に替える" \
    scripts/setup-gcp-test/enable-scc.sh \
    'readonly SCC_STANDARD_MARKER_SERVICE=SECURITY_HEALTH_ANALYTICS' \
    'readonly SCC_STANDARD_MARKER_SERVICE=ARTIFACT_ANALYSIS'

if [[ -n "$SHARD_SPEC" ]]; then
  # shard はここで終わる。EXPECTED_MUTATIONS の照合は shard 単位ではできない
  # （担当分しか回さないので必ず件数が足りない）。親が全 shard を合算して判定する。
  restore
  printf 'DONE\t%d\n' "$recorded" >> "$RESULT_FILE"
  exit 0
fi

# 親: 置換対象が 1 箇所でない変異があれば spec は回さない。無ければ
# 複製 → baseline → shard 起動 → 結果ファイルの検収 と進み、shard の結果を通し番号順に
# 出して検知 / 見逃しを数える。ここから下の判定は直列だったときと同じ（見ているのが
# 自分で回した結果か shard の結果かだけが違う）。
if (( ! ANCHORS_ONLY )); then
  if (( missed > 0 )); then
    printf '\n=== 置換対象が 1 箇所 %d 件 / 見つからない・複数箇所 %d 件（spec は回していない）===\n' "$caught" "$missed"
    exit 1
  fi
  # 一致しない --match で複製と shard を起動すると「結果が空」としか出ない。先に止める。
  if [[ -n "$MUTATION_MATCH" ]] && (( mutation_index == 0 )); then
    printf '\033[0;31mERROR\033[0m --match "%s" に一致する変異がありません\n' "$MUTATION_MATCH" >&2
    exit 1
  fi
  if (( DIFF_FILTER )); then
    # 絞った回は下の件数の照合を飛ばすので、置換対象を数えた件数（全変異）でここで照合する。
    # 飛ばしたままにすると、try を消した・SKIP になった変異が差分の MR では見えなくなる。
    if (( caught != EXPECTED_MUTATIONS )); then
      printf '\033[0;31mERROR\033[0m 変異の件数が想定と違います（%d 件 / 期待 %d 件）\n' \
        "$caught" "$EXPECTED_MUTATIONS" >&2
      printf '        変異を増減したときは EXPECTED_MUTATIONS も更新すること。\n' >&2
      exit 1
    fi
    # 0 件は --match と違って正しい結果（差分に変異の対象ファイルが無い）。spec は回さない。
    if (( mutation_index == 0 )); then
      printf '=== 差分に関係する変異は 0 件です（置換対象の確認は全 %d 件で済ませた）===\n' "$EXPECTED_MUTATIONS"
      exit 0
    fi
    printf '差分で %d 件を回します（全 %d 件のうち）\n\n' "$mutation_index" "$EXPECTED_MUTATIONS"
  fi
  caught=0
  run_shards || exit 1
  shards_report "$mutation_index" || exit 1
fi

(( ANCHORS_ONLY )) || restore
echo
if (( ANCHORS_ONLY )); then
  printf '=== 置換対象が 1 箇所 %d 件 / 見つからない・複数箇所 %d 件（spec は回していない）===\n' "$caught" "$missed"
else
  printf '=== 検知 %d 件 / 見逃し %d 件 ===\n' "$caught" "$missed"
fi

# --anchors でも件数を見る。try を1つ消すと caught も missed も増えないので、
# 「見つからない 0 件」だけでは try の消失を検知できない。
applied=$(( caught + missed ))
if [[ -n "$MUTATION_MATCH" ]] && (( ! ANCHORS_ONLY )); then
  # 絞り込んだ回は件数を照合できない。0 件は打ち間違いなので合格にしない。
  if (( applied == 0 )); then
    printf '\033[0;31mERROR\033[0m --match "%s" に一致する変異がありません\n' "$MUTATION_MATCH" >&2
    exit 1
  fi
  printf '（--match "%s" で %d 件だけ回した。件数の照合は飛ばした。MR の前には全件を回すこと）\n' "$MUTATION_MATCH" "$applied"
  exit $(( missed > 0 ? 1 : 0 ))
fi
if (( DIFF_FILTER )); then
  # 選んだ件数と結果の件数が合わなければ、SKIP（適用できなかった変異）がある。
  if (( applied != mutation_index )); then
    printf '\033[0;31mERROR\033[0m 差分で選んだ %d 件のうち、結果が出たのは %d 件です（SKIP を確認すること）\n' \
      "$mutation_index" "$applied" >&2
    exit 1
  fi
  printf '（--diff-base %s で差分に関係する %d 件だけ回した。全件の件数は置換対象の確認で照合した）\n' "$DIFF_BASE" "$applied"
  exit $(( missed > 0 ? 1 : 0 ))
fi
if (( applied != EXPECTED_MUTATIONS )); then
  printf '\033[0;31mERROR\033[0m 変異の件数が想定と違います（%d 件 / 期待 %d 件）\n' \
    "$applied" "$EXPECTED_MUTATIONS" >&2
  printf '        置換対象の文字列が変わって SKIP になっている可能性があります。\n' >&2
  printf '        変異を増減したときは EXPECTED_MUTATIONS も更新すること。\n' >&2
  exit 1
fi

exit $(( missed > 0 ? 1 : 0 ))
