# =============================================================================
# FortiAIGate on Google Kubernetes Engine -- FortiAIGate only
# =============================================================================
# VPC with private nodes and Cloud NAT -> zonal GKE Standard cluster (faig
# pool: CPU, gpu pool: one card, driver and device plugin managed by GKE) ->
# Filestore (NFS CSI driver) -> Artifact Registry -> HAProxy ingress -> the
# FortiAIGate chart behind a Google Cloud L4 load balancer.
#
# Validated on GKE with 2x n2-standard-16 CPU nodes, Filestore Basic HDD
# through the NFS CSI driver with open directory permissions, and the GPU
# time-shared between Triton and a separate vLLM pod -- the chart's "shared"
# mode needs the NVIDIA container runtime, which GKE lacks.
#
# Zonal on purpose: one GPU node lives in one zone anyway, and the first zonal
# cluster of a billing account has no control-plane fee.

provider "google" {
  project = var.project_id
  region  = var.region
}

module "release" {
  source = "../modules/release"
}

module "sizing" {
  source = "../modules/sizing"
  cloud  = "gcp"
  size   = var.size
}

locals {
  labels = merge(var.labels, {
    "fortiaigate-managed" = "true"
    "fortiaigate-cluster" = var.name
  })

  build_tag       = var.build_tag != "" ? var.build_tag : module.release.build_tag
  create_registry = var.image_registry == ""
  registry = local.create_registry ? (
    "${var.region}-docker.pkg.dev/${var.project_id}/${google_artifact_registry_repository.faig[0].repository_id}"
  ) : var.image_registry
}

resource "google_project_service" "apis" {
  for_each = toset([
    "compute.googleapis.com",
    "container.googleapis.com",
    "artifactregistry.googleapis.com",
    "file.googleapis.com",
  ])
  service            = each.key
  disable_on_destroy = false
}

# -- The zone must offer the GPU machine type -----------------------------------
# Read at plan, before anything is created: the Compute Engine API must already
# be enabled in the project (README, Step 4).
data "google_compute_machine_types" "gpu" {
  zone   = var.zone
  filter = "name = \"${module.sizing.gpu_instance_type}\""
}

locals {
  gpu_machine   = try(data.google_compute_machine_types.gpu.machine_types[0], null)
  gpu_cards     = try(sum([for a in local.gpu_machine.accelerators : a.guest_accelerator_count]), 0)
  gpu_memory_gb = try(floor(local.gpu_machine.memory_mb / 1024), 0)
}

resource "terraform_data" "gpu_offered" {
  lifecycle {
    precondition {
      condition     = local.gpu_machine != null
      error_message = "${module.sizing.gpu_instance_type} is not offered in ${var.zone}. Pick another zone or machine type."
    }
    precondition {
      condition     = local.gpu_machine == null || local.gpu_cards == 1
      error_message = "${module.sizing.gpu_instance_type} has ${local.gpu_cards} GPUs; the GPU node must have exactly one. Pick a smaller type of the family, e.g. ${module.sizing.default_gpu_instance_type}."
    }
    precondition {
      condition     = local.gpu_machine == null || local.gpu_memory_gb >= module.sizing.min_gpu_node_memory_gb
      error_message = "${module.sizing.gpu_instance_type} has ${local.gpu_memory_gb} GiB of memory; the GPU node needs ${module.sizing.min_gpu_node_memory_gb} GiB at least. Pick a larger type of the family."
    }
  }
}

# -- Network -------------------------------------------------------------------------
resource "google_compute_network" "faig" {
  name                    = var.name
  auto_create_subnetworks = false
  depends_on              = [google_project_service.apis]
}

resource "google_compute_subnetwork" "faig" {
  name                     = var.name
  region                   = var.region
  network                  = google_compute_network.faig.id
  ip_cidr_range            = var.subnet_cidr
  private_ip_google_access = true

  secondary_ip_range {
    range_name    = "pods"
    ip_cidr_range = var.pods_cidr
  }
  secondary_ip_range {
    range_name    = "services"
    ip_cidr_range = var.services_cidr
  }
}

# Private nodes still pull FortiGuard updates, chart repos and LLM APIs.
resource "google_compute_router" "faig" {
  name    = var.name
  region  = var.region
  network = google_compute_network.faig.id
}

resource "google_compute_router_nat" "faig" {
  name                               = var.name
  router                             = google_compute_router.faig.name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"
}

# -- Node identity ----------------------------------------------------------------
resource "google_service_account" "nodes" {
  account_id   = "${substr(var.name, 0, 21)}-nodes"
  display_name = "FortiAIGate GKE nodes (${var.name})"
}

