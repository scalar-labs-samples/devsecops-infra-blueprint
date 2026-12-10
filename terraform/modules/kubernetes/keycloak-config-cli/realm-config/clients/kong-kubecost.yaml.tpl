# kong-kubecost 部品（GCP test の kubecost UI を Kong + Keycloak で管理者だけに公開する）。
# gcp/test が clients = ["kong-kubecost"] で選ぶ（kubecost が有効で、公開 URL があるとき）。
# 認証も認可も Kong の openid-connect で完結させる
# （kubecost 自身の OIDC は enterprise キーが要る）。
#
# kubecost-admin は realm ロールではなく、この client の client ロール。kubecost でしか意味を
# 持たないので、client 専用の名前空間に置く。Kong は roles_claim:
# [resource_access, kong-kubecost, roles] で読む（既定の ["roles"] はこのトークンに無く、
# 書き忘れると管理者も含めて全員 403 になる）。
#
# kong-kubecost.secret は $(env:KONG_KUBECOST_CLIENT_SECRET) — 実行時にコンテナの
# 環境変数から注入される。平文の secret は書かない。
#
# 管理者への kubecost-admin の割り当ては手作業（Keycloak Admin Console）。この部品を外して
# 戻した場合は client ごと作り直されるので、割り当てもやり直す。

roles:
  client:
    kong-kubecost:
      - name: kubecost-admin

clients:
  - clientId: kong-kubecost
    publicClient: false
    standardFlowEnabled: true
    implicitFlowEnabled: false
    directAccessGrantsEnabled: false
    serviceAccountsEnabled: false
    secret: "$(env:KONG_KUBECOST_CLIENT_SECRET)"
    # 完全一致で指定する（ワイルドカードはサブドメイン偽装が成立し得るため使用しない）。
    # Kong の openid-connect プラグインの redirect_uri と完全一致させること。
    redirectUris:
      - "${KUBECOST_EXTERNAL_URL}/"
    webOrigins:
      - "${KUBECOST_EXTERNAL_URL}"
    attributes:
      pkce.code.challenge.method: S256
    protocolMappers:
      # access token の aud に kong-kubecost を入れる（Kong は audience_required で照合する）。
      # 無いと aud は account だけになる。トークンを要求した client 自身は、kubecost-admin を
      # 持つユーザーでも aud に入らない（Keycloak 26.5.5 で実測）。base の kong-audience と同じ形。
      - name: kong-kubecost-audience
        protocol: openid-connect
        protocolMapper: oidc-audience-mapper
        config:
          included.client.audience: kong-kubecost
          access.token.claim: "true"
          id.token.claim: "false"
