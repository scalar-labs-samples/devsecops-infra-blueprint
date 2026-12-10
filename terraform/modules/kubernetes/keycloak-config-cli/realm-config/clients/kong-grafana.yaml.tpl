# kong-grafana 部品（staging の Grafana OIDC）。aws/staging が clients = ["kong-grafana"] で選ぶ。
# client と、その client が使う realm ロール・グループをまとめて持つ。
#
# kong-grafana.secret は $(env:KONG_GRAFANA_CLIENT_SECRET) — 実行時にコンテナの
# 環境変数から注入される。平文の secret は書かない。

roles:
  realm:
    - name: grafana-admin
    - name: grafana-maintainer

groups:
  - name: grafana-admin
    attributes:
      grafana_role: ["Admin"]
    realmRoles:
      - grafana-admin
  - name: grafana-maintainer
    attributes:
      grafana_role: ["Editor"]
    realmRoles:
      - grafana-maintainer

clients:
  - clientId: kong-grafana
    publicClient: false
    standardFlowEnabled: true
    implicitFlowEnabled: false
    directAccessGrantsEnabled: false
    serviceAccountsEnabled: false
    secret: "$(env:KONG_GRAFANA_CLIENT_SECRET)"
    # 完全一致で指定する（ワイルドカードはサブドメイン偽装が成立し得るため使用しない）
    # ホストベース化後は Grafana 自身のホスト（grafana.<domain>）が redirect 先。Kong の
    # oidc-grafana プラグイン redirect_uri と完全一致させること。
    redirectUris:
      - "${GRAFANA_EXTERNAL_URL}/"
    webOrigins:
      - "${GRAFANA_EXTERNAL_URL}"
    attributes:
      pkce.code.challenge.method: S256
    protocolMappers:
      - name: grafana-role-mapper
        protocol: openid-connect
        protocolMapper: oidc-usermodel-attribute-mapper
        config:
          user.attribute: grafana_role
          claim.name: grafana_role
          jsonType.label: String
          id.token.claim: "false"
          access.token.claim: "true"
          userinfo.token.claim: "true"
          # グループ属性をユーザー属性として引き継ぐために必須
          aggregate.attrs: "true"