resource "google_project_iam_member" "nodes" {
  for_each = toset([
    "roles/container.defaultNodeServiceAccount",
    "roles/artifactregistry.reader",
  ])
  project = var.project_id
  role    = each.key
  member  = "serviceAccount:${google_service_account.nodes.email}"
}

# -- GKE ---------------------------------------------------------------------------
resource "google_container_cluster" "faig" {
  name                = var.name
  location            = var.zone
  network             = google_compute_network.faig.id
  subnetwork          = google_compute_subnetwork.faig.id
  deletion_protection = false
  resource_labels     = local.labels

  remove_default_node_pool = true
  initial_node_count       = 1

  release_channel {
    channel = var.release_channel
  }

  networking_mode = "VPC_NATIVE"
  ip_allocation_policy {
    cluster_secondary_range_name  = "pods"
    services_secondary_range_name = "services"
  }

  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = false
  }

  dynamic "master_authorized_networks_config" {
    for_each = length(var.api_allowed_cidrs) > 0 ? [1] : []
    content {
      dynamic "cidr_blocks" {
        for_each = var.api_allowed_cidrs
        content {
          cidr_block = cidr_blocks.value
        }
      }
    }
  }

  addons_config {
    gce_persistent_disk_csi_driver_config {
      enabled = true
    }
    # The shared volume uses one Filestore instance through the NFS CSI
    # driver (below), not GKE's Filestore driver: that one creates an
    # instance per volume and cannot open the directories to the non-root
    # FortiAIGate pods.
    gcp_filestore_csi_driver_config {
      enabled = false
    }
  }

  depends_on = [google_project_service.apis, google_compute_router_nat.faig]
}

resource "google_container_node_pool" "faig" {
  name       = "faig"
  cluster    = google_container_cluster.faig.id
  node_count = module.sizing.cpu_node_count

  node_config {
    machine_type    = module.sizing.cpu_instance_type
    disk_type       = "pd-balanced"
    disk_size_gb    = 100
    service_account = google_service_account.nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]
    labels          = { workload = "faig" }
    resource_labels = local.labels
  }
}

resource "google_container_node_pool" "gpu" {
  name       = "gpu"
  cluster    = google_container_cluster.faig.id
  node_count = 1

  node_config {
    machine_type    = module.sizing.gpu_instance_type
    disk_type       = module.sizing.gpu_disk_type
    disk_size_gb    = module.sizing.gpu_disk_size_gb
    service_account = google_service_account.nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]
    labels          = { role = "gpu" }
    resource_labels = local.labels

    # GKE installs the driver and runs the device plugin itself, and taints
    # the node nvidia.com/gpu=present:NoSchedule; pods that request a GPU get
    # the matching toleration automatically.
    guest_accelerator {
      type  = module.sizing.gpu_accelerator
      count = 1
      gpu_driver_installation_config {
        gpu_driver_version = "LATEST"
      }
      # Triton and vLLM each request a GPU. Time-sharing advertises the
      # one card as nvidia.com/gpu: 2 (one licence still covers it).
      dynamic "gpu_sharing_config" {
        for_each = module.release.gpu_engines > 1 ? [1] : []
        content {
          gpu_sharing_strategy       = "TIME_SHARING"
          max_shared_clients_per_gpu = module.release.gpu_engines
        }
      }
    }
  }

  # Upgrade in place: a surge node would need a second GPU (and its quota).
  upgrade_settings {
    max_surge       = 0
    max_unavailable = 1
  }

  depends_on = [terraform_data.gpu_offered]
}

# -- Registry -------------------------------------------------------------------------
resource "google_artifact_registry_repository" "faig" {
  count         = local.create_registry ? 1 : 0
  location      = var.region
  repository_id = "${var.name}-images"
  format        = "DOCKER"
  labels        = local.labels
  depends_on    = [google_project_service.apis]
}

resource "terraform_data" "push_images" {
  count = local.create_registry && var.image_tar_dir != "" ? 1 : 0

  triggers_replace = [local.build_tag, var.image_tar_dir]

  provisioner "local-exec" {
    command = "${path.module}/../scripts/push-images.sh gcp '${var.image_tar_dir}' '${local.build_tag}' '${local.registry}'"
  }
}

# -- Kubernetes access --------------------------------------------------------------
data "google_client_config" "current" {}

locals {
  kube_host = "https://${google_container_cluster.faig.endpoint}"
  kube_ca   = base64decode(google_container_cluster.faig.master_auth[0].cluster_ca_certificate)
}

provider "kubernetes" {
  host                   = local.kube_host
  token                  = data.google_client_config.current.access_token
  cluster_ca_certificate = local.kube_ca
}

provider "helm" {
  kubernetes = {
    host                   = local.kube_host
    token                  = data.google_client_config.current.access_token
    cluster_ca_certificate = local.kube_ca
  }
}

