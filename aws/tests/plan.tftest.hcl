# terraform test -- a mocked run of the stack: no AWS account, no
# cluster. Checks the network, EFS and the GPU
# checks (offered in the region, one card, enough memory). EKS and the Kubernetes side are left out (targets): they
# need values a mock cannot give at plan time; the node shapes are tested in
# modules/sizing and the FortiAIGate values in modules/fortiaigate.

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = { names = ["eu-west-2a", "eu-west-2b", "eu-west-2c"] }
  }
  mock_data "aws_ec2_instance_type_offerings" {
    defaults = { locations = ["eu-west-2b"] }
  }
  mock_data "aws_ec2_instance_type" {
    defaults = {
      memory_size   = 65536
      default_vcpus = 8
      gpus          = [{ count = 1, manufacturer = "NVIDIA", memory_size = 98304, name = "RTX PRO 6000" }]
    }
  }
  mock_data "aws_servicequotas_service_quota" {
    defaults = { value = 384, quota_name = "Running On-Demand G and VT instances" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws", dns_suffix = "amazonaws.com" }
  }
}
mock_provider "helm" {}
mock_provider "kubernetes" {}

variables {
  chart_dir      = "../modules/fortiaigate/tests/fixtures/chart"
  image_registry = "123456789012.dkr.ecr.eu-west-2.amazonaws.com"
}

# Mocked apply: only mocked resources are in the target, nothing runs locally.
run "network_min" {
  command = apply
  plan_options {
    target = [module.vpc, terraform_data.gpu_offered, aws_efs_mount_target.faig]
  }
  assert {
    condition     = length(aws_efs_mount_target.faig) == 3
    error_message = "One EFS mount target per zone (3)"
  }
  assert {
    condition     = aws_efs_file_system.faig.encrypted
    error_message = "EFS must be encrypted"
  }
}

run "gpu_not_offered" {
  command = plan
  plan_options {
    target = [terraform_data.gpu_offered]
  }
  override_data {
    target = data.aws_ec2_instance_type_offerings.gpu
    values = { locations = [] }
  }
  expect_failures = [terraform_data.gpu_offered]
}

run "gpu_several_cards" {
  command = plan
  variables {
    size = "g7e.12xlarge"
  }
  plan_options {
    target = [terraform_data.gpu_offered]
  }
  override_data {
    target = data.aws_ec2_instance_type.gpu
    values = {
      memory_size = 524288
      gpus        = [{ count = 2, manufacturer = "NVIDIA", memory_size = 98304, name = "RTX PRO 6000" }]
    }
  }
  expect_failures = [terraform_data.gpu_offered]
}

run "gpu_too_little_memory" {
  command = plan
  variables {
    size = "g6.2xlarge"
  }
  plan_options {
    target = [terraform_data.gpu_offered]
  }
  override_data {
    target = data.aws_ec2_instance_type.gpu
    values = {
      memory_size = 32768
      gpus        = [{ count = 1, manufacturer = "NVIDIA", memory_size = 24576, name = "L4" }]
    }
  }
  expect_failures = [terraform_data.gpu_offered]
}

run "no_gpu_quota" {
  command = plan
  plan_options {
    target = [terraform_data.gpu_offered]
  }
  override_data {
    target = data.aws_servicequotas_service_quota.gpu
    values = { value = 0, quota_name = "Running On-Demand G and VT instances" }
  }
  expect_failures = [terraform_data.gpu_offered]
}
