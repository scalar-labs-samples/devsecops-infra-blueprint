# Admin Consoleは常にmaster Realmで自身を認証するため、frontendUrlが
# port-forward先と異なるとCSP(frame-src 'self')でiframe埋め込みがブロックされ、
# Admin UIが開けない。frontendUrlをport-forward先に固定して解決する。
realm: master
attributes:
  frontendUrl: "${MASTER_FRONTEND_URL}"
