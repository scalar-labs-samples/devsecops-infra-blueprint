# realm.json には client_secret 等の機密値を含めない。
# $(env:VAR) 形式で書き、keycloak-config-cli 自身が実行時に環境変数から解決する。

locals {
  # realm は「共通部分（base/<environment>.yaml.tpl）+ 環境が選んだ client 部品
  # （clients/<名前>.yaml.tpl）」を Terraform が 1 枚に合体して渡す。keycloak-config-cli に
  # 複数ファイルを取り込ませないのは、ファイルを 1 枚ずつ「あるべき状態の全部」として順に
  # 適用するため、2 枚目が 1 枚目の client を消しうるから。
  realm_client_parts_dir = coalesce(var.client_parts_dir, "${path.module}/realm-config/clients")

  realm_template_files = merge(
    {
      base   = "${path.module}/realm-config/base/${var.environment}.yaml.tpl"
      master = "${path.module}/realm-config/master.yaml.tpl"
    },
    { for c in var.clients : "clients/${c}" => "${local.realm_client_parts_dir}/${c}.yaml.tpl" },
  )

  # tpl へ渡す値。全ての tpl にこのマップをそのまま渡すので、tpl 側だけ新しい
  # プレースホルダが増えた場合は templatefile() 自身が
  # "vars map does not contain key ..." で plan を止める（負のテストで確認済み）。
  # ＝「未知のプレースホルダ」はここが門で、下の走査は値の中身だけを見ればよい。
  realm_template_vars = {
    REALM_NAME                 = var.realm_name
    GRAFANA_EXTERNAL_URL       = var.grafana_external_url
    REPORT_STUDIO_EXTERNAL_URL = var.report_studio_external_url
    KUBECOST_EXTERNAL_URL      = var.kubecost_external_url
    MASTER_FRONTEND_URL        = var.master_frontend_url
  }

  # 部品が持ってよい最上位キー。ここに無いキーを部品に書いても合体で捨てられるので、
  # 黙って効かなくなる代わりに plan で止める（下の precondition）。
  realm_part_keys = ["clients", "roles", "groups"]

  # base に部品の要素を連結する。部品の roles は realm ロールと client ロール（roles.client.<clientId>）
  # だけ合体する（それ以外は下の precondition で止める。黙って捨てない）。
  # roles.client は、同じファイル（base / 部品）の clients にある client にだけ付けられる
  # （下の realm_client_roles_orphans で止める）。clientId の重複は realm_duplicate_names が止めるので、
  # 同じ clientId のロールを 2 つのファイルが持つことは起きず、merge で潰れない。
  #
  # groups は要素があるときだけ出す。keycloak-config-cli がグループを一度も管理していない realm に
  # groups を初めて流すと、空でも要素があっても、手で作ったグループまで消えるため（実測。
  # メンバーの所属ごと消える）。base に groups が無い環境（test）で groups を持つ部品を初めて
  # 選ぶときも同じことが起きるので、先に手で作ったグループが無いことを確かめる。
  # その代わり、base に groups が無い環境では、groups を持つ部品を選んでから外しても、
  # 部品が作ったグループは Keycloak に残る（groups キーごと消えて管理対象から外れる。実測）。
  # roles.realm は常に出すので、この残り方をするのは groups だけ。
  realm_base = yamldecode(templatefile(local.realm_template_files.base, local.realm_template_vars))

  # 部品は名前ごとに読み、形が崩れた部品は合体から外して下の precondition で名指しする
  # （そのまま合体すると yamldecode / keys / clientId のエラーになり、どの部品かが出ない）。
  # templatefile は try の外に置く（未知のプレースホルダは上のコメントのとおりそこで止める）。
  realm_part_texts   = { for c in var.clients : c => templatefile(local.realm_template_files["clients/${c}"], local.realm_template_vars) }
  realm_part_decoded = { for c, t in local.realm_part_texts : c => try(yamldecode(t), null) }
  realm_parts_malformed = [
    for c in var.clients : c if !can([
      keys(local.realm_part_decoded[c]),
      keys(try(local.realm_part_decoded[c].roles, {})),
      [for cid, rs in try(local.realm_part_decoded[c].roles.client, {}) : [for x in rs : tostring(x.name)]],
      [for x in try(local.realm_part_decoded[c].clients, []) : tostring(x.clientId)],
      [for x in try(local.realm_part_decoded[c].roles.realm, []) : tostring(x.name)],
      [for x in try(local.realm_part_decoded[c].groups, []) : tostring(x.name)],
    ])
  ]
  realm_parts = { for c in var.clients : c => local.realm_part_decoded[c] if !contains(local.realm_parts_malformed, c) }

  realm_clients = concat(try(local.realm_base.clients, []), flatten([for c in var.clients : try(local.realm_parts[c].clients, [])]))
  realm_roles   = concat(try(local.realm_base.roles.realm, []), flatten([for c in var.clients : try(local.realm_parts[c].roles.realm, [])]))
  realm_groups  = concat(try(local.realm_base.groups, []), flatten([for c in var.clients : try(local.realm_parts[c].groups, [])]))

  # client ロール（roles.client.<clientId>）。realm ロールと違い、管理対象の client が 1 つも
  # 無いうちから空で流すと、手で作った client ロールを消しうる（groups と同じ）ので、要素があるときだけ出す。
  realm_client_role_sources = concat([try(local.realm_base.roles.client, {})], [for c in var.clients : try(local.realm_parts[c].roles.client, {})])
  realm_client_roles        = merge(local.realm_client_role_sources...)

  realm = merge(
    local.realm_base,
    { clients = local.realm_clients },
    { roles = merge(try(local.realm_base.roles, {}), { realm = local.realm_roles }, { for k, v in { client = local.realm_client_roles } : k => v if length(v) > 0 }) },
    { for k, v in { groups = local.realm_groups } : k => v if length(v) > 0 },
  )

  realm_part_unknown_keys = {
    for c, p in local.realm_parts : c => concat(
      [for k in keys(p) : k if !contains(local.realm_part_keys, k)],
      [for k in keys(try(p.roles, {})) : "roles.${k}" if !contains(["realm", "client"], k)],
    )
  }
  realm_parts_with_unknown_keys = { for c, ks in local.realm_part_unknown_keys : c => ks if length(ks) > 0 }

  # 合体後に同じ名前が 2 回出たら plan で止める。部品名の重複は variables.tf の validation が
  # 見るが、部品が base や他の部品と同じ clientId / ロール名 / グループ名を持つ場合は concat が
  # そのまま並べる。keycloak-config-cli は同じ clientId を後勝ちで黙って上書きし、同じ realm
  # ロール名は 409 で Job を落とす（実測）。
  realm_duplicate_names = {
    for kind, names in {
      "clients[].clientId" = local.realm_clients[*].clientId
      "roles.realm[].name" = local.realm_roles[*].name
      "groups[].name"      = local.realm_groups[*].name
    } : kind => distinct([for n in names : n if length([for m in names : m if m == n]) > 1])
    if length(distinct(names)) != length(names)
  }

  # roles.client の clientId が同じファイルの clients に無ければ plan で止める。realm に無い client なら
  # Job が落ち、他のファイルの client なら、client ロールがその client を持つファイルの外に散らばる。
  realm_client_roles_orphans = flatten([
    for f, p in merge({ base = local.realm_base }, { for c, p in local.realm_parts : "clients/${c}" => p }) : [
      for k in keys(try(p.roles.client, {})) : "${f}: ${k}" if !contains([for x in try(p.clients, []) : x.clientId], k)
    ]
  ])

  # Job へ Secret から渡す環境変数。Job の env・下の突き合わせは、すべてこのマップから作る。
  # switch はその env を渡すかどうかを決める変数の名前（エラーの案内に使う）。このマップが
  # 作るのは「Secret を env で参照する」側だけ。Secret 自体を作る側は、kong-grafana は
  # modules/kubernetes/kong-oidc-grafana（auth ns 専用 SecretStore）、kong-kubecost は
  # このモジュール自身（共有 ClusterSecretStore）の ESO（ExternalSecret）。3 つ目を足すときは
  # ExternalSecret も足す（足さないと突き合わせは通り、Pod が起動できない）。
  realm_secret_envs = {
    KONG_GRAFANA_CLIENT_SECRET = {
      enabled     = var.kong_grafana_client_secret_enabled
      switch      = "kong_grafana_client_secret_enabled"
      secret_name = var.kong_grafana_secret_name
      secret_key  = var.kong_grafana_secret_key
    }
    KONG_KUBECOST_CLIENT_SECRET = {
      enabled     = var.kong_kubecost_client_secret_enabled
      switch      = "kong_kubecost_client_secret_enabled"
      secret_name = "keycloak-config-cli-kong-kubecost-secret"
      secret_key  = "client-secret"
    }
  }

  master_yaml = templatefile(local.realm_template_files.master, local.realm_template_vars)

  # realm が参照する $(env:VAR) と、Job が渡す環境変数は一致していなければならない。
  # 部品を選ぶスイッチ（clients）と secret を渡すスイッチ（realm_secret_envs の switch）が
  # 別なので、食い違うと plan は通り、Job が未定義の変数で落ちる（下の precondition で止める）。
  # keycloak-config-cli は取り込む全ファイルの生テキストを置換するので、master.yaml も
  # コメントごと走査する。
  #
  # 走査できるのは $(env:大文字の変数名) だけ。keycloak-config-cli の置換は Commons Text の
  # StringSubstitutor.createInterpolator() なので、既定値つき（$(env:X:-fallback)）や env 以外の
  # lookup（$(file:...)）も展開される。既定値つきは env を渡し忘れても Job が落ちず既定値が
  # 登録されるので、走査できない形の置換式はそれ自体を plan で止める。
  realm_raw_text = "${jsonencode(local.realm)}\n${local.master_yaml}"
  realm_subst_unknown = [
    for m in regexall("[$][(][^)]*[)]?", local.realm_raw_text) : m
    if !can(regex("^[$][(]env:[A-Z0-9_]+[)]$", m))
  ]
  realm_env_refs     = toset([for m in regexall("[$][(]env:([A-Z0-9_]+)[)]", local.realm_raw_text) : m[0]])
  realm_env_provided = toset([for name, e in local.realm_secret_envs : name if e.enabled])
  # 集合同士を == で比べない（空集合は要素型が合わず、どちらも空でも false になる）。
  realm_env_missing = tolist(setsubtract(local.realm_env_refs, local.realm_env_provided))
  realm_env_unused  = tolist(setsubtract(local.realm_env_provided, local.realm_env_refs))
  realm_env_mismatch_hints = concat(
    [for name in local.realm_env_missing : contains(keys(local.realm_secret_envs), name)
      ? "${name}: realm が参照しているが Job が渡していない。${local.realm_secret_envs[name].switch} = true にする"
    : "${name}: realm が参照しているが、このモジュールに渡す手段が無い。main.tf の realm_secret_envs に足す"],
    [for name in local.realm_env_unused :
    "${name}: Job が渡しているが realm が参照していない。${local.realm_secret_envs[name].switch} = false にするか、この変数を使う部品を clients に選ぶ"],
  )

  # どの値が必須かは環境ではなく「使う tpl」が決める。列挙せず、base + 選んだ部品 + master
  # だけを走査するので、部品を選んだ日に「その環境でも *_URL が必須」へ自動で変わり、
  # 選ばない環境では要求されない。
  realm_template_placeholders_by_file = {
    for k, f in local.realm_template_files :
    k => toset([for m in regexall("[$][{]([A-Z0-9_]+)[}]", file(f)) : m[0]])
  }

  realm_template_placeholders = toset(flatten([
    for ps in values(local.realm_template_placeholders_by_file) : tolist(ps)
  ]))

  # base / master が 0 件なら走査が空振りしている。合算で見ると、片方の tpl だけ
  # 書式が変わったときに他方の件数で埋め合わされて無言で素通りする。
  # 部品は 1 つもプレースホルダを持たなくてよい（URL を要らない client がありうる）ので対象外。
  realm_templates_without_placeholders = [
    for k, ps in local.realm_template_placeholders_by_file : local.realm_template_files[k]
    if contains(["base", "master"], k) && length(ps) == 0
  ]

  # *_URL は「スキームとホストが揃った絶対 URL」であること。空文字だと相対 redirect_uri
  # （"/api/v1/auth/oidc/callback"）が、base_domain 未設定だとホスト欠落の URL
  # （"https://grafana."）が realm に登録される。どちらも apply も import も成功する。
  #
  # 見ていないもの: URL 検査の対象は名前が _URL で終わるプレースホルダだけ。URL を
  # 入れるのに別名（*_HOST 等）にすると検査に入らない。パスやクエリも許していない
  # （現在の利用箇所はすべてオリジンのみ）。増やすときは命名を _URL に揃えること。
  realm_template_invalid_urls = [
    for p in local.realm_template_placeholders : p
    if endswith(p, "_URL") && !can(regex("^https?://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]+)?$", lookup(local.realm_template_vars, p, "")))
  ]
}

