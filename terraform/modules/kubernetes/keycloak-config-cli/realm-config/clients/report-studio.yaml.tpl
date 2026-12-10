# report-studio 部品。aws/test が clients = ["report-studio"] で選ぶ。
# 選ばれない環境では、この client も realm ロールも URL の必須検査も入らない。

clients:
  # アプリ本体が Relying Party になる構成のため、**public client + PKCE** にする。
  # client secret を持たせないので Vault への配布経路も要らない。認可コードの交換は
  # アプリのバックエンドが code_verifier で行う（ブラウザは Keycloak と
  # アプリの間をリダイレクトするだけ）。
  #
  # base の kong client と役割が違う。あちらは Kong が Bearer を検証するための
  # bearer-only 相当で、こちらはブラウザのログインを担う standard flow。
  - clientId: report-studio
    name: report-studio
    enabled: true
    publicClient: true
    standardFlowEnabled: true
    # ブラウザのリダイレクトだけを使う。implicit は非推奨、direct access grants
    # （パスワードを直接投げる形）とサービスアカウントはこのアプリでは使わない。
    implicitFlowEnabled: false
    directAccessGrantsEnabled: false
    serviceAccountsEnabled: false
    # アプリ側の OIDC_REDIRECT_URI と完全一致させる。アプリは未設定なら
    # ALLOWED_ORIGIN + /api/v1/auth/oidc/callback を使うため、下の値がその導出結果。
    # ワイルドカードは使わない（任意の URL へ認可コードを飛ばせるため）。
    redirectUris:
      - ${REPORT_STUDIO_EXTERNAL_URL}/api/v1/auth/oidc/callback
    # ブラウザから Keycloak を直接叩かない（トークン交換はバックエンド）ため
    # CORS 許可は不要。webOrigins は空のままにする。
    webOrigins: []
    attributes:
      # public client なので PKCE は必須。S256 を明示しないと平文 challenge を
      # 受け付ける余地が残る。
      pkce.code.challenge.method: S256
      # RP-Initiated Logout の戻り先。アプリの既定は redirect_uri のオリジン + "/"。
      post.logout.redirect.uris: ${REPORT_STUDIO_EXTERNAL_URL}/

# realm ロール。report-studio は realm_access.roles を見て admin / user に
# マップする（OIDC_ADMIN_ROLE / OIDC_USER_ROLE）。
# report-studio-user を持たないユーザーはログインできない（fail-closed）。
# ユーザーへの割り当てはスコープ外（Admin Console で行う。keycloak-config-cli は
# ユーザーを管理しない方針）。
# 手順は scripts/setup-test.sh の phase8（テストユーザー作成）に併記してある。
roles:
  realm:
    - name: report-studio-admin
      description: report-studio の管理者。テンプレートの公開・ユーザー管理ができる
    - name: report-studio-user
      description: report-studio の利用者。これを持たないユーザーはログインできない
