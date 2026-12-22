# =============================================================================
# FortiAIGate on Azure Kubernetes Service -- FortiAIGate only
# =============================================================================
# Resource group -> AKS (faig pool: CPU, gpu pool: one card) -> ACR with
# AcrPull for the kubelet -> NVIDIA device plugin (time-sliced card), Azure
# Files NFS, HAProxy ingress -> the FortiAIGate chart behind an Azure Standard
# Load Balancer.

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

# Only reads: the VM size list of the location, for the check below.
provider "azapi" {
  subscription_id = var.subscription_id
}

module "release" {
  source = "../modules/release"
}

module "sizing" {
  source = "../modules/sizing"
  cloud  = "azure"
  size   = var.size
}

locals {
  tags = merge(var.tags, {
    "fortiaigate-managed" = "true"
    "fortiaigate-cluster" = var.name
  })

  build_tag       = var.build_tag != "" ? var.build_tag : module.release.build_tag
  create_registry = var.image_registry == ""
  registry        = local.create_registry ? azurerm_container_registry.faig[0].login_server : var.image_registry
}

# -- GPU size and quota, checked before anything is created --------------------
# Read at plan. Without these checks a missing size or quota only shows when the
# GPU node pool is created, after the cluster. Azure quotas start at 0.
data "azapi_resource_list" "skus" {
  type      = "Microsoft.Compute/skus@2021-07-01"
  parent_id = "/subscriptions/${var.subscription_id}"
  query_parameters = {
    "$filter" = ["location eq '${var.location}'"]
  }
  response_export_values = {
    skus = "value[?resourceType=='virtualMachines' && (name=='${module.sizing.gpu_instance_type}' || name=='${module.sizing.cpu_instance_type}')].{name: name, family: family, capabilities: capabilities, restrictions: restrictions[?type=='Location'].reasonCode}"
  }
}

# vCPU quotas of the location: one entry per VM family, and "cores" for the
# Total Regional vCPUs.
data "azapi_resource_list" "usages" {
  type      = "Microsoft.Compute/locations/usages@2024-07-01"
  parent_id = "/subscriptions/${var.subscription_id}/providers/Microsoft.Compute/locations/${var.location}"
  response_export_values = {
    usages = "value[].{name: name.value, limit: limit, used: currentValue}"
  }
}

# An existing deployment already counts in the usage: its quota is not checked
# again on an update.
data "azapi_resource_list" "clusters" {
  type      = "Microsoft.ContainerService/managedClusters@2024-09-01"
  parent_id = "/subscriptions/${var.subscription_id}"
  response_export_values = {
    names = "value[].name"
  }
}

locals {
  sku_list = try(data.azapi_resource_list.skus.output.skus, [])
  gpu_sku  = try([for k in local.sku_list : k if k.name == module.sizing.gpu_instance_type][0], null)
  cpu_sku  = try([for k in local.sku_list : k if k.name == module.sizing.cpu_instance_type][0], null)
  gpu_caps = { for c in try(local.gpu_sku.capabilities, []) : c.name => c.value }
  cpu_caps = { for c in try(local.cpu_sku.capabilities, []) : c.name => c.value }

  gpu_restricted = try(length(local.gpu_sku.restrictions) > 0, false)
  gpu_cards      = tonumber(lookup(local.gpu_caps, "GPUs", "0"))
  gpu_memory_gb  = floor(tonumber(lookup(local.gpu_caps, "MemoryGB", "0")))

  # Quota: family name => free vCPUs (names compared in lower case; Azure is
  # not consistent about their case).
  quota_free = { for u in try(data.azapi_resource_list.usages.output.usages, []) : lower(u.name) => u.limit - u.used }
  existing   = contains(try(data.azapi_resource_list.clusters.output.names, []), var.name)
  gpu_vcpus  = tonumber(lookup(local.gpu_caps, "vCPUs", "0"))
  cpu_vcpus  = tonumber(lookup(local.cpu_caps, "vCPUs", "0")) * module.sizing.cpu_node_count
  gpu_family = lower(try(local.gpu_sku.family, ""))
  cpu_family = lower(try(local.cpu_sku.family, ""))
  # null = the quota is not reported: not checked.
  gpu_family_free = lookup(local.quota_free, local.gpu_family, null)
  cpu_family_free = lookup(local.quota_free, local.cpu_family, null)
  regional_free   = lookup(local.quota_free, "cores", null)
}

resource "terraform_data" "gpu_offered" {
  lifecycle {
    precondition {
      condition     = local.gpu_sku != null && !local.gpu_restricted
      error_message = "${module.sizing.gpu_instance_type} is not offered in ${var.location}${local.gpu_restricted ? " to this subscription" : ""}. Pick another location or VM size."
    }
    precondition {
      condition     = local.gpu_sku == null || local.gpu_cards == 1
      error_message = "${module.sizing.gpu_instance_type} has ${local.gpu_cards} GPUs; the GPU node must have exactly one. Pick ${module.sizing.default_gpu_instance_type}."
    }
    precondition {
      condition     = local.gpu_sku == null || local.gpu_memory_gb >= module.sizing.min_gpu_node_memory_gb
      error_message = "${module.sizing.gpu_instance_type} has ${local.gpu_memory_gb} GiB of memory; the GPU node needs ${module.sizing.min_gpu_node_memory_gb} GiB at least."
    }
  }
}

