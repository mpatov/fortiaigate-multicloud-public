# terraform test -- the build entry matches the 8.0.2 GA download (FortiCloud
# folder v8.00/8.0/8.0.2): one image per component, two GPU engines.

run "build" {
  command = plan
  assert {
    condition     = output.version == "8.0.2" && output.build_tag == "V8.0.2-build0055"
    error_message = "FortiAIGate 8.0.2 GA, build V8.0.2-build0055"
  }
  assert {
    condition = toset(output.components) == toset([
      "api", "custom-triton", "faig-models", "guardrail", "guardrail-scanner",
      "license_manager", "llm-gateway", "logd", "vllm-server", "webui",
    ]) && length(output.components) == 10
    error_message = "The 10 image archives of the 8.0.2 GA download"
  }
  assert {
    condition     = output.gpu_engines == 2
    error_message = "Triton and vLLM share the GPU"
  }
}
