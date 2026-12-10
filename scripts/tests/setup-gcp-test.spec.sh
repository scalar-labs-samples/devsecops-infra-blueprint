#!/bin/bash
# scripts/setup-gcp-test.sh とその lib のガードが本当に効いているかを確認する。
# 使用方法: ./scripts/tests/setup-gcp-test.spec.sh
#
# 前提: gcloud / terraform / curl はスタブするため GCP 認証も GitLab の PAT も不要。
#
# 正常系が通るだけでは、preflight の前提確認・冪等性判定・タグ照合が本当に効いて
# いるか分からないため、わざと壊した入力で非ゼロ終了することを確認する。MR の
# 説明文に書いた手動検証はそこにしか残らないので、CI に載せて再現できるようにする。
#
# 環境は env -i で作る。手元のシェルに GITLAB_USERNAME や TF_HTTP_PASSWORD が
# 生えていると「未設定を検出する」テストが手元だけ通らなくなるため。
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
SUT="${ROOT}/scripts/setup-gcp-test.sh"
GLOBAL_DIR="${ROOT}/terraform/global/gcp"
# global の tfvars は環境ごとに envs/<env>.tfvars へ分かれている。
# GCP_ENVIRONMENT の既定値は config.sh の "test"（in_env は env -i で GCP_ENVIRONMENT を
# 消すため、常にこの既定値で解決される）。
GLOBAL_TFVARS="${GLOBAL_DIR}/envs/test.tfvars"
INFRA_DIR="${ROOT}/terraform/environments/gcp/test/infra"
KMS_MODULE_DIR="${ROOT}/terraform/modules/gcp/kms"
APPLY_INFRA="${ROOT}/scripts/setup-gcp-test/apply-infra.sh"
APPLY_KONG="${ROOT}/scripts/setup-gcp-test/apply-kong.sh"
CI_FILE="${ROOT}/.gitlab-ci.yml"
K8S_DIR="${ROOT}/terraform/environments/gcp/test/kubernetes"
CONFIG_SH="${ROOT}/scripts/setup-gcp-test/lib/config.sh"

indent() { while IFS= read -r line; do printf '       | %s\n' "$line"; done <<<"$1"; }
# 件数のカウンタ。fail_count の名前を変えない・失敗を別のカウンタで数えない。変異テストの
# 静的検査が fail_count の加算をすべて数えて bail_if_requested を伴うかを見ており、
# 別名で足した加算は数えられず、打ち切りの外れを検出できない。
pass_count=0; fail_count=0; skipped_count=0

# FAIL 行に出るのは check 名だけなので、同じ名前が 2 つあるとログからは
# どちらが落ちたか分からない。節を足したときにも、並行 MR の合流でも起きる
# （以前、identity 軸と環境名軸の check が同名になった）。名前は軸を含める。
# 件数の固定と同じく、実行時に検出して落とす。
check_names=""

# 変異テストが spec を呼ぶときだけ、最初の FAIL で終える。変異テストが知りたいのは
# 「1 件でも落ちたか」だけで、残りの check を流しても検知の有無は変わらない。単独で流す spec と、
# 変異を入れる前の spec（複製が正しいかの確認）は全件流すので、この変数は変異テストが
# 変異を入れた後の呼び出しにだけ付ける。ここでは終了コードを 1 にして終える（末尾の
# 「fail_count > 0 なら 1」と同じ値。件数ガードと重複検出は FAIL が出ない変異のためにそのまま残る）。
# AWS の setup-test.spec.sh には入れていない。変異が 46 件と小さく、毎回全件流す扱いのため。
bail_if_requested() {
  if [[ "${SPEC_BAIL_ON_FIRST_FAIL:-}" == "1" ]]; then exit 1; fi
}

# check がまるごと消えても spec は「0 failed」で緑になる。並行 MR の合流で
# 片側の check 群が丸ごと落ちる形が実際にあり、そのとき何も鳴らない。
# 変異テストの EXPECTED_MUTATIONS と同じく、実行件数を固定して検出する。
# check を増減したらこの数も更新すること。
readonly EXPECTED_CHECKS=1111

# 期待どおりの終了コードと出力かを見る。
#   want_re に "!..." を渡すと「その文字列が出ないこと」の検査になる。
#   空文字は禁止。空の正規表現は何にでもマッチするため、出力を検査している
#   つもりで rc しか見ていないテストになってしまう。
check() {
  local name="$1" want_rc="$2" want_re="$3"; shift 3
  check_names+="${name}"$'\n'
  if [[ -z "$want_re" ]]; then
    printf '\033[0;31mBUG \033[0m %s: 期待出力が空。何にでもマッチするため検査にならない\n' "$name"
    fail_count=$((fail_count+1)); bail_if_requested; return
  fi
  local out rc
  out=$("$@" 2>&1); rc=$?
  local ok_rc=0 ok_re=0
  if [[ "$want_rc" == "nonzero" ]]; then
    (( rc != 0 )) && ok_rc=1
  else
    (( rc == want_rc )) && ok_rc=1
  fi
  # -- を必ず置く。パターンがハイフンで始まると grep がオプションとして解釈し、
  # 「option -f: cannot read」で必ず非ゼロ終了する。否定形（! 始まり）ではその非ゼロが
  # そのまま「出ていない＝合格」に化けるため、`!-var-file` のような検査は入力に関わらず
  # 常に PASS する（fail-open）。CLI のフラグを検査対象にすると普通に踏む。
  if [[ "${want_re:0:1}" == "!" ]]; then
    grep -qE -- "${want_re:1}" <<<"$out" || ok_re=1
  else
    grep -qE -- "$want_re" <<<"$out" && ok_re=1
  fi

  if (( ok_rc && ok_re )); then
    printf '\033[0;32mPASS\033[0m %s (rc=%d)\n' "$name" "$rc"; pass_count=$((pass_count+1))
  else
    printf '\033[0;31mFAIL\033[0m %s (rc=%d, 期待 rc=%s, 期待出力 /%s/)\n' \
      "$name" "$rc" "$want_rc" "$want_re"
    indent "${out}"; fail_count=$((fail_count+1)); bail_if_requested
  fi
}

# 完全一致。ステップの並び順のように、部分一致では検査にならないものに使う。
# 前提（ローカルにしか無いツール）が欠けて回せない check。名前を記録し、件数の照合に含める。
skip_check() {
  local name="$1" why="$2"
  check_names+="${name}"$'\n'
  printf '\033[0;33mSKIP\033[0m %s（%s）\n' "$name" "$why"
  skipped_count=$((skipped_count+1))
}

expect_eq() {
  local name="$1" want="$2" have="$3"
  check_names+="${name}"$'\n'
  if [[ "$want" == "$have" ]]; then
    printf '\033[0;32mPASS\033[0m %s\n' "$name"; pass_count=$((pass_count+1))
  else
    printf '\033[0;31mFAIL\033[0m %s\n' "$name"
    printf '       期待:\n'; indent "$want"
    printf '       実測:\n'; indent "$have"
    fail_count=$((fail_count+1)); bail_if_requested
  fi
}

# ---------------------------------------------------------------- 静的な整合

# apply-infra.sh が import する module.kms.* のアドレスが、modules/gcp/kms に
# 実在するリソースと一致しているかを見る。
#
# 単一リソースを for_each 化したときにスクリプト側のアドレスが取り残される事故が
# 実際に起きた（0393bebb で google_kms_crypto_key.vault_unseal が
# ephemeral["vault-unseal"] になった）。import が走るのは destroy → 再構築の経路だけで、
# 普段の apply でも CI でも通らないため、壊れたまま何か月も残り得る。
# しかも moved ブロックの from に旧アドレスが書いてあるので、main.tf を素朴に
# grep しても「ある」と見えてしまう。moved の from は除いて突き合わせる。
#
#   kms_import_addresses_match <apply-infra.sh> <モジュールの main.tf> <モジュールの variables.tf> <環境の main.tf>
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
kms_import_addresses_match() {
  local script="$1" module_main="$2" module_vars="$3" env_main="$4"
  local rc=0

  # 実在するリソースと、その for_each の有無。moved の from は resource ではないので入らない。
  local resources
  resources="$(awk '
    $1 == "resource" && NF >= 3 {
      type = $2; name = $3
      gsub(/"/, "", type); gsub(/"/, "", name)
      addr = type "." name; kind = "single"; inres = 1; next
    }
    inres && $1 == "for_each" { kind = "for_each" }
    inres && /^}/ { print addr, kind; inres = 0 }
  ' "$module_main")"
  if [[ -z "$resources" ]]; then
    echo "ERROR: ${module_main} から resource を読めませんでした（書式が変わった可能性）"
    return 1
  fi

  # import 対象のアドレス。--moved-from の値は「もう config に無いアドレス」なので、
  # 実在確認の対象からは外す（別途 moved ブロックと突き合わせる）。
  local addresses
  addresses="$(sed -E 's/--moved-from[[:space:]]+"?[^"[:space:]]+"?//g' "$script" \
    | grep -oE 'module\.kms\.[A-Za-z0-9_]+\.[A-Za-z0-9_]+(\["[a-z0-9-]+"\])?' | sort -u)"
  if [[ -z "$addresses" ]]; then
    echo "ERROR: ${script} から module.kms の import アドレスを読めませんでした"
    return 1
  fi

  local address rest base key want have
  local imported_keys=""
  while IFS= read -r address; do
    rest="${address#module.kms.}"
    if [[ "$rest" == *'["'*'"]' ]]; then
      key="${rest##*[\"}"; key="${key%%\"*}"
      base="${rest%%[*}"
      want=for_each
      imported_keys+="${key}"$'\n'
    else
      key=""; base="$rest"; want=single
    fi

    have="$(awk -v a="$base" '$1 == a { print $2 }' <<<"$resources")"
    if [[ -z "$have" ]]; then
      echo "ERROR: ${address} は ${module_main} に実在しません（リネーム・for_each 化で取り残された）"
      rc=1
      continue
    fi
    if [[ "$have" != "$want" ]]; then
      echo "ERROR: ${address} のアドレス形式が実体と違います（実体は ${have}、アドレスは ${want}）"
      rc=1
    fi
  done <<<"$addresses"

  # --moved-from は moved ブロックがある間だけ意味がある。ブロックを消したのに
  # 残っていると、次に同名の別リソースが生えたとき import を黙って飛ばす。
  local moved_from
  moved_from="$(grep -oE -- '--moved-from[[:space:]]+"?[^"[:space:]]+' "$script" \
    | sed -E 's/^--moved-from[[:space:]]+"?//' | sort -u)"
  if [[ -n "$moved_from" ]]; then
    local from
    while IFS= read -r from; do
      if ! grep -qF "from = ${from#module.kms.}" "$module_main"; then
        echo "ERROR: --moved-from ${from} に対応する moved ブロックが ${module_main} にありません"
        rc=1
      fi
    done <<<"$moved_from"
  fi

  # 鍵の出どころ。環境側が crypto_keys を渡し始めたら、モジュールの既定値を
  # 見ている以下の照合は嘘になる。黙って通さない。
  local kms_block
  kms_block="$(awk '/^module "kms" \{/ { inb = 1 } inb { print } inb && /^}/ { inb = 0 }' "$env_main")"
  if grep -q 'crypto_keys' <<<"$kms_block"; then
    echo "ERROR: ${env_main} が crypto_keys を渡しています。鍵一覧の出どころが変わったので spec を更新してください"
    return 1
  fi

  # test は environment == "test" なので鍵は ephemeral 側に入る。ここが変わると
  # protected 側になり、アドレスが丸ごと変わる。
  if ! grep -qE '^  environment = "test"$' "$env_main"; then
    echo "ERROR: ${env_main} の local.environment が test ではありません。ephemeral / protected の振り分けを確認してください"
    return 1
  fi

  # locals だけ見ても閉じない。module "kms" の environment に別の値を直接書けば
  # 鍵は protected 側に入り、locals は test のままなので上のチェックは素通りする。
  if ! grep -qE '^  environment[[:space:]]+= local\.environment$' <<<"$kms_block"; then
    echo "ERROR: ${env_main} の module \"kms\" が environment に local.environment 以外を渡しています。鍵の振り分けが変わるので spec を更新してください"
    return 1
  fi

  # 作られる鍵は全部 import 対象。CryptoKey も keyring 同様に削除できないため、
  # 鍵を足して import を足し忘れると再構築が `already exists` で落ちる。
  local module_keys
  module_keys="$(awk '
    $1 == "variable" && $2 == "\"crypto_keys\"" { invar = 1; next }
    invar && /^}/ { invar = 0 }
    invar && /^  default = \{/ { indef = 1; next }
    indef && /^  \}/ { indef = 0 }
    indef { print }
  ' "$module_vars" | grep -oE '"[a-z0-9-]+"' | tr -d '"' | sort -u)"
  if [[ -z "$module_keys" ]]; then
    echo "ERROR: ${module_vars} から crypto_keys の既定値を読めませんでした（書式が変わった可能性）"
    return 1
  fi

  local k
  while IFS= read -r k; do
    if ! grep -qxF -- "$k" <<<"$(sort -u <<<"$imported_keys")"; then
      echo "ERROR: 鍵 ${k} が ${script} で import されていません（CryptoKey は削除できないため再構築で already exists になる）"
      rc=1
    fi
  done <<<"$module_keys"

  (( rc == 0 )) && echo "import アドレスはモジュールと一致しています"
  return "$rc"
}

# 環境 root の prevent_destroy 付きリソースを、apply-infra.sh が全部 import しているかを見る。
#
# 建て直しではこれらを state から外して残す。import が無いと apply が already exists で
# 落ちるが、落ちるのは destroy → 再構築の経路だけなので普段の CI では気づけない。
#
#   retained_resources_imported <apply-infra.sh> <環境 root の infra ディレクトリ>
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
retained_resources_imported() {
  local script="$1" dir="$2"
  local rc=0

  # resource 見出しと閉じ括弧は root のファイルでは行頭に来る。prevent_destroy は
  # 行頭が空白だけの行に限る（# で始まるコメントアウトを数えない）。
  local resources
  resources="$(awk '
    /^resource "/ { split($0, f, "\""); addr = f[2] "." f[4]; print "R", addr; next }
    addr != "" && /^[[:space:]]*prevent_destroy[[:space:]]*=[[:space:]]*true/ { print "P", addr }
    /^}/ { addr = "" }
  ' "$dir"/*.tf)"
  if ! grep -q '^R ' <<<"$resources"; then
    echo "ERROR: ${dir} から resource を読めませんでした（書式が変わった可能性）"
    return 1
  fi

  # module.* は kms_import_addresses_match が見る。ここは root のアドレスだけ。
  local imported
  # shellcheck disable=SC2016  # $TF_INFRA_DIR はスクリプト中の文字列として探す
  imported="$(grep -oE 'tf_import_if_missing "\$TF_INFRA_DIR" "[a-z0-9_]+\.[a-z0-9_]+"' "$script" \
    | sed -E 's/.*"([^"]+)"$/\1/' | sort -u)"
  if [[ -z "$imported" ]]; then
    echo "ERROR: ${script} から root の import アドレスを読めませんでした（書式が変わった可能性）"
    return 1
  fi

  local addr
  while IFS= read -r addr; do
    if ! grep -qxF -- "$addr" <<<"$imported"; then
      echo "ERROR: ${addr} は prevent_destroy 付きですが ${script} で import されていません（建て直しで already exists になる）"
      rc=1
    fi
  done < <(awk '$1 == "P" { print $2 }' <<<"$resources" | sort -u)

  while IFS= read -r addr; do
    if ! grep -qxF -- "R ${addr}" <<<"$resources"; then
      echo "ERROR: ${script} が import する ${addr} は ${dir} に実在しません（改名で取り残された）"
      rc=1
    fi
  done <<<"$imported"

  # import ID の名前の照合。スクリプトは apply の前に実体を見るため、output からは取れない。
  local want have
  want="$(awk '/^resource "google_project_iam_custom_role" "vault_unseal_key_getter"/ { inb = 1 }
    inb && /^[[:space:]]*role_id[[:space:]]*=/ { split($0, f, "\""); print f[2]; exit }' "$dir"/*.tf)"
  have="$(sed -nE 's/^  local role_id="([^"]*)"$/\1/p' "$script")"
  if [[ -z "$want" || "$want" != "$have" ]]; then
    echo "ERROR: カスタムロールの role_id が食い違っています（main.tf: '${want}' / ${script}: '${have}'）"
    rc=1
  fi

  # dns.tf は local.environment、スクリプトは GCP_ENVIRONMENT で同じ環境名を指す。
  want="$(awk '/^resource "google_dns_managed_zone" "kong"/ { inb = 1 }
    inb && /^[[:space:]]*name[[:space:]]*=/ { split($0, f, "\""); print f[2]; exit }' "$dir"/*.tf)"
  # shellcheck disable=SC2016  # ${GCP_ENVIRONMENT} は展開せず文字列として比べる
  have="$(sed -nE 's/^  local zone="([^"]*)"$/\1/p' "$script" | sed 's/\${GCP_ENVIRONMENT}/${local.environment}/')"
  if [[ -z "$want" || "$want" != "$have" ]]; then
    echo "ERROR: ゾーン名が食い違っています（dns.tf: '${want}' / ${script}: '${have}'）"
    rc=1
  fi

  (( rc == 0 )) && echo "prevent_destroy のリソースは全部 import しています"
  return "$rc"
}

# changes: のパターンが、書いてあるとおりにディレクトリを覆うかを形だけで見る。
#
# 覆っているかの照合（ci_changes_cover_spec_inputs）だけでは足りない。spec が
# 1 ファイルしか読まないジョブでは `dir/**` でもそのファイルには当たるため、
# 「ディレクトリ全体を対象にしたつもりが直下だけ」という形が合格してしまう。
# そのジョブは、対象にサブディレクトリが1つできた瞬間に、そこだけ起動しなくなる。
# 形が誤解を招く時点で直す。ファイル全体を見るのは、この腐り方が
# setup_test_spec に限らないため。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
ci_globs_are_recursive() {
  local ci="$1"
  local bad
  # クォート付き（- "dir/**"）も YAML としては等価で、同じ腐り方をする。
  # 引用符を文字クラスに入れないと、その書き方だけがこの検査を素通りする。
  local q="[\"']"
  bad="$(grep -nE "^[[:space:]]*-[[:space:]]+${q}?[A-Za-z0-9_./*-]+[*][*]${q}?[[:space:]]*$" "$ci")" || true
  if [[ -n "$bad" ]]; then
    echo "ERROR: 末尾が素の ** のパターンがあります（GitLab は FNM_PATHNAME で照合するため / をまたがず、直下のファイルにしか当たりません。**/* にしてください）"
    printf '%s\n' "$bad"
    return 1
  fi
  echo "changes: のパターンはすべてディレクトリ再帰の形です"
}

# 変異テストのジョブ（setup_test_mutation_aws / setup_test_mutation_gcp）の配線を見る。
# このジョブを守る検査は他に無く、変異テストの呼び出しを 1 行消す・needs を外す・rules を
# 写しに戻す、のどれも CI は緑のまま通る（消えた変異テストは何も検知しないので落ちない）。
#   - 変異テストを AWS / GCP のジョブがそれぞれ呼ぶ
#   - setup_test_spec が GCP の変異テストの --anchors を呼ぶ（件数・置換対象・自己診断を
#     変異テストのジョブの完走を待たずに毎回見る）。自己診断のうち差分モードの git を使う経路は
#     git があるときだけ走るので、setup_test_spec の apk add に git があることも見る
#   - needs: setup_test_spec（spec が落ちていれば変異テストは意味を持たない）
#   - tags は test 環境の Runner に固定（AWS は self-hosted + test、GCP は self-hosted +
#     $GCP_RUNNER_TAG）。tags_shared に戻すと staging の Runner の枠を最大 120 分占め得る
#   - 変異テストのジョブは手動（正本は平日 22:30 の全件実行）。rules の if は
#     setup_test_spec と同じものを同じ並びで持ち（片方だけ変えると、needs 先が作られない条件で
#     パイプライン作成が失敗し、spec だけが作られる条件では手で流すボタンが出ない）、どの項目も
#     changes: *setup_test_spec_changes・when: manual・allow_failure: true を 1 つずつ持つ。
#     when / allow_failure はこの 2 つの形のほかを ERROR にする（when: never・on_success で、
#     ボタンが消える・MR ごとに自動で走る）
#   - spec のジョブを、落ちても緑扱いにする・作られないものにする書き方が無い
#     （allow_failure: true なら spec が落ちてもパイプラインは緑で、rules の先頭の
#     - when: never ならジョブごと消える）。spec のジョブのブロックでは、コメント行を除いて
#     allow_failure / when をキーにした書き方を例外なく ERROR にする（ジョブ直下・rules の
#     項目・flow 形式 { ... }・引用符付きのキーのどれも当たる）。3 つのジョブとも継承の extends: と
#     merge key の <<:、default: の allow_failure も ERROR。
#     見ない範囲: パイプラインごと作らない workflow:rules、他のジョブから !reference で取り込んだ値、include のテンプレートによる
#     上書き（今の include は GitLab のセキュリティテンプレート 3 本で、ジョブ名が別のため
#     このジョブには効かない）
# 落ちたときにマージを止めるかはプロジェクト設定（only_allow_merge_if_pipeline_succeeds）
# 次第で、ここでは見ない。見ているのは「落ちたらパイプラインが赤く出る」ことまで。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
ci_mutation_job_wired() {
  local ci="$1" rc=0 job block want pair script tag tags flat spec_ifs ifs line
  # ジョブの行から、次の行頭がキーの行（字下げなし・コメントでない）の手前まで。
  ci_job_block() {
    awk -v j="${2}:" '
      $0 == j { on = 1; next }
      on && /^[^[:space:]#]/ { exit }
      on { print }' "$1"
  }
  # shellcheck disable=SC2016  # $GCP_RUNNER_TAG は YAML に書く文字列で、展開させない
  for pair in \
    'setup_test_mutation_aws=setup-test.mutation.sh=test' \
    'setup_test_mutation_gcp=setup-gcp-test.mutation.sh --diff-base "$MUTATION_DIFF_BASE"=$GCP_RUNNER_TAG'; do
    job="${pair%%=*}" script="${pair#*=}" tag="${pair##*=}"
    script="${script%=*}"
    block="$(ci_job_block "$ci" "$job")"
    if [[ -z "$block" ]]; then
      echo "ERROR: ${ci} に ${job} のジョブが見つかりません"
      rc=1
      continue
    fi
    for want in \
      "    - bash scripts/tests/${script}" \
      '    - job: setup_test_spec'; do
      if ! grep -qxF -- "$want" <<<"$block"; then
        echo "ERROR: ${job} に「${want#"${want%%[![:space:]]*}"}」の行がありません"
        rc=1
      fi
    done
    # tags: の直下の項目だけを取り出し、2 行が完全一致することを見る（*tags_shared や
    # 項目の追加・欠けはどれも一致しない）。
    tags="$(awk '/^  tags:/ { on = 1; print; next } on && /^    - / { print; next } { on = 0 }' <<<"$block")"
    if [[ "$tags" != "$(printf '  tags:\n    - self-hosted\n    - %s' "$tag")" ]]; then
      echo "ERROR: ${job} の tags が self-hosted と ${tag} の 2 つではありません（tags_shared だと staging の Runner の枠を占め得る）: ${tags:-（無し）}"
      rc=1
    fi
    # rules。コメント行を除いて見る。if の並びが spec と同じで、どの項目も 3 行を持つこと。
    block="$(grep -vE '^[[:space:]]*#' <<<"$block")"
    spec_ifs="$(grep -vE '^[[:space:]]*#' <<<"$(ci_job_block "$ci" setup_test_spec)" | grep -E '^    - if:')" || true
    ifs="$(grep -E '^    - if:' <<<"$block")" || true
    if [[ -z "$spec_ifs" || "$ifs" != "$spec_ifs" ]]; then
      echo "ERROR: ${job} の rules の if が setup_test_spec と同じ並びではありません（needs 先が作られない条件でパイプライン作成が失敗するか、手で流すボタンが出ません）"
      rc=1
    fi
    # rules の節を丸ごと、spec の if ごとに 3 行を続けた形と比べる（本数を数えるだけだと、1 つの項目に
    # 2 本付けて別の項目から消す入れ替えが通る）。
    want="$(while IFS= read -r line; do
      printf '%s\n      changes: *setup_test_spec_changes\n      when: manual\n      allow_failure: true\n' "$line"
    done <<<"$spec_ifs")"
    flat="$(awk '/^  rules:$/ { on = 1; next } on && /^  [^ ]/ { on = 0 } on { print }' <<<"$block")"
    if [[ -z "$spec_ifs" || "$flat" != "${want%$'\n'}" ]]; then
      echo "ERROR: ${job} の rules が、spec の if ごとに changes: *setup_test_spec_changes・when: manual・allow_failure: true を続けた形になっていません（手動で、落ちても赤くしない形が正本です）"
      rc=1
    fi
    # 「| grep -q」にしない。-q は最初の一致で抜けるので、前段が残りを書く前に SIGPIPE で落ち、pipefail で
    # パイプ全体が偽になって見逃す（when: never が先頭の行だと起き、並列で負荷が高い複製でだけ落ちた）。
    stray="$(grep -E "(allow_failure|when)[\"']?[[:space:]]*:" <<<"$block" | grep -vxE '      (when: manual|allow_failure: true)')" || true
    if [[ -n "$stray" ]]; then
      echo "ERROR: ${job} に when: manual / allow_failure: true のほかの when か allow_failure があります（when: never でボタンが消え、on_success で MR ごとに自動で走ります）"
      rc=1
    fi
  done
  # GCP の変異テストの差分の基準。MR では merge base、main への push では push 前の
  # 先頭を渡す。取り違える（CI_COMMIT_SHA を渡す・MR と push を入れ替える）と、変異テストは
  # 全件に倒すか、関係の無い基準で絞って緑になる。git と深さが無いと毎回全件に倒れて遅いだけに
  # 見えるので、それも見る。if の行から fi までは字下げを外し、この順で続いていることを見る。
  block="$(ci_job_block "$ci" setup_test_mutation_gcp)"
  flat="$(sed -E 's/^[[:space:]]+//' <<<"$block" | grep -v '^#')"
  flat="${flat//$'\n'/ ;; }"
  # shellcheck disable=SC2016  # $CI_* は YAML に書く文字列で、展開させない
  # 呼び出しまで続けて見る。if より前で呼ぶと MUTATION_DIFF_BASE が空のまま渡り、毎回全件に倒れる。
  want='if [ "$CI_PIPELINE_SOURCE" = "merge_request_event" ]; then ;; MUTATION_DIFF_BASE="${CI_MERGE_REQUEST_DIFF_BASE_SHA:-}" ;; else ;; MUTATION_DIFF_BASE="${CI_COMMIT_BEFORE_SHA:-}" ;; fi ;; - bash scripts/tests/setup-gcp-test.mutation.sh --diff-base "$MUTATION_DIFF_BASE"'
  if [[ "$flat" != *"$want"* ]]; then
    echo "ERROR: setup_test_mutation_gcp の差分の基準が、MR は CI_MERGE_REQUEST_DIFF_BASE_SHA・それ以外は CI_COMMIT_BEFORE_SHA を選び、その直後に --diff-base で呼ぶ形になっていません"
    rc=1
  fi
  for want in \
    '    - apk add --no-cache bash git openssl python3 >/dev/null' \
    '    GIT_STRATEGY: clone' \
    '    GIT_DEPTH: "0"'; do
    if ! grep -qxF -- "$want" <<<"$block"; then
      echo "ERROR: setup_test_mutation_gcp に「${want#"${want%%[![:space:]]*}"}」の行がありません（無いと差分を取れず、毎回全件に倒れます）"
      rc=1
    fi
  done
  for want in \
    '    - bash scripts/tests/setup-gcp-test.mutation.sh --anchors' \
    '    - apk add --no-cache bash git openssl python3 >/dev/null'; do
    if ! grep -qxF -- "$want" <<<"$(ci_job_block "$ci" setup_test_spec)"; then
      echo "ERROR: setup_test_spec に「${want#"${want%%[![:space:]]*}"}」の行がありません"
      rc=1
    fi
  done
  for job in setup_test_spec setup_test_mutation_aws setup_test_mutation_gcp; do
    block="$(grep -vE '^[[:space:]]*#' <<<"$(ci_job_block "$ci" "$job")")"
    if [[ "$job" == setup_test_spec ]] && grep -qE "(allow_failure|when)[\"']?[[:space:]]*:" <<<"$block"; then
      echo "ERROR: ${job} に allow_failure か when があります（ジョブ直下・rules の項目・flow 形式のどれも。when: never も）。spec のジョブは、落ちたらパイプラインが赤く出て、必ず作られる前提です"
      rc=1
    fi
    if grep -qE '^  extends:|<<[[:space:]]*:' <<<"$block"; then
      echo "ERROR: ${job} が extends: か <<: で別の定義を取り込んでいます。取り込み先の allow_failure / when はここから見えません"
      rc=1
    fi
  done
  # パイプで grep -q に渡さない。grep -q が一致した時点で終わると、手前の grep -v の次の
  # write が SIGPIPE で落ち、pipefail でパイプ全体が偽になって見逃す（alpine の CI で実際に
  # 起きた。busybox awk が print ごとに flush し、一致行が最初の 1 行のときに起きやすい）。
  block="$(awk '/^default:/ { on = 1; next } on && /^[^[:space:]#]/ { exit } on { print }' "$ci" \
    | grep -vE '^[[:space:]]*#')"
  if grep -qE "allow_failure[\"']?[[:space:]]*:" <<<"$block"; then
    echo "ERROR: default: に allow_failure: があります。spec のジョブにも効きます"
    rc=1
  fi
  (( rc == 0 )) && echo "変異テストのジョブは AWS / GCP の呼び出し・needs・手動の rules・tags、spec のジョブの --anchors がそろっています"
  return "$rc"
}

# 平日 22:30 の全件実行（setup_test_mutation_full）と通知（notify:mutation-full）の配線を見る。
# MR と main への push の変異テストは手動なので、変異テストが自動で流れるのはこの 2 つだけ（正本）。
# どちらも壊れても CI は緑のまま（スケジュールでしか走らない）なので、ここで見る。
#   - 全件実行のジョブが GCP・AWS・gitlab-runner の 3 本をこの並びで、引数なし（全件）で呼び、
#     1 本ごとに区切りの行（summarize が 1 本ずつ集計する）を出し、最初に落ちた 1 本の終了コードを残す
#   - tags は aws-test（self-hosted + test）に固定（夜の gcp-test は夜間停止中。tags_shared だと
#     staging の Runner の枠を最大 720 分占め得る）
#   - 結果のファイルを artifacts の when: always で残す（失敗したときこそ通知に要る）
#   - RUNNER_SCRIPT_TIMEOUT と RUNNER_AFTER_SCRIPT_TIMEOUT の和がジョブの timeout より短い（ジョブの
#     timeout で切れると、when: always でも artifacts が残らず after_script も走らない）。after_script が
#     途中で切れたときに cut= を書く
#   - rules は MUTATION_JOB == "full" のものだけ（MR・push で起動すると MR ごとに全件が走る）
#   - rules は schedule のものだけ（web で流せるようにすると、web の rules を持つ 3 クラウドの plan が
#     自動で走る。AWS は ENVIRONMENT の staging、GCP・Azure は test。手で流すときは schedule の「Run」を使う）。
#     if は 1 行まるごと照合する（行末に || で web を足す迂回を通さない）
#   - 通知のジョブは結果を artifacts: true で受け取り、rules のすべてに when: always が付く
#     （無いと、全件実行が失敗・timeout した日に通知が走らない）
#   - 結果は mutation-full-report.sh の summarize で書き、全件実行のジョブは変異テストの終了コードで
#     抜ける。通知の本文は同じスクリプトの message で作り、宛先が無ければ落ちる
#   ci_mutation_full_wired <.gitlab-ci.yml>
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
ci_mutation_full_wired() {
  local ci="$1" rc=0 job block want tags n_if n_ok n_sched n_always t_job t_script t_after
  full_job_block() {
    awk -v j="${2}:" '
      $0 == j { on = 1; next }
      on && /^[^[:space:]#]/ { exit }
      on { print }' "$1"
  }
  for job in setup_test_mutation_full notify:mutation-full; do
    block="$(grep -vE '^[[:space:]]*#' <<<"$(full_job_block "$ci" "$job")")"
    if [[ -z "$block" ]]; then
      echo "ERROR: ${ci} に ${job} のジョブが見つかりません"
      rc=1
      continue
    fi
    n_if="$(grep -cE '^[[:space:]]*-[[:space:]]+if:' <<<"$block")"
    # shellcheck disable=SC2016  # $MUTATION_JOB は YAML に書く文字列で、展開させない
    n_ok="$(grep -cE '^[[:space:]]*-[[:space:]]+if:.*\$MUTATION_JOB == "full"' <<<"$block")"
    if (( n_if == 0 || n_if != n_ok )) || grep -q '!reference' <<<"$block"; then
      echo "ERROR: ${job} の rules が MUTATION_JOB == \"full\" のものだけになっていません（MR・push で起動すると MR ごとに全件が走ります）"
      rc=1
    fi
    # shellcheck disable=SC2016  # $CI_PIPELINE_SOURCE は YAML に書く文字列で、展開させない
    n_sched="$(grep -cxE '[[:space:]]*-[[:space:]]+if: '"'"'\$CI_PIPELINE_SOURCE == "schedule" && \$MUTATION_JOB == "full"'"'"'' <<<"$block")"
    if (( n_if != n_sched )); then
      echo "ERROR: ${job} の rules に schedule 以外のものがあります（web で流すと 3 クラウドの plan が自動で走ります。手で流すときは schedule の「Run」を使う）"
      rc=1
    fi
    case "$job" in
      setup_test_mutation_full)
        # shellcheck disable=SC2016  # ${t} などは YAML に書く文字列で、展開させない
        for want in \
          '        for t in setup-gcp-test setup-test gitlab-runner; do' \
          "          printf '### mutation-full: %s\\n' \"\$t\"" \
          '          p=0; bash "scripts/tests/${t}.mutation.sh" || p=$?' \
          "          printf '### mutation-full: %s rc=%s\\n' \"\$t\" \"\$p\"" \
          '          [ "$r" -ne 0 ] || r="$p"'; do
          if ! grep -qxF -- "$want" <<<"$block"; then
            echo "ERROR: ${job} が変異テスト 3 本（setup-gcp-test・setup-test・gitlab-runner）を引数なし（全件）で順に呼ぶ形になっていません: 「${want#"${want%%[![:space:]]*}"}」の行がありません"
            rc=1
          fi
        done
        # 結果をまとめた後に変異テストの終了コードで抜けないと、見逃しでもジョブは緑になる。
        # shellcheck disable=SC2016  # $rc は YAML に書く文字列で、展開させない
        if ! grep -qF 'bash scripts/tests/mutation-full-report.sh summarize mutation-full.log "$rc" > mutation-full-result.txt' <<<"$block" \
          || ! grep -qxF '      exit "$rc"' <<<"$block"; then
          echo "ERROR: ${job} が mutation-full-report.sh summarize で結果を書き、変異テストの終了コードで抜ける形になっていません"
          rc=1
        fi
        tags="$(awk '/^  tags:/ { on = 1; print; next } on && /^    - / { print; next } { on = 0 }' <<<"$block")"
        if [[ "$tags" != "$(printf '  tags:\n    - self-hosted\n    - test')" ]]; then
          echo "ERROR: ${job} の tags が self-hosted と test の 2 つではありません: ${tags:-（無し）}"
          rc=1
        fi
        want="$(awk '/^  artifacts:/ { on = 1; next } on && /^  [^ ]/ { on = 0 } on { print }' <<<"$block")"
        if ! grep -qxF '    when: always' <<<"$want" || ! grep -qxF '      - mutation-full-result.txt' <<<"$want" \
          || ! grep -qxF '      - mutation-full.log' <<<"$want"; then
          echo "ERROR: ${job} の artifacts が when: always で mutation-full-result.txt と mutation-full.log を残していません（失敗した日の通知に結果が届かず、どこまで進んだかも見られません）"
          rc=1
        fi
        # 分で書いたものだけを読む。読めなければ空のまま比べられず、落とす。
        t_job="$(sed -n 's/^  timeout: \([0-9][0-9]*\)m$/\1/p' <<<"$block")"
        t_script="$(sed -n 's/^    RUNNER_SCRIPT_TIMEOUT: \([0-9][0-9]*\)m$/\1/p' <<<"$block")"
        t_after="$(sed -n 's/^    RUNNER_AFTER_SCRIPT_TIMEOUT: \([0-9][0-9]*\)m$/\1/p' <<<"$block")"
        if [[ -z "$t_job" || -z "$t_script" || -z "$t_after" ]] || (( t_script + t_after >= t_job )); then
          echo "ERROR: ${job} の RUNNER_SCRIPT_TIMEOUT + RUNNER_AFTER_SCRIPT_TIMEOUT（${t_script:-無し} + ${t_after:-無し} 分）がジョブの timeout（${t_job:-無し} 分）より短くありません（timeout の回に mutation-full.log が残りません）"
          rc=1
        fi
        # shellcheck disable=SC2016  # ${RUNNER_SCRIPT_TIMEOUT} は YAML に書く文字列で、展開させない
        if ! grep -qxF '  after_script:' <<<"$block" \
          || ! grep -qF "printf 'cut=%s\\n' \"\${CI_JOB_STATUS:-unknown}\" > mutation-full-result.txt" <<<"$block"; then
          echo "ERROR: ${job} の after_script が、途中で切れたときに結果のファイルへ cut= を書いていません（通知が「途中で切れた」を出せません）"
          rc=1
        fi
        ;;
      notify:mutation-full)
        if ! grep -qxF '    - job: setup_test_mutation_full' <<<"$block" || ! grep -qxF '      artifacts: true' <<<"$block"; then
          echo "ERROR: ${job} が setup_test_mutation_full の結果を needs の artifacts: true で受け取っていません"
          rc=1
        fi
        n_always="$(grep -cxF '      when: always' <<<"$block")"
        if (( n_always != n_if )); then
          echo "ERROR: ${job} の rules のすべてに when: always が付いていません（全件実行が失敗した日に通知が走りません）"
          rc=1
        fi
        # 本文は mutation-full-report.sh が作る（結果のファイルが無い分岐もそちら）。呼ばずに
        # 書き直すと、spec が確かめている出し分けから外れる。
        if ! grep -qF 'bash scripts/tests/mutation-full-report.sh message mutation-full-result.txt ' <<<"$block"; then
          echo "ERROR: ${job} が mutation-full-report.sh message で本文を作っていません"
          rc=1
        fi
        # shellcheck disable=SC2016  # ${SLACK_WEBHOOK_MONITORING:-} は YAML に書く文字列で、展開させない
        if ! grep -qF 'if [ -z "${SLACK_WEBHOOK_MONITORING:-}" ]; then' <<<"$block" || ! grep -qxF '        exit 1' <<<"$block"; then
          echo "ERROR: ${job} に宛先（SLACK_WEBHOOK_MONITORING）が無いときに落とす分岐がありません（緑のまま通知が来ません）"
          rc=1
        fi
        # 上限が無いと、Slack が応答しないときにジョブの timeout（5 分）で切れ、ERROR も残らない。
        # shellcheck disable=SC2016  # ${SLACK_WEBHOOK_MONITORING} は YAML に書く文字列で、展開させない
        if ! grep -qF 'curl -sSf --max-time 60 -X POST "${SLACK_WEBHOOK_MONITORING}"' <<<"$block"; then
          echo "ERROR: ${job} の Slack への curl に --max-time 60 がありません（Slack が応答しないと ERROR も残さず切れます）"
          rc=1
        fi
        ;;
    esac
  done
  (( rc == 0 )) && echo "全件実行と通知のジョブは、全件の呼び出し・tags・artifacts・rules・when: always がそろっています"
  return "$rc"
}

# setup_test_mutation_full の after_script を .gitlab-ci.yml から取り出し、作業ディレクトリ <dir> で
# CI_JOB_STATUS=<status> の sh として流す。流した後の結果のファイルの中身（無ければ「無し」）を出す。
# 文字列の有無だけ見ると、条件を消しても・反転しても緑のまま。
#   ci_mutation_full_after_script <.gitlab-ci.yml> <dir> <status>
ci_mutation_full_after_script() {
  local ci="$1" dir="$2" status="$3" body
  body="$(awk '
    $0 == "setup_test_mutation_full:" { job = 1; next }
    job && /^[^[:space:]#]/ { exit }
    job && $0 == "  after_script:" { on = 1; next }
    on && /^  [^ ]/ { exit }
    on && /^    - \|$/ { next }
    on { sub(/^      /, ""); print }' "$ci")"
  [[ -n "$body" ]] || { echo "ERROR: ${ci} の setup_test_mutation_full に after_script が見つかりません"; return 1; }
  ( cd "$dir" && CI_JOB_STATUS="$status" sh -c "$body" ) || return 1
  if [[ -e "${dir}/mutation-full-result.txt" ]]; then cat "${dir}/mutation-full-result.txt"; else echo "無し"; fi
}

# 変異テストの FULL_RUN_PATHS（変えたら --diff-base でも全件を流すファイル）が実在するか。
# 改名されたのに一覧が古いままだと、そのファイルを変えた MR が全件に倒れず、差分の変異だけで緑になる。
# 一覧を読めなかったときは合格にしない（名前や書式が変わったこと自体を落とす）。
#   mutation_full_run_paths_exist <変異テストのファイル>
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
mutation_full_run_paths_exist() {
  local file="$1" paths p n=0 rc=0
  if ! paths="$(awk '
    /^FULL_RUN_PATHS=\($/ { inb = 1; next }
    inb && /^\)$/ { exit }
    inb && !/^[[:space:]]*(#|$)/ { gsub(/^[[:space:]]+|[[:space:]]+$/, ""); print }
  ' "$file")"; then
    echo "ERROR: ${file} を読めませんでした"
    return 1
  fi
  if [[ -z "$paths" ]]; then
    echo "ERROR: ${file} から FULL_RUN_PATHS を読めませんでした（名前か書式が変わった可能性）"
    return 1
  fi
  while IFS= read -r p; do
    n=$((n+1))
    # 末尾が / のものは配下すべてを指すのでディレクトリ、それ以外はファイルとして在ること。
    if [[ "$p" == */ ]]; then
      [[ -d "${ROOT}/${p}" ]] || { echo "ERROR: FULL_RUN_PATHS の ${p} がディレクトリとしてありません（改名・削除したなら一覧も直すこと）"; rc=1; }
    else
      [[ -f "${ROOT}/${p}" ]] || { echo "ERROR: FULL_RUN_PATHS の ${p} がファイルとしてありません（改名・削除したなら一覧も直すこと）"; rc=1; }
    fi
  done <<<"$paths"
  (( rc == 0 )) && echo "FULL_RUN_PATHS の ${n} 件はすべて実在します"
  return "$rc"
}

# scripts/setup-gcp-test/ と scripts/lib/ の実行コード（.sh・.py）のすべてが、変異テストの
# TARGETS・FULL_RUN_PATHS・DIFF_COVERAGE_EXEMPT のどれかに在るか。どこにも無いファイルは、
# それだけを変えた MR が差分モードで 0 件のまま緑になる。入口のステップの名前ではなく置き場所で
# 照合するので、ステップから起動する補助や scripts/lib/ の新しい共通処理も、足したら既定で落ちる。
# DIFF_COVERAGE_EXEMPT（spec が実行しないコード）は、実在することと、TARGETS・FULL_RUN_PATHS の
# コードから名前で参照されていないことを見る（除外したまま使われ始めた形を落とす）。
# 見ないもの: この 2 か所以外の新しい置き場所、組み立てた名前での参照（kong-${x}.sh など）、
# シンボリックリンク（find -type f）。どれも今は無い。置き場所を増やしたら find の対象も足すこと。
#   mutation_code_covered <変異テストのファイル> <リポジトリのルート>
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
mutation_code_covered() {
  local mutation="$1" root="$2" listed exempt f p c grc n=0 rc=0
  # 配列を 1 行 1 要素で抜く。コメント行と空行は落とす。
  mutation_array() {
    awk -v re="^($1)=[(]$" '
      $0 ~ re { inb = 1; next }
      inb && /^\)$/ { inb = 0; next }
      inb && !/^[[:space:]]*(#|$)/ { gsub(/^[[:space:]]+|[[:space:]]+$/, ""); print }
    ' "$mutation"
  }
  if ! listed="$(mutation_array 'TARGETS|FULL_RUN_PATHS')" || [[ -z "$listed" ]]; then
    echo "ERROR: ${mutation} から TARGETS / FULL_RUN_PATHS を読めませんでした"
    return 1
  fi
  if ! exempt="$(mutation_array DIFF_COVERAGE_EXEMPT)" || [[ -z "$exempt" ]]; then
    echo "ERROR: ${mutation} から DIFF_COVERAGE_EXEMPT を読めませんでした（名前か書式が変わった可能性）"
    return 1
  fi
  # 末尾が / の要素（ディレクトリ）は配下すべてを指す。
  listed_has() {
    grep -qxF -- "$1" <<<"$listed" && return 0
    while IFS= read -r p; do
      [[ "$p" == */ && "$1" == "$p"* ]] && return 0
    done <<<"$listed"
    return 1
  }
  while IFS= read -r f; do
    f="${f#"${root}/"}"
    n=$((n+1))
    listed_has "$f" && continue
    grep -qxF -- "$f" <<<"$exempt" && continue
    echo "ERROR: ${f} が TARGETS にも FULL_RUN_PATHS にも DIFF_COVERAGE_EXEMPT にもありません（変えても差分モードで 0 件になる）"
    rc=1
  done < <(find "${root}/scripts/setup-gcp-test" "${root}/scripts/lib" -type f \( -name '*.sh' -o -name '*.py' \) | sort)
  if (( n == 0 )); then
    echo "ERROR: ${root} の scripts/setup-gcp-test・scripts/lib に .sh / .py が 1 本もありません（置き場所が変わった可能性）"
    return 1
  fi
  while IFS= read -r f; do
    if [[ ! -f "${root}/${f}" ]]; then
      echo "ERROR: DIFF_COVERAGE_EXEMPT の ${f} がファイルとしてありません（改名・削除したなら一覧も直すこと）"
      rc=1
      continue
    fi
    # 変異テストは除外の一覧として、spec はこの検査の入力として名前を持つので見ない。
    # spec が実行するのは入口とステップの側なので、そちらからの参照で足りる。
    # grep の --include は CI の busybox grep に無く、終了コード 2 が「参照なし」に化けるので、
    # ファイルは find で選び、grep は 1 本ずつ打って 2 以上を ERROR にする。
    while IFS= read -r p; do
      [[ "$p" == scripts/tests/setup-gcp-test.mutation.sh || "$p" == scripts/tests/setup-gcp-test.spec.sh ]] && continue
      [[ -e "${root}/${p}" ]] || continue
      while IFS= read -r c; do
        grc=0
        grep -qF -- "${f##*/}" "$c" || grc=$?
        if (( grc == 0 )); then
          echo "ERROR: DIFF_COVERAGE_EXEMPT の ${f} を ${p} が参照しています（spec が実行するなら FULL_RUN_PATHS に移すこと）"
          rc=1
          break
        elif (( grc > 1 )); then
          echo "ERROR: ${c#"${root}/"} を読めませんでした（grep が ${grc} で終了）"
          rc=1
        fi
      done < <(find "${root}/${p}" -type f \( -name '*.sh' -o -name '*.py' \))
    done < <(sort -u <<<"$listed")
  done <<<"$exempt"
  (( rc == 0 )) && echo "scripts/setup-gcp-test・scripts/lib の ${n} 本はすべて TARGETS・FULL_RUN_PATHS・DIFF_COVERAGE_EXEMPT に在ります"
  return "$rc"
}

# .gitlab-ci.yml のジョブが、そのジョブの走らせるスクリプトが読む terraform 配下の
# パスで起動するかを見る。
#
# 0393bebb（今回の事故）が触ったのは terraform/modules/gcp/kms/ の 3 ファイルだけで、
# 当時の changes: はそこを含んでいなかった。つまり「事故が起きた形の MR では
# 走らない検査」になっていた。spec が新しいファイルを読み始めたときに
# changes: が片方だけ古くなるのを、人間の注意力ではなくここで止める。
#
# 照合は GitLab と同じ意味論で行う。GitLab は rules:changes を
# File.fnmatch?(pattern, path, FNM_PATHNAME|FNM_DOTMATCH|FNM_EXTGLOB) で判定し、
# FNM_PATHNAME の下では `**` は `/` をまたがない（`dir/**` は dir 直下にしか
# 当たらず、ディレクトリを再帰的に覆うのは `dir/**/*` の形だけ）。
# 「最初の * の手前までの前方一致」で代用すると `dir/**` と `dir/**/*` を区別できず、
# 効いていない changes: を「覆っています」と承認してしまう（実際に一度そうなった）。
#
#   ci_changes_cover_spec_inputs <.gitlab-ci.yml> <アンカー名> <ジョブが走らせるスクリプト...>
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
ci_changes_cover_spec_inputs() {
  local ci="$1" anchor="$2"; shift 2
  local rc=0

  # アンカーの中身。同じジョブの 3 本の rules が同じアンカーを参照するので、
  # ここだけ見れば MR / push non-main / push main の全経路を覆える。
  local patterns
  patterns="$(awk -v a="changes: &${anchor}" '
    index($0, a) { inb = 1; next }
    inb && /^[[:space:]]*- if:/ { exit }
    inb && /^[[:space:]]*-[[:space:]]/ {
      sub(/^[[:space:]]*-[[:space:]]*/, "")
      # YAML のクォートは剥がす。付いたまま照合すると、正しい **/* のパターンでも
      # どのパスにも当たらず「覆われていません」という的外れな ERROR になる。
      sub(/^["\047]/, ""); sub(/["\047]$/, "")
      print
    }
  ' "$ci")"
  if [[ -z "$patterns" ]]; then
    echo "ERROR: ${ci} から ${anchor} を読めませんでした（アンカー名か書式が変わった可能性）"
    return 1
  fi

  # スクリプトがリポジトリから読む terraform / kubernetes 配下のパス。spec は ${ROOT} 経由、
  # mutation は TARGETS / TARGET のリポジトリ相対パスで持つので両方を拾う。
  # kubernetes/ を含めるのは、spec が Kong のマニフェスト（Control Plane の
  # オブジェクト名）をスクリプト側の式と突き合わせるため。terraform だけを見ていると、
  # マニフェストを覆う changes: の行が消えても誰も気づかない。
  # 生パスは行頭か `="` の直後に限る。changes: のパターンを文字列として持っている
  # 行（`- terraform/modules/gcp/**/*`）まで拾うと、検査が自分の書いた
  # changes: を根拠に自分を正当化することになる。
  # sed の区切りは # を使う。| を区切りにすると、交替（(a|b)）の最初の | がそこで
  # 区切りとして解釈され、sed が「括弧が閉じていない」で落ちる。落ちても代入は
  # 空文字になるだけで、check は stderr ごと出力を飲むため、生パスを 1 件も
  # 拾えていないのに合格、が静かに成立する（実際にそうなっていた）。
  local root_refs bare_refs
  # shellcheck disable=SC2016  # grep / sed に渡すリテラル。${ROOT} は展開させない
  root_refs="$(grep -ohE '\$\{ROOT\}/(terraform|kubernetes)/[A-Za-z0-9/._-]+' "$@" \
    | sed 's#^\${ROOT}/##; s#/$##' | sort -u)"
  bare_refs="$(grep -ohE '(^[[:space:]]*|=")(terraform|kubernetes)/[A-Za-z0-9/._-]+' "$@" \
    | sed -E 's#^([[:space:]]*|=")##; s#/$##' | sort -u)"

  # 2 つの取り出しは別々に腐る。片方が 0 件でも、もう片方が非空なら下の照合は
  # 通ってしまうので、形ごとに 0 件を落とす。合算だけを見ていたのが上のバグを
  # 隠していた原因。
  if [[ -z "$root_refs" ]]; then
    echo "ERROR: $* から \${ROOT} 経由の terraform / kubernetes 参照を読めませんでした（書式が変わったか、取り出しが壊れています）"
    rc=1
  fi
  if [[ -z "$bare_refs" ]]; then
    echo "ERROR: $* から生パスの terraform / kubernetes 参照を読めませんでした（書式が変わったか、取り出しが壊れています）"
    rc=1
  fi

  # 参照先が消えていたらスクリプト側が陳腐化している。「参照先が無い」を
  # 「覆う対象が無い」に丸めると合格になる。生パス（mutation の TARGETS）だけを
  # 黙って候補から外すと、terraform 側のリネームが照合から静かに消える。
  local ref paths=""
  while IFS= read -r ref; do
    [[ -n "$ref" ]] || continue
    if [[ ! -e "${ROOT}/${ref}" ]]; then
      echo "ERROR: スクリプトが読む ${ref} がリポジトリにありません（参照が陳腐化しています）"
      rc=1
      continue
    fi
    paths+="${ref}"$'\n'
  done <<<"$(printf '%s\n%s\n' "$root_refs" "$bare_refs" | sort -u)"
  if [[ -z "$paths" ]]; then
    echo "ERROR: $* から terraform 配下の参照を読めませんでした（書式が変わった可能性）"
    return 1
  fi

  local out
  out="$(ROOT="$ROOT" PATTERNS="$patterns" PATHS="$paths" ANCHOR="$anchor" python3 - <<'PY'
import os, re, sys

# GitLab の File.fnmatch?(..., FNM_PATHNAME|FNM_DOTMATCH|FNM_EXTGLOB) と同じ意味論。
# `**/` だけがディレクトリを再帰的にまたぎ、それ以外の `**` は `*` と同じ。
def to_re(pat):
    out, i, n = [], 0, len(pat)
    while i < n:
        if pat.startswith("**/", i) and (i == 0 or pat[i - 1] == "/"):
            out.append("(?:[^/]+/)*"); i += 3
        elif pat.startswith("**", i):
            out.append("[^/]*"); i += 2
        elif pat[i] == "*":
            out.append("[^/]*"); i += 1
        elif pat[i] == "?":
            out.append("[^/]"); i += 1
        else:
            out.append(re.escape(pat[i])); i += 1
    return re.compile(r"\A" + "".join(out) + r"\Z")

root = os.environ["ROOT"]
anchor = os.environ["ANCHOR"]
pats = [to_re(p) for p in os.environ["PATTERNS"].splitlines() if p.strip()]
rc = 0

for path in [p for p in os.environ["PATHS"].splitlines() if p.strip()]:
    full = os.path.join(root, path)
    if os.path.isdir(full):
        probes = []
        for d, dirs, files in os.walk(full):
            # .terraform / .git はリポジトリに入らない作業ディレクトリ。
            dirs[:] = [x for x in dirs if not x.startswith(".")]
            rel = os.path.relpath(d, root)
            probes += [os.path.join(rel, f) for f in files]
        # 今そのディレクトリが平坦（直下が全部ファイル）だと、`dir/**` でも実ファイルには
        # 当たってしまう。サブディレクトリを1つ作った瞬間に起動しなくなる形を、
        # 今のファイル配置に依存せず捕まえるため、入れ子のパスも必ず当てる。
        probes.append(os.path.join(path, "__nested__", "probe.tf"))
    else:
        probes = [path]
    for probe in probes:
        if any(p.match(probe) for p in pats):
            continue
        print("ERROR: スクリプトが読む %s が %s の changes: に覆われていません"
              "（%s がどのパターンにも当たりません。GitLab は FNM_PATHNAME で照合するため、"
              "ディレクトリを覆うには末尾を **/* にする必要があります）" % (path, anchor, probe))
        rc = 1
        break

sys.exit(rc)
PY
)" || rc=1
  [[ -n "$out" ]] && echo "$out"

  (( rc == 0 )) && echo "changes: はスクリプトの入力を覆っています"
  return "$rc"
}

# ---------------------------------------------------------------- スタブ

STUB=$(mktemp -d)
TMPWORK=$(mktemp -d)
FAKE_HOME=$(mktemp -d)
BAD_HOME=$(mktemp -d)
NOCURL=$(mktemp -d)
DRIVER="${TMPWORK}/driver.sh"
# shellcheck disable=SC2329  # trap EXIT から呼ぶ
cleanup() { stop_fake; rm -rf "$STUB" "$TMPWORK" "$FAKE_HOME" "$BAD_HOME" "$NOCURL"; }
trap cleanup EXIT

# ScalarDB Analytics の有効・無効を、本物の k8s 層 tfvars の値に依存させない（本物を true に
# したら、無効を前提にした検査が 23 件落ちた）。本物の root を項目ごとに symlink した写しを作り、
# k8s 層の tfvars だけを複製して値を固定する。既定の起点（SUT・ドライバ・main の見立て）は無効の写し。
# 有効の検査は 30 節の ANALYTICS_ON_ROOT から流す。
K8S_TFVARS_REL="terraform/environments/gcp/test/kubernetes/terraform.tfvars"

# <src> を <dst> に写す。<rel> の経路上のディレクトリだけ実体で作って <rel> のファイルを複製し、
# ほかは全部 symlink にする（本物の変更はそのまま見え、<rel> だけ書き換えられる）。
#   mirror_root <src> <dst> <rel>
mirror_root() {
  local src="$1" dst="$2" rel="$3" head="${3%%/*}" e
  mkdir -p "$dst"
  for e in "$src"/* "$src"/.[!.]*; do
    [[ -e "$e" || -L "$e" ]] || continue
    [[ "${e##*/}" == "$head" ]] && continue
    ln -s "$e" "${dst}/${e##*/}"
  done
  [[ -e "${src}/${head}" ]] || { echo "spec: ${src}/${head} がありません（写しを作れない）"; exit 1; }
  if [[ "$rel" == */* ]]; then
    mirror_root "${src}/${head}" "${dst}/${head}" "${rel#*/}"
  else
    cp "${src}/${head}" "${dst}/${head}"
  fi
}

# tfvars の helm_charts.scalardb_analytics.enabled を true / false に固定する。書き換わった行が
# ちょうど 1 行でなければ止める（書式が変わって空振りすると、どちらの前提の検査か分からなくなる）。
#   set_analytics_enabled <tfvars> <true|false>
set_analytics_enabled() {
  sed -E -i.bak 's/^(  scalardb_analytics = \{ enabled = )(true|false)([ ,])/\1'"$2"'\3/' "$1" && rm -f "${1}.bak"
  [[ "$(grep -cE '^  scalardb_analytics = \{ enabled = '"$2"'[ ,]' "$1")" == 1 ]] || {
    echo "spec: ${1} の scalardb_analytics.enabled を ${2} に固定できなかった（tfvars の書式が変わった？）"
    exit 1
  }
}

SPEC_ROOT="${TMPWORK}/repo-analytics-off"
mirror_root "$ROOT" "$SPEC_ROOT" "$K8S_TFVARS_REL"
set_analytics_enabled "${SPEC_ROOT}/${K8S_TFVARS_REL}" false
SPEC_K8S_DIR="${SPEC_ROOT}/terraform/environments/gcp/test/kubernetes"

# Slack トークンの版（audit_log_alerts.slack_token_secret_version）も本物の値に依存させない（
# 本物をローテーションで 2 に上げたら、版 1 を前提にした 3b 節の検査が落ちた）。infra 層の tfvars を
# 複製して 1 に固定する。写しの test/ は k8s の複製で実体のディレクトリなので、infra/ の symlink を差し替える。
SPEC_INFRA_LINK="${SPEC_ROOT}/terraform/environments/gcp/test/infra"
[[ -L "$SPEC_INFRA_LINK" ]] || { echo "spec: ${SPEC_INFRA_LINK} が symlink ではない（mirror_root の写し方が変わった？）"; exit 1; }
rm "$SPEC_INFRA_LINK"
mirror_root "${INFRA_DIR}" "$SPEC_INFRA_LINK" terraform.tfvars
# 値の後ろの行末コメントごと置き換える。書き換わった行がちょうど 1 行でなければ止める。
#   set_alert_token_version <tfvars> <番号>
set_alert_token_version() {
  sed -E -i.bak 's/^(  slack_token_secret_version +=) *[0-9]+[[:space:]]*(#.*)?$/\1 '"$2"'/' "$1" && rm -f "${1}.bak"
  [[ "$(grep -cE '^  slack_token_secret_version +=  *'"$2"'$' "$1")" == 1 ]] || {
    echo "spec: ${1} の audit_log_alerts.slack_token_secret_version を ${2} に固定できなかった（tfvars の書式が変わった？）"
    exit 1
  }
}
set_alert_token_version "${SPEC_INFRA_LINK}/terraform.tfvars" 1
# REPO_ROOT は BASH_SOURCE の論理パスで決まるので、写しの scripts から起動すれば写しを指す。
SUT="${SPEC_ROOT}/scripts/setup-gcp-test.sh"

# Runner の作成・検査は GitLab を偽サーバー（実物と同じ制約を再現したもの）に向けて見る。
# curl ではなく python3 の urllib で叩く設計なので、curl のスタブでは受けられない。
# in_env が GITLAB_API_URL をこの偽サーバーに向ける（向け忘れると本物の gitlab.com を叩く）。
WORK="$TMPWORK"
# shellcheck source=scripts/tests/fake-gitlab.sh
source "${HERE}/fake-gitlab.sh"
start_fake

# 値が変わるものはテストに書かず、リポジトリから読む。
TF_PIN="$(sed -n 's/.*required_version *= *"= *\([0-9.]*\)".*/\1/p' "${GLOBAL_DIR}/versions.tf")"
[[ -n "$TF_PIN" ]] || { echo "versions.tf から required_version を読めない"; exit 1; }

TFVARS_ACCOUNT="$(grep -oE 'user:[^"]+' "$GLOBAL_TFVARS" | head -1 | sed 's/^user://')"
[[ -n "$TFVARS_ACCOUNT" ]] || { echo "envs/test.tfvars から user: を読めない"; exit 1; }

# Runner の Secret 名。真実源は modules/gcp/gitlab-runner の導出で、config.sh の
# RUNNER_TOKEN_SECRET_ID が同じ規約を写している（bootstrap は apply の前に名前が
# 要るので terraform output からは取れない）。spec は Terraform 側の式を組み立て
# 直し、「名前の真実源」の節で config.sh 側と突き合わせる。
RUNNER_MOD_MAIN="${ROOT}/terraform/modules/gcp/gitlab-runner/main.tf"

# terraform console のスタブが返す var.gitlab_runner。extra_runners は実物の tfvars から読む
# （スタブの値が tfvars とずれたまま、読み取りの結果だけを見る検査にならないように）。
# 1 件も読めなければ spec ごと止める（書式が変わったこと自体が検知対象。0 件のまま進むと
# 「一覧が空」を前提にした検査になる）。
STUB_CONSOLE_DEFAULT="$(python3 - "${INFRA_DIR}/terraform.tfvars" <<'PYEOF'
import json, re, sys
text = open(sys.argv[1]).read()
block = re.search(r"^  extra_runners\s*=\s*\[(.*?)^  \]", text, re.S | re.M)
if not block:
    sys.exit("terraform.tfvars から extra_runners を読めない")
runners = [
    {"token_store": m.group(1), "gitlab_project_id": int(m.group(2))}
    for m in re.finditer(r'\{\s*token_store\s*=\s*"([^"]+)"\s*,\s*gitlab_project_id\s*=\s*(\d+)\s*\}', block.group(1))
]
if not runners:
    sys.exit("terraform.tfvars の extra_runners に { token_store, gitlab_project_id } が 1 件も無い")
# verify-runner はゾーンと版のピンもこの値から取る。実物の tfvars から写す（スタブに直書きすると、
# tfvars を変えても spec が古い値で照合し続ける）。
gr = re.search(r"^gitlab_runner\s*=\s*\{(.*?)^\}", text, re.S | re.M)
scalars = {}
for key in ("zone", "gitlab_runner_version"):
    m = gr and re.search(r'^  %s\s*=\s*"([^"]+)"' % key, gr.group(1), re.M)
    if not m:
        sys.exit("terraform.tfvars の gitlab_runner から %s を読めない" % key)
    scalars[key] = m.group(1)
cfg = {"machine_type": "e2-medium", "zone": scalars["zone"], "gitlab_runner_version": scalars["gitlab_runner_version"],
       "concurrent_jobs": 4, "runner_token_secret_id": "", "extra_runners": runners}
print(json.dumps(json.dumps(cfg)))
PYEOF
)" || { echo "$STUB_CONSOLE_DEFAULT"; exit 1; }
[[ -n "$STUB_CONSOLE_DEFAULT" ]] || { echo "console スタブの既定値を作れない"; exit 1; }
# primary のプロジェクト（config.sh の既定）。検査で使う。
PRIMARY_PROJECT_ID="$(sed -nE 's/^: "\$\{GITLAB_PROJECT_ID:=([0-9]+)\}".*/\1/p' "$CONFIG_SH" | head -1)"
[[ -n "$PRIMARY_PROJECT_ID" ]] || { echo "config.sh から GITLAB_PROJECT_ID の既定値を読めない"; exit 1; }

# 3 つの取り出しはどれも 0 件で落とす。書式が変わったこと自体が検知対象で、
# 空のまま進むと「両方空で一致」という無検査の合格になる。
# = の前後を空白1個で固定しない。隣に長いキーが1つ増えると terraform fmt が桁を
# 揃えるため、Secret 名と無関係な local の追加で 0 件になって落ちる。
TF_ENVIRONMENT="$(sed -nE 's/^[[:space:]]*environment[[:space:]]*=[[:space:]]*"([^"]+)"[[:space:]]*$/\1/p' \
  "${INFRA_DIR}/main.tf" | head -1)"
[[ -n "$TF_ENVIRONMENT" ]] || {
  echo "environments/gcp/test/infra/main.tf から local.environment を読めない"
  exit 1
}
NAME_PREFIX_TPL="$(sed -nE 's/^[[:space:]]*name_prefix[[:space:]]*=[[:space:]]*"([^"]+)"[[:space:]]*$/\1/p' \
  "$RUNNER_MOD_MAIN" | head -1)"
[[ -n "$NAME_PREFIX_TPL" ]] || {
  echo "modules/gcp/gitlab-runner/main.tf から local.name_prefix を読めない"
  exit 1
}
SECRET_ID_TPL="$(sed -nE 's/^[[:space:]]*derived_runner_token_secret_id[[:space:]]*=[[:space:]]*"([^"]+)"[[:space:]]*$/\1/p' \
  "$RUNNER_MOD_MAIN" | head -1)"
[[ -n "$SECRET_ID_TPL" ]] || {
  echo "modules/gcp/gitlab-runner/main.tf から local.derived_runner_token_secret_id を読めない"
  exit 1
}

# shellcheck disable=SC2016  # Terraform の補間そのものを置換対象の文字列として扱う
DERIVED_SECRET_ID="${SECRET_ID_TPL/'${local.name_prefix}'/$NAME_PREFIX_TPL}"
# shellcheck disable=SC2016  # 同上
DERIVED_SECRET_ID="${DERIVED_SECRET_ID/'${var.environment}'/$TF_ENVIRONMENT}"
# 展開しきれない補間が残るのは、導出が別の local や変数を参照し始めた合図。
# そのまま比較すると config.sh 側と必ず不一致になり、原因が読めない FAIL になる。
# shellcheck disable=SC2016  # ${ はグロブのリテラル
[[ "$DERIVED_SECRET_ID" != *'${'* ]] || {
  echo "Secret 名の導出に未知の補間が残っている: ${DERIVED_SECRET_ID}"
  echo "modules/gcp/gitlab-runner の導出が変わったなら、この組み立てと"
  echo "scripts/setup-gcp-test/lib/config.sh の RUNNER_TOKEN_SECRET_ID を同時に直すこと。"
  exit 1
}

# DERIVED_SECRET_ID は展開後の値。config.sh がリテラル（my-infra-test-…）を持って
# いても既定値では一致するため、値の比較だけでは「環境名を埋め込んでいるか」を見られ
# ない。環境名を振って確かめる経路で config.sh が GCP_ENVIRONMENT != test を
# die にすると使えなくなるので、式の形そのものを Terraform 側から組み立てて照合する。
# shellcheck disable=SC2016  # シェルの補間そのものを置換後の文字列として扱う
SHELL_ENVIRONMENT_REF='${GCP_ENVIRONMENT}'
# shellcheck disable=SC2016  # Terraform の補間そのものを置換対象の文字列として扱う
CONFIG_SECRET_EXPR="${SECRET_ID_TPL/'${local.name_prefix}'/$NAME_PREFIX_TPL}"
# shellcheck disable=SC2016  # 同上
CONFIG_SECRET_EXPR="${CONFIG_SECRET_EXPR/'${var.environment}'/$SHELL_ENVIRONMENT_REF}"
# 置換が空振りするとリテラルどうしの比較になり、「config.sh もリテラルで持つこと」を
# 要求する逆向きの検査に化ける。0 件を合格にしないのと同じ理由でここで落とす。
[[ "$CONFIG_SECRET_EXPR" == *"$SHELL_ENVIRONMENT_REF"* ]] || {
  echo "Secret 名の式に環境名が入っていない: ${CONFIG_SECRET_EXPR}"
  echo "modules/gcp/gitlab-runner の name_prefix が var.environment を使わなくなったなら、"
  echo "scripts/setup-gcp-test/lib/config.sh の RUNNER_TOKEN_SECRET_ID も同時に直すこと。"
  exit 1
}

# infra が要求する API 一覧。ensure_apis_enabled に「全部有効」と答えさせる。
ENABLED_APIS="${TMPWORK}/enabled-apis.txt"
sed -n '/required_apis = \[/,/^  \]/p' "${INFRA_DIR}/main.tf" \
  | grep -oE '"[a-z0-9.-]+\.googleapis\.com"' | tr -d '"' > "$ENABLED_APIS"
[[ -s "$ENABLED_APIS" ]] || { echo "main.tf から required_apis を読めない"; exit 1; }

# delegate-dns が読む output の既定値。ドメインは実在しない名前にする（親は example.com）。
# Cloud DNS は末尾に . を付けて返すので、それも再現する。
STUB_BASE_DOMAIN="gcp-test.example.com"
STUB_KONG_NS_DEFAULT='["ns-cloud-a1.googledomains.com.","ns-cloud-a2.googledomains.com.","ns-cloud-a3.googledomains.com.","ns-cloud-a4.googledomains.com."]'
STUB_PLATFORM_DEFAULT="{\"dns\":{\"base_domain\":\"${STUB_BASE_DOMAIN}\"}}"

# terraform スタブ。version は実際のピンを返す。
# state list は既定では「init していない」を再現して失敗させる（dry-run で import 判定を
# 飛ばすガードが外れたら、そこで die するのが実機の挙動）。GCP_STUB_STATE_LIST を
# 指すと、そのファイルの中身を state の内容として返す。
# show は GCP_STUB_PLAN の中身を返す。`show -json` と `version -json` は
# どちらも -json を持つため、show を先に見ないと版の JSON を返してしまう。
# output も `-json` を持つため同じ理由で先に見る。GCP_STUB_PLATFORM_SECRETS_JSON
# を指すとその中身を返し、未指定なら database_endpoints が空の {} を返す
# （create-db-roles がキー欠落として die する既定の fail-closed 挙動を再現する）。
write_terraform_stub() {
  cat > "${STUB}/terraform" <<TFSTUB
#!/bin/bash
STUB_KONG_NS_DEFAULT='${STUB_KONG_NS_DEFAULT}'
STUB_PLATFORM_DEFAULT='${STUB_PLATFORM_DEFAULT}'
STUB_CONSOLE_DEFAULT='${STUB_CONSOLE_DEFAULT}'
# tfvars の読み取り（scripts/lib/gitlab_runner.py read-config）。jsonencode の結果は HCL の文字列として
# 1 行で出る。GCP_STUB_CONSOLE_OUT で値、GCP_STUB_CONSOLE_ERR で標準エラー、GCP_STUB_CONSOLE_RC で終了コードを差し替える。
for a in "\$@"; do
  if [[ "\$a" == "console" ]]; then
    cat >/dev/null
    [[ -n "\${GCP_STUB_CONSOLE_ERR:-}" ]] && printf '%s\n' "\$GCP_STUB_CONSOLE_ERR" >&2
    printf '%s\n' "\${GCP_STUB_CONSOLE_OUT:-\$STUB_CONSOLE_DEFAULT}"
    exit "\${GCP_STUB_CONSOLE_RC:-0}"
  fi
done
for a in "\$@"; do
  [[ "\$a" == "show" ]] && { cat "\$GCP_STUB_PLAN"; exit 0; }
done
for a in "\$@"; do
  if [[ "\$a" == "output" ]]; then
    if [[ "\${GCP_STUB_TF_OUTPUT_RC:-0}" != "0" ]]; then
      echo 'boom' >&2
      exit "\$GCP_STUB_TF_OUTPUT_RC"
    fi
    # delegate-dns が読む 2 つ。platform_secrets と取り違えないよう名前は完全一致で見る。
    for b in "\$@"; do
      if [[ "\$b" == "kong_zone_nameservers" ]]; then
        if [[ -n "\${GCP_STUB_KONG_NS_JSON:-}" ]]; then cat "\$GCP_STUB_KONG_NS_JSON"; else echo "\$STUB_KONG_NS_DEFAULT"; fi
        exit 0
      fi
      if [[ "\$b" == "platform" ]]; then
        if [[ -n "\${GCP_STUB_PLATFORM_JSON:-}" ]]; then cat "\$GCP_STUB_PLATFORM_JSON"; else echo "\$STUB_PLATFORM_DEFAULT"; fi
        exit 0
      fi
    done
    if [[ -n "\${GCP_STUB_PLATFORM_SECRETS_JSON:-}" ]]; then
      cat "\$GCP_STUB_PLATFORM_SECRETS_JSON"
    else
      echo '{}'
    fi
    exit 0
  fi
done
for a in "\$@"; do
  [[ "\$a" == "-json" ]] && { printf '{"terraform_version":"%s"}\n' "${1:-$TF_PIN}"; exit 0; }
done
for a in "\$@"; do
  if [[ "\$a" == "init" ]]; then
    [[ -n "\${GCP_STUB_INIT_MARKER:-}" ]] && : > "\$GCP_STUB_INIT_MARKER"
    if [[ "\${GCP_STUB_INIT_RC:-0}" != "0" ]]; then
      echo 'Error: Failed to get existing workspaces: Unauthorized' >&2
      exit "\$GCP_STUB_INIT_RC"
    fi
    # 実際の terraform init は進捗メッセージを標準出力に出す。呼び出し元が
    # "\$(...)" で戻り値を捕まえている場合、ここへ何も書かないと混入バグを
    # 見逃す（実機で実際に混入した）。
    [[ -n "\${GCP_STUB_INIT_NOISE:-}" ]] && echo "Initializing the backend..."
    exit 0
  fi
done
for a in "\$@"; do
  if [[ "\$a" == "list" ]]; then
    # GCP_STUB_STATE_LIST_AFTER を渡すと、2 回目以降の呼び出しはそちらを返す（人が作業した後の state）。
    # 1 回目を呼んだ印は GCP_STUB_STATE_SEEN のファイルで持つ。
    if [[ -n "\${GCP_STUB_STATE_LIST_AFTER:-}" ]]; then
      [[ -e "\${GCP_STUB_STATE_SEEN:?}" ]] && { cat "\$GCP_STUB_STATE_LIST_AFTER"; exit 0; }
      : > "\$GCP_STUB_STATE_SEEN"
    fi
    [[ -n "\${GCP_STUB_STATE_LIST:-}" ]] && { cat "\$GCP_STUB_STATE_LIST"; exit 0; }
    echo 'Error: Backend initialization required, please run "terraform init"' >&2
    exit 1
  fi
done
for a in "\$@"; do
  [[ "\$a" == "import" ]] && { echo "STUB-IMPORT \$*"; exit 0; }
done
# plan に渡された引数を記録する（-var-file が実際に届いているかの検査用）。
# stdout には出さない。他のテストが plan の出力を素通しで検査しているため、
# 常に何か書くと関係ない check の出力比較を壊す。
for a in "\$@"; do
  if [[ "\$a" == "plan" ]]; then
    [[ -n "\${GCP_STUB_PLAN_ARGS_FILE:-}" ]] && printf '%s\n' "\$*" > "\$GCP_STUB_PLAN_ARGS_FILE"
    break
  fi
done
exit 0
TFSTUB
  chmod +x "${STUB}/terraform"
}

# gcloud スタブ。引数に追加の case 節を渡せる（既定より先に評価される）。
write_gcloud_stub() {
  # _Default sink の既定は GCP test の実物と同じ形（gcloud logging sinks describe で取得）。
  # apply-kong はこの除外が無いと何も当てずに止まる。GCP_STUB_SINK_FILE で中身、GCP_STUB_SINK_RC で照会の失敗。
  cat > "${STUB}/sink-default.json" <<'SINKJSON'
{"exclusions":[{"description":"stub","filter":"log_id(\"kong-access\") OR (resource.type=\"k8s_container\" AND resource.labels.namespace_name=\"kong\" AND resource.labels.container_name=\"proxy\")","name":"my-infra-test-kong-proxy-from-default"}],"name":"_Default"}
SINKJSON
  cat > "${STUB}/gcloud" <<GSTUB
#!/bin/bash
case "\$1 \$2 \${3:-}" in
${1:-}
esac
case "\$1 \$2" in
  "config get-value")        echo "\${GCP_STUB_ACCOUNT:-nobody@example.com}" ;;
  "projects get-iam-policy") echo "roles/owner" ;;
  "services list")           cat "\$GCP_STUB_ENABLED_APIS" ;;
  "iam service-accounts")    echo "sa@example.iam.gserviceaccount.com" ;;
  "auth print-access-token") echo "ya29.stub" ;;
  # Vault unseal 鍵の primary 版の状態。MISSING で「鍵が無い」（describe 失敗）を再現する。
  "kms keys")
    if [[ "\${3:-}" == describe && "\$*" == *"primary.state"* ]]; then
      case "\${GCP_STUB_KMS_PRIMARY_STATE:-ENABLED}" in
        MISSING) echo "ERROR: (gcloud.kms.keys.describe) NOT_FOUND: CryptoKey projects/p/locations/r/keyRings/k/cryptoKeys/x not found." >&2; exit 1 ;;
        DENIED)  echo "ERROR: (gcloud.kms.keys.describe) PERMISSION_DENIED: Permission denied." >&2; exit 1 ;;
        EMPTY)   echo ""; exit 0 ;;
      esac
      echo "\${GCP_STUB_KMS_PRIMARY_STATE:-ENABLED}"
    fi
    exit 0 ;;
  # Cloud DNS のゾーン。無いときは NOT_FOUND ではなく HTTPError 404、権限が無ければ PERMISSION_DENIED（実測）。
  "dns managed-zones")
    if [[ "\${3:-}" == describe ]]; then
      case "\${GCP_STUB_DNS_ZONE-}" in
        MISSING) echo "ERROR: (gcloud.dns.managed-zones.describe) HTTPError 404: The 'parameters.managedZone' resource named 'zone' does not exist." >&2; exit 1 ;;
        DENIED)  echo "ERROR: (gcloud.dns.managed-zones.describe) PERMISSION_DENIED: Permission denied on resource project p." >&2; exit 1 ;;
      esac
    fi
    exit 0 ;;
  # カスタムロールの value(deleted)。生きていれば空、削除済みは True（実測。どちらも rc 0）。
  "iam roles")
    if [[ "\${3:-}" == describe && "\$*" == *"value(deleted)"* ]]; then
      case "\${GCP_STUB_ROLE_DELETED-}" in
        MISSING) echo "ERROR: (gcloud.iam.roles.describe) NOT_FOUND: The role named projects/p/roles/x was not found." >&2; exit 1 ;;
        DENIED)  echo "ERROR: (gcloud.iam.roles.describe) PERMISSION_DENIED: Permission denied." >&2; exit 1 ;;
      esac
      echo "\${GCP_STUB_ROLE_DELETED-}"
    fi
    exit 0 ;;
  # Vault の PVC の PD（init-vault が前の環境の Recovery Key を見分ける基準）。実物の形（実測）:
  # creationTimestamp は現地オフセット付き、description は GKE の PD CSI が付ける JSON。
  # GCP_STUB_VAULT_DISK: one（既定）/ none（② の前）/ two（今のクラスタに同じ PVC の PD が 2 つ）/
  # orphan（前の環境の孤児だけ）/ orphan_plus（孤児と今の PD）/ denied。
  # 既定にも、別 namespace の同名 PVC（おとり）と前の環境の孤児を混ぜる（照合を外すと数が変わって落ちる）。
  "compute disks")
    vd='{\"kubernetes.io/created-for/pvc/name\":\"data-vault-0\",\"kubernetes.io/created-for/pvc/namespace\":\"vault\"}'
    kc='{\"kubernetes.io/created-for/pvc/name\":\"kubecost-local-store\",\"kubernetes.io/created-for/pvc/namespace\":\"kubecost\"}'
    other='{\"kubernetes.io/created-for/pvc/name\":\"data-vault-0\",\"kubernetes.io/created-for/pvc/namespace\":\"other\"}'
    cur='{"name":"pvc-cur","zone":"https://x/zones/asia-northeast1-b","creationTimestamp":"2026-10-09T02:31:39.657-07:00","description":"'"\$vd"'"}'
    cur2='{"name":"pvc-cur2","zone":"https://x/zones/asia-northeast1-a","creationTimestamp":"2026-10-11T02:31:39.657-07:00","description":"'"\$vd"'"}'
    orphan='{"name":"pvc-old","zone":"https://x/zones/asia-northeast1-b","creationTimestamp":"2026-09-01T00:00:00.000-07:00","description":"'"\$vd"'"}'
    decoy='{"name":"pvc-other","zone":"https://x/zones/asia-northeast1-b","creationTimestamp":"2026-10-12T02:00:00.000-07:00","description":"'"\$other"'"}'
    kube='{"name":"pvc-kc","zone":"https://x/zones/asia-northeast1-b","creationTimestamp":"2026-10-09T02:35:30.262-07:00","description":"'"\$kc"'"}'
    node='{"name":"gke-node","zone":"https://x/zones/asia-northeast1-b","creationTimestamp":"2026-10-09T02:10:56.986-07:00"}'
    case "\${GCP_STUB_VAULT_DISK:-one}" in
      one)         echo "[\$cur,\$kube,\$decoy,\$orphan,\$node]" ;;
      none)        echo "[\$kube,\$node]" ;;
      two)         echo "[\$cur,\$cur2,\$kube]" ;;
      orphan)      echo "[\$orphan,\$kube]" ;;
      orphan_plus) echo "[\$orphan,\$cur]" ;;
      denied)      echo "ERROR: (gcloud.compute.disks.list) PERMISSION_DENIED: Permission denied." >&2; exit 1 ;;
    esac
    exit 0 ;;
  # クラスタの作成時刻（これより前の Vault の PD は前の環境の孤児として除く）。get-credentials は何もしない。
  "container clusters")
    if [[ "\${3:-}" == describe && "\$*" == *"createTime"* ]]; then
      echo "\${GCP_STUB_CLUSTER_CREATED:-2026-10-09T09:08:54Z}"
    fi
    exit 0 ;;
  "secrets describe")        exit 1 ;;
  # Secret コンテナの一覧。GCP_STUB_SECRETS_LIST_RC で「読めない」（認証切れ）を再現する。
  # GCP_STUB_SECRETS_DIR を指すと、そのディレクトリの置き場をコンテナとして返す
  # （<id> = 有効な version がある / <id>.container = コンテナだけで有効な version が無い。
  # --filter は無視して全部返す。呼び出し側が名前を完全一致で見ることもこれで確かめる）。
  # 返す形は実物の value(name) / value(name.basename) と同じ名前だけ（実測）。
  # projects/<番号>/secrets/<名前> の形を返すと、実物で全置き場が「未登録」になる判定を通してしまう。
  "secrets list")
    if [[ "\${GCP_STUB_SECRETS_LIST_RC:-0}" != "0" ]]; then
      echo "ERROR: (gcloud.secrets.list) There was a problem refreshing your current auth tokens" >&2
      exit "\$GCP_STUB_SECRETS_LIST_RC"
    fi
    if [[ -n "\${GCP_STUB_SECRETS_DIR:-}" ]]; then
      for f in "\$GCP_STUB_SECRETS_DIR"/*; do
        n="\$(basename "\$f")"
        [[ -f "\$f" && "\$n" != *.value && "\$n" != *.log ]] && echo "\${n%.container}"
      done
      echo "\${n:-x}-other"
    fi
    exit 0 ;;
  # Secret の version。GCP_STUB_SECRETS_DIR を指すと、置き場ごとの状態をそのディレクトリに持つ
  # （<id> ファイルがあれば有効な version がある。中身がその書き込み時刻。add が書く）。
  # コンテナが無い置き場の versions list は NOT_FOUND・終了コード 1（実測。secrets list の末尾に足す
  # <名前>-other もここ。部分一致で「在る」と見ると、ここで読めない扱いになる）。
  # <id>.container は version が全部 disabled の置き場（中身はその version の書き込み時刻）。
  # --filter="state=ENABLED" があれば空で終了コード 0（標準エラーに filter の WARNING。実測）。
  # filter が無ければ disabled の version も返す（value(name) は番号だけ。実測）。
  # Terraform が作った直後の version 0 件のコンテナは filter の有無によらず空だが、ここでは表さない
  # （filter を外す退行を見られるのは「全部 disabled」の側だけ）。
  # 有効と disabled が混在する置き場（最新が disabled）も表さない。filter を外す退行は「全部 disabled」で落とす。
  # 未指定なら version は無い（createTime を読む list だけは既定の時刻を返す）。
  # createTime の出し方は実物と同じにする（実測）: value(createTime) は表示で
  # オフセットと小数を落とす（T02:15:53）。date(tz=UTC,format=...%Ez) なら T02:15:53Z。
  "secrets versions")
    ct() {
      case "\$*" in
        *"value(createTime.date(tz=UTC"*) sed -E 's/\.[0-9]+Z\$/Z/' ;;
        *"value(createTime)"*) sed -E 's/(\.[0-9]+)?Z\$//' ;;
        *) cat ;;
      esac
    }
    if [[ -n "\${GCP_STUB_SECRETS_DIR:-}" ]]; then
      case "\${3:-}" in
        add)
          cat > "\$GCP_STUB_SECRETS_DIR/\$4.value"
          printf '%s\n' "\$*" >> "\$GCP_STUB_SECRETS_DIR/add.log"
          if [[ "\${GCP_STUB_ADD_RC:-0}" != "0" ]]; then echo "add failed" >&2; exit "\$GCP_STUB_ADD_RC"; fi
          rm -f "\$GCP_STUB_SECRETS_DIR/\$4.container"
          printf '%s' "\${GCP_STUB_ADD_CREATED:-2026-10-02T00:00:00.000000Z}" > "\$GCP_STUB_SECRETS_DIR/\$4"
          exit 0 ;;
        list)
          if [[ -e "\$GCP_STUB_SECRETS_DIR/\$4" ]]; then
            if [[ "\$*" == *"value(createTime"* ]]; then { cat "\$GCP_STUB_SECRETS_DIR/\$4"; echo; } | ct "\$@"
            else echo "1"; fi
          elif [[ -e "\$GCP_STUB_SECRETS_DIR/\$4.container" ]]; then
            if [[ "\$*" == *"state=ENABLED"* ]]; then
              echo "WARNING: The following filter keys were not present in any resource : state" >&2
            elif [[ "\$*" == *"value(createTime"* ]]; then { cat "\$GCP_STUB_SECRETS_DIR/\$4.container"; echo; } | ct "\$@"
            else echo "1"; fi
          else
            echo "ERROR: (gcloud.secrets.versions.list) NOT_FOUND: Secret [projects/1/secrets/\$4] not found. This command is authenticated as stub@example.com which is the active account specified by the [core/account] property." >&2
            exit 1
          fi
          exit 0 ;;
      esac
    elif [[ "\${3:-}" == "list" && "\$*" == *"value(createTime"* ]]; then
      echo "\${GCP_STUB_SECRET_WRITTEN:-2026-08-21T03:00:00.000000Z}" | ct "\$@"; exit 0
    fi ;;
  # Runner VM。GCP_STUB_VM_RC で「無い・読めない」、GCP_STUB_VM_STATUS で状態を差し替える。
  # 作成時刻と最終起動時刻は GCP_STUB_VM_CREATED / GCP_STUB_VM_LAST_START（GCE の形式: オフセット付き）。
  "compute instances")
    if [[ "\${3:-}" == "describe" ]]; then
      if [[ "\${GCP_STUB_VM_RC:-0}" != "0" ]]; then
        echo "ERROR: (gcloud.compute.instances.describe) The resource was not found" >&2
        exit "\$GCP_STUB_VM_RC"
      fi
      printf '%s\t%s\t%s\n' "\${GCP_STUB_VM_STATUS:-RUNNING}" \
        "\${GCP_STUB_VM_CREATED:-2026-09-30T17:00:00.000-07:00}" \
        "\${GCP_STUB_VM_LAST_START:-2026-10-02T09:00:00.000+09:00}"
      exit 0
    fi ;;
  "compute forwarding-rules") echo "\${GCP_STUB_BACKEND_SERVICE:-}"; exit "\${GCP_STUB_FR_RC:-0}" ;;
  "logging sinks")
    [[ "\${GCP_STUB_SINK_RC:-0}" == "0" ]] || { echo "ERROR: (gcloud.logging.sinks.describe) PERMISSION_DENIED" >&2; exit "\$GCP_STUB_SINK_RC"; }
    cat "\${GCP_STUB_SINK_FILE:-${STUB}/sink-default.json}"; exit 0 ;;
  *) : ;;
esac
exit 0
GSTUB
  chmod +x "${STUB}/gcloud"
}

# kubectl スタブ。実クラスターは使わない。応答は K_* 環境変数で差し替える。
#
# 実 kubectl と同じく「リソース名とラベルセレクタの同時指定」を実行前に拒否する。
# ここを再現しないと、`kubectl get node <名前> -l <セレクタ>` という常に失敗する
# 書き方（判定が永久に偽になる）をスタブが通してしまい、テストが何も見なくなる。
cat > "${STUB}/kubectl" <<'KSTUB'
#!/bin/bash
args=("$@")

if [[ "${args[0]:-}" == "get" ]]; then
  positional=(); has_selector=0; skip=0
  for (( i = 1; i < ${#args[@]}; i++ )); do
    a="${args[i]}"
    if (( skip )); then skip=0; continue; fi
    case "$a" in
      -l) has_selector=1; skip=1 ;;
      -n|-o|--field-selector|--sort-by|--context) skip=1 ;;
      --selector=*) has_selector=1 ;;
      -*) ;;
      *) positional+=("$a") ;;
    esac
  done
  if (( has_selector )) && (( ${#positional[@]} >= 2 )); then
    echo "error: name cannot be provided when a selector is specified" >&2
    exit 1
  fi
fi

all="$*"
# 呼ばれた順を見る検査用（put-kubecost-alerts の再起動）。
[[ -n "${K_CALL_LOG-}" ]] && printf '%s\n' "$all" >> "$K_CALL_LOG"
: "${K_INGRESS_SVC_RC:=0}"
case "$all" in
  # alert-configs の有無。K_ALERTCM=missing で NotFound、=error で認証切れ相当。
  *"get configmap alert-configs"*)
    case "${K_ALERTCM-present}" in
      missing) echo 'Error from server (NotFound): configmaps "alert-configs" not found' >&2; exit 1 ;;
      error)   echo 'error: You must be logged in to the server (Unauthorized)' >&2; exit 1 ;;
      *)       echo 'configmap/alert-configs' ;;
    esac ;;
  *"config current-context"*) printf '%s\n' "${K_CONTEXT-gke_stub_ctx}"; exit "${K_CONTEXT_RC:-0}" ;;
  # 作り直し後の Pod。既定は UID が変わって Ready。
  *"get pod kubecost-aggregator-0"*"Ready"*)
    printf '%s' "${K_AGG_NEW_POD-uid-new True}" ;;
  *"get pod kubecost-aggregator-0"*)
    printf '%s' "${K_AGG_OLD_UID-uid-old}"; exit "${K_AGG_GET_POD_RC:-0}" ;;
  *"delete pod kubecost-aggregator-0"*) exit "${K_AGG_DELETE_RC:-0}" ;;
  # K_AGG_LOGS_FOUND_AT=N で N 回目の取得から読み込みのログを返す（Ready とログの順の入れ替わり）。
  *"logs pod/kubecost-aggregator-0"*)
    n=1
    if [[ -n "${K_AGG_LOGS_COUNT-}" ]]; then
      n=$(( $(cat "$K_AGG_LOGS_COUNT" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$K_AGG_LOGS_COUNT"
    fi
    if (( n >= ${K_AGG_LOGS_FOUND_AT:-1} )); then
      printf '%s\n' "${K_AGG_LOGS-INF Found configmap alert-configs, watching...}"
    else
      printf '%s\n' 'INF No alert-configs configmap found at install time'
    fi
    exit "${K_AGG_LOGS_RC:-0}" ;;
  *"get crd gatewayconfigurations"*) exit "${K_CRD_GATEWAYCONFIG_RC:-0}" ;;
  *"get crd gateways"*)              exit "${K_CRD_GATEWAY_RC:-0}" ;;
  *"get namespace kong"*)            exit "${K_NS_RC:-0}" ;;
  *"get konnectapiauthconfiguration"*)
                                     printf '%s' "${K_APIAUTH_CONDITION-True}" ;;
  # Control Plane の Programmed の message と、作成要求の名前（control_plane_diagnosis）。下の汎用の腕より先に置く。
  *"get konnectgatewaycontrolplane"*"Programmed"*"message"*) printf '%s' "${K_CP_MESSAGE-}" ;;
  *"get konnectgatewaycontrolplane"*"createControlPlaneRequest.name"*) printf '%s' "${K_CP_NAME-}" ;;
  *"get konnectgatewaycontrolplane"*)
                                     printf '%s' "${K_CONTROLPLANE_CONDITION-True}" ;;
  *"get gateway kong"*)              printf '%s' "${K_GATEWAY_CONDITION-True}" ;;
  *"get pods -n kong"*"gateway.networking.k8s.io/gateway-name=kong"*"metadata.name"*)
                                     printf '%s' "${K_POD_NAME-kong-dataplane-abc}" ;;
  # 突き合わせ表に貼る digest。取得失敗を空の digest と区別できることを見るため rc も差し替える。
  *"gateway.networking.k8s.io/gateway-name=kong"*"imageID"*)
                                     printf '%s' "${K_DIGEST-kong/kong-gateway@sha256:abc}"
                                     exit "${K_DIGEST_RC:-0}" ;;
  *"get pod "*"containerStatuses[*].ready"*)
    # ロールアウト中は「Ready な Pod と Ready でない Pod が同時にある」。
    # K_POD_NOTREADY に名前を渡すと、その Pod だけ Ready でなくなる。
    if [[ -n "${K_POD_NOTREADY-}" && "${positional[1]-}" == "${K_POD_NOTREADY}" ]]; then
      printf 'false'
    else
      printf '%s' "${K_POD_READY-true}"
    fi ;;
  *"get pod "*"status.phase"*)       printf '%s' "${K_POD_PHASE-Running}" ;;
  *"get pod "*"spec.nodeName"*)      printf '%s' "${K_POD_NODE-gke-app-1}" ;;
  *"get nodes -l node-role=app"*)    printf '%s\n' "${K_APP_NODES-node/gke-app-1}" ;;
  # セレクタ診断は件数を数えるだけなので -o name のほうを先に受ける。
  # gateway-name を含むセレクタと含まないセレクタで別々の応答を返せるようにする。
  *"get svc -n kong"*"-o name"*)
    (( K_INGRESS_SVC_RC )) && exit "$K_INGRESS_SVC_RC"
    if [[ "$all" == *"gateway.networking.k8s.io/gateway-name"* ]]; then
      printf '%s' "${K_INGRESS_SVC-service/kong-ingress}"
    else
      printf '%s' "${K_INGRESS_SVC_FALLBACK-service/kong-ingress}"
    fi ;;
  *"get svc -n kong"*)               printf '%s' "${K_INGRESS_IP-34.0.0.1}" ;;
  # 取得失敗（認証切れなど）を「Warning 0 件」と区別できることを見るため rc を差し替える。
  *"get events -n kong"*)            printf '%s' "${K_EVENTS-}"; exit "${K_EVENTS_RC:-0}" ;;
  # 既定は「存在する」（Konnect 接続済みが正の状態）。取得失敗や「無し」は
  # K_KONNECTEXTENSION_RC / K_KONNECTEXTENSION='' で区別して作れるようにする。
  *"get konnectextension"*)          printf '%s' "${K_KONNECTEXTENSION-konnect-config   True    5s}"
                                     exit "${K_KONNECTEXTENSION_RC:-0}" ;;
  # API 層の WAF の存在確認。既定は名前と同じ plugin を返す。K_KCP_TYPE で別の plugin、
  # K_KCP_RC で取得失敗（認証切れ相当）を作る。
  *"get kongclusterplugin "*)        printf '%s' "${K_KCP_TYPE-${positional[1]-}}"
                                     exit "${K_KCP_RC:-0}" ;;
  # API 層の WAF を当てた後に Kong が設定を拒否し続けていないか（KIC のメトリクスの失敗 push 数と
  # Konnect への同期）。既定は何回目でも同じ値（増えない・Konnect への送信も無い）。
  # K_PUSHFAIL_COUNT にファイルを渡すと呼ばれた回数を数える: 1 回目は Konnect の前、2・3 回目は
  # db-less の前後（3 回目から K_PUSHFAIL_2）、K_LATE_FROM（既定 4）回目以降が Konnect の後
  # （K_DECK_*_2 があればその値）。K_METRICS_RC で取得失敗、K_METRICS_BODY で別物の本文
  # （カウンタの宣言が無い。K_METRICS_BODY_FROM〜K_METRICS_BODY_TO 回目）、K_NO_KONNECT で Konnect の記録が無い本文を作る。
  # Konnect への送信が無く拒否が残るとき、backoff 中かを kong-operator のログで見る。K_LOGS で本文、K_LOGS_RC で取得失敗。
  *"logs deploy/kong-operator-kong-operator-controller-manager --since="*)
                                     printf '%s\n' "${K_LOGS-}"
                                     exit "${K_LOGS_RC:-0}" ;;
  *"proxy/metrics"*)
    n=1
    if [[ -n "${K_PUSHFAIL_COUNT-}" ]]; then
      n=$(( $(cat "$K_PUSHFAIL_COUNT" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$K_PUSHFAIL_COUNT"
    fi
    v="${K_PUSHFAIL_1-3}"
    (( n >= 3 )) && v="${K_PUSHFAIL_2-$v}"
    late() { if (( n >= ${K_LATE_FROM:-4} )) && [[ -n "$2" ]]; then echo "$2"; else echo "$1"; fi; }
    kcp=https://us.kic.api.konghq.com/kic/api/control-planes/cp
    if [[ -n "${K_METRICS_BODY+x}" ]] && (( n >= ${K_METRICS_BODY_FROM:-1} && n <= ${K_METRICS_BODY_TO:-999} )); then
      printf '%s\n' "$K_METRICS_BODY"
    else
      printf '%s\n' '# TYPE ingress_controller_configuration_push_count counter' \
        'ingress_controller_configuration_push_count{dataplane="https://10.0.0.1:8444",protocol="db-less",success="true"} 8' \
        "ingress_controller_configuration_push_count{dataplane=\"https://10.0.0.1:8444\",failure_reason=\"other\",protocol=\"db-less\",success=\"false\"} ${v}" \
        'ingress_controller_configuration_push_broken_resource_count{dataplane="https://10.0.0.1:8444",instance_id="i"} 4'
      [[ -n "${K_NO_KONNECT-}" ]] || printf '%s\n' \
        "ingress_controller_configuration_push_count{dataplane=\"${kcp}\",failure_reason=\"\",protocol=\"deck\",success=\"true\"} $(late 3 "${K_DECK_OK_2-}")" \
        "ingress_controller_configuration_push_count{dataplane=\"${kcp}\",failure_reason=\"other\",protocol=\"deck\",success=\"false\"} $(late 2 "${K_DECK_REJ_2-}")" \
        "ingress_controller_configuration_push_count{dataplane=\"${kcp}\",failure_reason=\"network\",protocol=\"deck\",success=\"false\"} $(late 5 "${K_DECK_NET_2-}")" \
        "ingress_controller_configuration_push_broken_resource_count{dataplane=\"${kcp}\",instance_id=\"i\"} ${K_BROKEN:-0}"
    fi
    exit "${K_METRICS_RC:-0}" ;;
  # 破棄コマンドの判定は描画結果を見る。描画失敗と空の描画も rc / 値で作れるようにする。
  *"kustomize"*)                     printf '%s' "${K_KUSTOMIZE_RENDERED-kind: Gateway}"
                                     exit "${K_KUSTOMIZE_RC:-0}" ;;
  *) : ;;
esac
exit 0
KSTUB
chmod +x "${STUB}/kubectl"

# get-credentials が書く kubeconfig が exec credential として参照する。
# 存在しないと以後の kubectl が全部認証エラーになるため apply-kong が先に確認する。
printf '#!/bin/bash\nexit 0\n' > "${STUB}/gke-gcloud-auth-plugin"
chmod +x "${STUB}/gke-gcloud-auth-plugin"

# curl スタブ。パイプラインスケジュール（enable-schedules）と GCP の署名 API の応答を返す。
# Runner の作成・検査は curl を使わず python3 の urllib で偽の GitLab（fake-gitlab.py）を叩くので、
# ここに Runner の応答は無い。curl が Runner のために呼ばれたら、下の * で記録して落とす。
cat > "${STUB}/curl" <<'CSTUB'
#!/bin/bash
url="${*: -1}"
case "$url" in
  # パイプラインスケジュール（enable-schedules）は状態を持つ偽物に渡す。
  */pipeline_schedules*)        exec python3 "$(dirname "$0")/fake-schedules.py" "$@" ;;
  */runners*)
    echo "curl が Runner のために呼ばれた: $url" >> "${GCP_STUB_CURL_LOG:-/dev/null}"
    exit 99 ;;
  # パイプラインのジョブ一覧（apply-kubernetes-ci）。GCP_STUB_PIPELINE_DIR/jobs-<id>-<page>.json、
  # 無ければ jobs-<page>.json を返し、どちらも無いページは空配列。ディレクトリが無ければ curl -f の失敗（22）にする。
  */pipelines/*/jobs*)
    [[ -d "${GCP_STUB_PIPELINE_DIR:-}" ]] || exit 22
    page="$(sed -nE 's/.*[?&]page=([0-9]+).*/\1/p' <<<"$url")"
    pid="$(sed -nE 's#.*/pipelines/([0-9]+)/jobs.*#\1#p' <<<"$url")"
    if [[ -f "${GCP_STUB_PIPELINE_DIR}/jobs-${pid}-${page}.json" ]]; then
      cat "${GCP_STUB_PIPELINE_DIR}/jobs-${pid}-${page}.json"
    elif [[ -f "${GCP_STUB_PIPELINE_DIR}/jobs-${page}.json" ]]; then
      cat "${GCP_STUB_PIPELINE_DIR}/jobs-${page}.json"
    else
      echo '[]'
    fi ;;
  # main のファイル（analytics_enabled と apply-kubernetes-ci が tfvars を読む）。GCP_STUB_MAIN_ROOT を main の checkout に見立てる。
  # 実物（gitlab.com で確認）: パスは %2F で 1 部品に符号化し、本文は git show origin/main:<path> と
  # バイト単位で同じ（末尾の改行も残る）。ファイルが無ければ 404 なので curl -f は 22 で落ちる。
  */repository/files/*/raw\?ref=main)
    path="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.unquote(sys.argv[1]))' \
      "$(sed -nE 's#.*/repository/files/([^/]+)/raw.*#\1#p' <<<"$url")")"
    [[ -n "${GCP_STUB_MAIN_ROOT:-}" && -f "${GCP_STUB_MAIN_ROOT}/${path}" ]] || exit 22
    cat "${GCP_STUB_MAIN_ROOT}/${path}" ;;
  */repository/branches/main)
    [[ -f "${GCP_STUB_PIPELINE_DIR:-}/branch.json" ]] || exit 22
    cat "${GCP_STUB_PIPELINE_DIR}/branch.json" ;;
  */pipelines/*)
    [[ -f "${GCP_STUB_PIPELINE_DIR:-}/pipeline.json" ]] || exit 22
    cat "${GCP_STUB_PIPELINE_DIR}/pipeline.json" ;;
  # CI 経路の2段。gcloud を通らずに impersonate するため、STS のトークン交換と
  # IAM Credentials の generateAccessToken をこの順で踏む。
  *"sts.googleapis.com/v1/token")
    echo '{"access_token":"STUB.STS.TOKEN"}'
    ;;
  *:generateAccessToken)
    echo '{"accessToken":"STUB.IMPERSONATED.TOKEN"}'
    ;;
  *:signJwt)
    # 署名要求のボディを退避する。JWT の claim（exp / sub / aud）は Vault 側の
    # 受理条件そのものなので、レスポンスだけ見ても検査にならない。
    if [[ -n "${GCP_STUB_SIGNJWT_CAPTURE:-}" ]]; then
      body=""; take=0
      for a in "$@"; do
        if (( take )); then body="$a"; take=0; fi
        [[ "$a" == "-d" ]] && take=1
      done
      printf '%s' "$body" > "$GCP_STUB_SIGNJWT_CAPTURE"
    fi
    echo '{"signedJwt":"STUB.SIGNED.JWT"}'
    ;;
  *) : ;;
esac
exit 0
CSTUB
chmod +x "${STUB}/curl"

# GitLab のパイプラインスケジュール API の偽物。状態を GCP_STUB_SCHED_DIR/schedules.json に持ち、
# 書き込みを calls.log に残す。fail に書いた名前（list / var:CLOUD 等）の呼び出しは curl -f の失敗（22）にする。
# ignore_activate があると PUT を受け取っても有効にしない（読み直しの検査用）。
cat > "${STUB}/fake-schedules.py" <<'FSTUB'
import json, os, re, sys
d = os.environ.get("GCP_STUB_SCHED_DIR")
if not d:
    sys.exit(22)
args, method, body = sys.argv[1:], "GET", None
for i, a in enumerate(args):
    if a == "-X": method = args[i + 1]
    if a == "--data": body = args[i + 1]
url = args[-1]
path = os.path.join(d, "schedules.json")
items = json.load(open(path)) if os.path.exists(path) else []
fail = open(os.path.join(d, "fail")).read().split() if os.path.exists(os.path.join(d, "fail")) else []
# fail-after-writes は、書き込みが 1 件でもあった後にだけ効く（読み直しの失敗を作る）。
if os.path.exists(os.path.join(d, "fail-after-writes")) and os.path.exists(os.path.join(d, "calls.log")):
    fail += open(os.path.join(d, "fail-after-writes")).read().split()
def log(line):
    with open(os.path.join(d, "calls.log"), "a") as f: f.write(line + "\n")
def save(): json.dump(items, open(path, "w"))
def find(i): return next(s for s in items if s["id"] == int(i))
m_one = re.search(r"/pipeline_schedules/(\d+)$", url)
m_var = re.search(r"/pipeline_schedules/(\d+)/variables$", url)
if method == "GET" and "/pipeline_schedules?" in url:
    if "list" in fail: sys.exit(22)
    print(json.dumps([{k: v for k, v in s.items() if k != "variables"} for s in items]))
elif method == "GET" and m_one:
    print(json.dumps(find(m_one.group(1))))
elif method == "POST" and url.endswith("/pipeline_schedules"):
    b = json.loads(body); b["id"] = max([s["id"] for s in items] + [9000]) + 1; b["variables"] = []
    b["owner"] = {"username": "pat-owner", "state": "active"}
    items.append(b); save(); log("POST schedule cron=%s active=%s" % (b["cron"], b["active"]))
    print(json.dumps(b))
elif method == "POST" and m_var:
    b = json.loads(body)
    if "var:" + b["key"] in fail: sys.exit(22)
    find(m_var.group(1))["variables"].append(b); save()
    log("POST var %s %s=%s" % (m_var.group(1), b["key"], b["value"])); print(json.dumps(b))
elif method == "PUT" and m_one:
    s = find(m_one.group(1)); log("PUT %s %s" % (m_one.group(1), body))
    if not os.path.exists(os.path.join(d, "ignore_activate")):
        s.update(json.loads(body)); save()
    print(json.dumps(s))
else:
    sys.exit(22)
FSTUB

# dig スタブ。+norec 無しは公開リゾルバへの NS の問い合わせ（親ゾーン探し）、+norec は親ゾーンの
# ネームサーバーへの委任の問い合わせ。実機と同じく、応答の先頭に rcode のヘッダー行を付ける。
# 応答は D_* 環境変数で差し替える。
#   D_PARENT_ZONE                   NS を持つ名前（既定は example.com。それ以外の名前は NOERROR で空）
#   D_PARENT_RC / D_PARENT          親の NS（既定は 2 台）
#   D_PARENT_STATUS                 親探しの問い合わせの rcode（SERVFAIL 等。rc は 0 のまま）
#   D_DELEG                         委任の応答のファイル（既定は未委任＝親の SOA だけ）
#   D_DELEG_FAIL_AT                 この宛先（@ の後ろ）だけ応答しない（rc=9）
#   D_DELEG_RC                      全宛先で応答しない
#   D_DELEG_REFUSED_AT              この宛先だけ REFUSED を返す（rc は 0 のまま）
#   D_DELEG_STATUS                  全宛先でこの rcode を返す（rc は 0 のまま）
cat > "${STUB}/dig" <<'DSTUB'
#!/bin/bash
server=""; mode=parent; name=""; prev=""
for a in "$@"; do
  case "$a" in
    @*)      server="${a#@}" ;;
    +norec)  mode=deleg ;;
  esac
  [[ "$prev" == NS ]] && name="$a"
  prev="$a"
done
header() { printf ';; ->>HEADER<<- opcode: QUERY, status: %s, id: 1\n' "$1"; }
if [[ "$mode" == parent ]]; then
  if [[ "${D_PARENT_RC:-0}" != "0" ]]; then echo ";; connection timed out; no servers could be reached"; exit "$D_PARENT_RC"; fi
  if [[ -n "${D_PARENT_STATUS:-}" ]]; then header "$D_PARENT_STATUS"; exit 0; fi
  header NOERROR
  zone="${D_PARENT_ZONE:-example.com}"
  if [[ "$name" == "$zone" ]]; then
    while IFS= read -r ns; do
      [[ -n "$ns" ]] && printf '%s.\t172800\tIN\tNS\t%s\n' "$zone" "$ns"
    done <<<"${D_PARENT-ns-1.awsdns-01.org.
ns-2.awsdns-02.net.}"
  fi
  exit 0
fi
if [[ "${D_DELEG_RC:-0}" != "0" || "$server" == "${D_DELEG_FAIL_AT:-}" ]]; then
  echo ";; communications error to ${server}#53: timed out"; exit 9
fi
if [[ -n "${D_DELEG_STATUS:-}" ]]; then header "$D_DELEG_STATUS"; exit 0; fi
if [[ "$server" == "${D_DELEG_REFUSED_AT:-}" ]]; then header REFUSED; exit 0; fi
header NOERROR
if [[ -n "${D_DELEG:-}" ]]; then cat "$D_DELEG"; else
  echo "example.com.		900	IN	SOA	ns-1.awsdns-01.org. awsdns-hostmaster.amazon.com. 1 7200 900 1209600 86400"
fi
exit 0
DSTUB
chmod +x "${STUB}/dig"

write_terraform_stub
write_gcloud_stub

mkdir -p "${FAKE_HOME}/.config/gcloud" "${BAD_HOME}/.config/gcloud"
printf '{"quota_project_id":"my-infra-test"}\n' \
  > "${FAKE_HOME}/.config/gcloud/application_default_credentials.json"
printf '{"quota_project_id":"someones-personal-project"}\n' \
  > "${BAD_HOME}/.config/gcloud/application_default_credentials.json"

PATH_WITH_STUBS="${STUB}:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# lib を source して関数を1つ呼ぶドライバ。ステップ全体ではなく関数単位で検査する。
cat > "$DRIVER" <<'DRV'
#!/bin/bash
set -uo pipefail
REPO_ROOT="$1"; step="$2"; shift 2
DRY_RUN="${DRY_RUN:-0}"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/setup-gcp-test/lib/common.sh"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/setup-gcp-test/lib/config.sh"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/gitlab-runner.sh"
if [[ -n "$step" ]]; then
  # shellcheck source=/dev/null
  source "${REPO_ROOT}/scripts/setup-gcp-test/${step}.sh"
fi

# config.sh は TF_GLOBAL_DIR を無条件代入するため env では上書きできない。
# 壊した root を渡してステップ全体を流すための seam。本体には無い。
[[ -n "${SPEC_TF_GLOBAL_DIR:-}" ]] && TF_GLOBAL_DIR="$SPEC_TF_GLOBAL_DIR"

# ドライバは関数を1つ呼ぶだけなので、「env を張ってから値を見る」ような合成は
# ここに置く。bash -c に渡すと lib を source していない別のシェルになり、
# 関数が見つからないまま 127 で落ちる（テストしているつもりで何も見ていない）。
show_lock_address() { tf_http_env "$1"; printf '%s\n' "$TF_HTTP_LOCK_ADDRESS"; }

# 真偽だけを返す判定関数は何も出力しない。check は出力の検査を必須にしている
# （空の正規表現は何にでもマッチし、rc しか見ないテストになるため）ので、
# 真偽を文字列にして印字する。
verdict() { if "$@"; then echo "TRUE"; else echo "FALSE"; fi; }
# 成功して何かを出したら OK。失敗したら出力をそのまま見せて非 0（読めなかった理由を check の表示に残す）。
# オーケストレータは step_main を set -e で動かす。ドライバは -e を持たないので、-e 下の挙動はここで見る。
with_errexit() { ( set -e; "$@" ); }
verdict_ok() { local out; out="$("$@" 2>&1)" || { printf '%s\n' "$out"; return 1; }; [[ -n "$out" ]] && echo OK; }

# 大きな JSON は引数で渡せない（exec の上限に当たる）ので、ファイルから読んで関数に渡す。
plan_schedules_from_file() { plan_schedules "$(cat "$1")" "$2"; }

# config.sh の値をそのまま出す。未定義なら空ではなく 127 相当で落としたいので
# ${!1} ではなく存在確認を挟む（空一致で照合が成立するのを防ぐ）。
show_config_value() {
  [[ -n "${!1+set}" ]] || { echo "config.sh に $1 がありません" >&2; return 1; }
  printf '%s\n' "${!1}"
}

# apply-kubernetes-ci の step_main と同じ組み立て（全ページ取得 → 状態の抽出）。
# 第 3 引数は「この時刻以降に終わったこと」（epoch 秒）。
job_status_in_pipeline() {
  local jobs
  jobs="$(pipeline_jobs "$1")" || return 1
  pipeline_job_status "$2" ${3:+"$3"} <<<"$jobs"
}

# パイプラインの JSON をファイルから渡す。問題が無ければ OK（check は空の出力を検査できない）。
pipeline_problem_from_file() {
  local out
  out="$(pipeline_problem "$2" "$3" < "$1")" || { printf '%s\n' "$out"; return 1; }
  echo OK
}

# 人が Enter を押した後まで step_main を流す。run_step と同じ set -euo pipefail のサブシェルで動かし、
# ask の答えを SPEC_ANSWERS（1 行 1 回答）から順に読む。本体の ask は /dev/tty を要求するので、
# 差し替えはここ（テスト側）だけに置く。答えが尽きたら失敗する（y/N の繰り返しで止まらなくならない）。
# 問いは stderr に出す（本体は /dev/tty に出すので、出さないと「何を聞いたか」を検査できない）。
step_main_answering() {
  (
    set -euo pipefail
    exec 7<"$SPEC_ANSWERS"
    ask() {
      local r
      printf 'spec-ask: %s\n' "$1" >&2
      IFS= read -r r <&7 || { echo "spec: 答えが尽きました" >&2; return 1; }
      printf '%s' "$r"
    }
    step_main
  )
}

# 欠けを 1 行ずつ出す。欠けが無いときは NONE（check は空の出力を検査できない）。
# 第 2 引数の tfvars を省くと、k8s root の実物の tfvars を読む。
missing_addresses_in_file() {
  local out tfvars="${2:-}"
  if [[ -z "$tfvars" ]]; then tfvars="$(gcp_tfvars_path "$TF_K8S_DIR")" || return 1; fi
  out="$(missing_addresses "$(cat "$1")" "$tfvars")" || return 1
  printf '%s\n' "${out:-NONE}"
}

# 層をまたいだ直後に LOCK だけ前の層を指したまま、という実際の事故の形を作る。
lock_points_at() {
  tf_http_env "$1"
  export TF_HTTP_LOCK_ADDRESS="${TF_HTTP_LOCK_ADDRESS//$1/$2}"
  assert_tf_http_consistent
}

"$@"
DRV

# 正常な既定環境で何かを実行する。`--` より前に置いた VAR=値 は後勝ちで既定を上書きする
# （空文字を渡せば require_env / [[ -n ]] にとって「未設定」と同じになる）。
in_env() {
  local -a over=()
  while (( $# )) && [[ "$1" != "--" ]]; do over+=("$1"); shift; done
  shift
  env -i \
    PATH="$PATH_WITH_STUBS" \
    HOME="$FAKE_HOME" \
    TMPDIR="$TMPWORK" \
    GCP_STUB_ENABLED_APIS="$ENABLED_APIS" \
    GCP_STUB_ACCOUNT="$TFVARS_ACCOUNT" \
    GITLAB_USERNAME=tester \
    TF_HTTP_PASSWORD=pat \
    GITLAB_API_URL="http://127.0.0.1:${PORT}/api/v4" \
    GCP_STUB_CURL_LOG="${TMPWORK}/curl.log" \
    GCP_STUB_MAIN_ROOT="$SPEC_ROOT" \
    TRANSIENT_WAIT=0 \
    KONG_SYNC_SETTLE=0 \
    KONG_SYNC_OBSERVE=0 \
    KONG_KONNECT_SYNC_PERIOD=0 \
    KONG_KONNECT_SYNC_TIMEOUT=0 \
    KONG_KONNECT_POLL_INTERVAL=0 \
    ${over[@]+"${over[@]}"} "$@"
}

# SUT をサブコマンドで叩く。`--` の前が env の上書き、後がサブコマンド。
run_sut() {
  local -a over=()
  while (( $# )) && [[ "$1" != "--" ]]; do over+=("$1"); shift; done
  shift
  in_env ${over[@]+"${over[@]}"} -- bash "$SUT" "$@"
}

# SUT を別の repo root から叩く。config.sh は TF_INFRA_DIR を REPO_ROOT から無条件に
# 組み立てるため env では差し替えられない。setup-gcp-test.sh の REPO_ROOT は
# BASH_SOURCE の論理パス（cd .. の解決）で決まるので、scripts を symlink した別の
# root から起動すればその root を指す。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_sut_at() {
  local root="$1"; shift
  in_env -- bash "${root}/scripts/setup-gcp-test.sh" "$@"
}

# lib の関数を1つ叩く。`--` の前が env の上書き、後が「ステップ名 関数 引数...」。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_drv() {
  local -a over=()
  while (( $# )) && [[ "$1" != "--" ]]; do over+=("$1"); shift; done
  shift
  in_env ${over[@]+"${over[@]}"} -- bash "$DRIVER" "${DRV_ROOT:-$SPEC_ROOT}" "$@"
}

# ================================================================
echo "=== 1. オーケストレータ ==="

expect_eq "list が実行順に17ステップを並べる" \
  "preflight
enable-apis
bootstrap-global
verify-impersonation
bootstrap-runner-token
bootstrap-alert-token
apply-infra
delegate-dns
init-vault
put-vault-secrets
create-db-roles
verify-runner
apply-kong
apply-kubernetes-ci
register-analytics-datasource
put-kubecost-alerts
enable-scc
enable-schedules" \
  "$(run_sut -- list | sed 's/^ *//')"

check "打ち間違いを静かに無視しない" nonzero "不明なステップ" \
  run_sut -- apply-infr

# --help は行番号で範囲を切っていたため set -euo pipefail が出力に混ざっていた。
check "--help にシェルの設定行が混ざらない" 0 '!^set -euo pipefail$' \
  run_sut -- --help

check "--help が必要な環境変数を列挙する" 0 "TF_HTTP_PASSWORD" \
  run_sut -- --help
# 範囲を行番号で切ると、ヘッダーが伸びたときに末尾が黙って欠ける。ヘッダーの最後の行（2 行目から続く
# コメントのうち中身のある最後の行）をファイルから読み、--help に出ることを見る。
HELP_LAST_LINE="$(awk 'NR > 1 && !/^#/ { print last; exit } /^#[[:space:]]*[^[:space:]#]/ { last = $0 }' "$SUT" | sed 's/^#[[:space:]]*//')"
[[ -n "$HELP_LAST_LINE" ]] || { echo "spec: setup-gcp-test.sh のヘッダーの最後の行を読めない"; exit 1; }
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
# 出力を取ってから grep する。パイプで grep -q に渡すと、一致した時点で読み手が閉じて書き手が SIGPIPE で
# 落ち、pipefail で全体が偽になる（負荷が高いときだけ MISSING になる。8 本並列で 3 本落ちた）。
help_has_last_line() {
  local out
  out="$(run_sut -- --help 2>&1)"
  if grep -qF -- "$HELP_LAST_LINE" <<<"$out"; then echo FOUND; else echo "MISSING: ${HELP_LAST_LINE}"; fi
}
check "--help がヘッダーの最後の行まで出す（行番号の固定範囲で末尾を切らない）" 0 "^FOUND$" help_has_last_line

# require_cmd が preflight の中だけにあると、単独ステップ実行では走らない。
for c in bash gcloud terraform python3 dirname; do
  src="$(PATH="$PATH_WITH_STUBS" command -v "$c")" && ln -sf "$src" "${NOCURL}/${c}"
done
check "curl が無い環境では単独ステップでも先に落ちる" nonzero "curl が見つかりません" \
  run_sut PATH="$NOCURL" -- verify-runner

echo
echo "=== 2. preflight の前提確認 ==="

check "TF_HTTP_PASSWORD の未設定を検出" nonzero "TF_HTTP_PASSWORD が未設定" \
  run_sut TF_HTTP_PASSWORD= -- preflight

check "GITLAB_USERNAME の未設定を検出" nonzero "GITLAB_USERNAME が未設定" \
  run_sut GITLAB_USERNAME= -- preflight

# global 層の tfvars に自分が居ないと verify-impersonation で落ちる。
# apply を1本も流す前に伝えられるかを見る。
check "tfvars に自分が居ないことを apply の前に警告する" 0 \
  "terraform_operators terraform_appliers にありません" \
  run_sut GCP_STUB_ACCOUNT=stranger@example.com -- preflight

check "tfvars に居る場合は警告しない" 0 '!にありません' \
  run_sut -- preflight

# 2つのリストは別々の行にある。ファイル全体を1回 grep すると、片方にだけ足した
# 状態を「両方に登録済み」と報告してしまう。行を2つ並べて片方だけ編集するのは、
# まったく足さないより起きやすい。
cat > "${TMPWORK}/tfvars-operators-only" <<EOF
terraform_operators = ["user:${TFVARS_ACCOUNT}"]
terraform_appliers  = []
EOF
check "片方のリストにだけ居る場合も警告する" 0 "terraform_appliers にありません" \
  run_drv -- preflight warn_if_not_registered "${TMPWORK}/tfvars-operators-only" "$TFVARS_ACCOUNT"

check "両方のリストに居れば警告しない" 0 "両方に登録されています" \
  run_drv -- preflight warn_if_not_registered "$GLOBAL_TFVARS" "$TFVARS_ACCOUNT"

# group で渡す環境（staging）は、メンバーかどうかを tfvars から判定できない。
# 誤って「ありません」と警告せず、verify-impersonation に回す。
cat > "${TMPWORK}/tfvars-groups" <<TFVARS
terraform_operators = ["group:my-infra-operators@example.com"]
terraform_appliers  = ["group:infra-terraform-appliers@example.com"]
TFVARS
check "group で渡す場合は誤警告せず verify-impersonation に回す" 0 '!にありません' \
  run_drv -- preflight warn_if_not_registered "${TMPWORK}/tfvars-groups" "$TFVARS_ACCOUNT"

check "group で渡す場合は preflight が確かめないことと確認先を案内する" 0 "preflight では .*がメンバーかを確かめません（verify-impersonation で確かめます）" \
  run_drv -- preflight warn_if_not_registered "${TMPWORK}/tfvars-groups" "$TFVARS_ACCOUNT"

# 片方が group でも、もう片方に居なければ警告する（group の行が他方の欠落を隠さない）。
cat > "${TMPWORK}/tfvars-group-and-empty" <<TFVARS
terraform_operators = ["group:my-infra-operators@example.com"]
terraform_appliers  = []
TFVARS
check "group の行があっても、もう一方に居なければ警告する" 0 "terraform_appliers にありません" \
  run_drv -- preflight warn_if_not_registered "${TMPWORK}/tfvars-group-and-empty" "$TFVARS_ACCOUNT"

# variables.tf の既定は [] なので、片方の行を書かない tfvars は正当。オーケストレータは step_main を
# set -e で動かすため、行が無いときの grep の終了コード 1 が、警告も出さずにステップを終わらせる形が起きうる。
cat > "${TMPWORK}/tfvars-operators-line-only" <<TFVARS
terraform_operators = ["user:${TFVARS_ACCOUNT}"]
TFVARS
check "行そのものが無い場合も set -e で黙って終わらず警告する" 0 "terraform_appliers にありません" \
  run_drv -- preflight with_errexit warn_if_not_registered "${TMPWORK}/tfvars-operators-line-only" "$TFVARS_ACCOUNT"

# 行末のコメントに user: や "group: が書いてあっても、値と数えない（リストが空なら警告する）。
cat > "${TMPWORK}/tfvars-comment-only" <<TFVARS
terraform_operators = ["user:${TFVARS_ACCOUNT}"]
terraform_appliers  = [] # "group:infra-terraform-appliers@example.com" user:${TFVARS_ACCOUNT}
TFVARS
check "行末のコメントに書かれた group / user を登録と数えない" 0 "terraform_appliers にありません" \
  run_drv -- preflight warn_if_not_registered "${TMPWORK}/tfvars-comment-only" "$TFVARS_ACCOUNT"

# ADC の quota project がずれると、手元だけ成功して CI が 403 で落ちる。
check "ADC の quota project のずれを検出" nonzero "ADC の quota project" \
  run_sut HOME="$BAD_HOME" -- preflight

# versions.tf は完全一致で固定しているため、ずれたら init より前に止める。
write_terraform_stub "0.0.1"
check "terraform の版のずれを検出" nonzero "が必要ですが 0\.0\.1 です" \
  run_sut -- preflight
write_terraform_stub

echo
echo "=== 3. bootstrap-runner-token（primary + tfvars の相乗り全部）==="

# 対象は primary（config.sh）と tfvars の gitlab_runner.extra_runners の全部。
# 偽の GitLab と、置き場ごとの状態を持つ gcloud スタブ（GCP_STUB_SECRETS_DIR）で見る。
EXTRA_STORE="$(python3 -c 'import json,sys; print(json.loads(json.loads(sys.argv[1]))["extra_runners"][0]["token_store"])' "$STUB_CONSOLE_DEFAULT")"
EXTRA_PROJECT_ID="$(python3 -c 'import json,sys; print(json.loads(json.loads(sys.argv[1]))["extra_runners"][0]["gitlab_project_id"])' "$STUB_CONSOLE_DEFAULT")"
SECRETS_DIR="${TMPWORK}/secrets"
reset_secrets() { rm -rf "$SECRETS_DIR"; mkdir -p "$SECRETS_DIR"; }
# 置き場に有効な version がある状態にする（中身がその書き込み時刻）。
register_store() { printf '%s' "${2:-2026-08-21T03:00:00.000000Z}" > "${SECRETS_DIR}/$1"; }
# コンテナだけがあり、有効な version が無い状態にする（version を全部 disabled にした置き場。
# 中身は disabled の version の書き込み時刻）。
register_container() { printf '%s' "${2:-2026-08-20T03:00:00.000000Z}" > "${SECRETS_DIR}/$1.container"; }
# glrt- の後ろを 20 文字未満にする。20 文字以上だと Secret Detection（gitlab_runner_auth_token）が本物と見なす。
TOKEN="glrt-SPECTOKEN-01234"
GITLAB_OK_FX='{"pat":{"scopes":["api"]},"user":{"id":7},
  "projects":{"'"$PRIMARY_PROJECT_ID"'":{"path":"g/primary","access_level":40},"'"$EXTRA_PROJECT_ID"'":{"path":"g/extra","access_level":40}},
  "create":{"id":101,"token":"'"$TOKEN"'","status":201}}'

# --- 3.1 --dry-run で、何をするかの流れを見る -------------------------------------------

# probe は `|| true` で終了コードを潰すため `if probe ...` は常に真になる。
# 未登録でも「登録済み」と表示して何もしないのが以前の挙動だった。
reset_secrets
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" -- bootstrap-runner-token --dry-run
expect_eq "未登録の dry-run は 0 で終わる" "0" "$RC"
out_lacks "未登録なら登録済みと言わない" "登録済み"
out_has "未登録なら Secret コンテナの作成に進む" "Secret コンテナだけを先に作ります"
# -input=false は承認プロンプトを消さない。-auto-approve が外れると端末では
# yes を聞かれ、all を stdin リダイレクト付きで回すと EOF で落ちる。
out_has "-target apply に -auto-approve が付く" "auto-approve"
# 相乗り分は for_each のリソース。primary の 1 本だけを -target にすると相乗り分の Secret コンテナが
# 作られず、token を入れる先が無い。
out_has "-target apply が primary と相乗りの Secret コンテナの両方を対象にする" \
  "-target=module\.gitlab_runner\.google_secret_manager_secret\.runner_token -target=module\.gitlab_runner\.google_secret_manager_secret\.extra_runner_token"
# -target は依存の google_project_service を巻き込むため、有効化直後に同じ API を
# 使う形になる。この経路で IAP が SERVICE_DISABLED になった。
out_has "-target apply の前に API の反映を確認する" "が要求する API"
out_has "tfvars の相乗り Runner の置き場も、未登録として対象に並べる" \
  "未登録の置き場: ${DERIVED_SECRET_ID} ${EXTRA_STORE}"
out_has "primary のプロジェクトに Runner を作る" "project=${PRIMARY_PROJECT_ID} store=${DERIVED_SECRET_ID}"
out_has "相乗りのプロジェクトにも Runner を作る" "project=${EXTRA_PROJECT_ID} store=${EXTRA_STORE}"
out_has "Runner を作る前に PAT のスコープと権限を確認する" "PAT のスコープとプロジェクトの権限を確認する"

# 人間に案内するタグと verify-runner が照合するタグは同じ出どころ（config.sh）から出す。
# 案内が片方だけになると、言われたとおりに作った Runner が verify で落ちる。
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" RUNNER_TOKEN_MODE=manual -- bootstrap-runner-token --dry-run
out_has "手動モードの案内が両方のタグを示す" "Tags: self-hosted, gcp/test"
out_has "手動モードの案内が description を示す（検査が対応する Runner を選ぶ条件）" "Description: gcp-test"
out_has "手動モードの案内が相乗りのプロジェクトを示す" "GitLab プロジェクト: ID ${EXTRA_PROJECT_ID}"
out_lacks "手動モードは Runner を API で作らない" "GitLab に Runner を作成して格納する"
check "RUNNER_TOKEN_MODE が不正なら止まる（auto に落とさない）" nonzero "auto か manual" \
  run_sut RUNNER_TOKEN_MODE=semi -- list

# 一部だけ登録済み: primary は登録済み、相乗りは未登録。相乗りだけが対象になる。
reset_secrets; register_store "$DERIVED_SECRET_ID"
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" -- bootstrap-runner-token --dry-run
out_has "primary が登録済みなら、その旨を出す" "Runner トークンは登録済み: ${DERIVED_SECRET_ID}"
out_has "相乗りだけを未登録として対象にする" "未登録の置き場: ${EXTRA_STORE}\$"
# --filter="name:..." は部分一致。名前の前の部分が同じ別の Secret があっても、登録済みとしない。
reset_secrets; register_store "$DERIVED_SECRET_ID"; register_store "${EXTRA_STORE}-old"
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" -- bootstrap-runner-token --dry-run
out_has "名前の前の部分が同じ別の Secret があっても、相乗りを未登録として対象にする" "未登録の置き場: ${EXTRA_STORE}\$"
out_lacks "登録済みの primary には Runner を作らない" "project=${PRIMARY_PROJECT_ID} store"
# コンテナだけあって有効な version が無い置き場は、未登録（Runner が token を拾えない）。
reset_secrets; register_store "$DERIVED_SECRET_ID"; register_container "$EXTRA_STORE"
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" -- bootstrap-runner-token --dry-run
out_has "コンテナだけで有効な version が無い相乗りを、未登録として対象にする" "未登録の置き場: ${EXTRA_STORE}\$"

reset_secrets; register_store "$DERIVED_SECRET_ID"; register_store "$EXTRA_STORE"
check "全部登録済みなら再登録しない" 0 "全 Runner のトークンは登録済み" \
  run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" -- bootstrap-runner-token --dry-run

# Secret Manager を読めない（認証切れ）なら、未登録と取り違えて Runner を作り始めない。
fx "$GITLAB_OK_FX"
reset_secrets; reset_gitlab_calls
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" GCP_STUB_SECRETS_LIST_RC=1 -- bootstrap-runner-token
expect_eq "Secret Manager を読めなければ非 0" "1" "$RC"
out_has "読めなかったことを名指しする" "Secret Manager を読めませんでした"
expect_eq "読めなければ Runner を作らない" "0" "$(count_calls '^POST /user/runners')"

# --- 3.2 実際に流す（偽の GitLab と、置き場ごとの状態を持つ gcloud スタブ）---------------

write_gcloud_stub '  "secrets describe "*) exit 0 ;;'
fx "$GITLAB_OK_FX"
reset_secrets; reset_gitlab_calls; rm -f "${TMPWORK}/curl.log"
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" -- bootstrap-runner-token
expect_eq "未登録の全 Runner を作って格納すると 0" "0" "$RC"
expect_eq "primary のプロジェクトに Runner を 1 本作る" "1" \
  "$(grep -c "^POST /user/runners.*\"project_id\": ${PRIMARY_PROJECT_ID}," "${STATE}/calls.log")"
expect_eq "相乗りのプロジェクトにも Runner を 1 本作る" "1" \
  "$(grep -c "^POST /user/runners.*\"project_id\": ${EXTRA_PROJECT_ID}," "${STATE}/calls.log")"
expect_eq "作る Runner のタグ・description は config.sh から（全 Runner 共通）" "2" \
  "$(grep -c '"description": "gcp-test".*"tag_list": \["self-hosted", "gcp/test"\]' "${STATE}/calls.log")"
expect_eq "どちらの置き場にも token が標準入力から入る" "${TOKEN}${TOKEN}" \
  "$(cat "${SECRETS_DIR}/${DERIVED_SECRET_ID}.value" "${SECRETS_DIR}/${EXTRA_STORE}.value")"
expect_eq "格納コマンド（gcloud）の引数に token が載らない" "0" "$(count_in "$TOKEN" "${SECRETS_DIR}/add.log")"
expect_eq "curl を呼ばない（Runner の作成は urllib）" "no" "$([[ -e "${TMPWORK}/curl.log" ]] && echo yes || echo no)"
out_lacks "token を画面に出さない" "glrt-SPECTOKEN"

# 2 回目は何も作らない（冪等性）。
reset_gitlab_calls
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" -- bootstrap-runner-token
expect_eq "2 回目は 0 で終わる" "0" "$RC"
expect_eq "2 回目は Runner を作らない" "0" "$(count_calls '^POST /user/runners')"
out_has "2 回目は登録済みと言う" "全 Runner のトークンは登録済み"

# 相乗りだけ未登録（今回の不具合の形: primary は復活し、相乗りだけ居ない）。
reset_secrets; register_store "$DERIVED_SECRET_ID"; reset_gitlab_calls
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" -- bootstrap-runner-token
expect_eq "相乗りだけ未登録なら、相乗りの Runner だけ作る" "1" "$(count_calls '^POST /user/runners')"
expect_eq "作ったのは相乗りのプロジェクト" "1" "$(count_calls "^POST /user/runners.*\"project_id\": ${EXTRA_PROJECT_ID},")"
expect_eq "登録済みの primary の置き場には書かない" "no" "$([[ -e "${SECRETS_DIR}/${DERIVED_SECRET_ID}.value" ]] && echo yes || echo no)"

# 名前の前の部分が同じ別の Secret（<名前>-old）だけがある。実物では部分一致で「在る」と見ると
# versions list が NOT_FOUND になり、読めない扱いで止まる。dry-run は読めないを未登録に倒すので、
# 部分一致の取り違えを見られるのはここ（実際に流す側）だけ。
reset_secrets; register_store "$DERIVED_SECRET_ID"; register_store "${EXTRA_STORE}-old"; reset_gitlab_calls
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" -- bootstrap-runner-token
expect_eq "別名の Secret があっても 0 で終わる（読めない扱いで止まらない）" "0" "$RC"
out_lacks "別名の Secret があっても読めなかったとは言わない" "を読めませんでした"
expect_eq "別名の Secret があっても、相乗りの Runner を作る" "1" "$(count_calls "^POST /user/runners.*\"project_id\": ${EXTRA_PROJECT_ID},")"

# コンテナだけあって有効な version が無い（全部 disabled）。登録済みと見ず、Runner を作って格納する。
reset_secrets; register_store "$DERIVED_SECRET_ID"; register_container "$EXTRA_STORE"; reset_gitlab_calls
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" -- bootstrap-runner-token
expect_eq "有効な version が無い置き場があっても 0 で終わる" "0" "$RC"
expect_eq "有効な version が無い置き場には Runner を作って格納する" "1" "$(count_calls "^POST /user/runners.*\"project_id\": ${EXTRA_PROJECT_ID},")"
expect_eq "格納した token が入る" "${TOKEN}" "$(cat "${SECRETS_DIR}/${EXTRA_STORE}.value")"

# 相乗り先の権限が足りないとき、Runner を 1 本も作らずに止まる（途中まで作って 403 で止まらない）。
fx '{"pat":{"scopes":["api"]},"user":{"id":7},
  "projects":{"'"$PRIMARY_PROJECT_ID"'":{"path":"g/primary","access_level":40},"'"$EXTRA_PROJECT_ID"'":{"path":"g/extra","access_level":30}},
  "create":{"id":101,"token":"'"$TOKEN"'","status":201}}'
reset_secrets; reset_gitlab_calls
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" -- bootstrap-runner-token
expect_eq "相乗り先で Maintainer 未満なら非 0" "1" "$RC"
out_has "足りないプロジェクトを列挙する" "g/extra.*access_level が 30"
expect_eq "権限不足なら Runner を 1 本も作らない" "0" "$(count_calls '^POST /user/runners')"
expect_eq "権限不足なら置き場に何も書かない" "no" "$([[ -e "${SECRETS_DIR}/add.log" ]] && echo yes || echo no)"
# 手動モードでも同じ。verify-runner が同じ PAT で読むので、人に UI で作らせてから検査で止めない。
reset_secrets
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" RUNNER_TOKEN_MODE=manual -- bootstrap-runner-token
expect_eq "手動モードでも相乗り先で Maintainer 未満なら非 0" "1" "$RC"
out_has "手動モードでも足りないプロジェクトを列挙する" "g/extra.*access_level が 30"
out_lacks "手動モードで権限が足りなければ、人に Runner を作らせる前に止まる" "端末から実行すること"
# 陽性対照: 権限が足りていれば手動モードは人の作業（端末）まで進む。
fx '{"pat":{"scopes":["api"]},"user":{"id":7},
  "projects":{"'"$PRIMARY_PROJECT_ID"'":{"path":"g/primary","access_level":40},"'"$EXTRA_PROJECT_ID"'":{"path":"g/extra","access_level":40}}}'
reset_secrets
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" RUNNER_TOKEN_MODE=manual -- bootstrap-runner-token
out_has "権限が足りていれば手動モードは人の作業まで進む" "端末から実行すること"

fx '{"pat":{"scopes":["read_api"]},"user":{"id":7},
  "projects":{"'"$PRIMARY_PROJECT_ID"'":{"path":"g/primary","access_level":40},"'"$EXTRA_PROJECT_ID"'":{"path":"g/extra","access_level":40}}}'
reset_secrets; reset_gitlab_calls
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" -- bootstrap-runner-token
expect_eq "read_api だけの PAT なら非 0" "1" "$RC"
expect_eq "スコープ不足なら Runner を 1 本も作らない" "0" "$(count_calls '^POST /user/runners')"

# 格納に失敗したら、作った Runner を GitLab から消してから止まる。
fx "$GITLAB_OK_FX"
reset_secrets; reset_gitlab_calls
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" GCP_STUB_ADD_RC=1 -- bootstrap-runner-token
expect_eq "格納に失敗したら非 0" "1" "$RC"
expect_eq "格納に失敗したら、作った Runner を自身の token で削除する" "1" \
  "$(count_calls 'DELETE /runners token_matches_created=1')"
out_has "削除したことを伝える" "を削除しました"

# tfvars を読めないとき、Runner を作らずに止まる（primary だけ登録して緑になる、元の不具合の形にしない）。
fx "$GITLAB_OK_FX"
reset_secrets; reset_gitlab_calls
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" GCP_STUB_CONSOLE_RC=1 GCP_STUB_CONSOLE_ERR="Error: boom" -- bootstrap-runner-token
expect_eq "terraform console が失敗したら非 0" "1" "$RC"
expect_eq "tfvars を読めなければ Runner を作らない" "0" "$(count_calls '^POST /user/runners')"
out_has "tfvars を読めなかったと言う" "gitlab_runner を読めませんでした"
# validation の違反は、エラーを標準エラーに出したまま終了コード 0 で値を返す。
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" GCP_STUB_CONSOLE_ERR="Error: Invalid value for variable" -- bootstrap-runner-token
expect_eq "validation の違反（標準エラー）でも非 0" "1" "$RC"
expect_eq "validation の違反では Runner を作らない" "0" "$(count_calls '^POST /user/runners')"
# primary のプロジェクトが extra_runners と重複する一覧では、同じプロジェクトに 2 本作ってしまう。
DUP_OUT="$(python3 -c 'import json,sys; c=json.loads(json.loads(sys.argv[1])); c["extra_runners"][0]["gitlab_project_id"]=int(sys.argv[2]); print(json.dumps(json.dumps(c)))' "$STUB_CONSOLE_DEFAULT" "$PRIMARY_PROJECT_ID")"
capture run_sut GCP_STUB_SECRETS_DIR="$SECRETS_DIR" GCP_STUB_CONSOLE_OUT="$DUP_OUT" -- bootstrap-runner-token
expect_eq "primary と相乗りのプロジェクトが重複したら非 0" "1" "$RC"
out_has "重複したプロジェクトを理由に出す" "project_id が重複"
expect_eq "重複する一覧では Runner を作らない" "0" "$(count_calls '^POST /user/runners')"
write_gcloud_stub

echo
echo "=== 3b. bootstrap-alert-token（監査ログのアラートの Slack トークン）==="

# 置き場の状態を持つ gcloud スタブ。出力の形は my-infra-test で実測したもの:
# versions list --format="value(name.basename(),state)" は「番号<TAB>状態」で、状態は小文字（enabled / disabled）。
# versions add --format="value(name.basename())" は標準出力に登録した版の番号だけ（Created ... は標準エラー）。
# GCP_STUB_ALERT_SECRET: present（既定）/ missing（コンテナが無い）/ denied（secrets list が読めない）。
# GCP_STUB_ALERT_VERSIONS: versions list の出力（printf の書式）。denied で読めない。
# GCP_STUB_ALERT_ADDED: 最初の add が返す版の番号（既定 1）。以降の add は 1 ずつ増やす（Secret が次の番号を振る）。
# add は値と引数を GCP_STUB_ALERT_DIR に残す（引数は 1 回 1 行）。
# GCP_STUB_ALERT_ACCESS: versions access（apply SA で版を読めるか）。ok（既定）/ denied（付与が効いていない）。
# access は引数を GCP_STUB_ALERT_DIR/access.log に残す（impersonate の SA を見る）。
# 名前が違えば 3 で落とす（config.sh の Secret 名の写し間違いを拾う）。部分一致のおとり（-old）も返す。
# shellcheck disable=SC2016  # スタブ本体に書く $4 / ${...} はスタブの実行時に展開させる
ALERT_GCLOUD_STUB='  "secrets list "*)
    case "${GCP_STUB_ALERT_SECRET:-present}" in
      denied)  echo "ERROR: (gcloud.secrets.list) There was a problem refreshing your current auth tokens" >&2; exit 1 ;;
      missing) echo "my-infra-test-slack-alert-token-old" ;;
      *)       printf "%s\n" my-infra-test-slack-alert-token-old my-infra-test-slack-alert-token ;;
    esac
    exit 0 ;;
  "secrets versions list")
    [[ "$4" == my-infra-test-slack-alert-token ]] || { echo "stub: unexpected secret $4" >&2; exit 3; }
    [[ "${GCP_STUB_ALERT_VERSIONS:-}" == denied ]] && { echo "ERROR: (gcloud.secrets.versions.list) PERMISSION_DENIED" >&2; exit 1; }
    # shellcheck disable=SC2059  # 書式は呼び出し側が渡す
    printf "${GCP_STUB_ALERT_VERSIONS:-}"
    exit 0 ;;
  "secrets versions add")
    [[ "$4" == my-infra-test-slack-alert-token ]] || { echo "stub: unexpected secret $4" >&2; exit 3; }
    cat > "${GCP_STUB_ALERT_DIR:?}/value"
    printf "%s\n" "$*" >> "$GCP_STUB_ALERT_DIR/add.log"
    n="$(cat "$GCP_STUB_ALERT_DIR/next" 2>/dev/null || echo "${GCP_STUB_ALERT_ADDED:-1}")"
    echo "$((n + 1))" > "$GCP_STUB_ALERT_DIR/next"
    echo "Created version [$n] of the secret [$4]." >&2
    echo "$n"
    exit 0 ;;
  "secrets versions access")
    [[ "$*" == *"--secret=my-infra-test-slack-alert-token "* ]] || { echo "stub: unexpected secret in: $*" >&2; exit 3; }
    printf "%s\n" "$*" >> "${GCP_STUB_ALERT_DIR:?}/access.log"
    [[ "${GCP_STUB_ALERT_ACCESS:-ok}" == denied ]] && { echo "ERROR: (gcloud.secrets.versions.access) PERMISSION_DENIED" >&2; exit 1; }
    echo "xoxb-stub"
    exit 0 ;;'
write_gcloud_stub "$ALERT_GCLOUD_STUB"
ALERT_DIR="${TMPWORK}/alert-token"
reset_alert() { rm -rf "$ALERT_DIR"; mkdir -p "$ALERT_DIR"; }
# xoxb- の後ろに数字の並びを置かない。Secret Detection（slack_bot_token）が本物と見なす。
ALERT_TOKEN="xoxb-SPECTOKEN"
# 人の作業の Enter（空行）と、トークンの貼り付け。
alert_answers() { printf '%s\n' "" "$1" > "${ALERT_DIR}/answers.txt"; }
# shellcheck disable=SC2329  # capture にコマンドとして渡すため、直接の呼び出しは無い
alert_run() { run_drv SPEC_ANSWERS="${ALERT_DIR}/answers.txt" GCP_STUB_ALERT_DIR="$ALERT_DIR" "$@" -- bootstrap-alert-token step_main_answering; }
# 写し（SPEC_ROOT）の tfvars。版は 1 に固定してある（本物の版はローテーションで動く）。
ALERT_TFVARS="${SPEC_INFRA_LINK}/terraform.tfvars"
# 壊した tfvars を作る（写しの audit_log_alerts ブロックを sed で書き換える）。
alert_tfvars() { sed -E "$1" "$ALERT_TFVARS" > "${TMPWORK}/alert.tfvars"; printf '%s\n' "${TMPWORK}/alert.tfvars"; }

# --- 3b.1 名前の真実源 ---------------------------------------------------------
ALERT_MOD_MAIN="${ROOT}/terraform/modules/gcp/audit-log-alerts/main.tf"
ALERT_PREFIX_TPL="$(sed -nE 's/^[[:space:]]*name_prefix[[:space:]]*=[[:space:]]*"([^"]+)"[[:space:]]*$/\1/p' "$ALERT_MOD_MAIN" | head -1)"
ALERT_SECRET_TPL="$(awk '/^resource "google_secret_manager_secret" "slack_token"/ { inb = 1 } inb && /^}/ { inb = 0 } inb' "$ALERT_MOD_MAIN" \
  | sed -nE 's/^[[:space:]]*secret_id[[:space:]]*=[[:space:]]*"([^"]+)"[[:space:]]*$/\1/p')"
[[ -n "$ALERT_PREFIX_TPL" && -n "$ALERT_SECRET_TPL" ]] || {
  echo "modules/gcp/audit-log-alerts/main.tf から name_prefix か slack_token の secret_id を読めない"
  exit 1
}
# shellcheck disable=SC2016  # Terraform の補間そのものを置換対象の文字列として扱う
ALERT_SECRET_EXPR="${ALERT_SECRET_TPL/'${local.name_prefix}'/$ALERT_PREFIX_TPL}"
# shellcheck disable=SC2016  # 同上
ALERT_SECRET_EXPR="${ALERT_SECRET_EXPR/'${var.environment}'/$SHELL_ENVIRONMENT_REF}"
# shellcheck disable=SC2016  # ${ はグロブのリテラル
[[ "$ALERT_SECRET_EXPR" == *"$SHELL_ENVIRONMENT_REF"* && "${ALERT_SECRET_EXPR//"$SHELL_ENVIRONMENT_REF"/}" != *'${'* ]] || {
  echo "Slack トークンの Secret 名の式を組み立てられない: ${ALERT_SECRET_EXPR}"
  echo "modules/gcp/audit-log-alerts の secret_id が変わったなら、config.sh の ALERT_TOKEN_SECRET_ID も同時に直すこと。"
  exit 1
}
check "config.sh の Slack トークンの Secret 名がモジュールの secret_id と同じ式である" 0 'ALERT_TOKEN_SECRET_ID' \
  grep -Fx "readonly ALERT_TOKEN_SECRET_ID=\"${ALERT_SECRET_EXPR}\"" "$CONFIG_SH"
check "-target のアドレスがモジュールのリソースを指す" 0 'slack_token' \
  grep -E '^resource "google_secret_manager_secret" "slack_token"' "$ALERT_MOD_MAIN"
check "-target の読み手の付与のアドレスがモジュールのリソースを指す" 0 'token_reader' \
  grep -E '^resource "google_secret_manager_secret_iam_member" "token_reader"' "$ALERT_MOD_MAIN"
check "-target のアドレスがモジュールの呼び出し名と合う" 0 'audit_log_alerts' \
  grep -E '^module "audit_log_alerts"' "${INFRA_DIR}/audit-log-alerts.tf"

# --- 3b.2 tfvars の読み取り -----------------------------------------------------
expect_eq "実物の tfvars の enabled を読む" "true" \
  "$(run_drv -- bootstrap-alert-token alert_tfvars_value "${INFRA_DIR}/terraform.tfvars" enabled 'true|false')"
# 本物の版は番号を固定せずに読めることだけを見る（行末コメントがあっても値だけを返す）。
check "実物の tfvars の版の番号を読む" 0 '^[1-9][0-9]*$' \
  run_drv -- bootstrap-alert-token alert_tfvars_value "${INFRA_DIR}/terraform.tfvars" slack_token_secret_version '[1-9][0-9]*'
expect_eq "写しの tfvars の版の番号を読む（1 に固定）" "1" \
  "$(run_drv -- bootstrap-alert-token alert_tfvars_value "$ALERT_TFVARS" slack_token_secret_version '[1-9][0-9]*')"
check "enabled を引用符で書いたら止める（文字列の \"true\" を真と読まない）" nonzero "値を読めませんでした" \
  run_drv -- bootstrap-alert-token alert_tfvars_value "$(alert_tfvars 's/^(  enabled +=) true/\1 "true"/')" enabled 'true|false'
check "ブロックに同じキーが 2 件あれば止める" nonzero "1 件ではありません" \
  run_drv -- bootstrap-alert-token alert_tfvars_value "$(alert_tfvars 's/^(  enabled +=.*)$/\1\n  enabled = false/')" enabled 'true|false'
check "キーが無ければ止める（無効と読まない）" nonzero "1 件ではありません" \
  run_drv -- bootstrap-alert-token alert_tfvars_value "$(alert_tfvars '/^  enabled +=/d')" enabled 'true|false'
check "ブロックが無ければ止める" nonzero "audit_log_alerts ブロックがありません" \
  run_drv -- bootstrap-alert-token alert_tfvars_value "$(alert_tfvars 's/^audit_log_alerts /audit_log_alerts_x /')" enabled 'true|false'
check "別のブロックの同名キーは読まない" 0 '^true$' \
  run_drv -- bootstrap-alert-token alert_tfvars_value "$(alert_tfvars 's/^(audit_log_alerts = \{)$/other = {\n  enabled = false\n}\n\1/')" enabled 'true|false'
check "版の番号が 0 なら止める" nonzero "値を読めませんでした" \
  run_drv -- bootstrap-alert-token alert_tfvars_value "$(alert_tfvars 's/^(  slack_token_secret_version +=) 1/\1 0/')" slack_token_secret_version '[1-9][0-9]*'

# --- 3b.3 置き場の状態ごとの動き -------------------------------------------------
reset_alert; alert_answers "$ALERT_TOKEN"
capture alert_run GCP_STUB_ALERT_VERSIONS='1\tenabled\n'
expect_eq "版が有効なら 0" "0" "$RC"
out_has "版が有効なら登録済みと言う" "Slack トークンは登録済み: my-infra-test-slack-alert-token の版 1"
expect_eq "版が有効なら登録しない" "no" "$([[ -e "${ALERT_DIR}/add.log" ]] && echo yes || echo no)"

# 別の番号だけが有効でも、tfvars の版が無ければ登録に進む（「有効な版がある」で済ませない）。
reset_alert; alert_answers "$ALERT_TOKEN"
capture alert_run GCP_STUB_ALERT_VERSIONS='2\tenabled\n' GCP_STUB_ALERT_ADDED=3
out_lacks "tfvars の版でない有効な版は登録済みと数えない" "登録済み"
out_has "次に振られる版が tfvars より先なら止める" "次に振られる版が 3 で"
expect_eq "版が違えば非 0" "1" "$RC"
expect_eq "行き過ぎは書き込む前に止める（add を呼ばない）" "no" "$([[ -e "${ALERT_DIR}/add.log" ]] && echo yes || echo no)"

# 一覧に出ない版で番号が行き過ぎた場合は、登録の後の照合が止める（書き込み前の判定の取りこぼし）。
reset_alert; alert_answers "$ALERT_TOKEN"
capture alert_run GCP_STUB_ALERT_ADDED=3
out_has "一覧に出ない版で行き過ぎたら登録の後に止める" "slack_token_secret_version（1）より新しい版があります"
expect_eq "登録の後の照合も非 0" "1" "$RC"

# コンテナはあるが版が無い（enabled = false で作った直後）。-target apply はせずに登録する。
reset_alert; alert_answers "$ALERT_TOKEN"
capture alert_run
expect_eq "版が無ければ登録して 0" "0" "$RC"
out_lacks "コンテナがあれば -target apply しない" "-target="
out_has "案内がボットを入れるチャンネルを示す" "#infra-alerts"
expect_eq "トークンが標準入力から入る" "$ALERT_TOKEN" "$(cat "${ALERT_DIR}/value")"
expect_eq "格納コマンドの引数にトークンが載らない" "0" "$(count_in "$ALERT_TOKEN" "${ALERT_DIR}/add.log")"
out_lacks "トークンを画面に出さない" "$ALERT_TOKEN"
out_has "登録した版を言う" "版 1 として登録しました"

# コンテナが無い（更地・destroy の後）。入れ物だけを -target で作ってから登録する。
reset_alert; alert_answers "$ALERT_TOKEN"
capture alert_run GCP_STUB_ALERT_SECRET=missing
expect_eq "コンテナが無ければ作って登録して 0" "0" "$RC"
out_has "alert-token: コンテナが無ければ -target apply の前に API の反映を確認する" "が要求する API"
expect_eq "コンテナを作った後に登録する" "$ALERT_TOKEN" "$(cat "${ALERT_DIR}/value")"
expect_eq "登録の後に apply SA で版を読めるか確かめる（付与の反映待ち）" "1" \
  "$(grep -c -- "--impersonate-service-account=infra-terraform-apply@" "${ALERT_DIR}/access.log")"

# 付与が効かない（apply SA が版を読めない）まま、apply-infra に進まない。待ちの上限は 0 にして即座に諦めさせる。
reset_alert; alert_answers "$ALERT_TOKEN"
capture alert_run GCP_STUB_ALERT_SECRET=missing GCP_STUB_ALERT_ACCESS=denied ALERT_TOKEN_READ_TIMEOUT=0
expect_eq "apply SA が版を読めなければ非 0" "1" "$RC"
out_has "読めない理由として付与の反映待ちが成立しなかったと言う" "を読める が 0 秒以内に成立しませんでした"
out_lacks "読めないのに apply-infra に進めると言わない" "bootstrap-alert-token 完了"
# 実行するコマンドは dry-run の表示で見る（run は dry-run のときだけコマンドを出す）。
reset_alert
capture run_sut GCP_STUB_ALERT_DIR="$ALERT_DIR" GCP_STUB_ALERT_SECRET=missing -- bootstrap-alert-token --dry-run
out_has "-target apply が Slack トークンの Secret と読み手の付与だけを対象にする" \
  "apply -input=false -auto-approve -target=module\.audit_log_alerts\.google_secret_manager_secret\.slack_token -target=module\.audit_log_alerts\.google_secret_manager_secret_iam_member\.token_reader\$"
out_has "-target apply は apply SA で動く" "GOOGLE_IMPERSONATE_SERVICE_ACCOUNT=infra-terraform-apply@"

reset_alert; alert_answers "$ALERT_TOKEN"
capture alert_run GCP_STUB_ALERT_VERSIONS='1\tdisabled\n'
expect_eq "版が disabled なら非 0" "1" "$RC"
out_has "disabled の版は有効にする手順を出す" "gcloud secrets versions enable 1 --secret=my-infra-test-slack-alert-token"
expect_eq "disabled の版には登録しない" "no" "$([[ -e "${ALERT_DIR}/add.log" ]] && echo yes || echo no)"

reset_alert; alert_answers "$ALERT_TOKEN"
capture alert_run GCP_STUB_ALERT_VERSIONS='1\tdestroyed\n'
expect_eq "版が destroyed なら非 0" "1" "$RC"
out_has "destroyed の版は戻せないと案内する" "有効に戻せません"
expect_eq "destroyed の版の案内に versions enable を出さない" "no" "$(grep -q 'versions enable' <<<"$OUT" && echo yes || echo no)"
expect_eq "destroyed の版には登録しない" "no" "$([[ -e "${ALERT_DIR}/add.log" ]] && echo yes || echo no)"

reset_alert; alert_answers "$ALERT_TOKEN"
capture alert_run GCP_STUB_ALERT_SECRET=denied
expect_eq "alert-token: Secret Manager を読めなければ非 0" "1" "$RC"
out_has "alert-token: 読めなかったことを名指しする" "Secret Manager を読めませんでした"
expect_eq "読めなければ登録しない" "no" "$([[ -e "${ALERT_DIR}/add.log" ]] && echo yes || echo no)"

reset_alert; alert_answers "$ALERT_TOKEN"
capture alert_run GCP_STUB_ALERT_VERSIONS=denied
expect_eq "版を読めなければ非 0" "1" "$RC"
out_has "版を読めなかったことを名指しする" "版を読めませんでした"

reset_alert; alert_answers "xoxp-SPECTOKEN"
capture alert_run
expect_eq "Bot のトークンでなければ非 0" "1" "$RC"
out_has "xoxb- でないトークンを理由に出す" "xoxb- で始まっていません"
expect_eq "Bot のトークンでなければ登録しない" "no" "$([[ -e "${ALERT_DIR}/add.log" ]] && echo yes || echo no)"

# トークンを差し替えた後（tfvars の版が 2）に作り直すと、新しい Secret の最初の版は 1。tfvars の版まで番号を進める。
ALERT_V2_ROOT="${TMPWORK}/repo-alert-v2"
rm -rf "$ALERT_V2_ROOT"; mkdir -p "${ALERT_V2_ROOT}/terraform/environments/gcp/test"
ln -s "${ROOT}/scripts" "${ALERT_V2_ROOT}/scripts"
cp -R "${INFRA_DIR}" "${ALERT_V2_ROOT}/terraform/environments/gcp/test/infra"
rm -rf "${ALERT_V2_ROOT}/terraform/environments/gcp/test/infra/.terraform"
sed -E 's/^(  slack_token_secret_version +=) 1$/\1 2/' "$ALERT_TFVARS" > "${ALERT_V2_ROOT}/terraform/environments/gcp/test/infra/terraform.tfvars"
grep -qE '^  slack_token_secret_version +=  *2$' "${ALERT_V2_ROOT}/terraform/environments/gcp/test/infra/terraform.tfvars" \
  || { echo "slack_token_secret_version を 2 に書き換えられなかった"; exit 1; }
reset_alert; alert_answers "$ALERT_TOKEN"
DRV_ROOT="$ALERT_V2_ROOT" capture alert_run
expect_eq "tfvars の版が 2 で Secret が空なら、番号を進めて 0" "0" "$RC"
expect_eq "tfvars の版に届くまで同じトークンを 2 回足す" "2" "$(grep -c '' "${ALERT_DIR}/add.log")"
out_has "番号を進めたことを言う" "版 1 を登録しました。tfvars の版 2 まで"
out_has "tfvars の版として登録したと言う" "版 2 として登録しました"
out_lacks "番号を進めてもトークンを画面に出さない" "$ALERT_TOKEN"

# dry-run は人を待たずに流れだけを見せる（認証が無くても、コンテナが無いものとして進む）。
reset_alert
capture run_sut GCP_STUB_ALERT_DIR="$ALERT_DIR" GCP_STUB_ALERT_SECRET=denied -- bootstrap-alert-token --dry-run
expect_eq "dry-run は 0 で終わる" "0" "$RC"
out_has "dry-run は登録を表示するだけ" "Bot トークンを受け取り Secret Manager に版 1 として登録する"
expect_eq "dry-run は登録しない" "no" "$([[ -e "${ALERT_DIR}/add.log" ]] && echo yes || echo no)"

# enabled = false ならトークンを読まないので、置き場を見ずに終える。tfvars だけを書き換えた root から流す。
ALERT_OFF_ROOT="${TMPWORK}/repo-alert-off"
rm -rf "$ALERT_OFF_ROOT"; mkdir -p "${ALERT_OFF_ROOT}/terraform/environments/gcp/test"
ln -s "${ROOT}/scripts" "${ALERT_OFF_ROOT}/scripts"
cp -R "${INFRA_DIR}" "${ALERT_OFF_ROOT}/terraform/environments/gcp/test/infra"
rm -rf "${ALERT_OFF_ROOT}/terraform/environments/gcp/test/infra/.terraform"
sed -E 's/^(  enabled +=) true$/\1 false/' "$ALERT_TFVARS" > "${ALERT_OFF_ROOT}/terraform/environments/gcp/test/infra/terraform.tfvars"
grep -qE '^  enabled +=  *false$' "${ALERT_OFF_ROOT}/terraform/environments/gcp/test/infra/terraform.tfvars" \
  || { echo "audit_log_alerts.enabled を false に書き換えられなかった"; exit 1; }
reset_alert
DRV_ROOT="$ALERT_OFF_ROOT" capture run_drv GCP_STUB_ALERT_SECRET=denied GCP_STUB_ALERT_DIR="$ALERT_DIR" -- bootstrap-alert-token step_main
expect_eq "enabled = false なら 0" "0" "$RC"
out_has "enabled = false なら登録しないと言う" "トークンは読まないので登録しない"
out_lacks "enabled = false なら置き場を読まない（読めなくても止まらない）" "読めませんでした"
write_gcloud_stub

echo
echo "=== 4. verify-runner（プロジェクトごと・前の Runner に騙されない）==="

TFVARS_PIN="$(run_drv -- '' tfvars_value "${INFRA_DIR}/terraform.tfvars" gitlab_runner.gitlab_runner_version)" \
  || { echo "tfvars からピンを読めない"; exit 1; }
# VM の作成時刻は GCE の形式（-07:00 付き）。T00:00:00Z。manager の created_at（Z）と
# 文字列では比べられない形にしてある。最終起動は T00:00:00Z（+09:00 表記）。
FX_PRIMARY="$(R "$PRIMARY_PROJECT_ID" gcp-test "$TAGS_GCP")"
FX_EXTRA="$(R "$EXTRA_PROJECT_ID" gcp-test "$TAGS_GCP_REV")"
MGR_OK='[{"system_id":"a","created_at":"'"$AFTER"'","status":"online","version":"'"$TFVARS_PIN"'"}]'
gcp_healthy() {
  fx '{"page_size":100,"instance_runners":[{"id":999,"description":"gcp-test","status":"online"}],
       "runners":{"11":'"$FX_PRIMARY"',"12":'"$FX_EXTRA"'},
       "managers":{"11":'"$MGR_OK"',"12":'"$MGR_OK"'}}'
}
# 失敗系を数秒で回す（通常は 600 秒待つ）。
# shellcheck disable=SC2329  # capture にコマンドとして渡すため、直接の呼び出しは無い
verify_step() { run_sut RUNNER_WAIT_TIMEOUT=0 RUNNER_WAIT_INTERVAL=1 "$@" -- verify-runner; }

gcp_healthy; reset_gitlab_calls; rm -f "${TMPWORK}/curl.log"
capture verify_step
expect_eq "全プロジェクトで揃っていれば 0" "0" "$RC"
out_has "CI の GCP ジョブが流れる状態と言う" "CI の GCP ジョブが流れる状態です"
out_has "primary のプロジェクトを確認した" "project=${PRIMARY_PROJECT_ID} store=${DERIVED_SECRET_ID}"
out_has "相乗りのプロジェクトも確認した" "project=${EXTRA_PROJECT_ID} store=${EXTRA_STORE}"
out_has "版がピンと一致していれば一致と言う" "Runner の版が tfvars のピンと一致しています"
expect_eq "curl を呼ばない（Runner の読み取りは urllib）" "no" "$([[ -e "${TMPWORK}/curl.log" ]] && echo yes || echo no)"

# 今回の不具合: primary は復活し、相乗りのプロジェクトには Runner が居ない。
# 変更前の verify-runner は my-infrastructure の 1 プロジェクトだけを見て、これを成功にしていた。
fx '{"runners":{"11":'"$FX_PRIMARY"'},"managers":{"11":'"$MGR_OK"'}}'
capture verify_step
expect_eq "相乗りのプロジェクトに Runner が居なければ非 0（primary だけ緑にしない）" "1" "$RC"
out_has "欠けたプロジェクトを名指しする" "project=${EXTRA_PROJECT_ID} store=${EXTRA_STORE} Runner が居ません"
out_lacks "欠けているのに完了と言わない" "CI の GCP ジョブが流れる状態です"

# 前の Runner に騙されない。検査のステップを単独で起動して見る（作成のステップの変数を渡さない）。
#  (1) 最大 id の Runner に manager が無く、前の Runner（小さい id）が online
fx '{"runners":{"11":'"$FX_PRIMARY"',"12":'"$FX_EXTRA"',"22":'"$FX_EXTRA"'},
     "managers":{"11":'"$MGR_OK"',"12":'"$MGR_OK"',"22":[]}}'
capture verify_step
expect_eq "最大 id の Runner が未登録なら、前の Runner が online でも非 0" "1" "$RC"
#  (2) manager が今の VM の作成より前（VM を作り直した直後の、前の VM の Runner）
fx '{"runners":{"11":'"$FX_PRIMARY"',"12":'"$FX_EXTRA"'},
     "managers":{"11":'"$MGR_OK"',"12":[{"system_id":"b","created_at":"'"$BEFORE"'","status":"online"}]}}'
capture verify_step
expect_eq "online でも manager が VM の作成より前なら非 0（作り直した直後の前の Runner）" "1" "$RC"
#  (3) GCE の作成時刻は -07:00 表記。文字列では「後」に見えても時刻として前なら落とす。
gcp_healthy
capture verify_step GCP_STUB_VM_CREATED="2026-10-01T00:30:00.000+09:00"
expect_eq "作成時刻が +09:00 表記でも時刻として比べる（manager が後なら 0）" "0" "$RC"
capture verify_step GCP_STUB_VM_CREATED="2026-09-30T20:00:00.000-07:00"
expect_eq "作成時刻（-07:00 表記）が manager より後なら非 0" "1" "$RC"

# 夜間停止で lastStartTimestamp が毎日変わっても、manager は作り直されない。作成時刻を基準にする。
gcp_healthy
capture verify_step GCP_STUB_VM_LAST_START="2026-10-09T09:00:00.000+09:00"
expect_eq "lastStartTimestamp が新しくても、作成時刻の基準なら 0（夜間停止を跨いでも落ちない）" "0" "$RC"

# VM が無い・止まっているときは待たずに止まる。
gcp_healthy; reset_gitlab_calls
capture verify_step GCP_STUB_VM_RC=1
expect_eq "VM が読めなければ非 0" "1" "$RC"
out_has "VM が無いなら apply-infra を先に案内する" "apply-infra を先に流してください"
expect_eq "VM が無ければ GitLab を見に行かない（待たない）" "0" "$(count_calls 'GET /projects')"
capture verify_step GCP_STUB_VM_STATUS=TERMINATED
expect_eq "VM が RUNNING でなければ非 0" "1" "$RC"
out_has "止まっている VM は起動を案内する" "gcloud compute instances start"
out_has "夜間停止中の可能性を伝える" "夜間停止中を含む"

# 置き場への書き込みが VM の最後の起動より後なら、待っても登録されない。案内して止まる。
# （pause_for_human は端末を待つので --dry-run で案内の中身を見る）
gcp_healthy
capture verify_step DRY_RUN=1 GCP_STUB_SECRET_WRITTEN="2026-10-03T00:00:00.000000Z"
out_has "VM の最終起動より後に token が入ったら、反映の操作を案内する" "VM を停止・起動してください"
out_has "案内に停止の gcloud コマンドを含む" "gcloud compute instances stop"
out_has "案内に起動の gcloud コマンドを含む" "gcloud compute instances start"
out_has "案内が token の入った置き場を挙げる" "- ${DERIVED_SECRET_ID}, ${EXTRA_STORE}"
capture verify_step DRY_RUN=1
out_lacks "token が最終起動より前なら反映の案内を出さない" "VM を停止・起動してください"
check "反映の要否: 最終起動より後の書き込みがあれば置き場を列挙して 1" 1 "^${EXTRA_STORE}\$" \
  run_drv GCP_STUB_SECRET_WRITTEN="2026-10-03T00:00:00.000000Z" -- verify-runner \
  stores_written_after_last_start "2026-10-02T00:00:00Z" "$(printf '%s\t1\tgcp-test\ttags\n' "$EXTRA_STORE")"
check "反映の要否: 書き込みが最終起動より前なら 0" 0 "^$" \
  run_drv -- verify-runner stores_written_after_last_start "2026-10-02T00:00:00Z" "$(printf '%s\t1\tgcp-test\ttags\n' "$EXTRA_STORE")"
# "$( )" で受ける関数で die（exit 1）を使うと、読めなかったことが「ある」（1）と区別できなくなる。
# コンテナだけがあり有効な version が無い置き場（コンテナが無いと versions list が NOT_FOUND になる）。
reset_secrets; register_container "$EXTRA_STORE"
check "反映の要否: 置き場に有効な version が無ければ 2（反映が要ると取り違えない）" 2 "有効な version がありません" \
  run_drv GCP_STUB_SECRETS_DIR="$SECRETS_DIR" -- verify-runner \
  stores_written_after_last_start "2026-10-02T00:00:00Z" "$(printf '%s\t1\tgcp-test\ttags\n' "$EXTRA_STORE")"
# コンテナが無い置き場は versions list が NOT_FOUND になる。認証切れと同じ経路だが、原因の候補に apply-infra を挙げる。
reset_secrets
check "反映の要否: 置き場のコンテナが無ければ 2 で apply-infra を案内する" 2 "apply-infra を先に流してください" \
  run_drv GCP_STUB_SECRETS_DIR="$SECRETS_DIR" -- verify-runner \
  stores_written_after_last_start "2026-10-02T00:00:00Z" "$(printf '%s\t1\tgcp-test\ttags\n' "$EXTRA_STORE")"

# 反映の案内の後の読み直し。停止だけ・停止・起動せずに進んだら、600 秒待たずにその場で止まる。
RESTART_TSV="$(printf '%s\t1\tgcp-test\ttags\n' "$EXTRA_STORE")"
check "案内の後に VM が止まったままなら止まる" 1 "待たずに止まります" \
  run_drv GCP_STUB_VM_STATUS=TERMINATED -- verify-runner runner_vm_restarted "z" "$RESTART_TSV"
check "案内の後も最終起動が token の書き込みより前なら止まる" 1 "まだ token の書き込みより前" \
  run_drv GCP_STUB_SECRET_WRITTEN="2026-10-03T00:00:00.000000Z" -- verify-runner runner_vm_restarted "z" "$RESTART_TSV"
# 案内（pause_for_human）は端末を待つので spec から通せない。案内の後に呼んでいることを静的に見る。
# shellcheck disable=SC2016  # $zone はソースの文字列として照合する（展開しない）
check "反映の案内の後に VM を読み直す" 0 "runner_vm_restarted" \
  grep -n '(( DRY_RUN )) || runner_vm_restarted "$zone" "$targets_tsv" || return 1' "${ROOT}/scripts/setup-gcp-test/verify-runner.sh"
check "停止・起動して最終起動が新しくなっていれば 0" 0 "^$" \
  run_drv GCP_STUB_SECRET_WRITTEN="2026-10-03T00:00:00.000000Z" GCP_STUB_VM_LAST_START="2026-10-04T09:00:00.000+09:00" \
  -- verify-runner runner_vm_restarted "z" "$RESTART_TSV"

# 落ちたときは、どのプロジェクトが欠けているかと、VM の起動スクリプトのログを出す。
write_gcloud_stub '  "compute instances get-serial-port-output") echo "ERROR: failed to register runner for spec-store"; echo "google_guest_agent: Cloud Logging Client Error: ERROR: denied"; exit 0 ;;'
fx '{"runners":{"11":'"$FX_PRIMARY"'},"managers":{"11":'"$MGR_OK"'}}'
capture verify_step
out_has "落ちたときに VM の起動スクリプトの ERROR を出す" "ERROR: failed to register runner for spec-store"
out_lacks "guest agent の Cloud Logging への書き込み失敗は出さない（起動スクリプトの行が埋もれる）" "Cloud Logging Client Error"
out_has "落ちたときにタグの確認を促す" "Runner のタグを確認してください"
write_gcloud_stub
# ログに該当行が 1 行も無くても、診断の途中で落ちずに「取れなかった」と言い、後ろの案内まで出す。
capture verify_step
out_has "ログに該当行が無ければ取れなかったと言う" "取得できませんでした"
out_has "ログに該当行が無くてもタグの確認まで案内する" "Runner のタグを確認してください"

# Runner 用の PAT を分けたとき（GITLAB_RUNNER_PAT）は、GitLab にはそちらを渡す。通らなければ待たずに止まる。
gcp_healthy; python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d["pat_value"]="runner-pat"; json.dump(d,open(sys.argv[1],"w"))' "$FX"
capture verify_step GITLAB_RUNNER_PAT=runner-pat
expect_eq "GITLAB_RUNNER_PAT があれば GitLab にはそちらを渡す" "0" "$RC"
capture verify_step
expect_eq "PAT が通らない（401）なら非 0" "1" "$RC"
out_has "PAT が通らないときは待たずに理由を出す" "待っても直らない"
out_lacks "PAT が通らないときに VM 側の原因として案内しない" "VM 上のログを確認します"

# 版の照合。online だけでは apt が pin を無視したことを検出できないため、
# ここが verify-runner の唯一の版のガードになる。
gcp_healthy
fx '{"runners":{"11":'"$FX_PRIMARY"',"12":'"$FX_EXTRA"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online","version":"0.0.1"}],"12":'"$MGR_OK"'}}'
capture verify_step
out_has "manager の版がピンと違えば警告する（Runner 自体は動くので成功は保つ）" "Runner の版が tfvars のピンと違います"
expect_eq "版がずれていても 0 で終わる" "0" "$RC"
# GitLab が登録直後の Runner に version を載せないとき、比較は一度も成立していない。
# 「一致しています」と言ってはいけない。null をそのまま print すると None という文字列になり、
# 空判定を素通りして「実測 None」という誤った不一致警告になる。
fx '{"runners":{"11":'"$FX_PRIMARY"',"12":'"$FX_EXTRA"'},
     "managers":{"11":[{"system_id":"a","created_at":"'"$AFTER"'","status":"online","version":null}],"12":'"$MGR_OK"'}}'
capture verify_step
out_has "version が null なら取得できなかったと報告する" "取得できませんでした"
out_lacks "version が null でも None という文字列にしない" "None"
out_lacks "version が null のときに違いますと言わない" "違います"
# 版のピンが tfvars から取れなければ止まる。空のまま進むと照合が黙って消える。
NOVER_OUT="$(python3 -c 'import json,sys; c=json.loads(json.loads(sys.argv[1])); del c["gitlab_runner_version"]; print(json.dumps(json.dumps(c)))' "$STUB_CONSOLE_DEFAULT")"
gcp_healthy
capture verify_step GCP_STUB_CONSOLE_OUT="$NOVER_OUT"
expect_eq "版のピンを読めなければ止まる（照合を黙って消さない）" "1" "$RC"
out_has "読めなかったキーを名指しする" "gitlab_runner_version が無いか空"

check "PAT 無しで verify-runner を叩くと落ちる" nonzero "TF_HTTP_PASSWORD が未設定" \
  run_sut TF_HTTP_PASSWORD= -- verify-runner

check "版が一致していれば一致と報告する" 0 "一致しています" \
  run_drv -- '' glr_report_version_match 1.2.3 1.2.3
check "版がずれていたら警告する" 0 "違います" \
  run_drv -- '' glr_report_version_match 9.9.9 1.2.3
# GitLab は登録直後の Runner に version を載せないことがある。そのとき比較は
# 一度も成立していないので、「一致しています」と言ってはいけない。
check "版を取得できなければ一致と言わない" 0 '!一致しています' \
  run_drv -- '' glr_report_version_match "" 1.2.3
check "版を取得できなければ取得できなかったと言う" 0 "取得できませんでした" \
  run_drv -- '' glr_report_version_match "" 1.2.3

echo
echo "=== 5. required_apis の単一真実源 ==="

check "実ファイルから API を取得できる" 0 'googleapis\.com' \
  run_drv -- '' tf_required_apis "$INFRA_DIR"

mkdir -p "${TMPWORK}/broken"
printf 'locals {\n  apis = ["iam.googleapis.com"]\n}\n' > "${TMPWORK}/broken/main.tf"
check "書式が変わったら黙って0件で進まない" nonzero "読めませんでした" \
  run_drv -- '' tf_required_apis "${TMPWORK}/broken"

check "main.tf が無ければ落ちる" nonzero "読めませんでした" \
  run_drv -- '' tf_required_apis "${TMPWORK}/nonexistent"

echo
echo "=== 6. 再試行を既知の文言に限る ==="

cat > "${TMPWORK}/flaky.sh" <<'FLK'
#!/bin/bash
if [[ -f "$1" ]]; then echo "done"; exit 0; fi
touch "$1"
echo "Error 403: SERVICE_DISABLED"
exit 1
FLK
chmod +x "${TMPWORK}/flaky.sh"

check "反映待ちの文言なら再試行して成功する" 0 "done" \
  run_drv -- '' retry_transient label 3 bash "${TMPWORK}/flaky.sh" "${TMPWORK}/flag-a"

check "無関係な失敗は再試行しない" nonzero "一致しないため再試行しません" \
  run_drv -- '' retry_transient label 3 bash -c 'echo "some unrelated error"; exit 1'

echo
echo "=== 7. --dry-run で import 判定を飛ばす ==="

# dry-run は init を run 経由で飛ばすため state を読めない。判定を残すと
# 「backend の設定と認証を確認」という、原因と違う文言で落ちる。
check "dry-run では import 判定を飛ばす" 0 "import 判定を飛ばす" \
  run_drv DRY_RUN=1 -- '' tf_import_if_missing "$INFRA_DIR" module.x.y some-id true

check "dry-run でなければ state を読めないことを報告する" nonzero "state を読めませんでした" \
  run_drv DRY_RUN=0 -- '' tf_import_if_missing "$INFRA_DIR" module.x.y some-id true

echo
echo "=== 8. state の書き込み先とロック先の一致 ==="

check "tf_http_env の直後は一致する" 0 "terraform/state/gcp-test-infra/lock" \
  run_drv -- '' show_lock_address gcp-test-infra

# 層をまたいだ直後に LOCK だけ前の層を指す形。GitLab は不一致のロック ID に
# 500 を返すため Terraform 側に原因が出ず、作成済みリソースが state に入らない。
check "LOCK だけ別の state を指していたら止まる" nonzero "書き込み先とロック先が食い違" \
  run_drv -- '' lock_points_at gcp-test-infra global-gcp-test

echo
echo "=== 9. plan の destroy ゲート ==="

printf '%s\n' '{"resource_changes":[]}' > "${TMPWORK}/plan-clean.json"
# delete だけの1件と、delete+create（置き換え）の1件。置き換えも既存を壊すため数える。
cat > "${TMPWORK}/plan-destroy.json" <<'JSON'
{"resource_changes":[
  {"address":"module.wif.google_iam_workload_identity_pool.main","change":{"actions":["delete"]}},
  {"address":"module.sa.google_service_account.ci","change":{"actions":["delete","create"]}}
]}
JSON

# global 層は CI から apply されずドリフトを誰も検出できないため、ここが唯一の
# 防波堤になる。抜けると CI 用 SA と WIF Pool を黙って消す apply が通り得る。
check "plan に destroy があれば apply へ進まない" nonzero "destroy が 2 件あります" \
  run_drv GCP_STUB_PLAN="${TMPWORK}/plan-destroy.json" \
  -- '' tf_plan_and_apply "$GLOBAL_DIR" "global/gcp"

check "destroy を出したリソース名を並べる" nonzero "google_iam_workload_identity_pool" \
  run_drv GCP_STUB_PLAN="${TMPWORK}/plan-destroy.json" \
  -- '' tf_plan_and_apply "$GLOBAL_DIR" "global/gcp"

check "destroy 0 件なら apply へ進む" 0 "destroy 0 件を確認" \
  run_drv GCP_STUB_PLAN="${TMPWORK}/plan-clean.json" \
  -- '' tf_plan_and_apply "$GLOBAL_DIR" "global/gcp"

echo
echo "=== 10. import アドレスとモジュールの一致 ==="

check "import アドレスがモジュールの実リソースと一致する" 0 "一致しています" \
  kms_import_addresses_match "$APPLY_INFRA" "${KMS_MODULE_DIR}/main.tf" \
    "${KMS_MODULE_DIR}/variables.tf" "${INFRA_DIR}/main.tf"

# 以下3つは、この spec 自体が本当に検査しているかの確認。壊した入力を渡して落ちなければ、
# 上の1件は「何も見ずに PASS している」ことになる。

# 0393bebb で実際に起きた形。moved の from に旧アドレスが残っているため、
# main.tf を素朴に grep する検査だと見逃す。
sed -E 's/^(  local unseal_address=).*/\1'"'"'module.kms.google_kms_crypto_key.vault_unseal'"'"'/' \
  "$APPLY_INFRA" > "${TMPWORK}/apply-infra-stale.sh"
check "for_each 化で取り残された旧アドレスを検出" nonzero "実在しません" \
  kms_import_addresses_match "${TMPWORK}/apply-infra-stale.sh" "${KMS_MODULE_DIR}/main.tf" \
    "${KMS_MODULE_DIR}/variables.tf" "${INFRA_DIR}/main.tf"

# 逆向きのずれ。リソース名は合っているが for_each のキーが抜けている。
sed -E 's/^(  local unseal_address=).*/\1'"'"'module.kms.google_kms_crypto_key.ephemeral'"'"'/' \
  "$APPLY_INFRA" > "${TMPWORK}/apply-infra-noindex.sh"
check "for_each リソースを添字なしで指していたら検出" nonzero "アドレス形式が実体と違います" \
  kms_import_addresses_match "${TMPWORK}/apply-infra-noindex.sh" "${KMS_MODULE_DIR}/main.tf" \
    "${KMS_MODULE_DIR}/variables.tf" "${INFRA_DIR}/main.tf"

# CryptoKey も削除できないので、鍵を足したら import も足さないと再構築が落ちる。
sed -E 's/^(    "vault-unseal" = \{\})$/\1\n    "cmek-storage"  = {}/' \
  "${KMS_MODULE_DIR}/variables.tf" > "${TMPWORK}/kms-variables-extra.tf"
check "import されていない鍵が増えたら検出" nonzero "cmek-storage" \
  kms_import_addresses_match "$APPLY_INFRA" "${KMS_MODULE_DIR}/main.tf" \
    "${TMPWORK}/kms-variables-extra.tf" "${INFRA_DIR}/main.tf"

# moved ブロックがある間は、state が旧アドレスのままのことがある。それを
# 「state に無い」と数えて import すると、moved の解決先が埋まって次の plan が落ちる。
printf '%s\n' 'module.kms.google_kms_crypto_key.vault_unseal' > "${TMPWORK}/state-old-address.txt"
check "state に旧アドレスが残っていれば import しない" 0 "state にあり" \
  run_drv GCP_STUB_STATE_LIST="${TMPWORK}/state-old-address.txt" \
  -- '' tf_import_if_missing "$INFRA_DIR" \
       'module.kms.google_kms_crypto_key.ephemeral["vault-unseal"]' some-id \
       --moved-from module.kms.google_kms_crypto_key.vault_unseal true

printf '%s\n' 'module.kms.google_kms_key_ring.main' > "${TMPWORK}/state-other.txt"
check "旧アドレスも新アドレスも無ければ import する" 0 "import 完了" \
  run_drv GCP_STUB_STATE_LIST="${TMPWORK}/state-other.txt" \
  -- '' tf_import_if_missing "$INFRA_DIR" \
       'module.kms.google_kms_crypto_key.ephemeral["vault-unseal"]' some-id \
       --moved-from module.kms.google_kms_crypto_key.vault_unseal true

# --moved-from に値が続かないと空文字が state のアドレス一覧に入り、
# grep -qxF "" が空行に当たって「state にあり」と誤判定し得る（import を黙って飛ばす）。
# set -u の生エラーではなく他のガードと同じ文言で落とす。
check "--moved-from に値が無ければ文言付きで落ちる" nonzero "旧アドレスが指定されていません" \
  run_drv GCP_STUB_STATE_LIST="${TMPWORK}/state-other.txt" \
  -- '' tf_import_if_missing "$INFRA_DIR" \
       'module.kms.google_kms_crypto_key.ephemeral["vault-unseal"]' some-id \
       --moved-from

# 実体確認の失敗をすべて「無い」と読むと、権限切れで import を飛ばし apply が already exists で落ちる。
# Cloud DNS は無いとき NOT_FOUND ではなく HTTPError 404 を返す。
check "実体確認が HTTPError 404 なら実体なしとして import しない" 0 "実体なし。apply が新規作成する" \
  run_drv GCP_STUB_STATE_LIST="${TMPWORK}/state-other.txt" GCP_STUB_DNS_ZONE=MISSING \
  -- '' tf_import_if_missing "$INFRA_DIR" google_dns_managed_zone.kong some-id \
       gcloud dns managed-zones describe zone
check "実体確認が読めなければ止める（実体なしとは言わない）" nonzero "実体を確かめられませんでした" \
  run_drv GCP_STUB_STATE_LIST="${TMPWORK}/state-other.txt" GCP_STUB_DNS_ZONE=DENIED \
  -- '' tf_import_if_missing "$INFRA_DIR" google_dns_managed_zone.kong some-id \
       gcloud dns managed-zones describe zone
check "実体確認が読めないときは gcloud のエラーを出す" nonzero "PERMISSION_DENIED" \
  run_drv GCP_STUB_STATE_LIST="${TMPWORK}/state-other.txt" GCP_STUB_DNS_ZONE=DENIED \
  -- '' tf_import_if_missing "$INFRA_DIR" google_dns_managed_zone.kong some-id \
       gcloud dns managed-zones describe zone
check "実体があれば import する" 0 "import 完了" \
  run_drv GCP_STUB_STATE_LIST="${TMPWORK}/state-other.txt" \
  -- '' tf_import_if_missing "$INFRA_DIR" google_dns_managed_zone.kong some-id \
       gcloud dns managed-zones describe zone

check "unseal 鍵の primary 版が有効なら通す" 0 "primary 版は ENABLED" \
  run_drv -- apply-infra assert_unseal_key_usable ring key

# destroy の後は DESTROY_SCHEDULED。import は通り apply も成功するので、ここで止めないと
# Vault の unseal まで気づけない。
check "unseal 鍵の primary 版が破棄予定なら止める" nonzero "DESTROY_SCHEDULED です" \
  run_drv GCP_STUB_KMS_PRIMARY_STATE=DESTROY_SCHEDULED -- apply-infra assert_unseal_key_usable ring key

check "restore だけで止まった版（DISABLED）も止める" nonzero "enable まで要る" \
  run_drv GCP_STUB_KMS_PRIMARY_STATE=DISABLED -- apply-infra assert_unseal_key_usable ring key

# 破棄予定を過ぎた版は restore できない。restore を案内すると、案内どおりにしても進めない。
check "primary 版が DESTROYED なら新しい版を primary にする案内を出す" nonzero "versions create --key=key --keyring=ring .* --primary" \
  run_drv GCP_STUB_KMS_PRIMARY_STATE=DESTROYED -- apply-infra assert_unseal_key_usable ring key
check "primary 版が DESTROYED なら restore を案内しない" nonzero "!versions restore" \
  run_drv GCP_STUB_KMS_PRIMARY_STATE=DESTROYED -- apply-infra assert_unseal_key_usable ring key
# primary 版が無い（空）も戻す版が無い。restore を案内すると行き止まりになる。
check "primary 版が無ければ新しい版を primary にする案内を出す" nonzero "版が （無し） です。戻せない" \
  run_drv GCP_STUB_KMS_PRIMARY_STATE=EMPTY -- apply-infra assert_unseal_key_usable ring key
check "primary 版が無ければ restore を案内しない" nonzero "!versions restore" \
  run_drv GCP_STUB_KMS_PRIMARY_STATE=EMPTY -- apply-infra assert_unseal_key_usable ring key

check "unseal 鍵がまだ無ければ見ない（apply が作る）" 0 "^$" \
  run_drv GCP_STUB_KMS_PRIMARY_STATE=MISSING -- apply-infra assert_unseal_key_usable ring key
# 権限切れを「無い」と読むと、primary 版の確認が黙って飛ぶ。
check "unseal 鍵を読めなければ止める（無いとは言わない）" nonzero "読めませんでした" \
  run_drv GCP_STUB_KMS_PRIMARY_STATE=DENIED -- apply-infra assert_unseal_key_usable ring key

# 削除済みのロールを import すると apply が落ち、同じ ID は 44 日間作り直せない。
check "カスタムロールが生きていれば通す" 0 "^$" \
  run_drv -- apply-infra assert_role_not_deleted infraVaultUnsealKeyGetter
check "カスタムロールが削除済みなら undelete を案内して止める" nonzero "gcloud iam roles undelete infraVaultUnsealKeyGetter" \
  run_drv GCP_STUB_ROLE_DELETED=True -- apply-infra assert_role_not_deleted infraVaultUnsealKeyGetter
# undelete は削除から 7 日まで。過ぎていたら案内どおりにしても戻らない。
check "カスタムロールが削除済みなら 7 日を過ぎたときの進み方も出す" nonzero "過ぎていたら.*role_id を変える" \
  run_drv GCP_STUB_ROLE_DELETED=True -- apply-infra assert_role_not_deleted infraVaultUnsealKeyGetter
check "カスタムロールがまだ無ければ通す（apply が作る）" 0 "^$" \
  run_drv GCP_STUB_ROLE_DELETED=MISSING -- apply-infra assert_role_not_deleted infraVaultUnsealKeyGetter
check "カスタムロールを読めなければ止める（削除済みでないとは言わない）" nonzero "読めませんでした" \
  run_drv GCP_STUB_ROLE_DELETED=DENIED -- apply-infra assert_role_not_deleted infraVaultUnsealKeyGetter

check "prevent_destroy のリソースは全部 import される" 0 "全部 import しています" \
  retained_resources_imported "$APPLY_INFRA" "$INFRA_DIR"

# 以下は上の 1 件が本当に検査しているかの確認。
# 残すリソースを足して import を足し忘れた形（実際に起きていた）。
mkdir -p "${TMPWORK}/infra-extra"
cp "${INFRA_DIR}"/*.tf "${TMPWORK}/infra-extra/"
printf '%s\n' 'resource "google_storage_bucket" "keep" {' '  lifecycle {' '    prevent_destroy = true' '  }' '}' \
  > "${TMPWORK}/infra-extra/extra.tf"
check "import されていない prevent_destroy のリソースを検出" nonzero "google_storage_bucket\.keep" \
  retained_resources_imported "$APPLY_INFRA" "${TMPWORK}/infra-extra"

# prevent_destroy をコメントアウトしても Terraform は付いていないと読む。数えない。
mkdir -p "${TMPWORK}/infra-commented"
cp "${INFRA_DIR}"/*.tf "${TMPWORK}/infra-commented/"
printf '%s\n' 'resource "google_storage_bucket" "gone" {' '  lifecycle {' '    # prevent_destroy = true' '  }' '}' \
  > "${TMPWORK}/infra-commented/extra.tf"
check "コメントアウトした prevent_destroy は数えない" 0 "全部 import しています" \
  retained_resources_imported "$APPLY_INFRA" "${TMPWORK}/infra-commented"

# 逆向き。リソースを改名したのに import 側が旧名のまま。
sed 's/google_dns_managed_zone\.kong"/google_dns_managed_zone.kong_old"/' "$APPLY_INFRA" \
  > "${TMPWORK}/apply-infra-renamed.sh"
check "実在しないアドレスを import していたら検出" nonzero "kong_old" \
  retained_resources_imported "${TMPWORK}/apply-infra-renamed.sh" "$INFRA_DIR"

# import ID の名前はスクリプトが組み立てている。main.tf と食い違うと実体確認が
# 「無い」と答え、import を飛ばして apply が already exists で落ちる。
sed -E 's/^(  local role_id=).*/\1"infraOtherRole"/' "$APPLY_INFRA" > "${TMPWORK}/apply-infra-role.sh"
check "カスタムロールの ID が main.tf とずれたら検出" nonzero "role_id" \
  retained_resources_imported "${TMPWORK}/apply-infra-role.sh" "$INFRA_DIR"

# shellcheck disable=SC2016  # 書き換え後もスクリプト中の文字列のまま残す
sed -E 's/^(  local zone=).*/\1"my-infra-${GCP_ENVIRONMENT}-dns"/' "$APPLY_INFRA" > "${TMPWORK}/apply-infra-zone.sh"
check "ゾーン名が dns.tf とずれたら検出" nonzero "ゾーン名" \
  retained_resources_imported "${TMPWORK}/apply-infra-zone.sh" "$INFRA_DIR"

echo
echo "=== 11. 名前の真実源はリポジトリ側（tfvars とモジュールの導出）==="

# Secret 名をスクリプト側で組み立てていた（"${GCP_PROJECT_ID}-gitlab-runner-token"）。
# 既定値では導出結果と偶然一致するため、動いているうちは気づけない。
# 別プロジェクトを指した状態で、それでもモジュールの導出結果を使うかを見る。
#
# run_sut ではなく run_drv で step_main を直接叩く。run_step は「CI SA identity の
# 単一真実源」の節が見る assert_ci_sa_identity_matches が先に走り、GCP_PROJECT_ID が
# tfvars の project_id と食い違う時点で die するため、run_sut ではこの節の入力
# （別プロジェクト名）を作れない。照合そのものはその節が、run_step に置かれている
# ことは変異
# 「run_step の CI SA 照合を外す」が担保しているので、ここは step_main の
# 振る舞いだけを見る。
write_gcloud_stub '  "secrets describe "*) exit 0 ;;'
check "Secret 名を GCP_PROJECT_ID から組み立てない" 0 "$DERIVED_SECRET_ID" \
  run_drv DRY_RUN=1 GCP_PROJECT_ID=some-other-project -- bootstrap-runner-token step_main
check "別プロジェクト名の Secret を見に行かない" 0 '!some-other-project-gitlab-runner-token' \
  run_drv DRY_RUN=1 GCP_PROJECT_ID=some-other-project -- bootstrap-runner-token step_main
write_gcloud_stub

# 上の前提。モジュールが local を経由せず var を直接使う形に戻ると、空文字が
# そのまま secret_id になり、導出も precondition も効かなくなる。
check "モジュールは導出した local を secret_id に使う" 0 'local\.runner_token_secret_id' \
  grep -E '^ *secret_id *= *local\.runner_token_secret_id' "$RUNNER_MOD_MAIN"

# setup の infra の plan は apply SA で取る（plan SA は Slack トークンの Secret を読めず、enabled = true で落ちる）。
# shellcheck disable=SC2016  # 本体の行を literal で探す
check "apply-infra は infra の plan も apply SA で取る" 0 'CI_APPLY_SA" "\$CI_APPLY_SA' \
  grep -F 'tf_plan_and_apply "$TF_INFRA_DIR" "gcp/${GCP_ENVIRONMENT}/infra" "$CI_APPLY_SA" "$CI_APPLY_SA"' "$APPLY_INFRA"

# 保存しない確認用の plan を plan SA で取る（plan 用ロールの不足を作り直しの中で見つける）。
# shellcheck disable=SC2016  # 本体の行を literal で探す
check "apply-infra は plan SA で保存しない plan を取る" 0 'CI_PLAN_SA" -chdir="\$dir" plan -input=false -lock=false' \
  grep -F 'tf_as "$CI_PLAN_SA" -chdir="$dir" plan -input=false -lock=false' "$APPLY_INFRA"
check "確認用の plan は read_token = false で、-out を付けない" 0 'read_token=false' \
  grep -F 'TF_VAR_audit_log_alerts_read_token=false' "$APPLY_INFRA"
# shellcheck disable=SC2016  # 本体の行を literal で探す
check "apply-infra の step が確認用の plan を呼ぶ" 0 'plan_role_check "\$TF_INFRA_DIR"' \
  grep -F 'plan_role_check "$TF_INFRA_DIR"' "$APPLY_INFRA"
# shellcheck disable=SC2016  # 本体の行を literal で探す
check "確認用の plan に -out を付けない" 0 '!-out' \
  grep -F 'tf_as "$CI_PLAN_SA" -chdir="$dir" plan -input=false -lock=false' "$APPLY_INFRA"

# 本体の照合。config.sh は apply 前に名前が要るため Terraform の導出を写している。
# 片方だけ規約を変えたらここで落ちる。
expect_eq "config.sh の Secret 名が Terraform の導出と一致する" "$DERIVED_SECRET_ID" \
  "$(run_drv -- '' show_config_value RUNNER_TOKEN_SECRET_ID)"

# 上は展開後の値の比較なので、config.sh がリテラルを持っていても既定値では通る。
# 環境名を埋め込んだ式であること自体をここで固定する（リテラル化の唯一の検知元）。
check "config.sh の Secret 名は環境名を埋め込んだ式である" 0 'RUNNER_TOKEN_SECRET_ID' \
  grep -Fx "readonly RUNNER_TOKEN_SECRET_ID=\"${CONFIG_SECRET_EXPR}\"" "$CONFIG_SH"

# CI（.gitlab-ci.yml）を出どころに config.sh 側の式の形を突き合わせる。既定環境では
# 展開後の値が一致するため、値の比較では test リテラルへの逆戻りを検出できない。
# CI 側も同時に戻ると照合が一致するので、${GCP_ENVIRONMENT} が無ければ落とす。
# 診断は必ず >&2。呼び出しが $( ) なので stdout に出すと変数に飲まれて画面に何も出ない。
ci_env_value() {
  local key="$1" value
  value="$(sed -nE "s#^  ${key}: \"([^\"]+)\"[[:space:]]*\$#\1#p" "$CI_FILE" | head -1)"
  [[ -n "$value" ]] \
    || { echo ".gitlab-ci.yml から ${key} を読めない（書式が変わった可能性）" >&2; return 1; }
  printf '%s\n' "$value"
}

# tags: に入る値。GitLab は 1 段しか展開しないので、ここに ${} が書かれた時点で
# ジョブが stuck になる。式へ「直された」ことそのものを落とす。
ci_env_literal() {
  local key="$1" value
  value="$(ci_env_value "$key")" || return 1
  # shellcheck disable=SC2016  # $ と ${ は .gitlab-ci.yml 側の文字列。展開させず literal で探す
  [[ "$value" != *'${'* && "$value" != *'$'[A-Za-z_]* ]] \
    || { echo ".gitlab-ci.yml の ${key} は展開後の値をリテラルで書くこと（GitLab は tags: の変数を 1 段しか展開しない）: ${value}" >&2; return 1; }
  printf '%s\n' "$value"
}

ci_env_expr() {
  local key="$1" value
  value="$(ci_env_value "$key")" || return 1
  # shellcheck disable=SC2016  # ${GCP_ENVIRONMENT} は .gitlab-ci.yml 側の文字列。展開させず literal で照合する
  [[ "$value" == *'${GCP_ENVIRONMENT}'* ]] \
    || { echo ".gitlab-ci.yml の ${key} に \${GCP_ENVIRONMENT} が入っていない: ${value}" >&2; return 1; }
  printf '%s\n' "$value"
}

# $( ) の中の exit はサブシェルで終わるので、失敗は変数に受けて伝播させる。
CI_TF_ROOT="$(ci_env_expr GCP_TF_ROOT)" || exit 1
CI_TF_ROOT_K8S="$(ci_env_expr GCP_TF_ROOT_K8S)" || exit 1
CI_STATE_INFRA="$(ci_env_expr GCP_TF_STATE_NAME)" || exit 1
CI_STATE_K8S="$(ci_env_expr GCP_TF_STATE_NAME_K8S)" || exit 1

check "config.sh の infra root は GCP_TF_ROOT と同じ組み立て" 0 'TF_INFRA_DIR' \
  grep -Fx "TF_INFRA_DIR=\"\${REPO_ROOT}/${CI_TF_ROOT}\"" "$CONFIG_SH"

check "config.sh の k8s root は GCP_TF_ROOT_K8S と同じ組み立て" 0 'TF_K8S_DIR' \
  grep -Fx "TF_K8S_DIR=\"\${REPO_ROOT}/${CI_TF_ROOT_K8S}\"" "$CONFIG_SH"

check "config.sh の infra state 名は GCP_TF_STATE_NAME と同じ組み立て" 0 'TF_STATE_INFRA' \
  grep -Fx "TF_STATE_INFRA=\"${CI_STATE_INFRA}\"" "$CONFIG_SH"

check "config.sh の k8s state 名は GCP_TF_STATE_NAME_K8S と同じ組み立て" 0 'TF_STATE_K8S' \
  grep -Fx "TF_STATE_K8S=\"${CI_STATE_K8S}\"" "$CONFIG_SH"

# Runner タグだけは CI 側が導出できない。GitLab は tags: の変数を 1 段しか展開せず、
# gcp/${GCP_ENVIRONMENT} と書くと tag_list に未展開のまま載って GCP のジョブが全 stuck
# になる（実測）。CI はリテラル・手元は導出という非対称が残るので、式ではなく
# 「CI のリテラルが CI の GCP_ENVIRONMENT と一致するか」を見る。
CI_ENVIRONMENT="$(ci_env_literal GCP_ENVIRONMENT)" || exit 1
CI_RUNNER_TAG="$(ci_env_literal GCP_RUNNER_TAG)" || exit 1

expect_eq "CI の Runner タグは CI の GCP_ENVIRONMENT と揃っている" \
  "gcp/${CI_ENVIRONMENT}" "$CI_RUNNER_TAG"

# shellcheck disable=SC2016  # ${GCP_ENVIRONMENT} は config.sh 側の文字列。展開させず literal で照合する
check "config.sh の Runner タグは GCP_ENVIRONMENT から導出する" 0 'RUNNER_TAGS' \
  grep -Fx 'readonly RUNNER_TAGS=(self-hosted "gcp/${GCP_ENVIRONMENT}")' "$CONFIG_SH"

# 上の 2 本は「CI の中で閉じた整合」と「手元の式の形」しか見ない。CI と手元がそれぞれ
# 整合したまま別の環境を指す形（CI だけ staging に揃える）は両方とも通る。導出の入力
# である config.sh の既定値まで見て、3 点セットで固定する。ここがずれると
# bootstrap-runner-token が案内するタグと .gcp_terraform_*_base が要求するタグが
# 食い違い、glrt- で登録し終えてから GCP のジョブが全 stuck になる（後から直せない）。
CONFIG_ENV_DEFAULT="$(sed -nE 's/^: "\$\{GCP_ENVIRONMENT:=([^}]+)\}"$/\1/p' "$CONFIG_SH" | head -1)"
[[ -n "$CONFIG_ENV_DEFAULT" ]] \
  || { echo "config.sh から GCP_ENVIRONMENT の既定値を読めない（書式が変わった可能性）" >&2; exit 1; }

expect_eq "config.sh の既定 GCP_ENVIRONMENT は CI の GCP_ENVIRONMENT と同じ" \
  "$CI_ENVIRONMENT" "$CONFIG_ENV_DEFAULT"

# 上のガードは .gitlab-ci.yml から消えても値の照合には現れない（静的検査が読むのは
# ファイル上の値だけで、パイプライン変数で上書きされた経路は見えない）。行そのものを固定する。
# shellcheck disable=SC2016  # ${...} は .gitlab-ci.yml 側の文字列。展開させず literal で照合する
check "CI に Runner タグと GCP_ENVIRONMENT の実行時ガードがある" 0 'GCP_RUNNER_TAG' \
  grep -F 'if [ "${GCP_RUNNER_TAG}" != "gcp/${GCP_ENVIRONMENT}" ]; then' "$CI_FILE"

# 明示指定は変数としては残っているが、指定すると Terraform は tfvars の名前で
# Secret を作り、bootstrap は導出した名前にトークンを入れに行ってずれる。
# 使うなら config.sh も同時に直す必要があるので、書かれたこと自体を落とす。
check "tfvars は Secret 名を明示しない（導出に委ねる）" nonzero '!runner_token_secret_id' \
  grep -nE '^ *runner_token_secret_id *=' "${INFRA_DIR}/terraform.tfvars"

# 診断ログのゾーンも同じ扱い。config.sh に写していた頃は、ずれても
# get-serial-port-output が probe で潰されて黙って空になり、Runner が online に
# ならなかったときの唯一の手掛かりが消えていた。
TFVARS_ZONE="$(awk '/^gitlab_runner = \{/ { inb = 1; next } inb && /^\}/ { inb = 0 }
                    inb && /^  zone[[:space:]]*=/ { sub(/^[^"]*"/, ""); sub(/".*$/, ""); print }' \
  "${INFRA_DIR}/terraform.tfvars")"
[[ -n "$TFVARS_ZONE" ]] || { echo "terraform.tfvars から gitlab_runner.zone を読めない"; exit 1; }

expect_eq "tfvars から Runner のゾーンを読む" "$TFVARS_ZONE" \
  "$(run_drv -- '' tfvars_value "${INFRA_DIR}/terraform.tfvars" gitlab_runner.zone)"

# shellcheck disable=SC2016  # $config はスクリプトのソースの文字列として照合する（展開しない）
check "ゾーンをスクリプト側に写し直していない（tfvars を読んだ値から取る）" 0 'gcp_runner_config_value "\$config" zone' \
  grep -rn 'gcp_runner_config_value "$config" zone' "${ROOT}/scripts/setup-gcp-test/verify-runner.sh"

check "ゾーンのリテラルがスクリプトに残っていない" nonzero "!${TFVARS_ZONE}" \
  grep -rn -- "$TFVARS_ZONE" "${ROOT}/scripts/setup-gcp-test/"

# tfvars に無い名前（KMS の keyring / 鍵、Runner の VM 名）は、モジュールの
# local.name_prefix を写している。写した先が黙ってずれると import と診断が
# 別の実体を指すので、写し元の形をここで固定する。
check "kms の name_prefix は my-infra-<環境>" 0 'my-infra' \
  grep -xE '  name_prefix = "my-infra-\$\{var\.environment\}"' "${KMS_MODULE_DIR}/main.tf"

# Runner の VM 名は name_prefix と接尾辞の 2 つでできている。片方だけ固定すると
# もう片方が変わったときに素通りするので、両方を別々に見る。
check "Runner モジュールの name_prefix は my-infra-<環境>" 0 'my-infra' \
  grep -xE '  name_prefix = "my-infra-\$\{var\.environment\}"' \
    "${ROOT}/terraform/modules/gcp/gitlab-runner/main.tf"

check "Runner の VM 名は name_prefix + -gitlab-runner" 0 'gitlab-runner' \
  grep -xE '  instance_name = "\$\{local\.name_prefix\}-gitlab-runner"' \
    "${ROOT}/terraform/modules/gcp/gitlab-runner/main.tf"

# 行末コメントに引用符付きの = があると、貪欲な `.*=` はそちらの値を返す。
# 置換自体は成立するので「読めませんでした」のガードには当たらず、黙ってずれる。
# 当該 tfvars は行末コメントを常用しているので、今の 2 キーにたまたま
# 引用符が無いだけの状態になっている。
printf 'k = "good" # 旧版 = "bad" は使わない\n' > "${TMPWORK}/comment.tfvars"
expect_eq "行末コメントの引用符を値と取り違えない" "good" \
  "$(run_drv -- '' tfvars_value "${TMPWORK}/comment.tfvars" k)"

# 値の後ろにコメント以外が続くのは書式変更。読めたことにしない。
printf 'k = "good" trailing junk\n' > "${TMPWORK}/trailing.tfvars"
check "値の後ろに何か付いていたら書式変更として止まる" nonzero "読めませんでした" \
  run_drv -- '' tfvars_value "${TMPWORK}/trailing.tfvars" k

# ブロックを跨いで重複するキーは、ブロック名を付けないと区別できない。
# die の文言が tfvars を直させる方向に読めると、直すべき呼び出し側に目が行かない。
check "重複するキーはブロック名なしでは読まない" nonzero "ブロック名" \
  run_drv -- '' tfvars_value "${INFRA_DIR}/terraform.tfvars" disk_type

expect_eq "ブロック名を付ければ重複するキーも読める" "pd-standard" \
  "$(run_drv -- '' tfvars_value "${INFRA_DIR}/terraform.tfvars" node_groups.disk_type)"

# ブロックが無いことを「キーが 0 件」に丸めると、直すべき場所が tfvars なのか
# 呼び方なのか分からなくなる。
check "存在しないブロックをキー不在と混同しない" nonzero "ブロックがありません" \
  run_drv -- '' tfvars_value "${INFRA_DIR}/terraform.tfvars" no_such_block.zone

# 読めなかったことを空文字で返すと、呼び出し側は「そういう値」として使ってしまう。
check "無いキーを空で返さない" nonzero "0 件です" \
  run_drv -- '' tfvars_value "${INFRA_DIR}/terraform.tfvars" no_such_key

# 「読めなかった」と「そう書かれていない」は別。前者を後者に丸めると、
# ファイルを取り違えていても「キーが無い」としか出ず、原因にたどり着けない。
check "読めないファイルをキー不在と混同しない" nonzero "読めません" \
  run_drv -- '' tfvars_value "${TMPWORK}/no-such-file.tfvars" runner_token_secret_id

printf 'k = "a"\nk = "b"\n' > "${TMPWORK}/dup.tfvars"
check "同名キーが複数あれば止まる" nonzero "2 件です" \
  run_drv -- '' tfvars_value "${TMPWORK}/dup.tfvars" k

printf 'k = 17\n' > "${TMPWORK}/bare.tfvars"
check "引用符の無い値は書式変更として止まる" nonzero "読めませんでした" \
  run_drv -- '' tfvars_value "${TMPWORK}/bare.tfvars" k

# 空の値は tfvars として正当な書式。止めるのは変えないが、「書式が変わった」と
# 言うと次に踏んだ人が tfvars の書き方を疑って的外れな場所を探す。
printf 'k = ""\n' > "${TMPWORK}/empty.tfvars"
check "空の値を書式変更と混同しない" nonzero "値が空です" \
  run_drv -- '' tfvars_value "${TMPWORK}/empty.tfvars" k

echo
echo "=== 12. 検査が起動する条件 ==="

# この spec が読むのはスクリプトだけではない。terraform 側を読む検査は、
# その terraform を触る MR で起動しなければ「事故が起きた時にだけ走らない検査」になる。
# 同じジョブが走らせる mutation も terraform を直接書き換えるので、併せて渡す。
# 片方だけ渡すと、変異の対象を増やしたときに静かにずれる。

# runner_template_spec も同じ形の changes: を持ち、同じ腐り方をする。
# 検査を setup_test_spec だけに掛けると、隣のジョブに同じ穴が残る。
check "changes: が runner_template_spec の入力を覆っている" 0 "覆っています" \
  ci_changes_cover_spec_inputs "$CI_FILE" runner_template_spec_changes \
    "${HERE}/gcp-runner-startup-script.spec.sh" "${HERE}/gcp-runner-startup-script.mutation.sh"

# 差分モード（--diff-base）で全件に倒すファイルの一覧が、実在するファイルを指しているか。
check "変異テストの FULL_RUN_PATHS がすべて実在する" 0 "すべて実在します" \
  mutation_full_run_paths_exist "${HERE}/setup-gcp-test.mutation.sh"
# 上の 1 件が本当に見ているかの確認。改名に追従していない形と、一覧そのものを読めない形。
sed 's#^  scripts/tests/fake-gitlab\.sh$#  scripts/tests/fake-gitlab-renamed.sh#' \
  "${HERE}/setup-gcp-test.mutation.sh" > "${TMPWORK}/mutation-stale-full-run.sh"
check "FULL_RUN_PATHS に無いファイルが残っていたら検出" nonzero "fake-gitlab-renamed.sh がファイルとしてありません" \
  mutation_full_run_paths_exist "${TMPWORK}/mutation-stale-full-run.sh"
sed 's#^FULL_RUN_PATHS=($#ALWAYS_FULL=(#' \
  "${HERE}/setup-gcp-test.mutation.sh" > "${TMPWORK}/mutation-renamed-full-run.sh"
check "FULL_RUN_PATHS を読めなくなったら検出" nonzero "FULL_RUN_PATHS を読めませんでした" \
  mutation_full_run_paths_exist "${TMPWORK}/mutation-renamed-full-run.sh"
# 実行コードの置き場所にあるファイルは、変異の対象・全件に倒すファイル・除外のどれかに載っている。
# 上の 1 件が本当に見ているかの確認。載っていたステップを一覧から外した形。
sed '\#^  scripts/setup-gcp-test/enable-apis\.sh$#d' \
  "${HERE}/setup-gcp-test.mutation.sh" > "${TMPWORK}/mutation-step-uncovered.sh"
check "どこにも載っていないステップを検出" nonzero "scripts/setup-gcp-test/enable-apis.sh が TARGETS にも" \
  mutation_code_covered "${TMPWORK}/mutation-step-uncovered.sh" "$ROOT"
# ステップでない補助と scripts/lib/ の新しい共通処理を足した形は、置き場所だけを写した小さなルートで作る。
coverage_root="${TMPWORK}/coverage-root"
mkdir -p "${coverage_root}/scripts/setup-gcp-test/lib" "${coverage_root}/scripts/lib"
: > "${coverage_root}/scripts/setup-gcp-test/lib/common.sh"
: > "${coverage_root}/scripts/lib/aws-fis.sh"
: > "${coverage_root}/scripts/lib/kong-slo.sh"
: > "${coverage_root}/scripts/setup-gcp-test/new-helper.sh"
check "置き場所に足した補助スクリプトを検出" nonzero "scripts/setup-gcp-test/new-helper.sh が TARGETS にも" \
  mutation_code_covered "${HERE}/setup-gcp-test.mutation.sh" "$coverage_root"
rm -f "${coverage_root}/scripts/setup-gcp-test/new-helper.sh"
: > "${coverage_root}/scripts/lib/new_common.py"
check "scripts/lib に足した共通処理を検出" nonzero "scripts/lib/new_common.py が TARGETS にも" \
  mutation_code_covered "${HERE}/setup-gcp-test.mutation.sh" "$coverage_root"
rm -f "${coverage_root}/scripts/lib/new_common.py"
# 除外したファイルを、spec が実行するコードが使い始めた形と、除外のファイルが無くなった形。
printf 'source ../../lib/kong-slo.sh\n' > "${coverage_root}/scripts/setup-gcp-test/lib/common.sh"
check "除外したファイルを実行コードが参照したら検出" nonzero "kong-slo.sh を scripts/setup-gcp-test/lib/ が参照しています" \
  mutation_code_covered "${HERE}/setup-gcp-test.mutation.sh" "$coverage_root"
: > "${coverage_root}/scripts/setup-gcp-test/lib/common.sh"
rm -f "${coverage_root}/scripts/lib/aws-fis.sh"
check "除外の一覧に無くなったファイルが残っていたら検出" nonzero "aws-fis.sh がファイルとしてありません" \
  mutation_code_covered "${HERE}/setup-gcp-test.mutation.sh" "$coverage_root"
sed 's#^DIFF_COVERAGE_EXEMPT=($#NOT_RUN_BY_SPEC=(#' \
  "${HERE}/setup-gcp-test.mutation.sh" > "${TMPWORK}/mutation-renamed-exempt.sh"
check "DIFF_COVERAGE_EXEMPT を読めなくなったら検出" nonzero "DIFF_COVERAGE_EXEMPT を読めませんでした" \
  mutation_code_covered "${TMPWORK}/mutation-renamed-exempt.sh" "$ROOT"
# --diff-base の引数の誤りは、変異を数える前に止まる（黙って全件や別の絞り方で走らせない）。
# どれも引数を読んだところで終わるので、変異テストは回らない。
check "変異テストの --diff-base に値が無ければ止める" 2 "基準のコミットが必要です" \
  bash "${HERE}/setup-gcp-test.mutation.sh" --diff-base
check "変異テストの --diff-base と --match の併用を止める" 2 "併用できません" \
  bash "${HERE}/setup-gcp-test.mutation.sh" --diff-base HEAD --match x
check "変異テストの --changed を --shard なしで渡したら止める" 2 "--shard と一緒に指定してください" \
  bash "${HERE}/setup-gcp-test.mutation.sh" --changed /dev/null

# 上の 1 件が本当に見ているかの確認。壊し方ごとに 1 つ。
# shellcheck disable=SC2016  # $MUTATION_DIFF_BASE は YAML に書く文字列で、展開させない
grep -vxF '    - bash scripts/tests/setup-gcp-test.mutation.sh --diff-base "$MUTATION_DIFF_BASE"' "$CI_FILE" > "${TMPWORK}/ci-no-gcp-mutation.yml"
check "setup_test_mutation_gcp から GCP の変異テストが消えたら検出" nonzero "setup_test_mutation_gcp に「- bash scripts/tests/setup-gcp-test.mutation.sh --diff-base" \
  ci_mutation_job_wired "${TMPWORK}/ci-no-gcp-mutation.yml"
grep -vxF '    - bash scripts/tests/setup-gcp-test.mutation.sh --anchors' "$CI_FILE" > "${TMPWORK}/ci-no-anchors.yml"
check "setup_test_spec から --anchors が消えたら検出" nonzero "setup_test_spec に「- bash scripts/tests/setup-gcp-test.mutation.sh --anchors」の行がありません" \
  ci_mutation_job_wired "${TMPWORK}/ci-no-anchors.yml"
grep -vxF '    - job: setup_test_spec' "$CI_FILE" > "${TMPWORK}/ci-no-needs.yml"
check "変異テストのジョブの needs が消えたら検出" nonzero "job: setup_test_spec」の行がありません" \
  ci_mutation_job_wired "${TMPWORK}/ci-no-needs.yml"
# 変異テストのジョブの rules（手動）。壊し方ごとに 1 つ。
awk '/^setup_test_mutation_gcp:$/ { job = 1 } /^[^ #]/ && !/^setup_test_mutation_gcp:$/ { job = 0 } job && /^    - if: / && !done { sub(/merge_request_event/, "web"); done = 1 } { print }' "$CI_FILE" > "${TMPWORK}/ci-mutation-if-drift.yml"
check "変異テストのジョブの rules の if が spec とずれたら検出" nonzero "setup_test_mutation_gcp の rules の if が setup_test_spec と同じ並びではありません" \
  ci_mutation_job_wired "${TMPWORK}/ci-mutation-if-drift.yml"
awk '/^setup_test_mutation_gcp:$/ { job = 1 } /^[^ #]/ && !/^setup_test_mutation_gcp:$/ { job = 0 } job && $0 == "      when: manual" && !done { done = 1; next } { print }' "$CI_FILE" > "${TMPWORK}/ci-mutation-not-manual.yml"
check "変異テストのジョブの rules から when: manual が 1 つ消えたら検出（MR ごとに自動で走る）" nonzero "setup_test_mutation_gcp の rules が、spec の if ごとに" \
  ci_mutation_job_wired "${TMPWORK}/ci-mutation-not-manual.yml"
# 1 つの項目から when: manual を消し、別の項目に 2 本付ける（本数は合う）。
awk '/^setup_test_mutation_gcp:$/ { job = 1 } /^[^ #]/ && !/^setup_test_mutation_gcp:$/ { job = 0 } job && $0 == "      when: manual" { n++; if (n == 1) next; if (n == 2) print } { print }' "$CI_FILE" > "${TMPWORK}/ci-mutation-manual-moved.yml"
check "変異テストのジョブの when: manual を項目の間で入れ替えたら検出（本数は合う）" nonzero "setup_test_mutation_gcp の rules が、spec の if ごとに" \
  ci_mutation_job_wired "${TMPWORK}/ci-mutation-manual-moved.yml"
sed 's/^setup_test_mutation_gcp:$/setup_test_mutation_renamed:/' "$CI_FILE" > "${TMPWORK}/ci-no-mutation-job.yml"
check "setup_test_mutation_gcp のジョブが無ければ合格にしない" nonzero "setup_test_mutation_gcp のジョブが見つかりません" \
  ci_mutation_job_wired "${TMPWORK}/ci-no-mutation-job.yml"
awk '{ print } /^setup_test_spec:$/ { print "  allow_failure: true" }' "$CI_FILE" > "${TMPWORK}/ci-spec-allow-failure.yml"
check "setup_test_spec に allow_failure が付いたら検出" nonzero "setup_test_spec に allow_failure か when" \
  ci_mutation_job_wired "${TMPWORK}/ci-spec-allow-failure.yml"
awk '{ print } /^setup_test_spec:$/ { print "  when: manual" }' "$CI_FILE" > "${TMPWORK}/ci-spec-manual.yml"
check "setup_test_spec に when が付いたら検出" nonzero "setup_test_spec に allow_failure か when" \
  ci_mutation_job_wired "${TMPWORK}/ci-spec-manual.yml"
# rules の項目に付けた allow_failure。
awk '{ print } /^      changes: &setup_test_spec_changes$/ && !done { print "      allow_failure: true"; done = 1 }' "$CI_FILE" > "${TMPWORK}/ci-rules-allow-failure.yml"
check "rules の項目に allow_failure が付いたら検出" nonzero "setup_test_spec に allow_failure か when" \
  ci_mutation_job_wired "${TMPWORK}/ci-rules-allow-failure.yml"
awk '{ print } /^setup_test_mutation_gcp:$/ { print "  extends: .some_template" }' "$CI_FILE" > "${TMPWORK}/ci-mutation-extends.yml"
check "setup_test_mutation_gcp が extends を持ったら検出" nonzero "extends: か <<: で別の定義を取り込んでいます" \
  ci_mutation_job_wired "${TMPWORK}/ci-mutation-extends.yml"
# rules の先頭の - when: never はジョブごと消す（allow_failure も要らない）。never も例外にしない。
awk '{ print } /^setup_test_spec:$/ { on = 1 } on && /^  rules:$/ { print "    - when: never"; on = 0 }' "$CI_FILE" > "${TMPWORK}/ci-rules-when-never.yml"
check "rules の先頭に when: never が付いたら検出" nonzero "setup_test_spec に allow_failure か when" \
  ci_mutation_job_wired "${TMPWORK}/ci-rules-when-never.yml"
# flow 形式・引用符付きのキーも同じ意味になる。
awk '{ print } /^setup_test_spec:$/ { on = 1 } on && /^  rules:$/ { print "    - { if: '"'"'$CI_PIPELINE_SOURCE == \"merge_request_event\"'"'"', \"allow_failure\": true }"; on = 0 }' "$CI_FILE" > "${TMPWORK}/ci-rules-flow.yml"
check "flow 形式・引用符付きのキーの allow_failure も検出" nonzero "setup_test_spec に allow_failure か when" \
  ci_mutation_job_wired "${TMPWORK}/ci-rules-flow.yml"
awk '{ print } /^setup_test_mutation_gcp:$/ { print "  <<: *some_anchor" }' "$CI_FILE" > "${TMPWORK}/ci-mutation-merge-key.yml"
check "setup_test_mutation_gcp が <<: を持ったら検出" nonzero "extends: か <<: で別の定義を取り込んでいます" \
  ci_mutation_job_wired "${TMPWORK}/ci-mutation-merge-key.yml"
awk '{ print } /^default:$/ { print "  allow_failure: true" }' "$CI_FILE" > "${TMPWORK}/ci-default-allow-failure.yml"
check "default: に allow_failure が付いたら検出" nonzero "default: に allow_failure:" \
  ci_mutation_job_wired "${TMPWORK}/ci-default-allow-failure.yml"
# 平日 22:30 の全件実行と通知。壊し方ごとに 1 つ。
check "全件実行と通知のジョブの配線（全件の呼び出し・tags・artifacts・rules・when: always）" 0 "そろっています" \
  ci_mutation_full_wired "$CI_FILE"
sed 's/^setup_test_mutation_full:$/setup_test_mutation_renamed_full:/' "$CI_FILE" > "${TMPWORK}/ci-full-no-job.yml"
check "全件実行のジョブが無ければ合格にしない" nonzero "setup_test_mutation_full のジョブが見つかりません" \
  ci_mutation_full_wired "${TMPWORK}/ci-full-no-job.yml"
# shellcheck disable=SC2016  # ${t} は YAML に書く文字列で、展開させない
sed 's/p=0; bash "scripts\/tests\/${t}.mutation.sh" || p=/p=0; bash "scripts\/tests\/${t}.mutation.sh" --anchors || p=/' "$CI_FILE" > "${TMPWORK}/ci-full-anchors.yml"
check "全件実行のジョブが全件以外を呼んだら検出" nonzero "引数なし（全件）で順に呼ぶ形になっていません" \
  ci_mutation_full_wired "${TMPWORK}/ci-full-anchors.yml"
sed 's/^        for t in setup-gcp-test setup-test gitlab-runner; do$/        for t in setup-gcp-test gitlab-runner; do/' "$CI_FILE" > "${TMPWORK}/ci-full-no-aws.yml"
check "全件実行のジョブから AWS の変異テストが消えたら検出" nonzero "変異テスト 3 本（setup-gcp-test・setup-test・gitlab-runner）" \
  ci_mutation_full_wired "${TMPWORK}/ci-full-no-aws.yml"
sed 's/^          \[ "\$r" -ne 0 \] || r="\$p"$/          r="$p"/' "$CI_FILE" > "${TMPWORK}/ci-full-last-rc.yml"
check "全件実行のジョブが最後の 1 本の終了コードで上書きしたら検出（先に落ちた 1 本が緑に化ける）" nonzero "-ne 0 \] \|\| r=.*」の行がありません" \
  ci_mutation_full_wired "${TMPWORK}/ci-full-last-rc.yml"
awk '/^setup_test_mutation_full:$/ { on = 1 } on && /^  tags:$/ { print "  tags: *tags_shared"; skip = 1; on = 0; next } skip && /^    - / { next } { skip = 0; print }' "$CI_FILE" > "${TMPWORK}/ci-full-tags-shared.yml"
check "全件実行のジョブの tags を tags_shared にしたら検出" nonzero "setup_test_mutation_full の tags が self-hosted と test" \
  ci_mutation_full_wired "${TMPWORK}/ci-full-tags-shared.yml"
awk '/^setup_test_mutation_full:$/ { on = 1 } on && $0 == "    when: always" { on = 0; next } { print }' "$CI_FILE" > "${TMPWORK}/ci-full-artifacts.yml"
check "全件実行の artifacts から when: always が消えたら検出" nonzero "artifacts が when: always で" \
  ci_mutation_full_wired "${TMPWORK}/ci-full-artifacts.yml"
awk '{ print } /^setup_test_mutation_full:$/ { on = 1 } on && /^  rules:$/ { print "    - !reference [setup_test_spec, rules]"; on = 0 }' "$CI_FILE" > "${TMPWORK}/ci-full-mr-rules.yml"
check "全件実行のジョブが MR の rules を取り込んだら検出" nonzero "setup_test_mutation_full の rules が MUTATION_JOB" \
  ci_mutation_full_wired "${TMPWORK}/ci-full-mr-rules.yml"
# shellcheck disable=SC2016  # $CI_PIPELINE_SOURCE は YAML に書く文字列で、展開させない
awk '{ print } /^setup_test_mutation_full:$/ { on = 1 } on && /^  rules:$/ { print "    - if: '"'"'$CI_PIPELINE_SOURCE == \"web\" && $MUTATION_JOB == \"full\"'"'"'"; on = 0 }' "$CI_FILE" > "${TMPWORK}/ci-full-web.yml"
check "全件実行のジョブが web の rule を持ったら検出" nonzero "setup_test_mutation_full の rules に schedule 以外のものがあります" \
  ci_mutation_full_wired "${TMPWORK}/ci-full-web.yml"
# shellcheck disable=SC2016  # $CI_PIPELINE_SOURCE は YAML に書く文字列で、展開させない
sed 's/^\(    - if: .$CI_PIPELINE_SOURCE == "schedule" && $MUTATION_JOB == "full"\)'"'"'$/\1 || $CI_PIPELINE_SOURCE == "web"'"'"'/' "$CI_FILE" > "${TMPWORK}/ci-full-web-or.yml"
check "全件実行の rule の行末に || で web を足したら検出" nonzero "setup_test_mutation_full の rules に schedule 以外のものがあります" \
  ci_mutation_full_wired "${TMPWORK}/ci-full-web-or.yml"
# shellcheck disable=SC2016  # $CI_PIPELINE_SOURCE は YAML に書く文字列で、展開させない
awk '{ print } /^notify:mutation-full:$/ { on = 1 } on && /^  rules:$/ { print "    - if: '"'"'$CI_PIPELINE_SOURCE == \"schedule\"'"'"'"; print "      when: always"; on = 0 }' "$CI_FILE" > "${TMPWORK}/ci-notify-any-schedule.yml"
check "通知のジョブが MUTATION_JOB を見ない rule を持ったら検出" nonzero "notify:mutation-full の rules が MUTATION_JOB" \
  ci_mutation_full_wired "${TMPWORK}/ci-notify-any-schedule.yml"
sed 's/^      artifacts: true$/      artifacts: false/' "$CI_FILE" > "${TMPWORK}/ci-notify-no-artifacts.yml"
check "通知のジョブが結果を受け取らなくなったら検出" nonzero "needs の artifacts: true で受け取っていません" \
  ci_mutation_full_wired "${TMPWORK}/ci-notify-no-artifacts.yml"
awk '/^notify:mutation-full:$/ { on = 1 } on && $0 == "      when: always" && !done { done = 1; next } { print }' "$CI_FILE" > "${TMPWORK}/ci-notify-no-always.yml"
check "通知のジョブの rules から when: always が 1 つ消えたら検出" nonzero "when: always が付いていません" \
  ci_mutation_full_wired "${TMPWORK}/ci-notify-no-always.yml"
sed 's/mutation-full-report.sh message mutation-full-result.txt /mutation-full-report.sh message missing.txt /' "$CI_FILE" > "${TMPWORK}/ci-notify-no-report.yml"
check "通知のジョブが結果のファイルから本文を作らなくなったら検出" nonzero "mutation-full-report.sh message で本文を作っていません" \
  ci_mutation_full_wired "${TMPWORK}/ci-notify-no-report.yml"
# shellcheck disable=SC2016  # $rc は YAML に書く文字列で、展開させない
grep -vxF '      exit "$rc"' "$CI_FILE" > "${TMPWORK}/ci-full-no-exit.yml"
check "全件実行のジョブが終了コードで抜けなくなったら検出" nonzero "変異テストの終了コードで抜ける形になっていません" \
  ci_mutation_full_wired "${TMPWORK}/ci-full-no-exit.yml"
awk '/^notify:mutation-full:$/ { on = 1 } on && $0 == "        exit 1" { on = 0; next } { print }' "$CI_FILE" > "${TMPWORK}/ci-notify-no-webhook-guard.yml"
check "通知のジョブが宛先の無いときに落ちなくなったら検出" nonzero "宛先（SLACK_WEBHOOK_MONITORING）が無いときに落とす分岐がありません" \
  ci_mutation_full_wired "${TMPWORK}/ci-notify-no-webhook-guard.yml"
grep -vxF '      - mutation-full.log' "$CI_FILE" > "${TMPWORK}/ci-full-no-log-artifact.yml"
check "全件実行の artifacts から mutation-full.log が消えたら検出" nonzero "mutation-full-result.txt と mutation-full.log を残していません" \
  ci_mutation_full_wired "${TMPWORK}/ci-full-no-log-artifact.yml"
sed 's/curl -sSf --max-time 60 -X POST/curl -sSf -X POST/' "$CI_FILE" > "${TMPWORK}/ci-notify-no-max-time.yml"
check "通知の curl から --max-time が消えたら検出" nonzero "curl に --max-time 60 がありません" \
  ci_mutation_full_wired "${TMPWORK}/ci-notify-no-max-time.yml"
grep -v '^    RUNNER_SCRIPT_TIMEOUT: ' "$CI_FILE" > "${TMPWORK}/ci-full-no-script-timeout.yml"
check "全件実行のジョブから RUNNER_SCRIPT_TIMEOUT が消えたら検出" nonzero "RUNNER_SCRIPT_TIMEOUT [+] RUNNER_AFTER_SCRIPT_TIMEOUT（無し" \
  ci_mutation_full_wired "${TMPWORK}/ci-full-no-script-timeout.yml"
sed 's/^    RUNNER_SCRIPT_TIMEOUT: .*/    RUNNER_SCRIPT_TIMEOUT: 715m/' "$CI_FILE" > "${TMPWORK}/ci-full-script-timeout-long.yml"
check "RUNNER_SCRIPT_TIMEOUT を延ばしてジョブの timeout に届いたら検出" nonzero "RUNNER_SCRIPT_TIMEOUT [+] RUNNER_AFTER_SCRIPT_TIMEOUT（715 [+] 5 分）" \
  ci_mutation_full_wired "${TMPWORK}/ci-full-script-timeout-long.yml"
grep -vF "printf 'cut=%s" "$CI_FILE" > "${TMPWORK}/ci-full-no-cut.yml"
check "全件実行の after_script が cut= を書かなくなったら検出" nonzero "after_script が、途中で切れたときに" \
  ci_mutation_full_wired "${TMPWORK}/ci-full-no-cut.yml"
# after_script を実際に流す。途中で切れた（ログだけ）・完走・始まる前に落ちた・まとめの最中に落ちた、の 4 通り。
mf_after() {  # <.gitlab-ci.yml> <ログ> <rc> <結果> <status>: 各ファイルを置いた一時ディレクトリで流す
  local d; d="$(mktemp -d "${TMPWORK}/mf-after.XXXXXX")"
  [[ "$2" == 1 ]] && echo partial > "${d}/mutation-full.log"
  [[ "$3" == 1 ]] && echo 1 > "${d}/mutation-full.rc"
  [[ "$4" == 1 ]] && printf 'rc=1\nmissed=2\n' > "${d}/mutation-full-result.txt"
  ci_mutation_full_after_script "$1" "$d" "$5"
}
expect_eq "全件実行の after_script: 変異テストの途中で切れたら cut=<CI_JOB_STATUS> を書く" "cut=timedout" "$(mf_after "$CI_FILE" 1 0 0 timedout)"
expect_eq "全件実行の after_script: 完走して結果があれば書き換えない" "$(printf 'rc=1\nmissed=2')" "$(mf_after "$CI_FILE" 1 1 1 failed)"
expect_eq "全件実行の after_script: ログが無い（変異テストの前に落ちた）なら書かない" "無し" "$(mf_after "$CI_FILE" 0 0 0 failed)"
expect_eq "全件実行の after_script: 終了コードがある（まとめの最中に落ちた）なら書かない" "無し" "$(mf_after "$CI_FILE" 1 1 0 failed)"
# script の時間切れでは外側の bash が最後まで走り、終了コードと結果を書いてしまう（実測）。上書きする。
expect_eq "全件実行の after_script: 時間切れなら書かれた結果も cut=timedout で上書きする" "cut=timedout" "$(mf_after "$CI_FILE" 1 1 1 timedout)"
sed 's/ \&\& \[ ! -e mutation-full.rc \]; then$/; then/' "$CI_FILE" > "${TMPWORK}/ci-full-after-no-rc.yml"
expect_eq "全件実行の after_script から終了コードの条件を外したら、まとめの最中に落ちた回を切れたと誤る（陽性対照）" "cut=failed" "$(mf_after "${TMPWORK}/ci-full-after-no-rc.yml" 1 1 0 failed)"
# 実物の after_script が書いた結果から本文を作る（手で書いた cut= ではなく）。
d_cut="$(mktemp -d "${TMPWORK}/mf-after.XXXXXX")"; echo partial > "${d_cut}/mutation-full.log"
ci_mutation_full_after_script "$CI_FILE" "$d_cut" timedout > /dev/null
check "全件実行の通知: after_script が書いた時間切れは途中で切れたと出す（成功にも見逃しにも寄せない）" 0 "^:rotating_light: T: 全件実行が script の時間切れ（RUNNER_SCRIPT_TIMEOUT）で途中で切れました。.*mutation-full.log.* U$" \
  bash "${HERE}/mutation-full-report.sh" message "${d_cut}/mutation-full-result.txt" T U
# どの 1 本の途中で切れたか。rc の行が無いか rc が 0 でない最初の 1 本（rc=0 で終わった 1 本は数えない）。
d_cut="$(mktemp -d "${TMPWORK}/mf-after.XXXXXX")"
printf '### mutation-full: setup-gcp-test\n### mutation-full: setup-gcp-test rc=0\n### mutation-full: setup-test\nOK x\n' > "${d_cut}/mutation-full.log"
expect_eq "全件実行の after_script: 切れたら rc の行が無い 1 本を last=<名前> に書く" "$(printf 'cut=timedout\nlast=setup-test')" \
  "$(ci_mutation_full_after_script "$CI_FILE" "$d_cut" timedout)"
# 時間切れでは子プロセスだけが SIGTERM で落ち、変異テストのスクリプトは rc=1 で終わってループは次の 1 本へ進む
# （上の after_script のコメント）。最後に始まった 1 本ではなく、rc=1 の 1 本を指す。
d_cut2="$(mktemp -d "${TMPWORK}/mf-after.XXXXXX")"
printf '### mutation-full: setup-gcp-test\nOK x\n### mutation-full: setup-gcp-test rc=1\n### mutation-full: setup-test\nERROR: 変異前の spec が落ちました\n### mutation-full: setup-test rc=1\n### mutation-full: gitlab-runner\n' > "${d_cut2}/mutation-full.log"
expect_eq "全件実行の after_script: 時間切れ（rc=1）の後に次の 1 本が始まっていても、rc が 0 でない最初の 1 本を last= に書く" "$(printf 'cut=timedout\nlast=setup-gcp-test')" \
  "$(ci_mutation_full_after_script "$CI_FILE" "$d_cut2" timedout)"
# 3 本とも終わってから切れた（after_script の手前・まとめの最中）なら、どれの途中でもないので書かない。
d_cut3="$(mktemp -d "${TMPWORK}/mf-after.XXXXXX")"
printf '### mutation-full: setup-gcp-test\n### mutation-full: setup-gcp-test rc=0\n### mutation-full: setup-test\n### mutation-full: setup-test rc=0\n### mutation-full: gitlab-runner\n### mutation-full: gitlab-runner rc=0\n' > "${d_cut3}/mutation-full.log"
expect_eq "全件実行の after_script: 3 本とも終わってから切れたら last= を書かない" "cut=timedout" \
  "$(ci_mutation_full_after_script "$CI_FILE" "$d_cut3" timedout)"
# rc=143 の形（シェルごと SIGTERM を受けた場合）でも、rc が 0 でない最初の 1 本を指す。
d_cut4="$(mktemp -d "${TMPWORK}/mf-after.XXXXXX")"
printf '### mutation-full: setup-gcp-test\n### mutation-full: setup-gcp-test rc=143\n### mutation-full: setup-test\n' > "${d_cut4}/mutation-full.log"
expect_eq "全件実行の after_script: rc=143 の 1 本も rc が 0 でない 1 本として last= に書く" "$(printf 'cut=timedout\nlast=setup-gcp-test')" \
  "$(ci_mutation_full_after_script "$CI_FILE" "$d_cut4" timedout)"
# 先に別の 1 本が本当に落ちていた夜は、その 1 本を指す（既知の代償。本文は「途中の可能性」と言う）。
d_cut5="$(mktemp -d "${TMPWORK}/mf-after.XXXXXX")"
printf '### mutation-full: setup-gcp-test\n### mutation-full: setup-gcp-test rc=1\n### mutation-full: setup-test\n### mutation-full: setup-test rc=0\n### mutation-full: gitlab-runner\n' > "${d_cut5}/mutation-full.log"
expect_eq "全件実行の after_script: 先に落ちていた 1 本があればそれを指す（rc が 0 でない最初の 1 本）" "$(printf 'cut=timedout\nlast=setup-gcp-test')" \
  "$(ci_mutation_full_after_script "$CI_FILE" "$d_cut5" timedout)"
check "全件実行の通知: 時間切れでどの 1 本の途中だったかを出す" 0 "切れたのは setup-test の途中の可能性があります" \
  bash "${HERE}/mutation-full-report.sh" message "${d_cut}/mutation-full-result.txt" T U
rm -f "${d_cut}/mutation-full-result.txt"
ci_mutation_full_after_script "$CI_FILE" "$d_cut" failed > /dev/null
check "全件実行の通知: 時間切れ以外で止まったときもどの 1 本の途中だったかを出す" 0 "（CI_JOB_STATUS=failed）。検知・見逃しは分かりません。止まったのは setup-test の途中の可能性があります" \
  bash "${HERE}/mutation-full-report.sh" message "${d_cut}/mutation-full-result.txt" T U

# 全件実行の結果のまとめと Slack の本文（mutation-full-report.sh）。偽のログから 1 通りずつ。
REPORT="${HERE}/mutation-full-report.sh"
printf '\033[0;32mOK  \033[0m preflight の --help を壊す 検知\n\033[0;31mMISS\033[0m %-52s %s\n\033[0;31mMISS\033[0m %-52s %s\n\033[0;31mERROR\033[0m 変異の件数が想定と違います（3 件 / 期待 4 件）\n\n=== 検知 1 件 / 見逃し 2 件 ===\n' \
  "a b の名前" "← 壊したのにテストが通った" "c" "← 壊したのにテストが通った" > "${TMPWORK}/mf.log"
expect_eq "全件実行のログから結果をまとめる（色を外し、空白を含む名前・ERROR の行も 1 行ずつ）" \
  "$(printf 'rc=1\ncaught=1\nmissed=2\nmiss=a b の名前\nmiss=c\nerror=ERROR 変異の件数が想定と違います（3 件 / 期待 4 件）')" \
  "$(bash "$REPORT" summarize "${TMPWORK}/mf.log" 1)"
check "全件実行のまとめは終了コードが数字でなければ止める" 2 "終了コードが数字ではありません" \
  bash "$REPORT" summarize "${TMPWORK}/mf.log" ""
check "全件実行のまとめはログを読めなければ止める" 2 "ログを読めません" \
  bash "$REPORT" summarize "${TMPWORK}/no-such.log" 0
printf 'rc=0\ncaught=433\nmissed=0\n' > "${TMPWORK}/mf-ok.txt"
check "全件実行の通知: 成功は全件の検知を出す" 0 "^:white_check_mark: T: 全件 433/433 検知。 U$" \
  bash "$REPORT" message "${TMPWORK}/mf-ok.txt" T U
bash "$REPORT" summarize "${TMPWORK}/mf.log" 1 > "${TMPWORK}/mf-miss.txt"
check "全件実行の通知: 見逃しは件数と名前を出す" 0 "見逃し 2 件（検知 1 件）.*U(.|$)" \
  bash "$REPORT" message "${TMPWORK}/mf-miss.txt" T U
check "全件実行の通知: 見逃した変異の名前を 1 行ずつ出す" 0 "^• a b の名前$" \
  bash "$REPORT" message "${TMPWORK}/mf-miss.txt" T U
printf 'rc=1\ncaught=400\nmissed=0\nerror=ERROR 変異の件数が想定と違います\n' > "${TMPWORK}/mf-err.txt"
check "全件実行の通知: 見逃し以外の失敗は ERROR の行を出す" 0 "^ERROR 変異の件数が想定と違います$" \
  bash "$REPORT" message "${TMPWORK}/mf-err.txt" T U
printf 'rc=143\n' > "${TMPWORK}/mf-killed.txt"
check "全件実行の通知: ERROR の行が無い失敗はログの在りかを出す" 0 "^ERROR の行がありません。.*mutation-full.log" \
  bash "$REPORT" message "${TMPWORK}/mf-killed.txt" T U
printf 'rc=0\n' > "${TMPWORK}/mf-nosum.txt"
check "全件実行の通知: 終了コード 0 でも集計の行が無ければ成功にしない" 0 "^:rotating_light: T: 終了コードは 0 ですが、検知・見逃しの集計の行がありません" \
  bash "$REPORT" message "${TMPWORK}/mf-nosum.txt" T U
check "全件実行の通知: 結果のファイルが無ければ失敗として出す" 0 "^:rotating_light: T: 結果がありません" \
  bash "$REPORT" message "${TMPWORK}/no-such.txt" T U
printf 'cut=failed\n' > "${TMPWORK}/mf-cut.txt"
check "全件実行の通知: 時間切れ以外で止まったら時間切れと言わない" 0 "^:rotating_light: T: 全件実行が時間切れ以外の理由で途中で止まりました（CI_JOB_STATUS=failed）。.*原因はジョブログ" \
  bash "$REPORT" message "${TMPWORK}/mf-cut.txt" T U
# Slack の制御記法（< > &）を文字として出す。名前・ERROR の行は実際にこれらを含む。
printf 'rc=1\ncaught=1\nmissed=1\nmiss=envs/<env>.tfvars && x\n' > "${TMPWORK}/mf-escape.txt"
check "全件実行の通知: 見逃した変異の名前の & < > をエスケープする" 0 "^• envs/&lt;env&gt;\.tfvars &amp;&amp; x$" \
  bash "$REPORT" message "${TMPWORK}/mf-escape.txt" T U
printf 'rc=1\nerror=ERROR a<b>&c\n' > "${TMPWORK}/mf-escape-err.txt"
check "全件実行の通知: ERROR の行の & < > をエスケープする" 0 "^ERROR a&lt;b&gt;&amp;c$" \
  bash "$REPORT" message "${TMPWORK}/mf-escape-err.txt" T U
# 3 本（GCP・AWS・gitlab-runner）を区切りの行で並べたログ。集計の行の 2 つの形を 1 本ずつ読む。
printf '### mutation-full: setup-gcp-test\n\033[0;31mMISS\033[0m g1   ← 壊したのにテストが通った\n=== 検知 432 件 / 見逃し 1 件 ===\n### mutation-full: setup-gcp-test rc=1\n### mutation-full: setup-test\n=== 検知 64 件 / 見逃し 0 件 ===\n### mutation-full: setup-test rc=0\n### mutation-full: gitlab-runner\n検知 42 / 見逃し 0 / 適用できず 0（変異 42 件）\n### mutation-full: gitlab-runner rc=0\n' > "${TMPWORK}/mf-parts.log"
expect_eq "全件実行のまとめ: 3 本を 1 本ずつ集計し、合計と見逃しの名前（どの 1 本か付き）を出す" \
  "$(printf 'rc=1\ncaught=538\nmissed=1\npart=setup-gcp-test rc=1 caught=432 missed=1\npart=setup-test rc=0 caught=64 missed=0\npart=gitlab-runner rc=0 caught=42 missed=0\nmiss=setup-gcp-test: g1')" \
  "$(bash "$REPORT" summarize "${TMPWORK}/mf-parts.log" 1)"
printf 'rc=0\ncaught=539\nmissed=0\npart=setup-gcp-test rc=0 caught=433 missed=0\npart=setup-test rc=0 caught=64 missed=0\npart=gitlab-runner rc=0 caught=42 missed=0\n' > "${TMPWORK}/mf-parts-ok.txt"
check "全件実行の通知: 成功は 3 本の内訳を出す" 0 "^:white_check_mark: T: 全件 539/539 検知（setup-gcp-test 433・setup-test 64・gitlab-runner 42）。 U$" \
  bash "$REPORT" message "${TMPWORK}/mf-parts-ok.txt" T U
printf 'rc=1\ncaught=497\nmissed=0\npart=setup-gcp-test rc=0 caught=433 missed=0\npart=setup-test rc=1 caught=64 missed=0\npart=gitlab-runner rc=0 caught=0 missed=0\nerror=ERROR 変異の件数が想定と違います\n' > "${TMPWORK}/mf-parts-err.txt"
check "全件実行の通知: 見逃し以外で落ちた 1 本の名前を出す" 0 "終了コード 1 で失敗しました（見逃しではありません。落ちたもの: setup-test（rc=1、見逃し 0 件））" \
  bash "$REPORT" message "${TMPWORK}/mf-parts-err.txt" T U
printf 'rc=0\ncaught=497\nmissed=0\npart=setup-gcp-test rc=0 caught=433 missed=0\npart=setup-test rc=0 caught=64 missed=0\npart=gitlab-runner rc=0 caught= missed=\n' > "${TMPWORK}/mf-parts-nosum.txt"
check "全件実行の通知: 1 本でも集計の行が無ければ成功にせず、その名前を出す" 0 "^:rotating_light: T: 終了コードは 0 ですが、検知・見逃しの集計の行がありません（gitlab-runner）" \
  bash "$REPORT" message "${TMPWORK}/mf-parts-nosum.txt" T U
# ERROR の行に、どの 1 本のものかを付ける（2 本が落ちた朝に切り分けられるように）。
printf '### mutation-full: setup-gcp-test\n=== 検知 434 件 / 見逃し 0 件 ===\n### mutation-full: setup-gcp-test rc=0\n### mutation-full: setup-test\n\033[0;31mERROR\033[0m: 自己診断が通りませんでした\n### mutation-full: setup-test rc=1\n' > "${TMPWORK}/mf-parts-err.log"
check "全件実行のまとめ: ERROR の行にどの 1 本のものかを付ける" 0 "^error=setup-test: ERROR: 自己診断が通りませんでした$" \
  bash "$REPORT" summarize "${TMPWORK}/mf-parts-err.log" 1
# 見逃しと、別の 1 本の見逃し以外の失敗が同じ夜に重なっても、ERROR の行を落とさない。
printf 'rc=1\ncaught=474\nmissed=1\npart=setup-gcp-test rc=0 caught=434 missed=0\npart=setup-test rc=1 caught= missed=\npart=gitlab-runner rc=1 caught=40 missed=1\nmiss=gitlab-runner: g1\nerror=setup-test: ERROR: 自己診断が通りませんでした\n' > "${TMPWORK}/mf-parts-miss-err.txt"
check "全件実行の通知: 見逃しと別の 1 本の ERROR が重なったら ERROR の行も出す" 0 "^setup-test: ERROR: 自己診断が通りませんでした$" \
  bash "$REPORT" message "${TMPWORK}/mf-parts-miss-err.txt" T U
# 見逃しの夜に、終了コード 0 で集計の行が無い 1 本も「落ちたもの」に出す。
printf 'rc=1\ncaught=40\nmissed=1\npart=setup-test rc=0 caught= missed=\npart=gitlab-runner rc=1 caught=40 missed=1\nmiss=gitlab-runner: g1\n' > "${TMPWORK}/mf-parts-miss-nosum.txt"
check "全件実行の通知: 見逃しの夜も、集計の行が無い 1 本の名前を出す" 0 "落ちたもの: setup-test（rc=0、集計の行なし）・gitlab-runner（rc=1、見逃し 1 件）" \
  bash "$REPORT" message "${TMPWORK}/mf-parts-miss-nosum.txt" T U
# 見逃しの分岐で出す ERROR の行も & < > をエスケープし、5 行で止める。
printf 'rc=1\ncaught=40\nmissed=1\npart=gitlab-runner rc=1 caught=40 missed=1\nmiss=gitlab-runner: g1\nerror=e1 a<b>&c\nerror=e2\nerror=e3\nerror=e4\nerror=e5\nerror=e6\n' > "${TMPWORK}/mf-parts-miss-errs.txt"
check "全件実行の通知: 見逃しの分岐の ERROR の行も & < > をエスケープする" 0 "^e1 a&lt;b&gt;&amp;c$" \
  bash "$REPORT" message "${TMPWORK}/mf-parts-miss-errs.txt" T U
check "全件実行の通知: 見逃しの分岐の ERROR の行は 5 行で止める" 0 "!^e6$" \
  bash "$REPORT" message "${TMPWORK}/mf-parts-miss-errs.txt" T U
# 差分の基準と、差分を取るための git・深さ。壊し方ごとに 1 つ。
# shellcheck disable=SC2016  # $MUTATION_DIFF_BASE は YAML に書く文字列で、展開させない
sed 's/^    - bash scripts\/tests\/setup-gcp-test.mutation.sh --diff-base "\$MUTATION_DIFF_BASE"$/    - bash scripts\/tests\/setup-gcp-test.mutation.sh/' "$CI_FILE" > "${TMPWORK}/ci-gcp-no-diff-base.yml"
check "setup_test_mutation_gcp が --diff-base を渡さなくなったら検出" nonzero "setup-gcp-test.mutation.sh --diff-base" \
  ci_mutation_job_wired "${TMPWORK}/ci-gcp-no-diff-base.yml"
sed 's/CI_MERGE_REQUEST_DIFF_BASE_SHA:-}/CI_COMMIT_SHA:-}/' "$CI_FILE" > "${TMPWORK}/ci-gcp-head-base.yml"
check "MR の基準を CI_COMMIT_SHA に取り違えたら検出" nonzero "差分の基準が、MR は CI_MERGE_REQUEST_DIFF_BASE_SHA" \
  ci_mutation_job_wired "${TMPWORK}/ci-gcp-head-base.yml"
sed 's/= "merge_request_event" \]; then$/!= "merge_request_event" ]; then/' "$CI_FILE" > "${TMPWORK}/ci-gcp-swapped-base.yml"
check "MR と push の基準を入れ替えたら検出" nonzero "差分の基準が、MR は CI_MERGE_REQUEST_DIFF_BASE_SHA" \
  ci_mutation_job_wired "${TMPWORK}/ci-gcp-swapped-base.yml"
# shellcheck disable=SC2016  # $MUTATION_DIFF_BASE は YAML に書く文字列で、展開させない
awk -v call='    - bash scripts/tests/setup-gcp-test.mutation.sh --diff-base "$MUTATION_DIFF_BASE"' '/^setup_test_mutation_gcp:$/ { job = 1 } /^[^ #]/ && !/^setup_test_mutation_gcp:$/ { job = 0 } job && $0 == call { next } job && $0 == "    - |" && !done { print call; done = 1 } { print }' "$CI_FILE" > "${TMPWORK}/ci-gcp-call-before-base.yml"
check "基準を選ぶ前に --diff-base で呼んだら検出" nonzero "その直後に --diff-base で呼ぶ形" \
  ci_mutation_job_wired "${TMPWORK}/ci-gcp-call-before-base.yml"
sed 's/^    - apk add --no-cache bash git openssl python3 >\/dev\/null$/    - apk add --no-cache bash openssl python3 >\/dev\/null/' "$CI_FILE" > "${TMPWORK}/ci-gcp-no-git.yml"
check "setup_test_mutation_gcp のイメージから git が消えたら検出" nonzero "apk add --no-cache bash git openssl python3" \
  ci_mutation_job_wired "${TMPWORK}/ci-gcp-no-git.yml"
grep -vxF '    GIT_DEPTH: "0"' "$CI_FILE" > "${TMPWORK}/ci-gcp-shallow.yml"
check "setup_test_mutation_gcp の GIT_DEPTH が消えたら検出" nonzero 'GIT_DEPTH: "0"」の行がありません' \
  ci_mutation_job_wired "${TMPWORK}/ci-gcp-shallow.yml"
awk '/^setup_test_spec:$/ { job = 1 } /^[^ #]/ && !/^setup_test_spec:$/ { job = 0 } job && $0 == "    - apk add --no-cache bash git openssl python3 >/dev/null" { print "    - apk add --no-cache bash openssl python3 >/dev/null"; next } { print }' "$CI_FILE" > "${TMPWORK}/ci-spec-no-git.yml"
check "setup_test_spec のイメージから git が消えたら検出（--anchors で git の自己診断が省かれる）" nonzero "setup_test_spec に「- apk add --no-cache bash git openssl python3" \
  ci_mutation_job_wired "${TMPWORK}/ci-spec-no-git.yml"
grep -vxF '    GIT_STRATEGY: clone' "$CI_FILE" > "${TMPWORK}/ci-gcp-fetch.yml"
check "setup_test_mutation_gcp の GIT_STRATEGY が消えたら検出" nonzero "GIT_STRATEGY: clone」の行がありません" \
  ci_mutation_job_wired "${TMPWORK}/ci-gcp-fetch.yml"
# tags を tags_shared に戻す・環境タグを外す。AWS / GCP で別のジョブなので 1 つずつ。
# shellcheck disable=SC2016  # $GCP_RUNNER_TAG は YAML に書く文字列で、展開させない
awk '/^setup_test_mutation_gcp:$/ { on = 1 } on && $0 == "    - $GCP_RUNNER_TAG" { on = 0; next } { print }' "$CI_FILE" > "${TMPWORK}/ci-gcp-no-env-tag.yml"
check "setup_test_mutation_gcp の tags から環境タグが消えたら検出" nonzero "setup_test_mutation_gcp の tags が self-hosted と [$]GCP_RUNNER_TAG の 2 つではありません" \
  ci_mutation_job_wired "${TMPWORK}/ci-gcp-no-env-tag.yml"

# 上の1件が本当に見ているかの確認。モジュールの行を落とすと、
# 0393bebb と同じ形（モジュールだけを触る MR）で spec が起動しなくなる。
grep -v '^        - terraform/modules/gcp/\*\*/\*$' "$CI_FILE" > "${TMPWORK}/ci-no-modules.yml"
check "モジュールが changes: から落ちたら検出" nonzero "terraform/modules/gcp/kms" \
  ci_changes_cover_spec_inputs "${TMPWORK}/ci-no-modules.yml" setup_test_spec_changes \
    "$0" "${HERE}/setup-gcp-test.mutation.sh"

# 末尾が素の ** に戻されたら検出すること。GitLab は FNM_PATHNAME で照合するので
# ディレクトリの中身には当たらないが、「最初の * の手前までの前方一致」で判定すると
# **/* と区別が付かず、効いていない changes: を「覆っています」と承認してしまう。
sed 's|^\(        - terraform/modules/gcp/\*\*\)/\*$|\1|' "$CI_FILE" > "${TMPWORK}/ci-bare-glob.yml"
check "ディレクトリ再帰にならない ** を検出" nonzero "terraform/modules/gcp/kms" \
  ci_changes_cover_spec_inputs "${TMPWORK}/ci-bare-glob.yml" setup_test_spec_changes \
    "$0" "${HERE}/setup-gcp-test.mutation.sh"

# 覆っているかの照合だけでは足りない。spec が 1 ファイルしか読まないジョブ
# （runner_template_spec がまさにこれ）では `dir/**` でもそのファイルには当たるため、
# 「ディレクトリ全体のつもりが直下だけ」という形が合格する。形そのものを見る。
check "changes: のパターンがディレクトリ再帰の形になっている" 0 "ディレクトリ再帰の形です" \
  ci_globs_are_recursive "$CI_FILE"

check "末尾が素の ** のパターンを検出" nonzero "末尾が素の \*\* のパターン" \
  ci_globs_are_recursive "${TMPWORK}/ci-bare-glob.yml"

# アンカー名を変えられたら「0 件だから合格」にせず落ちること。
sed 's/&setup_test_spec_changes/\&renamed_anchor/' "$CI_FILE" > "${TMPWORK}/ci-renamed.yml"
check "アンカーを読めなければ合格にしない" nonzero "読めませんでした" \
  ci_changes_cover_spec_inputs "${TMPWORK}/ci-renamed.yml" setup_test_spec_changes \
    "$0" "${HERE}/setup-gcp-test.mutation.sh"

# 生パス（mutation の TARGETS の形）の取り出しが本当に効いているかの陽性対照。
# この取り出しは sed の区切りと交替の衝突で一度まるごと死んでおり、
# ${ROOT} 経由の参照だけで paths が非空になるため「覆っています」と合格していた。
#
# 参照の書き方をこのファイルに直接書くと、この spec 自身（照合対象に "$0" が入る）
# から拾われてしまうため、パスは必ず引数で渡して組み立てる。
#   write_ref_fixture <出力先> <${ROOT} 経由の参照 | -> <生パスの参照 | ->
write_ref_fixture() {
  local out="$1" root_ref="$2" bare_ref="$3"
  echo '#!/bin/bash' > "$out"
  # shellcheck disable=SC2016  # ${ROOT} は展開させずリテラルで書き出す
  [[ "$root_ref" != "-" ]] && printf 'cat "${ROOT}/%s"\n' "$root_ref" >> "$out"
  [[ "$bare_ref" != "-" ]] && printf 'TARGETS=(\n  %s\n)\n' "$bare_ref" >> "$out"
  return 0
}

COVERED_REF="terraform/modules/gcp/kms/main.tf"

write_ref_fixture "${TMPWORK}/bare-uncovered.sh" "$COVERED_REF" "terraform/modules/aws/network/main.tf"
check "生パスの参照が changes: から漏れていたら検出" nonzero "terraform/modules/aws/network" \
  ci_changes_cover_spec_inputs "$CI_FILE" setup_test_spec_changes "${TMPWORK}/bare-uncovered.sh"

# 生パスの参照先が消えた場合も ${ROOT} 経由と同じ ERROR にする。黙って候補から
# 外すと、terraform 側のリネームが照合から静かに消え、気づくのは mutation の
# 件数ガードが落ちたときになる（原因までの距離が遠い）。
write_ref_fixture "${TMPWORK}/bare-stale.sh" "$COVERED_REF" "terraform/modules/gcp/kms-gone/main.tf"
check "生パスの参照が消えていたら検出" nonzero "kms-gone/main\.tf がリポジトリにありません" \
  ci_changes_cover_spec_inputs "$CI_FILE" setup_test_spec_changes "${TMPWORK}/bare-stale.sh"

# 取り出しは 2 つの形で別々に腐る。合算だけを見ると、片方が 0 件でも
# もう片方が非空なら合格になる。形ごとに 0 件で落ちること。
write_ref_fixture "${TMPWORK}/root-only.sh" "$COVERED_REF" -
check "生パスを 1 件も拾えなければ合格にしない" nonzero "生パスの terraform / kubernetes 参照を読めませんでした" \
  ci_changes_cover_spec_inputs "$CI_FILE" setup_test_spec_changes "${TMPWORK}/root-only.sh"

write_ref_fixture "${TMPWORK}/bare-only.sh" - "$COVERED_REF"
check "\${ROOT} 経由を 1 件も拾えなければ合格にしない" nonzero '\$\{ROOT\} 経由の terraform / kubernetes 参照を読めませんでした' \
  ci_changes_cover_spec_inputs "$CI_FILE" setup_test_spec_changes "${TMPWORK}/bare-only.sh"

# クォート付きのパターンは覆いの照合でも剥がすこと。付いたまま照合すると、
# 正しい **/* でもどのパスにも当たらず「覆われていません」という的外れな ERROR に
# なる（形の検査だけクォートを見るようにすると、この非対称が残る）。

# 形の検査はクォート付き（- "dir/**"）も見ること。YAML としては等価なので、
# 引用符を付けて書いた素の ** だけが検査を素通りする状態を残さない。
sed 's|^\(        - terraform/modules/gcp/\*\*\)/\*$|        - "terraform/modules/gcp/**"|' \
  "$CI_FILE" > "${TMPWORK}/ci-quoted-glob.yml"
check "クォート付きの素の ** も検出" nonzero "末尾が素の \*\* のパターン" \
  ci_globs_are_recursive "${TMPWORK}/ci-quoted-glob.yml"
echo "=== 13. CI SA identity の単一真実源 ==="

# 真実源は terraform 側。名前は global/gcp の account_id、project は両 root の
# terraform.tfvars で、config.sh と環境 root の local が独立に同じ値を持つ。
# どちらの軸がずれても GCP を叩くまで分からないため手前で照合する。

# 照合は main.tf と terraform.tfvars の両方を読む。片方だけ置いた作業用ディレクトリを
# 渡すと「読めませんでした」の die に化け、狙った検査になっていないまま nonzero で
# 緑になる。実ディレクトリを写してから1ファイルだけ壊す。
fake_tf_dir() {
  local name="$1" src="$2" file="$3" expr="$4"
  # dir は同じ local 文に書かない。直前に設定した name ではなく外側の値を見る。
  local dir="${TMPWORK}/${name}"
  mkdir -p "$dir"
  cp "${src}/main.tf" "$dir"
  # global だけ tfvars が envs/ 配下。root によってどちらか片方しか
  # 無いので、両方を「あれば写す」にする（無いほうを cp しようとして落ちない）。
  [[ -f "${src}/terraform.tfvars" ]] && cp "${src}/terraform.tfvars" "$dir"
  [[ -d "${src}/envs" ]] && cp -r "${src}/envs" "$dir"
  mkdir -p "$(dirname "${dir}/${file}")"
  # sed -i は GNU / BSD / busybox で書式が揃わない。CI は alpine で回るため使わない。
  sed "$expr" "${src}/${file}" > "${dir}/${file}"
  printf '%s\n' "$dir"
}

# k8s root も渡す。infra だけだと k8s の terraform.tfvars を読む正の経路が照合の節に無く、
# k8s 側の project_id だけがドリフトしたとき FAIL が照合と無関係な名前のテストとして現れる。
check "実ファイルどうしが一致していれば通る" 0 "infra-terraform-plan / infra-terraform-plan-refresh / infra-terraform-apply" \
  run_drv -- '' assert_ci_sa_identity_matches "$GLOBAL_DIR" "$INFRA_DIR" "$K8S_DIR"

# global で改名した状態を作る。config.sh と環境 root は元のままなので食い違う。
check "global で apply SA を改名したら config.sh との食い違いを検出する" nonzero \
  "CI_APPLY_SA が global/gcp の account_id" \
  run_drv -- '' assert_ci_sa_identity_matches \
  "$(fake_tf_dir global-renamed "$GLOBAL_DIR" main.tf 's/^\([[:space:]]*account_id[[:space:]]*=[[:space:]]*\)"infra-terraform-apply"$/\1"infra-tf-apply"/')" \
  "$INFRA_DIR"

check "plan SA の改名も検出する" nonzero "CI_PLAN_SA が global/gcp の account_id" \
  run_drv -- '' assert_ci_sa_identity_matches \
  "$(fake_tf_dir global-renamed-plan "$GLOBAL_DIR" main.tf 's/^\([[:space:]]*account_id[[:space:]]*=[[:space:]]*\)"infra-terraform-plan"$/\1"infra-tf-plan"/')" \
  "$INFRA_DIR"

# plan(refresh) SA。account_id が "infra-terraform-plan" の前方一致にならないよう
# 単語境界まで置換すること（誤って ci_plan の account_id まで変わると別のテストに化ける）。
check "plan(refresh) SA の改名も検出する" nonzero "CI_PLAN_REFRESH_SA が global/gcp の account_id" \
  run_drv -- '' assert_ci_sa_identity_matches \
  "$(fake_tf_dir global-renamed-plan-refresh "$GLOBAL_DIR" main.tf 's/^\([[:space:]]*account_id[[:space:]]*=[[:space:]]*\)"infra-terraform-plan-refresh"$/\1"infra-tf-plan-refresh"/')" \
  "$INFRA_DIR"

# 環境 root の local だけを別名にした状態。config.sh は global と一致したままなので、
# config.sh との照合だけでは素通りする組み合わせ。
# shellcheck disable=SC2016  # ${var.project_id} は Terraform の式。展開させずに置換する
check "環境 root の local.ci_apply_sa_email だけずれた場合も検出する" nonzero \
  "local.ci_apply_sa_email" \
  run_drv -- '' assert_ci_sa_identity_matches "$GLOBAL_DIR" \
  "$(fake_tf_dir infra-renamed "$INFRA_DIR" main.tf 's/infra-terraform-apply@\${var.project_id}/infra-tf-apply@${var.project_id}/')"

# plan SA 側（後から足した local）。apply 側だけを見る形に戻ると、Vault の
# bound_service_accounts が別名の SA を指したまま plan も validate も通る。
# shellcheck disable=SC2016  # ${var.project_id} は Terraform の式。展開させずに置換する
check "環境 root の local.ci_plan_sa_email だけずれた場合も検出する" nonzero \
  "local.ci_plan_sa_email" \
  run_drv -- '' assert_ci_sa_identity_matches "$GLOBAL_DIR" \
  "$(fake_tf_dir infra-renamed-plan "$INFRA_DIR" main.tf 's/infra-terraform-plan@\${var.project_id}/infra-tf-plan@${var.project_id}/')"

# plan_refresh SA 側（後から足した local）。gitlab_ci_plan role の bound_service_accounts が
# 別名の SA を指したまま plan も validate も通る組み合わせ。
# shellcheck disable=SC2016  # ${var.project_id} は Terraform の式。展開させずに置換する
check "環境 root の local.ci_plan_refresh_sa_email だけずれた場合も検出する" nonzero \
  "local.ci_plan_refresh_sa_email" \
  run_drv -- '' assert_ci_sa_identity_matches "$GLOBAL_DIR" \
  "$(fake_tf_dir infra-renamed-plan-refresh "$INFRA_DIR" main.tf 's/infra-terraform-plan-refresh@\${var.project_id}/infra-tf-plan-refresh@${var.project_id}/')"

# project の軸。CI_PLAN_SA / CI_APPLY_SA は GCP_PROJECT_ID から組み立てられているため、
# SA 名の照合では project 部分が常に一致する。tfvars と突き合わせないと見えない。
check "環境 root の tfvars と GCP_PROJECT_ID の食い違いを検出する" nonzero \
  "terraform.tfvars の project_id（my-infra-elsewhere）" \
  run_drv -- '' assert_ci_sa_identity_matches "$GLOBAL_DIR" \
  "$(fake_tf_dir infra-other-project "$INFRA_DIR" terraform.tfvars 's/^project_id *= *".*"/project_id = "my-infra-elsewhere"/')"

check "global の tfvars と GCP_PROJECT_ID の食い違いも検出する" nonzero \
  "envs/test.tfvars の project_id（my-infra-other）" \
  run_drv -- '' assert_ci_sa_identity_matches \
  "$(fake_tf_dir global-other-project "$GLOBAL_DIR" envs/test.tfvars 's/^project_id *= *".*"/project_id = "my-infra-other"/')" \
  "$INFRA_DIR"

# project_id を持つ root は global と infra だけではない（k8s も持つ）。呼び出し側が
# 並べた分だけ見る形なので、3つ目以降が素通りしないことを確かめる。
check "3つ目以降の root の tfvars も見る" nonzero \
  "terraform.tfvars の project_id（my-infra-elsewhere）" \
  run_drv -- '' assert_ci_sa_identity_matches "$GLOBAL_DIR" "$INFRA_DIR" \
  "$(fake_tf_dir k8s-other-project "$K8S_DIR" terraform.tfvars 's/^project_id *= *".*"/project_id = "my-infra-elsewhere"/')"

# 書式が変わって読めなくなったときに、0件を「一致」と report しないこと。
mkdir -p "${TMPWORK}/global-noformat/envs"
cp "$GLOBAL_TFVARS" "${TMPWORK}/global-noformat/envs/test.tfvars"
printf 'resource "google_service_account" "ci_plan" {\n}\n' \
  > "${TMPWORK}/global-noformat/main.tf"
check "account_id を読めなければ黙って通さない" nonzero "account_id を読めませんでした" \
  run_drv -- '' assert_ci_sa_identity_matches "${TMPWORK}/global-noformat" "$INFRA_DIR"

mkdir -p "${TMPWORK}/infra-noformat"
cp "${INFRA_DIR}/terraform.tfvars" "${TMPWORK}/infra-noformat/"
printf 'locals {\n  environment = "test"\n}\n' > "${TMPWORK}/infra-noformat/main.tf"
check "local.ci_apply_sa_email を読めなければ黙って通さない" nonzero \
  "local.ci_apply_sa_email を読めませんでした" \
  run_drv -- '' assert_ci_sa_identity_matches "$GLOBAL_DIR" "${TMPWORK}/infra-noformat"

# apply 側だけ残して plan 側を消した形。apply が先に読まれるため、上の
# infra-noformat（両方消す）ではこの経路を通らない。
# shellcheck disable=SC2016  # ${var.project_id} は Terraform の式。展開させずに削除する
check "local.ci_plan_sa_email を読めなければ黙って通さない" nonzero \
  "local.ci_plan_sa_email を読めませんでした" \
  run_drv -- '' assert_ci_sa_identity_matches "$GLOBAL_DIR" \
  "$(fake_tf_dir infra-noplan "$INFRA_DIR" main.tf '/ci_plan_sa_email *= *"infra-terraform-plan@\${var.project_id}/d')"

# apply / plan 側は残して plan_refresh 側だけ消した形。plan_refresh は最後に
# 読まれるため、上の infra-noplan（ci_plan_sa_email だけ消す）ではこの経路を通らない。
# 正規表現は行頭アンカー無しの "ci_plan_sa_email" 一致なので、この削除が
# 上のテストの対象行（ci_plan_sa_email）を巻き込まないことは fake_tf_dir が
# 毎回実ファイルから作り直す隔離で担保されている。
# shellcheck disable=SC2016  # ${var.project_id} は Terraform の式。展開させずに削除する
check "local.ci_plan_refresh_sa_email を読めなければ黙って通さない" nonzero \
  "local.ci_plan_refresh_sa_email を読めませんでした" \
  run_drv -- '' assert_ci_sa_identity_matches "$GLOBAL_DIR" \
  "$(fake_tf_dir infra-noplanrefresh "$INFRA_DIR" main.tf '/ci_plan_refresh_sa_email *= *"infra-terraform-plan-refresh@\${var.project_id}/d')"

mkdir -p "${TMPWORK}/infra-tfvars-noformat"
cp "${INFRA_DIR}/main.tf" "${TMPWORK}/infra-tfvars-noformat/"
printf 'region = "asia-northeast1"\n' > "${TMPWORK}/infra-tfvars-noformat/terraform.tfvars"
check "tfvars の project_id を読めなければ黙って通さない" nonzero \
  "project_id を読めませんでした" \
  run_drv -- '' assert_ci_sa_identity_matches "$GLOBAL_DIR" "${TMPWORK}/infra-tfvars-noformat"

# 照合が preflight の中だけにあると、単独ステップ実行では走らない。実際に GCP を
# 叩くのは apply-infra / bootstrap-runner-token のほうなので、そこで走ることを見る。
check "GCP_PROJECT_ID の食い違いは単独ステップ実行でも GCP を叩く前に落ちる" nonzero \
  "GCP_PROJECT_ID（my-infra-elsewhere）" \
  run_sut GCP_PROJECT_ID=my-infra-elsewhere -- bootstrap-runner-token

echo
echo "=== 14. apply-kong の判定関数 ==="

# 判定関数はどれも「条件が成立していても常に偽」になり得る。wait_until は
# stderr を捨てるため、そうなっても画面には「タイムアウト」しか出ず、
# nodeSelector / toleration / Kyverno といった無関係な方向へ調査が向かう。

check "app ノード上で Ready なら真" 0 '^TRUE$' \
  run_drv -- apply-kong verdict dataplane_running_on_app_node

# `kubectl get node <名前> -l <セレクタ>` は kubectl が実行前に拒否するため、
# その書き方に戻すとここが FALSE になる。
check "別ノードに乗っていたら偽" 0 '^FALSE$' \
  run_drv K_APP_NODES=node/gke-system-1 -- apply-kong verdict dataplane_running_on_app_node

check "Pod が無ければ偽" 0 '^FALSE$' \
  run_drv K_POD_NAME= -- apply-kong verdict dataplane_running_on_app_node

# status.phase=Running は 1/1 Ready ではない。CrashLoopBackOff の再起動間や
# readinessProbe 未成立でも phase は Running になる。
check "Running でも Ready でなければ偽" 0 '^FALSE$' \
  run_drv K_POD_READY=false -- apply-kong verdict dataplane_running_on_app_node

check "containerStatuses が空なら偽" 0 '^FALSE$' \
  run_drv K_POD_READY= -- apply-kong verdict dataplane_running_on_app_node

# 再実行やロールアウト中は Terminating の旧 Pod と新 Pod が並ぶ。items[0] 固定に
# 戻すと、旧 Pod を掴んだ実行だけ偽になり、判定が実行ごとに揺れる。
check "旧 Pod が Ready でなくても新 Pod で真になる" 0 '^TRUE$' \
  run_drv K_POD_NAME=$'kong-dataplane-old\nkong-dataplane-new' \
  K_POD_NOTREADY=kong-dataplane-old -- apply-kong verdict dataplane_running_on_app_node

check "どの Pod も Ready でなければ偽" 0 '^FALSE$' \
  run_drv K_POD_NAME=$'kong-dataplane-old\nkong-dataplane-new' K_POD_READY=false \
  -- apply-kong verdict dataplane_running_on_app_node

check "Gateway の condition が True なら真" 0 '^TRUE$' \
  run_drv -- apply-kong verdict gateway_condition_true Accepted

check "condition が False なら偽" 0 '^FALSE$' \
  run_drv K_GATEWAY_CONDITION=False -- apply-kong verdict gateway_condition_true Accepted

check "condition が空なら偽" 0 '^FALSE$' \
  run_drv K_GATEWAY_CONDITION= -- apply-kong verdict gateway_condition_true Programmed

# Vault → ClusterSecretStore → ExternalSecret 経由の APIAuthValid。ここが偽のまま
# 先に進んでも Control Plane / Gateway の wait がタイムアウトするだけで、
# 原因が Vault 側か Konnect 側かを切り分けられない。
check "APIAuthValid が True なら真" 0 '^TRUE$' \
  run_drv -- apply-kong verdict konnect_api_auth_valid

check "APIAuthValid が False なら偽" 0 '^FALSE$' \
  run_drv K_APIAUTH_CONDITION=False -- apply-kong verdict konnect_api_auth_valid

check "APIAuthValid が空なら偽" 0 '^FALSE$' \
  run_drv K_APIAUTH_CONDITION= -- apply-kong verdict konnect_api_auth_valid

# k8s オブジェクト名は AWS と共通。Konnect 側の名前とは別軸なので、
# ここでは名前ではなく Programmed condition だけを見る。
check "Control Plane の Programmed が True なら真" 0 '^TRUE$' \
  run_drv -- apply-kong verdict control_plane_programmed

check "Control Plane の Programmed が False なら偽" 0 '^FALSE$' \
  run_drv K_CONTROLPLANE_CONDITION=False -- apply-kong verdict control_plane_programmed

check "Control Plane の Programmed が空なら偽" 0 '^FALSE$' \
  run_drv K_CONTROLPLANE_CONDITION= -- apply-kong verdict control_plane_programmed

# 上は condition の読み方しか見ていない。待つ相手の名前が正しいかは別軸で、
# スクリプトは環境変数から組み、マニフェストは test をリテラルで持つ。GCP_ENVIRONMENT が
# test 以外になると存在しないオブジェクトを見続けてタイムアウトするが、症状は
# 「Control Plane（Programmed=True）がタイムアウト」なので名前の不一致には辿り着きにくい。
# 展開後の値の比較だけだと、スクリプト側が test リテラルへ戻されても既定値で一致する
# ため、式であること自体も同じ報告に載せる。
KONNECT_CP_MANIFEST="${ROOT}/kubernetes/test/kong/components/konnect/control-plane.yaml"

konnect_cp_object_name_agreement() {
  local sh_expr manifest_name expanded
  # shellcheck disable=SC2016  # 比較するのは展開前のリテラルそのもの
  local sh_env_ref='${GCP_ENVIRONMENT}'
  sh_expr="$(sed -nE 's/.*kubectl get konnectgatewaycontrolplane "([^"]+)".*/\1/p' "$APPLY_KONG" | head -1)"
  [[ -n "$sh_expr" ]] \
    || { echo "抽出できない（apply-kong.sh に konnectgatewaycontrolplane を取得する行が無い）"; return 0; }
  manifest_name="$(awk '
    /^metadata:$/ { in_meta = 1; next }
    in_meta && /^[A-Za-z]/ { in_meta = 0 }
    in_meta && /^  name:/ { sub(/^  name:[[:space:]]*/, ""); print; exit }
  ' "$KONNECT_CP_MANIFEST")"
  [[ -n "$manifest_name" ]] \
    || { echo "抽出できない（control-plane.yaml の metadata.name を読めない）"; return 0; }
  [[ "$sh_expr" == *"$sh_env_ref"* ]] \
    || { echo "リテラル化（apply-kong.sh の名前が ${sh_env_ref} を含まない: ${sh_expr}）"; return 0; }
  expanded="${sh_expr//"$sh_env_ref"/test}"
  if [[ "$expanded" == "$manifest_name" ]]; then
    echo "一致（${manifest_name}）"
  else
    echo "不一致 sh=${expanded} manifest=${manifest_name}"
  fi
}

expect_eq "apply-kong が待つ Control Plane 名が components/konnect/control-plane.yaml と一致する" \
  "一致（my-infra-test-control-plane）" \
  "$(konnect_cp_object_name_agreement)"

check "CRD が無ければ前提未成立と判定する" 0 '^FALSE$' \
  run_drv K_CRD_GATEWAYCONFIG_RC=1 -- apply-kong verdict kong_operator_ready

check "kong namespace が無ければ前提未成立と判定する" 0 '^FALSE$' \
  run_drv K_NS_RC=1 -- apply-kong verdict kong_operator_ready

check "EXTERNAL-IP が空なら偽" 0 '^FALSE$' \
  run_drv K_INGRESS_IP= -- apply-kong verdict ingress_has_external_ip

# l4-rbs は Service 作成時にしか効かない。apply -k は冪等なので、2回目以降は
# target pool ベースのまま他の条件だけが成立して「完了」と報告されうる。
check "backendService が埋まっていれば真" 0 '^TRUE$' \
  run_drv GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  -- apply-kong verdict ingress_is_backend_service_based

check "backendService が空なら偽（target pool ベース）" 0 '^FALSE$' \
  run_drv -- apply-kong verdict ingress_is_backend_service_based

check "EXTERNAL-IP が無ければ LB 方式を判定しない" 0 '^FALSE$' \
  run_drv K_INGRESS_IP= GCP_STUB_BACKEND_SERVICE=x \
  -- apply-kong verdict ingress_is_backend_service_based

# probe だと gcloud の取得失敗も空を返して成功するため、認証切れ / 権限不足が
# 「backendService が空（target pool ベース）」と同じになる。ここを丸めると、
# 正しく立っている Gateway に対して「作り直せ」という破壊的な指示を出す。
check "転送ルールを取得できなければ偽" 0 '^FALSE$' \
  run_drv GCP_STUB_FR_RC=1 GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  -- apply-kong verdict ingress_is_backend_service_based

check "取得失敗を target pool ベースと断定しない" 0 "確定したわけではありません" \
  run_drv GCP_STUB_FR_RC=1 -- apply-kong lb_mode_diagnosis

check "取得失敗なら作り直しを指示しない" 0 '!Gateway ごと作り直して' \
  run_drv GCP_STUB_FR_RC=1 -- apply-kong lb_mode_diagnosis

check "backendService が空なら作り直しを指示する" 0 "Gateway ごと作り直して" \
  run_drv -- apply-kong lb_mode_diagnosis

check "EXTERNAL-IP を取れなければ LB 方式を確定させない" 0 "LB 方式は確定していません" \
  run_drv K_INGRESS_IP= -- apply-kong lb_mode_diagnosis

# delete -k は KonnectGatewayControlPlane を集合に含むと Konnect（SaaS）側の
# Control Plane ごと消す。overlays/gcp は components/konnect を読み込むため、
# この破壊が l4-rbs の復旧手順という日常運用の経路に乗る。
# 手順を人の記憶に置かず描画結果から決めているので、その分岐を4方向とも見る。
check "描画に Konnect CP が居なければ delete -k を指示する" 0 "kubectl delete -k " \
  run_drv -- apply-kong kong_gateway_reset_command

check "描画に Konnect CP が居たら delete -k を指示しない" 0 '!delete -k' \
  run_drv K_KUSTOMIZE_RENDERED='kind: KonnectGatewayControlPlane' \
  -- apply-kong kong_gateway_reset_command

check "描画に Konnect CP が居たら Gateway だけを消させる" 0 "delete gateway kong" \
  run_drv K_KUSTOMIZE_RENDERED='kind: KonnectGatewayControlPlane' \
  -- apply-kong kong_gateway_reset_command

# 描画できない・空を「Konnect 無し」と同じに扱うと、判定できていないのに
# 破壊的なほうを指示する。判定不能は安全側に倒す。
check "描画に失敗したら安全側に倒す" 0 '!delete -k' \
  run_drv K_KUSTOMIZE_RC=1 -- apply-kong kong_gateway_reset_command

check "描画が空なら安全側に倒す" 0 '!delete -k' \
  run_drv K_KUSTOMIZE_RENDERED= -- apply-kong kong_gateway_reset_command

# 環境の破棄は Gateway だけでは足りない。Konnect の CR と ExternalSecret の finalizer が残り、
# terraform destroy が Operator / ESO を消した後に kong ns と ESO の CRD の削除が止まる。
check "環境の破棄では Konnect CP が居ても delete -k を指示する" 0 "kubectl delete -k " \
  run_drv K_KUSTOMIZE_RENDERED='kind: KonnectGatewayControlPlane' \
  -- apply-kong kong_destroy_command

# delete -k は認証の Secret と Control Plane の削除を同時に投げる。Operator が Konnect の delete を
# 呼ぶ前に認証が消えると Konnect 側に Control Plane が残り、建て直しで 409 になる。
check "環境の破棄は Control Plane の CR を先に消して待ってから delete -k する" 0 \
  '^kubectl delete konnectgatewaycontrolplane --all -n kong --wait --timeout=[0-9]+m && kubectl delete -k ' \
  run_drv -- apply-kong kong_destroy_command

# 前の環境の Control Plane が Konnect に残っていると 409 になる。
check "Control Plane が 409 なら Konnect での削除と annotate を案内する" 0 "kubectl annotate konnectgatewaycontrolplane my-infra-test-control-plane" \
  run_drv K_CP_MESSAGE='{"status":409,"title":"Conflict"}' K_CP_NAME=my-infra-gcp-test -- apply-kong control_plane_diagnosis
check "Control Plane が 409 なら残っている名前を出す" 0 "my-infra-gcp-test" \
  run_drv K_CP_MESSAGE='{"status":409,"title":"Conflict"}' K_CP_NAME=my-infra-gcp-test -- apply-kong control_plane_diagnosis
check "409 以外なら annotate を案内せず理由をそのまま出す" 0 '!annotate' \
  run_drv K_CP_MESSAGE='quota exceeded' -- apply-kong control_plane_diagnosis

# reason=PolicyViolation で絞ると、KGO の Deployment 経由で作られる DataPlane が
# admission で弾かれたときに出る ReplicaSet の FailedCreate を拾えず、
# 弾かれていても「違反はありません」と報告してしまう。
check "admission の失敗を拾う" 0 "admission で弾かれている可能性" \
  run_drv K_EVENTS='Warning FailedCreate replicaset/kong-dataplane-x admission webhook denied' \
  -- apply-kong warn_if_policy_violations

check "Warning が無ければその旨を言う" 0 "Warning イベントはありません" \
  run_drv -- apply-kong warn_if_policy_violations

# probe だと取得失敗も空を返して成功するため、認証切れでも「違反はありません」と
# 肯定報告する。取得できなかったことは 0 件と区別して出す。
check "イベントを取得できなければ取得失敗と言う" 0 "0 件ではなく取得失敗です" \
  run_drv K_EVENTS_RC=1 -- apply-kong warn_if_policy_violations

check "イベントを取得できなければ 0 件と言わない" 0 '!Warning イベントはありません' \
  run_drv K_EVENTS_RC=1 -- apply-kong warn_if_policy_violations

# gateway.networking.k8s.io/gateway-name は KGO 2.2.0 で Service に伝播するように
# なったラベル。版を下げるとセレクタが 0 件になり、EXTERNAL-IP 待ちが
# 「条件成立でもタイムアウト」に見える。そのときに版を疑えるだけの出力を出す。
check "gateway-name 側だけ 0 件なら operator の版を疑わせる" 0 "Kong Operator 2.2.0" \
  run_drv K_INGRESS_SVC= -- apply-kong ingress_selector_diagnosis

check "両方一致していれば版の話はしない" 0 '!Kong Operator 2.2.0' \
  run_drv -- apply-kong ingress_selector_diagnosis

check "Service を数えられなければ 0 件と言わない" 0 "0 件ではなく取得失敗です" \
  run_drv K_INGRESS_SVC_RC=1 -- apply-kong ingress_selector_diagnosis

# 診断関数が正しくても、失敗経路から呼ばれていなければ人には何も届かない。
# 待ち時間を潰して EXTERNAL-IP の待ちだけを落とし、呼ばれることを見る。
check "EXTERNAL-IP が付かなければセレクタの件数まで出す" nonzero "セレクタに一致した ingress Service" \
  run_sut K_INGRESS_IP= GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 -- apply-kong

echo
echo "=== 15. apply-kong ステップの前提と dry-run ==="

# get-credentials が書く kubeconfig は gke-gcloud-auth-plugin を exec credential として
# 参照する。無いと以後の kubectl が全部認証エラーになり、前提確認が偽になって
# 「k8s 層が未 apply」という誤った方向へ誘導される。
# gke-gcloud-auth-plugin「だけ」が無い PATH を作る。run_step は step の前に
# require_cmd と assert_ci_sa_identity_matches を通すので、そこが使う coreutils
# （sed / head / grep / tr）も入れておかないと、この check は別の理由で落ちて
# 「先に落ちた」と誤って合格しうる。増えたときは fail-closed に落ちる。
for c in bash gcloud terraform python3 curl kubectl dirname sed head grep tr; do
  src="$(PATH="$PATH_WITH_STUBS" command -v "$c")" && ln -sf "$src" "${NOCURL}/${c}"
done
check "gke-gcloud-auth-plugin が無ければ先に落ちる" nonzero "gke-gcloud-auth-plugin が見つかりません" \
  run_sut PATH="$NOCURL" -- apply-kong --dry-run

# --dry-run はクラスターに触れない。触れていないのに「前提を確認しました」と出すと、
# 確認していないことを確認したと報告することになる。
check "dry-run で前提を確認したと言わない" 0 '!前提を確認しました' \
  run_sut -- apply-kong --dry-run

check "dry-run では前提確認を飛ばすと明示する" 0 "前提確認.*を飛ばす" \
  run_sut -- apply-kong --dry-run

# --dry-run=client はローカルの構造検査だけで CRD スキーマを見ない。
# spec.extensions を持たない GatewayConfiguration が受理されるかは server-side でしか出ない。
check "apply の前に server-side dry-run を通す" 0 "dry-run=server" \
  run_sut -- apply-kong --dry-run

# 診断関数が正しくても、失敗経路から呼ばれていなければ人には何も届かない。
# LB 方式の待ちだけを落として、どちらの結論が出るかを見る。
check "target pool ベースなら作り直しの手順まで出す" nonzero "Gateway ごと作り直して" \
  run_sut GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 -- apply-kong

check "転送ルールを取得できなければ作り直しを指示しない" nonzero '!Gateway ごと作り直して' \
  run_sut GCP_STUB_FR_RC=1 GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 -- apply-kong

# apply -k は成功しても、konnect_pat が引けていなければ Control Plane / DataPlane は
# 立たない。wait_until が実際に呼ばれて先に進まないことを見る（呼び出しを外す変異は
# mutation.sh 側で検知する）。
check "APIAuthValid が成立しなければ Gateway まで進まない" nonzero '!Gateway が Accepted' \
  run_sut K_APIAUTH_CONDITION=False GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 -- apply-kong

check "Control Plane が Programmed でなければ Gateway まで進まない" nonzero '!Gateway が Accepted' \
  run_sut K_CONTROLPLANE_CONDITION=False GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 -- apply-kong

# ここから下は5条件すべてが揃った正常系。Konnect 接続の「肯定報告」が、取得できた上での
# 結論なのか取得失敗の丸め込みなのかを分ける。
# 待ち時間は必ず潰す。既定の 300 秒のままだと、wait 条件を偽にする変異が当たった
# ときに1件あたり 300 秒待ち、変異テストが現実的な時間で終わらなくなる。
check "正常系は Konnect 接続として正常と報告する" 0 "apply-kong 完了（Konnect 接続）" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 -- apply-kong

check "KonnectExtension を取得できなければ存在すると言わない" 0 '!KonnectExtension が存在します' \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_KONNECTEXTENSION_RC=1 -- apply-kong

check "KonnectExtension が空なら読み込まれていないと言う" 0 "components/konnect を読み込んでいるか確認してください" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_KONNECTEXTENSION= -- apply-kong

check "KonnectExtension を取得できなければ取得失敗と言う" 0 "無しではなく取得失敗です" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_KONNECTEXTENSION_RC=1 -- apply-kong

# API 層の WAF・file-log は overlay の apply -k（components/plugins）に入った。
# plugins/ から名指しで apply -f する形に戻らないこと（戻ると overlay と二重管理になる）。
check "dry-run は overlay を apply -k する（プラグインはここに入る）" 0 "kubectl apply -k .*/kubernetes/test/kong/overlays/gcp" \
  run_sut -- apply-kong --dry-run
check "dry-run は plugins/ を名指しで apply -f しない（apply -k に入っている）" 0 '!apply -f .*/kong/plugins/' \
  run_sut -- apply-kong --dry-run

check "正常系は名指しのプラグインを確認したと報告する（bot-detection）" 0 "KongClusterPlugin bot-detection を確認しました" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 -- apply-kong

# file-logは GCP test にも当たる（components/plugins 経由）。落ちると JSON のアクセスログが出ない。
check "正常系は file-log を確認したと報告する" 0 "KongClusterPlugin file-log を確認しました" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 -- apply-kong

# opentelemetryも GCP test に当たる（components/plugins-otel 経由）。AWS の verify_phase6 と同じく入ったかを確認する。
check "正常系は opentelemetry を確認したと報告する" 0 "KongClusterPlugin opentelemetry を確認しました" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 -- apply-kong

# file-log の JSON は伏せ字なしで stdout に出て、GKE がそれを _Default（30 日。1 件ずつ消せない）へ取り込む。
# _Default の除外が無いまま当てると取り返しがつかないので、apply-kong は何かを当てる前に照会して止まる。
KONG_EXCL_TERM='(resource.type=\"k8s_container\" AND resource.labels.namespace_name=\"kong\" AND resource.labels.container_name=\"proxy\")'
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
sink_fixture() {
  local f="${TMPWORK}/sink.$1.json"
  printf '%s\n' "$2" > "$f"
  printf '%s' "$f"
}
SINK_NONE="$(sink_fixture none '{"name":"_Default"}')"
SINK_DISABLED="$(sink_fixture disabled "{\"exclusions\":[{\"disabled\":true,\"filter\":\"${KONG_EXCL_TERM}\"}]}")"
# Cloud Logging のクエリでは OR が AND より強い。a AND b OR (項) は a AND (b OR (項)) で、proxy の行は a のときしか外れない。
SINK_AND="$(sink_fixture and "{\"exclusions\":[{\"filter\":\"severity>=ERROR AND log_id(\\\"kong-access\\\") OR ${KONG_EXCL_TERM}\"}]}")"
# 空白の並びは暗黙の AND。
SINK_IMPLICIT_AND="$(sink_fixture implicit "{\"exclusions\":[{\"filter\":\"severity>=ERROR log_id(\\\"kong-access\\\") OR ${KONG_EXCL_TERM}\"}]}")"
SINK_NOT="$(sink_fixture not "{\"exclusions\":[{\"filter\":\"log_id(\\\"kong-access\\\") OR NOT ${KONG_EXCL_TERM}\"}]}")"
SINK_BROKEN="$(sink_fixture broken 'not json')"

check "_Default に proxy の除外があれば真" 0 '^TRUE$' \
  run_drv -- apply-kong verdict kong_proxy_excluded_from_default
check "_Default に除外が 1 つも無ければ偽" 0 '^FALSE$' \
  run_drv GCP_STUB_SINK_FILE="$SINK_NONE" -- apply-kong verdict kong_proxy_excluded_from_default
check "除外が無効（disabled）なら偽" 0 '^FALSE$' \
  run_drv GCP_STUB_SINK_FILE="$SINK_DISABLED" -- apply-kong verdict kong_proxy_excluded_from_default
check "最上位の AND で絞った除外は偽（OR が AND より強い）" 0 '^FALSE$' \
  run_drv GCP_STUB_SINK_FILE="$SINK_AND" -- apply-kong verdict kong_proxy_excluded_from_default
check "暗黙の AND（空白）で絞った除外は偽" 0 '^FALSE$' \
  run_drv GCP_STUB_SINK_FILE="$SINK_IMPLICIT_AND" -- apply-kong verdict kong_proxy_excluded_from_default
check "NOT を付けた項は偽" 0 '^FALSE$' \
  run_drv GCP_STUB_SINK_FILE="$SINK_NOT" -- apply-kong verdict kong_proxy_excluded_from_default

# 照会の失敗（認証切れ・権限不足）と、JSON として読めない応答を「除外が無い」に丸めない。
check "_Default を照会できなければ「無い」ではなく照会失敗と言う" nonzero "_Default sink の除外を確かめられませんでした" \
  run_drv GCP_STUB_SINK_RC=1 -- apply-kong assert_kong_proxy_excluded_from_default
check "_Default の応答が JSON でなければ照会失敗と言う" nonzero "_Default sink の除外を確かめられませんでした" \
  run_drv GCP_STUB_SINK_FILE="$SINK_BROKEN" -- apply-kong assert_kong_proxy_excluded_from_default
check "除外が無ければ、作り方を示して止まる" nonzero "kong_proxy_from_default" \
  run_drv GCP_STUB_SINK_FILE="$SINK_NONE" -- apply-kong assert_kong_proxy_excluded_from_default
# python3 が起動できない（127）など、1 以外の失敗を「除外が無い」の案内に流さない。
BROKEN_PY_DIR="${TMPWORK}/broken-python"
mkdir -p "$BROKEN_PY_DIR"
printf '#!/bin/sh\nexit 127\n' > "${BROKEN_PY_DIR}/python3"
chmod +x "${BROKEN_PY_DIR}/python3"
check "判定が 1 以外で落ちたら「除外が無い」と案内しない" nonzero '!有効な除外がありません' \
  run_drv GCP_STUB_SINK_FILE="$SINK_NONE" PATH="${BROKEN_PY_DIR}:${PATH_WITH_STUBS}" -- apply-kong assert_kong_proxy_excluded_from_default
check "判定が 1 以外で落ちたら確かめられなかったと言う" nonzero "終了コード 127" \
  run_drv GCP_STUB_SINK_FILE="$SINK_NONE" PATH="${BROKEN_PY_DIR}:${PATH_WITH_STUBS}" -- apply-kong assert_kong_proxy_excluded_from_default

# 止まるのは Gateway の apply より前。後ろだと base の KONG_PROXY_ACCESS_LOG=off だけが当たり、
# アクセスログが一切出ない状態で止まる。dry-run でも照会する（dry-run が通って本番で止まる、を避ける）。
check "除外が無ければ dry-run でも overlay を当てる前に止まる" nonzero '!kubectl apply' \
  run_sut GCP_STUB_SINK_FILE="$SINK_NONE" -- apply-kong --dry-run
check "照会できなければ overlay を当てる前に止まる" nonzero '!kubectl apply' \
  run_sut GCP_STUB_SINK_RC=1 GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 -- apply-kong
check "除外があれば確認したと報告する" 0 "_Default に Kong の proxy のログの除外があります" \
  run_sut -- apply-kong --dry-run

# apply-kong が探す項は、除外を作る tf の filter の写し。tf 側を変えたら apply-kong が永久に止まる（安全側）が、
# 原因が分かるようにここで照合する。
# shellcheck disable=SC2329  # expect_eq の引数の中で呼ぶため、直接の呼び出しは無い
kong_exclusion_term_agreement() {
  local tf="${ROOT}/terraform/environments/gcp/test/infra/kong-access-logs.tf" sh_term tf_filter
  sh_term="$(sed -nE "s/^readonly KONG_PROXY_EXCLUSION_TERM='(.*)'\$/\\1/p" "$APPLY_KONG")"
  [[ -n "$sh_term" ]] || { echo "抽出できない（apply-kong.sh に KONG_PROXY_EXCLUSION_TERM が無い）"; return 0; }
  tf_filter="$(awk '/^resource "google_logging_project_exclusion" "kong_proxy_from_default"/ { inb = 1 }
    inb && /^[[:space:]]*filter[[:space:]]*=/ { sub(/^[^=]*=[[:space:]]*"/, ""); sub(/"[[:space:]]*$/, ""); gsub(/\\"/, "\""); print; exit }' "$tf")"
  [[ -n "$tf_filter" ]] || { echo "抽出できない（kong-access-logs.tf に kong_proxy_from_default の filter が無い）"; return 0; }
  if [[ "$tf_filter" == *" OR ${sh_term}" || "$tf_filter" == "${sh_term} OR "* || "$tf_filter" == *" OR ${sh_term} OR "* ]]; then
    echo "一致"
  else
    echo "不一致 sh=${sh_term} tf=${tf_filter}"
  fi
}
expect_eq "apply-kong が探す除外の項が kong-access-logs.tf の filter に OR の項として入っている" \
  "一致" "$(kong_exclusion_term_agreement)"

# プラグインは apply -k で入る。apply -f で当てる経路が無いことと、入ったかの確認（KongClusterPlugin の
# 種類まで見る）が Gateway の待ちが済んでから走ることを、kubectl の呼び出し順で見る。
# shellcheck disable=SC2329  # expect_eq の引数の中で呼ぶため、直接の呼び出しは無い
apply_kong_plugin_order() {
  local log="${TMPWORK}/apply-kong-calls.$$.$RANDOM"
  : > "$log"
  run_sut K_CALL_LOG="$log" GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
    GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 "$@" -- apply-kong >/dev/null 2>&1
  local rc=$?
  awk '/get gateway kong/ { last_gw = NR } /apply -f .*\/plugins\// { apply_f++ }
       /get kongclusterplugin / { n++; if (!first_chk) first_chk = NR }
       END { printf "apply_f=%d checked=%d after_gateway=%s", apply_f, n, (n && first_chk > last_gw) ? "yes" : "no" }' "$log"
  echo " rc=${rc}"
  rm -f "$log"
}
expect_eq "プラグインは apply -f せず、入ったかの確認を Gateway の待ちが済んでから 6 つ行う" \
  "apply_f=0 checked=6 after_gateway=yes rc=0" \
  "$(apply_kong_plugin_order)"
expect_eq "Gateway が Programmed にならなければプラグインの確認に進まない" \
  "apply_f=0 checked=0 after_gateway=no rc=1" \
  "$(apply_kong_plugin_order K_GATEWAY_CONDITION=False)"

# プラグインは 2 段で当てる（injection-protection がライセンス受領前の DataPlane に届くのを避ける。レビュー S-1）。
# 1 段目は -l 'example.io/apply-stage!=plugins' 付き（Gateway の待ちより前）、2 段目は全体で、DataPlane の待ちが
# 済んだ後（最後の get gateway の後）に 1 回だけ当てる。順序は kubectl の呼び出し順で見る。
# shellcheck disable=SC2329  # expect_eq の引数の中で呼ぶため、直接の呼び出しは無い
apply_kong_two_stage_order() {
  local log="${TMPWORK}/apply-kong-stage.$$.$RANDOM"
  : > "$log"
  run_sut K_CALL_LOG="$log" GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
    GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 "$@" -- apply-kong >/dev/null 2>&1
  local rc=$?
  awk '/apply -k .*overlays\/gcp/ && !/dry-run/ {
         if (/example\.io\/apply-stage!=plugins/) { staged++; if (!staged_line) staged_line = NR }
         else { full++; if (!full_line) full_line = NR }
       }
       /get gateway kong/ { last_gw = NR }
       END { printf "staged=%d full=%d full_after_gateway=%s staged_first=%s", staged, full, (full && full_line > last_gw) ? "yes" : "no", (staged && full && staged_line < full_line) ? "yes" : "no" }' "$log"
  echo " rc=${rc}"
  rm -f "$log"
}
expect_eq "プラグインは 1 段目（-l 付き）を先に、2 段目（全体）を Gateway の待ちの後に 1 回ずつ当てる" \
  "staged=1 full=1 full_after_gateway=yes staged_first=yes rc=0" \
  "$(apply_kong_two_stage_order)"
expect_eq "Gateway が Programmed にならなければ 2 段目（プラグイン）は当てない" \
  "staged=1 full=0 full_after_gateway=no staged_first=no rc=1" \
  "$(apply_kong_two_stage_order K_GATEWAY_CONDITION=False)"

# 取得失敗を「無い」や「確認した」に丸めない。
check "API 層の WAF を取得できなければ完了と言わない" nonzero "KongClusterPlugin bot-detection を取得できませんでした" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_KCP_RC=1 -- apply-kong

check "同名で別の plugin なら完了と言わない" nonzero "の plugin が 'rate-limiting' です" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_KCP_TYPE=rate-limiting -- apply-kong

# CR があっても Kong に載ったとは限らない（skip-validation で壊れた config も apply は通る）。
# 拒否されると KIC が約 3 秒ごとに送り直し、失敗した push の回数が増える。
check "Kong が設定を受け付けていれば受け付けたと報告する" 0 "Kong が設定を受け付けています" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 -- apply-kong

check "失敗した push が増え続けていれば完了と言わない" nonzero "失敗した push が 61 → 66 回" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 \
  K_PUSHFAIL_COUNT="${TMPWORK}/pushfail-count.$$.1" K_PUSHFAIL_1=61 K_PUSHFAIL_2=66 -- apply-kong

# Konnect への同期。DataPlane が受け付けても Konnect が拒否することがある。
# 不達（network）は Konnect の API 障害でも起きるので止めない。
check "Konnect に届かないだけなら DataPlane が受け付けていれば完了する" 0 "Konnect に届きませんでした（不達が 5 → 6 回）" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 \
  K_PUSHFAIL_COUNT="${TMPWORK}/pushfail-count.$$.2" K_DECK_NET_2=6 -- apply-kong

check "Konnect への同期が成功すれば受け付けたと報告する" 0 "Konnect が設定を受け付けています（同期が成功）" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 \
  K_PUSHFAIL_COUNT="${TMPWORK}/pushfail-count.$$.3" K_DECK_OK_2=4 -- apply-kong

check "Konnect が拒否していれば完了と言わない" nonzero "Konnect への同期の拒否が 2 → 3 回" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 \
  K_PUSHFAIL_COUNT="${TMPWORK}/pushfail-count.$$.4" K_DECK_REJ_2=3 -- apply-kong

check "Konnect への送信が来るまで待つ" nonzero "Konnect への同期の拒否が 2 → 3 回" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 KONG_KONNECT_SYNC_TIMEOUT=30 \
  K_PUSHFAIL_COUNT="${TMPWORK}/pushfail-count.$$.5" K_DECK_REJ_2=3 K_LATE_FROM=6 -- apply-kong

check "送信が無く直近の同期の拒否が残っていれば警告する" 0 "直近の同期で拒否された 1 件が残っています" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_BROKEN=1 -- apply-kong

# 拒否で止まった後の再実行は backoff 中で送信が無い。警告で通すと 2 回目で合格してしまう。
check "送信が無く backoff 中なら完了と言わない" nonzero "Konnect が拒否の後の待ち（backoff）中で、設定は古いままです" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_BROKEN=1 \
  K_LOGS='{"level":"error","logger":"controlplane.konnect-config-synchronizer","msg":"Failed to upload configuration to Konnect","error":"failed to perform update: config update failed: update skipped due to a backoff strategy not being satisfied: next attempt allowed in 14.9s"}' -- apply-kong

check "Konnect の行かは msg ではなく logger で見る" nonzero "Konnect が拒否の後の待ち（backoff）中で、設定は古いままです" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_BROKEN=1 \
  K_LOGS='{"level":"error","logger":"controlplane.konnect-config-synchronizer","msg":"Failed to sync","error":"update skipped due to a backoff strategy not being satisfied"}' -- apply-kong

check "送信が無く拒否が残るときログを取れなければ完了と言わない" nonzero "kong-operator のログ（deploy/kong-operator-kong-operator-controller-manager）を取得できませんでした" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_BROKEN=1 K_LOGS_RC=1 -- apply-kong

check "backoff の行が無いときは Konnect が正しいと言い切らず、確かめるログのコマンドを出す" 0 "kubectl -n kong logs deploy/kong-operator-kong-operator-controller-manager --since=30m | grep konnect-config-synchronizer" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_BROKEN=1 \
  K_LOGS='{"level":"info","logger":"controlplane.dataplane-config-synchronizer","msg":"x"}' -- apply-kong

check "Konnect 以外の backoff の行は Konnect の待ちと取り違えない" 0 "直近の同期で拒否された 1 件が残っています" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_BROKEN=1 \
  K_LOGS='{"level":"info","logger":"controlplane.dataplane-config-synchronizer","msg":"update skipped due to a backoff strategy not being satisfied"}' -- apply-kong

check "待ちの上限が送信間隔より短ければ完了と言わない" nonzero "Konnect への送信間隔（180 秒）より短いです" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 KONG_KONNECT_SYNC_PERIOD=180 KONG_KONNECT_SYNC_TIMEOUT=100 -- apply-kong

check "待っている間に KIC が再起動したら拒否と取り違えない" nonzero "待っている間に kong-operator が再起動しました（Konnect への送信回数が 10 → 0 に戻った）" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 \
  K_PUSHFAIL_COUNT="${TMPWORK}/pushfail-count.$$.8" K_DECK_OK_2=0 K_DECK_REJ_2=0 K_DECK_NET_2=0 -- apply-kong

check "送信が無く直近の同期の拒否が 0 件なら、受け付けたとは言わずに警告して進む" 0 "直近の同期での拒否は 0 件です" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 -- apply-kong

check "Konnect への同期の記録が無ければ完了と言わない" nonzero "Konnect への同期の記録がメトリクスにありません" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_NO_KONNECT=1 -- apply-kong

check "メトリクスを取得できなければ完了と言わない" nonzero "KIC のメトリクス（kong-operator-kong-operator-metrics:8080）を取得できませんでした" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_METRICS_RC=1 -- apply-kong

# Service 名が別物を指していても 200 は返りうる。カウンタの宣言が無ければ「0 回」に丸めない。
check "カウンタの無い本文を失敗 0 回と取り違えない" nonzero "KIC のメトリクス（kong-operator-kong-operator-metrics:8080）を取得できませんでした" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_METRICS_BODY='go_goroutines 42' -- apply-kong

check "db-less の取得でカウンタの無い本文を失敗 0 回と取り違えない" nonzero "KIC のメトリクス（kong-operator-kong-operator-metrics:8080）を取得できませんでした" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 \
  K_PUSHFAIL_COUNT="${TMPWORK}/pushfail-count.$$.6" K_METRICS_BODY='go_goroutines 42' K_METRICS_BODY_FROM=2 K_METRICS_BODY_TO=3 -- apply-kong

check "Konnect の待ちでカウンタの無い本文を送信 0 回と取り違えない" nonzero "KIC のメトリクス（kong-operator-kong-operator-metrics:8080）を取得できませんでした" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 \
  K_PUSHFAIL_COUNT="${TMPWORK}/pushfail-count.$$.7" K_METRICS_BODY='go_goroutines 42' K_METRICS_BODY_FROM=4 -- apply-kong

# 空の digest を突き合わせ表に貼ると「digest が無い」が事実として表に載る。
check "digest を取得できなければ空のまま出さない" 0 "digest を取得できませんでした" \
  run_sut GCP_STUB_BACKEND_SERVICE=projects/p/regions/r/backendServices/b \
  GATEWAY_WAIT_TIMEOUT=1 GATEWAY_WAIT_INTERVAL=1 K_DIGEST_RC=1 -- apply-kong

echo "=== 16. 環境名の単一真実源 ==="

# 真実源は環境 root の local.environment。config.sh の GCP_ENVIRONMENT はその写しで、
# Secret 名・Runner タグ・VM 名・KMS prefix・TF_*_DIR・TF_STATE_* の起点になる。
# ずれると Terraform とスクリプトが別の環境を見るので、GCP を叩く前に落とす。

check "実ファイルと一致していれば通る" 0 "環境名は terraform と一致: test" \
  run_drv -- '' assert_gcp_environment_matches "$INFRA_DIR"

# test 限定の門で外した。環境 root の無い環境は TF_INFRA_DIR が存在しないパスになり、
# main.tf が無いという理由で止まる。環境名は「root が今後も作られない名前」にする（staging の root は
# 別に入るので使わない）。既定 project を持たない名前なので GCP_PROJECT_ID を渡して config.sh を通す。
# 20 節が project の導出を見るので、ここは「GCP を叩く前に止まる」ことだけを固定する。
# 文言まで固定するのは、止まる理由が別のもの（認証切れなど）に入れ替わっても通らないようにするため。
check "環境 root の無い環境名を渡すと GCP を叩く前に落ちる" nonzero \
  "terraform/environments/gcp/nonexistent/infra/main.tf がありません" \
  run_sut GCP_ENVIRONMENT=nonexistent GCP_PROJECT_ID=my-infra-nonexistent -- preflight

# root 側だけ改名した場合。config.sh は既定値のままなので食い違う
# （規約を変えたのに config.sh を直し忘れた状態）。
check "root の local.environment だけずれた場合も検出する" nonzero \
  "local.environment（staging）" \
  run_drv -- '' assert_gcp_environment_matches \
  "$(fake_tf_dir infra-renamed-env "$INFRA_DIR" main.tf \
     's/^\([[:space:]]*environment[[:space:]]*=[[:space:]]*\)"test"$/\1"staging"/')"

# 書式が変わって読めなくなったときに、0件を「一致」と report しないこと。
mkdir -p "${TMPWORK}/infra-noenv"
cp "${INFRA_DIR}/terraform.tfvars" "${TMPWORK}/infra-noenv/"
printf 'locals {\n  region = "asia-northeast1"\n}\n' > "${TMPWORK}/infra-noenv/main.tf"
check "local.environment を読めなければ黙って通さない" nonzero \
  "local.environment を読めませんでした" \
  run_drv -- '' assert_gcp_environment_matches "${TMPWORK}/infra-noenv"

# 照合が preflight の中だけにあると、単独ステップ実行では走らない。実際に GCP を
# 叩くのは apply-infra / bootstrap-runner-token のほうなので、そこで走ることを見る。
# scripts を symlink し、環境 root だけ実体をコピーして改名した repo root を作る。
# 結果は変数で返す。$( ) で受けると、書き換えに失敗したときの exit がサブシェルで
# 終わって呼び出し側に伝わらない。
FAKE_REPO_ROOT=""
make_fake_repo() {
  local environment="$1" infra
  FAKE_REPO_ROOT="${TMPWORK}/repo-${environment}"
  infra="${FAKE_REPO_ROOT}/terraform/environments/gcp/test/infra"
  rm -rf "$FAKE_REPO_ROOT"
  mkdir -p "$infra"
  ln -s "${ROOT}/scripts" "${FAKE_REPO_ROOT}/scripts"
  # 改名するのは環境 root だけ。他の root を欠けたままにすると、環境名の照合を
  # 外した変異が「global/gcp を読めない」で落ちて、外したこと自体とは無関係な
  # メッセージで「検知」になる。
  mkdir -p "${FAKE_REPO_ROOT}/terraform/global"
  ln -s "$GLOBAL_DIR" "${FAKE_REPO_ROOT}/terraform/global/gcp"
  ln -s "$SPEC_K8S_DIR" "${FAKE_REPO_ROOT}/terraform/environments/gcp/test/kubernetes"
  cp "${INFRA_DIR}/terraform.tfvars" "$infra"
  sed 's/^\([[:space:]]*environment[[:space:]]*=[[:space:]]*\)"test"$/\1"'"${environment}"'"/' \
    "${INFRA_DIR}/main.tf" > "${infra}/main.tf"
  # 空振りすると環境名が test のままになり、「食い違いを検出する」つもりの検査が
  # 一致する入力で回る。書式変更で黙って無検査になるのを防ぐ。
  grep -qE "^[[:space:]]*environment[[:space:]]*=[[:space:]]*\"${environment}\"$" "${infra}/main.tf" || {
    echo "make_fake_repo: ${INFRA_DIR}/main.tf の environment を書き換えられなかった"
    exit 1
  }
}

make_fake_repo renamed-env
check "環境名の食い違いは単独ステップ実行でも GCP を叩く前に落ちる" nonzero \
  "local.environment（renamed-env）" \
  run_sut_at "$FAKE_REPO_ROOT" bootstrap-runner-token

# 起点が Analytics 無効の写しを指していることを固定する。本物の tfvars が false の間は、配線を
# 本物（ROOT）に戻しても結果が同じで、ほかの検査では気づけない（本物を true にした時点で初めて落ちる）。
expect_eq "Analytics 無効の写し: 写しの k8s 層 tfvars は enabled = false" "false" \
  "$(run_drv -- apply-kubernetes-ci chart_enabled_in "${SPEC_K8S_DIR}/terraform.tfvars" scalardb_analytics)"
expect_eq "Analytics 無効の写し: SUT は写しから起動する" "${SPEC_ROOT}/scripts/setup-gcp-test.sh" "$SUT"
expect_eq "Analytics 無効の写し: ドライバの k8s root は写し" "$SPEC_K8S_DIR" \
  "$(run_drv -- '' show_config_value TF_K8S_DIR)"
expect_eq "Analytics 無効の写し: main の見立ては写し" "$SPEC_ROOT" "$(in_env -- printenv GCP_STUB_MAIN_ROOT)"
expect_eq "Analytics 無効の写し: 偽の repo root の k8s root は写し" "$SPEC_K8S_DIR" \
  "$(readlink "${FAKE_REPO_ROOT}/terraform/environments/gcp/test/kubernetes")"
echo
echo "=== 17. tf_plan_and_apply の -var-file 配線 ==="

# terraform.tfvars を置かない設計にしたため、-var-file を渡し忘れると
# project_id 等の変数が無いまま plan がエラーになるはずだが、それは「壊れ方」の
# 保証であって「正しく配線されている」ことの証明にはならない。stub 越しに
# terraform plan へ実際に渡った引数を見て確認する。
run_drv GCP_STUB_PLAN="${TMPWORK}/plan-clean.json" \
  GCP_STUB_PLAN_ARGS_FILE="${TMPWORK}/plan-args-with-varfile" \
  -- '' tf_plan_and_apply "$GLOBAL_DIR" "global/gcp" "" "" "$GLOBAL_TFVARS" >/dev/null 2>&1

check "var-file を渡すと terraform plan に -var-file として届く" 0 "-var-file=${GLOBAL_TFVARS}" \
  cat "${TMPWORK}/plan-args-with-varfile"

run_drv GCP_STUB_PLAN="${TMPWORK}/plan-clean.json" \
  GCP_STUB_PLAN_ARGS_FILE="${TMPWORK}/plan-args-without-varfile" \
  -- '' tf_plan_and_apply "$GLOBAL_DIR" "global/gcp" >/dev/null 2>&1

# 否定形かつハイフン始まり。check が grep に -- を渡していないと、この検査は
# 入力に関わらず常に PASS する（grep がオプション解釈で非ゼロ終了し、それが
# 「出ていない」に化ける）。harness 側の fail-open を踏む形をあえて残しておく。
check "var-file を渡さなければ -var-file を付けない" 0 '!-var-file' \
  cat "${TMPWORK}/plan-args-without-varfile"

echo
echo "=== 18. tfvars 解決の一本化（gcp_tfvars_path） ==="

# global だけ tfvars が envs/<env>.tfvars に分かれている。この解決を
# assert_ci_sa_identity_matches 越しにしか見ていないと、他の呼び出し側
# （preflight の warn_if_not_registered 等）が同じ関数を使わずに個別で
# パスを組み立て直したときの検出が遅れる。関数単体でも直接見る。
check "global の envs/<env>.tfvars を解決する" 0 "$GLOBAL_TFVARS" \
  run_drv -- '' gcp_tfvars_path "$GLOBAL_DIR"

check "直下の terraform.tfvars がある root はそちらを優先する" 0 \
  "${INFRA_DIR}/terraform.tfvars" \
  run_drv -- '' gcp_tfvars_path "$INFRA_DIR"

mkdir -p "${TMPWORK}/no-tfvars-anywhere"
printf 'resource "google_service_account" "x" {}\n' > "${TMPWORK}/no-tfvars-anywhere/main.tf"
check "tfvars がどこにも無ければ die する" nonzero "envs/test.tfvars もありません" \
  run_drv -- '' gcp_tfvars_path "${TMPWORK}/no-tfvars-anywhere"

# 構造で塞いだ穴は、旧形式そのものを禁止しないと書き戻された瞬間に再発する。
# terraform が自動ロードする tfvars は、envs/ を持つ root に復活すると -var-file を
# 正しく渡していても自動ロード分が混ざる（以前塞いだ経路が無言で開く）。
# 「どちらか片方があれば通す」実装だと、これが素通りする。
#
# 自動ロードは4形式ある。1形式だけ検査しても残り3形式は素通りするので、全部を置く。
# とくに *.auto.tfvars は -var-file より先に読まれるだけなので、同じ変数を両方に
# 書いてあれば無症状になり、片方にしか無い変数だけ静かに混ざる（気づけない形）。
# https://developer.hashicorp.com/terraform/language/values/variables
#
# 各形式に別々の dir を使う。1つの dir に4形式まとめて置くと、最初に見つかった
# 1形式で die した時点でループを抜けるため、残り3形式の検知が「検査したつもり」になる。
for auto_form in terraform.tfvars terraform.tfvars.json x.auto.tfvars x.auto.tfvars.json; do
  auto_dir="${TMPWORK}/both-forms-${auto_form}"
  mkdir -p "${auto_dir}/envs"
  cp "$GLOBAL_TFVARS" "${auto_dir}/envs/test.tfvars"
  cp "$GLOBAL_TFVARS" "${auto_dir}/${auto_form}"
  check "自動ロードされる ${auto_form} の書き戻しを検出する（envs/ と併用させない）" nonzero \
    "${auto_form} と envs/ が両方あります" \
    run_drv -- '' gcp_tfvars_path "${auto_dir}"
done

# リポジトリの現物が旧形式に戻っていないことは、この節の先頭の
# 「global の envs/<env>.tfvars を解決する」が兼ねる（書き戻されると上の die に落ちて
# あの check が FAIL する）。同じことを二重に書かない。

echo
echo "=== 19. state 境界の一意性（envs/*.tfvars の project_id） ==="

# 「state 1本 = GCP project 1つ」を担保しているのは envs/ のファイル名だけで、
# 中身の project_id は手で書く。test からコピーして直し忘れると、別名の state が
# 同じ project を管理対象にする。assert_ci_sa_identity_matches は GCP_PROJECT_ID との
# 一致しか見ないため、GCP_PROJECT_ID を既定のままにしているとこの経路は素通りする。
check "リポジトリの envs/*.tfvars は project_id が重複していない" 0 "相異なります" \
  run_drv -- '' assert_env_tfvars_projects_unique "${GLOBAL_DIR}/envs"

mkdir -p "${TMPWORK}/envs-dup"
cp "$GLOBAL_TFVARS" "${TMPWORK}/envs-dup/test.tfvars"
cp "$GLOBAL_TFVARS" "${TMPWORK}/envs-dup/staging.tfvars"
check "project_id を直し忘れたコピーを検出する" nonzero "project_id が同じです" \
  run_drv -- '' assert_env_tfvars_projects_unique "${TMPWORK}/envs-dup"

mkdir -p "${TMPWORK}/envs-distinct"
cp "$GLOBAL_TFVARS" "${TMPWORK}/envs-distinct/test.tfvars"
sed 's/^project_id.*/project_id = "my-infra-staging"/' "$GLOBAL_TFVARS" \
  > "${TMPWORK}/envs-distinct/staging.tfvars"
check "project_id を直してあれば通す" 0 "相異なります" \
  run_drv -- '' assert_env_tfvars_projects_unique "${TMPWORK}/envs-distinct"

# 抽出できなかった＝合格、にしない。0 件は「重複が無い」ではなく「境界の宣言が消えた」。
mkdir -p "${TMPWORK}/envs-empty"
check "*.tfvars が1本も無ければ die する（0 件を合格にしない）" nonzero \
  "1本もありません" \
  run_drv -- '' assert_env_tfvars_projects_unique "${TMPWORK}/envs-empty"

check "envs/ ごと消えていれば die する" nonzero "がありません" \
  run_drv -- '' assert_env_tfvars_projects_unique "${TMPWORK}/no-such-envs"

# project_id の書式が変わって読めなくなったときも合格にしない（tf_tfvars_project_id の die）。
mkdir -p "${TMPWORK}/envs-noformat"
sed 's/^project_id.*/project_id = my-infra-test/' "$GLOBAL_TFVARS" \
  > "${TMPWORK}/envs-noformat/test.tfvars"
check "project_id を読めなければ die する" nonzero "project_id を読めませんでした" \
  run_drv -- '' assert_env_tfvars_projects_unique "${TMPWORK}/envs-noformat"

# 関数があっても呼ばれていなければ効かない。state 名を決める層で実際に通ることを見る。
check "bootstrap-global が apply の前に一意性を確かめる" 0 "相異なります" \
  run_sut -- --dry-run bootstrap-global

echo
echo "=== 20. 環境軸（GCP_ENVIRONMENT、 /  /） ==="

# 手元は別の作業で導出した。CI 変数4本は environment_scope（gcp-test-* / gcp-staging-*）で分け、
# staging の値の登録で test 限定の門は外した。門の代わりに、環境ごとの project の導出を固定する。
# 既定の GCP_PROJECT_ID が test のままだと、GCP_ENVIRONMENT=staging では run_step の照合
# （assert_ci_sa_identity_matches。全ステップの手前で GCP を叩く前に落とす）が毎回止まり、
# GCP_PROJECT_ID を手で渡す運用になる。導出はその手間を省く写しで、食い違いは照合が止める。
# 照合は GCP_PROJECT_ID と tfvars の一致しか見ないので、導出そのものをここで見る。
check "GCP_ENVIRONMENT=test なら config.sh を通る" 0 "preflight" \
  run_sut GCP_ENVIRONMENT=test -- list

check "GCP_ENVIRONMENT=staging も config.sh の時点では止まらない" 0 "preflight" \
  run_sut GCP_ENVIRONMENT=staging -- list

expect_eq "test の既定 project は envs/test.tfvars の project_id と一致する" \
  "$(sed -n 's/^project_id *= *"\([a-z0-9-]*\)".*/\1/p' "${GLOBAL_DIR}/envs/test.tfvars")" \
  "$(run_drv GCP_ENVIRONMENT=test -- '' show_config_value GCP_PROJECT_ID)"

expect_eq "staging の既定 project は envs/staging.tfvars の project_id と一致する" \
  "$(sed -n 's/^project_id *= *"\([a-z0-9-]*\)".*/\1/p' "${GLOBAL_DIR}/envs/staging.tfvars")" \
  "$(run_drv GCP_ENVIRONMENT=staging -- '' show_config_value GCP_PROJECT_ID)"

expect_eq "staging の global state 名は global-gcp-staging（envs/staging.tfvars のファイル名）" \
  "global-gcp-staging" \
  "$(run_drv GCP_ENVIRONMENT=staging -- '' show_config_value TF_STATE_GLOBAL)"

check "既定 project を持たない環境名は GCP_PROJECT_ID が無ければ止まる" nonzero \
  "既定 project がありません" \
  run_sut GCP_ENVIRONMENT=nonexistent -- list

check "既定 project を持たない環境名も GCP_PROJECT_ID を渡せば config.sh を通る" 0 "preflight" \
  run_sut GCP_ENVIRONMENT=nonexistent GCP_PROJECT_ID=my-infra-nonexistent -- list

echo
echo "=== 21. preflight が gcp_tfvars_path の die を握り潰さない ==="

# cmd "$(...)" の形だと die はサブシェルで終わり、空パスのまま WARN を出して
# rc=0 で「preflight 完了」まで進む。旧形式の禁止が警告に落ちる。
mkdir -p "${TMPWORK}/global-both-forms/envs"
cp "$GLOBAL_TFVARS" "${TMPWORK}/global-both-forms/envs/test.tfvars"
cp "$GLOBAL_TFVARS" "${TMPWORK}/global-both-forms/terraform.tfvars"
check "旧形式の書き戻しで preflight が止まる" nonzero \
  "terraform.tfvars と envs/ が両方あります" \
  run_drv SPEC_TF_GLOBAL_DIR="${TMPWORK}/global-both-forms" -- preflight step_main

check "止まったあとに「preflight 完了」を出さない" nonzero '!preflight 完了' \
  run_drv SPEC_TF_GLOBAL_DIR="${TMPWORK}/global-both-forms" -- preflight step_main

echo
echo "=== 22. prevent_destroy の被覆 ==="

# 「この root の該当リソース全部に付けた」はコメントでは保てない。並行 MR が
# 同じ class のリソースを足すと、git は無衝突でマージし、コメントだけが嘘になる。
# 走査は「消してもすぐ作り直せる type の allowlist」を持ち、それ以外を全部要求する
# （「ID が予約される type の一覧」と照合する形だと、一覧漏れが同じ穴になる）。
check "実ファイルは全ての対象に prevent_destroy が付いている" 0 \
  "全て prevent_destroy が付いています" \
  run_drv -- '' assert_global_prevent_destroy_covered "${GLOBAL_DIR}/main.tf"

# 実際に起きた形（並行する変更が google_service_account を1本足した）。既存の行は1つも
# 変えないので、型で走査していなければ素通りする。
{ cat "${GLOBAL_DIR}/main.tf"
  printf 'resource "google_service_account" "added_later" {\n  account_id = "infra-added-later"\n}\n'
} > "${TMPWORK}/global-added-sa.tf"
check "あとから足した SA に付いていなければ名指しで落ちる" nonzero \
  "google_service_account.added_later に prevent_destroy がありません" \
  run_drv -- '' assert_global_prevent_destroy_covered "${TMPWORK}/global-added-sa.tf"

# 既存から外された場合。1行消すだけなので plan も validate も通る。
awk '!dropped && /prevent_destroy = true/ { dropped = 1; next } { print }' \
  "${GLOBAL_DIR}/main.tf" > "${TMPWORK}/global-dropped-pd.tf"
check "既存から外されても落ちる" nonzero \
  "google_iam_workload_identity_pool.gitlab に prevent_destroy がありません" \
  run_drv -- '' assert_global_prevent_destroy_covered "${TMPWORK}/global-dropped-pd.tf"

# 外し方は「行を消す」だけではない。MR 自身が teardown を「このブロックを外すコミット」と
# 定義しているので（main.tf）、最も安い外し方はコメントアウトである。Terraform は
# コメントを読まないので、行を素で拾う走査が「付いている」と数えると、plan -destroy が
# 通る状態で ok を出す。HCL のコメントは 3 形式あり、行末に付く形もあるので 4 つとも
# 別々に見る（1 形式だけ塞いでも残りで同じ穴が開く）。
#
# 各 fixture には guard 付きのリソースを1本足しておく。1本だけだと「prevent_destroy を
# 1つも読めませんでした」の die が先に出て、名指しの die を通ったことにならない。
guarded_fixture='resource "google_service_account" "guarded" {
  lifecycle {
    prevent_destroy = true
  }
}
'

awk '!c && /^[[:space:]]*prevent_destroy = true$/ { sub(/prevent_destroy/, "# prevent_destroy"); c = 1 } { print }' \
  "${GLOBAL_DIR}/main.tf" > "${TMPWORK}/global-commented-hash.tf"
check "prevent_destroy が # でコメントアウトされていれば落ちる" nonzero \
  "google_iam_workload_identity_pool.gitlab に prevent_destroy がありません" \
  run_drv -- '' assert_global_prevent_destroy_covered "${TMPWORK}/global-commented-hash.tf"

{ printf '%s\n' "$guarded_fixture"
  printf 'resource "google_service_account" "x" {\n  lifecycle {\n    // prevent_destroy = true\n  }\n}\n'
} > "${TMPWORK}/global-commented-slash.tf"
check "prevent_destroy が // でコメントアウトされていれば落ちる" nonzero \
  "google_service_account.x に prevent_destroy がありません" \
  run_drv -- '' assert_global_prevent_destroy_covered "${TMPWORK}/global-commented-slash.tf"

{ printf '%s\n' "$guarded_fixture"
  printf 'resource "google_service_account" "x" {\n  /* lifecycle {\n    prevent_destroy = true\n  } */\n}\n'
} > "${TMPWORK}/global-commented-block.tf"
check "lifecycle ブロックが /* */ で囲まれていれば落ちる" nonzero \
  "google_service_account.x に prevent_destroy がありません" \
  run_drv -- '' assert_global_prevent_destroy_covered "${TMPWORK}/global-commented-block.tf"

# 行頭だけ見る形では塞がらない。手順を行末に書き残す形は普通に起きる。
{ printf '%s\n' "$guarded_fixture"
  printf 'resource "google_service_account" "x" {\n  lifecycle {\n    ignore_changes = [description] # prevent_destroy = true に戻すのは \n  }\n}\n'
} > "${TMPWORK}/global-commented-trailing.tf"
check "行末コメントの中の prevent_destroy を数えない" nonzero \
  "google_service_account.x に prevent_destroy がありません" \
  run_drv -- '' assert_global_prevent_destroy_covered "${TMPWORK}/global-commented-trailing.tf"

# 件数（ok に出る N）は「guard 付き resource の数」。apply 後チェックが
# 「plan -destroy に並ぶ件数と一致すること」を求めているので、定義を固定する。
# resource の外の行を数えず、同じ resource で 2 回も数えない。
printf 'locals {\n  prevent_destroy = true\n}\n\nresource "google_service_account" "x" {\n  lifecycle {\n    prevent_destroy = true\n    prevent_destroy = true\n  }\n}\n' \
  > "${TMPWORK}/global-count-def.tf"
check "件数は guard 付き resource の数（外の行と重複を数えない）" 0 \
  "（1 件 / resource 全1 件）" \
  run_drv -- '' assert_global_prevent_destroy_covered "${TMPWORK}/global-count-def.tf"

# 走査の向きが逆（「ID が予約される type の一覧」と照合する形）だと、一覧に無い type が
# 足された瞬間に無言で対象外になる。allowlist 側で持っていればここで落ちる。
{ cat "${GLOBAL_DIR}/main.tf"
  printf 'resource "google_kms_crypto_key" "later" {\n  name = "x"\n}\n'
} > "${TMPWORK}/global-added-newtype.tf"
check "allowlist に無い新しい type が足されたら落ちる" nonzero \
  "google_kms_crypto_key.later に prevent_destroy がありません" \
  run_drv -- '' assert_global_prevent_destroy_covered "${TMPWORK}/global-added-newtype.tf"

# 抽出できなかった＝合格、にしない。0 件は「全部に付いている」ではなく走査の破綻。
# 2 つの 0 件は別物なので、期待する文言も分けて別々に見る（片方の die を外したときに、
# もう片方の die が同じ check を通してしまうと、外したことが検知できない）。
printf 'resource "google_project_iam_member" "x" {\n  project = "p"\n}\n' \
  > "${TMPWORK}/global-no-guarded.tf"
check "prevent_destroy 付きを1つも読めなければ落ちる（0 件を合格にしない）" nonzero \
  "prevent_destroy 付きのリソースを1つも読めませんでした" \
  run_drv -- '' assert_global_prevent_destroy_covered "${TMPWORK}/global-no-guarded.tf"

printf '# resource が1つも無い（書式が変わって読めなくなった状態）\n' \
  > "${TMPWORK}/global-no-resource.tf"
check "resource を1つも読めなければ落ちる（0 件を合格にしない）" nonzero \
  "resource を1つも読めませんでした" \
  run_drv -- '' assert_global_prevent_destroy_covered "${TMPWORK}/global-no-resource.tf"

check "main.tf ごと消えていれば落ちる" nonzero "がありません" \
  run_drv -- '' assert_global_prevent_destroy_covered "${TMPWORK}/no-such-main.tf"

# 関数があっても呼ばれていなければ効かない。apply の手前で通ることを見る。
check "bootstrap-global が apply の前に被覆を確かめる" 0 \
  "全て prevent_destroy が付いています" \
  run_sut -- --dry-run bootstrap-global

echo "=== 23. vault-login-jwt の署名内容と単一真実源 ==="

# ステップではないため照合を自前で持っている。それが効いているかと、出力が Vault に
# 受理される形かを見る（gcloud / curl はスタブで GCP は叩かない）。
VAULT_JWT_SUT="${ROOT}/scripts/setup-gcp-test/vault-login-jwt.sh"
SIGNJWT_CAPTURE="${TMPWORK}/signjwt-request.json"

# signJwt に渡した claim を1行にして出す。exp は絶対時刻なので残り秒数に直して判定する。
jwt_claim_report() {
  rm -f "$SIGNJWT_CAPTURE"
  in_env GCP_STUB_SIGNJWT_CAPTURE="$SIGNJWT_CAPTURE" -- \
    bash "$VAULT_JWT_SUT" "$@" >/dev/null 2>&1
  [[ -s "$SIGNJWT_CAPTURE" ]] || { echo "signJwt が呼ばれていません"; return 0; }
  python3 - "$SIGNJWT_CAPTURE" <<'PYJWT'
import json, sys, time
req = json.load(open(sys.argv[1]))
c = json.loads(req["payload"])
ttl = c["exp"] - int(time.time())
# 実効的な制約は JWT 自身の exp。max_jwt_exp（900秒）は login 時刻起点なので
# この構成では実質効かないが、900 を上限として扱う。
print("sub=%s aud=%s exp_within_900=%s" % (
    c["sub"], c["aud"], "yes" if 0 < ttl <= 900 else "no(%ds)" % ttl))
PYJWT
}

# 直書きは値が正しいうちは実行しても気づけない（動作が config.sh 経由と同じ）。静的に禁止する。
jwt_sa_literal_report() {
  local hits
  hits="$(grep -oE '[a-z0-9-]+@[a-z0-9-]+\.iam\.gserviceaccount\.com' "$VAULT_JWT_SUT" | sort -u)"
  # 0 件を空文字で返すと「grep の書式が変わって何も出ない」と区別できない。
  [[ -z "$hits" ]] && { echo "直書き無し"; return 0; }
  printf '%s\n' "$hits"
}

expect_eq "vault-login-jwt は SA メールを直書きしない（config.sh が真実源）" \
  "直書き無し" \
  "$(jwt_sa_literal_report)"

# stdout は JWT 専用。common.sh の ok() が混ざると TF_VAR_vault_login_jwt が黙って壊れる。
expect_eq "vault-login-jwt の stdout は JWT だけ（診断ログが混ざらない）" \
  "STUB.SIGNED.JWT" \
  "$(in_env GCP_STUB_SIGNJWT_CAPTURE="$SIGNJWT_CAPTURE" -- bash "$VAULT_JWT_SUT" plan_refresh 2>/dev/null)"

# plan の write policy 共有をやめたため role 名も plan_refresh 専用（gitlab-ci-plan-test）に分かれる。
expect_eq "plan_refresh の JWT は CI_PLAN_REFRESH_SA を sub にし exp が 900 秒以内" \
  "sub=infra-terraform-plan-refresh@my-infra-test.iam.gserviceaccount.com aud=https://vault/gitlab-ci-plan-test exp_within_900=yes" \
  "$(jwt_claim_report plan_refresh)"

expect_eq "apply の JWT は CI_APPLY_SA を sub にする" \
  "sub=infra-terraform-apply@my-infra-test.iam.gserviceaccount.com aud=https://vault/gitlab-ci-test exp_within_900=yes" \
  "$(jwt_claim_report apply)"

check "vault-login-jwt は project_id が tfvars と食い違うと署名前に落ちる" nonzero \
  "GCP_PROJECT_ID（wrong-project）" \
  in_env -- bash "$VAULT_JWT_SUT" plan_refresh wrong-project

# GCP_ENVIRONMENT を振る形の門で止まりここに到達しない。§16 と同じく root 側を
# 改名した別 repo root から起動する。
make_fake_repo renamed-env
check "vault-login-jwt も環境名の食い違いで署名前に落ちる" nonzero \
  "local.environment（renamed-env）" \
  in_env -- bash "${FAKE_REPO_ROOT}/scripts/setup-gcp-test/vault-login-jwt.sh" plan_refresh

# 案内先の直書きは正常系では表示されないため実行しても気づけない。静的に禁止する。
jwt_tfvars_literal_report() {
  local hits
  hits="$(grep -oE 'terraform/global/gcp/[A-Za-z0-9_.<>/-]*tfvars' "$VAULT_JWT_SUT" | sort -u)"
  [[ -z "$hits" ]] && { echo "直書き無し"; return 0; }
  printf '%s\n' "$hits"
}

expect_eq "vault-login-jwt は global の tfvars パスを直書きしない（gcp_tfvars_path が真実源）" \
  "直書き無し" \
  "$(jwt_tfvars_literal_report)"

check "vault-login-jwt は plan_refresh / apply 以外の第1引数を拒否する" nonzero \
  "第1引数は plan_refresh または apply" \
  in_env -- bash "$VAULT_JWT_SUT" bogus

# --- CI 経路（gcloud を通らず GitLab OIDC → STS → generateAccessToken で impersonate する）
#
# gcloud を1本も置かない PATH で走らせる。「CI では gcloud を使わない」は仕様そのもので、
# gcloud スタブがある PATH で試すと、呼んでしまっていても成功して見えるため検証にならない。
STUB_NO_GCLOUD="${TMPWORK}/stub-no-gcloud"
mkdir -p "$STUB_NO_GCLOUD"
for f in "${STUB}"/*; do
  [[ "$(basename "$f")" == "gcloud" ]] && continue
  ln -sf "$f" "${STUB_NO_GCLOUD}/$(basename "$f")"
done
PATH_NO_GCLOUD="${STUB_NO_GCLOUD}:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# CI の既定環境。GITLAB_OIDC_TOKEN / GOOGLE_WORKLOAD_IDENTITY_PROVIDER は
# .gitlab-ci.yml の .gcp_terraform_base（id_tokens と CI 変数）が用意する。
in_ci_env() {
  in_env CI=true PATH="$PATH_NO_GCLOUD" \
    GITLAB_OIDC_TOKEN=stub-oidc-token \
    GOOGLE_WORKLOAD_IDENTITY_PROVIDER=projects/1/locations/global/workloadIdentityPools/p/providers/v \
    "$@"
}

# この PATH に gcloud が残っていると、下の「gcloud 無しで出せる」が証明にならない
# （呼んでしまっていても通る）。検査自身の前提をここで固定する。
expect_eq "CI 経路テスト用の PATH に gcloud が無い" \
  "gcloud 無し" \
  "$(env -i PATH="$PATH_NO_GCLOUD" sh -c 'command -v gcloud || echo "gcloud 無し"')"

# role 名を CI 側にも書くと、aud（vault-login-jwt.sh）と TF_VAR_vault_login_role が
# 別々に育つ。値が合っているうちは動くので実行しても気づけない。静的に禁止する。
# gitlab-ci-token（backend の username）は環境名を含まないのでここには当たらない。
ci_vault_role_literal_report() {
  local hits
  hits="$(grep -oE 'gitlab-ci-(plan-)?\$\{GCP_ENVIRONMENT\}' "$CI_FILE" | sort -u)"
  [[ -z "$hits" ]] && { echo "直書き無し"; return 0; }
  printf '%s\n' "$hits"
}

expect_eq ".gitlab-ci.yml は Vault role 名を直書きしない（vault-login-jwt.sh が真実源）" \
  "直書き無し" \
  "$(ci_vault_role_literal_report)"

# export VAR="$(cmd)" は cmd ではなく export の終了ステータス（常に 0）を返す。
# 署名に失敗しても空のまま素通りし、role 空 = Vault に繋がないと合わさって
# 「Vault 抜きで plan/apply が進む」形になる。代入と export を分ける書き方を強制する。
ci_vault_export_subshell_report() {
  local hits
  hits="$(grep -nE 'export +TF_VAR_vault_login_(jwt|role)="\$\(' "$CI_FILE" || true)"
  [[ -z "$hits" ]] && { echo "握り潰し無し"; return 0; }
  printf '%s\n' "$hits"
}

expect_eq ".gitlab-ci.yml は vault-login-jwt.sh の終了ステータスを握り潰さない" \
  "握り潰し無し" \
  "$(ci_vault_export_subshell_report)"

# role 名は JWT の aud と同じ1箇所から出す。CI は --role-only の出力を
# TF_VAR_vault_login_role に入れるので、ここがずれると Vault が login を拒否する。
expect_eq "--role-only は aud と同じ role 名を出す（plan_refresh）" \
  "gitlab-ci-plan-test" \
  "$(in_env -- bash "$VAULT_JWT_SUT" plan_refresh --role-only 2>/dev/null)"

expect_eq "--role-only は aud と同じ role 名を出す（apply）" \
  "gitlab-ci-test" \
  "$(in_env -- bash "$VAULT_JWT_SUT" apply --role-only 2>/dev/null)"

# --role-only と project_id を同時に渡せること（位置引数の解釈が壊れていないこと）。
check "--role-only でも project_id の食い違いは署名前に落ちる" nonzero \
  "GCP_PROJECT_ID（wrong-project）" \
  in_env -- bash "$VAULT_JWT_SUT" apply wrong-project --role-only

expect_eq "CI 経路は gcloud 無しで plan_refresh の JWT を出せる" \
  "sub=infra-terraform-plan-refresh@my-infra-test.iam.gserviceaccount.com aud=https://vault/gitlab-ci-plan-test exp_within_900=yes" \
  "$(rm -f "$SIGNJWT_CAPTURE"; in_ci_env GCP_STUB_SIGNJWT_CAPTURE="$SIGNJWT_CAPTURE" -- \
       bash "$VAULT_JWT_SUT" plan_refresh >/dev/null 2>&1
     python3 - "$SIGNJWT_CAPTURE" <<'PYCI'
import json, sys, time
req = json.load(open(sys.argv[1]))
c = json.loads(req["payload"])
ttl = c["exp"] - int(time.time())
print("sub=%s aud=%s exp_within_900=%s" % (
    c["sub"], c["aud"], "yes" if 0 < ttl <= 900 else "no(%ds)" % ttl))
PYCI
)"

# 入力が欠けたまま進むと、空の subject_token で STS を叩いて分かりにくい 400 になる。
# 手前で名指しして落とす。
check "CI 経路は GITLAB_OIDC_TOKEN が空なら STS を叩く前に落ちる" nonzero \
  "GITLAB_OIDC_TOKEN が空です" \
  in_ci_env GITLAB_OIDC_TOKEN= -- bash "$VAULT_JWT_SUT" plan_refresh

check "CI 経路は GOOGLE_WORKLOAD_IDENTITY_PROVIDER が空なら落ちる" nonzero \
  "GOOGLE_WORKLOAD_IDENTITY_PROVIDER が空です" \
  in_ci_env GOOGLE_WORKLOAD_IDENTITY_PROVIDER= -- bash "$VAULT_JWT_SUT" plan_refresh

# 未知のオプションを位置引数として吸うと GCP_PROJECT_ID の上書きになり、assert が
# 「project_id の食い違い」で落ちる。fail-closed ではあるが、原因（タイプミス）が
# エラーから読み取れない。
check "vault-login-jwt は未知のオプションを project_id として吸わない" nonzero \
  "未知のオプション: --dry-run" \
  in_env -- bash "$VAULT_JWT_SUT" apply --dry-run

# --- .gcp_terraform_k8s_vault_base の Vault 配線
#
# 対象ジョブを SA 名から推測すると、推測が外れた先が write role（apply）になる。
# GCP_SERVICE_ACCOUNT と同じく variables: の上書きで切り替える。
# 「既定が空」「上書きは Vault へ到達する2ジョブだけ」「before_script に SA 名比較が
# 出てこない」の3つを見る。

# .gitlab-ci.yml のトップレベルキー1つ分を抜く（次のトップレベルキーの手前まで）。
ci_top_level_block() {
  awk -v anchor="$1" '
    $0 == anchor { p = 1; next }
    p && /^[^[:space:]]/ { exit }
    p { print }
  ' "$CI_FILE"
}

# .gcp_shared の断片1つ分を抜く（同じ字下げ2の次のキー・コメントの手前まで）。
ci_gcp_shared_snippet() {
  ci_top_level_block '.gcp_shared:' | awk -v anchor="  $1:" '
    $0 == anchor { p = 1; next }
    p && /^  [^[:space:]]/ { exit }
    p { print }
  '
}

# kubeconfig を取るテンプレートは .gcp_shared の gke_get_credentials を参照すること。
# 断片の中身を検査しても、テンプレートが自前の写しに戻っていれば検査は写しを見ない。
ci_gke_get_credentials_refs_report() {
  local anchor block missing=""
  # shellcheck disable=SC2016  # grep -F の literal パターン
  for anchor in '.gcp_terraform_k8s_vault_base:' '.gcp_kubectl_base:'; do
    block="$(ci_top_level_block "$anchor")"
    [[ -z "$block" ]] && { echo "抽出できない（${anchor} が見つからない）"; return 0; }
    grep -qF -- '- !reference [.gcp_shared, gke_get_credentials]' <<<"$block" || missing+="${anchor} "
  done
  [[ -n "$missing" ]] && { echo "断片を参照していない: ${missing}"; return 0; }
  # 写しが残っていないこと（断片の外で get-credentials を直接呼んでいない）。
  local copies
  copies="$(grep -cF 'gcloud container clusters get-credentials "' "$CI_FILE" || true)"
  [[ "$copies" == "1" ]] || { echo "get-credentials の呼び出しが ${copies} 箇所ある（断片の1箇所だけのはず）"; return 0; }
  echo "2テンプレートとも .gcp_shared の断片を参照"
}

expect_eq "kubeconfig を取るテンプレートは .gcp_shared の gke_get_credentials を共有する" \
  "2テンプレートとも .gcp_shared の断片を参照" \
  "$(ci_gke_get_credentials_refs_report)"

# キー名と値の対応をそのまま出す。0 件なら「抽出できない」を出して FAIL に倒す
# （書式が変わったこと自体が検知対象。空を合格にしない）。
ci_vault_login_mode_map() {
  local out
  out="$(awk '
    /^[^[:space:]#]/ { key = $0; sub(/:.*$/, "", key) }
    /^    VAULT_LOGIN_MODE:/ {
      v = $0; sub(/^    VAULT_LOGIN_MODE:[[:space:]]*/, "", v)
      print key "=" v
    }
  ' "$CI_FILE")"
  [[ -z "$out" ]] && { echo "抽出できない（VAULT_LOGIN_MODE の宣言が1件も無い）"; return 0; }
  printf '%s\n' "$out"
}

expect_eq "VAULT_LOGIN_MODE の既定は空で、上書きは Vault へ到達する2ジョブだけ" \
  '.gcp_terraform_k8s_vault_base=""
terraform_gcp_k8s_plan_refresh="plan_refresh"
terraform_gcp_k8s_apply="apply"' \
  "$(ci_vault_login_mode_map)"

# SA 名でジョブの意図を推測すると、一致しなかった先が write role になる。
# .gcp_terraform_base の GCP_SERVICE_ACCOUNT 宣言はこのブロックの外なので当たらない。
ci_vault_sa_comparison_report() {
  local block hits
  # ブロックが空（アンカーの改名・削除）を合格にしない。「比較が無い」と
  # 「そもそも読めていない」は区別する。
  block="$(ci_top_level_block '.gcp_terraform_k8s_vault_base:')"
  [[ -z "$block" ]] && { echo "抽出できない（.gcp_terraform_k8s_vault_base: が見つからない）"; return 0; }
  hits="$(grep -nE 'GOOGLE_(PLAN|PLAN_REFRESH|APPLY)_SERVICE_ACCOUNT' <<<"$block" || true)"
  [[ -z "$hits" ]] && { echo "SA 名比較 無し"; return 0; }
  printf '%s\n' "$hits"
}

expect_eq ".gcp_terraform_k8s_vault_base は Vault 分岐を SA 名の比較で決めない" \
  "SA 名比較 無し" \
  "$(ci_vault_sa_comparison_report)"

# MR の plan（.gcp_terraform_k8s_base）は Vault に認証しない。その状態で
# vault_kubernetes_auth_backend_config が state にあると provider が版を取れず panic するため、
# TF_VAR_vault_version_override で版を渡している（README「認証しない plan と provider の panic」）。
# 渡す値が実際に動いている Vault とずれると、plan だけが別の版として feature gate を判断し、
# 実サーバーから版を取る apply と結果が食い違う。そこで CI は値を直書きせず tfvars の
# allowed_images から実行時に導出している。この検査は次の4点を見る。
#   1. 導出が plan 対象の root（GCP_TF_ROOT_K8S）の tfvars から行われていること
#   2. その導出が実 tfvars に対して実際に値を取れること（陽性対照。書式が変われば空になる）
#   3. 認証する側（.gcp_terraform_k8s_vault_base）が外から渡された値を実行時に弾くこと
#   4. providers.tf が provider に渡していること（CI だけ直しても panic は戻る）
ci_vault_version_override_report() {
  local lean_block vault_block extractor derived
  lean_block="$(ci_top_level_block '.gcp_terraform_k8s_base:')"
  vault_block="$(ci_top_level_block '.gcp_terraform_k8s_vault_base:')"
  [[ -z "$lean_block" ]] && { echo "抽出できない（.gcp_terraform_k8s_base: が見つからない）"; return 0; }
  [[ -z "$vault_block" ]] && { echo "抽出できない（.gcp_terraform_k8s_vault_base: が見つからない）"; return 0; }

  # 直書き（variables: のリテラル）に戻すと tfvars と二重管理になる。
  grep -qE '^ *TF_VAR_vault_version_override:' <<<"$lean_block" && {
    echo "値を直書きしている（tfvars と二重管理になる）"
    return 0
  }
  # shellcheck disable=SC2016  # grep -F の literal パターン。展開させる意図はない
  extractor="$(grep -F 'VAULT_SERVER_VERSION="$(sed' <<<"$lean_block" | head -1)"
  [[ -z "$extractor" ]] && { echo "版を導出していない（認証しない plan が panic する）"; return 0; }
  # shellcheck disable=SC2016  # grep -F の literal パターン。展開させる意図はない
  grep -qF '${GCP_TF_ROOT_K8S}/terraform.tfvars' <<<"$extractor" || {
    echo "導出元が plan 対象の root（GCP_TF_ROOT_K8S）の tfvars ではない"
    return 0
  }
  grep -qF 'export TF_VAR_vault_version_override=' <<<"$lean_block" || {
    echo "導出した版を TF_VAR_vault_version_override に export していない"
    return 0
  }

  # 陽性対照。CI が使うのと同じ sed を実 tfvars に当てて、値が取れることまで見る
  # （tfvars 側の書式が変わると CI は空で exit 1 するが、それを事前にここで落とす）。
  derived="$(sed -n 's|^ *"hashicorp/vault:\([0-9][0-9.]*\)\(@sha256:[0-9a-f]\{64\}\)\{0,1\}",*$|\1|p' "${K8S_DIR}/terraform.tfvars" | sort -u)"
  [[ -z "$derived" ]] && { echo "tfvars の allowed_images から hashicorp/vault のタグを取れない"; return 0; }
  [[ "$(grep -c . <<<"$derived")" != 1 ]] && { echo "tfvars の allowed_images に hashicorp/vault のタグが複数ある（$(tr '\n' ' ' <<<"$derived")）"; return 0; }

  # 認証する側に固定値が入ると、Vault を上げたときに嘘が黙って残る。ファイルに書いていなくても
  # 外（CI 変数・パイプライン変数）から入るため、実行時ガードがあることを見る。
  grep -qE '^ *TF_VAR_vault_version_override:' <<<"$vault_block" && {
    echo "Vault に認証するテンプレートが固定値を宣言している"
    return 0
  }
  # shellcheck disable=SC2016  # grep -F の literal パターン。展開させる意図はない
  grep -qF 'if [ -n "${TF_VAR_vault_version_override:-}" ]; then' <<<"$vault_block" || {
    echo "Vault に認証するテンプレートに、外から渡された版を弾く実行時ガードが無い"
    return 0
  }

  # CI が TF_VAR を渡していても、provider 側が受けていなければ panic は戻る。
  grep -qE '^ *vault_version_override *= *var\.vault_version_override' "${K8S_DIR}/providers.tf" || {
    echo "providers.tf が vault_version_override を provider に渡していない"
    return 0
  }
  echo "tfvars から導出 / 認証する側は実行時に拒否 / providers.tf が渡している"
}

expect_eq "認証しない plan の vault_version_override は tfvars 由来で、認証する側には入らない" \
  "tfvars から導出 / 認証する側は実行時に拒否 / providers.tf が渡している" \
  "$(ci_vault_version_override_report)"
# Vault へ到達する2ジョブだけが auth_login_gcp に jwt を渡す。vault provider の
# credentials は GOOGLE_APPLICATION_CREDENTIALS を DefaultFunc で読み、jwt と
# ConflictsWith の関係にある（4.8.0 internal/provider/auth_gcp.go）。ADC をこの env で
# 置いたままだと plan が「conflicts with auth_login_gcp.0.jwt」で落ちる（あるジョブ）。
# したがってこのテンプレートだけ env を空にし、同じファイルを GOOGLE_CREDENTIALS で
# google provider に渡す。空にし忘れれば plan が落ち、渡し先がずれれば google provider が
# 資格情報を失う。どちらも「2つの env の値」でしか見分けられないので直接見る。
ci_vault_adc_env_report() {
  local base_block vault_block adc_file gac gc
  base_block="$(ci_top_level_block '.gcp_terraform_base:')"
  vault_block="$(ci_top_level_block '.gcp_terraform_k8s_vault_base:')"
  [[ -z "$base_block" ]] && { echo "抽出できない（.gcp_terraform_base: が見つからない）"; return 0; }
  [[ -z "$vault_block" ]] && { echo "抽出できない（.gcp_terraform_k8s_vault_base: が見つからない）"; return 0; }

  # 真実源は base が実際に書き出すファイル。変数の宣言だけを見ると、宣言と heredoc が
  # ずれたときに「宣言どうしは一致しているが実体が無い」を合格にしてしまう。
  adc_file="$(sed -nE 's/^      cat > ([^[:space:]]+) <<[[:space:]]?EOF$/\1/p' <<<"$base_block" | head -1)"
  [[ -z "$adc_file" ]] && { echo "抽出できない（base が external_account JSON を書く heredoc が無い）"; return 0; }

  gac="$(sed -nE 's/^    GOOGLE_APPLICATION_CREDENTIALS:[[:space:]]*(.*)$/\1/p' <<<"$vault_block" | head -1)"
  gc="$(sed -nE 's/^    GOOGLE_CREDENTIALS:[[:space:]]*(.*)$/\1/p' <<<"$vault_block" | head -1)"
  case "$gac" in
    '""'|"''") ;;
    "")  echo "GOOGLE_APPLICATION_CREDENTIALS の上書きが無い（base の ADC がそのまま効く）"; return 0 ;;
    *)   echo "GOOGLE_APPLICATION_CREDENTIALS が空でない（${gac}）"; return 0 ;;
  esac
  [[ "${gc//\"/}" == "$adc_file" ]] || {
    echo "GOOGLE_CREDENTIALS が base の書き出し先と違う（宣言=${gc:-無し} / 実体=${adc_file}）"
    return 0
  }
  # env を空にした以上、gcloud も GOOGLE_APPLICATION_CREDENTIALS からは読めない。
  # gcloud を呼ぶのは共有断片（gke_get_credentials）なので、そちらを見る。
  local snippet kubectl_block kgc
  snippet="$(ci_gcp_shared_snippet gke_get_credentials)"
  [[ -z "$snippet" ]] && { echo "抽出できない（.gcp_shared の gke_get_credentials が見つからない）"; return 0; }
  # shellcheck disable=SC2016  # grep -F の literal パターン。展開させる意図はない
  grep -qF -- '--cred-file="${GOOGLE_CREDENTIALS}"' <<<"$snippet" || {
    echo "gcloud auth login が GOOGLE_CREDENTIALS 以外からファイルを取っている"
    return 0
  }
  # 同じ断片を使う .gcp_kubectl_base も GOOGLE_CREDENTIALS を宣言していること。
  kubectl_block="$(ci_top_level_block '.gcp_kubectl_base:')"
  [[ -z "$kubectl_block" ]] && { echo "抽出できない（.gcp_kubectl_base: が見つからない）"; return 0; }
  kgc="$(sed -nE 's/^    GOOGLE_CREDENTIALS:[[:space:]]*(.*)$/\1/p' <<<"$kubectl_block" | head -1)"
  [[ "${kgc//\"/}" == "$adc_file" ]] || {
    echo ".gcp_kubectl_base の GOOGLE_CREDENTIALS が base の書き出し先と違う（宣言=${kgc:-無し} / 実体=${adc_file}）"
    return 0
  }
  echo "GOOGLE_APPLICATION_CREDENTIALS は空 / GOOGLE_CREDENTIALS と gcloud は base の書き出し先"
}

expect_eq "Vault へ到達する2ジョブは ADC を GOOGLE_APPLICATION_CREDENTIALS で渡さない" \
  "GOOGLE_APPLICATION_CREDENTIALS は空 / GOOGLE_CREDENTIALS と gcloud は base の書き出し先" \
  "$(ci_vault_adc_env_report)"

# /v1/sys/health は未初期化で 501、sealed で 503 を返すので、終了コードだけで見ると
# 「port-forward は張れたが Vault は使えない」を ready と誤判定する（svc/vault は
# publishNotReadyAddresses: true）。curl -s は HTTP が何であれ 0、wget は 2xx 以外を全部非 0 に
# 丸めるので、どちらの道具でも終了コードからは判定できない。
#
# .gcp_terraform_k8s_vault_base に限定せずファイル全体で見る。同じ readiness ループが
# .terraform_base（AWS staging）にもある。**受け入れるコードは2つで意図的に別**
# （下の ci_vault_readiness_codes_report）だが、「終了コードではなくステータスを取り出す」
# という骨格は両方に必要なので、この検査はファイル全体で見る。
# 道具は image で違う（AWS は alpine 同梱の busybox wget、GCP は cloud-sdk 同梱の curl）。
# curl は %{http_code}、wget は -S の応答行を 2>&1 でパイプに流して取る形だけを受け、
# -q（-S の出力を消す）は拒否する。-S の応答行は stderr に出るため、2>&1 が無いとコードが常に空になる。
# どちらの道具でもない行も拒否する（取り出し方を検査できない形を黙って通さない）。
ci_vault_readiness_report() {
  local probes line bad=""
  probes="$(grep -nF 'localhost:8200/v1/sys/health' "$CI_FILE" || true)"
  [[ -z "$probes" ]] && { echo "抽出できない（/v1/sys/health を叩く行が無い）"; return 0; }
  while IFS= read -r line; do
    case "$line" in
      *curl\ *) [[ "$line" == *'%{http_code}'* ]] || bad+="${line}"$'\n' ;;
      *wget\ *)
        if [[ "$line" != *' -S '* || "$line" == *' -q '* || "$line" != *'2>&1 |'* || "$line" != *'HTTP/'* ]]; then
          bad+="${line}"$'\n'
        fi ;;
      *) bad+="${line}"$'\n' ;;
    esac
  done <<<"$probes"
  [[ -n "$bad" ]] && { printf '終了コードだけで ready を判定している:\n%s' "$bad"; return 0; }
  printf '全 %s 箇所で HTTP ステータス判定' "$(grep -c . <<<"$probes")"
}

expect_eq "Vault の readiness は終了コードではなく HTTP ステータスで判定する（全箇所）" \
  "全 1 箇所で HTTP ステータス判定" \
  "$(ci_vault_readiness_report)"



# Terraform のバージョンが default.image のタグと .gcp_terraform_k8s_vault_base の curl 導入で
# 二重管理になっている。片方だけ上げると GCP の k8s ジョブだけ別バージョンの Terraform が
# 同じ state を触る（state のバージョン巻き上げは戻せない）。
ci_terraform_version_agreement() {
  local var img
  var="$(sed -nE 's/^  TERRAFORM_VERSION: "([^"]+)"$/\1/p' "$CI_FILE" | head -1)"
  img="$(sed -nE 's#^    name: hashicorp/terraform:([^@]+)(@sha256:[0-9a-f]{64})?$#\1#p' "$CI_FILE" | head -1)"
  if [[ -z "$var" || -z "$img" ]]; then
    echo "抽出できない（TERRAFORM_VERSION='${var}' / default.image のタグ='${img}'）"
    return 0
  fi
  [[ "$var" == "$img" ]] || { echo "不一致（TERRAFORM_VERSION=${var} / default.image=${img}）"; return 0; }
  echo "一致"
}

expect_eq "TERRAFORM_VERSION と default.image のタグが同じバージョンを指す" \
  "一致" \
  "$(ci_terraform_version_agreement)"

# クラスタ名の真実源は modules/gcp/kubernetes-cluster。CI 側は規約の写しなので、
# 命名を変えたときに CI だけ取り残されると get-credentials の NotFound で落ちる。
CLUSTER_MODULE_MAIN="${ROOT}/terraform/modules/gcp/kubernetes-cluster/main.tf"

gke_cluster_name_from_module() {
  local prefixes_line loopvar template suffix
  # 以前の作業で name_prefix は直書きの文字列から name_prefixes[var.environment] という
  # マップ引きに変わった（環境ごとの GSA 別名上書きのため）。真実源は
  # name_prefixes の for 式なので、そちらからループ変数とテンプレートを抜く。
  prefixes_line="$(grep -E '^  name_prefixes +=' "$CLUSTER_MODULE_MAIN" | head -1)"
  loopvar="$(sed -nE 's/.*for ([a-zA-Z_][a-zA-Z0-9_]*) in .*/\1/p' <<<"$prefixes_line")"
  template="$(sed -nE 's/.*=> "(.*)" *\}[[:space:]]*$/\1/p' <<<"$prefixes_line")"
  suffix="$(sed -nE 's/^  name +=[[:space:]]*"\$\{local\.name_prefix\}(.*)"$/\1/p' "$CLUSTER_MODULE_MAIN" | head -1)"
  if [[ -z "$loopvar" || -z "$template" || -z "$suffix" ]]; then
    echo "抽出できない（loopvar='${loopvar}' / template='${template}' / cluster 名の接尾辞='${suffix}'）"
    return 0
  fi
  # ループ変数（env）を var.environment に読み替えてから、環境名の参照だけ CI の変数名に
  # 読み替える（値の軸は同じ）。${...} は置換対象のリテラルなので展開しない。
  # shellcheck disable=SC2016
  local loop_ref='${'"$loopvar"'}' tf_env_ref='${var.environment}'
  local prefix="${template//$loop_ref/$tf_env_ref}"
  # shellcheck disable=SC2016
  local ci_env_ref='${GCP_ENVIRONMENT}'
  printf '%s%s' "${prefix//$tf_env_ref/$ci_env_ref}" "$suffix"
}

ci_gke_cluster_name_literal() {
  local name
  name="$(sed -nE 's/^.*get-credentials "([^"]+)".*$/\1/p' "$CI_FILE" | head -1)"
  [[ -z "$name" ]] && { echo "抽出できない（get-credentials の行が無い）"; return 0; }
  printf '%s' "$name"
}

expect_eq "CI のクラスタ名リテラルが modules/gcp/kubernetes-cluster の命名と一致する" \
  "$(gke_cluster_name_from_module)" \
  "$(ci_gke_cluster_name_literal)"

# project_id / region を infra root から読むと、k8s root の tfvars と食い違ったとき
# 別プロジェクトへ apply する経路が開く。読み取り元が k8s root であることを見る。
ci_gcp_tfvars_root_report() {
  local block roots
  # 読むのは共有断片（gke_get_credentials）。参照していることは別の検査で見る。
  block="$(ci_gcp_shared_snippet gke_get_credentials)"
  [[ -z "$block" ]] && { echo "抽出できない（.gcp_shared の gke_get_credentials が見つからない）"; return 0; }
  roots="$(grep -oE '\$\{GCP_TF_ROOT(_K8S)?\}/terraform\.tfvars' <<<"$block" | sort -u)"
  [[ -z "$roots" ]] && { echo "抽出できない（project_id / region の tfvars 参照が無い）"; return 0; }
  printf '%s\n' "$roots"
}

# shellcheck disable=SC2016  # 期待値は展開前のリテラル
expect_eq "project_id / region は apply 対象の k8s root（GCP_TF_ROOT_K8S）から読む" \
  '${GCP_TF_ROOT_K8S}/terraform.tfvars' \
  "$(ci_gcp_tfvars_root_report)"

# CI の読み取り元を直しても、2枚の tfvars 自体が今後ずれない保証にはならない。一致を直接見る。
gcp_tfvars_project_region_agreement() {
  local infra_tfvars="${INFRA_DIR}/terraform.tfvars" k8s_tfvars="${K8S_DIR}/terraform.tfvars"
  local infra_project infra_region k8s_project k8s_region
  infra_project="$(sed -n 's/^ *project_id *= *"\([a-z0-9-]*\)".*/\1/p' "$infra_tfvars" | head -1)"
  infra_region="$(sed -n 's/^ *region *= *"\([a-z0-9-]*\)".*/\1/p' "$infra_tfvars" | head -1)"
  k8s_project="$(sed -n 's/^ *project_id *= *"\([a-z0-9-]*\)".*/\1/p' "$k8s_tfvars" | head -1)"
  k8s_region="$(sed -n 's/^ *region *= *"\([a-z0-9-]*\)".*/\1/p' "$k8s_tfvars" | head -1)"
  if [[ -z "$infra_project" || -z "$infra_region" || -z "$k8s_project" || -z "$k8s_region" ]]; then
    echo "抽出できない（infra: project_id=${infra_project:-無し} region=${infra_region:-無し} / k8s: project_id=${k8s_project:-無し} region=${k8s_region:-無し}）"
    return 0
  fi
  if [[ "$infra_project" == "$k8s_project" && "$infra_region" == "$k8s_region" ]]; then
    echo "一致（${infra_project} / ${infra_region}）"
  else
    echo "不一致（infra: ${infra_project}/${infra_region} / k8s: ${k8s_project}/${k8s_region}）"
  fi
}

expect_eq "infra と k8s の terraform.tfvars が同じ project_id / region を指す" \
  "一致（my-infra-test / asia-northeast1）" \
  "$(gcp_tfvars_project_region_agreement)"

# kubectl port-forward の分岐と、それを許す RBAC Role は別ファイルにあり対応関係の
# 検査が無かった（Role を消しても terraform validate は通る）。
CI_PLAN_RBAC_TF="${K8S_DIR}/ci-plan-rbac.tf"

ci_portforward_rbac_agreement() {
  local ci_count tf_block tf_count
  ci_count="$(grep -cF 'kubectl port-forward svc/vault' "$CI_FILE" || true)"
  tf_block="$(sed -n '/resource "kubernetes_role" "ci_plan_refresh_vault_portforward"/,/^}/p' "$CI_PLAN_RBAC_TF")"
  if [[ -z "$tf_block" ]]; then
    echo "抽出できない（ci_plan_refresh_vault_portforward の Role が見つからない）"
    return 0
  fi
  tf_count="$(grep -cF 'pods/portforward' <<<"$tf_block" || true)"
  printf 'CI の kubectl port-forward:%s件 / RBAC の pods/portforward Role:%s件' "$ci_count" "$tf_count"
}

expect_eq "kubectl port-forward を張る分岐がある限り pods/portforward の RBAC Role がある" \
  "CI の kubectl port-forward:1件 / RBAC の pods/portforward Role:1件" \
  "$(ci_portforward_rbac_agreement)"
# Vault の role 名は Terraform（vault_gcp_auth_backend_role.*.role）とこのスクリプト
# （aud = https://vault/<role> の導出元）の2箇所に独立に書かれている。aud は role 名の
# 後方一致で検証されるため、片方だけ改名すると login だけが実行時に落ちる。上の JWT の
# 検査はスクリプト側の値を固定しているだけで Terraform 側の改名は見えないので、両者を
# 直接突き合わせる（SA 名を assert_ci_sa_identity_matches で照合しているのと同じ形）。
# vault_gcp_auth_backend_role.* は modules/vault から modules/gcp/vault-auth に切り出した。
VAULT_MODULE_TF="${ROOT}/terraform/modules/gcp/vault-auth/main.tf"

vault_role_sync_report() {
  local resource="$1" mode="$2" tf_role sh_role
  # shellcheck disable=SC2016  # 比較するのは展開前のリテラルそのもの
  local tf_env_ref='${var.environment}' sh_env_ref='${GCP_ENVIRONMENT}'
  tf_role="$(sed -n "/^resource \"vault_gcp_auth_backend_role\" \"${resource}\"/,/^}/p" "$VAULT_MODULE_TF" \
    | sed -n 's/^[[:space:]]*role[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p')"
  # 抽出0件を空文字で返すと「書式が変わって取れなかった」と「一致した」が区別できない。
  [[ -n "$tf_role" ]] || { echo "terraform 側の role を抽出できません（${resource}）"; return 0; }
  sh_role="$(sed -n "s/^[[:space:]]*${mode}).*VAULT_ROLE=\"\([^\"]*\)\".*/\1/p" "$VAULT_JWT_SUT")"
  [[ -n "$sh_role" ]] || { echo "vault-login-jwt.sh 側の VAULT_ROLE を抽出できません（${mode}）"; return 0; }
  # 環境名の参照だけ流儀が違う（Terraform は var.environment / シェルは GCP_ENVIRONMENT）。
  tf_role="${tf_role//"$tf_env_ref"/$sh_env_ref}"
  if [[ "$tf_role" == "$sh_role" ]]; then echo "一致（${sh_role}）"; else echo "不一致 tf=${tf_role} sh=${sh_role}"; fi
}

# shellcheck disable=SC2016  # 期待値は展開前のリテラル
expect_eq "plan_refresh の Vault role 名が modules/gcp/vault-auth と vault-login-jwt.sh で一致する" \
  '一致（gitlab-ci-plan-${GCP_ENVIRONMENT}）' \
  "$(vault_role_sync_report gitlab_ci_plan plan_refresh)"

# shellcheck disable=SC2016  # 同上
expect_eq "apply の Vault role 名が modules/gcp/vault-auth と vault-login-jwt.sh で一致する" \
  '一致（gitlab-ci-${GCP_ENVIRONMENT}）' \
  "$(vault_role_sync_report gitlab_ci apply)"

echo "=== 24. bound_service_accounts が infra 層 output 由来であること ==="

# k8s root に SA メールを書き写すと、infra 側を改名しても plan も validate も通ったまま
# Vault の login だけが実行時に落ちる。直書きは値が正しいうちは動作が output 経由と
# 同じで、実行しても気づけないため静的に禁止する。
#
# 「直書きが無いこと」だけでは、ファイルが移動・改名されて 0 ヒットになった状態も
# 合格になる。読んでいる output の本数を同じ報告に載せて、3 本を下回ったら落とす。
k8s_sa_source_report() {
  local f="${K8S_DIR}/main.tf" reads literals
  reads="$(grep -cE 'data\.terraform_remote_state\.infra\.outputs\.(ci_plan_refresh_sa_email|ci_apply_sa_email|bastion_service_account_email)' "$f")"
  # 文字列リテラルの形だけを見る。postcondition が持つ SA メールの検証用正規表現
  # （"^[a-z0-9-]+@...）は先頭が ^ なので当たらない。
  literals="$(grep -oE '"[a-z0-9-]+@[^"]*\.iam\.gserviceaccount\.com"' "$f" | sort -u | tr '\n' ' ')"
  printf 'outputs=%s literals=%s\n' "$reads" "${literals:-無し}"
}

expect_eq "k8s root の bound_service_accounts は infra output 由来（SA メールを直書きしない）" \
  "outputs=3 literals=無し" \
  "$(k8s_sa_source_report)"

echo
echo "=== 25. put-vault-secrets の踏み台解決と冪等性 ==="

# 踏み台のゾーンは tfvars に書かれていない（modules/gcp/network の bastion_zone が
# 未設定で coalesce の既定 "<region>-a" になる）ため、実 GCP の状態から都度引く。
# 0 件・複数件はどちらも「読めなかった」であって「存在しない」ではなく、空のまま
# 案内へ進むと人間が gcloud のエラーで初めて気づく。
write_gcloud_stub '  "compute instances list") echo "asia-northeast1-a"; exit 0 ;;'
check "踏み台が1件なら案内に実ゾーンが入る" 0 "--zone=asia-northeast1-a" \
  run_sut -- put-vault-secrets --dry-run

write_gcloud_stub '  "compute instances list") : ; exit 0 ;;'
check "踏み台が0件なら進まない" nonzero "が 0 件です" \
  run_sut -- put-vault-secrets --dry-run

write_gcloud_stub '  "compute instances list") printf "asia-northeast1-a\nasia-northeast1-b\n"; exit 0 ;;'
check "踏み台が複数件なら進まない" nonzero "が 2 件です" \
  run_sut -- put-vault-secrets --dry-run

write_gcloud_stub '  "compute instances list") echo "boom" >&2; exit 1 ;;'
check "一覧取得コマンド自体が失敗したら進まない" nonzero "一覧取得に失敗しました" \
  run_sut -- put-vault-secrets --dry-run

write_gcloud_stub '  "compute instances list") echo "asia-northeast1-a"; exit 0 ;;'
check "--dry-run は人間の作業を待たない" 0 "人間の作業を待たずに進む" \
  run_sut -- put-vault-secrets --dry-run
check "4系統のうち kong の登録コマンドを案内する" 0 "secret/test/kong" \
  run_sut -- put-vault-secrets --dry-run
check "scalardb 系のキーを案内する" 0 "license_check_cert_pem" \
  run_sut -- put-vault-secrets --dry-run
check "scalardb は db_type=postgresql-gcp のため truststore_pass を登録しない（mysql 専用）" 0 "!truststore_pass=" \
  run_sut -- put-vault-secrets --dry-run
check "keycloak 系のキーを案内する" 0 "secret/test/keycloak" \
  run_sut -- put-vault-secrets --dry-run
check "gitlab-observability のキーを案内する" 0 "secret/test/gitlab-observability" \
  run_sut -- put-vault-secrets --dry-run
check "kubecost の Slack webhook を案内する" 0 "secret/test/kubecost" \
  run_sut -- put-vault-secrets --dry-run
check "kong-oidc-kubecost の client_id / client_secret を案内する" 0 "secret/test/kong-oidc-kubecost" \
  run_sut -- put-vault-secrets --dry-run
check "kong-oidc-kubecost の client_id は realm の部品の clientId と同じ値で案内する" 0 "KUBECOST_OIDC_CLIENT_ID=kong-kubecost" \
  run_sut -- put-vault-secrets --dry-run
check "kong-oidc-kubecost の確認は client_id の値まで表示する（keycloak-config-cli は読まず apply で気づけない）" 0 "client_id=.*d\.get\(.client_id" \
  run_sut -- put-vault-secrets --dry-run
check "kong-oidc-kubecost のローテーションでは auth ns の ExternalSecret を同期し直す" 0 "externalsecret keycloak-config-cli-kong-kubecost force-sync=" \
  run_sut -- put-vault-secrets --dry-run
check "kong-oidc-kubecost のローテーションでは keycloak-config-cli の Job を消して作り直させる" 0 "grep keycloak-config-cli- \| xargs -r kubectl -n auth delete" \
  run_sut -- put-vault-secrets --dry-run
check "URL-safe パスワードの注意を出す" 0 "URL-safe" \
  run_sut -- put-vault-secrets --dry-run
check "登録後の確認コマンド（vault kv list）を出す" 0 "vault kv list secret/test" \
  run_sut -- put-vault-secrets --dry-run

# key=値 を vault kv put の引数に載せると、展開後の値が実行中の /proc/*/cmdline に出て
# 踏み台の他ユーザーから ps で読める。値は kv_json で JSON にして stdin で渡す。
check "vault kv put に key=値 を引数で渡さない（ps で見える）" 0 "!vault kv put secret/[^ ]+ +[a-z_]+=" \
  run_sut -- put-vault-secrets --dry-run

# GCE の debian-12 には gcloud が署名付き apt で入っている。版も checksum も固定できない
# curl | bash で2つ目の SDK を入れない。
check "gcloud SDK を curl | bash で入れない" 0 '!sdk\.cloud\.google\.com' \
  run_sut -- put-vault-secrets --dry-run

# 案内が定義させる kv_json を実際に動かす。案内の文字列を読んで検査するだけだと、
# 「未設定・空の変数でも {} や空文字を登録してしまう」退化を見られない。
# 案内の本文は踏み台が1件あるスタブの間に1回だけ取り、27 節の照合でも使い回す。
PUT_VAULT_OUT="$(run_sut -- put-vault-secrets --dry-run 2>&1)"
KV_JSON_DEF="$(sed -nE 's/^[[:space:]]*(kv_json\(\) \{.*\})$/\1/p' <<<"$PUT_VAULT_OUT" | head -1)"

#   run_kv_json <環境変数の割り当て...> -- <kv_json の引数...>
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_kv_json() {
  local -a envs=()
  while (( $# )) && [[ "$1" != "--" ]]; do envs+=("$1"); shift; done
  shift
  [[ -n "$KV_JSON_DEF" ]] || { echo "kv_json の定義を案内から抽出できません"; return 99; }
  env -i PATH="$PATH_WITH_STUBS" ${envs[@]+"${envs[@]}"} \
    bash -c "${KV_JSON_DEF}"$'\n''kv_json "$@"' _ "$@"
}

expect_eq "kv_json は key=環境変数名 の値から JSON を作る（引用符も壊さない）" \
  '{"a": "x\"y", "b": "2"}' \
  "$(run_kv_json 'A=x"y' B=2 -- a=A b=B 2>&1)"
check "kv_json は未設定の環境変数があれば失敗する" nonzero "unset or empty env: B" \
  run_kv_json A=1 -- a=A b=B
check "kv_json は空の値があれば失敗する" nonzero "unset or empty env: B" \
  run_kv_json A=1 B= -- a=A b=B
check "kv_json は引数が無ければ失敗する（空の secret を書かない）" nonzero "no key=ENV given" \
  run_kv_json --

# vault kv list の照合は名前単位の完全一致。部分一致だと scalardb-analytics だけで
# scalardb が在ることになる。
kv_list_missing_report() {
  local out rc=0
  out="$(run_drv -- put-vault-secrets vault_kv_list_missing "$1" 2>&1)" || rc=$?
  (( rc == 0 )) || { printf 'rc=%d: %s\n' "$rc" "$out"; return 0; }
  if [[ -z "$out" ]]; then echo "不足なし"; else printf '不足: %s\n' "$(paste -sd' ' - <<<"$out")"; fi
}

expect_eq "vault kv list の表形式出力に7系統が揃えば不足なし" \
  "不足なし" \
  "$(kv_list_missing_report "$(printf 'Keys\n----\ngitlab-observability\nkeycloak\nkong\nkong-oidc-kubecost\nkubecost\nscalardb\nscalardb-analytics\n')")"
expect_eq "vault kv list の JSON を1行に貼っても不足なし" \
  "不足なし" \
  "$(kv_list_missing_report '["gitlab-observability/","keycloak/","kong/","kong-oidc-kubecost/","kubecost/","scalardb/","scalardb-analytics/"]')"
expect_eq "scalardb-analytics だけでは scalardb が在ることにならない" \
  "不足: scalardb" \
  "$(kv_list_missing_report 'kong keycloak gitlab-observability kubecost kong-oidc-kubecost scalardb-analytics')"
expect_eq "kong と kubecost があっても kong-oidc-kubecost は在ることにならない（名前単位の完全一致）" \
  "不足: kong-oidc-kubecost" \
  "$(kv_list_missing_report 'kong scalardb keycloak gitlab-observability kubecost scalardb-analytics')"
expect_eq "scalardb が在っても scalardb-analytics は在ることにならない（名前単位の完全一致）" \
  "不足: scalardb-analytics" \
  "$(kv_list_missing_report 'kong scalardb keycloak gitlab-observability kubecost kong-oidc-kubecost')"
expect_eq "空の貼り付けは全系統が不足" \
  "不足: kong scalardb keycloak gitlab-observability kubecost kong-oidc-kubecost scalardb-analytics" \
  "$(kv_list_missing_report '')"

echo
echo "=== 25a. put-vault-secrets の前提確認（k8s 層の Vault apply 済み） ==="

# apply-kong と違い、Vault への port-forward は踏み台の中でしか意味を持たないため
# kubectl では確認できない。terraform state list で module.kubernetes_vault の
# helm_release の有無だけを見る（Vault の init/unseal 状態までは見ない）。
cat > "${TMPWORK}/state-vault-applied.txt" <<'STATE'
module.kubernetes_kyverno.helm_release.this[0]
module.kubernetes_vault.kubernetes_namespace.this[0]
module.kubernetes_vault.helm_release.this[0]
STATE
check "Vault Helm release が state にあれば真" 0 '^TRUE$' \
  run_drv GCP_STUB_STATE_LIST="${TMPWORK}/state-vault-applied.txt" \
  -- put-vault-secrets verdict vault_release_applied

cat > "${TMPWORK}/state-vault-missing.txt" <<'STATE'
module.kubernetes_kyverno.helm_release.this[0]
STATE
check "Vault Helm release が state に無ければ偽" 0 '^FALSE$' \
  run_drv GCP_STUB_STATE_LIST="${TMPWORK}/state-vault-missing.txt" \
  -- put-vault-secrets verdict vault_release_applied

# 「読めなかった」を「apply 未了」と言い切らない。init 失敗・state list 失敗・本当の
# 未 apply は原因も次にやることも別なので、文言で区別する（実機では PAT 切れが
# 「k8s 層の apply が先に必要です」に化けていた）。
check "state list が失敗したら apply 未了とは言わない" nonzero \
  "state list（.*）の取得に失敗しました" \
  run_drv -- put-vault-secrets verdict vault_release_applied
check "state list の失敗を apply 未了の文言にすり替えない" nonzero '!apply が先に必要です' \
  run_drv -- put-vault-secrets verdict vault_release_applied

check "terraform init が失敗したら apply 未了とは言わない" nonzero \
  "terraform init（.*）に失敗しました" \
  run_drv GCP_STUB_INIT_RC=1 GCP_STUB_STATE_LIST="${TMPWORK}/state-vault-applied.txt" \
  -- put-vault-secrets verdict vault_release_applied
check "init 失敗を apply 未了の文言にすり替えない" nonzero '!apply が先に必要です' \
  run_drv GCP_STUB_INIT_RC=1 GCP_STUB_STATE_LIST="${TMPWORK}/state-vault-applied.txt" \
  -- put-vault-secrets verdict vault_release_applied

check "--dry-run は前提確認をクラスターに問い合わせず飛ばす" 0 \
  "前提確認（Vault Helm release の apply 済み）を飛ばす" \
  run_sut -- put-vault-secrets --dry-run
check "put-vault-secrets --dry-run で前提を確認したと言わない" 0 '!前提を確認しました' \
  run_sut -- put-vault-secrets --dry-run

# 前提未成立（state に無い）のまま進むと、踏み台に入ってから port-forward が
# 「services "vault" not found」で初めて気づくことになる。ここで止める。
check "前提未成立なら pause_for_human へ進まない" nonzero "k8s 層の apply が先に必要です" \
  run_sut GCP_STUB_STATE_LIST="${TMPWORK}/state-vault-missing.txt" -- put-vault-secrets

# preflight を通さない単独ステップ実行が想定ユースケースなので、PAT の有無は
# この step 自身が見る（verify-runner と同型）。無いまま state を読みに行くと
# 401 になり、上の「apply が先に必要です」に化ける。
check "PAT 未設定なら環境変数の不足として止まる" nonzero "TF_HTTP_PASSWORD" \
  run_sut TF_HTTP_PASSWORD= -- put-vault-secrets
check "PAT 未設定を apply 未了とは言わない" nonzero '!apply が先に必要です' \
  run_sut TF_HTTP_PASSWORD= -- put-vault-secrets

# create-db-roles も cloudsql_psc_endpoint で同じように state を読む。片方だけ
# 塞ぐと、同じ経路の同じ失敗が別のステップに残る。
check "create-db-roles も PAT 未設定なら環境変数の不足として止まる" nonzero "TF_HTTP_PASSWORD" \
  run_sut TF_HTTP_PASSWORD= -- create-db-roles

echo
echo "=== 25b. put-kubecost-alerts の前提確認と案内 ==="

cat > "${TMPWORK}/state-kubecost-applied.txt" <<'STATE'
module.kubernetes_kyverno.helm_release.this[0]
module.kubecost.kubernetes_namespace.this[0]
module.kubecost.helm_release.this[0]
STATE
check "kubecost Helm release が state にあれば真" 0 '^TRUE$' \
  run_drv GCP_STUB_STATE_LIST="${TMPWORK}/state-kubecost-applied.txt" \
  -- put-kubecost-alerts verdict kubecost_release_applied
check "kubecost Helm release が state に無ければ偽" 0 '^FALSE$' \
  run_drv GCP_STUB_STATE_LIST="${TMPWORK}/state-vault-applied.txt" \
  -- put-kubecost-alerts verdict kubecost_release_applied

check "state list が失敗したら apply 未了とは言わない（kubecost）" nonzero \
  "state list（.*）の取得に失敗しました" \
  run_drv -- put-kubecost-alerts verdict kubecost_release_applied
check "terraform init が失敗したら apply 未了とは言わない（kubecost）" nonzero \
  "terraform init（.*）に失敗しました" \
  run_drv GCP_STUB_INIT_RC=1 GCP_STUB_STATE_LIST="${TMPWORK}/state-kubecost-applied.txt" \
  -- put-kubecost-alerts verdict kubecost_release_applied

check "put-kubecost-alerts: 前提未成立なら pause_for_human へ進まない" nonzero "k8s 層の apply が先に必要です" \
  run_sut GCP_STUB_STATE_LIST="${TMPWORK}/state-vault-applied.txt" -- put-kubecost-alerts
check "put-kubecost-alerts: PAT 未設定なら環境変数の不足として止まる" nonzero "TF_HTTP_PASSWORD" \
  run_sut TF_HTTP_PASSWORD= -- put-kubecost-alerts
check "put-kubecost-alerts --dry-run は人間の作業を待たない" 0 "人間の作業を待たずに進む" \
  run_sut -- put-kubecost-alerts --dry-run

PUT_KUBECOST_OUT="$(run_sut -- put-kubecost-alerts --dry-run 2>&1)"

# aggregator は alert-configs 固定名しか読まない。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
show_put_kubecost_out() { printf '%s\n' "$PUT_KUBECOST_OUT"; }
check "ConfigMap 名は aggregator が読む alert-configs 固定" 0 "kubectl create configmap alert-configs -n kubecost" \
  show_put_kubecost_out
check "alertConfigmapName を案内しない" 0 '!alertConfigmapName' \
  show_put_kubecost_out
check "webhook の実値を案内に書かない（Vault から読む）" 0 '!hooks\.slack\.com' \
  show_put_kubecost_out
check "webhook は Vault の secret/test/kubecost から読む" 0 "vault kv get -field=slack_webhook_url secret/test/kubecost" \
  show_put_kubecost_out
# --from-literal だと踏み台の他ユーザーが ps で webhook を読める。
# shellcheck disable=SC2016  # $ALERTS_JSON は案内文のリテラル
check "webhook を kubectl の argv に載せない（stdin で渡す）" 0 '--from-file=alerts\.json=/dev/stdin <<<"\$ALERTS_JSON"' \
  show_put_kubecost_out
check "webhook を --from-literal で渡さない" 0 '!--from-literal' \
  show_put_kubecost_out

# 案内の ALERTS_JSON 行を実際に実行する（貼ると壊れる退化を見る）。
ALERTS_JSON_LINE="$(sed -nE 's/^[[:space:]]*(&& )?(ALERTS_JSON=.*\))( \\)?$/\2/p' <<<"$PUT_KUBECOST_OUT" | head -1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_alerts_json() {
  [[ -n "$ALERTS_JSON_LINE" ]] || { echo "ALERTS_JSON の行を案内から抽出できません"; return 99; }
  # shellcheck disable=SC2016  # $ALERTS_JSON は子の bash で展開させる
  env -i PATH="$PATH_WITH_STUBS" WEBHOOK="$1" bash -c "${ALERTS_JSON_LINE}"$'\n''printf "%s\n" "$ALERTS_JSON"' \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["globalSlackWebhookUrl"]); print(" ".join(a["type"] for a in d["alerts"]))'
}
expect_eq "案内の ALERTS_JSON を貼ると WEBHOOK を globalSlackWebhookUrl に入れた JSON になる" \
  "https://example.invalid/hook
health" \
  "$(run_alerts_json 'https://example.invalid/hook' 2>&1)"

# aggregator は起動時に在った ConfigMap しか監視しない。人が alert-configs を作った後に
# スクリプトが再起動し、読んだことをログで確かめる。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
kubecost_restart_calls() {
  local log="${TMPWORK}/kubecost-calls.$$.$RANDOM" count="${TMPWORK}/kubecost-logs.$$.$RANDOM"
  : > "$log"
  run_drv K_CALL_LOG="$log" K_AGG_LOGS_COUNT="$count" AGGREGATOR_READY_TIMEOUT=1 AGGREGATOR_LOG_TIMEOUT=2 AGGREGATOR_POLL_INTERVAL=1 "$@" \
    -- put-kubecost-alerts restart_aggregator_to_load_alerts ctx-fixed >/dev/null 2>&1
  local rc=$?
  # 全呼び出しが引数の context に固定されていること（1 つでも外れたら NOCTX を出す）。
  grep -qv '^--context ctx-fixed ' "$log" && printf 'NOCTX,'
  sed -nE 's/^--context ctx-fixed -n kubecost (get configmap|get pod|delete pod|logs).*/\1/p' "$log" | tr '\n' ','
  echo " rc=${rc}"
  rm -f "$log" "$count"
}
# 待ち時間を潰して失敗経路まで到達させる。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
kubecost_restart() {
  run_drv AGGREGATOR_READY_TIMEOUT=1 AGGREGATOR_LOG_TIMEOUT=2 AGGREGATOR_POLL_INTERVAL=1 "$@" \
    -- put-kubecost-alerts restart_aggregator_to_load_alerts ctx-fixed
}
expect_eq "put-kubecost-alerts: alert-configs を確かめ、旧 Pod の UID を取ってから消し、新しい Pod の Ready を待ってからログを見る" \
  "get configmap,get pod,delete pod,get pod,logs, rc=0" \
  "$(kubecost_restart_calls)"
expect_eq "put-kubecost-alerts: alert-configs が無ければ Pod を消さない" \
  "get configmap, rc=1" \
  "$(kubecost_restart_calls K_ALERTCM=missing)"
expect_eq "put-kubecost-alerts: Ready の後にログが遅れて出ても、再取得して読み込みを確かめる" \
  "get configmap,get pod,delete pod,get pod,logs,logs, rc=0" \
  "$(kubecost_restart_calls K_AGG_LOGS_FOUND_AT=2)"
check "put-kubecost-alerts: context を渡さずに呼んだら止まる" nonzero "context を引数で渡してください" \
  run_drv -- put-kubecost-alerts restart_aggregator_to_load_alerts
check "put-kubecost-alerts: alert-configs が無いときは⑤を案内する" nonzero "alert-configs がありません" \
  kubecost_restart K_ALERTCM=missing
check "put-kubecost-alerts: ConfigMap の取得失敗を「無い」と言わない" nonzero "取得できませんでした.*Unauthorized" \
  kubecost_restart K_ALERTCM=error
check "put-kubecost-alerts: 旧 Pod を取得できなければ消さずに止まる" nonzero "kubecost-aggregator-0）を取得できませんでした" \
  kubecost_restart K_AGG_GET_POD_RC=1
check "put-kubecost-alerts: 旧 Pod の UID が空なら止まる" nonzero "UID が空です" \
  kubecost_restart K_AGG_OLD_UID=
check "put-kubecost-alerts: Pod を削除できなければ止まる" nonzero "Pod を削除できませんでした" \
  kubecost_restart K_AGG_DELETE_RC=1
check "put-kubecost-alerts: 旧 Pod のまま（UID が同じ）なら再起動済みと言わない" nonzero "秒以内に終わりませんでした" \
  kubecost_restart "K_AGG_NEW_POD=uid-old True"
check "put-kubecost-alerts: 新しい Pod が Ready にならなければ止まる" nonzero "秒以内に終わりませんでした" \
  kubecost_restart "K_AGG_NEW_POD=uid-new False"
check "put-kubecost-alerts: ログに読み込みが出なければ止まる" nonzero "alert-configs を読んでいません" \
  kubecost_restart "K_AGG_LOGS=INF No alert-configs configmap found at install time"
check "put-kubecost-alerts: ログの取得失敗を「読んでいない」と言わない" nonzero "ログを取得できませんでした" \
  kubecost_restart K_AGG_LOGS_RC=1
check "put-kubecost-alerts --dry-run は再起動しない" 0 "aggregator の再起動と alert-configs の読み込み確認を飛ばす" \
  show_put_kubecost_out

# step_main は人の作業（/dev/tty）の後に再起動を呼ぶので、そこは静的に見る。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
restart_called_after_pause() {
  local body pause call
  body="$(sed -n '/^step_main()/,/^}/p' "${ROOT}/scripts/setup-gcp-test/put-kubecost-alerts.sh")"
  pause="$(grep -n 'pause_for_human ' <<<"$body" | head -1 | cut -d: -f1)"
  # shellcheck disable=SC2016  # $ctx は展開せず、スクリプトの字面と照合する
  call="$(grep -nE '^[[:space:]]+restart_aggregator_to_load_alerts "\$ctx"[[:space:]]*$' <<<"$body" | head -1 | cut -d: -f1)"
  [[ -n "$pause" && -n "$call" ]] || { echo "pause_for_human（${pause:-無し}）か再起動の呼び出し（${call:-無し}）がありません"; return 1; }
  (( call > pause )) || { echo "再起動の呼び出しが人の作業より前です"; return 1; }
  echo "ORDER_OK"
}
check "put-kubecost-alerts: 再起動は人が alert-configs を作った後に呼ぶ" 0 '^ORDER_OK$' \
  restart_called_after_pause

# context は get-credentials の直後、人の作業の前に固定する（作業中に手元で切り替えられても同じクラスタを見る）。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
context_fixed_before_pause() {
  local body creds ctx pause
  body="$(sed -n '/^step_main()/,/^}/p' "${ROOT}/scripts/setup-gcp-test/put-kubecost-alerts.sh")"
  creds="$(grep -n 'get-credentials ' <<<"$body" | head -1 | cut -d: -f1)"
  ctx="$(grep -nE 'ctx="\$\(kubectl config current-context\)"' <<<"$body" | head -1 | cut -d: -f1)"
  pause="$(grep -n 'pause_for_human ' <<<"$body" | head -1 | cut -d: -f1)"
  [[ -n "$creds" && -n "$ctx" && -n "$pause" ]] \
    || { echo "get-credentials（${creds:-無し}）/ current-context（${ctx:-無し}）/ pause_for_human（${pause:-無し}）が揃っていません"; return 1; }
  (( creds < ctx && ctx < pause )) || { echo "context の固定が get-credentials の直後・人の作業の前にありません"; return 1; }
  echo "ORDER_OK"
}
check "put-kubecost-alerts: context は get-credentials の直後・人の作業の前に固定する" 0 '^ORDER_OK$' \
  context_fixed_before_pause

# ④ を表示されたまま対話シェル（bash -i）に貼る。対話シェルでは ${var:?} がシェルを終わらせず
# 次の行へ進むので、文字列の有無ではなく kubectl が呼ばれたかで見る。
# vault は $1 を webhook として返すスタブ（空なら読めなかった）。--noediting は paste_route53_block と同じ理由。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
paste_kubecost_block() {
  local webhook="$1" block bin log
  # shellcheck disable=SC2016  # $( は sed の正規表現のリテラル
  block="$(sed -n '/export WEBHOOK=\$(vault kv get/,/|| echo/p' <<<"$PUT_KUBECOST_OUT")"
  [[ -n "$block" ]] || { echo "案内から ④ の行を抽出できません"; return 99; }
  bin="$(mktemp -d "${TMPWORK}/kubecost-paste.XXXXXX")"; log="${bin}/calls"; : > "$log"
  cat > "${bin}/vault" <<'VSTUB'
#!/bin/bash
printf '%s\n' "$K_WEBHOOK"
VSTUB
  cat > "${bin}/kubectl" <<'KSTUB'
#!/bin/bash
case "$1" in
  create) echo "create" >> "$K_LOG"; cat ;;
  apply)  echo "apply $(tr -d '\n')" >> "$K_LOG" ;;
esac
KSTUB
  chmod +x "${bin}/vault" "${bin}/kubectl"
  env -i PATH="${bin}:/usr/bin:/bin:/usr/local/bin" HOME="$bin" K_LOG="$log" K_WEBHOOK="$webhook" \
    bash --norc --noprofile --noediting -i <<<"$block" 2>&1 | grep -o '適用していません' | head -1
  cat "$log"
  rm -rf "$bin"
}
check "④ を対話シェルに貼ると、Vault の webhook を入れた alert-configs を適用する" 0 \
  '^apply .*"globalSlackWebhookUrl": "https://example\.invalid/hook"' \
  paste_kubecost_block https://example.invalid/hook
check "④ を対話シェルに貼っても、Vault から読めなかったら ConfigMap を作らない" 0 \
  '!^(create|apply)' \
  paste_kubecost_block ""
check "④ を対話シェルに貼って Vault から読めなかったら、適用していないと伝える" 0 \
  '^適用していません$' \
  paste_kubecost_block ""
check "踏み台への入り方（IAP）を案内する" 0 "gcloud compute ssh .* --tunnel-through-iap" \
  show_put_kubecost_out
check "Vault への port-forward を案内する" 0 "kubectl port-forward svc/vault -n vault 8200:8200" \
  show_put_kubecost_out

# vault CLI の取得・照合の行は put-vault-secrets の写し。片方だけ版を上げると照合が割れる。
vault_cli_lines() { grep -E 'releases\.hashicorp\.com/vault/|sha256sum -c -|unzip -oq vault_' "$1"; }
expect_eq "put-kubecost-alerts の vault CLI 取得・照合行が put-vault-secrets と一致する" \
  "$(vault_cli_lines "${ROOT}/scripts/setup-gcp-test/put-vault-secrets.sh")" \
  "$(vault_cli_lines "${ROOT}/scripts/setup-gcp-test/put-kubecost-alerts.sh" || echo "抽出できない")"

write_gcloud_stub '  "compute instances list") echo "boom" >&2; exit 1 ;;'
check "put-kubecost-alerts: 踏み台の一覧取得が失敗したら進まない" nonzero "一覧取得に失敗しました" \
  run_sut -- put-kubecost-alerts --dry-run

write_gcloud_stub

echo
echo "=== 26. create-db-roles の Cloud SQL 解決と、踏み台で貼り付けたときの実行結果 ==="

# 正常系: platform_secrets.database_endpoints（PSC コンシューマの内部アドレス）に
# app-db が1件あり、踏み台も1件、サーバー CA も取れる。
cat > "${TMPWORK}/platform-secrets-1.json" <<'JSON'
{"database_endpoints":{"app-db":"10.20.30.40","analytics-catalog-db":"10.20.30.41"}}
JSON

# apply-infra を経ていないまっさらな checkout では、この step が自分で init しないと
# 直後の terraform output が「backend initialization required」で必ず落ちる
# （実測）。init が実際に呼ばれたかは stub にマーカーを書かせて見る
# （--dry-run でも呼ばれることを見る。init だけ run() 経由で --dry-run 時に飛ばすと、
# 直後の output は --dry-run でも常に実行されるため矛盾したまま壊れる）。
rm -f "${TMPWORK}/init-marker"
run_sut GCP_STUB_INIT_MARKER="${TMPWORK}/init-marker" \
  GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-1.json" -- create-db-roles --dry-run >/dev/null 2>&1
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
show_init_marker() { [[ -e "${TMPWORK}/init-marker" ]] && echo FOUND || echo MISSING; }
check "create-db-roles は --dry-run でも自分で terraform init する" 0 "FOUND" show_init_marker
rm -f "${TMPWORK}/init-marker"

STUB_CA_PEM='-----BEGIN CERTIFICATE-----
MIIBstubCAline1
MIIBstubCAline2==
-----END CERTIFICATE-----'
printf '%s\n' "$STUB_CA_PEM" > "${TMPWORK}/stub-ca.pem"
DB_ROLES_GCLOUD_OK='  "compute instances list") echo "asia-northeast1-a"; exit 0 ;;
  "sql instances describe") cat "'"${TMPWORK}/stub-ca.pem"'"; exit 0 ;;'
write_gcloud_stub "$DB_ROLES_GCLOUD_OK"
check "app-db の PSC 内部アドレスがあれば案内に実アドレスが入る" 0 "10.20.30.40" \
  run_sut GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-1.json" -- create-db-roles --dry-run

# terraform init は進捗メッセージを標準出力に出す。cloudsql_psc_endpoint は
# "$(...)" で戻り値を捕まえているため、init の標準出力を抑制し損なうと
# それが PSC アドレスに混入する（実機の --dry-run で実際に発生）。
# init の進捗メッセージ自体は標準エラーへ流すのが正しい動作（人間には見える）なので
# 出力全体から消えたかではなく、案内の「ラベルと値が隣り合っているか」を見る。
INIT_NOISE_OUT="$(run_sut GCP_STUB_INIT_NOISE=1 \
  GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-1.json" -- create-db-roles --dry-run 2>&1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
show_init_noise_out() { printf '%s\n' "$INIT_NOISE_OUT"; }
check "terraform init の標準出力が PSC アドレスの案内に混入しない（ラベルと値が隣接する）" 0 \
  "PSC 内部アドレス: 10\\.20\\.30\\.40）" show_init_noise_out

# 異常系: database_endpoints に app-db のキー自体が無い（PSC 未確立・for_each 対象外等）。
cat > "${TMPWORK}/platform-secrets-missing.json" <<'JSON'
{"database_endpoints":{"analytics-catalog-db":"10.20.30.41"}}
JSON
check "database_endpoints に app-db が無ければ進まない" nonzero "アドレスがありません" \
  run_sut GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-missing.json" -- create-db-roles --dry-run

# 異常系: app-db のキーはあるが値が空文字（forwarding rule 未確立を precondition が
# 通した想定外のケース）。
cat > "${TMPWORK}/platform-secrets-empty.json" <<'JSON'
{"database_endpoints":{"app-db":""}}
JSON
check "app-db のアドレスが空文字なら進まない" nonzero "アドレスがありません" \
  run_sut GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-empty.json" -- create-db-roles --dry-run

# 異常系: terraform output コマンド自体が失敗する（init 未実行・認証切れ等）。
check "terraform output コマンド自体が失敗したら進まない" nonzero "の取得に失敗しました" \
  run_sut GCP_STUB_TF_OUTPUT_RC=1 -- create-db-roles --dry-run

# 異常系: サーバー CA。取れなければ verify-ca の案内が作れないので、require へ
# 黙って落とさず止める。
write_gcloud_stub '  "compute instances list") echo "asia-northeast1-a"; exit 0 ;;
  "sql instances describe") echo "boom" >&2; exit 1 ;;'
check "サーバー CA の取得自体が失敗したら進まない" nonzero "サーバー CA の取得に失敗しました" \
  run_sut GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-1.json" -- create-db-roles --dry-run
write_gcloud_stub '  "compute instances list") echo "asia-northeast1-a"; exit 0 ;;
  "sql instances describe") : ; exit 0 ;;'
check "サーバー CA が空なら進まない" nonzero "PEM として読めません" \
  run_sut GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-1.json" -- create-db-roles --dry-run

# 正常系に戻して案内内容を確認する。
write_gcloud_stub "$DB_ROLES_GCLOUD_OK"
DB_ROLES_OUT="$(run_sut GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-1.json" -- create-db-roles --dry-run 2>&1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
show_db_roles_out() { printf '%s\n' "$DB_ROLES_OUT"; }

check "create-db-roles の --dry-run は人間の作業を待たない" 0 "人間の作業を待たずに進む" show_db_roles_out

# 踏み台から Vault へ届く手順は 1 つのブロックにする。kubeconfig を別の番号にしていたら飛ばされ、
# port-forward がエラーを捨てていたので connection refused しか出なかった（実際に起きた）。
# ブロック = 空行で区切られた範囲。get-credentials が port-forward と同じブロックの前にあり、
# port-forward がエラーをログに残し、届かなければそのログを出すこと。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
vault_reach_block_ok() {
  awk '
    /^[[:space:]]*$/ { if (pf) exit; creds = 0; next }
    /get-credentials/ { creds = 1 }
    /kubectl port-forward svc\/vault/ {
      pf = 1
      if (!creds) { print "get-credentials が port-forward と同じブロックの前にありません"; bad = 1 }
      if ($0 ~ /\/dev\/null/) { print "port-forward がエラーを捨てています"; bad = 1 }
    }
    pf && /\|\| cat .*vault-port-forward\.log/ { shown = 1 }
    END {
      if (!pf) { print "port-forward の行がありません"; exit 1 }
      if (!shown) { print "届かなかったときに port-forward のログを出していません"; bad = 1 }
      if (bad) exit 1
      print "REACH_OK"
    }' <<<"$1"
}
# 案内の色分けはコマンドの形で決める。字下げの深さで決めたら、コマンドと同じ深さの説明まで
# 色が付いた。
# shellcheck disable=SC2016  # $( は案内の文字列として渡す
check "色分け: コマンドの行は command" 0 '^command$' \
  run_drv -- '' guidance_line_kind '    export SCALARDB_DB_PASSWORD=$(openssl rand -base64 32)'
check "色分け: パイプで続く行も command" 0 '^command$' \
  run_drv -- '' guidance_line_kind "      | python3 -c 'import json'"
check "色分け: 先頭が英字でも 2 語目が日本語なら説明（license_key の JSON を…）" 0 '^text$' \
  run_drv -- '' guidance_line_kind '    license_key の JSON を貼り付ける（1 行）:'
check "色分け: 記号で始まる説明（⚠️）は text" 0 '^text$' \
  run_drv -- '' guidance_line_kind '    ⚠️ 必ず検証する。壊れていても Vault には登録できてしまい'
check "色分け: → の結果説明は text" 0 '^text$' \
  run_drv -- '' guidance_line_kind '    → LOGIN:scalardb/scalardb が返ること'
check "色分け: # の行は note" 0 '^note$' \
  run_drv -- '' guidance_line_kind '    # 確認は登録できたキー名だけを見る'
check "色分け: 字下げの浅い行は text" 0 '^text$' \
  run_drv -- '' guidance_line_kind 'password authentication failed → 不一致'

# 人の作業の見出し（①〜⑩ と pause_for_human の題）には、どこで流すかを 【...】 で付ける。
# ローカル PC・踏み台・GitLab の画面が 1 つの案内に混ざり、通しで ④ を別の端末で流した・
# 管理者パスワードをどこで取るか分からなかった。書いていない見出しを行番号付きで返す。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
headings_have_location() {
  local missing
  # 丸数字は文字クラス（[①②…]）にしない。spec は C ロケールで動くので、マルチバイト文字が
  # バイトに割れて 1 行も拾わず、何も見ないまま合格する（実際にそうなった）。選択で書く。
  local nums='(①|②|③|④|⑤|⑥|⑦|⑧|⑨|⑩)'
  # 1 行も拾えなければ書式が変わったか、この検査が壊れている。合格にしない。
  if ! grep -qE "^[[:space:]]+\"${nums} " "$@"; then
    echo "見出しを 1 行も拾えませんでした（書式が変わった可能性）"
    return 1
  fi
  missing="$(grep -HnE "^[[:space:]]+\"${nums} |pause_for_human \"" "$@" \
    | grep -vE "\"${nums} 【|pause_for_human \"【|^[^:]+:[0-9]+:[[:space:]]*#")" || true
  if [[ -n "$missing" ]]; then
    printf '実行場所の無い見出し:\n%s\n' "$missing"
    return 1
  fi
  echo "LOCATION_OK"
}
# ヒアドキュメントの案内を cat で直接出すと、色分け（print_guidance）を通らない（手順の通しで、
# 後から入った verify の案内だけ色が無かった）。案内は print_guidance_stdin に通す。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
heredoc_guidance_colored() {
  local raw
  raw="$(grep -HnE 'cat <<-?[A-Z_]+ >&2' "$@")" || true
  if [[ -n "$raw" ]]; then printf 'cat で出している案内:\n%s\n' "$raw"; return 1; fi
  echo "HEREDOC_OK"
}
check "ヒアドキュメントの案内は print_guidance_stdin に通す" 0 '^HEREDOC_OK$' \
  heredoc_guidance_colored "${ROOT}"/scripts/setup-gcp-test/*.sh
printf '%s\n' 'f() {' '  cat <<VERIFY >&2' '       x' 'VERIFY' '}' > "${TMPWORK}/cat-heredoc.sh"
check "cat で出している案内を検出する" nonzero 'cat-heredoc.sh:2' \
  heredoc_guidance_colored "${TMPWORK}/cat-heredoc.sh"
check "人の作業の見出しはすべて実行場所（【...】）を持つ" 0 '^LOCATION_OK$' \
  headings_have_location "${ROOT}"/scripts/setup-gcp-test/*.sh
sed 's/"⑤ 【踏み台】Kong:"/"⑤ Kong:"/' "${ROOT}/scripts/setup-gcp-test/put-vault-secrets.sh" > "${TMPWORK}/pvs-no-location.sh"
check "実行場所の無い見出しを検出する" nonzero '⑤ Kong:' \
  headings_have_location "${TMPWORK}/pvs-no-location.sh"
check "見出しを 1 行も拾えなければ合格にしない" nonzero '1 行も拾えませんでした' \
  headings_have_location "${ROOT}/scripts/setup-gcp-test/lib/config.sh"

check "put-vault-secrets: Vault への到達は kubeconfig から 1 ブロックで、port-forward の失敗理由を出す" 0 '^REACH_OK$' \
  vault_reach_block_ok "$PUT_VAULT_OUT"
check "create-db-roles: 入り直したときの Vault への到達も同じ形" 0 '^REACH_OK$' \
  vault_reach_block_ok "$DB_ROLES_OUT"
check "put-kubecost-alerts: Vault への到達も同じ形" 0 '^REACH_OK$' \
  vault_reach_block_ok "$PUT_KUBECOST_OUT"
# 検査自体が見ているかの確認。旧形（kubeconfig が別ブロック・エラーを捨てる）を渡して落ちること。
check "旧形（kubeconfig が別の番号・エラーを捨てる）を検出する" nonzero "同じブロックの前にありません" \
  vault_reach_block_ok "$(printf '%s\n' '③ kubeconfig:' '    gcloud container clusters get-credentials x' '' '④ login:' \
    '    kubectl port-forward svc/vault -n vault 8200:8200 >/dev/null 2>&1 &' '    vault login')"
check "管理者パスワードの Secret 名を案内する（ローカル PC で読む手順）" 0 "my-infra-test-app-db-master-password" show_db_roles_out
check "管理者パスワードは画面に出さずクリップボードへ渡し、何も出ないことを書き添える" 0 "画面には何も出ないが、それでクリップボードにコピーされている" show_db_roles_out
check "管理者パスワードの取得は pbcopy に渡す（値を画面に残さない）" 0 '--project=my-infra-test \| pbcopy$' show_db_roles_out
check "scalardb ロール作成の SQL を案内する" 0 "CREATE ROLE scalardb LOGIN" show_db_roles_out
check "keycloak ロール作成の SQL を案内する" 0 "CREATE ROLE keycloak LOGIN" show_db_roles_out
check "scalardb のログイン確認の期待値を案内する" 0 "LOGIN:scalardb/scalardb" show_db_roles_out
check "keycloak のログイン確認の期待値を案内する" 0 "LOGIN:keycloak/keycloak" show_db_roles_out
# sslmode=require は暗号化だけで相手を検証しない。PSC の内部アドレスは証明書の名前に
# 入らないので verify-full ではなく verify-ca（実測）。
check "接続はサーバー CA を検証する（sslmode=require を案内しない）" 0 "!sslmode=require" show_db_roles_out
# 行頭に空白が付いた状態で貼られるため、ヒアドキュメントは終端行が一致せず後続を飲み込む。
check "踏み台で貼らせる案内にヒアドキュメントを使わない" 0 "!<<" show_db_roles_out

# セッションを閉じて入り直した場合、vault バイナリは踏み台に残ったままなので
# 到達手順（port-forward / VAULT_ADDR / vault login）を欠くと "command not found" には
# ならず、既定の 127.0.0.1:8200 へ繋ぎに行って空の SCALARDB_DB_PASSWORD になる
# （レビュー指摘）。put-vault-secrets.sh の operator role 名と同じ形を
# ④にも案内していることを見る。
check "④ にセッション再入時の Vault 到達手順（vault login）がある" 0 \
  'vault login -method=gcp role=operator-test' show_db_roles_out
check "④ の到達手順は kubeconfig 取得を含む（port-forward に要る）" 0 \
  "get-credentials my-infra-test-cluster" show_db_roles_out
# DBADMIN_PASSWORD は人間が直接入力するので原因は自明のまま。SCALARDB / KEYCLOAK は
# Vault から読む値なので、空になったときのメッセージが原因（到達手順の欠落）を指すこと。
check "DBADMIN_PASSWORD の空メッセージはそのまま" 0 'DBADMIN_PASSWORD:\?空です' show_db_roles_out
check "SCALARDB_DB_PASSWORD の空メッセージは Vault 到達不足を指す" 0 \
  'SCALARDB_DB_PASSWORD:\?Vault から読めていません' show_db_roles_out
check "KEYCLOAK_DB_PASSWORD の空メッセージは Vault 到達不足を指す" 0 \
  'KEYCLOAK_DB_PASSWORD:\?Vault から読めていません' show_db_roles_out

# 案内を「行頭の空白ごと」踏み台のシェルに貼ったときと同じ形で実行し、psql が
# 受け取るものを見る。文字列の有無ではなく、貼ったら何が起きるかを検査する。
#   paste_block <開始行に含まれる文字列> — そこから行末が \ で続く限りを1ブロックとして返す
paste_block() {
  # awk -v は \n などのエスケープを解釈してしまうため、開始文字列は環境変数で渡す
  PASTE_START="$1" awk '
    !on && index($0, ENVIRON["PASTE_START"]) { on = 1 }
    on { print; if ($0 !~ /\\$/) exit }
  ' <<<"$DB_ROLES_OUT"
}

PASTE_HOME="${TMPWORK}/bastion-home"; mkdir -p "$PASTE_HOME"
PASTE_STUB="${TMPWORK}/bastion-stub"; mkdir -p "$PASTE_STUB"
cat > "${PASTE_STUB}/psql" <<'PSQLSTUB'
#!/bin/bash
cat > "$PSQL_CAPTURE_STDIN"
printf '%s\n' "$@" > "$PSQL_CAPTURE_ARGS"
printf '%s\n' "${PGPASSWORD:-}" > "$PSQL_CAPTURE_PGPASSWORD"
PSQLSTUB
chmod +x "${PASTE_STUB}/psql"

# ③ CA の書き出し。貼った結果のファイルが gcloud の返した PEM と一致すること。
CA_BLOCK="$(paste_block "printf '%s\\n' \\")"
env -i PATH="${PASTE_STUB}:${PATH_WITH_STUBS}" HOME="$PASTE_HOME" bash -c "$CA_BLOCK" >/dev/null 2>&1
expect_eq "③を貼ると gcloud の返したサーバー CA がそのまま踏み台に書き出される" \
  "$STUB_CA_PEM" \
  "$(cat "${PASTE_HOME}/app-db-server-ca.pem" 2>&1)"

# ⑤ ロール/DB 作成。\getenv の行から始まる printf ブロック（直前の printf 行ごと）。
SQL_BLOCK="$(awk '
  prev_printf && index($0, "\\getenv scalardb_pw") { on = 1; print prev }
  { prev_printf = ($0 ~ /printf .%s\\n. \\$/); prev = $0 }
  on { print; if ($0 !~ /\\$/) exit }
' <<<"$DB_ROLES_OUT")"
env -i PATH="${PASTE_STUB}:${PATH_WITH_STUBS}" HOME="$PASTE_HOME" \
  DBADMIN_PASSWORD=admin-pw-sentinel \
  SCALARDB_DB_PASSWORD=scalardb-pw-sentinel KEYCLOAK_DB_PASSWORD=keycloak-pw-sentinel \
  PSQL_CAPTURE_STDIN="${TMPWORK}/psql-stdin" PSQL_CAPTURE_ARGS="${TMPWORK}/psql-args" \
  PSQL_CAPTURE_PGPASSWORD="${TMPWORK}/psql-pgpassword" \
  bash -c "$SQL_BLOCK" >/dev/null 2>&1

# dbadmin は cloudsqlsuperuser であって superuser ではないため、GRANT membership が
# 無いと CREATE DATABASE ... OWNER が "must be member of role" で落ちる（実測）。
# 文字列の有無だけでは前後関係を見ない（GRANT を後ろへ入れ替えても通った）ので、
# psql が実際に受け取った順序そのものを比較する。
sql_statement_order() {
  local role="$1"
  grep -oE "(GRANT ${role} TO dbadmin|CREATE DATABASE ${role} OWNER ${role}|REVOKE ${role} FROM dbadmin);" \
    "${TMPWORK}/psql-stdin" 2>&1
}

expect_eq "scalardb は GRANT → CREATE DATABASE → REVOKE の順に psql へ流れる" \
  "GRANT scalardb TO dbadmin;
CREATE DATABASE scalardb OWNER scalardb;
REVOKE scalardb FROM dbadmin;" \
  "$(sql_statement_order scalardb)"

expect_eq "keycloak は GRANT → CREATE DATABASE → REVOKE の順に psql へ流れる" \
  "GRANT keycloak TO dbadmin;
CREATE DATABASE keycloak OWNER keycloak;
REVOKE keycloak FROM dbadmin;" \
  "$(sql_statement_order keycloak)"

# パスワードは \getenv で psql が環境変数から読む。SQL 文（stdin）にも psql の引数にも
# 平文が現れないこと。管理者パスワードは PGPASSWORD（環境変数）でだけ渡ること。
db_roles_secret_exposure_report() {
  local f leaked=()
  for f in psql-stdin psql-args; do
    [[ -s "${TMPWORK}/${f}" ]] || { echo "${f} が空（⑤を貼っても psql が呼ばれていない）"; return 0; }
    grep -qE 'pw-sentinel' "${TMPWORK}/${f}" && leaked+=("$f")
  done
  if (( ${#leaked[@]} )); then echo "平文が出た: ${leaked[*]}"; else echo "出ない"; fi
}
expect_eq "⑤を貼っても平文パスワードは psql の stdin にも引数にも出ない" \
  "出ない" \
  "$(db_roles_secret_exposure_report)"
expect_eq "⑤は管理者パスワードを PGPASSWORD で渡す" \
  "admin-pw-sentinel" \
  "$(cat "${TMPWORK}/psql-pgpassword" 2>&1)"
expect_eq "⑤は PSC 内部アドレスへ、書き出した CA で verify-ca 接続する" \
  "host=10.20.30.40 port=5432 dbname=postgres user=dbadmin sslmode=verify-ca sslrootcert=${PASTE_HOME}/app-db-server-ca.pem" \
  "$(grep '^host=' "${TMPWORK}/psql-args" 2>&1)"

write_gcloud_stub

echo
echo "=== 27. put-vault-secrets / create-db-roles が写す名前・版の照合 ==="

# put-vault-secrets.sh / create-db-roles.sh は Terraform 側に真実源がある名前・版を
# 手順文字列としてコピーしている。このリポジトリには同種のコピーに照合検査を付ける
# 確立した慣習がある（plan_refresh / apply の Vault role 名など、上の 節）。
# 真実源を改名・改版しても terraform validate も plan も通ったまま、案内どおりに
# 進めた人間だけが実行時のエラーで気づく形にしない。
PUT_VAULT_SECRETS_SUT="${ROOT}/scripts/setup-gcp-test/put-vault-secrets.sh"
CREATE_DB_ROLES_SUT="${ROOT}/scripts/setup-gcp-test/create-db-roles.sh"
DATABASE_MODULE_MAIN="${ROOT}/terraform/modules/gcp/database/main.tf"
DATABASE_MODULE_VARIABLES="${ROOT}/terraform/modules/gcp/database/variables.tf"

# operator ロール名と GKE クラスタ名は、put-vault-secrets.sh だけでなく
# create-db-roles.sh ④（セッション再入時の Vault 到達手順）にも独立に書かれている。
# 片方だけ直した差分を鳴らすため、両方のファイルから抽出して突き合わせる。
VAULT_STEP_SUTS=("$PUT_VAULT_SECRETS_SUT" "$CREATE_DB_ROLES_SUT" "${ROOT}/scripts/setup-gcp-test/put-kubecost-alerts.sh")

# 渡した各ファイルから sed の式でリテラルを抜き、全ファイルで1件に揃うときだけ
# その値を返す。抽出できないファイルが1つでもあれば失敗として報告する
# （残った側だけで「一致」と言うと、手順ごと消えた差分が素通りする）。
sut_literal_agreed() {
  local label="$1" expr="$2"; shift 2
  local f v uniq
  local -a values=()
  for f in "$@"; do
    v="$(sed -nE "$expr" "$f" | LC_ALL=C sort -u)"
    [[ -n "$v" ]] || { printf '%s を %s から抽出できません\n' "$label" "$(basename "$f")"; return 0; }
    (( $(grep -c . <<<"$v") == 1 )) \
      || { printf '%s が %s 内で割れています（%s）\n' "$label" "$(basename "$f")" "$(tr '\n' ' ' <<<"$v")"; return 0; }
    values+=("$v")
  done
  uniq="$(printf '%s\n' "${values[@]}" | LC_ALL=C sort -u)"
  (( $(grep -c . <<<"$uniq") == 1 )) \
    || { printf '%s がスクリプト間で不一致（%s）\n' "$label" "$(tr '\n' ' ' <<<"$uniq")"; return 0; }
  printf '%s' "$uniq"
}

# operator ロール名は terraform/modules/gcp/vault-auth と、2つの step スクリプトの
# `vault login -method=gcp role=...` に独立に書かれている。
operator_role_sync_report() {
  local tf_role sh_role
  # shellcheck disable=SC2016  # 比較するのは展開前のリテラルそのもの
  local tf_env_ref='${var.environment}' sh_env_ref='${GCP_ENVIRONMENT}'
  tf_role="$(sed -n '/^resource "vault_gcp_auth_backend_role" "operator"/,/^}/p' "$VAULT_MODULE_TF" \
    | sed -n 's/^[[:space:]]*role[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p')"
  [[ -n "$tf_role" ]] || { echo "terraform 側の role を抽出できません（operator）"; return 0; }
  sh_role="$(sut_literal_agreed 'operator role' \
    's/^.*vault login -method=gcp role=(operator-[^ "]*).*/\1/p' "${VAULT_STEP_SUTS[@]}")"
  [[ "$sh_role" == operator-* ]] || { printf '%s\n' "$sh_role"; return 0; }
  tf_role="${tf_role//"$tf_env_ref"/$sh_env_ref}"
  if [[ "$tf_role" == "$sh_role" ]]; then echo "一致（${sh_role}）"; else echo "不一致 tf=${tf_role} sh=${sh_role}"; fi
}

# shellcheck disable=SC2016  # 期待値は展開前のリテラル
expect_eq "operator の Vault role 名が modules/gcp/vault-auth と3つの step スクリプトで一致する" \
  '一致（operator-${GCP_ENVIRONMENT}）' \
  "$(operator_role_sync_report)"

# クラスタ名の照合（節の gke_cluster_name_from_module）は CI 定義しか見ていない。
# put-vault-secrets.sh と create-db-roles.sh が同じ名前を独立に書いているので広げる。
script_gke_cluster_name_literal() {
  # shellcheck disable=SC2016  # ${} は文字クラスの一部（展開前のリテラルを拾うため）
  sut_literal_agreed 'クラスタ名' \
    's/^.*get-credentials "?([a-zA-Z0-9${}_-]+)"? .*$/\1/p' "${VAULT_STEP_SUTS[@]}"
}

expect_eq "put-vault-secrets.sh / create-db-roles.sh / put-kubecost-alerts.sh のクラスタ名リテラルが modules/gcp/kubernetes-cluster の命名と一致する" \
  "$(gke_cluster_name_from_module)" \
  "$(script_gke_cluster_name_literal)"

# 前提確認が写す state アドレスを root の module 名・module 内の resource 名と照合する。
# どちらを改名しても validate / plan は通り、apply 済みでも「apply が先に必要です」で止まる。
state_address_sync_report() {
  local mod="$1" sut="$2" label res sh_addr expected
  local mod_main="${ROOT}/terraform/modules/kubernetes/${mod}/main.tf"
  label="$(awk -v want="modules/kubernetes/${mod}\"" '
    /^module[[:space:]]+"/ { m=$2; gsub(/"/,"",m); next }
    /^[[:space:]]*source[[:space:]]*=/ && m != "" {
      line=$0; sub(/[[:space:]]*$/, "", line)
      if (substr(line, length(line) - length(want) + 1) == want) print m
      m=""
    }
  ' "${K8S_DIR}/main.tf" | LC_ALL=C sort -u)"
  [[ -n "$label" ]] || { echo "root で modules/kubernetes/${mod} を source する module が見つかりません"; return 0; }
  (( $(grep -c . <<<"$label") == 1 )) \
    || { printf 'modules/kubernetes/%s を source する module が複数あります（%s）\n' "$mod" "$(tr '\n' ' ' <<<"$label")"; return 0; }

  res="$(sed -nE 's/^resource[[:space:]]+"helm_release"[[:space:]]+"([^"]+)".*/\1/p' \
    "$mod_main" | LC_ALL=C sort -u)"
  [[ -n "$res" ]] || { echo "modules/kubernetes/${mod} に helm_release がありません"; return 0; }
  (( $(grep -c . <<<"$res") == 1 )) \
    || { printf 'modules/kubernetes/%s の helm_release が複数あります（%s）\n' "$mod" "$(tr '\n' ' ' <<<"$res")"; return 0; }

  # スクリプト側の grep パターンを取り出し、正規表現のエスケープを外して素のアドレスに戻す。
  sh_addr="$(sed -nE "s/^.*grep -q '\\^([^']*)'.*/\\1/p" "$sut" | LC_ALL=C sort -u)"
  [[ -n "$sh_addr" ]] || { echo "$(basename "$sut") から state アドレスの grep パターンを抽出できません"; return 0; }
  (( $(grep -c . <<<"$sh_addr") == 1 )) \
    || { printf '%s の grep パターンが複数あります（%s）\n' "$(basename "$sut")" "$(tr '\n' ' ' <<<"$sh_addr")"; return 0; }
  sh_addr="${sh_addr//\\./.}"

  expected="module.${label}.helm_release.${res}"
  if [[ "$sh_addr" == "$expected" ]]; then echo "一致（${expected}）"; else echo "不一致 tf=${expected} sh=${sh_addr}"; fi
}

expect_eq "前提確認が写す state アドレスが root の module 名と modules/kubernetes/vault の resource 名と一致する" \
  "一致（module.kubernetes_vault.helm_release.this）" \
  "$(state_address_sync_report vault "$PUT_VAULT_SECRETS_SUT")"
expect_eq "put-kubecost-alerts が写す state アドレスが root の module 名と modules/kubernetes/kubecost の resource 名と一致する" \
  "一致（module.kubecost.helm_release.this）" \
  "$(state_address_sync_report kubecost "${ROOT}/scripts/setup-gcp-test/put-kubecost-alerts.sh")"

# vault CLI の版（put-vault-secrets.sh が releases.hashicorp.com から取得する版）と
# Vault サーバー本体の版（terraform.tfvars の restrict-image-allowlist、実体は
# chart 0.32.0 の appVersion）が独立に書かれている。version skew は `vault kv` 程度の
# 操作では顕在化しにくく、気づかないまま古い CLI を配り続けることになる。
vault_cli_server_version_report() {
  local cli_version server_version
  cli_version="$(sed -nE 's#.*releases\.hashicorp\.com/vault/([0-9.]+)/.*#\1#p' "$PUT_VAULT_SECRETS_SUT" | head -1)"
  server_version="$(sed -nE 's#.*"hashicorp/vault:([0-9.]+)(@sha256:[0-9a-f]{64})?".*#\1#p' "${K8S_DIR}/terraform.tfvars" | head -1)"
  if [[ -z "$cli_version" || -z "$server_version" ]]; then
    echo "抽出できない（CLI版='${cli_version}' / サーバー版='${server_version}'）"
    return 0
  fi
  if [[ "$cli_version" == "$server_version" ]]; then
    echo "一致（${cli_version}）"
  else
    echo "不一致（CLI=${cli_version} / サーバー=${server_version}）"
  fi
}

expect_eq "put-vault-secrets.sh が入れる vault CLI の版が terraform.tfvars のサーバー版と一致する" \
  "一致（1.21.2）" \
  "$(vault_cli_server_version_report)"

# vault CLI の zip は、HashiCorp が署名した SHA256SUMS の値（リポジトリに固定）と
# 照合してから入れる。取得する zip と照合する zip の名前がずれると、版を上げたときに
# 照合が別ファイル名で空振りする。照合に失敗したら install まで進まない（&& で続く）こと。
vault_zip_checksum_report() {
  local out="$PUT_VAULT_OUT" url_file sum_file next_line
  url_file="$(sed -nE 's#.*curl -fsSLO https://releases\.hashicorp\.com/vault/[0-9.]+/(vault_[0-9.]+_linux_amd64\.zip) .*#\1#p' <<<"$out" | head -1)"
  sum_file="$(sed -nE "s#.*echo '[0-9a-f]{64}  (vault_[0-9.]+_linux_amd64\\.zip)' [|] sha256sum -c - \\\\\$#\\1#p" <<<"$out" | head -1)"
  next_line="$(grep -A1 -E "sha256sum -c - \\\\\$" <<<"$out" | tail -1)"
  [[ -n "$url_file" ]] || { echo "抽出できない（curl で取得する zip 名）"; return 0; }
  [[ -n "$sum_file" ]] || { echo "抽出できない（64桁の sha256 と sha256sum -c - の行）"; return 0; }
  [[ "$url_file" == "$sum_file" ]] || { echo "不一致（取得=${url_file} / 照合=${sum_file}）"; return 0; }
  [[ "$next_line" =~ ^[[:space:]]*\&\&\ unzip ]] || { echo "照合の後が && unzip で続いていない（${next_line}）"; return 0; }
  echo "一致（${url_file}）"
}

expect_eq "put-vault-secrets.sh は取得した vault の zip を固定の sha256 と照合してから入れる" \
  "一致（vault_1.21.2_linux_amd64.zip）" \
  "$(vault_zip_checksum_report)"

# Cloud SQL 管理者パスワードの Secret 名は terraform/modules/gcp/database の
# local.name_prefix / secret_id のテンプレートが真実源。
db_master_secret_id_from_module() {
  local name_prefix_template secret_template
  # shellcheck disable=SC2016  # 比較するのは展開前のリテラルそのもの
  local np_ref='${local.name_prefix}' ek_ref='${each.key}'
  # shellcheck disable=SC2016  # 同上
  local tf_env_ref='${var.environment}' sh_env_ref='${GCP_ENVIRONMENT}'
  name_prefix_template="$(sed -n 's/^ *name_prefix *= *"\(.*\)"$/\1/p' "$DATABASE_MODULE_MAIN" | head -1)"
  secret_template="$(sed -n 's/^ *secret_id *= *"\(.*\)"$/\1/p' "$DATABASE_MODULE_MAIN" | head -1)"
  if [[ -z "$name_prefix_template" || -z "$secret_template" ]]; then
    echo "抽出できない（name_prefix='${name_prefix_template}' / secret_id='${secret_template}'）"
    return 0
  fi
  local resolved="${secret_template//"$np_ref"/$name_prefix_template}"
  resolved="${resolved//"$ek_ref"/app-db}"
  resolved="${resolved//"$tf_env_ref"/$sh_env_ref}"
  printf '%s' "$resolved"
}

script_db_master_secret_literal() {
  local name
  name="$(sed -nE 's/^.*--secret=(my-infra-\$\{GCP_ENVIRONMENT\}-app-db-master-password).*$/\1/p' "$CREATE_DB_ROLES_SUT" | head -1)"
  [[ -z "$name" ]] && { echo "抽出できない（--secret= の行が無い）"; return 0; }
  printf '%s' "$name"
}

expect_eq "Cloud SQL admin password の Secret 名が modules/gcp/database の命名と一致する" \
  "$(db_master_secret_id_from_module)" \
  "$(script_db_master_secret_literal)"

# psql の接続ユーザー（dbadmin）は modules/gcp/database の master_username の default 値で
# あってリテラルではない。上書きされていないので現状は一致するが、他の写しと同じく
# 真実源を改名しても terraform validate / plan は通ったまま実行時にだけ落ちる形なので照合する。
db_master_username_from_module() {
  sed -n '/^variable "master_username"/,/^}/p' "$DATABASE_MODULE_VARIABLES" \
    | sed -n 's/^ *default *= *"\(.*\)"$/\1/p'
}

script_db_admin_user_literal() {
  sed -nE 's/^.*user=([a-z_]+) sslmode=.*$/\1/p' "$CREATE_DB_ROLES_SUT" | head -1
}

expect_eq "psql の接続ユーザーが modules/gcp/database の master_username と一致する" \
  "$(db_master_username_from_module)" \
  "$(script_db_admin_user_literal)"

# VAULT_COMPONENTS（verify で照合する系統）と、案内が実際に vault kv put する系統が一致する。
# 片方だけ増減すると、登録していない系統を要求するか、登録した系統を確認しなくなる。
vault_components_sync_report() {
  local declared put
  declared="$(sed -nE 's/^VAULT_COMPONENTS=\(([a-z -]+)\)$/\1/p' "$PUT_VAULT_SECRETS_SUT" | tr ' ' '\n' | sed '/^$/d' | LC_ALL=C sort)"
  # shellcheck disable=SC2016  # 展開前のリテラルを探す
  put="$(grep -oE 'vault kv put secret/\$\{GCP_ENVIRONMENT\}/[a-z-]+ -' "$PUT_VAULT_SECRETS_SUT" \
    | sed -E 's#.*/([a-z-]+) -$#\1#' | LC_ALL=C sort)"
  [[ -n "$declared" ]] || { echo "抽出できない（VAULT_COMPONENTS）"; return 0; }
  [[ -n "$put" ]] || { echo "抽出できない（vault kv put ... -）"; return 0; }
  if [[ "$declared" == "$put" ]]; then echo "一致"; else printf '不一致\nVAULT_COMPONENTS:\n%s\nvault kv put:\n%s\n' "$declared" "$put"; fi
}

expect_eq "VAULT_COMPONENTS と案内が vault kv put する系統が一致する" \
  "一致" \
  "$(vault_components_sync_report)"

echo
echo "=== 28. Vault へ登録するキー名が ExternalSecret の property と一致する ==="

# put-vault-secrets.sh が登録するキー名は、各コンポーネントの ExternalSecret
# （modules/kubernetes/{kong-konnect,scalardb,keycloak,monitoring}）が property で
# 要求するキー名の写しである。GCP test では4系統とも現時点で消費者が無効
# （kong-konnect は呼ばれていない/scalardb・keycloak・monitoring は enabled=false）ため、
# キー名の誤りは各コンポーネントを有効化するまで原理的に検出できない。
# この静的照合だけが唯一の実効的な防御になる。
#
# scalardb / monitoring（gitlab-observability）は対象外にしている。scalardb の
# ExternalSecret は1ファイルに複数の vault path（本体用/dynamo用）を持ち、
# external_secret_properties() は path で絞り込まずに property を拾うため、
# 素朴に対象へ加えると dynamo 専用キーまで比較に混ざって誤検知する。
#
# kong-oidc-kubecost は Vault に client_id / client_secret を入れ、auth ns の ExternalSecret
# （keycloak-config-cli）は client_secret だけを読む（client_id は kubecost ns 側の Kong が読む）。
# 完全一致ではなく「ExternalSecret の property が案内のキーに含まれる」の向きで照合する。
KEYCLOAK_K8S_MODULE_MAIN="${ROOT}/terraform/modules/kubernetes/keycloak/main.tf"
KEYCLOAK_CONFIG_CLI_MODULE_MAIN="${ROOT}/terraform/modules/kubernetes/keycloak-config-cli/main.tf"

# `kv_json key=環境変数名 ... | vault kv put secret/${GCP_ENVIRONMENT}/<系統> -` から key を拾う。
# kv_json は複数行（行末 \）にまたがることがあるので、kv_json の呼び出し行から
# vault kv put の行までに現れる key=大文字の環境変数名 を集める。
vault_kv_put_keys_for() {
  local component="$1"
  awk -v marker="vault kv put secret/\${GCP_ENVIRONMENT}/${component} -" '
    index($0, "kv_json ") && !index($0, "kv_json()") { on = 1; buf = "" }
    on {
      line = $0
      while (match(line, /[a-z_]+=[A-Z][A-Z_]*/)) {
        s = substr(line, RSTART, RLENGTH)
        buf = buf substr(s, 1, index(s, "=") - 1) "\n"
        line = substr(line, RSTART + RLENGTH)
      }
    }
    on && index($0, "vault kv put secret/") {
      if (index($0, marker)) printf "%s", buf
      on = 0
    }
  ' "$PUT_VAULT_SECRETS_SUT" | LC_ALL=C sort -u
}

# 指定した ExternalSecret の remoteRef.property 名を拾う（HCL の kubernetes_manifest な
# ので YAML の "property:" ではなく "property = ..." の形）。
external_secret_properties() {
  local file="$1"
  grep -oE 'property[[:space:]]*=[[:space:]]*"[a-zA-Z_]+"' "$file" \
    | sed -E 's/property[[:space:]]*=[[:space:]]*"([a-zA-Z_]+)"/\1/' | LC_ALL=C sort -u
}

vault_property_sync_report() {
  local component="$1" module_file="$2"
  local sh_keys tf_keys
  sh_keys="$(vault_kv_put_keys_for "$component")"
  tf_keys="$(external_secret_properties "$module_file")"
  if [[ -z "$sh_keys" ]]; then echo "抽出できない（${component} の kv_json から key を1件も拾えません）"; return 0; fi
  if [[ -z "$tf_keys" ]]; then echo "抽出できない（${module_file} の property を1件も拾えません）"; return 0; fi
  if [[ "$sh_keys" == "$tf_keys" ]]; then
    echo "一致"
  else
    printf '不一致\nput-vault-secrets.sh:\n%s\nExternalSecret:\n%s\n' "$sh_keys" "$tf_keys"
  fi
}

# ExternalSecret の property のうち、案内で登録しないキーを返す（全部あれば「含まれる」）。
vault_property_subset_report() {
  local component="$1" module_file="$2"
  local sh_keys tf_keys missing
  sh_keys="$(vault_kv_put_keys_for "$component")"
  tf_keys="$(external_secret_properties "$module_file")"
  if [[ -z "$sh_keys" ]]; then echo "抽出できない（${component} の kv_json から key を1件も拾えません）"; return 0; fi
  if [[ -z "$tf_keys" ]]; then echo "抽出できない（${module_file} の property を1件も拾えません）"; return 0; fi
  missing="$(LC_ALL=C comm -13 <(printf '%s\n' "$sh_keys") <(printf '%s\n' "$tf_keys"))"
  if [[ -z "$missing" ]]; then
    echo "含まれる"
  else
    printf '不足（ExternalSecret が読むのに案内が登録しない）:\n%s\n' "$missing"
  fi
}


expect_eq "keycloak に登録するキーが keycloak の ExternalSecret property と一致する" \
  "一致" \
  "$(vault_property_sync_report keycloak "$KEYCLOAK_K8S_MODULE_MAIN")"

expect_eq "kong-oidc-kubecost に登録するキーが keycloak-config-cli の ExternalSecret property を含む" \
  "含まれる" \
  "$(vault_property_subset_report kong-oidc-kubecost "$KEYCLOAK_CONFIG_CLI_MODULE_MAIN")"

echo
echo "=== 29. delegate-dns の NS 委任 ==="

# 親ゾーンのネームサーバーが返す委任の応答。大文字・末尾の . が混ざっても同じ集合として扱う。
cat > "${TMPWORK}/deleg-ok.txt" <<'DIG'
gcp-test.example.com.	300	IN	NS	ns-cloud-a1.googledomains.com.
GCP-TEST.example.com.	300	IN	NS	NS-CLOUD-A2.googledomains.com.
gcp-test.example.com.	300	IN	NS	ns-cloud-a3.googledomains.com
gcp-test.example.com.	300	IN	NS	ns-cloud-a4.googledomains.com.
DIG
# ゾーンを作り直した後の形（親に古い委任が残っている）。
cat > "${TMPWORK}/deleg-stale.txt" <<'DIG'
gcp-test.example.com.	300	IN	NS	ns-cloud-b1.googledomains.com.
gcp-test.example.com.	300	IN	NS	ns-cloud-b2.googledomains.com.
DIG
# 4 本のうち 1 本だけ欠けた登録。部分一致を「委任済み」にしない。
grep -v 'a4' "${TMPWORK}/deleg-ok.txt" > "${TMPWORK}/deleg-partial.txt"
# 同じ親ゾーンの別の子（兄弟）の委任。名前で絞らないと自分の委任に見える。
sed -e 's/^gcp-test\./other./' -e 's/^GCP-TEST\./other./' "${TMPWORK}/deleg-ok.txt" > "${TMPWORK}/deleg-sibling.txt"
printf '[]\n' > "${TMPWORK}/kong-ns-empty.json"
printf '{"dns":{"base_domain":""}}\n' > "${TMPWORK}/platform-empty-domain.json"
printf '{"dns":{}}\n' > "${TMPWORK}/platform-no-domain.json"

STUB_EXPECTED_NS="ns-cloud-a1.googledomains.com
ns-cloud-a2.googledomains.com
ns-cloud-a3.googledomains.com
ns-cloud-a4.googledomains.com"
STUB_PARENT_NS="ns-1.awsdns-01.org
ns-2.awsdns-02.net"

# 親ゾーンは base_domain から 1 ラベルずつ上に辿って、最初に NS を持つ名前にする。
# 1 行目が親ゾーン名、2 行目以降がその NS（末尾の . を外して並べる）。
expect_eq "delegate-dns: 親ゾーンは base_domain の 1 つ上で、NS は末尾の . を外して並べる" \
  "example.com
${STUB_PARENT_NS}" \
  "$(run_drv -- delegate-dns parent_zone gcp-test.example.com 2>&1)"
expect_eq "delegate-dns: 親ゾーンの頂点との間にラベルが挟まっても本当の親まで辿る" \
  "example.com
${STUB_PARENT_NS}" \
  "$(run_drv -- delegate-dns parent_zone app.gcp-test.example.com 2>&1)"
expect_eq "delegate-dns: base_domain が apex なら親は TLD" \
  "com
${STUB_PARENT_NS}" \
  "$(run_drv D_PARENT_ZONE=com -- delegate-dns parent_zone example.com 2>&1)"
check "delegate-dns: 親の NS を引けなければ委任の有無を判定せずに止まる" nonzero \
  "example.com のネームサーバーを引けませんでした" \
  run_drv D_PARENT_RC=9 -- delegate-dns parent_zone gcp-test.example.com
expect_eq "delegate-dns: 親ゾーンとの間で NS を持たなかった名前を並べる" \
  "gcp-test.example.com" \
  "$(run_drv -- delegate-dns skipped_names app.gcp-test.example.com example.com 2>&1)"
expect_eq "delegate-dns: 親ゾーンが 1 つ上なら飛ばした名前は無い" \
  "" \
  "$(run_drv -- delegate-dns skipped_names gcp-test.example.com example.com 2>&1)"
check "delegate-dns: 上に NS を持つゾーンが無ければ止まる" nonzero \
  "より上に NS を持つゾーンが見つかりません" \
  run_drv D_PARENT= -- delegate-dns parent_zone gcp-test.example.com
check "delegate-dns: 親探しの途中の SERVFAIL を「ゾーンではない」と読んで上へ進まない" nonzero \
  "gcp-test\.example\.com の NS の問い合わせに SERVFAIL を返しました" \
  run_drv D_PARENT_STATUS=SERVFAIL -- delegate-dns parent_zone app.gcp-test.example.com

expect_eq "delegate-dns: 大文字・末尾の . が混ざった委任も同じ集合として読む" \
  "$STUB_EXPECTED_NS" \
  "$(run_drv D_DELEG="${TMPWORK}/deleg-ok.txt" -- delegate-dns delegated_nameservers gcp-test.example.com "$STUB_PARENT_NS" 2>&1)"
expect_eq "delegate-dns: 未委任（親の SOA だけが返る）は空" \
  "" \
  "$(run_drv -- delegate-dns delegated_nameservers gcp-test.example.com "$STUB_PARENT_NS" 2>&1)"
expect_eq "delegate-dns: 兄弟の委任を自分の委任と読まない" \
  "" \
  "$(run_drv D_DELEG="${TMPWORK}/deleg-sibling.txt" -- delegate-dns delegated_nameservers gcp-test.example.com "$STUB_PARENT_NS" 2>&1)"
expect_eq "delegate-dns: 親の 1 台目が応答しなければ 2 台目に聞く" \
  "$STUB_EXPECTED_NS" \
  "$(run_drv D_DELEG="${TMPWORK}/deleg-ok.txt" D_DELEG_FAIL_AT=ns-1.awsdns-01.org -- delegate-dns delegated_nameservers gcp-test.example.com "$STUB_PARENT_NS" 2>&1)"
check "delegate-dns: 親のどれも応答しなければ空（未委任）ではなく失敗を返す" 0 '^FALSE$' \
  run_drv D_DELEG_RC=9 -- delegate-dns verdict delegated_nameservers gcp-test.example.com "$STUB_PARENT_NS"
# dig は REFUSED / SERVFAIL でも 0 で終わる。空の応答を未委任と読まない。
expect_eq "delegate-dns: 親の 1 台目が REFUSED なら 2 台目に聞く" \
  "$STUB_EXPECTED_NS" \
  "$(run_drv D_DELEG="${TMPWORK}/deleg-ok.txt" D_DELEG_REFUSED_AT=ns-1.awsdns-01.org -- delegate-dns delegated_nameservers gcp-test.example.com "$STUB_PARENT_NS" 2>&1)"
check "delegate-dns: 親のどれもが REFUSED なら空（未委任）ではなく失敗を返す" 0 '^FALSE$' \
  run_drv D_DELEG_STATUS=REFUSED -- delegate-dns verdict delegated_nameservers gcp-test.example.com "$STUB_PARENT_NS"

check "delegate-dns: 委任先が一致すれば真" 0 '^TRUE$' \
  run_drv D_DELEG="${TMPWORK}/deleg-ok.txt" -- delegate-dns verdict delegation_matches gcp-test.example.com "$STUB_PARENT_NS" "$STUB_EXPECTED_NS"
check "delegate-dns: 1 本欠けた委任は偽" 0 '^FALSE$' \
  run_drv D_DELEG="${TMPWORK}/deleg-partial.txt" -- delegate-dns verdict delegation_matches gcp-test.example.com "$STUB_PARENT_NS" "$STUB_EXPECTED_NS"
check "delegate-dns: 古い委任が残っていれば偽" 0 '^FALSE$' \
  run_drv D_DELEG="${TMPWORK}/deleg-stale.txt" -- delegate-dns verdict delegation_matches gcp-test.example.com "$STUB_PARENT_NS" "$STUB_EXPECTED_NS"

# 委任済みなら pause_for_human に届かない（端末が無くても通る）ので --dry-run を付けずに流せる。
check "delegate-dns: 委任済みなら止まらず再登録しない" 0 "gcp-test\.example\.com は Cloud DNS のゾーンへ委任済み" \
  run_sut D_DELEG="${TMPWORK}/deleg-ok.txt" -- delegate-dns
check "delegate-dns: 委任済みでも次の作業を案内する" 0 "init-vault に進めます" \
  run_sut D_DELEG="${TMPWORK}/deleg-ok.txt" -- delegate-dns
check "delegate-dns: 1 本欠けた委任を「委任済み」と言わない" 0 '!委任済み' \
  run_sut D_DELEG="${TMPWORK}/deleg-partial.txt" -- delegate-dns --dry-run
check "delegate-dns --dry-run は人間の作業を待たない" 0 "人間の作業を待たずに進む" \
  run_sut -- delegate-dns --dry-run
check "delegate-dns --dry-run は委任の確認を飛ばしたと言う" 0 "親ゾーンでの委任の確認を飛ばす" \
  run_sut -- delegate-dns --dry-run
check "delegate-dns: 古い委任が残っていれば、それを示して上書きすると案内する" 0 "既に別のネームサーバーへ委任されている" \
  run_sut D_DELEG="${TMPWORK}/deleg-stale.txt" -- delegate-dns --dry-run
check "delegate-dns: 親に問い合わせできなければ未委任として案内に進まない" nonzero "委任の有無は判定できていません" \
  run_sut D_DELEG_RC=9 -- delegate-dns --dry-run
check "delegate-dns: 親が SERVFAIL しか返さなければ未委任として案内に進まない" nonzero "委任の有無は判定できていません" \
  run_sut D_DELEG_STATUS=SERVFAIL -- delegate-dns --dry-run

check "delegate-dns: PAT 未設定なら環境変数の不足として止まる" nonzero "TF_HTTP_PASSWORD" \
  run_sut TF_HTTP_PASSWORD= -- delegate-dns --dry-run
check "delegate-dns: terraform init が失敗したらその旨で止まる" nonzero "terraform init（.*）に失敗しました" \
  run_sut GCP_STUB_INIT_RC=1 -- delegate-dns --dry-run
check "delegate-dns: output を読めなければ apply-infra の完了を確かめさせる" nonzero "kong_zone_nameservers の取得に失敗しました" \
  run_sut GCP_STUB_TF_OUTPUT_RC=1 -- delegate-dns --dry-run
check "delegate-dns: ネームサーバーが空なら止まる" nonzero "kong_zone_nameservers が空です" \
  run_sut GCP_STUB_KONG_NS_JSON="${TMPWORK}/kong-ns-empty.json" -- delegate-dns --dry-run
check "delegate-dns: base_domain が空なら止まる" nonzero "platform\.dns\.base_domain が空です" \
  run_sut GCP_STUB_PLATFORM_JSON="${TMPWORK}/platform-empty-domain.json" -- delegate-dns --dry-run
check "delegate-dns: base_domain のキーが無ければ形式の変化として止まる" nonzero "platform\.dns\.base_domain を読めませんでした" \
  run_sut GCP_STUB_PLATFORM_JSON="${TMPWORK}/platform-no-domain.json" -- delegate-dns --dry-run

DELEGATE_DNS_OUT="$(run_sut -- delegate-dns --dry-run 2>&1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
show_delegate_dns_out() { printf '%s\n' "$DELEGATE_DNS_OUT"; }
check "delegate-dns: ドメイン名は output から組み立てる（書き写させない）" 0 "gcp-test\.example\.com  NS" \
  show_delegate_dns_out
check "delegate-dns: 親ゾーンは base_domain から導いて Route53 で引かせる" 0 \
  "list-hosted-zones-by-name --dns-name example\.com " \
  show_delegate_dns_out
check "delegate-dns: 親ゾーンを持つ AWS アカウントを、見つけた親ゾーンの名前で示す" 0 "example\.com を持つ AWS アカウントの認証" \
  show_delegate_dns_out
printf '{"dns":{"base_domain":"app.gcp-test.example.com"}}\n' > "${TMPWORK}/platform-nested-domain.json"
DELEGATE_DNS_NESTED_OUT="$(run_sut GCP_STUB_PLATFORM_JSON="${TMPWORK}/platform-nested-domain.json" -- delegate-dns --dry-run 2>&1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
show_delegate_dns_nested_out() { printf '%s\n' "$DELEGATE_DNS_NESTED_OUT"; }
check "delegate-dns: 親ゾーンとの間にラベルが挟まっても、本当の親ゾーンを Route53 で引かせる" 0 \
  "list-hosted-zones-by-name --dns-name example\.com " \
  show_delegate_dns_nested_out
check "delegate-dns: 親ゾーンとの間で飛ばした名前を案内に出す" 0 \
  "gcp-test\.example\.com は NS を持たないので飛ばし、example\.com を親ゾーンとした" \
  show_delegate_dns_nested_out

# 間の名前を飛ばして TLD まで辿ったなら、親ゾーンの未作成か綴り違い。TLD への登録は案内しない。
check "delegate-dns: 1 つ上に NS が無く TLD まで辿ったら、案内せずに止まる" nonzero \
  "example\.com が NS を持たず、TLD（com）まで辿りました" \
  run_sut D_PARENT_ZONE=com -- delegate-dns --dry-run
printf '{"dns":{"base_domain":"example.com"}}\n' > "${TMPWORK}/platform-apex-domain.json"
DELEGATE_DNS_APEX_OUT="$(run_sut D_PARENT_ZONE=com GCP_STUB_PLATFORM_JSON="${TMPWORK}/platform-apex-domain.json" -- delegate-dns --dry-run 2>&1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
show_delegate_dns_apex_out() { printf '%s\n' "$DELEGATE_DNS_APEX_OUT"; }
check "delegate-dns: base_domain が apex なら、レジストラで登録するよう案内する" 0 \
  "レジストラの管理画面で、ネームサーバーを上の値に変更する" \
  show_delegate_dns_apex_out
check "delegate-dns: base_domain が apex なら、TLD を Route53 で引かせない" 0 \
  "!list-hosted-zones-by-name" \
  show_delegate_dns_apex_out

# 案内の --change-batch をそのまま JSON として読み、中身を output と突き合わせる。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
change_batch_report() {
  local batch
  batch="$(sed -nE "s/^[[:space:]]*--change-batch '(.*)'[[:space:]]*\\\\?$/\1/p" <<<"$1")"
  [[ -n "$batch" ]] || { echo "案内から --change-batch を抽出できません"; return 1; }
  python3 -c '
import json, sys
c = json.loads(sys.argv[1])["Changes"][0]
r = c["ResourceRecordSet"]
print(c["Action"], r["Name"], r["Type"])
for v in r["ResourceRecords"]:
    print(v["Value"])
' "$batch"
}
expect_eq "delegate-dns: 未委任なら変更バッチは CREATE で、output のネームサーバーをすべて載せる" \
  "CREATE gcp-test.example.com NS
ns-cloud-a1.googledomains.com.
ns-cloud-a2.googledomains.com.
ns-cloud-a3.googledomains.com.
ns-cloud-a4.googledomains.com." \
  "$(change_batch_report "$DELEGATE_DNS_OUT" 2>&1)"
# 古い委任があるときは、消してから CREATE させない（その間 NXDOMAIN がキャッシュされる）。
expect_eq "delegate-dns: 古い委任が残っていれば変更バッチは UPSERT" \
  "UPSERT gcp-test.example.com NS
ns-cloud-a1.googledomains.com.
ns-cloud-a2.googledomains.com.
ns-cloud-a3.googledomains.com.
ns-cloud-a4.googledomains.com." \
  "$(change_batch_report "$(run_sut D_DELEG="${TMPWORK}/deleg-stale.txt" -- delegate-dns --dry-run 2>&1)" 2>&1)"

# 案内の Route53 の行を、表示されたまま（行頭の空白・行継続つき）bash に貼って実行する。
# aws は呼ばれた引数を記録するスタブ。list-hosted-zones-by-name の応答は $1（空なら見つからない）。
# $2 が interactive なら対話シェル（bash -i）の標準入力に流す。人が貼るのは対話シェルで、
# ${var:?} がシェルを終わらせず次の行へ進むなど、非対話の bash -c とは止まり方が違う。
# --noediting は readline を外すため。端末の無い env -i ではロケールが無く、日本語やタブを
# readline が補完・編集して壊す（止まり方の検査には readline は関係しない）。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
paste_route53_block() {
  local zone_id="$1" mode="${2:-script}" block bin log
  # shellcheck disable=SC2016  # $( は sed の正規表現のリテラル
  block="$(sed -n '/PARENT_ZONE_ID=\$(aws route53/,/|| echo/p' <<<"$DELEGATE_DNS_OUT")"
  [[ -n "$block" ]] || { echo "案内から Route53 の行を抽出できません"; return 99; }
  bin="$(mktemp -d "${TMPWORK}/aws.XXXXXX")"; log="${bin}/calls"
  cat > "${bin}/aws" <<'AWS'
#!/bin/bash
printf '%s\n' "$*" >> "$AWS_CALL_LOG"
[[ "$2" == "list-hosted-zones-by-name" ]] && printf '%s\n' "$AWS_ZONE_ID"
exit 0
AWS
  chmod +x "${bin}/aws"
  if [[ "$mode" == interactive ]]; then
    env -i PATH="${bin}:/usr/bin:/bin" HOME="$bin" AWS_CALL_LOG="$log" AWS_ZONE_ID="$zone_id" \
      bash --norc --noprofile --noediting -i <<<"$block" >/dev/null 2>&1
    grep -q 'list-hosted-zones-by-name' "$log" 2>/dev/null || echo "対話シェルで案内が実行されていません"
  else
    env -i PATH="${bin}:/usr/bin:/bin" AWS_CALL_LOG="$log" AWS_ZONE_ID="$zone_id" bash -c "$block" 2>&1
    echo "rc=$?"
  fi
  # zone ID が空の呼び出し（--hosted-zone-id の後ろが空）も CHANGE として拾う。対話シェルで
  # :? が止まらなかったときに起きるのがまさにそれなので、[^ ]+ にすると見逃す。
  sed -nE 's/^route53 change-resource-record-sets --hosted-zone-id ([^ ]*) --change-batch (.*)$/\1 \2/p' "$log" 2>/dev/null \
    | python3 -c '
import json, sys
for ln in sys.stdin:
    zone, batch = ln.rstrip("\n").split(" ", 1)
    r = json.loads(batch)["Changes"][0]["ResourceRecordSet"]
    print("CHANGE", zone or "(空)", r["Name"], len(r["ResourceRecords"]))
'
  rm -rf "$bin"
}
expect_eq "delegate-dns: 案内の Route53 の行を貼ると、引いたゾーンに output のネームサーバーを登録する" \
  "rc=0
CHANGE /hostedzone/ZSTUB gcp-test.example.com 4" \
  "$(paste_route53_block /hostedzone/ZSTUB 2>&1)"
check "delegate-dns: 親ゾーンが見つからなければ、貼っても登録していないと伝える" 0 \
  "登録していません: example\.com のホストゾーンが見つからない" \
  paste_route53_block ""
check "delegate-dns: 親ゾーンが見つからないときは登録を呼ばない" 0 '!^CHANGE ' \
  paste_route53_block ""
check "delegate-dns: 対話シェルに貼っても、引いたゾーンに登録する" 0 \
  "^CHANGE /hostedzone/ZSTUB gcp-test\.example\.com 4$" \
  paste_route53_block /hostedzone/ZSTUB interactive
check "delegate-dns: 対話シェルに貼っても、親ゾーンが見つからなければ登録を呼ばない" 0 \
  '!^CHANGE |実行されていません' \
  paste_route53_block "" interactive

# init の進捗が標準出力に出ても、output から組み立てた案内に混ざらない。
check "delegate-dns: init の進捗が案内のドメイン名に混ざらない" 0 "^ +gcp-test\.example\.com  NS$" \
  run_sut GCP_STUB_INIT_NOISE=1 -- delegate-dns --dry-run

# step_main は人の作業（/dev/tty）の後に委任を確かめるので、そこは静的に見る。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
delegation_wait_after_pause() {
  local body pause wait
  body="$(sed -n '/^step_main()/,/^}/p' "${ROOT}/scripts/setup-gcp-test/delegate-dns.sh")"
  pause="$(grep -n 'pause_for_human ' <<<"$body" | head -1 | cut -d: -f1)"
  wait="$(grep -nE '^[[:space:]]+delegation_matches ' <<<"$body" | head -1 | cut -d: -f1)"
  [[ -n "$pause" && -n "$wait" ]] || { echo "pause_for_human（${pause:-無し}）か委任の待ち合わせ（${wait:-無し}）がありません"; return 1; }
  (( wait > pause )) || { echo "委任の待ち合わせが人の作業より前です"; return 1; }
  echo "ORDER_OK"
}
check "delegate-dns: 委任の確認は人が登録した後に待つ" 0 '^ORDER_OK$' \
  delegation_wait_after_pause


echo
echo "=== 30. enable-schedules の夜間停止・起動のスケジュール ==="

# 状態ディレクトリを作る。第 2 引数は schedules.json の中身（GitLab の応答の形、variables 込み）。
sched_dir() {
  local dir="${TMPWORK}/sched-$1"
  rm -rf "$dir"; mkdir -p "$dir"
  printf '%s' "$2" > "${dir}/schedules.json"
  printf '%s' "$dir"
}
# 有効な 3 本（cron・ENV_JOB・CLOUD=gcp・Asia/Tokyo・main が揃ったもの）。説明は照合に使わない。
SCHED_ALL='[
 {"id":1,"description":"a","ref":"refs/heads/main","cron":"0 21 * * 1-5","cron_timezone":"Asia/Tokyo","active":true,"owner":{"username":"sched-owner","state":"active"},"variables":[{"key":"ENV_JOB","value":"stop"},{"key":"CLOUD","value":"gcp"}]},
 {"id":2,"description":"b","ref":"refs/heads/main","cron":"30 21 * * 1-5","cron_timezone":"Asia/Tokyo","active":true,"owner":{"username":"sched-owner","state":"active"},"variables":[{"key":"ENV_JOB","value":"stop"},{"key":"CLOUD","value":"gcp"}]},
 {"id":3,"description":"c","ref":"refs/heads/main","cron":"0 9 * * 1-5","cron_timezone":"Asia/Tokyo","active":true,"owner":{"username":"sched-owner","state":"active"},"variables":[{"key":"ENV_JOB","value":"start"},{"key":"CLOUD","value":"gcp"}]},
 {"id":4,"description":"[AWS test] 環境停止（毎日 21:00 JST）","ref":"refs/heads/main","cron":"0 21 * * *","cron_timezone":"Asia/Tokyo","active":true,"owner":{"username":"sched-owner","state":"active"},"variables":[{"key":"ENV_JOB","value":"stop"}]}
]'
calls() { cat "$1/calls.log" 2>/dev/null; }
# 書き込みが 1 件も無ければ EMPTY、あれば書き込みを出す。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
no_writes() { if [[ -s "$1/calls.log" ]]; then cat "$1/calls.log"; else echo EMPTY; fi; }

d="$(sched_dir empty '[]')"
check "enable-schedules: 無ければ 3 本作って有効にする" 0 "作成して有効にした.*0 9 \* \* 1-5" \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main
# 無効で作り、ENV_JOB → CLOUD の順に付けてから有効にする。CLOUD の無いまま有効になると AWS を止める。
expect_eq "enable-schedules: 無効で作り、変数を 2 つ付けてから有効にする" \
  "POST schedule cron=0 21 * * 1-5 active=False
POST var 9001 ENV_JOB=stop
POST var 9001 CLOUD=gcp
PUT 9001 {\"active\": true}" \
  "$(calls "$d" | head -4)"
check "enable-schedules: 作成は 3 本だけ" 0 "^3$" \
  grep -c "^POST schedule" "${d}/calls.log"
: > "${d}/calls.log"
run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main >/dev/null 2>&1
check "enable-schedules: 揃った状態でもう一度流しても書き込まない" 0 "^EMPTY$" \
  no_writes "$d"

d="$(sched_dir all "$SCHED_ALL")"
check "enable-schedules: 説明が違っても cron・ENV_JOB・CLOUD が揃っていれば登録済みとみなす" 0 "登録済み・有効: 3 c" \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main
check "enable-schedules: 登録済みなら書き込まない" 0 "^EMPTY$" \
  no_writes "$d"
check "enable-schedules: 登録済みのスケジュールの所有者を出す" 0 "登録済み・有効: 1 a（所有者: sched-owner）" \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main
check "enable-schedules: AWS のスケジュール（CLOUD 無し・説明に GCP 無し）には触れず警告もしない" 0 '!: 4 ' \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main

# shellcheck disable=SC2001  # 行単位の正規表現置換（1 件だけ書き換える）
d="$(sched_dir inactive "$(sed 's/"id":2,\(.*\)"active":true/"id":2,\1"active":false/' <<<"$SCHED_ALL")")"
run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main >/dev/null 2>&1
expect_eq "enable-schedules: 無効な 1 本だけを有効にする" \
  "PUT 2 {\"active\": true}" "$(calls "$d")"

d="$(sched_dir tz "$(sed 's/"id":3,\(.*\)Asia\/Tokyo/"id":3,\1UTC/' <<<"$SCHED_ALL")")"
run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main >/dev/null 2>&1
check "enable-schedules: タイムゾーンが tfvars と違えば別物として作る" 0 "^POST schedule cron=0 9 \* \* 1-5" \
  calls "$d"

# 同じ組が 2 本あると停止が二重に走る。消すのは人に任せ、警告だけ出す。
d="$(sched_dir dup "$(python3 -c 'import json,sys; a=json.loads(sys.argv[1]); c=dict(a[0]); c["id"]=7; c["description"]="dup"; print(json.dumps(a+[c]))' "$SCHED_ALL")")"
check "enable-schedules: 同じ組のスケジュールが複数あれば警告する" 0 "同じ組（0 21 \* \* 1-5 stop）のスケジュールが複数あります: 1,7" \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main

# 所有者が blocked だと有効のままでもパイプラインが作られない。完了と言わずに止まる。
# shellcheck disable=SC2001  # 行単位の正規表現置換（1 件だけ書き換える）
d="$(sched_dir owner "$(sed 's/"id":3,\(.*\)"state":"active"/"id":3,\1"state":"blocked"/' <<<"$SCHED_ALL")")"
check "enable-schedules: 所有者が active でないスケジュールを警告する" nonzero "3（c）の所有者 sched-owner が blocked" \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main
check "enable-schedules: 所有者が active でなければ完了と言わない" nonzero '!enable-schedules 完了' \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main

d="$(sched_dir nocloud '[{"id":5,"description":"[GCP test] 環境停止（平日 21:00 JST）","ref":"main","cron":"0 21 * * 1-5","cron_timezone":"Asia/Tokyo","active":true,"variables":[{"key":"ENV_JOB","value":"stop"}]}]')"
check "enable-schedules: 説明に GCP とあるのに CLOUD が無いスケジュールを警告する" 0 "CLOUD=gcp が無い.*: 5 " \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main

# shellcheck disable=SC2001  # 行単位の正規表現置換（1 件だけ書き換える）
d="$(sched_dir extra "$(sed 's/"0 9 \* \* 1-5"/"30 9 * * 1-5"/' <<<"$SCHED_ALL")")"
check "enable-schedules: 一覧に無い GCP のスケジュールを警告する" 0 "一覧に無い GCP のスケジュール.*: 3 c（30 9" \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main

d="$(sched_dir listfail '[]')"; echo list > "${d}/fail"
check "enable-schedules: 一覧を取得できなければ止まる" nonzero "一覧を取得できませんでした" \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main
check "enable-schedules: 一覧を取得できないときは何も書かない" 0 "^EMPTY$" \
  no_writes "$d"

d="$(sched_dir varfail '[]')"; echo var:CLOUD > "${d}/fail"
check "enable-schedules: CLOUD を付けられなければ止まる" nonzero "CLOUD を付けられませんでした.*無効のまま" \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main
check "enable-schedules: CLOUD を付けられなかったスケジュールは無効のまま残る" 0 "^False$" \
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[0]["active"])' "${d}/schedules.json"

d="$(sched_dir full "$(python3 -c 'import json; print(json.dumps([{"id":i,"description":"x","ref":"main","cron":"0 0 * * *","cron_timezone":"UTC","active":True,"variables":[]} for i in range(1,101)]))')")"
# ちょうど 100 件（1 ページの上限）で止まることを見る。書き込みが無いことも見ないと、書いた後の
# 読み直しで 103 件になって同じ文言で止まり、境界の判定を緩めても通ってしまう。
check "enable-schedules: 1 ページで読み切れなければ止まる" nonzero "1 ページで読み切れません" \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main
check "enable-schedules: 1 ページで読み切れないときは何も書かない" 0 "^EMPTY$" \
  no_writes "$d"

# 読み直しの取得が失敗したら、取得の失敗として止まる（空の一覧から「揃っていない」と言わない）。
d="$(sched_dir refetch '[]')"
echo list > "${d}/fail-after-writes"
check "enable-schedules: 書いた後の読み直しを取得できなければ、取得の失敗として止まる" nonzero "一覧を取得できませんでした" \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main
d="$(sched_dir refetch2 '[]')"; echo list > "${d}/fail-after-writes"
check "enable-schedules: 読み直しを取得できないときに「揃っていない」と言わない" nonzero '!登録後も揃っていない' \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main

# 一覧の JSON は標準入力で python に渡す。環境変数で渡すと、macOS は合計 1MB、Linux は 1 本 128KB を
# 超えたところで Argument list too long になる。小さなフィクスチャでは通るので、上限を超える一覧で見る。
# ステップ全体を流すと 1 件ずつの取得に時間がかかる（変異テストで spec を 240 回回す）ため、差分の計算を直接叩く。
python3 -c 'import json; [print(json.dumps({"id":i,"description":"x"*13000,"ref":"main","cron":"0 0 * * *","cron_timezone":"UTC","active":True,"variables":[]})) for i in range(1,91)]' \
  > "${TMPWORK}/sched-big.jsonl"
check "enable-schedules: 一覧の JSON が大きくても差分を計算できる（1 件 13KB × 90 件）" 0 "^create.0 9 \* \* 1-5" \
  run_drv -- enable-schedules plan_schedules_from_file "${TMPWORK}/sched-big.jsonl" Asia/Tokyo

d="$(sched_dir ignore '[]')"; : > "${d}/ignore_activate"
check "enable-schedules: 書いた後に読み直して有効になっていなければ止まる" nonzero "登録後も揃っていない" \
  run_drv GCP_STUB_SCHED_DIR="$d" -- enable-schedules step_main

d="$(sched_dir dry '[]')"
check "enable-schedules --dry-run は作る内容を出して成功する" 0 "DRY.*POST projects/[0-9]+/pipeline_schedules .*0 21" \
  run_sut GCP_STUB_SCHED_DIR="$d" -- enable-schedules --dry-run
check "enable-schedules --dry-run は書き込まない" 0 "^EMPTY$" \
  no_writes "$d"

check "enable-schedules: PAT が無ければ止まる" nonzero "TF_HTTP_PASSWORD が未設定" \
  run_sut TF_HTTP_PASSWORD= -- enable-schedules

# ジョブは Runner VM の上で動くので、停止のジョブは VM の停止より前に終わり、起動のジョブは VM の
# 起動より後に始まらなければならない。時刻はスクリプト・tfvars・CI の timeout の 3 か所にあるため、
# どれか 1 つだけ変えたら落とす。見込む遅れと所要時間は次のとおり。
#   VM_DELAY    インスタンススケジュールは最大 15 分遅れて動く（公式）。起動側だけに効く
#   SCHED_DELAY GitLab のスケジュールは定刻から遅れて始まる（実測で 10〜11 分）
#   STOP_JOB    env:stop:gcp の所要（同日の実測で 8 分）
# 停止の各回は「定刻 + SCHED_DELAY + STOP_JOB」が VM の停止までに収まること。1 回目が timeout まで
# 粘った場合も、待たされた 2 回目（同じ resource_group）が VM の停止までに終わること。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
schedules_fit_instance_schedule() {
  local desired vm_start vm_stop body stop_timeout
  desired="$(run_drv -- enable-schedules desired_schedules)" || { echo "desired_schedules を読めない"; return 1; }
  body="$(awk '/^env:stop:gcp:/ { inj = 1; next } inj && /^[^[:space:]#]/ { inj = 0 } inj' "$CI_FILE")"
  [[ -n "$body" ]] || { echo "env:stop:gcp が見つからない"; return 1; }
  stop_timeout="$(sed -nE 's/^[[:space:]]+timeout:[[:space:]]*([0-9]+)m[[:space:]]*$/\1/p' <<<"$body")"
  [[ -n "$stop_timeout" ]] || { echo "env:stop:gcp に「timeout: <分>m」が無い"; return 1; }
  vm_start="$(run_drv -- verify-runner tfvars_value "${INFRA_DIR}/terraform.tfvars" instance_schedule.start)" \
    || { echo "instance_schedule.start を読めない"; return 1; }
  vm_stop="$(run_drv -- verify-runner tfvars_value "${INFRA_DIR}/terraform.tfvars" instance_schedule.stop)" \
    || { echo "instance_schedule.stop を読めない"; return 1; }
  DESIRED="$desired" VM_START="$vm_start" VM_STOP="$vm_stop" STOP_TIMEOUT="$stop_timeout" python3 -c '
import os, re, sys
def parse(c):
    m = re.fullmatch(r"(\d+) (\d+) \* \* (\S+)", c)
    if not m: sys.exit("cron を読めない: " + c)
    return int(m.group(2)) * 60 + int(m.group(1)), m.group(3)
vs, vs_days = parse(os.environ["VM_START"]); ve, ve_days = parse(os.environ["VM_STOP"])
rows = [l.split("\t") for l in os.environ["DESIRED"].splitlines() if l]
if sorted(r[1] for r in rows) != ["start", "stop", "stop"]: sys.exit("stop 2 本・start 1 本ではない")
VM_DELAY, SCHED_DELAY, STOP_JOB = 15, 15, 10
timeout = int(os.environ["STOP_TIMEOUT"])
bad = []
for cron, job, _ in rows:
    t, days = parse(cron)
    if job == "start" and (t < vs + VM_DELAY or days != vs_days):
        bad.append("起動 %s が VM の起動 %s の %d 分後より前か、曜日が違う" % (cron, os.environ["VM_START"], VM_DELAY))
    if job == "stop" and (t + SCHED_DELAY + STOP_JOB > ve or ve_days not in ("*", days)):
        bad.append("停止 %s が VM の停止 %s までに終わらない（遅れ %d 分 + 所要 %d 分）か、VM が止まらない曜日がある"
                   % (cron, os.environ["VM_STOP"], SCHED_DELAY, STOP_JOB))
first = min(parse(r[0])[0] for r in rows if r[1] == "stop")
if first + SCHED_DELAY + timeout + STOP_JOB > ve:
    bad.append("env:stop:gcp の timeout %d 分では、1 回目が打ち切られた後の 2 回目が VM の停止 %s までに終わらない"
               % (timeout, os.environ["VM_STOP"]))
if bad: sys.exit("\n".join(bad))
print("FITS")
'
}
check "enable-schedules: スケジュールの時刻が tfvars のインスタンススケジュールと CI の timeout に噛み合う" 0 '^FITS$' \
  schedules_fit_instance_schedule

echo
echo "=== 31. init-vault / apply-kubernetes-ci の受け渡し ==="

# k8s 層の apply は人（init-vault）と CI（apply-kubernetes-ci）に渡す。どちらも
# 「済んでいたら飛ばす」「済んでいなければ手順を出して待つ」「終わったら state で確かめる」。
# 判定に使う state アドレスと CI のジョブ名は写しなので、写し元と照合する。
K8S_MAIN="${K8S_DIR}/main.tf"
cat > "${TMPWORK}/state-k8s-first.txt" <<'STATE'
module.kubernetes_vault.helm_release.this[0]
module.gcp_vault_auth.vault_gcp_auth_backend.gcp[0]
module.gcp_vault_auth.vault_gcp_auth_backend_role.operator[0]
STATE
cat > "${TMPWORK}/state-k8s-full.txt" <<'STATE'
module.kubernetes_vault.helm_release.this[0]
module.gcp_vault_auth.vault_gcp_auth_backend.gcp[0]
module.kubernetes_scalardb.helm_release.this[0]
module.kubernetes_keycloak.helm_release.this[0]
module.kubernetes_monitoring.helm_release.alloy[0]
module.kubernetes_monitoring.helm_release.node_exporter[0]
google_dns_record_set.kong[0]
STATE
grep -v alloy "${TMPWORK}/state-k8s-full.txt" > "${TMPWORK}/state-k8s-no-alloy.txt"

# Recovery Key の Secret（init-vault ⑥）。既定は保管済み。名前が違えば失敗にする（名前の写し間違いを拾う）。
# shellcheck disable=SC2016  # スタブ本体に書く $4 / ${...} はスタブの実行時に展開させる
write_gcloud_stub '  "secrets versions list")
    [[ "$4" == my-infra-test-vault-recovery-keys ]] || { echo "stub: unexpected secret $4" >&2; exit 3; }
    keys="${GCP_STUB_RECOVERY_KEYS:-stored}"
    # GCP_STUB_RECOVERY_KEYS_AFTER を渡すと、2 回目以降の呼び出しはそちらを返す（人が ⑥ を流した後）。
    if [[ -n "${GCP_STUB_RECOVERY_KEYS_AFTER:-}" ]]; then
      if [[ -e "${GCP_STUB_RECOVERY_SEEN:?}" ]]; then keys="$GCP_STUB_RECOVERY_KEYS_AFTER"; else : > "$GCP_STUB_RECOVERY_SEEN"; fi
    fi
    # GCP_STUB_RECOVERY_KEYS_SEQ は呼び出し順に返す（尽きたら最後の値）。3 段以上の推移を再現する。
    if [[ -n "${GCP_STUB_RECOVERY_KEYS_SEQ:-}" ]]; then
      n=$(( $(cat "${GCP_STUB_RECOVERY_SEEN:?}" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$GCP_STUB_RECOVERY_SEEN"
      read -ra seq <<<"$GCP_STUB_RECOVERY_KEYS_SEQ"
      (( n <= ${#seq[@]} )) || n=${#seq[@]}
      keys="${seq[n-1]}"
    fi
    # 出力は実物の形（実測）。版番号<TAB>作成時刻（UTC）、新しい順。0 件は stdout が空で stderr に WARNING。
    # stored は今の Vault の PD（既定 T09:31:39Z）より後、old は前の環境の版。
    # disabled は版が全部 disabled。--filter="state=ENABLED" があれば 0 件と同じ、無ければ版を返す（実測）。
    # 返す版は今の Vault の PD より後の作成時刻にする（filter を外す退行で「保管済み」と数えさせ、検知させる）。
    # --sort-by=~createTime が付いていれば新しい順、無ければ古い順に返す（並びに頼る退行を落とすため）。
    ordered() { if [[ "$*" == *"--sort-by=~createTime"* ]]; then cat; else awk "{ l[NR] = \$0 } END { for (i = NR; i >= 1; i--) print l[i] }"; fi; }
    case "$keys" in
      twonew)   printf "3\t2026-10-09T10:00:00Z\n2\t2026-10-09T09:41:02Z\n" | ordered "$@" ;;
      stored)   printf "2\t2026-10-09T09:41:02Z\n" ;;
      old)      printf "1\t2026-09-16T01:44:36Z\n" ;;
      stored2)  printf "2\t2026-10-09T09:41:02Z\n1\t2026-09-16T01:44:36Z\n" ;;
      empty)    echo "WARNING: The following filter keys were not present in any resource : state" >&2 ;;
      disabled)
        if [[ "$*" == *"state=ENABLED"* ]]; then
          echo "WARNING: The following filter keys were not present in any resource : state" >&2
        else printf "1\t2026-10-09T09:41:02Z\n"; fi ;;
      notfound) echo "ERROR: (gcloud.secrets.versions.list) NOT_FOUND: Secret [projects/1/secrets/my-infra-test-vault-recovery-keys] not found. This command is authenticated as stub@example.com which is the active account specified by the [core/account] property." >&2; exit 1 ;;
      denied)   echo "ERROR: (gcloud.secrets.versions.list) PERMISSION_DENIED: Permission denied." >&2; exit 1 ;;
    esac
    exit 0 ;;
  "secrets versions access")
    # Recovery Key の中身。既定は 44 文字 × 5 行（実測の形）。
    k=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA+
    case "${GCP_STUB_RECOVERY_BODY:-good}" in
      good)   printf "%s\n" "$k" "$k" "$k" "$k" "$k" ;;
      joined) printf "%s\n" "$k" "$k" "$k$k" "$k" ;;
      four)   printf "%s\n" "$k" "$k" "$k" "$k" ;;
      prefix) printf "Recovery Key %s: %s\n" 1 "$k" 2 "$k" 3 "$k" 4 "$k" 5 "$k" ;;
      denied) echo "ERROR: (gcloud.secrets.versions.access) PERMISSION_DENIED" >&2; exit 1 ;;
    esac
    exit 0 ;;'

check "init-vault: GCP auth method が state にあれば真" 0 '^TRUE$' \
  run_drv -- init-vault verdict vault_auth_applied "$(cat "${TMPWORK}/state-k8s-first.txt")"
check "init-vault: Vault の Pod だけ（-target の途中）なら偽" 0 '^FALSE$' \
  run_drv -- init-vault verdict vault_auth_applied "module.kubernetes_vault.helm_release.this[0]"
check "init-vault: role だけでは GCP auth method と見なさない（前方一致にしない）" 0 '^FALSE$' \
  run_drv -- init-vault verdict vault_auth_applied "module.gcp_vault_auth.vault_gcp_auth_backend_role.operator[0]"

check "init-vault: 初期化済みなら案内せずに次へ進む" 0 "Vault は初期化済み" \
  run_sut GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault
check "init-vault: 初期化済みなら手順を出さない" 0 '!手動作業が必要' \
  run_sut GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault
check "init-vault: state を読めなければ未初期化とは言わない" nonzero "state list（.*）の取得に失敗しました" \
  run_sut -- init-vault
check "init-vault: init が失敗したらその旨で止まる" nonzero "terraform init（.*）に失敗しました" \
  run_sut GCP_STUB_INIT_RC=1 GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault
check "init-vault: PAT 未設定なら環境変数の不足として止まる" nonzero "TF_HTTP_PASSWORD" \
  run_sut TF_HTTP_PASSWORD= -- init-vault
check "init-vault: GitLab のユーザー名が未設定なら案内を出さずに止まる（貼ると backend の認証が通らない）" nonzero "GITLAB_USERNAME" \
  run_sut GITLAB_USERNAME= GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-vault-only.txt" -- init-vault --dry-run
check "init-vault --dry-run でも初期化済みなら案内しない（state は読む）" 0 "Vault は初期化済み" \
  run_sut GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault --dry-run

# ④ が済んでいても ⑥（Recovery Key の保管）が抜けていることがある。版は値を読まずに数える。
check "init-vault: Recovery Key の Secret に版があれば stored" 0 '^stored$' \
  run_drv -- init-vault recovery_keys_state
check "init-vault: 版が無ければ missing（stderr の警告を版と数えない）" 0 '^missing$' \
  run_drv GCP_STUB_RECOVERY_KEYS=empty -- init-vault recovery_keys_state
check "init-vault: 版が全部 disabled なら missing（disabled の版を保管済みと数えない）" 0 '^missing$' \
  run_drv GCP_STUB_RECOVERY_KEYS=disabled -- init-vault recovery_keys_state
check "init-vault: Secret が無い（NOT_FOUND）も missing" 0 '^missing$' \
  run_drv GCP_STUB_RECOVERY_KEYS=notfound -- init-vault recovery_keys_state
check "init-vault: 権限エラーは missing と言わずに失敗する" nonzero 'PERMISSION_DENIED' \
  run_drv GCP_STUB_RECOVERY_KEYS=denied -- init-vault recovery_keys_state
# 前の環境の版（今の Vault の PD より前）は今の Recovery Key ではない。初期化済みの経路でも同じ基準で見る。
check "init-vault: 前の環境の版だけなら missing" 0 '^missing$' \
  run_drv GCP_STUB_RECOVERY_KEYS=old -- init-vault recovery_keys_state
check "init-vault: 初期化済みでも前の環境の版だけなら済みと言わない" 0 '!Recovery Key も版' \
  run_sut GCP_STUB_RECOVERY_KEYS=old GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault --dry-run
check "init-vault: 初期化済みでも前の環境の版だけなら ⑥ を案内し、その版の無効化を出す" 0 'versions disable 1 --secret=my-infra-test-vault-recovery-keys' \
  run_sut GCP_STUB_RECOVERY_KEYS=old GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault --dry-run
check "init-vault: 初期化済みでも版の中身が違えば済みと言わない" 0 '中身が違います' \
  run_sut GCP_STUB_RECOVERY_BODY=joined GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault --dry-run
# 入れ直しだけを案内すると、壊れた版が ENABLED のまま残る。
check "init-vault: 初期化済みで版の中身が違えば、その版の無効化を案内する" 0 'versions disable 2 --secret=my-infra-test-vault-recovery-keys' \
  run_sut GCP_STUB_RECOVERY_BODY=joined GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault --dry-run
# 形が違うだけなら貼った中身はその版に残っている。「Vault を作り直す」まで案内すると、要らないのに
# Vault のデータを捨てる方へ進ませる。作り直しを案内するのは版が無いときだけ。
check "init-vault: 初期化済みで版の中身が違うだけなら Vault の作り直しを案内しない" 0 '!Vault を作り直す' \
  run_sut GCP_STUB_RECOVERY_BODY=joined GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault --dry-run
check "init-vault: 初期化済みで版の中身が違えば、作り直しは要らないと言う" 0 'Vault の作り直しは要らない' \
  run_sut GCP_STUB_RECOVERY_BODY=joined GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault --dry-run
# Recovery Key を画面とスクロールバックに出さない（管理者パスワードと同じく pbcopy に渡す）。
check "init-vault: 版の中身が違えば、無効化の前に中身をクリップボードに取るコマンドを出す" 0 'versions access 2 --secret=my-infra-test-vault-recovery-keys --project=my-infra-test \| pbcopy$' \
  run_sut GCP_STUB_RECOVERY_BODY=joined GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault --dry-run
check "init-vault: 初期化済みで今の版が無ければ、控えが無いときの作り直しを案内する" 0 'Vault を作り直す' \
  run_sut GCP_STUB_RECOVERY_KEYS=old GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault --dry-run
# 初回の経路も同じ。中断して流し直すと、② の後に貼り間違えた版が残っている。
check "init-vault: 初回の経路でも、今の版の中身が違えばその版の無効化を案内する" 0 'versions disable 2 --secret=my-infra-test-vault-recovery-keys' \
  run_sut GCP_STUB_RECOVERY_BODY=joined GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-vault-only.txt" -- init-vault --dry-run
check "init-vault: 初回の経路で今の版の中身が合っていれば無効化を案内しない" 0 '!versions disable 2 --secret' \
  run_sut GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-vault-only.txt" -- init-vault --dry-run
# Vault の PD がまだ無い（② の前）なら、今の Vault の Recovery Key はまだ無い。有効な版は全部前のもの。
# 同じクラスタで Vault のデータだけを作り直したときも、PD が新しくなるので前の版を数えない。
check "init-vault: Vault の PD がまだ無ければ有効な版を保管済みと数えない" 0 '^missing$' \
  run_drv GCP_STUB_VAULT_DISK=none -- init-vault recovery_keys_state
check "init-vault: Vault の PD がまだ無ければ有効な版の無効化を案内する" 0 'versions disable 2 --secret=my-infra-test-vault-recovery-keys' \
  run_sut GCP_STUB_VAULT_DISK=none GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-vault-only.txt" -- init-vault --dry-run
check "init-vault: 今のクラスタに同じ PVC の PD が 2 つなら止める（どれが今の Vault か分からない）" nonzero 'PD が今のクラスタに 2 個あります' \
  run_drv GCP_STUB_VAULT_DISK=two -- init-vault recovery_keys_state
check "init-vault: PD が 2 つで止まるときは名前とゾーンを出して消し方を案内する" nonzero 'pvc-cur2.*asia-northeast1-a' \
  run_drv GCP_STUB_VAULT_DISK=two -- init-vault recovery_keys_state
# 前の環境の孤児の PD（今のクラスタより前）は今の Vault ではない。取り違えると前の版を保管済みと数える。
check "init-vault: 前の環境の孤児の PD だけなら、有効な版を保管済みと数えない" 0 '^missing$' \
  run_drv GCP_STUB_VAULT_DISK=orphan -- init-vault recovery_keys_state
check "init-vault: 孤児の PD と今の PD があれば今の PD で切る" 0 '^stored$' \
  run_drv GCP_STUB_VAULT_DISK=orphan_plus -- init-vault recovery_keys_state
# ② の後で PD が無いのに今の時刻を返すと、⑥ を流しても「有効な版が無い」と言い続けて抜けられない。
check "init-vault: ② の後（初期化済み）なのに Vault の PD が無ければ止める" nonzero 'PD が今のクラスタに見つかりません' \
  run_sut GCP_STUB_VAULT_DISK=none GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault --dry-run
check "init-vault: クラスタの作成時刻が読めない形なら止める" nonzero '作成時刻の形が想定と違います' \
  run_drv GCP_STUB_CLUSTER_CREATED=garbage -- init-vault recovery_keys_state

# Vault の PVC 名と namespace は Terraform の Vault モジュールの写し。改名で PD を見失わないよう突き合わせる。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
vault_pvc_names_match() {
  local tf="${ROOT}/terraform/modules/kubernetes/vault/main.tf" iv="${ROOT}/scripts/setup-gcp-test/init-vault.sh" ns rel ivns ivpvc
  ns="$(sed -nE 's/^[[:space:]]+namespace[[:space:]]*=[[:space:]]*"([^"]+)"$/\1/p' "$tf" | head -n 1)"
  rel="$(awk '/^resource "helm_release" "this"/ { inb = 1 } inb && /^[[:space:]]+name[[:space:]]*=/ { gsub(/.*= *"|".*/, ""); print; exit }' "$tf")"
  ivns="$(sed -nE 's/^readonly VAULT_NAMESPACE="([^"]+)"$/\1/p' "$iv")"
  ivpvc="$(sed -nE 's/^readonly VAULT_PVC="([^"]+)"$/\1/p' "$iv")"
  [[ -n "$ns" && -n "$rel" && -n "$ivns" && -n "$ivpvc" ]] || { echo "値を読めません: tf ns=[$ns] release=[$rel] / init-vault ns=[$ivns] pvc=[$ivpvc]"; return 1; }
  [[ "$ns" == "$ivns" && "data-${rel}-0" == "$ivpvc" ]] || { echo "食い違い: tf ${ns}/data-${rel}-0 / init-vault ${ivns}/${ivpvc}"; return 1; }
  echo "PVC_NAMES_OK"
}
check "init-vault の Vault の PVC 名と namespace が Terraform の Vault モジュールと一致する" 0 '^PVC_NAMES_OK$' vault_pvc_names_match
check "init-vault: PD を読めなければ止める（前の環境の版と見分けられない）" nonzero 'PD の作成時刻を読めませんでした' \
  run_drv GCP_STUB_VAULT_DISK=denied -- init-vault recovery_keys_state
check "init-vault: ④ 済みでも Recovery Key が無ければ済みと言わない" 0 '!Recovery Key も保管済み' \
  run_sut GCP_STUB_RECOVERY_KEYS=empty GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault --dry-run
check "init-vault: ④ 済みで Recovery Key が無ければ ⑥ だけを案内する" 0 "versions add my-infra-test-vault-recovery-keys" \
  run_sut GCP_STUB_RECOVERY_KEYS=notfound GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault --dry-run
check "init-vault: ⑥ だけの案内では Vault を初期化させない" 0 '!vault operator init' \
  run_sut GCP_STUB_RECOVERY_KEYS=empty GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault --dry-run
check "init-vault: Secret の版を取得できなければ保管済みとも未保管とも言わない" nonzero "版を取得できませんでした" \
  run_sut GCP_STUB_RECOVERY_KEYS=denied GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- init-vault --dry-run

# 案内は「未初期化」の state（Vault の Pod だけ）で出す。--dry-run でも state は読む。
printf 'module.kubernetes_vault.helm_release.this[0]\n' > "${TMPWORK}/state-k8s-vault-only.txt"
INIT_VAULT_OUT="$(run_sut GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-vault-only.txt" -- init-vault --dry-run 2>&1)"
check "init-vault --dry-run は人間の作業を待たない" 0 "人間の作業を待たずに進む" \
  printf '%s\n' "$INIT_VAULT_OUT"
check "init-vault: 全体の apply は 2 つの -var で外して案内する" 0 \
  "terraform apply -var kong_wildcard_record_enabled=false -var vault_consumers_enabled=false" \
  printf '%s\n' "$INIT_VAULT_OUT"
check "init-vault: 最初は Vault の Pod だけを -target で立てさせる" 0 \
  "terraform apply -target=module.kubernetes_vault.helm_release.this$" \
  printf '%s\n' "$INIT_VAULT_OUT"
check "init-vault: backend は k8s 層の state を指す" 0 "TF_HTTP_ADDRESS=.*/terraform/state/gcp-test-k8s$" \
  printf '%s\n' "$INIT_VAULT_OUT"
check "init-vault: infra state の参照は infra 層の state を指す" 0 "TF_VAR_tf_state_address=.*/terraform/state/gcp-test-infra$" \
  printf '%s\n' "$INIT_VAULT_OUT"
# root token と PAT を引数や export の右辺に書かせると、シェル履歴に残る。
check "init-vault: root token は read -rs で受けさせる" 0 "read -rs TF_VAR_vault_bootstrap_token" \
  printf '%s\n' "$INIT_VAULT_OUT"
check "init-vault: PAT を export の右辺に書かせない" 0 '!export TF_HTTP_PASSWORD=' \
  printf '%s\n' "$INIT_VAULT_OUT"
# terraform_remote_state の config は state に平文で残る。渡すと PAT が k8s 層の state に書かれる。
check "init-vault: TF_VAR_tf_state_password を渡させない（PAT が state に残る）" 0 '!export TF_VAR_tf_state_password' \
  printf '%s\n' "$INIT_VAULT_OUT"
check "init-vault: ⑤ の後始末で backend の PAT も unset させる" 0 "unset TF_VAR_vault_bootstrap_token TF_HTTP_PASSWORD" \
  printf '%s\n' "$INIT_VAULT_OUT"
check "init-vault: Recovery Key は Secret Manager の決まった名前に入れさせる" 0 \
  "versions add my-infra-test-vault-recovery-keys" \
  printf '%s\n' "$INIT_VAULT_OUT"

# ① の export を案内どおり貼ったときに、backend の書き込み先とロック先が同じ state を指すか。
# 文字列が出ているかだけを見ると、ロック先だけ別の state を指す並べ方（1 つの export で直前の
# 変数を参照する等）でも通ってしまう。
init_vault_paste_report() {
  local lines
  lines="$(sed -nE 's/^[[:space:]]+(export TF_(HTTP|VAR)_[A-Za-z_]+=.*)$/\1/p' <<<"$INIT_VAULT_OUT")"
  [[ -n "$lines" ]] || { echo "export の行を拾えない"; return; }
  env -i PATH="$PATH" TF_HTTP_PASSWORD=pat bash --norc --noprofile -c "set -u
${lines}
[[ \"\$TF_HTTP_LOCK_ADDRESS\" == \"\$TF_HTTP_ADDRESS/lock\" && \"\$TF_HTTP_UNLOCK_ADDRESS\" == \"\$TF_HTTP_ADDRESS/lock\" ]] || { echo LOCK_MISMATCH; exit; }
[[ \"\$TF_HTTP_ADDRESS\" == */gcp-test-k8s && \"\$TF_VAR_tf_state_address\" == */gcp-test-infra ]] || { echo STATE_MISMATCH; exit; }
[[ -z \"\${TF_VAR_tf_state_password+set}\" && \"\$TF_HTTP_LOCK_METHOD\" == POST && \"\$TF_HTTP_UNLOCK_METHOD\" == DELETE ]] || { echo VALUE_MISMATCH; exit; }
echo CONSISTENT" 2>&1
}
expect_eq "init-vault: ① の export を貼るとロック先と infra 参照が正しい state を指す" "CONSISTENT" "$(init_vault_paste_report)"

# 人が Enter を押した後の確かめ。答えは 1 行 1 回答（Enter は空行）。印のファイルは毎回作り直す。
answers() { printf '%s\n' "$@" > "${TMPWORK}/answers.txt"; }
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_after_enter() {
  local step="$1"; shift
  rm -f "${TMPWORK}/state.seen" "${TMPWORK}/keys.seen"
  run_drv SPEC_ANSWERS="${TMPWORK}/answers.txt" GCP_STUB_STATE_SEEN="${TMPWORK}/state.seen" \
    GCP_STUB_RECOVERY_SEEN="${TMPWORK}/keys.seen" "$@" -- "$step" step_main_answering
}
VAULT_ONLY="${TMPWORK}/state-k8s-vault-only.txt"
FIRST="${TMPWORK}/state-k8s-first.txt"

# ⑥ が済んだ = 案内の後に版が入った（empty → stored）。
SIXTH_DONE=(GCP_STUB_RECOVERY_KEYS=empty GCP_STUB_RECOVERY_KEYS_AFTER=stored)
answers "" y
check "init-vault（Enter の後）: ④ と ⑥ が済み、⑤ に y と答えれば完了" 0 "init-vault 完了" \
  run_after_enter init-vault "${SIXTH_DONE[@]}" GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"
answers "" n y
check "init-vault（Enter の後）: ⑤ に y 以外と答えたら聞き直す" 0 "⑤ を流してから y を入力してください" \
  run_after_enter init-vault "${SIXTH_DONE[@]}" GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"
answers "" n
check "init-vault（Enter の後）: ⑤ に y と答えるまで完了と言わない" nonzero '!init-vault 完了' \
  run_after_enter init-vault "${SIXTH_DONE[@]}" GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"

# 版の中身の形。値は出さずに行数と形だけを見る（以前、2 つの鍵が 1 行につながった）。
answers "" y
check "init-vault（Enter の後）: 版の中身が 5 個の形なら保管済みと言う" 0 "5 個の形で保管されています" \
  run_after_enter init-vault "${SIXTH_DONE[@]}" GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"
check "init-vault（Enter の後）: 2 つの鍵が 1 行につながっていたら待ち直す" nonzero "長さが揃っていません" \
  run_after_enter init-vault "${SIXTH_DONE[@]}" GCP_STUB_RECOVERY_BODY=joined GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"
check "init-vault（Enter の後）: 鍵が足りなければ行数を言って待ち直す" nonzero "行数が 4 です" \
  run_after_enter init-vault "${SIXTH_DONE[@]}" GCP_STUB_RECOVERY_BODY=four GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"
check "init-vault（Enter の後）: 「Recovery Key 1:」ごと貼ったら base64 でないと言う" nonzero "base64 でない行があります" \
  run_after_enter init-vault "${SIXTH_DONE[@]}" GCP_STUB_RECOVERY_BODY=prefix GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"
check "init-vault（Enter の後）: 形が違えば無効化のコマンドを出す" nonzero "versions disable 2 --secret=my-infra-test-vault-recovery-keys" \
  run_after_enter init-vault "${SIXTH_DONE[@]}" GCP_STUB_RECOVERY_BODY=joined GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"
check "init-vault（Enter の後）: 形が違えば、無効化の前に中身をクリップボードに取るコマンドも出す" nonzero "versions access 2 --secret=my-infra-test-vault-recovery-keys --project=my-infra-test \| pbcopy$" \
  run_after_enter init-vault "${SIXTH_DONE[@]}" GCP_STUB_RECOVERY_BODY=joined GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"
# 今の Vault の版が 2 つあるときは新しいほうを見る。並びを gcloud の既定に頼ると古いほうを見る。
check "init-vault（Enter の後）: 今の版が 2 つなら新しい版の形を見る" nonzero "版 3 の中身が違います" \
  run_after_enter init-vault GCP_STUB_RECOVERY_KEYS=empty GCP_STUB_RECOVERY_KEYS_AFTER=twonew GCP_STUB_RECOVERY_BODY=joined GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"
check "init-vault（Enter の後）: 中身を読めなければ形が違うとは言わずに止まる" nonzero "読めませんでした。形は確かめられていません" \
  run_after_enter init-vault "${SIXTH_DONE[@]}" GCP_STUB_RECOVERY_BODY=denied GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"

# 前の環境の版（1）が有効なまま残っている建て直し（実際にあった形）。
# 1 は今の Vault の Recovery Key ではないので、案内の後に入った版だけを保管済みと数える。
answers "" y
check "init-vault（Enter の後）: 前の環境の版に加えて新しい版が入れば完了" 0 "init-vault 完了" \
  run_after_enter init-vault GCP_STUB_RECOVERY_KEYS_SEQ="old stored2" GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"
check "init-vault（Enter の後）: 前の環境の版しか無ければ保管済みと数えない" nonzero "有効な版がありません。⑥ を流してから Enter" \
  run_after_enter init-vault GCP_STUB_RECOVERY_KEYS=old GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"
OLD_KEYS_OUT="$(run_sut GCP_STUB_RECOVERY_KEYS=old GCP_STUB_STATE_LIST="$VAULT_ONLY" -- init-vault --dry-run 2>&1)"
check "init-vault: 前の環境の版が残っていれば無効化を案内する" 0 "gcloud secrets versions disable 1 --secret=my-infra-test-vault-recovery-keys" \
  printf '%s\n' "$OLD_KEYS_OUT"
check "init-vault: Secret が残っていれば create を案内しない（ALREADY_EXISTS で落ちる）" 0 '!gcloud secrets create' \
  printf '%s\n' "$OLD_KEYS_OUT"
NEW_KEYS_OUT="$(run_sut GCP_STUB_RECOVERY_KEYS=notfound GCP_STUB_STATE_LIST="$VAULT_ONLY" -- init-vault --dry-run 2>&1)"
check "init-vault: Secret が無ければ create から案内する" 0 "gcloud secrets create my-infra-test-vault-recovery-keys" \
  printf '%s\n' "$NEW_KEYS_OUT"
check "init-vault: Secret が無ければ無効化は案内しない" 0 '!versions disable' \
  printf '%s\n' "$NEW_KEYS_OUT"
check "init-vault: Secret を読めなければ案内を出さずに止まる" nonzero "を読めませんでした" \
  run_sut GCP_STUB_RECOVERY_KEYS=denied GCP_STUB_STATE_LIST="$VAULT_ONLY" -- init-vault --dry-run
# ② は Vault の前に Kyverno・Kong Operator・ESO を作り、Vault の Ready は待たずに終わる（OnDelete。実測）。
# ② の途中で ③ を始めると namespace vault が無く port-forward が落ちる。
check "init-vault: ③ は ② が終わってから始めるよう案内する（② は初期化を待たずに終わる）" 0 '③ 【ローカル PC・端末 B と C】② が終わってから' \
  printf '%s\n' "$NEW_KEYS_OUT"
answers "" y
check "init-vault（Enter の後）: ④ が済んでいなければ待ち直す（-target のまま。完了と言わない）" nonzero "GCP auth method（module.gcp_vault_auth）が .* にありません.*④を終えてから Enter" \
  run_after_enter init-vault GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$VAULT_ONLY"
check "init-vault（Enter の後）: ⑥ の版が無ければ待ち直す（再実行させない）" nonzero "有効な版がありません。⑥ を流してから Enter" \
  run_after_enter init-vault GCP_STUB_RECOVERY_KEYS=empty GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"
check "init-vault（Enter の後）: ⑥ の版が入るまで ⑤ を聞かない" nonzero '!⑤ で root token を revoke' \
  run_after_enter init-vault GCP_STUB_RECOVERY_KEYS=empty GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"
# ⑥ を飛ばして止まった後に再実行すると、冒頭の判定で済みに見えて ⑤ が聞かれなくなる。待ち直して ⑤ まで通す。
answers "" "" y
check "init-vault（Enter の後）: ⑥ を待ち直した後、⑤ に y と答えれば完了" 0 "init-vault 完了" \
  run_after_enter init-vault GCP_STUB_RECOVERY_KEYS_SEQ="empty empty stored" GCP_STUB_STATE_LIST="$VAULT_ONLY" GCP_STUB_STATE_LIST_AFTER="$FIRST"
answers "" y
check "init-vault（Enter の後）: ⑥ だけの案内の後、版が入り ⑤ に y と答えれば完了" 0 "init-vault 完了" \
  run_after_enter init-vault GCP_STUB_RECOVERY_KEYS=empty GCP_STUB_RECOVERY_KEYS_AFTER=stored GCP_STUB_STATE_LIST="$FIRST"
answers ""
check "init-vault（Enter の後）: ⑥ だけの案内の後も ⑤ を聞く（y まで完了と言わない）" nonzero '!init-vault 完了' \
  run_after_enter init-vault GCP_STUB_RECOVERY_KEYS=empty GCP_STUB_RECOVERY_KEYS_AFTER=stored GCP_STUB_STATE_LIST="$FIRST"
check "init-vault（Enter の後）: ⑥ だけの案内の後、⑤ を聞く" nonzero '⑤ で root token を revoke' \
  run_after_enter init-vault GCP_STUB_RECOVERY_KEYS=empty GCP_STUB_RECOVERY_KEYS_AFTER=stored GCP_STUB_STATE_LIST="$FIRST"
check "init-vault（Enter の後）: ⑥ だけの案内の後も版が無ければ待ち直す" nonzero "有効な版がありません。⑥ を流してから Enter" \
  run_after_enter init-vault GCP_STUB_RECOVERY_KEYS=empty GCP_STUB_STATE_LIST="$FIRST"

# 案内する -var が k8s root に実在するか。変数名を変えたのに案内だけ古いと、
# 「Value for undeclared variable」で手順 3 が必ず落ちる。
k8s_var_report() {
  local vars v missing=""
  vars="$(grep -oE -- '-var [a-z_]+=' <<<"$INIT_VAULT_OUT" | sed -E 's/^-var ([a-z_]+)=$/\1/' | sort -u)"
  [[ -n "$vars" ]] || { echo "-var を 1 件も拾えない"; return; }
  for v in $vars; do
    grep -qE "^variable \"${v}\"" "${K8S_DIR}/variables.tf" || missing+="${v} "
  done
  echo "${missing:-全件あり}"
}
expect_eq "init-vault が案内する -var は k8s root の variables.tf に全件ある" "全件あり" "$(k8s_var_report)"

# 手元で TF_VAR_tf_state_password を渡さない前提は、k8s root の config が空を null に倒して
# TF_HTTP_PASSWORD に任せること。素の var 参照に戻すと、渡さない手元の apply が 401 で落ちる
# か、渡させる手順に戻って PAT が state に残る。
check "k8s root: infra state を読むトークンは空なら null（TF_HTTP_PASSWORD に任せる）" 0 \
  '^    password = var\.tf_state_password != "" \? var\.tf_state_password : null$' \
  cat "$K8S_MAIN"
check "k8s root: tf_state_password は手元で渡さなくてよい（default が空）" 0 'default *= ""' \
  sed -n '/^variable "tf_state_password"/,/^}/p' "${K8S_DIR}/variables.tf"

# GCP auth method の判定アドレスの写し元。module 名と resource 名（count 付き）。
check "init-vault の判定アドレスの module 名が k8s root にある" 0 '^module "gcp_vault_auth"' \
  cat "$K8S_MAIN"
check "init-vault の判定アドレスの resource 名が modules/gcp/vault-auth にある" 0 '^resource "vault_gcp_auth_backend" "gcp"' \
  cat "${ROOT}/terraform/modules/gcp/vault-auth/main.tf"

check "apply-kubernetes-ci: release と A レコードが揃えば欠けは無い" 0 '^NONE$' \
  run_drv -- apply-kubernetes-ci missing_addresses_in_file "${TMPWORK}/state-k8s-full.txt"
expect_eq "apply-kubernetes-ci: init-vault 直後（-var で外したまま）は 4 つとも欠けと言う" "4" \
  "$(run_drv -- apply-kubernetes-ci missing_addresses_in_file "${TMPWORK}/state-k8s-first.txt" | grep -cE 'scalardb|keycloak|alloy|dns_record_set')"
check "apply-kubernetes-ci: monitoring は alloy 以外の release では揃ったと見なさない" 0 'alloy' \
  run_drv -- apply-kubernetes-ci missing_addresses_in_file "${TMPWORK}/state-k8s-no-alloy.txt"

# 確かめる release は tfvars の helm_charts.<chart>.enabled で決める。enabled = false の chart は素の apply でも
# 入らないので、確かめると永久に「欠け」と言い続ける。逆に有効なのに確かめないと、戻っていない release を見逃す。
TFV_DIR="${TMPWORK}/tfvars-charts"
mkdir -p "$TFV_DIR"
cat > "${TFV_DIR}/analytics-on.tfvars" <<'TFV'
helm_charts = {
  kyverno = {
    enabled = true
    nested = {
      enabled = false
    }
  }
  scalardb = { enabled = true, version = "1.10.4" }
  # scalardb_analytics = { enabled = false } のようなコメントは数えない
  scalardb_analytics = { enabled = true, version = "1.3.0", image_tag = "3.19.0" } # 有効化した
  keycloak = { enabled = true, version = "7.1.9" }

  monitoring = {
    enabled       = true
    alloy_version = "1.8.1"
    sub = {
      enabled = false
    }
  }
}
TFV
sed 's/^  scalardb_analytics = { enabled = true/  scalardb_analytics = { enabled = false/; s/^    enabled       = true/    enabled       = false/' \
  "${TFV_DIR}/analytics-on.tfvars" > "${TFV_DIR}/analytics-off.tfvars"
check "chart の有効・無効: 1 行形式の true を読む" 0 '^true$' \
  run_drv -- apply-kubernetes-ci chart_enabled_in "${TFV_DIR}/analytics-on.tfvars" scalardb_analytics
# 行末のコメントを 1 行形式の終わりと読めないと、後ろのブロック（monitoring の true）を読み違える。
sed 's/^  scalardb_analytics = { enabled = true/  scalardb_analytics = { enabled = false/' \
  "${TFV_DIR}/analytics-on.tfvars" > "${TFV_DIR}/analytics-off-only.tfvars"
check "chart の有効・無効: 1 行形式の false を読む（行末のコメントで後ろのブロックを読み違えない）" 0 '^false$' \
  run_drv -- apply-kubernetes-ci chart_enabled_in "${TFV_DIR}/analytics-off-only.tfvars" scalardb_analytics
check "chart の有効・無効: ブロック形式は直下の enabled だけを読む（入れ子の enabled を数えない）" 0 '^false$' \
  run_drv -- apply-kubernetes-ci chart_enabled_in "${TFV_DIR}/analytics-off.tfvars" monitoring
check "chart の有効・無効: ブロック形式の true を読む" 0 '^true$' \
  run_drv -- apply-kubernetes-ci chart_enabled_in "${TFV_DIR}/analytics-on.tfvars" monitoring
check "chart の有効・無効: chart が無ければ無効と言わずに失敗する" nonzero 'helm_charts.no_such が 0 件' \
  run_drv -- apply-kubernetes-ci chart_enabled_in "${TFV_DIR}/analytics-on.tfvars" no_such
sed 's/{ enabled = true, version = "1.10.4" }/{ version = "1.10.4" }/' "${TFV_DIR}/analytics-on.tfvars" > "${TFV_DIR}/no-enabled.tfvars"
check "chart の有効・無効: enabled が書かれていなければ無効と言わずに失敗する" nonzero 'helm_charts.scalardb.enabled を true / false の 1 件として読めません' \
  run_drv -- apply-kubernetes-ci chart_enabled_in "${TFV_DIR}/no-enabled.tfvars" scalardb
check "chart の有効・無効: k8s root の実物の tfvars から全 chart を読める" 0 '^OK$' \
  run_drv -- apply-kubernetes-ci verdict_ok expected_address_res "${K8S_DIR}/terraform.tfvars"
check "apply-kubernetes-ci: 有効にした chart（scalardb_analytics）が state に無ければ欠けと言う" 0 'scalardb_analytics' \
  run_drv -- apply-kubernetes-ci missing_addresses_in_file "${TMPWORK}/state-k8s-full.txt" "${TFV_DIR}/analytics-on.tfvars"
check "apply-kubernetes-ci: 無効な chart（scalardb_analytics / monitoring）は欠けと言わない" 0 '^NONE$' \
  run_drv -- apply-kubernetes-ci missing_addresses_in_file "${TMPWORK}/state-k8s-no-alloy.txt" "${TFV_DIR}/analytics-off.tfvars"
check "apply-kubernetes-ci: tfvars を読めなければ欠けの有無を言わずに失敗する" nonzero 'helm_charts.scalardb.enabled' \
  run_drv -- apply-kubernetes-ci missing_addresses_in_file "${TMPWORK}/state-k8s-full.txt" "${TFV_DIR}/no-enabled.tfvars"

check "apply-kubernetes-ci: 済んでいれば案内せずに次へ進む" 0 "素の apply 済み" \
  run_sut GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-full.txt" -- apply-kubernetes-ci
check "apply-kubernetes-ci: 済んでいればスキーマ投入を確かめていないと言う" 0 "state からは確かめられない" \
  run_sut GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-full.txt" -- apply-kubernetes-ci
check "apply-kubernetes-ci: state を読めなければ未 apply とは言わない" nonzero "state list（.*）の取得に失敗しました" \
  run_sut -- apply-kubernetes-ci
check "apply-kubernetes-ci: PAT 未設定なら環境変数の不足として止まる" nonzero "TF_HTTP_PASSWORD" \
  run_sut TF_HTTP_PASSWORD= -- apply-kubernetes-ci

# 案内は init-vault 直後（-var で外したまま）の state で出す。--dry-run でも state は読む。
APPLY_K8S_CI_OUT="$(run_sut GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-first.txt" -- apply-kubernetes-ci --dry-run 2>&1)"
check "apply-kubernetes-ci --dry-run は人間の作業を待たない" 0 "人間の作業を待たずに進む" \
  printf '%s\n' "$APPLY_K8S_CI_OUT"
check "apply-kubernetes-ci: 欠けがあれば手順を出す（済んだと言わない）" 0 '!素の apply 済み' \
  printf '%s\n' "$APPLY_K8S_CI_OUT"
check "apply-kubernetes-ci: 外した 2 つを戻す変数を入れないよう案内する" 0 "TF_VAR_\* は入れない" \
  printf '%s\n' "$APPLY_K8S_CI_OUT"
check "apply-kubernetes-ci: Run pipeline は CLOUD=gcp で作らせる（変数なしでは作られない・AWS の apply を並べない）" 0 "変数は CLOUD=gcp だけを入れる" \
  printf '%s\n' "$APPLY_K8S_CI_OUT"

# CLOUD=gcp の Run pipeline（web・main）で、案内するジョブと needs で辿るジョブが全部出るか。
# rules を上から評価し、最初に当たった行で決める（GitLab と同じ）。when: never か、どれにも当たらなければ出ない。
# 式は ==, !=, &&, ||, null, 括弧だけを訳す。訳せない式は「評価できない」と言う（出ると見なさない）。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
cloud_gcp_jobs_report() {
  python3 - "$CI_FILE" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
blocks = {m.group(1): m.group(2) for m in re.finditer(r'(?ms)^([A-Za-z0-9_:.-]+):\n(.*?)(?=^\S)', text + "\nEND:\n")}
env = {"CI_PIPELINE_SOURCE": "web", "CI_COMMIT_BRANCH": "main", "CLOUD": "gcp"}
def ev(expr):
    py = re.sub(r'\$([A-Za-z_]+)', lambda m: repr(env.get(m.group(1))), expr)
    py = py.replace("&&", " and ").replace("||", " or ").replace("null", "None")
    if re.search(r'=~|!~', py):
        raise ValueError(expr)
    return eval(py, {"__builtins__": {}})
def shown(job):
    b = blocks.get(job)
    if b is None:
        return "CI に無い"
    r = re.search(r'(?ms)^  rules:\n(.*?)(?=^  \S|\Z)', b)
    if not r:
        return "rules が無い"
    for m in re.finditer(r"(?m)^    - if: '(.*)'\n((?:      .*\n|    #.*\n)*)", r.group(1)):
        try:
            hit = ev(m.group(1))
        except Exception:
            return "評価できない: " + m.group(1)
        if hit:
            return "出ない" if re.search(r'when: never', m.group(2)) else "出る"
    return "どの rule にも当たらない"
todo, seen, bad = ["terraform_gcp_k8s_apply", "schema:load:gcp"], set(), []
while todo:
    j = todo.pop()
    if j in seen: continue
    seen.add(j)
    v = shown(j)
    if v != "出る": bad.append("%s=%s" % (j, v))
    n = re.search(r'(?m)^  needs: \[(.*)\]', blocks.get(j, ""))
    if n: todo += re.findall(r'"([^"]+)"', n.group(1))
print(" ".join(bad) if bad else "全件出る(%d)" % len(seen))
PY
}
check "apply-kubernetes-ci: CLOUD=gcp の Run pipeline に apply とスキーマ投入と needs の先が全部出る" 0 '^全件出る\([4-9]\)$' \
  cloud_gcp_jobs_report

# 案内するジョブ名と判定に使うジョブ名が .gitlab-ci.yml に実在するか。
ci_job_report() {
  local j missing=""
  for j in terraform_gcp_infra_apply terraform_gcp_k8s_apply "schema:load:gcp"; do
    grep -qF -- "$j" <<<"$APPLY_K8S_CI_OUT" || missing+="案内に無い:${j} "
    grep -qE "^${j}:" "$CI_FILE" || missing+="CI に無い:${j} "
  done
  echo "${missing:-全件あり}"
}
expect_eq "apply-kubernetes-ci が案内・照合するジョブは .gitlab-ci.yml にある" "全件あり" "$(ci_job_report)"

k8s_address_source_report() {
  local missing=""
  grep -qE '^module "kubernetes_scalardb"' "$K8S_MAIN" || missing+="module.kubernetes_scalardb "
  grep -qE '^module "kubernetes_scalardb_analytics"' "$K8S_MAIN" || missing+="module.kubernetes_scalardb_analytics "
  grep -qE '^module "kubernetes_keycloak"' "$K8S_MAIN" || missing+="module.kubernetes_keycloak "
  grep -qE '^module "kubernetes_monitoring"' "$K8S_MAIN" || missing+="module.kubernetes_monitoring "
  grep -qE '^resource "google_dns_record_set" "kong"' "$K8S_MAIN" || missing+="google_dns_record_set.kong "
  grep -qE '^resource "helm_release" "this"' "${ROOT}/terraform/modules/kubernetes/scalardb/main.tf" || missing+="scalardb.helm_release.this "
  grep -qE '^resource "helm_release" "this"' "${ROOT}/terraform/modules/kubernetes/scalardb-analytics/main.tf" || missing+="scalardb-analytics.helm_release.this "
  grep -qE '^resource "helm_release" "this"' "${ROOT}/terraform/modules/kubernetes/keycloak/main.tf" || missing+="keycloak.helm_release.this "
  grep -qE '^resource "helm_release" "alloy"' "${ROOT}/terraform/modules/kubernetes/monitoring/main.tf" || missing+="monitoring.helm_release.alloy "
  echo "${missing:-全件あり}"
}
expect_eq "apply-kubernetes-ci の判定アドレスの写し元が全件ある" "全件あり" "$(k8s_address_source_report)"

# init-vault で外す chart と、apply-kubernetes-ci が戻ったかを見る release を揃える。
# 外す側に chart が増えたのに確かめる側が古いと、戻っていない release を見逃して「完了」と言う。
consumer_charts_report() {
  local charts c
  charts="$(sed -nE 's/^[[:space:]]*vault_consumer_charts[[:space:]]*=[[:space:]]*\[(.*)\][[:space:]]*$/\1/p' "$K8S_MAIN" \
    | tr -d '" ' | tr ',' '\n')"
  [[ -n "$charts" ]] || { echo "main.tf から vault_consumer_charts を読めない"; return; }
  for c in $charts; do
    grep -qF "module\\.kubernetes_${c}\\." "${ROOT}/scripts/setup-gcp-test/apply-kubernetes-ci.sh" \
      || { echo "確かめていない chart: ${c}"; return; }
  done
  echo "揃っている"
}
expect_eq "vault_consumer_charts の全 chart を apply-kubernetes-ci が確かめる" "揃っている" "$(consumer_charts_report)"

check "パイプライン ID は URL から取り出す" 0 '^4242$' \
  run_drv -- apply-kubernetes-ci pipeline_id_from "https://gitlab.com/g/p/-/pipelines/4242"
check "パイプライン ID は数字だけでもよい" 0 '^4242$' \
  run_drv -- apply-kubernetes-ci pipeline_id_from " 4242 "
check "パイプライン ID として読めない入力は通さない" nonzero '!.' \
  run_drv -- apply-kubernetes-ci pipeline_id_from "main"

PIPE_DIR="${TMPWORK}/pipeline"
mkdir -p "$PIPE_DIR"
printf '[{"id":10,"name":"terraform_gcp_k8s_apply","status":"failed"},{"id":12,"name":"terraform_gcp_k8s_apply","status":"success"}]\n' \
  > "${PIPE_DIR}/jobs-1.json"
printf '[{"id":20,"name":"schema:load:gcp","status":"manual"}]\n' > "${PIPE_DIR}/jobs-2.json"
check "再実行したジョブは最後のものを見る" 0 '^success$' \
  run_drv GCP_STUB_PIPELINE_DIR="$PIPE_DIR" -- apply-kubernetes-ci job_status_in_pipeline 77 terraform_gcp_k8s_apply
check "2 ページ目のジョブも見る（1 ページに収まるとは限らない）" 0 '^manual$' \
  run_drv GCP_STUB_PIPELINE_DIR="$PIPE_DIR" -- apply-kubernetes-ci job_status_in_pipeline 77 "schema:load:gcp"
check "ジョブが無ければ missing と言う（success と取り違えない）" 0 '^missing$' \
  run_drv GCP_STUB_PIPELINE_DIR="$PIPE_DIR" -- apply-kubernetes-ci job_status_in_pipeline 77 no_such_job
check "ジョブ一覧を取得できなければ失敗する（missing と言わない）" nonzero '!^missing$' \
  run_drv GCP_STUB_PIPELINE_DIR="${TMPWORK}/no-such-dir" -- apply-kubernetes-ci job_status_in_pipeline 77 terraform_gcp_k8s_apply
printf 'not json\n' > "${PIPE_DIR}/jobs-3.json"
check "ジョブ一覧を解析できなければ失敗する（missing と言わない）" nonzero '!^missing$' \
  run_drv GCP_STUB_PIPELINE_DIR="$PIPE_DIR" -- apply-kubernetes-ci job_status_in_pipeline 77 no_such_job
rm -f "${PIPE_DIR}/jobs-3.json"

# 前に建てた環境のときのパイプラインを貼られても、今回の apply とは見なさない。
printf '[{"id":30,"name":"terraform_gcp_k8s_apply","status":"success","finished_at":"2026-10-01T00:00:00.000Z"},{"id":31,"name":"schema:load:gcp","status":"failed","finished_at":"2026-10-01T00:00:00.000Z"}]\n' \
  > "${PIPE_DIR}/jobs-1.json"
rm -f "${PIPE_DIR}/jobs-2.json"
OLD_FINISHED=$(( $(python3 -c 'from datetime import datetime,timezone; print(int(datetime(2026,10,1,tzinfo=timezone.utc).timestamp()))') ))
check "ステップ開始より前に終わった success は stale と言う" 0 '^stale$' \
  run_drv GCP_STUB_PIPELINE_DIR="$PIPE_DIR" -- apply-kubernetes-ci job_status_in_pipeline 77 terraform_gcp_k8s_apply "$(( OLD_FINISHED + 1 ))"
check "ステップ開始より後に終わった success は success" 0 '^success$' \
  run_drv GCP_STUB_PIPELINE_DIR="$PIPE_DIR" -- apply-kubernetes-ci job_status_in_pipeline 77 terraform_gcp_k8s_apply "$(( OLD_FINISHED - 1 ))"
check "古い失敗は stale ではなく失敗として言う" 0 '^failed$' \
  run_drv GCP_STUB_PIPELINE_DIR="$PIPE_DIR" -- apply-kubernetes-ci job_status_in_pipeline 77 "schema:load:gcp" "$(( OLD_FINISHED + 1 ))"

MAIN_SHA=0123456789abcdef0123456789abcdef01234567
OTHER_SHA=ffffffffffffffffffffffffffffffffffffffff
# パイプラインの作成時刻は 00:00:00Z（OLD_FINISHED）。開始時刻をその前後に置いて比べる。
pipe_json() { printf '{"id":77,"ref":"%s","source":"%s","sha":"%s","created_at":"2026-10-01T00:00:00.000Z"}\n' "$1" "$2" "$3" > "${PIPE_DIR}/p.json"; }
AFTER_CREATED=$(( OLD_FINISHED + 1 ))
BEFORE_CREATED=$(( OLD_FINISHED - 1 ))
pipe_json main web "$MAIN_SHA"
check "main の先頭で作った Run pipeline は通す" 0 '^OK$' \
  run_drv -- apply-kubernetes-ci pipeline_problem_from_file "${PIPE_DIR}/p.json" "$MAIN_SHA" "$AFTER_CREATED"
pipe_json feat/x web "$MAIN_SHA"
check "main 以外のパイプラインは通さない" nonzero 'feat/x のパイプラインです' \
  run_drv -- apply-kubernetes-ci pipeline_problem_from_file "${PIPE_DIR}/p.json" "$MAIN_SHA" "$AFTER_CREATED"
# main の push にも terraform_gcp_k8s_apply と schema:load:gcp は manual で出る（.gitlab-ci.yml の rules）。
pipe_json main push "$MAIN_SHA"
check "main の push パイプラインは通す（apply とスキーマ投入が出る）" 0 '^OK$' \
  run_drv -- apply-kubernetes-ci pipeline_problem_from_file "${PIPE_DIR}/p.json" "$MAIN_SHA" "$AFTER_CREATED"
pipe_json main schedule "$MAIN_SHA"
check "web / push 以外のパイプラインは通さない" nonzero 'source が schedule です' \
  run_drv -- apply-kubernetes-ci pipeline_problem_from_file "${PIPE_DIR}/p.json" "$MAIN_SHA" "$AFTER_CREATED"
pipe_json main web "$OTHER_SHA"
check "ステップ開始前に作られた、main の先頭でないパイプラインは通さない" nonzero 'main の先頭（01234567）でないコミット ffffffff' \
  run_drv -- apply-kubernetes-ci pipeline_problem_from_file "${PIPE_DIR}/p.json" "$MAIN_SHA" "$AFTER_CREATED"
# 待つ間に main が進んでも、ステップ開始後に作ったパイプラインは作成時点の main の先頭で走っている。
check "ステップ開始後に作られたパイプラインは、main が進んでいても通す" 0 '^OK$' \
  run_drv -- apply-kubernetes-ci pipeline_problem_from_file "${PIPE_DIR}/p.json" "$MAIN_SHA" "$BEFORE_CREATED"
printf '{"id":77,"ref":"main","source":"web","sha":"%s"}\n' "$OTHER_SHA" > "${PIPE_DIR}/p.json"
check "作成時刻を読めなければ通さない（古いかどうかを判定できない）" nonzero '解析できません' \
  run_drv -- apply-kubernetes-ci pipeline_problem_from_file "${PIPE_DIR}/p.json" "$MAIN_SHA" "$BEFORE_CREATED"
printf '{"id":77}\n' > "${PIPE_DIR}/p.json"
check "パイプラインの JSON を読めなければ通さない" nonzero '解析できません' \
  run_drv -- apply-kubernetes-ci pipeline_problem_from_file "${PIPE_DIR}/p.json" "$MAIN_SHA" "$AFTER_CREATED"

# apply-kubernetes-ci を Enter の後（URL を貼った後）まで流す。ジョブの終了時刻は今から数えて作る。
FLOW_DIR="${TMPWORK}/pipeline-flow"
mkdir -p "$FLOW_DIR"
printf '{"commit":{"id":"%s"}}\n' "$MAIN_SHA" > "${FLOW_DIR}/branch.json"
iso_ago() { python3 -c 'import sys,datetime as d; print((d.datetime.now(d.timezone.utc)-d.timedelta(seconds=int(sys.argv[1]))).strftime("%Y-%m-%dT%H:%M:%S.000Z"))' "$1"; }
flow_jobs() {
  printf '[{"id":1,"name":"terraform_gcp_k8s_apply","status":"success","finished_at":"%s"},{"id":2,"name":"schema:load:gcp","status":"success","finished_at":"%s"}]\n' \
    "$(iso_ago "$1")" "$(iso_ago "$2")" > "${FLOW_DIR}/jobs-1.json"
}
FULL="${TMPWORK}/state-k8s-full.txt"
flow_pipeline() {
  printf '{"id":88,"ref":"main","source":"web","sha":"%s","created_at":"%s"}\n' "$1" "$(iso_ago "$2")" > "${FLOW_DIR}/pipeline.json"
}
flow_pipeline "$MAIN_SHA" 120

answers "" "https://gitlab.com/g/p/-/pipelines/88"
flow_jobs 60 30
check "apply-kubernetes-ci（Enter の後）: 今回のジョブが成功し release が入れば完了" 0 "apply-kubernetes-ci 完了" \
  run_after_enter apply-kubernetes-ci GCP_STUB_PIPELINE_DIR="$FLOW_DIR" GCP_STUB_STATE_LIST="$FIRST" GCP_STUB_STATE_LIST_AFTER="$FULL"
# 手元の時計が数分進んでいても、今回のジョブを古いと言わない（STALE_MARGIN_SEC）。
flow_jobs 300 240
check "apply-kubernetes-ci（Enter の後）: 数分前に終わったジョブは今回のものとして通す" 0 "apply-kubernetes-ci 完了" \
  run_after_enter apply-kubernetes-ci GCP_STUB_PIPELINE_DIR="$FLOW_DIR" GCP_STUB_STATE_LIST="$FIRST" GCP_STUB_STATE_LIST_AFTER="$FULL"
flow_jobs 86400 86000
check "apply-kubernetes-ci（Enter の後）: 前日に終わったジョブは今回のものと見なさない（聞き直す）" nonzero "このステップを始める前に終わったものです" \
  run_after_enter apply-kubernetes-ci GCP_STUB_PIPELINE_DIR="$FLOW_DIR" GCP_STUB_STATE_LIST="$FIRST" GCP_STUB_STATE_LIST_AFTER="$FULL"
flow_jobs 60 30
check "apply-kubernetes-ci（Enter の後）: ジョブが成功しても release が入っていなければ聞き直す" nonzero "に次が入っていません" \
  run_after_enter apply-kubernetes-ci GCP_STUB_PIPELINE_DIR="$FLOW_DIR" GCP_STUB_STATE_LIST="$FIRST" GCP_STUB_STATE_LIST_AFTER="$FIRST"
# 確かめに通らなかったら、再実行させずに聞き直す。再実行すると release が state にあるので冒頭で済みに
# 見え、スキーマ投入の成否を確かめずに抜ける。88 は schema:load:gcp が失敗、89 はやり直して成功。
flow_jobs 60 30
python3 - "${FLOW_DIR}/jobs-1.json" "${FLOW_DIR}/jobs-88-1.json" <<'FAIL'
import json, sys
jobs = json.load(open(sys.argv[1]))
jobs[1]["status"] = "failed"
open(sys.argv[2], "w").write(json.dumps(jobs) + "\n")
FAIL
cp "${FLOW_DIR}/jobs-1.json" "${FLOW_DIR}/jobs-89-1.json"
answers "" "https://gitlab.com/g/p/-/pipelines/88" "https://gitlab.com/g/p/-/pipelines/89"
check "apply-kubernetes-ci（Enter の後）: ジョブが失敗したら理由を言って聞き直す" 0 "schema:load:gcp が success ではありません（failed）" \
  run_after_enter apply-kubernetes-ci GCP_STUB_PIPELINE_DIR="$FLOW_DIR" GCP_STUB_STATE_LIST="$FIRST" GCP_STUB_STATE_LIST_AFTER="$FULL"
check "apply-kubernetes-ci（Enter の後）: 聞き直して成功したパイプラインを貼れば完了" 0 "apply-kubernetes-ci 完了" \
  run_after_enter apply-kubernetes-ci GCP_STUB_PIPELINE_DIR="$FLOW_DIR" GCP_STUB_STATE_LIST="$FIRST" GCP_STUB_STATE_LIST_AFTER="$FULL"
answers "" "https://gitlab.com/g/p/-/pipelines/88"
check "apply-kubernetes-ci（Enter の後）: ジョブが失敗したままなら完了と言わない" nonzero '!apply-kubernetes-ci 完了' \
  run_after_enter apply-kubernetes-ci GCP_STUB_PIPELINE_DIR="$FLOW_DIR" GCP_STUB_STATE_LIST="$FIRST" GCP_STUB_STATE_LIST_AFTER="$FULL"
rm -f "${FLOW_DIR}/jobs-88-1.json" "${FLOW_DIR}/jobs-89-1.json"
answers "" "main" "https://gitlab.com/g/p/-/pipelines/88"
check "apply-kubernetes-ci（Enter の後）: URL として読めなければ聞き直す（止めない）" 0 "URL か ID として読めません: main" \
  run_after_enter apply-kubernetes-ci GCP_STUB_PIPELINE_DIR="$FLOW_DIR" GCP_STUB_STATE_LIST="$FIRST" GCP_STUB_STATE_LIST_AFTER="$FULL"
answers "" "https://gitlab.com/g/p/-/pipelines/88"
printf '{"commit":{"id":"%s"}}\n' "$OTHER_SHA" > "${FLOW_DIR}/branch.json"
check "apply-kubernetes-ci（Enter の後）: 待つ間に main が進んでも、今回作ったパイプラインは通す" 0 "apply-kubernetes-ci 完了" \
  run_after_enter apply-kubernetes-ci GCP_STUB_PIPELINE_DIR="$FLOW_DIR" GCP_STUB_STATE_LIST="$FIRST" GCP_STUB_STATE_LIST_AFTER="$FULL"
flow_pipeline "$MAIN_SHA" 86400
check "apply-kubernetes-ci（Enter の後）: 前日に作った main の先頭でないパイプラインはジョブを見る前に聞き直す" nonzero "main の先頭（ffffffff）でないコミット 01234567" \
  run_after_enter apply-kubernetes-ci GCP_STUB_PIPELINE_DIR="$FLOW_DIR" GCP_STUB_STATE_LIST="$FIRST" GCP_STUB_STATE_LIST_AFTER="$FULL"
check "apply-kubernetes-ci（Enter の後）: 前日のパイプラインのジョブは success と言わない" nonzero '!terraform_gcp_k8s_apply: success' \
  run_after_enter apply-kubernetes-ci GCP_STUB_PIPELINE_DIR="$FLOW_DIR" GCP_STUB_STATE_LIST="$FIRST" GCP_STUB_STATE_LIST_AFTER="$FULL"
flow_pipeline "$MAIN_SHA" 120
rm -f "${FLOW_DIR}/branch.json"
check "apply-kubernetes-ci（Enter の後）: main の先頭を取れなければ止める（比べずに通さない）" nonzero "main ブランチの先頭を取得できませんでした" \
  run_after_enter apply-kubernetes-ci GCP_STUB_PIPELINE_DIR="$FLOW_DIR" GCP_STUB_STATE_LIST="$FIRST" GCP_STUB_STATE_LIST_AFTER="$FULL"

echo
echo "=== 30. ScalarDB Analytics の Vault 投入・ロール作成・データソース登録 ==="

# 有効にした k8s root（tfvars の scalardb_analytics.enabled だけを true に固定した複製）を持つ偽の repo root。
ANALYTICS_ON_ROOT="${TMPWORK}/repo-analytics-on"
make_fake_repo test
rm -rf "$ANALYTICS_ON_ROOT"; mv "$FAKE_REPO_ROOT" "$ANALYTICS_ON_ROOT"
rm "${ANALYTICS_ON_ROOT}/terraform/environments/gcp/test/kubernetes"
cp -R "$SPEC_K8S_DIR/" "${ANALYTICS_ON_ROOT}/terraform/environments/gcp/test/kubernetes"
rm -rf "${ANALYTICS_ON_ROOT}/terraform/environments/gcp/test/kubernetes/.terraform"
K8S_ON_TFVARS="${ANALYTICS_ON_ROOT}/terraform/environments/gcp/test/kubernetes/terraform.tfvars"
set_analytics_enabled "$K8S_ON_TFVARS" true

# ON root から SUT を叩く。`--` の前が env の上書き。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_sut_on() {
  local -a over=()
  while (( $# )) && [[ "$1" != "--" ]]; do over+=("$1"); shift; done
  shift
  in_env GCP_STUB_MAIN_ROOT="$ANALYTICS_ON_ROOT" ${over[@]+"${over[@]}"} -- bash "${ANALYTICS_ON_ROOT}/scripts/setup-gcp-test.sh" "$@"
}

# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_after_enter_on() { DRV_ROOT="$ANALYTICS_ON_ROOT" run_after_enter "$@" GCP_STUB_MAIN_ROOT="$ANALYTICS_ON_ROOT"; }

# --- 30-0. 無効の間は⑪・⑥〜⑨を案内せず、確認にも含めない（ライセンスが無くても GCP test を作り直せる）
write_gcloud_stub '  "compute instances list") echo "asia-northeast1-a"; exit 0 ;;'
PUT_VAULT_OFF_OUT="$(run_sut -- put-vault-secrets --dry-run 2>&1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
show_put_vault_off_out() { printf '%s\n' "$PUT_VAULT_OFF_OUT"; }
check "put-vault-secrets: 無効の間は⑪を案内しない" 0 '!secret/test/scalardb-analytics' show_put_vault_off_out
check "put-vault-secrets: 無効の間は Analytics のライセンスを求めない" 0 '!ANALYTICS_LICENSE_KEY' show_put_vault_off_out
check "put-vault-secrets: 無効なことと、有効にしたら k8s 層の apply の前に③④と⑪だけ流すことを出す" 0 "tfvars で有効にしたら、k8s 層の apply（apply-kubernetes-ci）の前に、このステップの③（Vault のログイン）と④（kv_json の定義）と⑪だけを流す" show_put_vault_off_out
check "put-vault-secrets: 無効の間の確認は scalardb-analytics を求めない" 0 "→ kong scalardb keycloak gitlab-observability kubecost kong-oidc-kubecost$" show_put_vault_off_out
answers "" "kong scalardb keycloak gitlab-observability kubecost kong-oidc-kubecost"
check "put-vault-secrets: 無効の間は scalardb-analytics が無くても完了する" 0 "put-vault-secrets 完了" \
  run_after_enter put-vault-secrets GCP_STUB_STATE_LIST="$VAULT_ONLY"
check "put-vault-secrets: 有効なら scalardb-analytics が無ければ完了と言わない" nonzero "vault kv list に含まれていません: scalardb-analytics" \
  run_after_enter_on put-vault-secrets GCP_STUB_STATE_LIST="$VAULT_ONLY"

write_gcloud_stub "$DB_ROLES_GCLOUD_OK"
cat > "${TMPWORK}/platform-secrets-no-catalog.json" <<'JSON'
{"database_endpoints":{"app-db":"10.20.30.40"}}
JSON
DB_ROLES_OFF_OUT="$(run_sut GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-no-catalog.json" -- create-db-roles --dry-run 2>&1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
show_db_roles_off_out() { printf '%s\n' "$DB_ROLES_OFF_OUT"; }
check "create-db-roles: 無効の間はカタログ DB のアドレスを引かない（無くても進む）" 0 "create-db-roles 完了" show_db_roles_off_out
check "create-db-roles: 無効の間は⑥〜⑨を案内しない" 0 '!ScalarDB Analytics のロールと DB を作る' show_db_roles_off_out
check "create-db-roles: 無効の間はカタログ DB の管理者パスワードを求めない" 0 '!analytics-catalog-db-master-password' show_db_roles_off_out
check "create-db-roles: 無効の間は analytics / analytics_reader の確認を案内しない" 0 '!LOGIN:analytics/analytics|READER:analytics_reader' show_db_roles_off_out
check "create-db-roles: 無効の間も scalardb / keycloak の⑤は案内する" 0 "CREATE ROLE scalardb LOGIN" show_db_roles_off_out
answers "" "" "LOGIN:scalardb/scalardb" "LOGIN:keycloak/keycloak"
check "create-db-roles: 無効の間は 2 つの確認で完了する" 0 "create-db-roles 完了" \
  run_after_enter create-db-roles GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-no-catalog.json"

# 有効・無効を読めない tfvars を「無効」と取り違えて飛ばさない（fail-closed）。
ANALYTICS_BROKEN_ROOT="${TMPWORK}/repo-analytics-broken"
rm -rf "$ANALYTICS_BROKEN_ROOT"; cp -R "$ANALYTICS_ON_ROOT" "$ANALYTICS_BROKEN_ROOT"
sed -i.bak '/^  scalardb_analytics = { enabled = /d' "${ANALYTICS_BROKEN_ROOT}/terraform/environments/gcp/test/kubernetes/terraform.tfvars"
check "put-vault-secrets: scalardb_analytics の有効・無効を読めなければ止まる（無効と取り違えない）" nonzero "helm_charts.scalardb_analytics が 0 件です" \
  run_sut_at "$ANALYTICS_BROKEN_ROOT" put-vault-secrets --dry-run
check "create-db-roles: scalardb_analytics の有効・無効を読めなければ止まる" nonzero "helm_charts.scalardb_analytics が 0 件です" \
  in_env GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-1.json" -- bash "${ANALYTICS_BROKEN_ROOT}/scripts/setup-gcp-test.sh" create-db-roles --dry-run

# apply するのは main。手元の tfvars が main と違えば、どちら向きでも止める（pull していない checkout で
# 「無効」と読んで飛ばし、main の apply で Vault の値もロールも無いまま Server が入るのを防ぐ）。
check "put-vault-secrets: 手元が有効で main が無効なら止まる" nonzero "enabled = true、main は false です" \
  run_sut_on GCP_STUB_MAIN_ROOT="$SPEC_ROOT" -- put-vault-secrets --dry-run
check "create-db-roles: 手元が無効で main が有効なら止まる（無効と読んで飛ばさない）" nonzero "enabled = false、main は true です" \
  run_sut GCP_STUB_MAIN_ROOT="$ANALYTICS_ON_ROOT" GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-no-catalog.json" -- create-db-roles --dry-run
check "register-analytics-datasource: 手元が無効で main が有効なら成功で抜けない" nonzero "enabled = false、main は true です" \
  run_sut GCP_STUB_MAIN_ROOT="$ANALYTICS_ON_ROOT" -- register-analytics-datasource --dry-run
check "put-vault-secrets: main の tfvars を取得できなければ止まる（照合を飛ばさない）" nonzero "main の terraform/environments/gcp/test/kubernetes/terraform.tfvars を取得できませんでした" \
  run_sut GCP_STUB_MAIN_ROOT="${TMPWORK}/no-such-main" -- put-vault-secrets --dry-run
check "put-vault-secrets: main の tfvars から有効・無効を読めなければ止まる" nonzero "main の terraform/environments/gcp/test/kubernetes/terraform.tfvars: helm_charts.scalardb_analytics が 0 件です" \
  run_sut_on GCP_STUB_MAIN_ROOT="$ANALYTICS_BROKEN_ROOT" -- put-vault-secrets --dry-run
# apply-kubernetes-ci も「state にあるべき release」を main の tfvars で決める（手元が古いと
# main で有効にした scalardb_analytics の欠けを見落として「済み」と言う）。
rm -f "${TMPWORK}"/infra-gcp-main-tfvars-*
# 陽性対照: 写しが TMPWORK に作られること自体を確かめる（作られる場所がずれると「残さない」は素通りする）。
expect_eq "main の tfvars の写しは TMPDIR に作られる" "TMPWORK" \
  "$(f="$(run_drv -- apply-kubernetes-ci main_tfvars_copy "${SPEC_K8S_DIR}/terraform.tfvars")"; [[ "$f" == "${TMPWORK}/infra-gcp-main-tfvars-"* && -f "$f" ]] && echo TMPWORK; rm -f "$f")"
APPLY_MAIN_ON_OUT="$(run_sut GCP_STUB_MAIN_ROOT="$ANALYTICS_ON_ROOT" GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-full.txt" -- apply-kubernetes-ci --dry-run 2>&1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
show_apply_main_on_out() { printf '%s\n' "$APPLY_MAIN_ON_OUT"; }
check "apply-kubernetes-ci: 手元が無効でも main が有効なら、scalardb_analytics が state に無いのを済みと言わない" 0 '!素の apply 済み' show_apply_main_on_out
check "apply-kubernetes-ci: 手元が無効でも main が有効なら、apply の手順を出す" 0 "CI で k8s 層を素の apply にし、スキーマを入れる" show_apply_main_on_out
expect_eq "apply-kubernetes-ci: main の tfvars の写しを残さない" "0" \
  "$(find "$TMPWORK" -maxdepth 1 -name 'infra-gcp-main-tfvars-*' | wc -l | tr -d ' ')"
check "apply-kubernetes-ci: main の tfvars を取得できなければ止まる" nonzero "main の terraform/environments/gcp/test/kubernetes/terraform.tfvars を取得できませんでした" \
  run_sut GCP_STUB_MAIN_ROOT="${TMPWORK}/no-such-main" GCP_STUB_STATE_LIST="${TMPWORK}/state-k8s-full.txt" -- apply-kubernetes-ci --dry-run

# --- 30a. put-vault-secrets: scalardb-analytics の6キー（有効な root）
write_gcloud_stub '  "compute instances list") echo "asia-northeast1-a"; exit 0 ;;'
PUT_VAULT_OUT="$(run_sut_on -- put-vault-secrets --dry-run 2>&1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
show_put_vault_out() { printf '%s\n' "$PUT_VAULT_OUT"; }
# 後から有効にして⑪だけ流す人は、⑪が使う kv_json（④で定義）が無い踏み台のセッションにいることがある。
check "⑪だけ流すときも③のログインと④の kv_json の定義を先にすると案内する" 0 "③のログインと④の kv_json の定義の後に⑪だけ流す" show_put_vault_out

# modules/kubernetes/scalardb-analytics の ExternalSecret が secret/<env>/scalardb-analytics から読む property が、
# 案内で登録するキーに含まれること（GCP では消費側が無効なので、キー名の誤りは有効化まで原理的に表に出ない）。
analytics_property_report() {
  local mod="${ROOT}/terraform/modules/kubernetes/scalardb-analytics/main.tf" want have missing
  want="$(grep -oE 'key = "\$\{var\.vault_secret_prefix\}/scalardb-analytics", property = "[a-z_]+"' "$mod" \
    | sed -E 's/.*property = "([a-z_]+)"/\1/' | LC_ALL=C sort -u)"
  have="$(vault_kv_put_keys_for scalardb-analytics)"
  [[ -n "$want" ]] || { echo "抽出できない（${mod} の scalardb-analytics の property）"; return 0; }
  missing="$(LC_ALL=C comm -13 <(printf '%s\n' "$have") <(printf '%s\n' "$want"))"
  if [[ -z "$missing" ]]; then echo "含まれる"; else printf '不足: %s\n' "$(paste -sd' ' - <<<"$missing")"; fi
}
expect_eq "scalardb-analytics に登録するキーが modules/kubernetes/scalardb-analytics の ExternalSecret の property を含む" \
  "含まれる" "$(analytics_property_report)"

expect_eq "scalardb-analytics に登録するキーは6つ（db_*・ライセンス・データソース登録用の読み取りロール）" \
  "db_password
db_username
license_check_cert_pem
license_key
source_db_password
source_db_username" \
  "$(vault_kv_put_keys_for scalardb-analytics)"
check "scalardb-analytics の登録先は secret/test/scalardb-analytics" 0 "vault kv put secret/test/scalardb-analytics -" show_put_vault_out
# shellcheck disable=SC2016  # $1 は bash -c の中で展開する
check "カタログ DB のパスワードは db_password、読み取りロールのパスワードは source_db_password に別々の値で入れる" 0 \
  "db_password=ANALYTICS_DB_PASSWORD.*source_db_password=ANALYTICS_SOURCE_DB_PASSWORD" \
  bash -c 'tr -d "\\\\\n" <<<"$1"' _ "$PUT_VAULT_OUT"
check "読み取りロールのユーザー名は analytics_reader" 0 "ANALYTICS_SOURCE_DB_USERNAME=analytics_reader" show_put_vault_out

# ⑪の source_db_password は Vault に既にあれば使い回す（登録済みのデータソースに同じ値が保存されているので、
# 作り直すと Spark が app-db を読めなくなり、register は登録済みなら飛ばすので直らない）。作るのはパスかキーが
# 無いときだけで、読めない（403・接続不可）ときは作らない。案内の行をそのまま貼る。
SOURCE_PW_BLOCK="$(awk '
  !on && index($0, "SRC_OUT=$(vault kv get -field=source_db_password") { on = 1 }
  on { print; if ($0 !~ /\\$/) exit }' <<<"$PUT_VAULT_OUT")"
SRC_VAULT_BIN="${TMPWORK}/src-vault-bin"; mkdir -p "$SRC_VAULT_BIN"
# 文言と終了コードは Vault 1.20 の実物（dev サーバーで kv get -field=source_db_password を流して写した）
cat > "${SRC_VAULT_BIN}/vault" <<'VSTUB'
#!/bin/bash
case "${FAKE_VAULT_CASE:-}" in
  # 成功しても標準エラーに警告を出す場合がある（値に混ぜないことを見る）
  value)     echo "WARNING! The following warnings were returned from Vault: (spec)" >&2; printf '%s\n' "existing-pw-VALUE" ;;
  no_path)   echo "No value found at secret/data/test/scalardb-analytics" >&2; exit 2 ;;
  no_field)  echo 'Field "source_db_password" not present in secret' >&2; exit 1 ;;
  forbidden) printf '%s\n' "Error making API request." "" "URL: GET http://localhost:8200/v1/sys/internal/ui/mounts/secret/test/scalardb-analytics" "Code: 403. Errors:" "" "* permission denied" >&2; exit 2 ;;
  refused)   echo 'Get "http://localhost:8200/v1/sys/internal/ui/mounts/secret/test/scalardb-analytics": dial tcp [::1]:8200: connect: connection refused' >&2; exit 2 ;;
  *)         echo "spec: FAKE_VAULT_CASE が未設定" >&2; exit 99 ;;
esac
VSTUB
chmod +x "${SRC_VAULT_BIN}/vault"
# 素の alpine には openssl が無く、「作る」側の check がホストの都合で落ちる（alpine:3.23.3 で実測。
# CI は before_script で入れるが、spec はホストに頼らない。案内を流す踏み台は Debian で openssl がある）。
# 見たいのは case の分岐なので、rand の出力の形だけ写す。
cat > "${SRC_VAULT_BIN}/openssl" <<'OSTUB'
#!/bin/bash
[[ "$*" == "rand -base64 32" ]] || { echo "spec: openssl スタブは rand -base64 32 だけ: $*" >&2; exit 99; }
echo "q2+/Zm9vYmFyYmF6cXV4cXV1eGNvcmdlZ3JhdWx0Zm8="
OSTUB
chmod +x "${SRC_VAULT_BIN}/openssl"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_source_pw() {
  # shellcheck disable=SC2016  # $ANALYTICS_SOURCE_DB_PASSWORD は bash -c の中で展開する
  env -i PATH="${SRC_VAULT_BIN}:${PATH_WITH_STUBS}" FAKE_VAULT_CASE="$1" \
    bash -c "${SOURCE_PW_BLOCK}"$'\n''printf "pw=%s len=%d set=%s\n" "${ANALYTICS_SOURCE_DB_PASSWORD:-}" "${#ANALYTICS_SOURCE_DB_PASSWORD}" "${ANALYTICS_SOURCE_DB_PASSWORD+yes}"' 2>&1
}
[[ -n "$SOURCE_PW_BLOCK" ]] || { echo "spec: ⑪の source_db_password の行を案内から抜き出せない"; exit 1; }
check "⑪は Vault に source_db_password があれば使い回す（登録済みのデータソースとずらさない）" 0 "^pw=existing-pw-VALUE len=17 set=yes$" \
  run_source_pw value
check "⑪は成功時の標準エラーの警告を値に混ぜない" 0 "!pw=.*WARNING" \
  run_source_pw value
check "⑪はパスが無ければ（No value found at）32 文字で作る" 0 "len=32 set=yes$" \
  run_source_pw no_path
check "⑪はキーが無ければ（Field ... not present）32 文字で作る" 0 "len=32 set=yes$" \
  run_source_pw no_field
check "⑪は Vault を読めない（403）ときは作らず、変数を空のままにする" 0 "^pw= len=0 set=$" \
  run_source_pw forbidden
check "⑪は Vault を読めない（403）ことを名指しする" 0 "⚠️ Vault を読めないので source_db_password を作らない" \
  run_source_pw forbidden
check "⑪は Vault に接続できないときも作らない" 0 "^pw= len=0 set=$" \
  run_source_pw refused
check "⑪は値が変わったら登録し直す（unregister --cascade）と案内する" 0 "unregister --cascade から流し直す" show_put_vault_out
check "カタログ DB のユーザー名は analytics" 0 "ANALYTICS_DB_USERNAME=analytics " show_put_vault_out
check "Analytics のライセンスは JSON 1 行の値だけを貼ると案内する（Spark 設定の行ごと貼らない）" 0 "Analytics Server 用の JSON 1 行" show_put_vault_out
check "Analytics のライセンスは JSON として読めるかを登録前に検証させる" 0 'ANALYTICS_LICENSE_KEY.*json\.load' show_put_vault_out
check "メータリングのキーを Vault に書かない（GCP は Workload Identity。）" 0 "!secret/test/scalardb-analytics-metering" show_put_vault_out
check "Analytics の証明書は登録前に検証させる" 0 'ANALYTICS_CERT_PEM.*openssl x509 -noout' show_put_vault_out

# --- 30b. create-db-roles
write_gcloud_stub "$DB_ROLES_GCLOUD_OK"
DB_ROLES_OUT="$(run_sut_on GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-1.json" -- create-db-roles --dry-run 2>&1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
show_db_roles_out() { printf '%s\n' "$DB_ROLES_OUT"; }

check "カタログ DB の PSC 内部アドレス（platform_secrets.database_endpoints.analytics-catalog-db）を案内する" 0 "analytics-catalog-db）?（PSC 内部アドレス: 10\.20\.30\.41|host=10\.20\.30\.41 port=5432 dbname=postgres user=dbadmin" show_db_roles_out
check "カタログ DB の管理者パスワードの Secret 名を案内する" 0 "my-infra-test-analytics-catalog-db-master-password" show_db_roles_out
check "カタログ DB のサーバー CA は app-db とは別のファイルに置く" 0 "analytics-catalog-db-server-ca.pem" show_db_roles_out
check "カタログ DB の接続は自分の CA で検証する（app-db の CA ファイルを使い回さない）" 0 \
  "host=10\.20\.30\.41 port=5432 dbname=postgres user=dbadmin sslmode=verify-ca sslrootcert=\\\$\{HOME\}/analytics-catalog-db-server-ca\.pem" show_db_roles_out
check "analytics ロールの作成 SQL を案内する" 0 "CREATE ROLE analytics LOGIN" show_db_roles_out
check "analytics データベースの OWNER は analytics" 0 "CREATE DATABASE analytics OWNER analytics" show_db_roles_out
# ⑪を流し直すと db_password が作り直され、⑧がロールのパスワードを替える。動いている Server は ESO の同期と
# 再起動まで古い値で接続するので、⑧の後に新しい値を読ませる手順が要る（名前はモジュールの ExternalSecret と chart の Deployment）。
check "⑧の後に ExternalSecret を同期し直す手順を案内する" 0 \
  "kubectl -n scalardb-analytics annotate externalsecret scalardb-analytics-server-secret force-sync=" show_db_roles_out
check "⑧の後に Analytics Server を再起動する手順を案内する" 0 \
  "kubectl -n scalardb-analytics rollout restart deployment/scalardb-analytics-server" show_db_roles_out
check "analytics のパスワードは Vault の db_password と同じ値（ANALYTICS_DB_PASSWORD）" 0 "getenv analytics_pw ANALYTICS_DB_PASSWORD" show_db_roles_out
check "analytics_reader ロールの作成 SQL を案内する" 0 "CREATE ROLE analytics_reader LOGIN" show_db_roles_out
check "analytics_reader のパスワードは Vault の source_db_password と同じ値（ANALYTICS_SOURCE_DB_PASSWORD）" 0 "getenv reader_pw ANALYTICS_SOURCE_DB_PASSWORD" show_db_roles_out
check "analytics_reader は scalardb データベースへ接続して権限を付ける" 0 "dbname=scalardb user=dbadmin sslmode=verify-ca" show_db_roles_out
check "scalardb が後から作るテーブルにも SELECT を既定権限で付ける（スキーマ投入のやり直しで読めなくなる）" 0 \
  "ALTER DEFAULT PRIVILEGES FOR ROLE scalardb GRANT SELECT ON TABLES TO analytics_reader" show_db_roles_out
check "scalardb が後から作るスキーマにも USAGE を既定権限で付ける（namespace が増えても読める）" 0 \
  "ALTER DEFAULT PRIVILEGES FOR ROLE scalardb GRANT USAGE ON SCHEMAS TO analytics_reader" show_db_roles_out
check "いまある scalardb 所有のスキーマに SELECT を付ける（スキーマ名を決め打ちしない）" 0 \
  'GRANT SELECT ON ALL TABLES IN SCHEMA %I TO analytics_reader.*nspowner' show_db_roles_out
check "いまある scalardb 所有のスキーマに USAGE を付ける（スキーマ名を決め打ちしない）" 0 \
  'GRANT USAGE ON SCHEMA %I TO analytics_reader.*nspowner' show_db_roles_out
check "analytics_reader に書き込み・DDL の権限を付けない" 0 \
  '!(GRANT|ALTER DEFAULT PRIVILEGES)[^|]*(INSERT|UPDATE|DELETE|TRUNCATE|ALL PRIVILEGES|CREATE ON)[^|]*analytics_reader' show_db_roles_out
# 実 PostgreSQL の検査（PostgreSQL 16 が無ければ SKIP）だけに頼らず、句が消えたことを文字列でも検知する。
check "analytics_reader の確認の write= はテーブルの書き込み権限まで見る（PostgreSQL の無い環境でも）" 0 \
  "has_table_privilege\\(current_user, format\\('%I\\.%I', schemaname, tablename\\), 'INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER'\\)" show_db_roles_out
check "analytics のログイン確認の期待値を案内する" 0 "LOGIN:analytics/analytics" show_db_roles_out
check "analytics_reader の確認の期待値（既定権限がスキーマとテーブルの両方・書き込み権限なし）を案内する" 0 \
  "READER:analytics_reader/scalardb:defacl=n:U,r:r:write=false" show_db_roles_out
check "SELECT できて INSERT できない陰性対照は、表ができた後（schema:load:gcp の後）に確かめると案内する" 0 \
  "INSERT INTO :t DEFAULT VALUES.*permission denied" show_db_roles_out
# 貼る対話シェルでは :? が後続を止めないので、空の変数を名指しする形にしてある（guidance-doesnt-paste）。
check "セッション再入時に Vault から読む値が空なら変数を名指しして Vault 到達不足を指す" 0 \
  'for v in ANALYTICS_DB_PASSWORD ANALYTICS_SOURCE_DB_PASSWORD CATALOG_DBADMIN_PASSWORD DBADMIN_PASSWORD; do .*Vault から読めていない' show_db_roles_out
check "Analytics の追加分で :? の独立した行を案内しない（対話シェルでは止まらない）" 0 \
  '!: "\$\{(ANALYTICS_[A-Z_]+|CATALOG_DBADMIN_PASSWORD):\?' show_db_roles_out

# ⑦ の空チェックを対話シェルに貼ったときの出力。空の変数だけを名指しする。
EMPTY_CHECK_LINE="$(grep -E '^[[:space:]]*for v in ANALYTICS_DB_PASSWORD ANALYTICS_SOURCE_DB_PASSWORD ' <<<"$DB_ROLES_OUT" | head -1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_empty_check() {
  printf '%s\n' "$EMPTY_CHECK_LINE" | env -i PATH="$PATH_WITH_STUBS" HOME="$PASTE_HOME" "$@" bash --norc --noprofile --noediting -i 2>&1
}
check "⑦の空チェックを対話シェルに貼ると、空の変数を名指しする" 0 "⚠️ ANALYTICS_SOURCE_DB_PASSWORD が空です" \
  run_empty_check ANALYTICS_DB_PASSWORD=a CATALOG_DBADMIN_PASSWORD=c
check "⑦の空チェックは、値が入っている変数を名指ししない" 0 "!⚠️ ANALYTICS_DB_PASSWORD が空です" \
  run_empty_check ANALYTICS_DB_PASSWORD=a CATALOG_DBADMIN_PASSWORD=c

# gcloud が失敗すると pbcopy は空を受け取り、画面には何も出ないまま空のクリップボードで踏み台に進む。
PBPASTE_STUB="${TMPWORK}/pbpaste-stub"; mkdir -p "$PBPASTE_STUB"
# shellcheck disable=SC2016  # スタブの中身。$PBPASTE_VALUE はスタブの実行時に展開する
printf '#!/bin/bash\nprintf "%%s" "${PBPASTE_VALUE-}"\n' > "${PBPASTE_STUB}/pbpaste"; chmod +x "${PBPASTE_STUB}/pbpaste"
CLIPBOARD_CHECK_LINE="$(grep -E '^[[:space:]]*pbpaste \| grep -q \.' <<<"$DB_ROLES_OUT" | head -1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_clipboard_check() {
  printf '%s\n' "$CLIPBOARD_CHECK_LINE" | env -i PATH="${PBPASTE_STUB}:${PATH_WITH_STUBS}" HOME="$PASTE_HOME" "$@" bash --norc --noprofile --noediting -i 2>&1
}
# shellcheck disable=SC2016  # $1 は bash -c の中で展開する
check "pbcopy の後のクリップボード確認は app-db とカタログ DB の両方にある" 0 '^2$' \
  bash -c 'grep -cE "^[[:space:]]*pbpaste \| grep -q \." <<<"$1"' _ "$DB_ROLES_OUT"
check "クリップボードが空なら名指しする（gcloud が失敗した）" 0 "⚠️ クリップボードが空です" \
  run_clipboard_check PBPASTE_VALUE=
check "クリップボードに値があれば何も言わない" 0 "!⚠️" \
  run_clipboard_check PBPASTE_VALUE=pw

# ④ の read -rs の行だけを流して⑤へ進む経路では、⑦の空チェックを通らない。その行自体が空を名指しする。
# 貼った値は read の標準入力として渡す。
DBADMIN_READ_LINE="$(grep -E '^[[:space:]]*printf "Cloud SQL 管理者パスワード: "; read -rs DBADMIN_PASSWORD' <<<"$DB_ROLES_OUT" | head -1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_dbadmin_read() {
  printf '%s\n' "${1-}" | env -i PATH="$PATH_WITH_STUBS" HOME="$PASTE_HOME" bash --norc --noprofile -c "$DBADMIN_READ_LINE" 2>&1
}
check "④の read -rs DBADMIN_PASSWORD に空を貼ると名指しする" 0 "⚠️ DBADMIN_PASSWORD が空です（ローカル PC のクリップボード" \
  run_dbadmin_read ''
check "④の read -rs DBADMIN_PASSWORD に値を貼れば何も言わない" 0 "!⚠️" \
  run_dbadmin_read 'admin-pw'

# ⑥ カタログ DB の CA の書き出し。2つ目の printf ブロックが gcloud の返した PEM をそのまま書く。
CATALOG_CA_BLOCK="$(PASTE_START="> ~/analytics-catalog-db-server-ca.pem" awk '
  { lines[NR] = $0 }
  index($0, ENVIRON["PASTE_START"]) { last = NR }
  END { for (i = last; i >= 1; i--) if (lines[i] ~ /printf .%s\\n. \\$/) { start = i; break }
        for (i = start; i <= last; i++) print lines[i] }' <<<"$DB_ROLES_OUT")"
rm -f "${PASTE_HOME}/analytics-catalog-db-server-ca.pem"
env -i PATH="${PASTE_STUB}:${PATH_WITH_STUBS}" HOME="$PASTE_HOME" bash -c "$CATALOG_CA_BLOCK" >/dev/null 2>&1
expect_eq "⑥を貼るとカタログ DB のサーバー CA がそのまま踏み台に書き出される" \
  "$STUB_CA_PEM" \
  "$(cat "${PASTE_HOME}/analytics-catalog-db-server-ca.pem" 2>&1)"

# ⑨ analytics_reader の SQL を貼ったとき、psql が受け取る標準入力（ここが権限の実体）。
READER_BLOCK="$(PASTE_START='\getenv reader_pw' awk '
  { lines[NR] = $0 }
  index($0, ENVIRON["PASTE_START"]) { hit = NR }
  END { for (i = hit; i >= 1; i--) if (lines[i] ~ /printf .%s\\n. \\$/) { start = i; break }
        for (i = start; i <= NR; i++) { print lines[i]; if (lines[i] !~ /\\$/) break } }' <<<"$DB_ROLES_OUT")"
rm -f "${TMPWORK}/psql-stdin" "${TMPWORK}/psql-args" "${TMPWORK}/psql-pgpw"
env -i PATH="${PASTE_STUB}:${PATH_WITH_STUBS}" HOME="$PASTE_HOME" \
  ANALYTICS_SOURCE_DB_PASSWORD='reader-pw-VALUE' DBADMIN_PASSWORD='dbadmin-pw' \
  PSQL_CAPTURE_STDIN="${TMPWORK}/psql-stdin" PSQL_CAPTURE_ARGS="${TMPWORK}/psql-args" PSQL_CAPTURE_PGPASSWORD="${TMPWORK}/psql-pgpw" \
  bash -c "$READER_BLOCK" >/dev/null 2>&1
check "⑨を貼ると analytics_reader のパスワードは SQL にもコマンドラインにも展開されない" 0 "!reader-pw-VALUE" \
  cat "${TMPWORK}/psql-stdin" "${TMPWORK}/psql-args"
# 空文字の変数は \getenv を通り、ALTER ROLE ... PASSWORD '' が既存のパスワードを消す（PostgreSQL 15 で実測。
# 構文エラーで止まるのは未定義のときだけ）。⑤⑧⑨は先頭の [ -n ] で、どれかが空なら psql を呼ばない。
ANALYTICS_BLOCK="$(PASTE_START='\getenv analytics_pw' awk '
  { lines[NR] = $0 }
  index($0, ENVIRON["PASTE_START"]) { hit = NR }
  END { for (i = hit; i >= 1; i--) if (lines[i] ~ /printf .%s\\n. \\$/) { start = i; break }
        for (i = start; i <= NR; i++) { print lines[i]; if (lines[i] !~ /\\$/) break } }' <<<"$DB_ROLES_OUT")"
#   psql_called <ブロック> <環境変数の割り当て...>   貼ったときに psql が呼ばれたか
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
psql_called() {
  local block="$1"; shift
  rm -f "${TMPWORK}/psql-called-stdin"
  env -i PATH="${PASTE_STUB}:${PATH_WITH_STUBS}" HOME="$PASTE_HOME" \
    PSQL_CAPTURE_STDIN="${TMPWORK}/psql-called-stdin" PSQL_CAPTURE_ARGS=/dev/null PSQL_CAPTURE_PGPASSWORD=/dev/null \
    "$@" bash -c "$block" >/dev/null 2>&1
  if [[ -e "${TMPWORK}/psql-called-stdin" ]]; then echo CALLED; else echo NOT_CALLED; fi
}
check "⑤は変数が全部埋まっていれば psql を呼ぶ（陽性対照）" 0 "^CALLED$" \
  psql_called "$SQL_BLOCK" DBADMIN_PASSWORD=a SCALARDB_DB_PASSWORD=s KEYCLOAK_DB_PASSWORD=k
# 関門の変数は 1 つずつ空にして確かめる（まとめて外す変異だけだと、1 つの条件が抜けても落ちない）。
#   guard_case <段> <ブロック> <空にする変数> <関門の全変数...>
guard_case() {
  local step="$1" block="$2" empty="$3"; shift 3
  local -a envs=() v
  for v in "$@"; do if [[ "$v" == "$empty" ]]; then envs+=("${v}="); else envs+=("${v}=x"); fi; done
  check "${step}は ${empty} が空文字なら psql を呼ばない（空のパスワードで既存を消さない）" 0 "^NOT_CALLED$" \
    psql_called "$block" "${envs[@]}"
}
for v in SCALARDB_DB_PASSWORD KEYCLOAK_DB_PASSWORD DBADMIN_PASSWORD; do
  guard_case ⑤ "$SQL_BLOCK" "$v" SCALARDB_DB_PASSWORD KEYCLOAK_DB_PASSWORD DBADMIN_PASSWORD
done
for v in ANALYTICS_DB_PASSWORD CATALOG_DBADMIN_PASSWORD; do
  guard_case ⑧ "$ANALYTICS_BLOCK" "$v" ANALYTICS_DB_PASSWORD CATALOG_DBADMIN_PASSWORD
done
for v in ANALYTICS_SOURCE_DB_PASSWORD DBADMIN_PASSWORD; do
  guard_case ⑨ "$READER_BLOCK" "$v" ANALYTICS_SOURCE_DB_PASSWORD DBADMIN_PASSWORD
done

# 関門は黙って流さないので、その直前の行で空の変数と段を名指しする（前提の名前を出す）。
#   guard_warn <段> <空にする変数> <その他の変数=値...>
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
guard_warn() {
  local step="$1" empty="$2"; shift 2
  local line
  line="$(grep -E "^[[:space:]]*for v in .*; do .*が空なので${step}の SQL は流さない" <<<"$DB_ROLES_OUT" | head -1)"
  [[ -n "$line" ]] || { echo "案内に${step}の名指しの行が無い"; return 1; }
  env -i PATH="$PATH_WITH_STUBS" HOME="$PASTE_HOME" "${empty}=" "$@" bash -c "$line" 2>&1
}
check "⑤の直前の行は、空の DBADMIN_PASSWORD を名指しする" 0 "⚠️ DBADMIN_PASSWORD が空なので⑤の SQL は流さない" \
  guard_warn ⑤ DBADMIN_PASSWORD SCALARDB_DB_PASSWORD=x KEYCLOAK_DB_PASSWORD=x
check "⑧の直前の行は、空の CATALOG_DBADMIN_PASSWORD を名指しする" 0 "⚠️ CATALOG_DBADMIN_PASSWORD が空なので⑧の SQL は流さない" \
  guard_warn ⑧ CATALOG_DBADMIN_PASSWORD ANALYTICS_DB_PASSWORD=x
check "⑨の直前の行は、空の DBADMIN_PASSWORD を名指しする" 0 "⚠️ DBADMIN_PASSWORD が空なので⑨の SQL は流さない" \
  guard_warn ⑨ DBADMIN_PASSWORD ANALYTICS_SOURCE_DB_PASSWORD=x
check "⑨の直前の行は、値が入っている変数を名指ししない" 0 "!ANALYTICS_SOURCE_DB_PASSWORD が空" \
  guard_warn ⑨ DBADMIN_PASSWORD ANALYTICS_SOURCE_DB_PASSWORD=x
check "⑦の空チェックは DBADMIN_PASSWORD も名指しする（入り直したセッションで⑨が黙って流れないのを防ぐ）" 0 "⚠️ DBADMIN_PASSWORD が空です" \
  run_empty_check ANALYTICS_DB_PASSWORD=a ANALYTICS_SOURCE_DB_PASSWORD=b CATALOG_DBADMIN_PASSWORD=c
check "⑨を貼ると scalardb データベースへ管理者として接続する" 0 "dbname=scalardb user=dbadmin" cat "${TMPWORK}/psql-args"
check "⑨を貼ると psql の標準入力に既定権限の設定が渡る" 0 "ALTER DEFAULT PRIVILEGES FOR ROLE scalardb GRANT SELECT ON TABLES TO analytics_reader" cat "${TMPWORK}/psql-stdin"
check "⑨を貼ると、既定権限の設定に要った scalardb への所属を最後に REVOKE する（dbadmin に残さない）" 0 "^REVOKE scalardb FROM dbadmin;$" tail -1 "${TMPWORK}/psql-stdin"

# 実 PostgreSQL に流して権限の効果を見る。案内の SQL が構文として通っても、権限が足りるとは限らない。
# ローカルの postgres があるときだけ（無ければ飛ばす。CI のイメージには入っていない）。
# SPEC_PG16_DIRS= で空にすると、PostgreSQL 16 の無い CI と同じ条件で回せる（SKIP に頼る検査の見逃しを手元で確かめる）。
PG16_BIN=""
for d in ${SPEC_PG16_DIRS-/opt/homebrew/opt/postgresql@16/bin /usr/lib/postgresql/16/bin}; do [[ -x "$d/postgres" ]] && PG16_BIN="$d" && break; done
if [[ -n "$PG16_BIN" ]]; then
  PGT="${TMPWORK}/pgt"; rm -rf "$PGT"; mkdir -p "$PGT"
  READER_SQL="$(cat "${TMPWORK}/psql-stdin")"
  # shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
  pg_privilege_report() {
    export LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8
    export PATH="${PG16_BIN}:$PATH"
    # 変異テストは spec を複製して並列に回すので、固定ポートだとぶつかる。空いているポートを取る。
    local port
    port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
    initdb -D "${PGT}/data" -U postgres -A trust --locale=C -E UTF8 >/dev/null 2>&1 || { echo "initdb 失敗"; return 0; }
    pg_ctl -D "${PGT}/data" -o "-p ${port} -k ${PGT}" -l "${PGT}/log" -w start >/dev/null 2>&1 || { echo "起動失敗"; return 0; }
    # shellcheck disable=SC2064
    trap "pg_ctl -D '${PGT}/data' stop >/dev/null 2>&1" RETURN
    local P=(psql -X -q -tA -p "$port" -h "$PGT")
    "${P[@]}" -U postgres -d postgres -c "CREATE ROLE dbadmin LOGIN CREATEROLE CREATEDB" >/dev/null
    # ⑤ と同じ流れ。Cloud SQL の dbadmin が scalardb を作る（作成者だけが GRANT scalardb TO dbadmin できる）。
    "${P[@]}" -U dbadmin -d postgres -c "CREATE ROLE scalardb LOGIN" >/dev/null
    "${P[@]}" -U dbadmin -d postgres -c "GRANT scalardb TO dbadmin" >/dev/null
    "${P[@]}" -U dbadmin -d postgres -c "CREATE DATABASE scalardb OWNER scalardb" >/dev/null
    "${P[@]}" -U dbadmin -d postgres -c "REVOKE scalardb FROM dbadmin" >/dev/null
    "${P[@]}" -U scalardb -d scalardb -c "CREATE SCHEMA scalardb; CREATE TABLE scalardb.metadata(a int); CREATE SCHEMA coordinator; CREATE TABLE coordinator.state(tx_id text PRIMARY KEY); CREATE SCHEMA test; CREATE TABLE test.orders(order_id text)" >/dev/null
    local sql_file="${PGT}/reader.sql"
    # 案内の SQL に psql 変数 reader_pw を渡す（\getenv は環境変数から読む）。
    printf '%s\n' "$READER_SQL" > "$sql_file"
    ANALYTICS_SOURCE_DB_PASSWORD=reader-pw "${P[@]}" -U dbadmin -d scalardb -f "$sql_file" >/dev/null 2>&1
    # スキーマ投入のやり直し（DROP して作り直す）と、後から増える namespace
    "${P[@]}" -U scalardb -d scalardb -c "DROP TABLE test.orders; CREATE TABLE test.orders(order_id text); CREATE SCHEMA newns; CREATE TABLE newns.t(a int)" >/dev/null
    local s r=""
    for s in scalardb.metadata coordinator.state test.orders newns.t; do
      r+="select:${s}=$("${P[@]}" -U analytics_reader -d scalardb -c "SELECT count(*) FROM ${s}" 2>&1 | head -1) "
    done
    r+="insert=$("${P[@]}" -U analytics_reader -d scalardb -c "INSERT INTO test.orders DEFAULT VALUES" 2>&1 | head -1) "
    r+="ddl=$("${P[@]}" -U analytics_reader -d scalardb -c "CREATE TABLE test.x(a int)" 2>&1 | head -1) "
    r+="verify=$("${P[@]}" -U analytics_reader -d scalardb -c "$READER_VERIFY_SQL" 2>&1 | head -1) "
    # 既定権限で書き込みまで付けた（誤った）状態でも、確認の SQL が期待値と違う文字列を返すこと（陰性対照）
    printf '%s\n' 'GRANT scalardb TO dbadmin;' 'ALTER DEFAULT PRIVILEGES FOR ROLE scalardb GRANT ALL ON TABLES TO analytics_reader;' 'REVOKE scalardb FROM dbadmin;' \
      | "${P[@]}" -U dbadmin -d scalardb >/dev/null 2>&1
    r+="verify_overgrant=$("${P[@]}" -U analytics_reader -d scalardb -c "$READER_VERIFY_SQL" 2>&1 | head -1) "
    # 既存のテーブルに直接 INSERT を付けた状態は write=true になること（既定権限はこれから作るテーブルにしか効かない）
    "${P[@]}" -U scalardb -d scalardb -c "GRANT INSERT ON test.orders TO analytics_reader" >/dev/null 2>&1
    r+="verify_insert=$("${P[@]}" -U analytics_reader -d scalardb -c "$READER_VERIFY_SQL" 2>&1 | head -1)"
    printf '%s\n' "$r"
  }
  # 確認の SQL は案内に出るものをそのまま使う（写しを持たない）。
  READER_VERIFY_SQL="$(sed -nE "s/^[[:space:]]*-tA -c \"(SELECT 'READER:'.*)\"$/\1/p" <<<"$DB_ROLES_OUT" | head -1)"
  [[ -n "$READER_VERIFY_SQL" ]] || { echo "spec: 案内から analytics_reader の確認の SQL を抜き出せない"; exit 1; }
  PG_REPORT="$(pg_privilege_report)"
  # shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
  show_pg_report() { printf '%s\n' "$PG_REPORT"; }
  check "実 PostgreSQL: analytics_reader は scalardb 所有の全スキーマの表（メタデータ・coordinator・namespace）を SELECT できる" 0 \
    "select:scalardb.metadata=0 select:coordinator.state=0 select:test.orders=0" show_pg_report
  check "実 PostgreSQL: スキーマ投入をやり直しても、後から増えた namespace でも SELECT できる（既定権限）" 0 \
    "select:test.orders=0 select:newns.t=0" show_pg_report
  check "実 PostgreSQL: analytics_reader は INSERT できない（陰性対照）" 0 "insert=ERROR:  permission denied for table orders" show_pg_report
  check "実 PostgreSQL: analytics_reader は DDL できない" 0 "ddl=ERROR:  permission denied for schema test" show_pg_report
  check "実 PostgreSQL: 案内の確認 SQL が期待値の文字列を返す" 0 "verify=READER:analytics_reader/scalardb:defacl=n:U,r:r:write=false" show_pg_report
  check "実 PostgreSQL: 既定権限で書き込みまで付けると、案内の確認 SQL の defacl が変わる" 0 \
    "verify_overgrant=READER:analytics_reader/scalardb:defacl=n:U,r:arwdDxt:" show_pg_report
  check "実 PostgreSQL: 既存のテーブルに INSERT を付けると、案内の確認 SQL は write=true を返す" 0 \
    "verify_insert=READER:analytics_reader/scalardb:defacl=n:U,r:arwdDxt:write=true" show_pg_report
else
  # 黙って飛ばさない。CI のイメージには PostgreSQL が無いので、ここで飛ばした件数を SKIP として数えて
  # 件数の照合に含める（照合から外すと、手元でも CI でも「消えた」ことに気づけない）。
  for name in \
    "実 PostgreSQL: analytics_reader は scalardb 所有の全スキーマの表（メタデータ・coordinator・namespace）を SELECT できる" \
    "実 PostgreSQL: スキーマ投入をやり直しても、後から増えた namespace でも SELECT できる（既定権限）" \
    "実 PostgreSQL: analytics_reader は INSERT できない（陰性対照）" \
    "実 PostgreSQL: analytics_reader は DDL できない" \
    "実 PostgreSQL: 案内の確認 SQL が期待値の文字列を返す" \
    "実 PostgreSQL: 既定権限で書き込みまで付けると、案内の確認 SQL の defacl が変わる" \
    "実 PostgreSQL: 既存のテーブルに INSERT を付けると、案内の確認 SQL は write=true を返す"; do
    skip_check "$name" "PostgreSQL 16 が無い（/opt/homebrew/opt/postgresql@16/bin・/usr/lib/postgresql/16/bin）"
  done
fi

# 非対話の確認の関門。貼り付けた値が違えば完了と言わない（Enter だけでは通らない）。
write_gcloud_stub "$DB_ROLES_GCLOUD_OK"
GOOD_ANSWERS=("" "" "" "LOGIN:scalardb/scalardb" "LOGIN:keycloak/keycloak" "LOGIN:analytics/analytics" "READER:analytics_reader/scalardb:defacl=n:U,r:r:write=false")
answers "${GOOD_ANSWERS[@]}"
check "create-db-roles: 4つの確認がすべて期待どおりなら完了" 0 "create-db-roles 完了" \
  run_after_enter_on create-db-roles GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-1.json"
answers "" "" "" "LOGIN:scalardb/scalardb" "LOGIN:keycloak/keycloak" "LOGIN:analytics/scalardb" "READER:analytics_reader/scalardb:defacl=n:U,r:r:write=false"
check "create-db-roles: analytics のログイン確認が違えば完了と言わない" nonzero "analytics のログイン確認が一致しませんでした" \
  run_after_enter_on create-db-roles GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-1.json"
answers "" "" "" "LOGIN:scalardb/scalardb" "LOGIN:keycloak/keycloak" "LOGIN:analytics/analytics" "READER:analytics_reader/scalardb:defacl=r:r:write=false"
check "create-db-roles: 既定権限がスキーマに付いていなければ完了と言わない" nonzero "analytics_reader の確認が一致しませんでした" \
  run_after_enter_on create-db-roles GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-1.json"
answers "" "" "" "LOGIN:scalardb/scalardb" "LOGIN:keycloak/keycloak" "LOGIN:analytics/analytics" "READER:analytics_reader/scalardb:defacl=n:U,r:r:write=true"
check "create-db-roles: analytics_reader に書き込み権限があれば完了と言わない" nonzero "analytics_reader の確認が一致しませんでした" \
  run_after_enter_on create-db-roles GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-1.json"
check "create-db-roles: 有効ならカタログ DB のアドレスが無ければ進まない" nonzero "analytics-catalog-db のアドレスがありません" \
  run_sut_on GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-no-catalog.json" -- create-db-roles --dry-run

# --- 30c. register-analytics-datasource
check "無効の間は何も案内せず成功で抜ける（all を通しで流せる）" 0 "ScalarDB Analytics は無効.*登録しない" \
  run_sut -- register-analytics-datasource
check "無効のときは踏み台の案内を出さない" 0 '!手動作業が必要' \
  run_sut -- register-analytics-datasource


# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_register_on() {
  in_env GCP_STUB_MAIN_ROOT="$ANALYTICS_ON_ROOT" GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-1.json" -- \
    bash "${ANALYTICS_ON_ROOT}/scripts/setup-gcp-test.sh" register-analytics-datasource --dry-run
}
write_gcloud_stub "$DB_ROLES_GCLOUD_OK"
REG_OUT="$(run_register_on 2>&1)"
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
show_reg_out() { printf '%s\n' "$REG_OUT"; }
check "有効なら踏み台での登録手順を案内する" 0 "【踏み台】カタログ default とデータソース app-data を登録する" show_reg_out
check "app-db の PSC 内部アドレスを案内する" 0 "export APP_DB_HOST=10\.20\.30\.40" show_reg_out
check "Analytics CLI は 3.19.0 のイメージ" 0 "ANALYTICS_CLI_IMAGE=ghcr.io/scalar-labs/scalardb-analytics-cli:3\.19\.0" show_reg_out
check "AWS の 3.17 の方式（--provider-json）を写さない" 0 "!--provider-json" show_reg_out
check "3.17 のコマンド名（data-source delete）を案内しない" 0 "!data-source delete" show_reg_out
check "provider は標準入力で渡す（パスワードを kubectl の引数と Pod spec に載せない）" 0 "--provider-stdin" show_reg_out
check "登録のユーザーは analytics_reader（所有者ロール scalardb を使わない）" 0 '"scalar.db.username": "analytics_reader"' show_reg_out
check "登録のユーザーに scalardb を使わない" 0 '!"scalar.db.username": "scalardb"' show_reg_out
check "パスワードは Vault の source_db_password から読む" 0 "vault kv get -field=source_db_password secret/test/scalardb-analytics" show_reg_out
check "CLI の接続先は ConfigMap analytics-cli-server-props" 0 "analytics-cli-server-props" show_reg_out
check "登録内容に含まれるパスワードを伏せる（analytics_mask を通す）" 0 "--provider-stdin 2>&1 \| analytics_mask" show_reg_out
check "登録済みならカタログを作り直さない（一覧で判定してから作る）" 0 "analytics_listed default catalog list \|\| analytics_cli catalog create --catalog default" show_reg_out
check "登録済みならデータソースを登録し直さない" 0 "analytics_listed app-data data-source list --catalog default" show_reg_out
check "データソースを登録するとパスワードがカタログ DB にも保存されることを書く" 0 "カタログ DB にも保存される" show_reg_out
check "パスワードを替えたら登録し直すと書く" 0 "analytics_reader のパスワードを替えたら登録し直す" show_reg_out
check "確認の期待値を案内する" 0 "catalog=yes data_source=yes" show_reg_out
check "登録手順も --dry-run は人間の作業を待たない" 0 "人間の作業を待たずに進む" show_reg_out

# 登録の確認の関門。貼った値が違えば完了と言わない（Enter だけでは通らない）。
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_register_answering() {
  in_env GCP_STUB_MAIN_ROOT="$ANALYTICS_ON_ROOT" SPEC_ANSWERS="${TMPWORK}/answers.txt" GCP_STUB_PLATFORM_SECRETS_JSON="${TMPWORK}/platform-secrets-1.json" -- \
    bash "$DRIVER" "$ANALYTICS_ON_ROOT" register-analytics-datasource step_main_answering
}
answers "" "catalog=yes data_source=yes"
check "register-analytics-datasource: 確認の出力が期待どおりなら完了" 0 "register-analytics-datasource 完了" run_register_answering
answers "" "catalog=yes data_source=no"
check "register-analytics-datasource: データソースが一覧に無ければ完了と言わない" nonzero "登録の確認が一致しませんでした" run_register_answering
answers "" "catalog=no data_source=no"
check "register-analytics-datasource: カタログが一覧に無ければ完了と言わない" nonzero "登録の確認が一致しませんでした" run_register_answering
answers "" ""
check "register-analytics-datasource: Enter だけでは通らない" nonzero "登録の確認が一致しませんでした" run_register_answering
check "register-analytics-datasource: PAT が無ければ環境変数の不足として止まる" nonzero "TF_HTTP_PASSWORD" \
  in_env TF_HTTP_PASSWORD= -- bash "${ANALYTICS_ON_ROOT}/scripts/setup-gcp-test.sh" register-analytics-datasource

# --- 踏み台に貼る関数を、スタブの kubectl で実際に動かす。
ANALYTICS_HELPERS="$(run_drv -- register-analytics-datasource analytics_helpers_text)"
AH_BIN="${TMPWORK}/ah-bin"; mkdir -p "$AH_BIN"
cat > "${AH_BIN}/kubectl" <<'AHK'
#!/bin/bash
# 引数を記録し、標準入力を読み切って記録する（-i で標準入力が届くことの確認）。
printf '%s\n' "$@" > "$AH_KARGS"
cat > "$AH_KSTDIN"
printf '%s\n' "${AH_KOUT:-}"
AHK
chmod +x "${AH_BIN}/kubectl"

#   run_helpers <env...> -- <bash の本文>   helpers を定義した bash で本文を実行する
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_helpers() {
  local -a envs=()
  while (( $# )) && [[ "$1" != "--" ]]; do envs+=("$1"); shift; done
  shift
  local body="$1"; shift
  env -i PATH="${AH_BIN}:${PATH_WITH_STUBS}" AH_KARGS="${TMPWORK}/ah-kargs" AH_KSTDIN="${TMPWORK}/ah-kstdin" \
    ANALYTICS_CLI_IMAGE=ghcr.io/scalar-labs/scalardb-analytics-cli:3.19.0 ${envs[@]+"${envs[@]}"} \
    bash -c "${ANALYTICS_HELPERS}"$'\n'"${body}" _ "$@"
}
[[ -n "$ANALYTICS_HELPERS" ]] || { echo "spec: analytics_helpers_text が空"; exit 1; }

# analytics_listed: 名前の完全一致で判定する。一覧の形は 3.19.0 の CLI の実物（minikube の
# catalog list / data-source list の出力）を写した: {"message":"Success","result":[{"id":"...","name":"..."}]}
# shellcheck disable=SC2016  # 本文は helpers を定義した bash の中で展開する
LISTED_BODY='analytics_cli() { printf "%s\n" "$FAKE_LIST"; }
analytics_listed "$1" catalog list && echo YES || echo NO'
check "analytics_listed: 一覧に名前があれば真" 0 "^YES$" run_helpers FAKE_LIST='{"message":"Success","result":[{"id":"00000000-0000-4000-8000-000000000001","name":"default"}]}' -- "$LISTED_BODY" default
check "analytics_listed: 空白入りの JSON でも真" 0 "^YES$" run_helpers FAKE_LIST='[ { "name" : "default" } ]' -- "$LISTED_BODY" default
check "analytics_listed: data-source list の実物の形（provider の configs 入り）でも名前で判定する" 0 "^YES$" run_helpers \
  FAKE_LIST='{"message":"Success","result":[{"id":"00000002","catalogId":"00000000","name":"app-data","provider":{"configs":{"scalar.db.username":"analytics_reader","scalar.db.password":"***"},"type":"scalardb"}}]}' \
  -- "$LISTED_BODY" app-data
check "analytics_listed: 一覧が空なら偽（作る側へ進む）" 0 "^NO$" run_helpers FAKE_LIST='{"message":"Success","result":[]}' -- "$LISTED_BODY" default
check "analytics_listed: 名前の一部が同じ別のものは偽" 0 "^NO$" run_helpers FAKE_LIST='{"message":"Success","result":[{"id":"x","name":"default2"}]}' -- "$LISTED_BODY" default
# 失敗した CLI の出力に名前が混ざっていても信用しない（出力が空の偽物だと、終了コードを見ていなくても NO になり区別できない）。
# shellcheck disable=SC2016  # 本文は helpers を定義した bash の中で展開する
check "analytics_listed: CLI が失敗したら、出力に名前があっても偽（登録済みと取り違えない）" 0 "^NO$" run_helpers \
  FAKE_LIST='{"message":"Success","result":[{"id":"00000000","name":"default"}]}' -- \
  'analytics_cli() { printf "%s\n" "$FAKE_LIST"; return 1; }
analytics_listed default catalog list && echo YES || echo NO'

# 冪等性: 登録済みなら作成を呼ばない / 無ければ呼ぶ。案内の④と同じ形の1行をそのまま動かす。
# shellcheck disable=SC2016  # 本文は helpers を定義した bash の中で展開する
ENSURE_BODY='CALLS=""
analytics_cli() { if [[ "$1" == "catalog" && "$2" == "list" ]]; then printf "%s\n" "$FAKE_LIST"; else CALLS+="$* "; fi; }
analytics_listed default catalog list || analytics_cli catalog create --catalog default
echo "calls=[${CALLS}]"'
check "④: カタログが在れば create を呼ばない（何度流しても同じ結果）" 0 "calls=\[\]" run_helpers FAKE_LIST='{"message":"Success","result":[{"id":"00000000-0000-4000-8000-000000000001","name":"default"}]}' -- "$ENSURE_BODY"
check "④: カタログが無ければ create --catalog default を呼ぶ" 0 "calls=\[catalog create --catalog default \]" run_helpers FAKE_LIST='{"message":"Success","result":[]}' -- "$ENSURE_BODY"

# 秘密の伏せ字。登録の応答にはパスワードがそのまま返る。
check "analytics_mask: 応答のパスワードを伏せる" 0 '"scalar.db.password":"\*\*\*"' \
  run_helpers -- 'echo "{\"type\":\"scalardb\",\"configs\":{\"scalar.db.password\":\"s3cr3t-VALUE\"}}" | analytics_mask'
check "analytics_mask: 値が残らない" 0 "!s3cr3t-VALUE" \
  run_helpers -- 'echo "{\"configs\":{\"scalar.db.password\":\"s3cr3t-VALUE\"},\"password\" : \"s3cr3t-VALUE\"}" | analytics_mask'

# provider JSON
check "analytics_provider_json: app-db の scalardb データベースの JDBC を指す" 0 \
  'jdbc:postgresql://10\.20\.30\.40:5432/scalardb' \
  run_helpers APP_DB_HOST=10.20.30.40 ANALYTICS_SOURCE_DB_PASSWORD=rp -- 'analytics_provider_json'
check "analytics_provider_json: ユーザーは analytics_reader" 0 '"scalar.db.username": "analytics_reader"' \
  run_helpers APP_DB_HOST=10.20.30.40 ANALYTICS_SOURCE_DB_PASSWORD=rp -- 'analytics_provider_json'
# 同じシェルにカタログ DB のパスワード（ANALYTICS_DB_PASSWORD）も入っている。登録に入るのは読み取りロールのもの。
check "analytics_provider_json: パスワードは読み取りロールのもの（カタログ DB のものと取り違えない）" 0 \
  '"scalar.db.password": "reader-pw"' \
  run_helpers APP_DB_HOST=10.20.30.40 ANALYTICS_DB_PASSWORD=catalog-pw ANALYTICS_SOURCE_DB_PASSWORD=reader-pw -- 'analytics_provider_json'
check "analytics_provider_json: type は scalardb" 0 '"type": "scalardb"' \
  run_helpers APP_DB_HOST=10.20.30.40 ANALYTICS_SOURCE_DB_PASSWORD=rp -- 'analytics_provider_json'
check "analytics_provider_json: パスワードが空なら出力しない（空のパスワードで登録しない）" nonzero "ANALYTICS_SOURCE_DB_PASSWORD" \
  run_helpers APP_DB_HOST=10.20.30.40 -- 'analytics_provider_json'
check "analytics_provider_json: 接続先が空なら出力しない" nonzero "APP_DB_HOST" \
  run_helpers ANALYTICS_SOURCE_DB_PASSWORD=rp -- 'analytics_provider_json'

# analytics_cli: kubectl run の引数。パスワードは標準入力で届き、引数に載らない。
rm -f "${TMPWORK}/ah-kargs" "${TMPWORK}/ah-kstdin"
run_helpers APP_DB_HOST=10.20.30.40 ANALYTICS_SOURCE_DB_PASSWORD=pw-NOT-IN-ARGS -- \
  'analytics_provider_json | analytics_cli data-source register --catalog default --data-source app-data --provider-stdin' >/dev/null 2>&1
check "analytics_cli: 3.19.0 のイメージで scalardb-analytics ns に使い捨て Pod を作る" 0 \
  "--image=ghcr.io/scalar-labs/scalardb-analytics-cli:3.19.0" cat "${TMPWORK}/ah-kargs"
check "analytics_cli: 標準入力を Pod へ渡す（-i）" 0 "^-i$" cat "${TMPWORK}/ah-kargs"
# --overrides はコンテナ定義を置き換えるので、-i だけでは Pod 側の stdin が開かない（minikube で
# "Provider payload cannot be empty" になるのを実測）。overrides のコンテナに stdin: true があること。
check "analytics_cli: overrides のコンテナが標準入力を開く（stdin: true）" 0 '"stdin": true' cat "${TMPWORK}/ah-kargs"
# scalardb-analytics には deny-all があり、ラベルの無い Pod は DNS も Server への 11051 も止まる
# （Dataplane V2 は強制する。minikube の既定の CNI は強制しないので実測では見えない）。
check "analytics_cli: overrides の Pod に deny-all を抜けるラベルが付く" 0 \
  '"metadata": \{"labels": \{"app.kubernetes.io/name": "scalardb-analytics-cli", "app": "analytics-cli", "team": "infra", "env": "test"\}\}' cat "${TMPWORK}/ah-kargs"
check "登録の失敗（標準入力が届かない）の手がかりを案内する" 0 "Provider payload cannot be empty" show_reg_out
check "一覧の応答にもパスワードが入ることを案内する" 0 "namespace list の応答にもパスワードが平文で入る" show_reg_out
# 3.19 の CLI に data-source delete は無い（minikube の --help で実測。unregister のみ）。namespace を取り込んだ
# データソースは --cascade が無いと消えない。⑤ は登録済みなら飛ばすので、登録し直す手順が別に要る。
check "登録し直す手順は 3.19 の unregister を --cascade 付きで案内する" 0 \
  "analytics_cli data-source unregister --catalog default --data-source app-data --cascade" show_reg_out
# 応答が登録内容を返すかは実測していない。list・register と同じく伏せてから出す。
check "登録し直す手順の unregister の応答も analytics_mask を通す" 0 \
  "data-source unregister .*--cascade </dev/null 2>&1 \| analytics_mask" show_reg_out
check "analytics_cli: 終わったら Pod を消す（--rm）" 0 "^--rm$" cat "${TMPWORK}/ah-kargs"
check "analytics_cli: 接続先の ConfigMap をマウントする" 0 "analytics-cli-server-props" cat "${TMPWORK}/ah-kargs"
check "analytics_cli: CLI の引数に --provider-stdin が渡る" 0 "provider-stdin" cat "${TMPWORK}/ah-kargs"
check "analytics_cli: パスワードは kubectl の引数に載らない（Pod spec から読めない）" 0 "!pw-NOT-IN-ARGS" cat "${TMPWORK}/ah-kargs"
check "analytics_cli: パスワードは標準入力で届く" 0 "pw-NOT-IN-ARGS" cat "${TMPWORK}/ah-kstdin"

# 画面に出た ③ の関数を、字下げを付けたまま踏み台に貼る経路。上の検査は analytics_helpers_text の元の文字列を
# 評価するので、案内の字下げ（print_guidance の 7 文字 + 4 文字）で壊れる形を見逃す（複数行の python が
# IndentationError になり --overrides が空のまま CLI が動いた）。--dry-run の出力は端末でないので色は付かない。
# ③ の見出しから ④ の見出しまでのうち、11 文字以上の字下げの行がコードの行（説明の行は 10 文字）。
pasted_helpers_text() {
  awk '/③ 【踏み台】関数を定義する/ { on = 1; next } /④ 【踏み台】/ { on = 0 } on && /^           / { print }' <<<"$REG_OUT"
}
PASTED_HELPERS="$(pasted_helpers_text)"
[[ "$PASTED_HELPERS" == *"analytics_cli() {"* && "$PASTED_HELPERS" == *"analytics_provider_json() {"* ]] \
  || { echo "spec: ③ の案内から関数の行を取り出せない（見出しか字下げの形が変わった）"; exit 1; }
# shellcheck disable=SC2329  # check にコマンドとして渡すため、直接の呼び出しは無い
run_pasted_helpers() {
  local body="$1"
  env -i PATH="${AH_BIN}:${PATH_WITH_STUBS}" AH_KARGS="${TMPWORK}/ah-pkargs" AH_KSTDIN="${TMPWORK}/ah-pkstdin" \
    ANALYTICS_CLI_IMAGE=ghcr.io/scalar-labs/scalardb-analytics-cli:3.19.0 \
    APP_DB_HOST=10.20.30.40 ANALYTICS_SOURCE_DB_PASSWORD=rp \
    bash -c "${PASTED_HELPERS}"$'\n'"${body}" 2>&1
}
check "貼った ③: analytics_provider_json が python のエラー無しに provider の JSON を組む" 0 \
  '^\{"type": "scalardb", "configs": \{.*"scalar.db.username": "analytics_reader"' run_pasted_helpers 'analytics_provider_json'
check "貼った ③: python が字下げで落ちない（IndentationError が出ない）" 0 '!Error' \
  run_pasted_helpers 'analytics_provider_json; analytics_cli catalog list </dev/null'
rm -f "${TMPWORK}/ah-pkargs"
run_pasted_helpers 'analytics_cli catalog list </dev/null' >/dev/null
check "貼った ③: analytics_cli の --overrides に Pod の定義が入る（空にならない）" 0 \
  '^--overrides=\{"metadata": \{"labels": \{"app.kubernetes.io/name": "scalardb-analytics-cli", "app": "analytics-cli", "team": "infra", "env": "test"\}\}.*"stdin": true' cat "${TMPWORK}/ah-pkargs"

# 版の照合: CLI のイメージの版はサーバーの image_tag と同じ（サーバーと CLI の版がずれると登録が通らなくなる）。
analytics_image_tag_report() {
  local cli server
  cli="$(sed -nE 's/^readonly ANALYTICS_CLI_IMAGE="[^:"]+:([^"@]+)@sha256:[0-9a-f]{64}"$/\1/p' "${ROOT}/scripts/setup-gcp-test/register-analytics-datasource.sh")"
  server="$(sed -nE 's/^[[:space:]]*scalardb_analytics[[:space:]]*=[[:space:]]*\{[^}]*image_tag[[:space:]]*=[[:space:]]*"([^"]+)".*$/\1/p' "${K8S_DIR}/terraform.tfvars" "${K8S_DIR}/envs/test.tfvars" 2>/dev/null | head -1)"
  [[ -n "$cli" && -n "$server" ]] || { echo "抽出できない（cli='${cli}' server='${server}'）"; return 0; }
  if [[ "$cli" == "$server" ]]; then echo "一致"; else echo "不一致 cli=${cli} server=${server}"; fi
}
expect_eq "Analytics CLI の版が k8s 層の helm_charts.scalardb_analytics.image_tag と一致する" \
  "一致" "$(analytics_image_tag_report)"

# CLI のイメージは digest まで固定し、同じ文字列を Kyverno の許可リストに載せる（Pod の image をそのまま照合する）。
# digest が無い・許可リストと 1 文字でも違う、のどちらも「不一致」にする。
analytics_cli_allowlist_report() {
  local cli
  cli="$(sed -nE 's/^readonly ANALYTICS_CLI_IMAGE="([^"]+@sha256:[0-9a-f]{64})"$/\1/p' "${ROOT}/scripts/setup-gcp-test/register-analytics-datasource.sh")"
  [[ -n "$cli" ]] || { echo "digest で固定されていない"; return 0; }
  if grep -qxF "      \"${cli}\"," "${K8S_DIR}/terraform.tfvars"; then echo "載っている"; else echo "載っていない ${cli}"; fi
}
expect_eq "Analytics CLI のイメージは digest で固定され、kyverno.allowed_images に同じ文字列で載る" \
  "載っている" "$(analytics_cli_allowlist_report)"


# CLI の NetworkPolicy の中身。egress は CLI の Pod を選び、DNS（53 の UDP・TCP、宛先は絞らない）と Server への
# ConfigMap の 2 ポートを出す。ingress は Server を選び、CLI の Pod から同じ 2 ポートを受ける。ポートは ConfigMap
# analytics-cli-server-props の catalog / metering から引いて照合する（どちらかを足し忘れると、その操作だけ止まる）。
analytics_cli_netpol_report() {
  python3 - "${ROOT}/terraform/modules/kubernetes/scalardb-analytics/main.tf" <<'PY'
import re, sys
src = open(sys.argv[1]).read()
def block(name):
    m = re.search(r'^resource "kubernetes_manifest" "%s" \{\n(.*?)^\}' % name, src, re.S | re.M)
    return m.group(1) if m else ""
def local_ports(name):
    m = re.search(r'^  %s\s*=\s*\[(.*)\]$' % name, src, re.M)
    return sorted(re.findall(r'port = (\d+), protocol = "(\w+)"', m.group(1))) if m else []
cm = dict(re.findall(r'scalar\.db\.analytics\.client\.server\.(catalog|metering)\.port=(\d+)', src))
want_server = sorted((p, "TCP") for p in cm.values())
problems = []
if local_ports("analytics_cli_dns_ports") != [("53", "TCP"), ("53", "UDP")]:
    problems.append("DNS のポートが 53 の UDP・TCP でない")
if len(want_server) != 2 or local_ports("analytics_cli_server_ports") != want_server:
    problems.append("Server へのポートが ConfigMap の catalog / metering と違う %s" % local_ports("analytics_cli_server_ports"))
eg, ing = block("netpol_cli_egress"), block("netpol_allow_cli")
server_sel = 'podSelector = { matchLabels = { "app.kubernetes.io/name" = "scalardb-analytics-server" } }'
for need, where, b in [
    ("podSelector = { matchLabels = local.analytics_cli_pod_labels }", "egress の対象", eg),
    ('policyTypes = ["Egress"]', "egress の種類", eg),
    ("{ ports = local.analytics_cli_dns_ports },", "egress の DNS", eg),
    ("to    = [{ %s }]" % server_sel, "egress の宛先", eg),
    ("ports = local.analytics_cli_server_ports", "egress のポート", eg),
    (server_sel, "ingress の対象", ing),
    ('policyTypes = ["Ingress"]', "ingress の種類", ing),
    ("from  = [{ podSelector = { matchLabels = local.analytics_cli_pod_labels } }]", "ingress の送信元", ing),
    ("ports = local.analytics_cli_server_ports", "ingress のポート", ing),
]:
    if need not in b:
        problems.append(where)
print("揃っている" if not problems else "不足: " + " / ".join(problems))
PY
}
expect_eq "CLI の NetworkPolicy が DNS と Server の catalog / metering ポートを通す（egress・ingress とも）" \
  "揃っている" "$(analytics_cli_netpol_report)"

# カタログ DB のインスタンス名は tfvars の instances キー（analytics-catalog-db）に由来する。
check "analytics-catalog-db は infra の tfvars の instances に在る（create-db-roles の名前の写し元）" 0 \
  "^    analytics-catalog-db = \{" cat "${INFRA_DIR}/terraform.tfvars"

echo "=== 31. enable-scc の脅威検知の確認 ==="

# SCC のサービスの実効の状態（サービス名<TAB>状態）を返す gcloud の偽物。GCP_STUB_SCC_FILE が中身、GCP_STUB_SCC_FAIL で照会の失敗。
# shellcheck disable=SC2016  # $GCP_STUB_SCC_FILE は偽物の gcloud の中で展開する（ここでは展開しない）
write_gcloud_stub '  "scc manage services") if [[ -n "${GCP_STUB_SCC_FAIL:-}" ]]; then echo "ERROR: (gcloud.scc.manage.services.list) PERMISSION_DENIED: denied" >&2; exit 1; fi; cat "$GCP_STUB_SCC_FILE"; exit 0 ;;'
scc_file() { local f="${TMPWORK}/scc-$1.tsv"; printf '%b' "$2" > "$f"; printf '%s' "$f"; }
SCC_ALL_OFF='SECURITY_HEALTH_ANALYTICS\tDISABLED\nEVENT_THREAT_DETECTION\tDISABLED\nCONTAINER_THREAT_DETECTION\tDISABLED\nVM_THREAT_DETECTION\tDISABLED\n'
# Standard を有効にした直後の実測（GCP test）から、確かめるサービスだけを抜いたもの。
SCC_STANDARD='SECURITY_HEALTH_ANALYTICS\tENABLED\nARTIFACT_ANALYSIS\tENABLED\nEVENT_THREAT_DETECTION\tDISABLED\nCONTAINER_THREAT_DETECTION\tDISABLED\nVM_THREAT_DETECTION\tDISABLED\n'

check "enable-scc: Standard が実効で有効で脅威検知が有効でなければ通る" 0 "Standard は実効で有効です" \
  run_drv DRY_RUN=1 GCP_STUB_SCC_FILE="$(scc_file standard "$SCC_STANDARD")" -- enable-scc step_main
check "enable-scc: Standard の有効化を忘れていたら止まる（全サービスが DISABLED）" nonzero "Standard が実効で有効になっていません（SECURITY_HEALTH_ANALYTICS: DISABLED）" \
  run_drv DRY_RUN=1 GCP_STUB_SCC_FILE="$(scc_file off "$SCC_ALL_OFF")" -- enable-scc step_main
check "enable-scc: Standard の印のサービスが一覧に無ければ無効と読まずに止まる" nonzero "SECURITY_HEALTH_ANALYTICS が一覧にありません" \
  run_drv DRY_RUN=1 GCP_STUB_SCC_FILE="$(scc_file no_sha 'EVENT_THREAT_DETECTION\tDISABLED\nCONTAINER_THREAT_DETECTION\tDISABLED\nVM_THREAT_DETECTION\tDISABLED\n')" -- enable-scc step_main
check "enable-scc: Standard の印が有効でも脅威検知が有効なら止まる（Premium を Standard と読まない）" nonzero "脅威検知のサービスが実効で有効です: EVENT_THREAT_DETECTION" \
  run_drv DRY_RUN=1 GCP_STUB_SCC_FILE="$(scc_file premium 'SECURITY_HEALTH_ANALYTICS\tENABLED\nEVENT_THREAT_DETECTION\tENABLED\nCONTAINER_THREAT_DETECTION\tDISABLED\nVM_THREAT_DETECTION\tDISABLED\n')" -- enable-scc step_main
check "enable-scc: Event Threat Detection が実効で有効なら止まる" nonzero "脅威検知のサービスが実効で有効です: EVENT_THREAT_DETECTION" \
  run_drv DRY_RUN=1 GCP_STUB_SCC_FILE="$(scc_file etd_on 'EVENT_THREAT_DETECTION\tENABLED\nCONTAINER_THREAT_DETECTION\tDISABLED\nVM_THREAT_DETECTION\tDISABLED\n')" -- enable-scc step_main
check "enable-scc: Container Threat Detection が実効で有効なら止まる" nonzero "脅威検知のサービスが実効で有効です: CONTAINER_THREAT_DETECTION" \
  run_drv DRY_RUN=1 GCP_STUB_SCC_FILE="$(scc_file ctd_on 'EVENT_THREAT_DETECTION\tDISABLED\nCONTAINER_THREAT_DETECTION\tENABLED\nVM_THREAT_DETECTION\tDISABLED\n')" -- enable-scc step_main
check "enable-scc: VM Threat Detection が実効で有効なら止まる" nonzero "脅威検知のサービスが実効で有効です: VM_THREAT_DETECTION" \
  run_drv DRY_RUN=1 GCP_STUB_SCC_FILE="$(scc_file vmtd_on 'EVENT_THREAT_DETECTION\tDISABLED\nCONTAINER_THREAT_DETECTION\tDISABLED\nVM_THREAT_DETECTION\tENABLED\n')" -- enable-scc step_main
check "enable-scc: 複数が同時に有効なら全部をメッセージに出す" nonzero "EVENT_THREAT_DETECTION CONTAINER_THREAT_DETECTION VM_THREAT_DETECTION" \
  run_drv DRY_RUN=1 GCP_STUB_SCC_FILE="$(scc_file all_on 'EVENT_THREAT_DETECTION\tENABLED\nCONTAINER_THREAT_DETECTION\tENABLED\nVM_THREAT_DETECTION\tENABLED\n')" -- enable-scc step_main
check "enable-scc: 状態の取得に失敗したら無効と読まずに止まる" nonzero "SCC のサービスの状態を取得できませんでした" \
  run_drv DRY_RUN=1 GCP_STUB_SCC_FAIL=1 GCP_STUB_SCC_FILE="$(scc_file off2 "$SCC_ALL_OFF")" -- enable-scc step_main
check "enable-scc: 一覧が空なら無効と読まずに止まる" nonzero "0 件でした" \
  run_drv DRY_RUN=1 GCP_STUB_SCC_FILE="$(scc_file empty '')" -- enable-scc step_main
check "enable-scc: 脅威検知のサービスが一覧に無ければ無効と読まずに止まる" nonzero "CONTAINER_THREAT_DETECTION が一覧にありません" \
  run_drv DRY_RUN=1 GCP_STUB_SCC_FILE="$(scc_file missing 'SECURITY_HEALTH_ANALYTICS\tENABLED\nEVENT_THREAT_DETECTION\tDISABLED\nVM_THREAT_DETECTION\tDISABLED\n')" -- enable-scc step_main

write_gcloud_stub

echo
printf '=== %d passed, %d failed, %d skipped ===\n' "$pass_count" "$fail_count" "$skipped_count"

# ロケールを固定する。macOS の sort / uniq は UTF-8 ロケールだと別の日本語文字列を
# 同一視し、重複が無くても ERROR で rc=1 になる（CI の alpine では起きないため、
# 手元でだけ「自分の変更で壊した」と誤読させる）。
duplicated="$(printf '%s' "$check_names" | LC_ALL=C sort | LC_ALL=C uniq -d)"
if [[ -n "$duplicated" ]]; then
  # メッセージに FAIL の語を入れない。mutation 側が出力の FAIL 行を数えて
  # 「何件落ちたか」を報告するため、件数が 1 件ずれて見える。
  printf '\033[0;31mERROR\033[0m check 名が重複しています。落ちた行に出るのは名前だけなので、どちらの check か分かりません\n'
  indent "$duplicated"
  echo "軸（GCP_PROJECT_ID / 環境名 など）を名前に含めて区別すること。"
  exit 1
fi

total=$(( pass_count + fail_count + skipped_count ))
if (( total != EXPECTED_CHECKS )); then
  printf '\033[0;31mERROR\033[0m check の実行数が想定と違います（%d 件 / 期待 %d 件）\n' \
    "$total" "$EXPECTED_CHECKS"
  echo "check を増減したなら EXPECTED_CHECKS を更新すること。減っているなら、合流で check が落ちた可能性がある。"
  exit 1
fi
exit $(( fail_count > 0 ? 1 : 0 ))
