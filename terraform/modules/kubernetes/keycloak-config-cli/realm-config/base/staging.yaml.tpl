# 全 staging 共通の realm 設定。環境ごとに要る client は ../clients/<名前>.yaml.tpl（部品）に
# 分け、aws/staging が clients で選ぶ。kong-grafana の client / realm ロール / グループは
# ../clients/kong-grafana.yaml.tpl。
# スコープ外: ユーザー作成・グループ参加

# realm 名は環境側の locals が単一ソース（HTTPRoute のパス限定にも同じ値を使う）
realm: ${REALM_NAME}
# report-studio client は clients/report-studio.yaml.tpl（部品）。staging で使うときは
# aws/staging の clients に "report-studio" を足す。
# 足すと REPORT_STUDIO_EXTERNAL_URL が staging でも必須になる。
enabled: true
editUsernameAllowed: false
displayName: "Infrastructure Platform (staging)"

# ログイン画面は外部公開されている（Grafana OIDC / kubectl OIDC）。Keycloak の既定は
# 総当たり検知が無効なので realm 側で止める。値は base/test.yaml.tpl と揃える。
# 全 client が directAccessGrantsEnabled: false で、パスワードを機械的に送る利用者はいない。
bruteForceProtected: true
failureFactor: 10
waitIncrementSeconds: 60
maxFailureWaitSeconds: 900

eventsEnabled: true
eventsExpiration: 604800
enabledEventTypes:
  - LOGIN
  - LOGIN_ERROR
  - LOGOUT
  - TOKEN_EXCHANGE
adminEventsEnabled: true
adminEventsDetailsEnabled: true

# Keycloak 26 の User Profile はスキーマ外属性を拒否するため全属性を明示する。
userProfile:
  attributes:
    - name: username
      permissions:
        view: ["admin", "user"]
        edit: ["admin", "user"]
      validations:
        length:
          min: 3
          max: 255
        username-prohibited-characters: {}
        up-username-not-idn-homograph: {}
    - name: email
      permissions:
        view: ["admin", "user"]
        edit: ["admin", "user"]
      required:
        roles: ["user"]
      validations:
        email: {}
        length:
          max: 255
    - name: firstName
      permissions:
        view: ["admin", "user"]
        edit: ["admin", "user"]
      required:
        roles: ["user"]
      validations:
        length:
          max: 255
        person-name-prohibited-characters: {}
    - name: lastName
      permissions:
        view: ["admin", "user"]
        edit: ["admin", "user"]
      required:
        roles: ["user"]
      validations:
        length:
          max: 255
        person-name-prohibited-characters: {}
    # grafana_role は kong-grafana の protocolMapper が読む属性だが、User Profile は
    # realm 全体のスキーマで部品から足せないため base に置く（部品を選ばなくても残る）。
    - name: grafana_role
      displayName: "Grafana Role"
      permissions:
        view: ["admin"]
        edit: ["admin"]
  groups:
    - name: user-metadata
      displayHeader: "User metadata"
      displayDescription: "Attributes, which refer to user metadata"

groups:
  # kubectl OIDC用。k8s RBAC側で"oidc:"prefix付きグループ名として参照する。
  - name: k8s-staging-admin
  - name: k8s-staging-viewer

clients:
  - clientId: kong
    publicClient: true
    standardFlowEnabled: false
    implicitFlowEnabled: false
    directAccessGrantsEnabled: false
    serviceAccountsEnabled: false
    attributes:
      pkce.code.challenge.method: S256
    protocolMappers:
      - name: kong-audience
        protocol: openid-connect
        protocolMapper: oidc-audience-mapper
        config:
          included.client.audience: kong
          access.token.claim: "true"
          id.token.claim: "false"

  # kubectl OIDC用。port-forward先のkubeloginローカルサーバーへのコールバック。
  - clientId: kubernetes-staging
    publicClient: true
    standardFlowEnabled: true
    implicitFlowEnabled: false
    directAccessGrantsEnabled: false
    serviceAccountsEnabled: false
    # fullScopeAllowed(デフォルトtrue)だとgrafana-admin等、無関係なrealm roleが
    # トークンに紛れ込む。kube-apiserver認証にはgroupsクレームだけで十分なため false にする。
    fullScopeAllowed: false
    # kubeloginのデフォルトlisten-address(127.0.0.1:8000, フォールバック18000)
    redirectUris:
      - "http://localhost:8000"
      - "http://localhost:18000"
    attributes:
      pkce.code.challenge.method: S256
    protocolMappers:
      - name: groups
        protocol: openid-connect
        protocolMapper: oidc-group-membership-mapper
        config:
          claim.name: groups
          full.path: "false"
          id.token.claim: "true"
          access.token.claim: "true"
          userinfo.token.claim: "true"
