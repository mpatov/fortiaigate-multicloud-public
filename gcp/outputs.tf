output "release" {
  value = {
    version     = module.release.version
    build_tag   = local.build_tag
    gpus        = module.release.gpus
    licensing   = "one licence per GPU card, uploaded in the GUI"
    first_login = module.release.first_login
  }
}

output "size" {
  value = {
    description = module.sizing.description
    cpu_nodes   = "${module.sizing.cpu_node_count}x ${module.sizing.cpu_instance_type}"
    gpu_node    = "1x ${module.sizing.gpu_instance_type}"
    gpu_profile = module.sizing.gpu_profile == "" ? "chart default" : module.sizing.gpu_profile
    supported   = module.sizing.supported
  }
}

output "gpu_families" {
  description = "The GPU families this cloud supports: example instance type => GPU"
  value       = module.sizing.families
}

output "image_registry" {
  value = local.registry
}

output "kubeconfig_command" {
  value = "gcloud container clusters get-credentials ${google_container_cluster.faig.name} --zone ${var.zone} --project ${var.project_id}"
}

output "gui_url_command" {
  value = "echo https://${google_compute_address.ingress.address}/ui"
}

output "tls_certificate" {
  description = "Self-signed certificate of the GUI and API; clients trust this PEM"
  value       = module.tls.cert_pem
}