resource "terraform_data" "quota" {
  lifecycle {
    precondition {
      condition     = local.existing || local.gpu_family_free == null || local.gpu_family_free >= local.gpu_vcpus
      error_message = "Not enough GPU quota in ${var.location}: family ${try(local.gpu_sku.family, "?")} has ${coalesce(local.gpu_family_free, 0)} vCPUs free, ${module.sizing.gpu_instance_type} needs ${local.gpu_vcpus}. Request more: Azure portal > Quotas > Compute."
    }
    precondition {
      condition     = local.existing || local.cpu_family_free == null || local.cpu_family_free >= local.cpu_vcpus
      error_message = "Not enough quota in ${var.location}: family ${try(local.cpu_sku.family, "?")} has ${coalesce(local.cpu_family_free, 0)} vCPUs free, the ${module.sizing.cpu_node_count} CPU nodes need ${local.cpu_vcpus}. Request more: Azure portal > Quotas > Compute."
    }
    precondition {
      condition     = local.existing || local.regional_free == null || local.regional_free >= local.gpu_vcpus + local.cpu_vcpus
      error_message = "Not enough Total Regional vCPUs quota in ${var.location}: ${coalesce(local.regional_free, 0)} free, the deployment needs ${local.gpu_vcpus + local.cpu_vcpus}. Request more: Azure portal > Quotas > Compute."
    }
  }
}

resource "azurerm_resource_group" "faig" {
  name     = "rg-${var.name}"
  location = var.location
  tags     = local.tags
}

# -- AKS ------------------------------------------------------------------------
resource "azurerm_kubernetes_cluster" "faig" {
  name                = var.name
  location            = azurerm_resource_group.faig.location
  resource_group_name = azurerm_resource_group.faig.name
  dns_prefix          = var.name
  kubernetes_version  = var.kubernetes_version
  tags                = local.tags

  # The faig CPU pool doubles as the system pool: two nodes are enough for
  # FortiAIGate (~4.75 vCPU requested) plus the AKS system pods.
  default_node_pool {
    name                        = "faig"
    vm_size                     = module.sizing.cpu_instance_type
    node_count                  = module.sizing.cpu_node_count
    os_disk_size_gb             = 128
    node_labels                 = { workload = "faig" }
    temporary_name_for_rotation = "faigtmp"
    upgrade_settings {
      max_surge = "10%"
    }
  }

  identity {
    type = "SystemAssigned"
  }

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    load_balancer_sku   = "standard"
  }

  dynamic "api_server_access_profile" {
    for_each = length(var.api_allowed_cidrs) > 0 ? [1] : []
    content {
      authorized_ip_ranges = var.api_allowed_cidrs
    }
  }
}

resource "azurerm_kubernetes_cluster_node_pool" "gpu" {
  name                  = "gpu"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.faig.id
  vm_size               = module.sizing.gpu_instance_type
  node_count            = 1
  os_disk_size_gb       = module.sizing.gpu_disk_size_gb
  os_disk_type          = module.sizing.gpu_disk_type
  zones                 = length(var.gpu_zones) > 0 ? var.gpu_zones : null
  node_labels           = { role = "gpu" }
  tags                  = local.tags
  # AKS installs the NVIDIA driver; the device plugin comes below.
  gpu_driver = "Install"
  # Upgrade in place: a surge node would need a second GPU (and its quota).
  upgrade_settings {
    max_unavailable = "1"
  }
}

# -- Registry -----------------------------------------------------------------------
resource "random_string" "acr" {
  count   = local.create_registry ? 1 : 0
  length  = 6
  special = false
  upper   = false
}

resource "azurerm_container_registry" "faig" {
  count               = local.create_registry ? 1 : 0
  name                = substr("${replace(var.name, "-", "")}${random_string.acr[0].result}", 0, 50)
  resource_group_name = azurerm_resource_group.faig.name
  location            = azurerm_resource_group.faig.location
  sku                 = "Standard"
  admin_enabled       = false
  tags                = local.tags
}

resource "azurerm_role_assignment" "acr_pull" {
  count                            = local.create_registry || var.image_registry_id != "" ? 1 : 0
  scope                            = local.create_registry ? azurerm_container_registry.faig[0].id : var.image_registry_id
  role_definition_name             = "AcrPull"
  principal_id                     = azurerm_kubernetes_cluster.faig.kubelet_identity[0].object_id
  skip_service_principal_aad_check = true
}

resource "terraform_data" "push_images" {
  count = local.create_registry && var.image_tar_dir != "" ? 1 : 0

  triggers_replace = [local.build_tag, var.image_tar_dir]

  provisioner "local-exec" {
    command = "${path.module}/../scripts/push-images.sh azure '${var.image_tar_dir}' '${local.build_tag}' '${local.registry}'"
  }
}

# -- Kubernetes access ------------------------------------------------------------
locals {
  kube = azurerm_kubernetes_cluster.faig.kube_config[0]
}

