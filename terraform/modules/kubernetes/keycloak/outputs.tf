output "service_name" {
  description = "codecentric/keycloakx chart が作る Keycloak Service名。release名\"keycloak\"+chart\"keycloakx\"の命名規約への決め打ちで、Terraformのリソース属性から動的に導出したものではない。release名やchartを変えると値がズレる"
  value       = "keycloak-keycloakx-http"
}

output "namespace" {
  description = "Keycloak がデプロイされている namespace"
  value       = var.enabled ? kubernetes_namespace.this[0].metadata[0].name : "auth"
}

output "pod_label_selector" {
  description = "codecentric/keycloakx chart が Pod に付与するラベル。service_name outputと同じく決め打ちの値"
  value       = { "app.kubernetes.io/name" = "keycloakx" }
}

output "admin_console_url" {
  description = "--hostname-admin に渡した Admin Console の URL。keycloak-config-cli の master_frontend_url（master realm の frontendUrl）へそのまま渡すこと。2 箇所に別々のリテラルを書くと片方だけ変えた日に Admin Console が開けなくなる"
  value       = var.admin_console_url
}
