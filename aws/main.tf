# =============================================================================
# FortiAIGate on Amazon EKS -- FortiAIGate only
# =============================================================================
# VPC (one NAT) -> EKS with two node groups (faig: CPU, gpu: one card) -> EBS
# and EFS CSI, AWS Load Balancer Controller, NVIDIA device plugin -> ECR ->
# the FortiAIGate chart behind an internet-facing ALB.
# LLM providers, Open WebUI and demo content are deliberately not part of it.

provider "aws" {
  region = var.region
  default_tags {
    tags = merge(var.tags, {
      "fortiaigate-managed" = "true"
      "fortiaigate-cluster" = var.name
    })
  }
}

module "release" {
  source = "../modules/release"
}

module "sizing" {
  source = "../modules/sizing"
  cloud  = "aws"
  size   = var.size
}

# -- Availability zones: only where the GPU type exists ----------------------
data "aws_availability_zones" "available" {
  state = "available"
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

data "aws_ec2_instance_type_offerings" "gpu" {
  location_type = "availability-zone"
  filter {
    name   = "instance-type"
    values = [module.sizing.gpu_instance_type]
  }
}

locals {
  gpu_azs = sort(data.aws_ec2_instance_type_offerings.gpu.locations)
  # EKS wants two AZs at least. GPU AZs first, so the GPU node group always has
  # a subnet; then fill up with any other AZ.
  azs_all = distinct(concat(local.gpu_azs, sort(data.aws_availability_zones.available.names)))
  azs     = slice(local.azs_all, 0, min(3, length(local.azs_all)))

  build_tag       = var.build_tag != "" ? var.build_tag : module.release.build_tag
  create_registry = var.image_registry == ""
  registry        = local.create_registry ? "${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.region}.amazonaws.com" : var.image_registry

  # The images of the build (one ECR repository each).
  components = module.release.components
}

data "aws_caller_identity" "current" {}

# GPU count and memory of the type, as AWS reports them (only if offered here).
data "aws_ec2_instance_type" "gpu" {
  count         = length(local.gpu_azs) > 0 ? 1 : 0
  instance_type = module.sizing.gpu_instance_type
}

# vCPU quotas of the account in the region (new accounts often have 0 for G and P).
data "aws_ec2_instance_type" "cpu" {
  instance_type = module.sizing.cpu_instance_type
}

data "aws_servicequotas_service_quota" "gpu" {
  service_code = "ec2"
  quota_code   = startswith(module.sizing.gpu_instance_type, "p") ? "L-417A185B" : "L-DB2E81BA"
}

data "aws_servicequotas_service_quota" "cpu" {
  service_code = "ec2"
  quota_code   = "L-1216C47A"
}

locals {
  gpu_cards     = try(sum([for g in data.aws_ec2_instance_type.gpu[0].gpus : g.count]), 0)
  gpu_memory_gb = try(floor(data.aws_ec2_instance_type.gpu[0].memory_size / 1024), 0)
  gpu_vcpus     = try(data.aws_ec2_instance_type.gpu[0].default_vcpus, 0)
  cpu_vcpus     = data.aws_ec2_instance_type.cpu.default_vcpus * module.sizing.cpu_node_count
}

resource "terraform_data" "gpu_offered" {
  lifecycle {
    precondition {
      condition     = length(local.gpu_azs) > 0
      error_message = "${module.sizing.gpu_instance_type} is not offered in ${var.region}. Pick another region or instance type."
    }
    precondition {
      condition     = length(local.gpu_azs) == 0 || local.gpu_cards == 1
      error_message = "${module.sizing.gpu_instance_type} has ${local.gpu_cards} GPUs; the GPU node must have exactly one. Pick a smaller type of the family, e.g. ${module.sizing.default_gpu_instance_type}."
    }
    precondition {
      condition     = length(local.gpu_azs) == 0 || local.gpu_memory_gb >= module.sizing.min_gpu_node_memory_gb
      error_message = "${module.sizing.gpu_instance_type} has ${local.gpu_memory_gb} GiB of memory; the GPU node needs ${module.sizing.min_gpu_node_memory_gb} GiB at least. Pick a larger type of the family."
    }
    precondition {
      condition     = data.aws_servicequotas_service_quota.gpu.value >= local.gpu_vcpus
      error_message = "EC2 quota '${data.aws_servicequotas_service_quota.gpu.quota_name}' in ${var.region} is ${data.aws_servicequotas_service_quota.gpu.value} vCPUs; the GPU node needs ${local.gpu_vcpus}. Request an increase in Service Quotas, then retry."
    }
    precondition {
      condition     = data.aws_servicequotas_service_quota.cpu.value >= local.cpu_vcpus
      error_message = "EC2 quota '${data.aws_servicequotas_service_quota.cpu.quota_name}' in ${var.region} is ${data.aws_servicequotas_service_quota.cpu.value} vCPUs; the CPU nodes need ${local.cpu_vcpus}. Request an increase in Service Quotas, then retry."
    }
  }
}

# -- Network ------------------------------------------------------------------
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name = var.name
  cidr = var.vpc_cidr
  azs  = local.azs

  private_subnets = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 4, i)]
  public_subnets  = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 8, 200 + i)]

  enable_nat_gateway = true
  single_nat_gateway = true

  public_subnet_tags  = { "kubernetes.io/role/elb" = "1" }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = "1" }
}

