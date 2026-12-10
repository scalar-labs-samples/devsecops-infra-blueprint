#!/usr/bin/env sh
# .gitlab-ci.yml の plan ステージのジョブに needs: の付け忘れがないかと、
# apply ステージのジョブに environment: と main 先頭の確認の付け忘れがないかを検査する。
#
# 背景: 以前の作業の時点で plan ステージのジョブは 16 本あり、そのうち needs: を1つも持たなかった
# 入口ジョブ 10 本に needs: [] を足し（残り6本は既に needs: ["<validate ジョブ>"] を
# 持っていた）、「plan ステージのジョブはすべて needs: を持つ」状態にした。
# しかしこれは当時あったジョブに足しただけで、
# 以後 plan ステージへジョブを追加した人が needs: を書き忘れても、そのジョブだけが
# test ステージ（当時 spec と変異テストを 1 ジョブで回していた setup_test_spec が実測592秒。
# 今の最長は変異テストのジョブ）の完走待ちに戻ることを誰も検出できない。
# パイプラインは緑のまま終わり、terraform validate / tflint / trivy のどれも
# .gitlab-ci.yml のジョブ間依存は見ていないため、症状は「なんとなく CI が遅い」と
# してしか現れない（原因ジョブの特定には各ジョブの started_at を引く必要がある）。
#
# ここでは stage が plan のジョブを列挙し、needs: キーを持たないジョブが1本でも
# あれば落とす。既知のジョブ名リストとの照合はしない。一覧方式だと、一覧に無い
# 新規ジョブが黙って合格する fail-open になるため。
#
# needs: [] と needs: [job, ...] は区別しない。どちらの形でも「暗黙に前ステージ全体を
# 待つ」状態からは外れており、意図した状態を満たしているため。
#
# ■ この検査が見ていないもの（意図的な範囲外）
#   - plan 以外のステージの needs:。apply / schema 等はステージ順そのものに意味があり、
#     needs: を強制すると誤検知になる。
#   - needs: の中身が妥当か（存在しないジョブ名を指していないか等）。それは CI Lint が見る。
#   - include: 先のテンプレートが持ち込むジョブの中身。.gitlab-ci.yml に1文字も現れず
#     静的解析では原理的に見えないため、include: の増減そのものを 2) で ERROR にしている。
#   - 5) で、実ジョブ（. で始まらない名前）を !reference して GCP の WIF 認証を取り込むジョブ。
#     届くかどうかを辿るのは hidden テンプレートだけ（実ジョブ名は echo などの字面にも出やすく、誤検出が増える）。
#
# ■ 「stage が見えなくなる」抜け道は、この検査自身が ERROR にして塞ぐ
#   静的解析なので、ジョブの stage が .gitlab-ci.yml のそのジョブのブロックに
#   書かれていない場合、そのジョブは列挙から漏れて黙って合格する。漏れる経路は
#   YAML が「他所から属性を持ち込む」ために持っている仕組みの数だけあり、3つある。
#     1) extends: 元の hidden テンプレートに stage: がある     → 下の 1)
#     2) include: 先のテンプレートが plan のジョブを持ち込む   → 下の 2)
#     3) YAML の merge key (<<: *anchor) が stage: を持ち込む  → 下の 3)
#     4) stage: の値自体が他所を指す（stage: !reference [...] / stage: *anchor）→ 下の 4)
#   3) は 1) と別経路。1) は hidden テンプレート側しか見ないが、merge の参照先は
#   実ジョブでもよく、その場合 hidden ガードには当たらない。
#   4) の !reference は GitLab 独自の YAML タグで、このファイルは既に8箇所で使っている
#   （現在はいずれも before_script / script。stage: に使われた実績は無いが、機構は生きている）。
#
#   さらに、解析そのものが失敗した行を素通りさせない（下の 4)）。列0のキーのうち
#   ジョブ名の形に合わないものが現れたら、そこで ERROR にする。素通りさせると
#   リセットが起きず、その配下の stage: / needs: が直前のジョブに足し込まれて、
#   needs: の無い plan ジョブが黙って合格する。
#
#   なお GitLab CI Lint API の merged_yaml を使えば extends: / include: を解決した
#   最終形が得られる（実機で確認済み。extends: は実際に展開されて返る）。
#   採らないのは、この API が CI_JOB_TOKEN で認証できず read_api スコープの長期
#   トークンを CI/CD 変数に置く必要があるため。このリポジトリは AWS/Azure/GCP とも
#   OIDC の短期クレデンシャルのみで長期の静的トークンを持たない方針で、
#   ジョブ間依存の検査のためにその最初の1本を作らない。
#
# apply の environment: は、無いと「Prevent outdated deployment jobs」が効かず、古いパイプラインの
# apply が新しい変更を destroy する。キーの有無と、action: が start（または省略）であることを見る。
# name: の値は見ない。prepare / verify / access は deployment を作らず outdated 判定が効かないので ERROR。
# environment: だけでは新しいパイプラインの apply が走る前の古い apply を止められないため、script: の
# 最初の要素が !reference [.apply_guard, main_head_check] であることも見る。apply ステージ以外で terraform apply を
# 走らせるジョブ（GUARDED_NON_APPLY_JOBS。今は無い）も、存在することと同じ参照を持つことを見る。
# .apply_guard.main_head_check の中身は scripts/ci/check-main-head.sh の呼び出し1行だけであることを見る
# （判定そのものは scripts/tests/check-main-head.spec.sh が固定する）。
#
# GCP の WIF 変数（GOOGLE_WORKLOAD_IDENTITY_PROVIDER など4本）は environment_scope で環境ごとに分けてあり
# 、environment: の無いジョブには値が届かない。.gcp_terraform_base を
# extends で推移的に継ぐジョブ（.gcp_terraform_infra_base / _k8s_base / _k8s_vault_base / .gcp_kubectl_base 経由を含む）が
# すべて自分のブロックに environment: を持つことを見る。apply ステージ以外のジョブは action: が prepare か access で
# あることも見る（省略や start だと deployment を作り、outdated 判定に plan や ops が混ざる）。免除は GCP_WIF_EXEMPT_JOBS に名前で書いた2本だけ
# （before_script: [] で base の認証を打ち消す validate。「before_script: [] を持つジョブ」で免除すると、
# plan に誤って書いたときも免除になる）。name: は見ない（staging のジョブに test の名前を書く取り違えは、環境を切り替えるときの
# 実機確認が受け持つ。名前がスコープに一致せず値が空で届く場合は .gcp_terraform_base の before_script が落とす）。
# .gcp_terraform_base を継がずに WIF の変数を直接読むジョブと include: 先のジョブは見えない。
#
# 使い方: sh scripts/check-ci-plan-needs.sh [CI_YAML_PATH]
#   CI_YAML_PATH の既定値はリポジトリルートの .gitlab-ci.yml。cwd ではなく $0 から
#   解決するので、どのディレクトリから起動しても同じものを見る（負のテスト側と同じ流儀）。
#   引数を取るのは変異テストが複製ファイルを渡すため。
#   負のテストは scripts/tests/check-ci-plan-needs.mutation.sh。
set -eu

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
CI_YAML="${1:-${REPO_ROOT}/.gitlab-ci.yml}"