resource "kubernetes_config_map_v1" "realm_config" {
  count = var.enabled ? 1 : 0

  metadata {
    name      = "keycloak-config-cli-realm-config"
    namespace = var.namespace
  }

  data = {
    # YAML を文字列で組まず、decode した構造を jsonencode する（plan が変更を構造単位で表示する）。
    # keycloak-config-cli は JSON も読み、$(env:VAR) の置換はパース前の生テキストに効く。
    "realm.json"  = jsonencode(local.realm)
    "master.yaml" = local.master_yaml
  }

  lifecycle {
    # 走査そのものが空振りしたら落とす。base / master は最低 1 つはプレースホルダを
    # 持つ（realm 名 / frontendUrl）ので、0 件は「書式が変わった」以外にありえない。
    # 0 件を合格にすると、下の URL 検査が対象 0 個で無言の素通りになる。
    precondition {
      condition     = length(local.realm_templates_without_placeholders) == 0
      error_message = "realm-config の tpl からプレースホルダを 1 つも読み取れませんでした: ${join(", ", local.realm_templates_without_placeholders)}（書式変更か、ファイルの読み込み失敗）。"
    }

    precondition {
      condition     = length(local.realm_parts_malformed) == 0
      error_message = "realm-config/clients の部品を読めません: ${join(", ", local.realm_parts_malformed)}。YAML のマップであること、clients[] に clientId、roles.realm[] / roles.client.<clientId>[] / groups[] に name があること、空のキー（roles: だけの行など）が無いことを確かめてください。"
    }

    precondition {
      condition     = length(local.realm_parts_with_unknown_keys) == 0
      error_message = "realm-config/clients の部品に、合体の対象外のキーがあります: ${jsonencode(local.realm_parts_with_unknown_keys)}。使えるのは ${join(", ", local.realm_part_keys)} だけで、roles は roles.realm と roles.client だけです（それ以外は base に書くか、合体処理に足してください）。"
    }

    precondition {
      condition     = length(local.realm_duplicate_names) == 0
      error_message = "合体後の realm に同じ名前が 2 回以上あります: ${jsonencode(local.realm_duplicate_names)}。base と部品、または部品同士で clientId / realm ロール名 / グループ名が重なっています。"
    }

    precondition {
      condition     = length(local.realm_client_roles_orphans) == 0
      error_message = "roles.client の clientId が、同じファイルの clients にありません: ${join(", ", local.realm_client_roles_orphans)}。client ロールは、その client を定義している部品（または base）にだけ書けます。"
    }

    precondition {
      condition     = length(local.realm_subst_unknown) == 0
      error_message = "realm に、検査できない置換式があります: ${join(", ", local.realm_subst_unknown)}。使えるのは $(env:大文字の変数名) だけです（既定値つき・env 以外の lookup は、渡し忘れを plan で検出できないため使わない）。"
    }

    precondition {
      condition     = length(local.realm_env_mismatch_hints) == 0
      error_message = "realm が参照する環境変数と、Job が渡す環境変数が一致しません。\n${join("\n", local.realm_env_mismatch_hints)}"
    }

    precondition {
      condition     = length(local.realm_template_invalid_urls) == 0
      error_message = "realm-config の tpl が参照している URL が絶対 URL になっていません: ${join(", ", local.realm_template_invalid_urls)}。空文字やホスト欠落のまま import すると、相対 redirect_uri や到達不能な redirect_uri が realm に登録されます（呼び出し側の base_domain 未設定が典型）。"
    }
  }
}

