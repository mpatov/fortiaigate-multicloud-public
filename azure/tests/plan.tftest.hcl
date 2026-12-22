# terraform test -- a full plan of the stack with mock providers: no Azure
# account, no cluster. Checks the size, the release, the plan-time checks (GPU
# size offered to the subscription, one card, enough memory, vCPU quota), the
# NFS share, the time-sliced card and the FortiAIGate values.
#
# The three azapi lookups share one mocked answer: the VM sizes (skus), the
# quotas of the location (usages) and the clusters of the subscription (names).

mock_provider "azurerm" {}
mock_provider "azapi" {
  mock_data "azapi_resource_list" {
    defaults = {
      output = {
        skus = [
          {
            name         = "Standard_NC40ads_H100_v5"
            family       = "standardNCadsH100v5Family"
            capabilities = [{ name = "GPUs", value = "1" }, { name = "MemoryGB", value = "320" }, { name = "vCPUs", value = "40" }]
            restrictions = []
          },
          {
            name         = "Standard_D8s_v5"
            family       = "standardDSv5Family"
            capabilities = [{ name = "MemoryGB", value = "32" }, { name = "vCPUs", value = "8" }]
            restrictions = []
          },
        ]
        # Upper case on purpose: Azure's usage names do not always match the
        # case of the SKU family.
        usages = [
          { name = "standardNCADSH100v5Family", limit = 40, used = 0 },
          { name = "standardDSv5Family", limit = 100, used = 0 },
          { name = "cores", limit = 100, used = 0 },
        ]
        names = []
      }
    }
  }
}
mock_provider "helm" {}
mock_provider "kubernetes" {}

variables {
  subscription_id = "00000000-0000-0000-0000-000000000000"
  chart_dir       = "../modules/fortiaigate/tests/fixtures/chart"
  image_registry  = "example.azurecr.io"
}

run "plan_default" {
  command = plan
  assert {
    condition     = output.release.version == "8.0.2" && output.release.build_tag == "V8.0.2-build0055"
    error_message = "8.0.2 GA build"
  }
  assert {
    condition     = output.size.gpu_node == "1x Standard_NC40ads_H100_v5" && output.size.supported
    error_message = "The Azure default must be the H100 NVL size"
  }
  assert {
    condition     = azurerm_kubernetes_cluster_node_pool.gpu.vm_size == "Standard_NC40ads_H100_v5" && azurerm_kubernetes_cluster_node_pool.gpu.node_count == 1
    error_message = "One GPU node"
  }
  assert {
    condition = (kubernetes_storage_class_v1.files_faig.parameters.protocol == "nfs"
    && kubernetes_storage_class_v1.files_faig.parameters.skuName == "Premium_LRS")
    error_message = "The shared volume must be an Azure Files premium NFS share"
  }
  assert {
    condition = (helm_release.nvidia_device_plugin.version == "0.20.2"
      && yamldecode(helm_release.nvidia_device_plugin.values[0]).config.default == "time-slicing"
    && yamldecode(yamldecode(helm_release.nvidia_device_plugin.values[0]).config.map["time-slicing"]).sharing.timeSlicing.resources[0].replicas == 2)
    error_message = "The device plugin must time-slice the card into 2 GPUs (Triton and vLLM)"
  }
  assert {
    condition     = module.ingress.ingress_class == "haproxy"
    error_message = "HAProxy ingress"
  }
}

# The full-card RTX PRO 6000 passes the checks (its profile: modules/sizing).
run "rtx_pro_6000" {
  command = plan
  variables {
    size = "Standard_NC144lds_xl_RTXPRO6000BSE_v6"
  }
  plan_options {
    target = [terraform_data.gpu_offered, terraform_data.quota]
  }
  override_data {
    target = data.azapi_resource_list.skus
    values = {
      output = {
        skus = [{
          name         = "Standard_NC144lds_xl_RTXPRO6000BSE_v6"
          family       = "standardNCLDSRTXPRO6000BSEv6XLFamily"
          capabilities = [{ name = "GPUs", value = "1" }, { name = "MemoryGB", value = "264" }, { name = "vCPUs", value = "144" }]
          restrictions = []
        }]
      }
    }
  }
  override_data {
    target = data.azapi_resource_list.usages
    values = {
      output = {
        usages = [
          { name = "standardNCLDSRTXPRO6000BSEv6XLFamily", limit = 144, used = 0 },
          { name = "cores", limit = 200, used = 0 },
        ]
      }
    }
  }
}

run "gpu_not_offered" {
  command = plan
  plan_options {
    target = [terraform_data.gpu_offered]
  }
  override_data {
    target = data.azapi_resource_list.skus
    values = { output = { skus = [] } }
  }
  expect_failures = [terraform_data.gpu_offered]
}

run "gpu_restricted_for_subscription" {
  command = plan
  plan_options {
    target = [terraform_data.gpu_offered]
  }
  override_data {
    target = data.azapi_resource_list.skus
    values = {
      output = {
        skus = [{
          name         = "Standard_NC40ads_H100_v5"
          family       = "standardNCadsH100v5Family"
          capabilities = [{ name = "GPUs", value = "1" }, { name = "MemoryGB", value = "320" }, { name = "vCPUs", value = "40" }]
          restrictions = ["NotAvailableForSubscription"]
        }]
      }
    }
  }
  expect_failures = [terraform_data.gpu_offered]
}

run "no_gpu_quota" {
  command = plan
  plan_options {
    target = [terraform_data.quota]
  }
  override_data {
    target = data.azapi_resource_list.usages
    values = {
      output = {
        usages = [
          { name = "standardNCadsH100v5Family", limit = 0, used = 0 },
          { name = "standardDSv5Family", limit = 100, used = 0 },
          { name = "cores", limit = 100, used = 0 },
        ]
      }
    }
  }
  expect_failures = [terraform_data.quota]
}

run "regional_quota_short" {
  command = plan
  plan_options {
    target = [terraform_data.quota]
  }
  override_data {
    target = data.azapi_resource_list.usages
    values = {
      output = {
        usages = [
          { name = "standardNCadsH100v5Family", limit = 40, used = 0 },
          { name = "standardDSv5Family", limit = 100, used = 0 },
          { name = "cores", limit = 50, used = 0 },
        ]
      }
    }
  }
  expect_failures = [terraform_data.quota]
}

# An update: the deployment's own nodes use the quota, so it is not checked.
run "existing_deployment_skips_quota" {
  command = plan
  variables {
    name = "faig-azure"
  }
  plan_options {
    target = [terraform_data.quota]
  }
  override_data {
    target = data.azapi_resource_list.usages
    values = {
      output = {
        usages = [
          { name = "standardNCadsH100v5Family", limit = 40, used = 40 },
          { name = "standardDSv5Family", limit = 16, used = 16 },
          { name = "cores", limit = 56, used = 56 },
        ]
      }
    }
  }
  override_data {
    target = data.azapi_resource_list.clusters
    values = { output = { names = ["faig-azure"] } }
  }
}
