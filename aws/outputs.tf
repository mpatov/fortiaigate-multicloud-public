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
  value = "aws eks update-kubeconfig --name ${module.eks.cluster_name} --region ${var.region}"
}

output "gui_url_command" {
  description = "The ALB needs 2-5 minutes after the first apply"
  value       = "echo \"https://$(kubectl -n ${module.fortiaigate.namespace} get ingress -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}')/ui\""
}

output "tls_certificate" {
  description = "Self-signed certificate of the GUI and API; clients trust this PEM"
  value       = module.tls.cert_pem
}
