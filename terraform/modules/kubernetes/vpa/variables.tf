variable "enabled" {
  description = "VPA オブジェクトの chart（terraform/charts/vpa）を入れるか。true にするには crd_installed も true であること（plan で止める）。"
  type        = bool
  default     = false
}

variable "crd_installed" {
  description = "VerticalPodAutoscaler CRD がクラスタに入っているか。GCP は infra 層 state の vertical_pod_autoscaling_enabled、AWS は上流の VPA chart を入れたか。既定値は置かない（呼び出し側が CRD の出どころを必ず決める）。"
  type        = bool
}

variable "namespace" {
  description = "Helm release の保管先 namespace。VPA オブジェクト自体は対象と同じ namespace に置かれ、ここには置かれない。"
  type        = string
  default     = "vpa"
}

variable "namespaces" {
  description = "VPA を置きうる namespace の対応表。キーは chart の targets[].namespace と同じ名前、enabled はその add-on が有効か、name は add-on module の namespace output（参照するだけで作成順の依存が付く）。chart の対象の namespace がキーに無い・対象が重複している・有効なのに name がキーと違う、は plan で止める。"
  type = map(object({
    enabled = bool
    name    = string
  }))
}

variable "extra_values_files" {
  description = "追加の values ファイル。[values-<cloud>.yaml, values-<env>.yaml] の順（環境別が後勝ち）。クラウド固有の対象と上書きはここで渡す。plan 時のガードもこの順で対象を読む。"
  type        = list(string)
  default     = []
}
