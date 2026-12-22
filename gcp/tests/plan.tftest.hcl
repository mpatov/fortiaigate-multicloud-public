# terraform test -- a full plan of the stack with mock providers: no Google
# Cloud project, no cluster. Checks the GPU node pool, the time-shared card,
# Filestore and the release. The Kubernetes side is left out (targets): its
# providers need the cluster's CA, which a mock cannot give at plan time; the
# FortiAIGate values are tested in modules/fortiaigate.

mock_provider "google" {
  mock_data "google_compute_machine_types" {
    defaults = {
      machine_types = [{
        name         = "g4-standard-48"
        memory_mb    = 184320
        accelerators = [{ guest_accelerator_count = 1, guest_accelerator_type = "nvidia-rtx-pro-6000" }]
      }]
    }
  }
}
mock_provider "helm" {}

variables {
  project_id     = "my-project"
  chart_dir      = "../modules/fortiaigate/tests/fixtures/chart"
  image_registry = "europe-west4-docker.pkg.dev/my-project/fortiaigate-images"
}

run "plan_min" {
  command = plan
  plan_options {
    target = [google_container_node_pool.gpu, google_container_node_pool.faig, google_filestore_instance.faig, terraform_data.gpu_offered]
  }
  assert {
    condition     = google_container_node_pool.gpu.node_config[0].machine_type == "g4-standard-48" && google_container_node_pool.gpu.node_count == 1
    error_message = "One g4-standard-48 GPU node"
  }
  assert {
    condition = (google_container_node_pool.gpu.node_config[0].guest_accelerator[0].type == "nvidia-rtx-pro-6000"
      && google_container_node_pool.gpu.node_config[0].guest_accelerator[0].gpu_sharing_config[0].gpu_sharing_strategy == "TIME_SHARING"
    && google_container_node_pool.gpu.node_config[0].guest_accelerator[0].gpu_sharing_config[0].max_shared_clients_per_gpu == 2)
    error_message = "The RTX PRO 6000 must be time-shared by Triton and vLLM"
  }
  assert {
    condition     = google_container_node_pool.faig.node_config[0].machine_type == "n2-standard-16" && google_container_node_pool.faig.node_count == 2
    error_message = "Two n2-standard-16 CPU nodes"
  }
  assert {
    condition     = google_filestore_instance.faig.tier == "BASIC_HDD" && google_filestore_instance.faig.file_shares[0].capacity_gb == 1024
    error_message = "Filestore Basic HDD, 1 TiB"
  }
}

run "gpu_not_offered" {
  command = plan
  plan_options {
    target = [terraform_data.gpu_offered]
  }
  override_data {
    target = data.google_compute_machine_types.gpu
    values = { machine_types = [] }
  }
  expect_failures = [terraform_data.gpu_offered]
}

run "gpu_several_cards" {
  command = plan
  variables {
    size = "g4-standard-96"
  }
  plan_options {
    target = [terraform_data.gpu_offered]
  }
  override_data {
    target = data.google_compute_machine_types.gpu
    values = {
      machine_types = [{
        name         = "g4-standard-96"
        memory_mb    = 368640
        accelerators = [{ guest_accelerator_count = 2, guest_accelerator_type = "nvidia-rtx-pro-6000" }]
      }]
    }
  }
  expect_failures = [terraform_data.gpu_offered]
}

run "gpu_too_little_memory" {
  command = plan
  variables {
    size = "g2-standard-8"
  }
  plan_options {
    target = [terraform_data.gpu_offered]
  }
  override_data {
    target = data.google_compute_machine_types.gpu
    values = {
      machine_types = [{
        name         = "g2-standard-8"
        memory_mb    = 32768
        accelerators = [{ guest_accelerator_count = 1, guest_accelerator_type = "nvidia-l4" }]
      }]
    }
  }
  expect_failures = [terraform_data.gpu_offered]
}
