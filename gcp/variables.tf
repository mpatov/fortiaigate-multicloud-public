variable "project_id" {
  description = "GCP project to deploy into"
  type        = string
}

variable "name" {
  description = "Deployment name: GKE cluster, network and labels use it"
  type        = string
  default     = "fortiaigate"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,30}$", var.name))
    error_message = "name: lowercase letters, digits and '-', 2-31 characters, starting with a letter."
  }
}

variable "region" {
  type    = string
  default = "europe-west4"
}

variable "zone" {
  description = "Zone of the (zonal) cluster. It must offer the GPU machine type -- checked at plan -- and you need GPU quota for it in the region."
  type        = string
  default     = "europe-west4-a"
}

variable "size" {
  description = "GPU machine type, one GPU: g4-standard-48 (RTX PRO 6000 Blackwell), a3-highgpu-1g (H100) or g2-standard-* (L4, not supported, demo). The plan checks the GPU count, memory and the zone."
  type        = string
  default     = "g4-standard-48"
}

variable "release_channel" {
  type    = string
  default = "REGULAR"
}

variable "subnet_cidr" {
  type    = string
  default = "10.42.0.0/20"
}

variable "pods_cidr" {
  type    = string
  default = "10.44.0.0/14"
}

variable "services_cidr" {
  type    = string
  default = "10.48.0.0/20"
}

variable "nfs_csi_chart_version" {
  description = "csi-driver-nfs chart version for the Filestore volume; null = latest"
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
  description = "Existing registry prefix that already holds the images (<region>-docker.pkg.dev/<project>/<repo>). Empty = create an Artifact Registry repository. An existing one must grant the node service account roles/artifactregistry.reader."
  type        = string
  default     = ""
}

variable "image_tar_dir" {
  description = "Directory with the FAIG_*.tar image archives. Set it to push them into the new repository during apply (skopeo); leave empty if they are pushed already."
  type        = string
  default     = ""
}

variable "ingress_allowed_cidrs" {
  description = "Source ranges allowed to reach the FortiAIGate GUI and API"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "api_allowed_cidrs" {
  description = "Source ranges allowed to reach the GKE API endpoint; empty = unrestricted"
  type        = list(string)
  default     = []
}

variable "labels" {
  type    = map(string)
  default = {}
}
