# クラスタに接続せず diagnosis の各分岐を固定する（override_data は Terraform 1.7+）。
mock_provider "kubernetes" {}

variables {
  enabled = true
}

run "ipv4_ok" {
  command = plan
  variables {
    address_kind = "ipv4"
  }
  override_data {
    target = data.kubernetes_resources.ingress_svc[0]
    values = {
      objects = [{
        metadata = { labels = { "gateway.networking.k8s.io/gateway-name" = "kong" } }
        status   = { loadBalancer = { ingress = [{ ip = "198.51.100.36" }] } }
      }]
    }
  }
  assert {
    condition     = output.diagnosis == "" && output.address == "198.51.100.36"
    error_message = "1 件・IP ありで通らない: ${output.diagnosis}"
  }
}

run "hostname_ok" {
  command = plan
  variables {
    address_kind = "hostname"
  }
  override_data {
    target = data.kubernetes_resources.ingress_svc[0]
    values = {
      objects = [{
        metadata = { labels = { "gateway.networking.k8s.io/gateway-name" = "kong" } }
        status   = { loadBalancer = { ingress = [{ hostname = "k8s-kong-abc.elb.ap-northeast-1.amazonaws.com" }] } }
      }]
    }
  }
  assert {
    condition     = output.diagnosis == "" && output.address == "k8s-kong-abc.elb.ap-northeast-1.amazonaws.com"
    error_message = "1 件・ホスト名ありで通らない: ${output.diagnosis}"
  }
}

run "no_service" {
  command = plan
  variables {
    address_kind = "ipv4"
  }
  override_data {
    target = data.kubernetes_resources.ingress_svc[0]
    values = {
      objects = []
    }
  }
  assert {
    condition     = strcontains(output.diagnosis, "で 0 件 / gateway-name を問わない ingress Service は 0 件")
    error_message = "0 件で落ちない: ${output.diagnosis}"
  }
}

run "label_missing" {
  command = plan
  variables {
    address_kind = "ipv4"
  }
  override_data {
    target = data.kubernetes_resources.ingress_svc[0]
    values = {
      objects = [{
        metadata = { labels = { app = "x" } }
        status   = { loadBalancer = { ingress = [{ ip = "198.51.100.36" }] } }
      }]
    }
  }
  assert {
    condition     = strcontains(output.diagnosis, "で 0 件 / gateway-name を問わない ingress Service は 1 件")
    error_message = "ラベル無しで落ちない: ${output.diagnosis}"
  }
}

run "other_gateway" {
  command = plan
  variables {
    address_kind = "ipv4"
  }
  override_data {
    target = data.kubernetes_resources.ingress_svc[0]
    values = {
      objects = [{
        metadata = { labels = { "gateway.networking.k8s.io/gateway-name" = "other" } }
        status   = { loadBalancer = { ingress = [{ ip = "198.51.100.36" }] } }
      }]
    }
  }
  assert {
    condition     = strcontains(output.diagnosis, "で 0 件 / gateway-name を問わない ingress Service は 1 件")
    error_message = "別 Gateway だけで落ちない: ${output.diagnosis}"
  }
}

run "two_services" {
  command = plan
  variables {
    address_kind = "ipv4"
  }
  override_data {
    target = data.kubernetes_resources.ingress_svc[0]
    values = {
      objects = [{
        metadata = { labels = { "gateway.networking.k8s.io/gateway-name" = "kong" } }
        status   = { loadBalancer = { ingress = [{ ip = "198.51.100.36" }] } }
        }, {
        metadata = { labels = { "gateway.networking.k8s.io/gateway-name" = "kong" } }
        status   = { loadBalancer = { ingress = [{ ip = "198.51.100.37" }] } }
      }]
    }
  }
  assert {
    condition     = strcontains(output.diagnosis, "で 2 件")
    error_message = "2 件で落ちない: ${output.diagnosis}"
  }
}