# -- Shared volume: Filestore through the NFS CSI driver -------------------------------
# One Basic HDD instance (1 TiB is the minimum) per deployment; each volume
# claim gets its own directory on it, opened to the pods' non-root users.
resource "google_filestore_instance" "faig" {
  name     = "${var.name}-faig"
  location = var.zone
  tier     = "BASIC_HDD"
  labels   = local.labels

  file_shares {
    name        = "faig"
    capacity_gb = 1024
  }

  networks {
    network = google_compute_network.faig.name
    modes   = ["MODE_IPV4"]
  }

  depends_on = [google_project_service.apis]
}

resource "helm_release" "nfs_csi" {
  name       = "csi-driver-nfs"
  namespace  = "kube-system"
  repository = "https://raw.githubusercontent.com/kubernetes-csi/csi-driver-nfs/master/charts"
  chart      = "csi-driver-nfs"
  version    = var.nfs_csi_chart_version
  wait       = true
  timeout    = 300

  depends_on = [google_container_node_pool.faig]
}

resource "kubernetes_storage_class_v1" "filestore_faig" {
  metadata {
    name = "filestore-sc-faig"
  }
  storage_provisioner = "nfs.csi.k8s.io"
  reclaim_policy      = "Delete"
  volume_binding_mode = "Immediate"
  parameters = {
    server           = google_filestore_instance.faig.networks[0].ip_addresses[0]
    share            = "/faig"
    subDir           = "$${pvc.metadata.namespace}-$${pvc.metadata.name}-$${pv.metadata.name}"
    mountPermissions = "0777"
  }
  # Basic tiers speak NFSv3 only; nolock keeps file locks local to the node.
  mount_options = ["nfsvers=3", "nolock", "hard"]

  depends_on = [helm_release.nfs_csi]
}

# -- Ingress ------------------------------------------------------------------------
# On destroy, after the FortiAIGate release is gone: delete its volume claims
# and wait for the disk drivers to delete the disks, while the cluster still
# runs. Otherwise PostgreSQL's and Redis's Persistent Disks stay.
resource "terraform_data" "volume_cleanup" {
  input = {
    cluster = google_container_cluster.faig.name
    zone    = var.zone
    project = var.project_id
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    environment = {
      CLUSTER = self.output.cluster
      ZONE    = self.output.zone
      PROJECT = self.output.project
    }
    command = <<-EOT
      export KUBECONFIG=$(mktemp)
      gcloud container clusters get-credentials "$CLUSTER" --zone "$ZONE" --project "$PROJECT" >/dev/null 2>&1 \
        || { echo "WARNING: no kubeconfig for $CLUSTER: check for leftover Persistent Disks." >&2; exit 0; }
      ../scripts/release-volumes.sh fortiaigate   # run from the stack's folder
    EOT
  }

  depends_on = [google_container_node_pool.faig, google_container_node_pool.gpu, helm_release.nfs_csi]
}

# -- HTTPS on a reserved IP ----------------------------------------------------------
# GCP gives load balancers no host name. The reserved IP is known before the
# load balancer exists, so the certificate can be made for it.
resource "google_compute_address" "ingress" {
  name         = "${var.name}-ingress"
  region       = var.region
  address_type = "EXTERNAL"
  labels       = local.labels

  depends_on = [google_project_service.apis]
}

module "tls" {
  source       = "../modules/tls-cert"
  common_name  = google_compute_address.ingress.address
  ip_addresses = [google_compute_address.ingress.address]
}

module "ingress" {
  source = "../modules/haproxy-ingress"

  load_balancer_ip    = google_compute_address.ingress.address
  tls_certificate_pem = module.tls.cert_pem
  tls_private_key_pem = module.tls.private_key_pem

  depends_on = [google_container_node_pool.faig]
}

# -- FortiAIGate ---------------------------------------------------------------------
module "fortiaigate" {
  source = "../modules/fortiaigate"

  chart_dir      = var.chart_dir
  image_registry = local.registry
  build_tag      = local.build_tag
  gpu_profile    = module.sizing.gpu_profile

  ingress_class = module.ingress.ingress_class
  ingress_annotations = merge(module.ingress.ingress_annotations_base, {
    "haproxy.org/allow-list" = join(",", var.ingress_allowed_cidrs)
  })

  # On GKE vLLM runs in its own pod on the time-shared card, with the
  # memory share the chart uses beside Triton.
  vllm_gpu_attach             = "dedicated"
  vllm_gpu_memory_utilization = "0.80"

  rwo_storage_class = "standard-rwo"
  rwx_storage_class = kubernetes_storage_class_v1.filestore_faig.metadata[0].name

  depends_on = [
    module.ingress,
    terraform_data.volume_cleanup,
    google_container_node_pool.gpu,
    google_project_iam_member.nodes,
    terraform_data.push_images,
  ]
}