provider "kubernetes" {
  host                   = local.kube.host
  client_certificate     = base64decode(local.kube.client_certificate)
  client_key             = base64decode(local.kube.client_key)
  cluster_ca_certificate = base64decode(local.kube.cluster_ca_certificate)
}

provider "helm" {
  kubernetes = {
    host                   = local.kube.host
    client_certificate     = base64decode(local.kube.client_certificate)
    client_key             = base64decode(local.kube.client_key)
    cluster_ca_certificate = base64decode(local.kube.cluster_ca_certificate)
  }
}

# -- Storage ------------------------------------------------------------------------
# PostgreSQL and Redis: the built-in managed-csi-premium class (Premium SSD).
# Shared FortiAIGate volume: an Azure Files premium NFS share, as NFS is on EKS
# (EFS) and GKE (Filestore). The built-in driver creates the storage account in
# the node resource group and admits the cluster's subnet through a
# Microsoft.Storage service endpoint; NFS needs no account key. Premium shares
# start at 100 GiB, hence rwx_storage_size below. The pods run as uid 10001;
# mountPermissions opens the directory to them, as on GKE.
resource "kubernetes_storage_class_v1" "files_faig" {
  metadata {
    name = "azurefile-nfs-faig"
  }
  storage_provisioner    = "file.csi.azure.com"
  reclaim_policy         = "Delete"
  volume_binding_mode    = "Immediate"
  allow_volume_expansion = true
  parameters = {
    protocol         = "nfs"
    skuName          = "Premium_LRS"
    mountPermissions = "0777"
  }
  mount_options = [
    "nconnect=4",
    "noresvport",
    "actimeo=30",
  ]
  depends_on = [azurerm_kubernetes_cluster.faig]
}

# -- Cluster add-ons ---------------------------------------------------------------
# AKS installs the NVIDIA driver; the device plugin comes from here. It
# time-slices the one card into gpu_engines nvidia.com/gpu: Triton and vLLM
# each request one, in pods of their own (vllm_gpu_attach "dedicated" below),
# as on GKE. The chart's "shared" mode needs the NVIDIA runtime to be
# containerd's default, which AKS does not document.
resource "helm_release" "nvidia_device_plugin" {
  name       = "nvidia-device-plugin"
  namespace  = "kube-system"
  repository = "https://nvidia.github.io/k8s-device-plugin"
  chart      = "nvidia-device-plugin"
  version    = "0.20.2"

  values = [yamlencode({
    # The chart's default affinity wants node-feature-discovery labels.
    affinity     = null
    nodeSelector = { role = "gpu" }
    config = {
      default = "time-slicing"
      map = {
        time-slicing = yamlencode({
          version = "v1"
          sharing = {
            timeSlicing = {
              resources = [{ name = "nvidia.com/gpu", replicas = module.release.gpu_engines }]
            }
          }
        })
      }
    }
  })]

  depends_on = [azurerm_kubernetes_cluster_node_pool.gpu]
}

# -- HTTPS on Azure's own name -------------------------------------------------------
# The DNS label on HAProxy's public IP gives <label>.<location>.cloudapp.azure.com;
# labels are unique per region across Azure, hence the random suffix.
resource "random_string" "dns_label" {
  length  = 5
  special = false
  upper   = false
}

locals {
  dns_label = "${var.name}-${random_string.dns_label.result}"
  gui_host  = "${local.dns_label}.${var.location}.cloudapp.azure.com"
}

module "tls" {
  source      = "../modules/tls-cert"
  common_name = local.gui_host
  dns_names   = [local.gui_host]
}

module "ingress" {
  source = "../modules/haproxy-ingress"

  tls_certificate_pem = module.tls.cert_pem
  tls_private_key_pem = module.tls.private_key_pem

  service_annotations = {
    "service.beta.kubernetes.io/azure-dns-label-name" = local.dns_label
    # The Azure LB drops connections idle for 4 minutes by default; HAProxy
    # waits up to 10 minutes for a long answer.
    "service.beta.kubernetes.io/azure-load-balancer-tcp-idle-timeout" = "30"
    # The Azure LB probes HTTP ports with GET / by default; HAProxy's default
    # backend answers 404 there and the LB would mark every node down.
    "service.beta.kubernetes.io/port_80_health-probe_protocol"  = "tcp"
    "service.beta.kubernetes.io/port_443_health-probe_protocol" = "tcp"
  }

  depends_on = [azurerm_kubernetes_cluster.faig]
}

# -- FortiAIGate -------------------------------------------------------------------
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

  rwo_storage_class = "managed-csi-premium"
  rwx_storage_class = kubernetes_storage_class_v1.files_faig.metadata[0].name
  rwx_storage_size  = "100Gi"

  # vLLM in its own pod on the time-sliced card, with the memory share the
  # chart gives it beside Triton (it cannot detect the time-slicing itself).
  vllm_gpu_attach             = "dedicated"
  vllm_gpu_memory_utilization = "0.80"

  depends_on = [
    module.ingress,
    helm_release.nvidia_device_plugin,
    azurerm_role_assignment.acr_pull,
    terraform_data.push_images,
  ]
}
