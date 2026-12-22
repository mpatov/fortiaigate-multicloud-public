# terraform test -- HTTPS settings of the HAProxy ingress, offline (mock providers).

mock_provider "helm" {}
mock_provider "kubernetes" {}

run "cert" {
  command = apply
  module {
    source = "../tls-cert"
  }
  variables {
    common_name  = "203.0.113.10"
    ip_addresses = ["203.0.113.10"]
  }
  assert {
    condition     = startswith(output.cert_pem, "-----BEGIN CERTIFICATE-----")
    error_message = "tls-cert must produce a PEM certificate"
  }
}

run "default_certificate_and_redirect" {
  command = plan
  variables {
    tls_certificate_pem = run.cert.cert_pem
    tls_private_key_pem = run.cert.private_key_pem
    load_balancer_ip    = "203.0.113.10"
  }
  assert {
    condition     = yamldecode(helm_release.haproxy.values[0]).controller.defaultTLSSecret == { enabled = true, secretNamespace = "haproxy-ingress", secret = "faig-tls" }
    error_message = "HAProxy must present the faig-tls secret as its default certificate"
  }
  assert {
    condition     = yamldecode(helm_release.haproxy.values[0]).controller.service.loadBalancerIP == "203.0.113.10"
    error_message = "the reserved IP must be set on the Service"
  }
  assert {
    condition     = kubernetes_secret_v1.tls.type == "kubernetes.io/tls" && kubernetes_secret_v1.tls.data["tls.crt"] == run.cert.cert_pem
    error_message = "the TLS secret must hold the certificate"
  }
  assert {
    condition     = output.ingress_annotations_base["haproxy.org/ssl-redirect"] == "true"
    error_message = "port 80 must redirect to HTTPS"
  }
  assert {
    condition     = yamldecode(helm_release.haproxy.values[0]).controller.config == { "timeout-client" = "600s", "timeout-server" = "600s" }
    error_message = "HAProxy must wait 10 minutes for long LLM answers (default 50s)"
  }
}

run "no_reserved_ip" {
  command = plan
  variables {
    tls_certificate_pem = run.cert.cert_pem
    tls_private_key_pem = run.cert.private_key_pem
  }
  assert {
    condition     = !contains(keys(yamldecode(helm_release.haproxy.values[0]).controller.service), "loadBalancerIP")
    error_message = "without a reserved IP the cloud assigns one"
  }
}
