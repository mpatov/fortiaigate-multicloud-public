# =============================================================================
# fortiaigate -- the FortiAIGate Helm release, cloud-neutral
# =============================================================================
# The values are the ones validated on EKS and, for the GPU sharing, on GKE,
# with every cloud-specific part (registry, ingress, storage, node labels)
# turned into an input. Nothing else is installed: no Open WebUI, no LLM
# provider. Licences are uploaded in the GUI after the install.

terraform {
  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = ">= 3.0.0"
    }
  }
}

module "release" {
  source = "../release"
}

variable "vllm_gpu_attach" {
  description = "shared = Triton and vLLM in one pod (needs the NVIDIA container runtime as containerd's default: EKS); dedicated = vLLM in its own pod on a time-shared GPU (GKE, AKS)"
  type        = string
  default     = "shared"
  validation {
    condition     = contains(["shared", "dedicated"], var.vllm_gpu_attach)
    error_message = "vllm_gpu_attach must be shared or dedicated."
  }
}

variable "vllm_gpu_memory_utilization" {
  description = "With vllm_gpu_attach = dedicated: vLLM's share of the GPU memory (the chart uses 0.80 beside Triton); empty = chart default"
  type        = string
  default     = ""
}

variable "chart_dir" {
  description = "Path to the extracted FortiAIGate Helm chart (Chart.yaml inside), checked and patched by scripts/chart-check.sh"
  type        = string
}

variable "image_registry" {
  description = "Registry prefix the images live under: <prefix>/fortiaigate/<component>:<tag>"
  type        = string
}

variable "build_tag" {
  description = "Image tag of the build; empty = the build of modules/release"
  type        = string
  default     = ""
}

variable "namespace" {
  type    = string
  default = "fortiaigate"
}

variable "release_name" {
  type    = string
  default = "fortiaigate"
}

variable "gpu_enabled" {
  type    = bool
  default = true
}

variable "gpu_profile" {
  description = "fortiaigate.gpu.type (chart gpu-profiles.yaml key); empty = chart default tuning"
  type        = string
  default     = ""
}

variable "ingress_class" {
  type = string
}

variable "ingress_annotations" {
  type    = map(string)
  default = {}
}

variable "rwo_storage_class" {
  description = "Block storage for PostgreSQL and Redis (single pod, needs chown)"
  type        = string
}

variable "rwx_storage_class" {
  description = "Shared FortiAIGate volume (ReadWriteMany across pods)"
  type        = string
}

variable "rwx_storage_size" {
  description = "Size of the shared volume; empty = the chart's default (16Gi). Azure Files premium NFS needs 100Gi at least."
  type        = string
  default     = ""
}

variable "node_selector" {
  description = "Places the CPU workloads on the faig node pool. Triton/vLLM is placed by its nvidia.com/gpu request."
  type        = map(string)
  default     = { workload = "faig" }
}

variable "extra_values" {
  description = "Additional values YAML, applied last (overrides everything above)"
  type        = string
  default     = ""
}

variable "timeout_seconds" {
  type    = number
  default = 900
}

locals {
  tag = var.build_tag != "" ? var.build_tag : module.release.build_tag

  values = {
    fortiaigate = {
      image = {
        repository = "${var.image_registry}/fortiaigate"
        tag        = local.tag
      }
      # Drives strategy.type of every Deployment. With one GPU a rolling
      # Triton/vLLM pod would wait forever for the card.
      updateStrategy = "Recreate"
      gpu = merge(
        { enabled = var.gpu_enabled },
        var.gpu_enabled && var.gpu_profile != "" ? { type = var.gpu_profile } : {}
      )
    }

    ingress = {
      enabled     = true
      className   = var.ingress_class
      annotations = var.ingress_annotations
    }

    postgresql = {
      primary           = { persistence = { storageClass = var.rwo_storage_class } }
      volumePermissions = { enabled = true }
    }
    redis = {
      master = { persistence = { storageClass = var.rwo_storage_class } }
    }
    storage = merge(
      { storageClass = var.rwx_storage_class },
      var.rwx_storage_size != "" ? { size = var.rwx_storage_size } : {}
    )

    nodeSelector = var.node_selector

    # One card, two engines (one licence). Pinned instead of `auto`, which
    # would decide from the node list. On GKE "shared" leaves vLLM without a
    # GPU ("Failed to infer device type"): there vLLM runs as its own pod and
    # the card is time-shared (gcp/main.tf).
    vllm = merge(
      { gpuAttach = var.vllm_gpu_attach },
      var.vllm_gpu_memory_utilization != "" ? { gpuMemoryUtilization = var.vllm_gpu_memory_utilization } : {}
    )
    # PoC replica counts; component sizing stays as the chart ships it.
    api        = { replicas = 1 }
    webui      = { replicas = 1 }
    llmGateway = { replicas = 1 }
    logd       = { replicas = 1 }
    guardrail = {
      guardrail   = { replicas = 1 }
      dlpScanner  = { replicas = 1 }
      policyGuard = { replicas = 1 }
    }
  }
}

resource "helm_release" "fortiaigate" {
  name             = var.release_name
  namespace        = var.namespace
  create_namespace = true
  chart            = var.chart_dir

  values = compact([
    yamlencode(local.values),
    var.extra_values,
  ])

  # No --wait: on a fresh GPU node Triton/vLLM pulls ~43 GiB and
  # builds its engines for up to 30 min, and llm-gateway stays NOT READY until
  # a licence is uploaded -- which only happens after the install, in the GUI.
  wait    = false
  timeout = var.timeout_seconds
}

output "namespace" {
  value = helm_release.fortiaigate.namespace
}

output "release" {
  value = helm_release.fortiaigate.name
}

output "chart_version" {
  value = helm_release.fortiaigate.metadata.app_version
}