locals {
  gpu_subnet_ids = [
    for i, az in local.azs : module.vpc.private_subnets[i] if contains(local.gpu_azs, az)
  ]
}

# -- EKS ----------------------------------------------------------------------
module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name               = var.name
  kubernetes_version = var.kubernetes_version

  endpoint_public_access                   = true
  endpoint_public_access_cidrs             = var.api_allowed_cidrs
  enable_cluster_creator_admin_permissions = true

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  addons = {
    vpc-cni = {
      before_compute = true
    }
    eks-pod-identity-agent = {
      before_compute = true
    }
    kube-proxy = {}
    coredns    = {}
    aws-ebs-csi-driver = {
      pod_identity_association = [{
        role_arn        = module.ebs_csi_identity.iam_role_arn
        service_account = "ebs-csi-controller-sa"
      }]
    }
    aws-efs-csi-driver = {
      pod_identity_association = [{
        role_arn        = module.efs_csi_identity.iam_role_arn
        service_account = "efs-csi-controller-sa"
      }]
    }
  }

  eks_managed_node_groups = {
    faig = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = [module.sizing.cpu_instance_type]
      min_size       = module.sizing.cpu_node_count
      max_size       = module.sizing.cpu_node_count
      desired_size   = module.sizing.cpu_node_count
      labels         = { workload = "faig" }
    }

    gpu = {
      # The NVIDIA variant brings the driver; the device plugin is installed
      # below (it is not part of the AMI for managed node groups).
      ami_type       = "AL2023_x86_64_NVIDIA"
      instance_types = [module.sizing.gpu_instance_type]
      subnet_ids     = local.gpu_subnet_ids
      min_size       = 1
      max_size       = 1
      desired_size   = 1
      labels         = { role = "gpu" }
      block_device_mappings = {
        xvda = {
          device_name = "/dev/xvda"
          ebs = {
            volume_size           = module.sizing.gpu_disk_size_gb
            volume_type           = module.sizing.gpu_disk_type
            delete_on_termination = true
          }
        }
      }
    }
  }
  # No depends_on on the GPU checks: it would defer the module's data sources
  # to apply and break the plan. A failed precondition stops the plan anyway.
}

module "ebs_csi_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 2.0"

  name                      = "${var.name}-ebs-csi"
  attach_aws_ebs_csi_policy = true
}

module "efs_csi_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 2.0"

  name                      = "${var.name}-efs-csi"
  attach_aws_efs_csi_policy = true
}

module "lb_controller_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 2.0"

  name                            = "${var.name}-lbc"
  attach_aws_lb_controller_policy = true

  associations = {
    lbc = {
      cluster_name    = module.eks.cluster_name
      namespace       = "kube-system"
      service_account = "aws-load-balancer-controller"
    }
  }
}

# -- EFS (ReadWriteMany for the shared FortiAIGate volume) --------------------
resource "aws_security_group" "efs" {
  name_prefix = "${var.name}-efs-"
  description = "NFS from the ${var.name} VPC to EFS"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description = "NFS"
    from_port   = 2049
    to_port     = 2049
    protocol    = "tcp"
    cidr_blocks = [var.vpc_cidr]
  }
}

resource "aws_efs_file_system" "faig" {
  creation_token = "${var.name}-faig"
  encrypted      = true
  tags           = { Name = "${var.name}-faig" }
}

resource "aws_efs_mount_target" "faig" {
  count           = length(local.azs)
  file_system_id  = aws_efs_file_system.faig.id
  subnet_id       = module.vpc.private_subnets[count.index]
  security_groups = [aws_security_group.efs.id]
}

# -- Kubernetes access ---------------------------------------------------------
locals {
  kube_exec = {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.region]
  }
}

