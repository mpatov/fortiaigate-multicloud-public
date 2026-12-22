# terraform test -- the Helm values, offline (mock provider).

mock_provider "helm" {}

variables {
  chart_dir         = "tests/fixtures/chart"
  image_registry    = "registry.example/faig"
  ingress_class     = "haproxy"
  rwo_storage_class = "rwo"
  rwx_storage_class = "rwx"
  gpu_profile       = "rtx-pro-6000"
}

run "shared_default" {
  command = plan
  assert {
    condition     = yamldecode(helm_release.fortiaigate.values[0]).vllm.gpuAttach == "shared"
    error_message = "The default must be gpuAttach shared"
  }
  assert {
    condition     = yamldecode(helm_release.fortiaigate.values[0]).fortiaigate.gpu == { enabled = true, type = "rtx-pro-6000" }
    error_message = "The GPU profile must be set"
  }
  assert {
    condition     = yamldecode(helm_release.fortiaigate.values[0]).fortiaigate.image.tag == "V8.0.2-build0055"
    error_message = "The image tag must default to the build of modules/release"
  }
  assert {
    condition     = !contains(keys(yamldecode(helm_release.fortiaigate.values[0])), "global")
    error_message = "Licences must not be installed with the chart"
  }
  assert {
    condition     = yamldecode(helm_release.fortiaigate.values[0]).storage == { storageClass = "rwx" }
    error_message = "The shared volume keeps the chart's size unless one is given"
  }
}

run "dedicated_aks_nfs_size" {
  command = plan
  variables {
    vllm_gpu_attach             = "dedicated"
    vllm_gpu_memory_utilization = "0.80"
    rwx_storage_size            = "100Gi"
  }
  assert {
    condition     = yamldecode(helm_release.fortiaigate.values[0]).storage == { storageClass = "rwx", size = "100Gi" }
    error_message = "Azure Files premium NFS needs a 100Gi share"
  }
}

run "dedicated_gke" {
  command = plan
  variables {
    vllm_gpu_attach             = "dedicated"
    vllm_gpu_memory_utilization = "0.80"
  }
  assert {
    condition     = yamldecode(helm_release.fortiaigate.values[0]).vllm == { gpuAttach = "dedicated", gpuMemoryUtilization = "0.80" }
    error_message = "GKE must run vLLM dedicated at 0.80"
  }
}

run "no_profile" {
  command = plan
  variables {
    gpu_profile = ""
    build_tag   = "custom-tag"
  }
  assert {
    condition     = yamldecode(helm_release.fortiaigate.values[0]).fortiaigate.gpu == { enabled = true }
    error_message = "No profile must leave the chart's default tuning"
  }
  assert {
    condition     = yamldecode(helm_release.fortiaigate.values[0]).fortiaigate.image.tag == "custom-tag"
    error_message = "build_tag must override the default tag"
  }
}