# kong-grafana の client_secret（staging専用）は modules/kubernetes/kong-oidc-grafana が
# auth ns 専用の SecretStore / Vault role で同期する（secret/<prefix>/kong-oidc-grafana には
# Kong が kong-role で直読みする session_secret も同居するため、共有の eso-policy /
# ClusterSecretStore には入れない）。このモジュールは Secret 名（var.kong_grafana_secret_name）
# を env の value_from で参照するだけで、ExternalSecret 自体は作らない。

# kong-kubecost の client_secret（GCP test）。
# Vault の secret/<prefix>/kong-oidc-kubecost（client_id / client_secret）を auth ns に同期する。
# kubecost ns 側の同期（Kong の openid-connect プラグインが読む）は kubecost モジュールが持つ。
# creationPolicy = Owner / deletionPolicy = Retain は keycloak モジュールの keycloak-secret と同じ。
# Job は ExternalSecret が Ready になってから作る（下の wait と Job の depends_on）。
# Vault の値が無い・ESO の policy が無いときは、Job の timeout ではなくここで 3 分で落ちる。
# Vault の値を変えても Keycloak 側は Job が作り直されるまで古いまま（上の Job 名の注記）。

resource "kubernetes_manifest" "kong_kubecost_external_secret" {
  count = var.enabled && var.kong_kubecost_client_secret_enabled ? 1 : 0

  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "keycloak-config-cli-kong-kubecost"
      namespace = var.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = "ClusterSecretStore"
        name = var.secret_store_name
      }
      target = {
        name           = local.realm_secret_envs.KONG_KUBECOST_CLIENT_SECRET.secret_name
        creationPolicy = "Owner"
        deletionPolicy = "Retain"
      }
      data = [
        { secretKey = local.realm_secret_envs.KONG_KUBECOST_CLIENT_SECRET.secret_key, remoteRef = { key = "${var.vault_secret_prefix}/kong-oidc-kubecost", property = "client_secret" } },
      ]
    }
  }

  # Vault 未投入・権限不足をここで止める（Job の 15 分待ちで落とさず、原因のリソースで落とす）。
  wait {
    condition {
      type   = "Ready"
      status = "True"
    }
  }

  timeouts {
    create = "3m"
    update = "3m"
  }

  lifecycle {
    precondition {
      condition     = var.secret_store_ready
      error_message = "kong_kubecost_client_secret_enabled=true ですが secret_store_ready が false です。ESO と vault モジュールの両方が有効になり ClusterSecretStore ${var.secret_store_name} が作成されるまでは、Job が client_secret を読めず起動失敗します。"
    }

    precondition {
      condition     = var.secret_store_name != "" && var.vault_secret_prefix != ""
      error_message = "kong_kubecost_client_secret_enabled=true のときは secret_store_name と vault_secret_prefix が必須です（空だと ExternalSecret が store / Vault のパスを解決できず、Job が起動しません）。"
    }
  }
}