provider "kubernetes" {
  host                   = module.eks.cluster_endpoint
  cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)
  exec {
    api_version = local.kube_exec.api_version
    command     = local.kube_exec.command
    args        = local.kube_exec.args
  }
}

provider "helm" {
  kubernetes = {
    host                   = module.eks.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)
    exec                   = local.kube_exec
  }
}

# -- Storage classes (names as the EKS automation uses them) ------------------
resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name        = "gp3"
    annotations = { "storageclass.kubernetes.io/is-default-class" = "true" }
  }
  storage_provisioner    = "ebs.csi.aws.com"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters = {
    type   = "gp3"
    fsType = "ext4"
  }
  depends_on = [module.eks]
}

# uid/gid 1001 = the Bitnami PostgreSQL user: the access point creates
# directories it owns, so no chown is needed on EFS.
resource "kubernetes_storage_class_v1" "efs_faig" {
  metadata {
    name = "efs-sc-faig"
  }
  storage_provisioner = "efs.csi.aws.com"
  reclaim_policy      = "Delete"
  volume_binding_mode = "Immediate"
  parameters = {
    provisioningMode = "efs-ap"
    fileSystemId     = aws_efs_file_system.faig.id
    directoryPerms   = "777"
    uid              = "1001"
    gid              = "1001"
  }
  depends_on = [module.eks, aws_efs_mount_target.faig]
}

# -- Cluster add-ons -------------------------------------------------------------
resource "helm_release" "lb_controller" {
  name       = "aws-load-balancer-controller"
  namespace  = "kube-system"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"

  values = [yamlencode({
    clusterName    = module.eks.cluster_name
    region         = var.region
    vpcId          = module.vpc.vpc_id
    serviceAccount = { name = "aws-load-balancer-controller" }
  })]

  depends_on = [module.eks, module.lb_controller_identity]
}

# -- HTTPS on the ALB's own name -----------------------------------------------------
# The ALB answers on <name>.<region>.elb.amazonaws.com. No public CA issues for
# that domain, so the certificate is self-signed for *.<region>.elb.amazonaws.com
# and imported into ACM.
module "tls" {
  source      = "../modules/tls-cert"
  common_name = "*.${var.region}.elb.amazonaws.com"
  dns_names   = ["*.${var.region}.elb.amazonaws.com"]
}

resource "aws_acm_certificate" "ingress" {
  private_key      = module.tls.private_key_pem
  certificate_body = module.tls.cert_pem
  tags             = { Name = "${var.name}-faig" }

  lifecycle {
    create_before_destroy = true
  }
}

# On destroy, Helm deletes the ingress but does not wait for the controller
# to remove the ALB and its security groups. Wait here, after the release is
# gone and before the controller is uninstalled, or the ALB is orphaned and
# keeps the subnets and VPC from being deleted.
resource "terraform_data" "alb_cleanup" {
  input = {
    cluster = module.eks.cluster_name
    region  = var.region
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    environment = {
      CLUSTER = self.output.cluster
      REGION  = self.output.region
    }
    command = <<-EOT
      for i in $(seq 60); do
        lbs=$(aws resourcegroupstaggingapi get-resources --region "$REGION" \
          --resource-type-filters elasticloadbalancing:loadbalancer \
          --tag-filters "Key=elbv2.k8s.aws/cluster,Values=$CLUSTER" \
          --query 'length(ResourceTagMappingList)' --output text 2>/dev/null || echo 0)
        sgs=$(aws ec2 describe-security-groups --region "$REGION" \
          --filters "Name=tag:elbv2.k8s.aws/cluster,Values=$CLUSTER" \
          --query 'length(SecurityGroups)' --output text 2>/dev/null || echo 0)
        [ "$lbs" = 0 ] && [ "$sgs" = 0 ] && exit 0
        echo "Waiting for the ALB controller to remove $lbs load balancer(s), $sgs security group(s)..."
        sleep 10
      done
      echo "ERROR: the ALB of $CLUSTER is still there after 10 minutes. Delete it in EC2 > Load Balancers, then run the destroy again." >&2
      exit 1
    EOT
  }

  # Destroyed before the certificate (ACM refuses to delete one an ALB uses) and
  # before the VPC: the controller reaches the AWS APIs through the NAT gateway.
  depends_on = [helm_release.lb_controller, aws_acm_certificate.ingress, module.vpc]
}

