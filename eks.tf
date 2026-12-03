locals {
  cluster_name = coalesce(var.cluster.name, var.name)
  cluster = var.cluster.create ? {
    name              = aws_eks_cluster.this[0].name
    arn               = aws_eks_cluster.this[0].arn
    version           = aws_eks_cluster.this[0].version
    security_group_id = aws_eks_cluster.this[0].vpc_config[0].cluster_security_group_id
    endpoint          = aws_eks_cluster.this[0].endpoint
    ca_certificate    = aws_eks_cluster.this[0].certificate_authority[0].data
    } : {
    name              = data.aws_eks_cluster.existing[0].name
    arn               = data.aws_eks_cluster.existing[0].arn
    version           = data.aws_eks_cluster.existing[0].version
    security_group_id = data.aws_eks_cluster.existing[0].vpc_config[0].cluster_security_group_id
    endpoint          = data.aws_eks_cluster.existing[0].endpoint
    ca_certificate    = data.aws_eks_cluster.existing[0].certificate_authority[0].data
  }
}

data "aws_eks_cluster" "existing" {
  count = var.cluster.create ? 0 : 1

  name = local.cluster_name
}

# Kubernetes Secrets are encrypted with this key besides EBS's own encryption.
resource "aws_kms_key" "cluster" {
  count = var.cluster.create ? 1 : 0

  description         = "${var.name}: the EKS cluster's Kubernetes Secrets"
  enable_key_rotation = true
  tags                = local.tags
}

resource "aws_iam_role" "cluster" {
  count = var.cluster.create ? 1 : 0

  name               = "${var.name}-eks-cluster"
  assume_role_policy = data.aws_iam_policy_document.eks_assume[0].json
  tags               = local.tags
}

data "aws_iam_policy_document" "eks_assume" {
  count = var.cluster.create ? 1 : 0

  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy_attachment" "cluster" {
  count = var.cluster.create ? 1 : 0

  role       = aws_iam_role.cluster[0].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_eks_cluster" "this" {
  count = var.cluster.create ? 1 : 0

  name                = local.cluster_name
  version             = var.cluster.kubernetes_version
  role_arn            = aws_iam_role.cluster[0].arn
  deletion_protection = var.cluster.deletion_protection
  # The add-ons below are EKS's, so EKS updates them; none installed outside it.
  bootstrap_self_managed_addons = false
  enabled_cluster_log_types     = ["audit", "authenticator"]

  vpc_config {
    subnet_ids              = local.private_subnet_ids
    endpoint_private_access = true
    endpoint_public_access  = length(var.cluster.endpoint_public_access_cidrs) > 0
    public_access_cidrs     = length(var.cluster.endpoint_public_access_cidrs) > 0 ? var.cluster.endpoint_public_access_cidrs : null
  }

  # Who may use the cluster is in EKS access entries (below), never in the aws-auth
  # ConfigMap: the creator, and admin_principal_arns.
  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = true
  }

  encryption_config {
    resources = ["secrets"]
    provider {
      key_arn = aws_kms_key.cluster[0].arn
    }
  }

  # Standard support only: a version past it is upgraded rather than billed as extended.
  upgrade_policy {
    support_type = "STANDARD"
  }

  tags = local.tags

  depends_on = [aws_iam_role_policy_attachment.cluster]
}

resource "aws_eks_access_entry" "admins" {
  for_each = var.cluster.create ? toset(var.cluster.admin_principal_arns) : toset([])

  cluster_name  = aws_eks_cluster.this[0].name
  principal_arn = each.value
  tags          = local.tags
}

resource "aws_eks_access_policy_association" "admins" {
  for_each = aws_eks_access_entry.admins

  cluster_name  = aws_eks_cluster.this[0].name
  principal_arn = each.value.principal_arn
  policy_arn    = "arn:${local.partition}:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
  access_scope {
    type = "cluster"
  }
}

