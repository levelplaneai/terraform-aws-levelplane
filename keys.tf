# The workspaces' keys (tenant keys) and Exchange signing keys are made by the data plane
# itself, one per workspace or signing pair, under alias/<name>/tenants/ and
# alias/<name>/exchange-signing/, each tagged levelplane:keys=<that prefix>: its rights
# (identity.tf) reach only keys carrying the tag. Terraform makes none of them, and never
# holds or names one. A purge disables a workspace's keys and schedules their deletion;
# restoring one (kms:CancelKeyDeletion, kms:EnableKey) stays with your administrators.

# The link key: Levelplane's control plane signs your data plane's tokens with it, here in
# your account, so every token it mints is in your CloudTrail. Editing this policy or
# disabling the key withdraws that, at once. It never rotates by age: a new key replaces it,
# given to Levelplane by its ARN.
locals {
  # Only a byoc data plane's tokens are signed by Levelplane's control plane.
  link_key = var.mode == "byoc" && var.levelplane.control_plane_role_arn != null
}

resource "aws_kms_key" "link" {
  count = local.link_key ? 1 : 0

  description              = "${var.name}: Levelplane's control plane signs this data plane's tokens"
  customer_master_key_spec = "ECC_NIST_P256"
  key_usage                = "SIGN_VERIFY"
  policy                   = data.aws_iam_policy_document.link_key[0].json
  tags                     = local.tags
}

resource "aws_kms_alias" "link" {
  count = length(aws_kms_key.link)

  name          = "alias/${var.name}/link"
  target_key_id = aws_kms_key.link[0].key_id
}

data "aws_iam_policy_document" "link_key" {
  count = local.link_key ? 1 : 0

  # The account's own IAM policies decide its people's access, as for any key.
  statement {
    sid       = "Account"
    actions   = ["kms:*"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = ["arn:${local.partition}:iam::${local.account_id}:root"]
    }
  }

  # Reading the key, to check it's the right kind and publish its public half.
  statement {
    sid       = "LevelplaneControlPlaneRead"
    actions   = ["kms:DescribeKey", "kms:GetPublicKey"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = [var.levelplane.control_plane_role_arn]
    }
  }

  # Signing a token: a SHA-256 digest with ECDSA, the one way the control plane signs.
  statement {
    sid       = "LevelplaneControlPlaneSign"
    actions   = ["kms:Sign"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = [var.levelplane.control_plane_role_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "kms:SigningAlgorithm"
      values   = ["ECDSA_SHA_256"]
    }
    condition {
      test     = "StringEquals"
      variable = "kms:MessageType"
      values   = ["DIGEST"]
    }
  }
}
