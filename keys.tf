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
resource "aws_kms_key" "link" {
  count = var.levelplane.control_plane_role_arn == null ? 0 : 1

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
  count = var.levelplane.control_plane_role_arn == null ? 0 : 1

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

  statement {
    sid       = "LevelplaneControlPlane"
    actions   = ["kms:DescribeKey", "kms:GetPublicKey", "kms:Sign"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = [var.levelplane.control_plane_role_arn]
    }
  }
}
