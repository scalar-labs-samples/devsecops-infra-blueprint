# 全 test 共通の realm 設定（AWS test / GCP test）。環境ごとに要る client は
# ../clients/<名前>.yaml.tpl（部品）に分け、各環境が clients で選ぶ。
# スコープ外: ユーザー作成、kong-e2e-test Client（検証時だけ手動で作る）

# realm 名は環境側の locals が単一ソース（HTTPRoute のパス限定にも同じ値を使う）
realm: ${REALM_NAME}
enabled: true
editUsernameAllowed: false

# test は TLS を入れず http で公開する。Keycloak の既定 sslRequired: external は
# プライベート IP 以外からの http アクセスを拒否するため、既定のままだとログイン画面自体が出ない。
# ⚠️ この設定は test 限定。staging / 本番の realm 定義は別ファイル（base/staging.yaml.tpl）なので伝播しない。
#    test を TLS なしにするのは決定であって TODO ではない（インフラ構成は
#    アプリのマニフェストに影響しないため環境間で違ってよい）。方針を変える場合のみこの行を消す。
sslRequired: NONE

# test は TLS 無しで外部公開するため、ログインフォームが誰からでも叩ける。
# TLS 化を待たずに、総当たりだけは realm 側で止める（Keycloak の既定は無効）。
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

clients:
  - clientId: kong
    publicClient: true
    standardFlowEnabled: false
    implicitFlowEnabled: false
    directAccessGrantsEnabled: false
    serviceAccountsEnabled: false
    # bearer-only構成のため現時点でStandard Flowは使わないが、
    # 将来有効化されたときに未強制のまま残らないよう明示的にS256を設定しておく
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
