# =============================================================================
# sizing -- the node shapes FortiAIGate can run on, per cloud
# =============================================================================
# The deploy names the GPU instance type itself (e.g. g7e.2xlarge); this module
# knows the GPU families FortiAIGate supports and derives the rest from the
# family. One rule set for all clouds:
#
#   * GPU: NVIDIA Ada, Hopper and Blackwell only (release notes). Triton (DLP)
#     and the policyGuard vLLM server share the card; a licence covers a card.
#   * Exactly one GPU card per node, and at least min_gpu_node_memory_gb of
#     memory. The module cannot know either from the name: each stack asks the
#     cloud at plan and stops if the type has more than one GPU or too little
#     memory, or is not offered where it was asked for.
#   * gpu_profile: the chart's files/gpu-profiles.yaml key (fortiaigate.gpu.type):
#     rtx-pro-6000, l4 (devOnly). Cards without a profile (H100) run the
#     chart's default tuning: "".
#   * GPU root disk: ~43 GiB of images are pulled onto the GPU node: 300 GiB.
#   * CPU nodes: 2 x 8 vCPU / 32 GiB is validated on EKS. On GKE 2 x
#     n2-standard-16 is validated: GKE reserves more of a node for itself.
#   * NVIDIA L4 is NOT supported by Fortinet: the chart marks its l4 profile
#     devOnly. A cheap demo stopgap, never a default.
#
# The default of each cloud is its smallest supported, validated type.

variable "cloud" {
  description = "aws, azure or gcp"
  type        = string
  validation {
    condition     = contains(["aws", "azure", "gcp"], var.cloud)
    error_message = "cloud must be aws, azure or gcp."
  }
}

variable "size" {
  description = "GPU instance type (AWS instance type, Azure VM size, GCP machine type); empty = the cloud's default"
  type        = string
  default     = ""
  validation {
    condition = var.size == "" || anytrue([
      for f in local.families[var.cloud] : can(regex(f.pattern, var.size))
    ])
    error_message = "Unsupported GPU instance type '${var.size}' for ${var.cloud}. Supported families: ${join("; ", [for f in local.families[var.cloud] : "${f.example} (${f.gpu})"])}."
  }
}

locals {
  defaults = {
    aws   = "g7e.2xlarge"
    azure = "Standard_NC40ads_H100_v5"
    gcp   = "g4-standard-48"
  }

  cpu_types = {
    aws   = "m6i.2xlarge"
    azure = "Standard_D8s_v5"
    gcp   = "n2-standard-16"
  }

  # Families, first match wins. example: a single-GPU type of the family, for
  # messages and the README.
  families = {
    aws = [
      {
        pattern     = "^g7e\\.[0-9]*xlarge$", example = "g7e.2xlarge", gpu = "NVIDIA RTX PRO 6000 Blackwell 96 GB"
        accelerator = "", profile = "rtx-pro-6000", disk = "gp3", supported = true
      },
      {
        pattern     = "^p5\\.[0-9]*xlarge$", example = "p5.4xlarge", gpu = "NVIDIA H100 80 GB, chart default tuning"
        accelerator = "", profile = "", disk = "gp3", supported = true
      },
      {
        pattern     = "^g6\\.[0-9]*xlarge$", example = "g6.4xlarge", gpu = "NVIDIA L4 24 GB, NOT supported by Fortinet, demo only"
        accelerator = "", profile = "l4", disk = "gp3", supported = false
      },
    ]
    azure = [
      # Quota for each family is 0 by default.
      {
        pattern     = "^Standard_NC[0-9]+ads_H100_v5$", example = "Standard_NC40ads_H100_v5", gpu = "NVIDIA H100 NVL 94 GB, chart default tuning"
        accelerator = "", profile = "", disk = "Managed", supported = true
      },
      {
        # Only the NC144 sizes are one whole card. Smaller sizes are a quarter
        # or half of it as a virtual GPU (not tested); larger ones have two.
        pattern     = "^Standard_NC144l?ds_xl_RTXPRO6000BSE_v6$", example = "Standard_NC144lds_xl_RTXPRO6000BSE_v6", gpu = "NVIDIA RTX PRO 6000 Blackwell 96 GB"
        accelerator = "", profile = "rtx-pro-6000", disk = "Managed", supported = true
      },
    ]
    gcp = [
      {
        pattern     = "^g4-standard-[0-9]+$", example = "g4-standard-48", gpu = "NVIDIA RTX PRO 6000 Blackwell 96 GB"
        accelerator = "nvidia-rtx-pro-6000", profile = "rtx-pro-6000", disk = "hyperdisk-balanced", supported = true
      },
      {
        # On-demand capacity is rare (usually Flex-start or a reservation).
        pattern     = "^a3-highgpu-[0-9]+g$", example = "a3-highgpu-1g", gpu = "NVIDIA H100 80 GB, chart default tuning"
        accelerator = "nvidia-h100-80gb", profile = "", disk = "pd-balanced", supported = true
      },
      {
        pattern     = "^g2-standard-[0-9]+$", example = "g2-standard-16", gpu = "NVIDIA L4 24 GB, NOT supported by Fortinet, demo only"
        accelerator = "nvidia-l4", profile = "l4", disk = "pd-balanced", supported = false
      },
    ]
  }

  gpu_type = var.size != "" ? var.size : local.defaults[var.cloud]
  # The validation above guarantees a match; the fallback keeps the outputs
  # well-formed while Terraform reports the validation error.
  family = try([for f in local.families[var.cloud] : f if can(regex(f.pattern, local.gpu_type))][0], local.families[var.cloud][0])
}

output "families" {
  description = "The supported GPU families of the cloud: example type => GPU"
  value       = { for f in local.families[var.cloud] : f.example => f.gpu }
}

output "default_gpu_instance_type" {
  value = local.defaults[var.cloud]
}

output "cpu_instance_type" {
  value = local.cpu_types[var.cloud]
}

output "cpu_node_count" {
  description = "faig CPU nodes; 2 is the validated count"
  value       = 2
}

output "gpu_instance_type" {
  value = local.gpu_type
}

output "gpu_accelerator" {
  description = "GCP accelerator type of the GPU node pool (empty elsewhere)"
  value       = local.family.accelerator
}

output "gpu_profile" {
  description = "fortiaigate.gpu.type for the chart; empty = default tuning"
  value       = local.family.profile
}

output "gpu_disk_type" {
  value = local.family.disk
}

output "gpu_disk_size_gb" {
  value = 300
}

output "min_gpu_node_memory_gb" {
  description = "Memory the GPU node needs for Triton, vLLM and the system pods (48 GiB is known to work, 32 GiB is not)"
  value       = 48
}

output "supported" {
  description = "false for the families Fortinet does not support"
  value       = local.family.supported
}

output "description" {
  value = "${local.gpu_type}: 1x ${local.family.gpu}"
}