# Before any node: a node is Ready only once the VPC CNI runs on it. Network policies on:
# the chart's NetworkPolicies are what keep agent sandboxes off the network.
resource "aws_eks_addon" "before_nodes" {
  for_each = var.cluster.create ? {
    vpc-cni                = jsonencode({ enableNetworkPolicy = "true" })
    kube-proxy             = null
    eks-pod-identity-agent = null
  } : {}

  cluster_name                = aws_eks_cluster.this[0].name
  addon_name                  = each.key
  configuration_values        = each.value
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"
  tags                        = local.tags
}

# CoreDNS's pods need nodes to run on.
resource "aws_eks_addon" "coredns" {
  count = var.cluster.create ? 1 : 0

  cluster_name                = aws_eks_cluster.this[0].name
  addon_name                  = "coredns"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"
  tags                        = local.tags

  depends_on = [aws_eks_node_group.apps]
}

# The EBS CSI driver, for the volumes of the bundled monitoring's metrics (Mimir), through
# its own Pod Identity role. A cluster of your own runs it already, or Mimir's pods wait.
resource "aws_eks_addon" "ebs_csi" {
  count = var.cluster.create && local.bundled_monitoring ? 1 : 0

  cluster_name                = aws_eks_cluster.this[0].name
  addon_name                  = "aws-ebs-csi-driver"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"
  pod_identity_association {
    role_arn        = aws_iam_role.ebs_csi[0].arn
    service_account = "ebs-csi-controller-sa"
  }
  tags = local.tags

  depends_on = [aws_eks_node_group.apps, aws_eks_addon.before_nodes]
}

resource "aws_iam_role" "ebs_csi" {
  count = var.cluster.create && local.bundled_monitoring ? 1 : 0

  name               = "${var.name}-ebs-csi"
  description        = "kube-system/ebs-csi-controller-sa in EKS cluster ${local.cluster.name}, through Pod Identity"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  count = length(aws_iam_role.ebs_csi)

  role       = aws_iam_role.ebs_csi[0].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

# Nodes: what every node needs (joining, the VPC CNI's addresses, pulling EKS's images).
resource "aws_iam_role" "nodes" {
  count = var.cluster.create || var.sandbox_nodes.create ? 1 : 0

  name               = "${var.name}-eks-nodes"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
  tags               = local.tags
}

data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy_attachment" "nodes" {
  for_each = length(aws_iam_role.nodes) > 0 ? toset([
    "AmazonEKSWorkerNodePolicy",
    "AmazonEKS_CNI_Policy",
    "AmazonEC2ContainerRegistryPullOnly",
  ]) : toset([])

  role       = aws_iam_role.nodes[0].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/${each.value}"
}

# The apps' nodes. Instance metadata is out of pods' reach (one hop): pods get AWS
# credentials through Pod Identity, as their own service account, never as the node.
resource "aws_launch_template" "apps" {
  count = var.cluster.create ? 1 : 0

  name_prefix = "${var.name}-apps-"
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size           = var.cluster.nodes.disk_size_gb
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }
  tag_specifications {
    resource_type = "instance"
    tags          = merge(local.tags, { Name = "${var.name}-apps" })
  }
  tags = local.tags
}

resource "aws_eks_node_group" "apps" {
  count = var.cluster.create ? 1 : 0

  cluster_name    = aws_eks_cluster.this[0].name
  node_group_name = "apps"
  node_role_arn   = aws_iam_role.nodes[0].arn
  subnet_ids      = local.private_subnet_ids
  ami_type        = "AL2023_x86_64_STANDARD"
  instance_types  = var.cluster.nodes.instance_types

  scaling_config {
    min_size     = var.cluster.nodes.min_size
    max_size     = var.cluster.nodes.max_size
    desired_size = var.cluster.nodes.desired_size
  }
  update_config {
    max_unavailable = 1
  }
  launch_template {
    id      = aws_launch_template.apps[0].id
    version = aws_launch_template.apps[0].latest_version
  }

  tags = local.tags

  # A cluster autoscaler, if you run one, owns the size from here.
  lifecycle {
    ignore_changes = [scaling_config[0].desired_size]
  }

  depends_on = [aws_iam_role_policy_attachment.nodes, aws_eks_addon.before_nodes, terraform_data.cni_leftovers]
}
