variable "subscription_id" {
  description = "Azure subscription to deploy into"
  type        = string
}

variable "name" {
  description = "Deployment name: resource group, AKS cluster and tags use it"
  type        = string
  default     = "fortiaigate"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,30}$", var.name))
    error_message = "name: lowercase letters, digits and '-', 2-31 characters, starting with a letter."
  }
}

variable "location" {
  description = "Azure region. It must offer the GPU VM size (checked at plan) and you need quota for its family (NCadsH100v5: 40 vCPUs for Standard_NC40ads_H100_v5) -- default quota is 0."
  type        = string
  default     = "westeurope"
}

variable "size" {
  description = "GPU VM size, one GPU: Standard_NC40ads_H100_v5 (H100 NVL). The plan checks the GPU count, memory and the location."
  type        = string
  default     = "Standard_NC40ads_H100_v5"
}

variable "gpu_zones" {
  description = "Availability zones for the GPU node pool; empty = let Azure place it"
  type        = list(string)
  default     = []
}

variable "kubernetes_version" {
  description = "AKS version; null = the region's default"
  type        = string
  default     = null
}

variable "chart_dir" {
  description = "Path to the extracted FortiAIGate chart (Chart.yaml inside)"
  type        = string
}

variable "build_tag" {
  description = "Image tag; empty = the build of modules/release (V8.0.2-build0055)"
  type        = string
  default     = ""
}

variable "image_registry" {
  description = "Existing registry that already holds the images (<name>.azurecr.io). Empty = create an Azure Container Registry. An existing ACR must grant AcrPull to the cluster's kubelet identity."
  type        = string
  default     = ""
}

variable "image_registry_id" {
  description = "Resource ID of the existing ACR in image_registry (/subscriptions/.../registries/<name>). Set it to grant AcrPull to the new cluster's kubelet identity; leave empty if you grant it yourself or let Terraform create the ACR."
  type        = string
  default     = ""
}

variable "image_tar_dir" {
  description = "Directory with the FAIG_*.tar image archives. Set it to push them into the new ACR during apply (skopeo); leave empty if they are pushed already."
  type        = string
  default     = ""
}

variable "ingress_allowed_cidrs" {
  description = "Source ranges allowed to reach the FortiAIGate GUI and API"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "api_allowed_cidrs" {
  description = "Source ranges allowed to reach the AKS API server; empty = unrestricted"
  type        = list(string)
  default     = []
}

variable "tags" {
  type    = map(string)
  default = {}
}
