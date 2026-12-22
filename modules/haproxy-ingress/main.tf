# =============================================================================
# haproxy-ingress -- ingress controller for clusters without a native one
# =============================================================================
# EKS uses the AWS Load Balancer Controller (ALB). AKS and GKE get the HAProxy
# Kubernetes Ingress Controller behind the cloud's L4 load balancer instead: a
# single, maintained controller for both, and FortiAIGate's backend speaks
# HTTPS (self-signed), which HAProxy handles per ingress with server-ssl --
# the same thing the ALB does with backend-protocol: HTTPS.
#
# Clients connect over HTTPS: the certificate passed in is HAProxy's default
# certificate, and the ingress annotations redirect port 80 to 443.

terraform {
  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = ">= 3.0.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 2.30.0"
    }
  }
}

variable "service_annotations" {
  description = "Cloud-specific annotations for the controller's LoadBalancer Service"
  type        = map(string)
  default     = {}
}

variable "load_balancer_ip" {
  description = "Reserved IP for the LoadBalancer Service; empty = assigned by the cloud"
  type        = string
  default     = ""
}

variable "tls_certificate_pem" {
  description = "Certificate HAProxy presents to clients"
  type        = string
}

variable "tls_private_key_pem" {
  type      = string
  sensitive = true
}

variable "proxy_timeout" {
  description = "Client and backend inactivity timeout. HAProxy's default, 50s, cuts long LLM answers off with a 504."
  type        = string
  default     = "600s"
}

variable "chart_version" {
  description = "haproxytech/kubernetes-ingress chart version; null = latest"
  type        = string
  default     = null
}

locals {
  namespace  = "haproxy-ingress"
  tls_secret = "faig-tls"
}

resource "kubernetes_namespace_v1" "haproxy" {
  metadata {
    name = local.namespace
  }
}

resource "kubernetes_secret_v1" "tls" {
  metadata {
    name      = local.tls_secret
    namespace = kubernetes_namespace_v1.haproxy.metadata[0].name
  }
  type = "kubernetes.io/tls"
  data = {
    "tls.crt" = var.tls_certificate_pem
    "tls.key" = var.tls_private_key_pem
  }
}

resource "helm_release" "haproxy" {
  name       = "haproxy-ingress"
  namespace  = kubernetes_namespace_v1.haproxy.metadata[0].name
  repository = "https://haproxytech.github.io/helm-charts"
  chart      = "kubernetes-ingress"
  version    = var.chart_version

  values = [yamlencode({
    controller = {
      replicaCount = 1
      ingressClass = "haproxy"
      ingressClassResource = {
        name = "haproxy"
      }
      defaultTLSSecret = {
        enabled         = true
        secretNamespace = local.namespace
        secret          = kubernetes_secret_v1.tls.metadata[0].name
      }
      service = merge({
        type        = "LoadBalancer"
        annotations = var.service_annotations
      }, var.load_balancer_ip == "" ? {} : { loadBalancerIP = var.load_balancer_ip })
      nodeSelector = { workload = "faig" }
      config = {
        "timeout-client" = var.proxy_timeout
        "timeout-server" = var.proxy_timeout
      }
    }
  })]

  wait    = true
  timeout = 600
}

output "ingress_class" {
  value = "haproxy"
}

output "namespace" {
  value = helm_release.haproxy.namespace
}

# Annotations the FortiAIGate ingress needs on this controller.
output "ingress_annotations_base" {
  value = {
    # Backend is HTTPS with a self-signed certificate (not verified, as the ALB).
    "haproxy.org/server-ssl" = "true"
    # Clients: port 80 answers with a redirect to HTTPS.
    "haproxy.org/ssl-redirect" = "true"
  }
}