if [ ! -f "${CI_YAML}" ]; then
  echo "ERROR: ${CI_YAML} が見つかりません" >&2
  exit 1
fi

# stage / needs はインデント幅を決め打ちしない。現状はどれも2スペースだが、
# 「たまたま形が揃っているから当たっている」検査は、形が変わった日に黙って
# 何も見なくなる。ジョブ配下のどの深さにあっても拾う。

# 1) hidden job テンプレート（先頭が `.` のトップレベルキー）が stage: を持たないこと。
#    ここに stage: があると、それを extends する実ジョブは自分のブロックに stage: を
#    持たないため、3) の列挙から漏れる。漏れを「0件だから合格」にしないよう先に落とす。
hidden_with_stage=$(awk '
  /^\.[A-Za-z_][A-Za-z0-9_.:-]*:[[:space:]]*$/ { name = $0; in_hidden = 1; next }
  /^[^[:space:]#]/ { in_hidden = 0 }
  in_hidden && /^[[:space:]]+stage:/ { print name }
' "${CI_YAML}")

if [ -n "${hidden_with_stage}" ]; then
  echo "ERROR: hidden job テンプレートが stage: を持っています:" >&2
  echo "${hidden_with_stage}" | sed 's/^/  - /' >&2
  echo "       これを extends するジョブは stage: を自分のブロックに書かないため、" >&2
  echo "       この検査の列挙から漏れます（漏れたジョブは needs: 無しでも黙って通る）。" >&2
  echo "       対処: stage: は各ジョブ側に書く。テンプレート側に置きたいなら、" >&2
  echo "       この検査を CI Lint API の merged_yaml 方式へ作り直すこと。ただしその方式は" >&2
  echo "       read_api スコープの長期トークンを CI/CD 変数に置く必要がある（このリポジトリは" >&2
  echo "       OIDC の短期クレデンシャルのみ。詳細はスクリプト冒頭のコメント）。" >&2
  exit 1
fi

# 2) include: が既知のものから増減していないこと。
#    include: 先のテンプレートが持ち込むジョブは .gitlab-ci.yml に1文字も現れないため、
#    静的解析では絶対に見えない（実測: 現在の3本は sast / semgrep-sast / secret_detection
#    など20本を持ち込むが、いずれも test ステージで plan には1本も無い）。
#    リストを二重に持つのは承知のうえで、増えた瞬間に人を止めるための仕掛けにしている
#    （scripts/tests/*.mutation.sh の EXPECTED_MUTATIONS と同じ意図）。黙って通す代わりに、
#    増減したら必ず「そのテンプレートは plan のジョブを持ち込むか」を人に確認させる。
EXPECTED_INCLUDES='- template: Security/SAST.gitlab-ci.yml
- template: Security/Secret-Detection.gitlab-ci.yml'

actual_includes=$(awk '
  /^include:/ { in_inc = 1; next }
  /^[^[:space:]#]/ { in_inc = 0 }
  in_inc && /^[[:space:]]+-[[:space:]]/ {
    line = $0
    sub(/^[[:space:]]*/, "", line)
    sub(/[[:space:]]+$/, "", line)
    print line
  }
' "${CI_YAML}" | LC_ALL=C sort)

if [ "${actual_includes}" != "${EXPECTED_INCLUDES}" ]; then
  echo "ERROR: include: の内容が既知のものと違います。" >&2
  echo "--- 期待 ---" >&2
  echo "${EXPECTED_INCLUDES}" | sed 's/^/  /' >&2
  echo "--- 実際 ---" >&2
  echo "${actual_includes:-（1件も取れませんでした）}" | sed 's/^/  /' >&2
  echo "       include: 先のジョブは .gitlab-ci.yml に現れないため、この検査からは見えません。" >&2
  echo "       対処: 増えたテンプレートが plan ステージのジョブを持ち込まないことを確認し、" >&2
  echo "       確認できたら本スクリプトの EXPECTED_INCLUDES を更新すること。" >&2
  exit 1
fi

# 3) YAML の merge key (<<:) がマッピングのキーとして使われていないこと。
#    `job: { <<: *anchor }` は参照先の stage: / needs: をそのジョブに持ち込むが、
#    そのジョブのブロックには stage: が1行も現れないため列挙から漏れる。
#    1) の hidden ガードでは塞げない。merge の参照先は hidden テンプレートとは限らず、
#    実ジョブに付けた anchor でもよいため（実測: 参照先を実ジョブにすると 1) を素通りする）。
#    rules: の要素などリストの中の `- <<: *anchor` は、ジョブのマッピングではないので
#    stage: / needs: を持ち込めない。実際 .gitlab-ci.yml はこの形を使っているため対象外にする。
mapping_merges=$(awk '
  /^[[:space:]]*#/ { next }
  /^[[:space:]]+<<:/ { printf "%d: %s\n", NR, $0 }
' "${CI_YAML}")

if [ -n "${mapping_merges}" ]; then
  echo "ERROR: YAML の merge key (<<:) がマッピングのキーとして使われています:" >&2
  echo "${mapping_merges}" | sed 's/^/  /' >&2
  echo "       merge 先のジョブは stage: を自分のブロックに書かないため、この検査の" >&2
  echo "       列挙から漏れます（漏れたジョブは needs: 無しでも黙って通る）。" >&2
  echo "       対処: ジョブへの属性の持ち込みは extends: を使う（extends: 元が stage: を" >&2
  echo "       持つ場合は 1) のガードが止める）。リストの要素として書く merge" >&2
  echo "       （rules: の中の - <<: *anchor）は対象外なので、このエラーにならない。" >&2
  exit 1
fi

# 4) stage が plan のジョブを列挙し、needs: の有無を確認する。
#    列0のキーはすべてここで受けてアキュムレータをリセットする。「ジョブ名の形に合う行
#    でだけリセットする」形にすると、形に合わないキー（数字始まり・クォート付き・空白入り・
#    行末コメント付き・hidden テンプレート）が現れたときにリセットが起きず、その配下の
#    stage: / needs: が直前のジョブに足し込まれる。実測で6通りの fail-open を確認したため、
#    形に合わないキーは素通りさせず UNPARSED として ERROR にする（fail-closed）。
#    stage の値はクォート（stage: "plan"）と行末コメント（stage: plan # ...）を
#    落としてから比較する。文字列一致で書式に依存すると、書式が変わった日に
#    そのジョブが黙って列挙から消える。
#    Q にクォート2文字を渡しているのは、awk のプログラムをシェルのシングルクォートで
#    囲っている以上、その中にシングルクォートを直接書けないため。
# apply ステージ以外で terraform apply を走らせ、main 先頭の確認を付けたジョブ。ステージで拾えないので
# 名前で持つ。ここに書いたジョブが見つからなければ ERROR にする（改名で黙って検査から外れないように）。
# いまは該当するジョブが無い（AWS の EMR 起動など、他のクラウドのジョブを足すときに書く）。
GUARDED_NON_APPLY_JOBS=""

result=$(awk -v Q="\"'" -v EXTRA="${GUARDED_NON_APPLY_JOBS}" '
  function flush() {
    if (name != "" && is_plan == 1) {
      total++
      if (has_needs == 0) { print "MISSING " name }
    }
    if (name != "" && is_apply == 0 && (" " EXTRA " ") ~ (" " name " ")) {
      print "FOUNDEXTRA " name
      if (has_guard == 0) { print "NOGUARD " name }
    }
    if (name != "" && is_apply == 1) {
      total_apply++
      if (has_env == 0) { print "NOENV " name }
      if (env_action != "" && env_action != "start") { print "BADACTION " name " -> " env_action }
      if (has_guard == 0) { print "NOGUARD " name }
    }
    name = ""
    is_plan = 0
    is_apply = 0
    has_needs = 0
    has_env = 0
    in_env = 0
    env_action = ""
    has_guard = 0
    want_guard = 0
    depth = -1
  }
  /^[^[:space:]#]/ {
    flush()
    line = $0
    sub(/[[:space:]]*#.*$/, "", line)
    sub(/[[:space:]]+$/, "", line)
    # hidden job テンプレート。実ジョブではないので数えない。リセットだけして
    # 配下の stage: / needs: を直前のジョブに足し込まないことが目的
    # （テンプレート側の stage: は 1) のガードが別に見ている）。
    if (line ~ /^\./) { next }
    if (line ~ /^[A-Za-z_][A-Za-z0-9_.:-]*:$/) {
      name = line
      sub(/:$/, "", name)
      next
    }
    print "UNPARSED " line
    next
  }
  # ジョブ直下のキーの深さを、そのジョブで最初に現れた字下げ行から決める。
  # 深さを決め打ちしない（現状はどれも2スペースだが、揃っているから当たっている検査は
  # 揃わなくなった日に黙って何も見なくなる）。同時に、ジョブ直下より深いところにある
  # stage: / needs: を直下のものと同一視しない（深い needs: を数えると、needs: を
  # 持たない plan ジョブが黙って合格する）。
  /^[[:space:]]/ {
    ind = $0
    sub(/[^[:space:]].*$/, "", ind)
    cur_indent = length(ind)
    if (name != "" && depth < 0 && $0 !~ /^[[:space:]]*#/ && $0 !~ /^[[:space:]]*$/) {
      depth = cur_indent
    }
  }
  # apply ジョブの environment: 配下の action: と、script: の最初の要素を見る。
  # action: が start 以外（prepare / verify / access）だと deployment が作られず、outdated 判定が効かない。
  # script: の最初の要素が .apply_guard の参照でないと、main の先頭でないコミットの apply を止められない
  # （after_script や script の途中に置いた参照は、apply の前に走る保証が無いので数えない）。
  /^[[:space:]]/ && $0 !~ /^[[:space:]]*#/ && $0 !~ /^[[:space:]]*$/ {
    if (want_guard == 1) {
      if ($0 ~ /^[[:space:]]*-[[:space:]]*!reference[[:space:]]*\[[[:space:]]*\.apply_guard[[:space:]]*,[[:space:]]*main_head_check[[:space:]]*\][[:space:]]*(#.*)?$/) { has_guard = 1 }
      want_guard = 0
    }
    if (in_env == 1 && cur_indent <= depth) { in_env = 0 }
    if (in_env == 1 && $0 ~ /^[[:space:]]+action:/) {
      a = $0
      sub(/^[[:space:]]*action:[[:space:]]*/, "", a)
      sub(/[[:space:]]*#.*$/, "", a)
      gsub("^[" Q "]|[" Q "]$", "", a)
      sub(/[[:space:]]+$/, "", a)
      env_action = a
    }
  }
  /^[[:space:]]+script:/ { if (cur_indent == depth) { want_guard = 1 } }
  /^[[:space:]]+stage:/ {
    if (cur_indent != depth) { next }
    v = $0
    sub(/^[[:space:]]*stage:[[:space:]]*/, "", v)
    sub(/[[:space:]]*#.*$/, "", v)
    gsub("^[" Q "]|[" Q "]$", "", v)
    sub(/[[:space:]]+$/, "", v)
    # stage の値が素のステージ名でない＝他所を指している（!reference / *anchor）。
    # 値を解決できないので plan かどうか判定できず、判定できないものを
    # 「plan ではなかった」として素通りさせるとそのジョブが黙って列挙から消える。
    if (v !~ /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) {
      print "UNKNOWNSTAGE " name " -> " v
      next
    }
    if (v == "plan") { is_plan = 1 }
    if (v == "apply") { is_apply = 1 }
  }
  /^[[:space:]]+needs:/ { if (cur_indent == depth) { has_needs = 1 } }
  /^[[:space:]]+environment:/ {
    if (cur_indent != depth) { next }
    has_env = 1
    in_env = 1
    # フロー形式（environment: { name: x, action: prepare }）の action: も拾う。
    if (match($0, /action:[[:space:]]*[^,}[:space:]]+/)) {
      a = substr($0, RSTART, RLENGTH)
      sub(/^action:[[:space:]]*/, "", a)
      gsub("[" Q "]", "", a)
      env_action = a
    }
  }
  END {
    flush()
    printf "TOTAL %d\n", total + 0
    printf "TOTALAPPLY %d\n", total_apply + 0
  }
' "${CI_YAML}")

total=$(printf '%s\n' "${result}" | awk '$1 == "TOTAL" { print $2 }')
total_apply=$(printf '%s\n' "${result}" | awk '$1 == "TOTALAPPLY" { print $2 }')
no_env=$(printf '%s\n' "${result}" | awk '$1 == "NOENV" { $1 = ""; sub(/^ /, ""); print }')
bad_action=$(printf '%s\n' "${result}" | awk '$1 == "BADACTION" { $1 = ""; sub(/^ /, ""); print }')
no_guard=$(printf '%s\n' "${result}" | awk '$1 == "NOGUARD" { $1 = ""; sub(/^ /, ""); print }')
found_extra=$(printf '%s\n' "${result}" | awk '$1 == "FOUNDEXTRA" { print $2 }')
missing=$(printf '%s\n' "${result}" | awk '$1 == "MISSING" { $1 = ""; sub(/^ /, ""); print }')
unparsed=$(printf '%s\n' "${result}" | awk '$1 == "UNPARSED" { $1 = ""; sub(/^ /, ""); print }')
unknown_stage=$(printf '%s\n' "${result}" | awk '$1 == "UNKNOWNSTAGE" { $1 = ""; sub(/^ /, ""); print }')

# stage: の値が他所を指している（!reference / *anchor）ジョブを「plan ではなかった」として
# 素通りさせない。値を解決できない以上 plan かどうか判定できず、判定できないものを
# 合格側に倒すとそのジョブが黙って列挙から消える。
if [ -n "${unknown_stage}" ]; then
  echo "ERROR: stage: の値が素のステージ名ではないジョブがあります:" >&2
  echo "${unknown_stage}" | sed 's/^/  - /' >&2
  echo "       この検査は .gitlab-ci.yml の静的解析なので、他所を指す値" >&2
  echo "       （!reference [...] / *anchor）は解決できず、plan かどうか判定できません。" >&2
  echo "       判定できないものを plan 以外として通すと、そのジョブは needs: 無しでも黙って通ります。" >&2
  echo "       対処: stage: は各ジョブに素のステージ名で書く。" >&2
  exit 1
fi

# 解析できなかった列0のキーを「ジョブではなかった」として素通りさせない。素通りさせると
# そのキーでアキュムレータがリセットされず、配下の stage: / needs: が直前のジョブに
# 足し込まれる（＝ needs: の無い plan ジョブが黙って合格する）。
if [ -n "${unparsed}" ]; then
  echo "ERROR: ジョブ名として解析できないトップレベルのキーがあります:" >&2
  echo "${unparsed}" | sed 's/^/  - /' >&2
  echo "       この形のキーはジョブとして数えられないため、配下の stage: / needs: が" >&2
  echo "       直前のジョブに誤って足し込まれ、needs: 無しのジョブが黙って通ります。" >&2
  echo "       期待する形: 英字か _ で始まり、英数字 . : - _ が続き、行末が : のみ" >&2
  echo "       （例: terraform_aws_infra_plan: / ops:daily-report:）。" >&2
  echo "       対処: ジョブ名をこの形にするか、この検査の解析をその形へ拡張すること。" >&2
  exit 1
fi

# 0件を「全ジョブが needs: を持つ」として合格にしない。列挙が1本も取れない状態は
# 「plan ステージが無くなった」と「検査が壊れて何も拾えていない」の区別がつかず、
# どちらも合格にしてよい理由が無い。
if [ "${total:-0}" -eq 0 ]; then
  echo "ERROR: stage が plan のジョブが1本も見つかりませんでした。" >&2
  echo "       plan ステージが消えたか、この検査が拾えなくなっています。" >&2
  echo "       0件は合格にしません（「全部 needs: を持つ」が空虚に真になるため）。" >&2
  exit 1
fi

if [ -n "${missing}" ]; then
  echo "ERROR: plan ステージのジョブで needs: が無いものがあります:" >&2
  echo "${missing}" | sed 's/^/  - /' >&2
  echo "       needs: を持たないジョブは test ステージ全体の完走を待ってから走ります。" >&2
  echo "       対処: 前段の成果物を使わないなら needs: [] を、使うなら needs: [<ジョブ名>] を足す。" >&2
  exit 1
fi

# plan と同じく、0件を合格にしない。
if [ "${total_apply:-0}" -eq 0 ]; then
  echo "ERROR: stage が apply のジョブが1本も見つかりませんでした。" >&2
  echo "       apply ステージが消えたか、この検査が拾えなくなっています。" >&2
  exit 1
fi

if [ -n "${no_env}" ]; then
  echo "ERROR: apply ステージのジョブで environment: が無いものがあります:" >&2
  echo "${no_env}" | sed 's/^/  - /' >&2
  echo "       environment: が無いと「Prevent outdated deployment jobs」が効かず、古いパイプラインの" >&2
  echo "       apply を後から押せます（押したコミットで plan し直すので、新しい変更を destroy する）。" >&2
  echo "       対処: ジョブのブロックに environment: を書く（extends 元に置くとこの検査からは見えない）。" >&2
  exit 1
fi

if [ -n "${bad_action}" ]; then
  echo "ERROR: apply ステージのジョブで environment: の action: が start 以外のものがあります:" >&2
  echo "${bad_action}" | sed 's/^/  - /' >&2
  echo "       prepare / verify / access は deployment を作らないので、「Prevent outdated deployment jobs」が効きません。" >&2
  echo "       対処: action: を消すか start にする。" >&2
  exit 1
fi

if [ -n "${no_guard}" ]; then
  echo "ERROR: apply ステージのジョブ（と GUARDED_NON_APPLY_JOBS）で script: の最初の要素が main 先頭の確認ではないものがあります:" >&2
  echo "${no_guard}" | sed 's/^/  - /' >&2
  echo "       environment: だけでは、新しいパイプラインの apply が走る前に古いパイプラインの apply を押せます。" >&2
  echo "       対処: ジョブのブロックの script: の最初に - !reference [.apply_guard, main_head_check] を書く。" >&2
  exit 1
fi

for j in ${GUARDED_NON_APPLY_JOBS}; do
  if ! printf '%s\n' "${found_extra}" | grep -qxF "${j}"; then
    echo "ERROR: main 先頭の確認を付けたはずのジョブ ${j} が見つかりません。" >&2
    echo "       改名・削除したなら、本スクリプトの GUARDED_NON_APPLY_JOBS を直すこと。" >&2
    exit 1
  fi
done

# .apply_guard.main_head_check の中身が、spec で固定した scripts/ci/check-main-head.sh の呼び出し1行だけで
# あること。ここを `- true` 等に変えると、参照しているジョブは全部通るのにガードは何もしない。
guard_body=$(awk '
  /^\.apply_guard:[[:space:]]*$/ { in_g = 1; next }
  /^[^[:space:]#]/ { in_g = 0; in_k = 0 }
  in_g && /^  main_head_check:[[:space:]]*$/ { in_k = 1; next }
  in_g && /^  [^[:space:]#]/ { in_k = 0 }
  in_k && /^[[:space:]]*#/ { next }
  in_k && /[^[:space:]]/ { line = $0; sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line); print line }
' "${CI_YAML}")
if [ "${guard_body}" != "- sh scripts/ci/check-main-head.sh" ]; then
  echo "ERROR: .apply_guard.main_head_check の中身が想定と違います:" >&2
  echo "${guard_body:-（.apply_guard.main_head_check が見つかりません）}" | sed 's/^/  /' >&2
  echo "       期待する形は「- sh scripts/ci/check-main-head.sh」の1行だけ（判定は scripts/tests/check-main-head.spec.sh が固定する）。" >&2
  exit 1
fi

# 5) .gcp_terraform_base を extends で推移的に継ぐジョブが environment: を持つこと。
#    ジョブごとに「extends の親の一覧」と「自分のブロックに environment: があるか」を集め、
#    END で .gcp_terraform_base に届くかを辿る。hidden テンプレートは実ジョブではないので
#    environment: を求めない（辿る中継点としてだけ使う）。extends: は1行（extends: .a）、
#    フロー形式（extends: [.a, .b]）、ブロック形式（- .a）のどれでも拾う。
#    extends で継がなくても、.gcp_terraform_base か「それに届くテンプレート」の名前をブロックのどこかに
#    書いたジョブ（!reference の書き方・改行・引用符・キーによらない）は同じく数える。ただし実ジョブ（. で
#    始まらない名前）を !reference する形は数えない。名前は語として拾うので、コメント外の文字列（echo の中など）に
#    書いただけでも数える（environment: を求める側に倒れる）。届くテンプレートは
#    extends と名前の出現の両方で、不動点まで広げる。それらのブロックで YAML アンカー（&name）を定義すると
#    *name の参照先を辿れないので、ERROR にする（fail-closed）。
#    免除のジョブは名前の完全一致で引き、免除の根拠の before_script: [] が自分のブロックにあることも見る。
#    免除以外のジョブは、実際に効く before_script（自分のブロックか、extends で最後に継ぐ親のもの。
#    before_script は配列なので extends では丸ごと置き換わる）が、!reference [X, before_script] を辿って
#    .gcp_terraform_base の before_script に届くことも見る。届かないと下の空チェックがそのジョブで走らない。
#    循環があっても無限ループしないよう、辿った段数に上限を置く。
GCP_WIF_BASE=".gcp_terraform_base"
GCP_WIF_EXEMPT_JOBS="terraform_gcp_infra_validate terraform_gcp_k8s_validate"

gcp_result=$(awk -v BASE="${GCP_WIF_BASE}" -v EXEMPT="${GCP_WIF_EXEMPT_JOBS}" '
  function flush(   n) {
    if (name != "") {
      known[name] = 1
      parents[name] = plist
      hasenv[name] = has_env
      action[name] = env_action
      stage[name] = st
      bsempty[name] = bs_empty
      ownbs[name] = own_bs
      bsrefs[name] = brefs
      dtoks[name] = toks
      anchor[name] = has_anchor
      order[++count] = name
    }
    name = ""; plist = ""; has_env = 0; depth = -1; in_ext = 0; in_env = 0; env_action = ""; st = ""; bs_empty = 0
    own_bs = 0; in_bs = 0; brefs = ""; toks = ""; has_anchor = 0
  }
  function add_parents(v,   n, arr, i, t) {
    # ブラケット式の中の \ は POSIX では字面なので、BusyBox awk（CI の shellcheck-alpine）では
    # [\[\],] が [ と ] を外さない。] を先頭に置く [][,] なら実装によらず同じ意味になる。
    gsub(/[][,]/, " ", v)
    sub(/[[:space:]]*#.*$/, "", v)
    n = split(v, arr, /[[:space:]]+/)
    for (i = 1; i <= n; i++) {
      t = arr[i]
      gsub("^[" Q "]|[" Q "]$", "", t)
      if (t != "") { plist = plist " " t }
    }
  }
  function reaches(j, hops,   n, arr, i) {
    if (hops > 20) { return 0 }
    n = split(parents[j], arr, /[[:space:]]+/)
    for (i = 1; i <= n; i++) {
      if (arr[i] == "") { continue }
      if (arr[i] == BASE) { return 1 }
      if ((arr[i] in known) && reaches(arr[i], hops + 1)) { return 1 }
    }
    return 0
  }
  # 実際に効く before_script を持つジョブ名。自分に無ければ extends の親を後ろから見る（後の親が勝つ）。
  function bs_src(j, hops,   n, arr, i, s) {
    if (hops > 20) { return "" }
    if (j == BASE || ownbs[j]) { return j }
    n = split(parents[j], arr, /[[:space:]]+/)
    for (i = n; i >= 1; i--) {
      if (arr[i] == "") { continue }
      if (arr[i] == BASE) { return BASE }
      if (arr[i] in known) { s = bs_src(arr[i], hops + 1); if (s != "") { return s } }
    }
    return ""
  }
  # 実際に効く before_script が .gcp_terraform_base の before_script を取り込んでいるか。
  function reaches_bs(j, hops,   s, n, arr, i) {
    if (hops > 20) { return 0 }
    s = bs_src(j, 0)
    if (s == BASE) { return 1 }
    if (s == "") { return 0 }
    n = split(bsrefs[s], arr, /[[:space:]]+/)
    for (i = 1; i <= n; i++) {
      if (arr[i] == "") { continue }
      if (arr[i] == BASE) { return 1 }
      if ((arr[i] in known) && reaches_bs(arr[i], hops + 1)) { return 1 }
    }
    return 0
  }
  # 免除は名前の完全一致で引く（~ で照合すると名前の . が任意の1文字になる）。
  BEGIN {
    Q = "\"" "\047"
    n = split(EXEMPT, ex, /[[:space:]]+/)
    for (i = 1; i <= n; i++) { if (ex[i] != "") { is_exempt[ex[i]] = 1 } }
  }
  /^[^[:space:]#]/ {
    flush()
    line = $0
    sub(/[[:space:]]*#.*$/, "", line)
    sub(/[[:space:]]+$/, "", line)
    if (line ~ /^\.?[A-Za-z_][A-Za-z0-9_.:-]*:$/) {
      name = line
      sub(/:$/, "", name)
    }
    next
  }
  name != "" && /^[[:space:]]/ && $0 !~ /^[[:space:]]*#/ && $0 !~ /^[[:space:]]*$/ {
    ind = $0
    sub(/[^[:space:]].*$/, "", ind)
    cur = length(ind)
    if (depth < 0) { depth = cur }
    # ブロック形式の列は、キーより深い字下げでもキーと同じ字下げでも YAML として正しい。
    if (in_ext == 1) {
      if (cur >= depth && $0 ~ /^[[:space:]]*-[[:space:]]/) {
        v = $0
        sub(/^[[:space:]]*-[[:space:]]*/, "", v)
        add_parents(v)
        next
      }
      in_ext = 0
    }
    if (cur == depth && $0 ~ /^[[:space:]]*extends:/) {
      v = $0
      sub(/^[[:space:]]*extends:[[:space:]]*/, "", v)
      if (v ~ /^[[:space:]]*(#.*)?$/) { in_ext = 1 } else { add_parents(v) }
    }
    if (in_env == 1 && cur <= depth) { in_env = 0 }
    if (in_bs == 1 && cur <= depth) { in_bs = 0 }
    if (cur == depth && $0 ~ /^[[:space:]]*before_script:/) { own_bs = 1; in_bs = 1 }
    # . で始まる名前（テンプレート名）を語として集める。!reference の形を字面で照合すると、1行形式・
    # 改行で分けた列・引用符・別のキーなど、照合しなかった形が素通りする。END で「届くテンプレート」と突き合わせる。
    if ($0 !~ /^[[:space:]]*#/) {
      t = $0
      sub(/[[:space:]]#.*$/, "", t)
      nt = split(t, tw, /[^A-Za-z0-9_.:-]+/)
      for (k = 1; k <= nt; k++) { if (substr(tw[k], 1, 1) == ".") { sub(/:$/, "", tw[k]); toks = toks " " tw[k] } }
      if (t ~ /(^|[[:space:]:,[-])&[A-Za-z_][A-Za-z0-9_-]*/) { has_anchor = 1 }
    }
    # before_script の中（キーと同じ行を含む）の !reference [X, before_script] の X を集める（[ と ] は 1 文字のブラケット式で書く）。
    if (in_bs == 1 && match($0, /!reference[[:space:]]*[[][^],]+,[[:space:]]*before_script[[:space:]]*[]]/)) {
      r = substr($0, RSTART, RLENGTH)
      sub(/^!reference[[:space:]]*[[][[:space:]]*/, "", r)
      sub(/[[:space:]]*,.*$/, "", r)
      gsub("[" Q "]", "", r)
      brefs = brefs " " r
    }
    if (in_env == 1 && $0 ~ /^[[:space:]]+action:/) {
      a = $0
      sub(/^[[:space:]]*action:[[:space:]]*/, "", a)
      sub(/[[:space:]]*#.*$/, "", a)
      gsub("[" Q "]", "", a)
      sub(/[[:space:]]+$/, "", a)
      env_action = a
    }
    if (cur == depth && $0 ~ /^[[:space:]]*environment:/) {
      has_env = 1
      in_env = 1
      if (match($0, /action:[[:space:]]*[^,}[:space:]]+/)) {
        a = substr($0, RSTART, RLENGTH)
        sub(/^action:[[:space:]]*/, "", a)
        gsub("[" Q "]", "", a)
        env_action = a
      }
    }
    if (cur == depth && $0 ~ /^[[:space:]]*stage:/) {
      v = $0
      sub(/^[[:space:]]*stage:[[:space:]]*/, "", v)
      sub(/[[:space:]]*#.*$/, "", v)
      gsub("[" Q "]", "", v)
      sub(/[[:space:]]+$/, "", v)
      st = v
    }
    # 免除の根拠（base の認証を打ち消す before_script: []）。[ と ] は 1 文字のブラケット式で書く。
    if (cur == depth && $0 ~ /^[[:space:]]*before_script:[[:space:]]*[[][[:space:]]*[]][[:space:]]*(#.*)?$/) {
      bs_empty = 1
    }
  }
  # ブロックに書いた名前のどれかが「届くテンプレート」か。
  function mentions_t(j,   n, arr, i) {
    n = split(dtoks[j], arr, /[[:space:]]+/)
    for (i = 1; i <= n; i++) { if (arr[i] != "" && (arr[i] in in_t)) { return 1 } }
    return 0
  }
  END {
    flush()
    # 届くテンプレート: .gcp_terraform_base と、extends で届くか届くテンプレートの名前を書いた hidden テンプレート。
    in_t[BASE] = 1
    for (pass = 0; pass < 20; pass++) {
      grew = 0
      for (i = 1; i <= count; i++) {
        j = order[i]
        if (substr(j, 1, 1) != "." || (j in in_t)) { continue }
        if (reaches(j, 0) || mentions_t(j)) { in_t[j] = 1; grew = 1 }
      }
      if (!grew) { break }
    }
    for (i = 1; i <= count; i++) {
      j = order[i]
      if (anchor[j] && ((j in in_t) || (substr(j, 1, 1) != "." && (reaches(j, 0) || mentions_t(j))))) { print "GCPANCHOR " j }
    }
    for (i = 1; i <= count; i++) {
      j = order[i]
      if (substr(j, 1, 1) == ".") { continue }
      # extends で継がず、届くテンプレートの名前を書いた（!reference で取り込んだ）だけのジョブも 4本を読むので数える
      # （extends で辿る列挙だけだと、この形の environment: 漏れが見えない）。
      if (!reaches(j, 0) && !mentions_t(j)) { continue }
      total_wif++
      if (j in is_exempt) {
        exempt_seen[j] = 1
        if (!bsempty[j]) { print "EXEMPTNOBS " j }
        continue
      }
      if (!hasenv[j]) { print "NOGCPENV " j; continue }
      if (!reaches_bs(j, 0)) { print "NOGCPBS " j }
      if (stage[j] != "apply" && action[j] != "prepare" && action[j] != "access") {
        print "BADGCPACTION " j " -> " (action[j] == "" ? "（省略）" : action[j])
      }
    }
    n = split(EXEMPT, ex, /[[:space:]]+/)
    for (i = 1; i <= n; i++) {
      if (ex[i] != "" && !(ex[i] in exempt_seen)) { print "EXEMPTMISSING " ex[i] }
    }
    printf "TOTALGCP %d\n", total_wif + 0
  }
' "${CI_YAML}")

total_gcp=$(printf '%s\n' "${gcp_result}" | awk '$1 == "TOTALGCP" { print $2 }')
no_gcp_env=$(printf '%s\n' "${gcp_result}" | awk '$1 == "NOGCPENV" { print $2 }')
exempt_missing=$(printf '%s\n' "${gcp_result}" | awk '$1 == "EXEMPTMISSING" { print $2 }')
exempt_no_bs=$(printf '%s\n' "${gcp_result}" | awk '$1 == "EXEMPTNOBS" { print $2 }')
bad_gcp_action=$(printf '%s\n' "${gcp_result}" | awk '$1 == "BADGCPACTION" { $1 = ""; sub(/^ /, ""); print }')
no_gcp_bs=$(printf '%s\n' "${gcp_result}" | awk '$1 == "NOGCPBS" { print $2 }')
gcp_anchor=$(printf '%s\n' "${gcp_result}" | awk '$1 == "GCPANCHOR" { print $2 }')

if [ -n "${gcp_anchor}" ]; then
  echo "ERROR: ${GCP_WIF_BASE} に届くテンプレート・ジョブで YAML アンカー（&name）を定義しています:" >&2
  echo "${gcp_anchor}" | sed 's/^/  - /' >&2
  echo "       *name で取り込まれた先をこの検査は辿れず、4本を読むジョブの environment: 漏れが見えなくなります。" >&2
  echo "       対処: アンカーではなく extends か !reference で共有する。" >&2
  exit 1
fi

# 0件を合格にしない（.gcp_terraform_base の改名や extends の書式変更で、辿れなくなった状態と区別がつかない）。
if [ "${total_gcp:-0}" -eq 0 ]; then
  echo "ERROR: ${GCP_WIF_BASE} を extends で継ぐか !reference で取り込むジョブが1本も見つかりませんでした。" >&2
  echo "       ${GCP_WIF_BASE} を改名したか、この検査が extends を辿れなくなっています。" >&2
  echo "       0件は合格にしません（「全部 environment: を持つ」が空虚に真になるため）。" >&2
  exit 1
fi

if [ -n "${exempt_missing}" ]; then
  echo "ERROR: 免除に名指ししたジョブが ${GCP_WIF_BASE} を継ぐ形で見つかりません:" >&2
  echo "${exempt_missing}" | sed 's/^/  - /' >&2
  echo "       改名・削除・extends の付け替えをしたなら、本スクリプトの GCP_WIF_EXEMPT_JOBS を直すこと。" >&2
  exit 1
fi

if [ -n "${exempt_no_bs}" ]; then
  echo "ERROR: 免除に名指ししたジョブが自分のブロックに before_script: [] を持っていません:" >&2
  echo "${exempt_no_bs}" | sed 's/^/  - /' >&2
  echo "       免除の根拠は「base の WIF 認証を before_script: [] で打ち消し、4本を読まない」こと。" >&2
  echo "       打ち消しが消えると environment: の無いまま認証を通り、空チェックで落ちる。" >&2
  echo "       対処: before_script: [] を戻すか、免除をやめて environment: を書く。" >&2
  exit 1
fi

if [ -n "${no_gcp_env}" ]; then
  echo "ERROR: ${GCP_WIF_BASE} を extends で継ぐか !reference で取り込むジョブで environment: が無いものがあります:" >&2
  echo "${no_gcp_env}" | sed 's/^/  - /' >&2
  echo "       GCP の WIF 変数4本は environment_scope（gcp-<環境>-*）で分けてあり、environment: の無いジョブには" >&2
  echo "       値が届かない（WIF の audience が空のまま組み立てられて失敗する）。" >&2
  echo "       対処: ジョブのブロックに environment: を書く（extends 元に置くとこの検査からは見えない）。" >&2
  echo "       plan は action: prepare、kubectl 系は gcp-\${GCP_ENVIRONMENT}-ops と action: access、apply は action 省略。" >&2
  echo "       WIF を使わないジョブなら GCP_WIF_EXEMPT_JOBS に名前で足す（before_script: [] で免除しない）。" >&2
  exit 1
fi

if [ -n "${no_gcp_bs}" ]; then
  echo "ERROR: ${GCP_WIF_BASE} を継ぐか取り込むジョブで、実際に効く before_script が ${GCP_WIF_BASE} の before_script を取り込んでいないものがあります:" >&2
  echo "${no_gcp_bs}" | sed 's/^/  - /' >&2
  echo "       before_script は extends で丸ごと置き換わるので、自分か中継のテンプレートで書き直すと WIF 認証と空チェックが消える。" >&2
  echo "       対処: 書き直した before_script の先頭に - !reference [${GCP_WIF_BASE}, before_script] を置く（中継のテンプレートの before_script を参照してもよい）。" >&2
  exit 1
fi

# name: の取り違えで値が空で届く場合の受け皿は、.gcp_terraform_base の before_script の空チェックだけ。
# それが消えたり条件が弱まったりすると、上の検査は全部通るのに STS の 400 しか出なくなるので、照合する。
# 条件の行は字面で、本体（if から最初の fi まで）は「echo の行だけが並び、fi の直前が exit 1」の形で見る。
# echo の文言は固定しないが、行の形は echo "…" >&2 だけに絞る（行末に ; exit 0 などを足されると本体が無効になる）。
# それ以外の行（true / exit 0 / : など）が挟まった時点で ERROR にする。
# 置き場所は .gcp_terraform_base の before_script: の下に限る（各ジョブは before_script だけを !reference で
# 取り込むので、after_script など別のキーに移ると全ジョブで消える）。before_script の中の順序は問わない
# （before_script の中には STS に問い合わせる処理が無く、script より先に必ず走る）。
# shellcheck disable=SC2016 # .gitlab-ci.yml の行の字面と比較するため意図的にシェル展開させない
GCP_EMPTY_GUARD='if [ -z "${GOOGLE_WORKLOAD_IDENTITY_PROVIDER:-}" ] || [ -z "${GCP_SERVICE_ACCOUNT:-}" ]; then'
gcp_guard_found=$(awk -v WANT="${GCP_EMPTY_GUARD}" -v BASE="${GCP_WIF_BASE}" '
  $0 == BASE ":" { in_b = 1; kd = -1; key = ""; next }
  /^[^[:space:]#]/ { in_b = 0 }
  in_b && /^[[:space:]]+[A-Za-z_][A-Za-z0-9_]*:/ {
    ind = $0
    sub(/[^[:space:]].*$/, "", ind)
    if (kd < 0) { kd = length(ind) }
    if (length(ind) == kd) { key = $0; sub(/^[[:space:]]+/, "", key); sub(/:.*$/, "", key); in_if = 0 }
  }
  in_b && key == "before_script" {
    line = $0
    sub(/^[[:space:]]+/, "", line)
    sub(/[[:space:]]+$/, "", line)
    if (in_if) {
      if (line == "fi") { in_if = 0; if (last == "exit 1" && bad == 0) { found = 1 }; next }
      if (last == "exit 1") { bad = 1 }
      if (line != "exit 1" && line !~ /^echo "[^"]*" >&2$/) { bad = 1 }
      last = line
      next
    }
    if (line == WANT) { in_if = 1; last = ""; bad = 0 }
  }
  END { print found + 0 }
' "${CI_YAML}")
if [ "${gcp_guard_found}" != "1" ]; then
  echo "ERROR: ${GCP_WIF_BASE} の before_script に WIF 変数の空チェックが見つかりません。" >&2
  echo "       期待する形: ${GCP_EMPTY_GUARD} の後に echo \"…\" >&2 の行だけが並び、fi の直前が exit 1" >&2
  echo "       これが無いと、environment: の名前が scope に一致せず空で届いたときに STS の 400 しか出ません。" >&2
  exit 1
fi

if [ -n "${bad_gcp_action}" ]; then
  echo "ERROR: ${GCP_WIF_BASE} を継ぐ apply 以外のジョブで environment: の action: が prepare / access 以外のものがあります:" >&2
  echo "${bad_gcp_action}" | sed 's/^/  - /' >&2
  echo "       省略や start は deployment を作り、apply の outdated 判定に plan や ops のジョブが混ざります。" >&2
  echo "       対処: plan は action: prepare、kubectl 系は action: access にする。" >&2
  exit 1
fi

echo "check-ci-plan-needs: plan ステージ ${total} 本すべてが needs: を持ち、apply ステージ ${total_apply} 本すべてが environment:（action は start）と script: 先頭の main 先頭確認を持ち、${GUARDED_NON_APPLY_JOBS:+${GUARDED_NON_APPLY_JOBS} も同じ確認を持ち、}${GCP_WIF_BASE} を継ぐか取り込む ${total_gcp} 本（免除 ${GCP_WIF_EXEMPT_JOBS}）が environment:（apply 以外は action が prepare / access）と ${GCP_WIF_BASE} の before_script（空チェックを含む）を持つことを確認しました"