run "address_pending" {
  command = plan
  variables {
    address_kind = "ipv4"
  }
  override_data {
    target = data.kubernetes_resources.ingress_svc[0]
    values = {
      objects = [{
        metadata = { labels = { "gateway.networking.k8s.io/gateway-name" = "kong" } }
        status   = { loadBalancer = {} }
      }]
    }
  }
  assert {
    condition     = strcontains(output.diagnosis, "値: \"\"")
    error_message = "アドレス未割り当てで落ちない: ${output.diagnosis}"
  }
}

run "ipv4_malformed" {
  command = plan
  variables {
    address_kind = "ipv4"
  }
  override_data {
    target = data.kubernetes_resources.ingress_svc[0]
    values = {
      objects = [{
        metadata = { labels = { "gateway.networking.k8s.io/gateway-name" = "kong" } }
        status   = { loadBalancer = { ingress = [{ ip = "999.1.1.1" }] } }
      }]
    }
  }
  assert {
    condition     = strcontains(output.diagnosis, "ipv4 の形になっていません")
    error_message = "壊れた IP で落ちない: ${output.diagnosis}"
  }
}

run "ipv4_got_hostname" {
  command = plan
  variables {
    address_kind = "ipv4"
  }
  override_data {
    target = data.kubernetes_resources.ingress_svc[0]
    values = {
      objects = [{
        metadata = { labels = { "gateway.networking.k8s.io/gateway-name" = "kong" } }
        status   = { loadBalancer = { ingress = [{ hostname = "k8s-kong-abc.elb.ap-northeast-1.amazonaws.com" }] } }
      }]
    }
  }
  assert {
    condition     = strcontains(output.diagnosis, "ipv4 の形になっていません")
    error_message = "ipv4 にホスト名で落ちない: ${output.diagnosis}"
  }
}

run "hostname_got_ip" {
  command = plan
  variables {
    address_kind = "hostname"
  }
  override_data {
    target = data.kubernetes_resources.ingress_svc[0]
    values = {
      objects = [{
        metadata = { labels = { "gateway.networking.k8s.io/gateway-name" = "kong" } }
        status   = { loadBalancer = { ingress = [{ ip = "198.51.100.36" }] } }
      }]
    }
  }
  assert {
    condition     = strcontains(output.diagnosis, "hostname の形になっていません")
    error_message = "hostname に IP で落ちない: ${output.diagnosis}"
  }
}

run "ipv6" {
  command = plan
  variables {
    address_kind = "ipv4"
  }
  override_data {
    target = data.kubernetes_resources.ingress_svc[0]
    values = {
      objects = [{
        metadata = { labels = { "gateway.networking.k8s.io/gateway-name" = "kong" } }
        status   = { loadBalancer = { ingress = [{ ip = "2001:db8::1" }] } }
      }]
    }
  }
  assert {
    condition     = strcontains(output.diagnosis, "ipv4 の形になっていません")
    error_message = "IPv6 で落ちない: ${output.diagnosis}"
  }
}

run "ipv4_mapped_ipv6" {
  command = plan
  variables {
    address_kind = "ipv4"
  }
  override_data {
    target = data.kubernetes_resources.ingress_svc[0]
    values = {
      objects = [{
        metadata = { labels = { "gateway.networking.k8s.io/gateway-name" = "kong" } }
        status   = { loadBalancer = { ingress = [{ ip = "::ffff:1.2.3.4" }] } }
      }]
    }
  }
  assert {
    condition     = strcontains(output.diagnosis, "ipv4 の形になっていません")
    error_message = "IPv4 射影 IPv6 で落ちない: ${output.diagnosis}"
  }
}

run "disabled" {
  command = plan
  variables {
    address_kind = "ipv4"
    enabled      = false
  }
  assert {
    condition     = strcontains(output.diagnosis, "enabled = false で呼ばれている")
    error_message = "enabled = false で落ちない: ${output.diagnosis}"
  }
}
