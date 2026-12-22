# =============================================================================
# tls-cert -- self-signed certificate for the FortiAIGate front end
# =============================================================================
# Encrypts the traffic between clients and the cloud load balancer on the
# cloud's own address (no DNS zone needed). It is not issued by a public CA:
# browsers warn, and clients trust it with the PEM in the tls_certificate
# output. Re-applying within 30 days of expiry creates a new one.

terraform {
  required_providers {
    tls = {
      source  = "hashicorp/tls"
      version = ">= 4.0.0"
    }
  }
}

variable "common_name" {
  type = string
}

variable "dns_names" {
  type    = list(string)
  default = []
}

variable "ip_addresses" {
  type    = list(string)
  default = []
}

variable "validity_hours" {
  type    = number
  default = 8760 # one year
}

resource "tls_private_key" "this" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "this" {
  private_key_pem = tls_private_key.this.private_key_pem

  subject {
    common_name  = var.common_name
    organization = "FortiAIGate PoC (self-signed)"
  }
  dns_names    = var.dns_names
  ip_addresses = var.ip_addresses

  validity_period_hours = var.validity_hours
  early_renewal_hours   = 720

  allowed_uses = ["digital_signature", "key_encipherment", "server_auth"]
}

output "cert_pem" {
  value = tls_self_signed_cert.this.cert_pem
}

output "private_key_pem" {
  value     = tls_private_key.this.private_key_pem
  sensitive = true
}
