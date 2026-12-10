plugin "terraform" {
  enabled = true
  # 既定値に頼らず明示する。tflint の既定は「all（bundled plugin は recommended）」で、
  # このブロックを宣言しているかどうかでどちらが効くかが変わる。
  # recommended だと terraform_standard_module_structure / terraform_documented_outputs /
  # terraform_documented_variables / terraform_naming_convention / terraform_comment_syntax /
  # terraform_module_shallow_clone が黙って外れ、パイプラインは緑のままになる。
  preset = "all"
}

rule "terraform_typed_variables" {
  enabled = true
}

rule "terraform_deprecated_index" {
  enabled = true
}

rule "terraform_unused_declarations" {
  enabled = true
}

rule "terraform_comment_syntax" {
  enabled = true
}

# child module で使う providers はルートの required_providers に宣言するのが正しい Terraform の書き方。
# TFLint はルートモジュールのみをスキャンするため child module での使用を検知できず false positive になる。
rule "terraform_unused_required_providers" {
  enabled = false
}

plugin "google" {
  enabled = true
  version = "0.39.0"
  source  = "github.com/terraform-linters/tflint-ruleset-google"
}