# auth namespace は deny-all がベースのため、DNS と Keycloak への通信を明示的に許可する。

resource "kubernetes_manifest" "netpol_egress" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "allow-keycloak-config-cli-egress"
      namespace = var.namespace
    }
    spec = {
      podSelector = { matchLabels = { app = "keycloak-config-cli" } }
      policyTypes = ["Egress"]
      egress = [
        {
          # DNS。宛先を絞らないのは、NodeLocal DNSCache があるクラスタでは同じノード上の
          # node-local-dns が応答し、podSelector も ipBlock も当たらないため。
          ports = [{ port = 53, protocol = "UDP" }, { port = 53, protocol = "TCP" }]
        },
        {
          ports = [{ port = 8080, protocol = "TCP" }]
          to    = [{ podSelector = { matchLabels = var.keycloak_pod_label_selector } }]
        },
      ]
    }
  }
}

# 同じ podSelector への NetworkPolicy は OR で加算されるため、既存の
# netpol_keycloak_cluster 等とは別オブジェクトとして追加してよい。

resource "kubernetes_manifest" "netpol_ingress_to_keycloak" {
  count = var.enabled ? 1 : 0

  manifest = {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata = {
      name      = "allow-keycloak-config-cli-to-keycloak"
      namespace = var.namespace
    }
    spec = {
      podSelector = { matchLabels = var.keycloak_pod_label_selector }
      policyTypes = ["Ingress"]
      ingress = [
        {
          from  = [{ podSelector = { matchLabels = { app = "keycloak-config-cli" } } }]
          ports = [{ port = 8080, protocol = "TCP" }]
        },
      ]
    }
  }
}

