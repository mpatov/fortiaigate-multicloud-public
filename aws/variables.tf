variable "name" {
  description = "Deployment name: EKS cluster, VPC and every tag use it"
  type        = string
  default     = "fortiaigate"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,30}$", var.name))
    error_message = "name: lowercase letters, digits and '-', 2-31 characters, starting with a letter."
  }
}

variable "region" {
  description = "AWS region. It must offer the GPU instance type (checked at plan)."
  type        = string
  default     = "eu-west-2"
}

variable "size" {
  description = "GPU instance type, one GPU: g7e.* (RTX PRO 6000 Blackwell), p5.4xlarge (H100) or g6.* (L4, not supported, demo). The plan checks the GPU count, memory and the region."
  type        = string
  default     = "g7e.2xlarge"
}

variable "kubernetes_version" {
  type    = string
  default = "1.35"
}

variable "vpc_cidr" {
  type    = string
  default = "10.42.0.0/16"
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
  description = "Existing registry that already holds the images (e.g. <acct>.dkr.ecr.eu-west-2.amazonaws.com). Empty = create ECR repositories in this account and region."
  type        = string
  default     = ""
}

variable "image_tar_dir" {
  description = "Directory with the FAIG_*.tar image archives. Set it to push them into the new ECR repositories during apply (skopeo); leave empty if they are pushed already."
  type        = string
  default     = ""
}

variable "ingress_allowed_cidrs" {
  description = "Source ranges allowed to reach the FortiAIGate GUI and API through the ALB"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "api_allowed_cidrs" {
  description = "Source ranges allowed to reach the EKS API endpoint"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "tags" {
  type    = map(string)
  default = {}
}
