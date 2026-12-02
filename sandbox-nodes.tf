# Agent sandboxes run code a model wrote, so each runs under gVisor: a kernel in user space
# between the sandbox and the node's. EKS has no managed gVisor, so these nodes install it
# at boot (runsc on regular instances, its systrap platform needs no virtualization) and
# register it with containerd as the runtime handler runsc. Their taint keeps every other
# pod off them; the gvisor RuntimeClass (cluster_manifests) tolerates it and selects them.

locals {
  sandbox_label = "levelplane.ai/sandbox"

  # A managed node group adds its own NodeConfig (the cluster) to this; nodeadm merges the
  # containerd table into its default config, version 3 on containerd 2, before it starts
  # containerd, after the script has run.
  sandbox_user_data = <<-EOT
    MIME-Version: 1.0
    Content-Type: multipart/mixed; boundary="==LEVELPLANE=="

    --==LEVELPLANE==
    Content-Type: application/node.eks.aws

    apiVersion: node.eks.aws/v1alpha1
    kind: NodeConfig
    spec:
      containerd:
        config: |
          [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runsc]
          runtime_type = "io.containerd.runsc.v1"

    --==LEVELPLANE==
    Content-Type: text/x-shellscript; charset="us-ascii"

    #!/bin/bash
    set -euo pipefail
    release="${var.sandbox_nodes.gvisor_release}"
    dir="$(mktemp -d)"
    curl -fsSL --retry 5 -o "$dir/gvisor.tar.bz2" \
      "https://storage.googleapis.com/gvisor/releases/release/$release/x86_64/gvisor.tar.bz2"
    echo "${var.sandbox_nodes.gvisor_sha512}  $dir/gvisor.tar.bz2" | sha512sum -c -
    # runsc, its containerd shim, and gvisor-bin/, the helpers runsc starts from beside it.
    tar -xjf "$dir/gvisor.tar.bz2" -C /usr/local/bin --no-same-owner
    rm -rf "$dir"

    --==LEVELPLANE==--
  EOT
}

resource "aws_launch_template" "sandboxes" {
  count = var.sandbox_nodes.create ? 1 : 0

  name_prefix = "${var.name}-sandboxes-"
  user_data   = base64encode(local.sandbox_user_data)
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size           = var.sandbox_nodes.disk_size_gb
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }
  tag_specifications {
    resource_type = "instance"
    tags          = merge(local.tags, { Name = "${var.name}-sandboxes" })
  }
  tags = local.tags
}

resource "aws_eks_node_group" "sandboxes" {
  count = var.sandbox_nodes.create ? 1 : 0

  cluster_name    = local.cluster.name
  node_group_name = "sandboxes"
  node_role_arn   = aws_iam_role.nodes[0].arn
  subnet_ids      = local.private_subnet_ids
  ami_type        = "AL2023_x86_64_STANDARD"
  instance_types  = var.sandbox_nodes.instance_types

  scaling_config {
    min_size     = var.sandbox_nodes.min_size
    max_size     = var.sandbox_nodes.max_size
    desired_size = var.sandbox_nodes.desired_size
  }
  update_config {
    max_unavailable = 1
  }
  launch_template {
    id      = aws_launch_template.sandboxes[0].id
    version = aws_launch_template.sandboxes[0].latest_version
  }

  labels = { (local.sandbox_label) = "true" }
  taint {
    key    = local.sandbox_label
    value  = "true"
    effect = "NO_SCHEDULE"
  }

  tags = local.tags

  lifecycle {
    ignore_changes = [scaling_config[0].desired_size]
  }

  depends_on = [aws_iam_role_policy_attachment.nodes, aws_eks_addon.before_nodes]
}