# Job.spec.template は immutable なので、内容が変わったら新しいJobを作る必要がある。
# 名前にPod spec全体（ConfigMap・image・secretフラグ）のハッシュを含めて実現する。
# kong_kubecost_client_secret_enabled は入れない。切り替えると realm.json も必ず変わる
# （realm_env_missing / realm_env_unused が食い違いを止める）ので、足すと AWS staging の Job 名だけが変わる。
# secret の値は入らないため、Vault の値を変えただけでは Job は再実行されない（手順は setup-gcp-test の ⑩）。

resource "kubernetes_job_v1" "this" {
  count = var.enabled ? 1 : 0

  metadata {
    # concat で条件付きの要素にする（join の引数内で三項演算子の偽側を "" にすると、false でも
    # 要素数が 1 つ増えて join の結果に余分な区切り文字が付き、ハッシュが変わってしまう）。
    name = "keycloak-config-cli-${substr(sha256(join("|", concat(
      [
        kubernetes_config_map_v1.realm_config[0].data["realm.json"],
        kubernetes_config_map_v1.realm_config[0].data["master.yaml"],
        var.image,
        tostring(var.kong_grafana_client_secret_enabled),
      ],
      # kong-grafana の Secret を CSI から ESO に変えた版の印（pod spec が変わるため）。入れ替え直後に同名の旧 Job が
      # 残っていても置換でなく新規作成にする。grafana を使わない環境の Job 名は変えない。
      var.kong_grafana_client_secret_enabled ? ["secret-source=eso"] : [],
    ))), 0, 8)}"
    namespace = var.namespace
  }

  spec {
    backoff_limit = 5
    # TTL経過後に古いJobが消えるとplanが毎回「1 to add」を示すが、
    # keycloak-config-cliは冪等なので毎apply再実行されても実害はなく意図的。
    ttl_seconds_after_finished = 3600

    template {
      metadata {
        labels = merge({ app = "keycloak-config-cli" }, var.pod_labels)
      }

      spec {
        restart_policy = "Never"

        container {
          name  = "keycloak-config-cli"
          image = var.image

          resources {
            requests = {
              cpu    = "100m"
              memory = "256Mi"
            }
            limits = {
              cpu    = "500m"
              memory = "512Mi"
            }
          }

          env {
            name  = "KEYCLOAK_URL"
            value = "http://${var.keycloak_service_name}.${var.namespace}.svc.cluster.local:80"
          }
          env {
            name  = "KEYCLOAK_USER"
            value = "admin"
          }
          env {
            name = "KEYCLOAK_PASSWORD"
            value_from {
              secret_key_ref {
                name = "keycloak-secret"
                key  = "admin-password"
              }
            }
          }
          env {
            name  = "KEYCLOAK_AVAILABILITYCHECK_ENABLED"
            value = "true"
          }
          env {
            name  = "KEYCLOAK_AVAILABILITYCHECK_TIMEOUT"
            value = "120s"
          }
          env {
            name  = "IMPORT_FILES_LOCATIONS"
            value = "/config/*"
          }
          env {
            name  = "IMPORT_VAR_SUBSTITUTION_ENABLED"
            value = "true"
          }

          dynamic "env" {
            for_each = { for name, e in local.realm_secret_envs : name => e if e.enabled }
            content {
              name = env.key
              value_from {
                secret_key_ref {
                  name = env.value.secret_name
                  key  = env.value.secret_key
                }
              }
            }
          }

          volume_mount {
            name       = "realm-config"
            mount_path = "/config"
            read_only  = true
          }
        }

        volume {
          name = "realm-config"
          config_map {
            name = kubernetes_config_map_v1.realm_config[0].metadata[0].name
          }
        }
      }
    }
  }

  wait_for_completion = true

  # backoff_limit × AVAILABILITYCHECK_TIMEOUT だけで10分超えるため、5分だと
  # Job のリトライ中に Terraform が先にタイムアウトしうる。
  timeouts {
    create = "15m"
  }

  # kong-grafana の Secret は modules/kubernetes/kong-oidc-grafana が作る。順序は
  # var.kong_grafana_secret_name（そのモジュールの ExternalSecret の output）の参照で付く。
  depends_on = [
    kubernetes_manifest.netpol_egress,
    kubernetes_manifest.netpol_ingress_to_keycloak,
    kubernetes_manifest.kong_kubecost_external_secret,
  ]
}