# On destroy, after the FortiAIGate release is gone: delete its volume claims
# and wait for the EBS CSI driver to delete the disks, while the cluster and
# the driver still run. Otherwise PostgreSQL's and Redis's EBS volumes stay.
resource "terraform_data" "volume_cleanup" {
  input = {
    cluster = module.eks.cluster_name
    region  = var.region
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    environment = {
      CLUSTER = self.output.cluster
      REGION  = self.output.region
    }
    command = <<-EOT
      export KUBECONFIG=$(mktemp)
      aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" --kubeconfig "$KUBECONFIG" >/dev/null \
        || { echo "WARNING: no kubeconfig for $CLUSTER: check for leftover EBS volumes." >&2; exit 0; }
      ../scripts/release-volumes.sh fortiaigate   # run from the stack's folder
    EOT
  }

  # Before the VPC (NAT) and the CSI drivers' IAM go: the drivers delete the disks.
  depends_on = [module.eks, module.vpc, module.ebs_csi_identity, module.efs_csi_identity]
}

resource "helm_release" "nvidia_device_plugin" {
  name       = "nvidia-device-plugin"
  namespace  = "kube-system"
  repository = "https://nvidia.github.io/k8s-device-plugin"
  chart      = "nvidia-device-plugin"
  version    = "0.17.0"

  # The chart's default affinity wants Node Feature Discovery labels, which
  # EKS nodes do not have. Place it by the node group label instead.
  values = [yamlencode({
    affinity     = null
    nodeSelector = { role = "gpu" }
  })]

  depends_on = [module.eks]
}

# -- Images -----------------------------------------------------------------------
resource "aws_ecr_repository" "faig" {
  for_each = local.create_registry ? toset(local.components) : toset([])

  name                 = "fortiaigate/${each.key}"
  image_tag_mutability = "MUTABLE"
  # destroy removes the repositories with their images (~45 GiB). Point
  # image_registry at a long-lived registry to keep them between deployments.
  force_delete = true
}

resource "terraform_data" "push_images" {
  count = local.create_registry && var.image_tar_dir != "" ? 1 : 0

  triggers_replace = [local.build_tag, var.image_tar_dir]

  provisioner "local-exec" {
    command = "${path.module}/../scripts/push-images.sh aws '${var.image_tar_dir}' '${local.build_tag}' '${local.registry}' '${var.region}'"
  }

  depends_on = [aws_ecr_repository.faig]
}

# -- FortiAIGate ------------------------------------------------------------------
module "fortiaigate" {
  source = "../modules/fortiaigate"

  chart_dir      = var.chart_dir
  image_registry = local.registry
  build_tag      = local.build_tag
  gpu_profile    = module.sizing.gpu_profile

  # ALB annotations validated on EKS.
  ingress_class = "alb"
  ingress_annotations = {
    "alb.ingress.kubernetes.io/scheme"                       = "internet-facing"
    "alb.ingress.kubernetes.io/target-type"                  = "ip"
    "alb.ingress.kubernetes.io/backend-protocol"             = "HTTPS"
    "alb.ingress.kubernetes.io/healthcheck-protocol"         = "HTTPS"
    "alb.ingress.kubernetes.io/healthcheck-path"             = "/fortiaigate/health/readiness"
    "alb.ingress.kubernetes.io/healthcheck-port"             = "traffic-port"
    "alb.ingress.kubernetes.io/healthcheck-interval-seconds" = "30"
    "alb.ingress.kubernetes.io/healthcheck-timeout-seconds"  = "10"
    "alb.ingress.kubernetes.io/healthy-threshold-count"      = "2"
    "alb.ingress.kubernetes.io/unhealthy-threshold-count"    = "3"
    "alb.ingress.kubernetes.io/success-codes"                = "200,301,302,404"
    "alb.ingress.kubernetes.io/inbound-cidrs"                = join(",", var.ingress_allowed_cidrs)
    # Clients: HTTPS with the certificate above; port 80 redirects to 443.
    "alb.ingress.kubernetes.io/listen-ports"    = jsonencode([{ HTTP = 80 }, { HTTPS = 443 }])
    "alb.ingress.kubernetes.io/certificate-arn" = aws_acm_certificate.ingress.arn
    "alb.ingress.kubernetes.io/ssl-redirect"    = "443"
    "alb.ingress.kubernetes.io/ssl-policy"      = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  }

  rwo_storage_class = kubernetes_storage_class_v1.gp3.metadata[0].name
  rwx_storage_class = kubernetes_storage_class_v1.efs_faig.metadata[0].name

  # The ALB controller must outlive the release on destroy, or the ALB the
  # ingress created is orphaned.
  depends_on = [
    helm_release.lb_controller,
    terraform_data.alb_cleanup,
    terraform_data.volume_cleanup,
    helm_release.nvidia_device_plugin,
    terraform_data.push_images,
    aws_ecr_repository.faig,
  ]
}
