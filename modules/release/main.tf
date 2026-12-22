# =============================================================================
# release -- the FortiAIGate build these stacks deploy
# =============================================================================
# FortiAIGate 8.0.2 GA (build V8.0.2-build0055). Licences are bound to GPU
# cards and uploaded in the GUI after the install. Two GPU engines (Triton for
# DLP, the policyGuard vLLM server) share the one card. GPUs: NVIDIA Ada,
# Hopper, Blackwell.
#
# For a new build, update this entry, the size catalogue (modules/sizing) if
# the GPU list changes, and the chart check (scripts/chart-check.sh); the
# stacks and the workflows take everything else from these outputs.

locals {
  release = {
    version     = "8.0.2"
    build_tag   = "V8.0.2-build0055"
    gpu_engines = 2
    gpus        = "NVIDIA Ada, Hopper or Blackwell"
    first_login = "the first visit creates the admin account; log in with its e-mail address"
    components = [
      "api", "custom-triton", "license_manager", "logd", "webui",
      "llm-gateway", "guardrail", "guardrail-scanner",
      "vllm-server", "faig-models",
    ]
  }
}

output "version" {
  description = "FortiAIGate version"
  value       = local.release.version
}

output "build_tag" {
  description = "Image tag of the build"
  value       = local.release.build_tag
}

output "gpu_engines" {
  description = "Pods that need the GPU: Triton and vLLM sharing one card"
  value       = local.release.gpu_engines
}

output "gpus" {
  value = local.release.gpus
}

output "first_login" {
  value = local.release.first_login
}

output "components" {
  description = "Images of the build (<registry>/fortiaigate/<component>)"
  value       = local.release.components
}
