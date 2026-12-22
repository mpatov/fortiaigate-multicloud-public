# terraform test -- the GPU families: profile, accelerator and disk derived from
# the instance type, the defaults, and the types each cloud rejects. Offline,
# no provider. GPU count and memory are checked by the stacks against the cloud.

run "aws_default" {
  command = plan
  variables {
    cloud = "aws"
  }
  assert {
    condition     = output.gpu_instance_type == "g7e.2xlarge" && output.gpu_profile == "rtx-pro-6000" && output.supported
    error_message = "The AWS default must be g7e.2xlarge with the rtx-pro-6000 profile"
  }
  assert {
    condition     = output.cpu_instance_type == "m6i.2xlarge" && output.cpu_node_count == 2 && output.gpu_disk_size_gb == 300
    error_message = "2 m6i.2xlarge CPU nodes and a 300 GiB GPU disk"
  }
}

run "aws_other_g7e" {
  command = plan
  variables {
    cloud = "aws"
    size  = "g7e.8xlarge"
  }
  assert {
    condition     = output.gpu_instance_type == "g7e.8xlarge" && output.gpu_profile == "rtx-pro-6000"
    error_message = "Any g7e type takes the rtx-pro-6000 profile"
  }
}

run "aws_h100_default_tuning" {
  command = plan
  variables {
    cloud = "aws"
    size  = "p5.4xlarge"
  }
  assert {
    condition     = output.gpu_profile == "" && output.supported
    error_message = "H100 has no chart profile"
  }
}

run "aws_l4_unsupported" {
  command = plan
  variables {
    cloud = "aws"
    size  = "g6.4xlarge"
  }
  assert {
    condition     = output.gpu_profile == "l4" && !output.supported
    error_message = "L4 must use the devOnly l4 profile and be marked unsupported"
  }
}

run "aws_other_family_rejected" {
  command = plan
  variables {
    cloud = "aws"
    size  = "g5.4xlarge"
  }
  expect_failures = [var.size]
}

run "aws_l40s_not_g6" {
  command = plan
  variables {
    cloud = "aws"
    size  = "g6e.4xlarge"
  }
  expect_failures = [var.size]
}

run "old_size_names_rejected" {
  command = plan
  variables {
    cloud = "aws"
    size  = "min"
  }
  expect_failures = [var.size]
}

run "azure_default" {
  command = plan
  variables {
    cloud = "azure"
  }
  assert {
    condition = (output.gpu_instance_type == "Standard_NC40ads_H100_v5" && output.gpu_profile == ""
    && output.gpu_disk_type == "Managed" && output.cpu_instance_type == "Standard_D8s_v5")
    error_message = "The Azure default must be the single H100 NVL size"
  }
}

run "azure_other_family_rejected" {
  command = plan
  variables {
    cloud = "azure"
    size  = "Standard_NC24ads_A100_v4"
  }
  expect_failures = [var.size]
}

run "gcp_default" {
  command = plan
  variables {
    cloud = "gcp"
  }
  assert {
    condition = (output.gpu_instance_type == "g4-standard-48" && output.gpu_accelerator == "nvidia-rtx-pro-6000"
    && output.gpu_profile == "rtx-pro-6000" && output.gpu_disk_type == "hyperdisk-balanced")
    error_message = "The GCP default must be g4-standard-48, RTX PRO 6000, Hyperdisk Balanced"
  }
  assert {
    condition     = output.cpu_instance_type == "n2-standard-16"
    error_message = "GKE CPU nodes must be n2-standard-16"
  }
}

run "gcp_h100" {
  command = plan
  variables {
    cloud = "gcp"
    size  = "a3-highgpu-1g"
  }
  assert {
    condition     = output.gpu_accelerator == "nvidia-h100-80gb" && output.gpu_profile == "" && output.gpu_disk_type == "pd-balanced"
    error_message = "a3-highgpu: H100 accelerator, default tuning, pd-balanced"
  }
}

run "gcp_l4" {
  command = plan
  variables {
    cloud = "gcp"
    size  = "g2-standard-16"
  }
  assert {
    condition     = output.gpu_accelerator == "nvidia-l4" && output.gpu_disk_type == "pd-balanced" && !output.supported
    error_message = "G2 takes pd-balanced, not Hyperdisk, and is unsupported"
  }
}

run "gcp_aws_type_rejected" {
  command = plan
  variables {
    cloud = "gcp"
    size  = "g7e.2xlarge"
  }
  expect_failures = [var.size]
}

run "azure_rtx_pro_6000_full_card" {
  command = plan
  variables {
    cloud = "azure"
    size  = "Standard_NC144lds_xl_RTXPRO6000BSE_v6"
  }
  assert {
    condition     = output.gpu_profile == "rtx-pro-6000" && output.supported && output.gpu_disk_type == "Managed"
    error_message = "The whole RTX PRO 6000 takes the rtx-pro-6000 profile"
  }
}

run "azure_rtx_pro_6000_quarter_card_rejected" {
  command = plan
  variables {
    cloud = "azure"
    size  = "Standard_NC24lds_xl_RTXPRO6000BSE_v6"
  }
  expect_failures = [var.size]
}
