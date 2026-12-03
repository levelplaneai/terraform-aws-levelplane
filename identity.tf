# Which pod may do what in AWS: an IAM role per Kubernetes service account, through EKS Pod
# Identity (no keys, no annotations). The data plane's API and worker each run as their own
# account, never one the web app shares: they hold the workspaces' keys.

locals {
  key_arn_pattern   = "arn:${local.partition}:kms:${local.region}:${local.account_id}:key/*"
  alias_arn_pattern = "arn:${local.partition}:kms:${local.region}:${local.account_id}:alias"

  pod_identities = merge(
    {
      data-plane-api = {
        namespace       = local.namespace
        service_account = local.service_accounts.api
        policies        = [data.aws_iam_policy_document.files.json, data.aws_iam_policy_document.tenant_keys_use.json]
      }
      # The worker, and the smoke test, which runs as it.
      data-plane-worker = {
        namespace       = local.namespace
        service_account = local.service_accounts.worker
        policies = [
          data.aws_iam_policy_document.files.json,
          data.aws_iam_policy_document.tenant_keys_use.json,
          data.aws_iam_policy_document.tenant_keys_manage.json,
          data.aws_iam_policy_document.exchange_signing.json,
        ]
      }
      external-secrets = {
        namespace       = "external-secrets"
        service_account = "external-secrets"
        policies        = [data.aws_iam_policy_document.external_secrets.json]
      }
    },
    var.costing_worker ? {
      costing-worker = {
        namespace       = local.namespace
        service_account = local.service_accounts.costing_worker
        policies        = [data.aws_iam_policy_document.files.json, data.aws_iam_policy_document.tenant_keys_for_files.json]
      }
    } : {},
    var.database.create ? {
      database-setup = {
        namespace       = local.namespace
        service_account = local.service_accounts.database_setup
        policies        = [data.aws_iam_policy_document.database_setup[0].json]
      }
    } : {},
    local.own_control_plane ? {
      relay = {
        namespace       = local.namespace
        service_account = local.service_accounts.relay
        policies        = [data.aws_iam_policy_document.relay.json]
      }
    } : {},
    # The bundled monitoring's backends, each on its own bucket (monitoring.tf).
    {
      for k, b in local.monitoring_backends : b.service_account => {
        namespace       = local.monitoring_namespace
        service_account = b.service_account
        policies        = [data.aws_iam_policy_document.monitoring[k].json]
      }
    },
    var.ingress == null ? {} : {
      aws-load-balancer-controller = {
        namespace       = "kube-system"
        service_account = "aws-load-balancer-controller"
        # kubernetes-sigs/aws-load-balancer-controller v3.7.1, docs/install/iam_policy.json.
        policies = [file("${path.module}/policies/aws-load-balancer-controller.json")]
      }
    },
  )

  # The pods that call models.
  model_callers = toset(var.costing_worker ? ["data-plane-api", "data-plane-worker", "costing-worker"] : ["data-plane-api", "data-plane-worker"])
}

resource "aws_iam_role" "pods" {
  for_each = local.pod_identities

  name               = "${var.name}-${each.key}"
  description        = "${each.value.namespace}/${each.value.service_account} in EKS cluster ${local.cluster.name}, through Pod Identity"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_assume.json
  tags               = local.tags
}

# Pods of this cluster only.
data "aws_iam_policy_document" "pod_identity_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [local.cluster.arn]
    }
  }
}

resource "aws_iam_role_policy" "pods" {
  for_each = local.pod_identities

  name   = "${var.name}-${each.key}"
  role   = aws_iam_role.pods[each.key].id
  policy = data.aws_iam_policy_document.combined[each.key].json
}

data "aws_iam_policy_document" "combined" {
  for_each = local.pod_identities

  source_policy_documents = concat(
    each.value.policies,
    local.bedrock != null && contains(local.model_callers, each.key) ? [data.aws_iam_policy_document.bedrock[0].json] : [],
  )
}

resource "aws_eks_pod_identity_association" "pods" {
  for_each = local.pod_identities

  cluster_name    = local.cluster.name
  namespace       = each.value.namespace
  service_account = each.value.service_account
  role_arn        = aws_iam_role.pods[each.key].arn
  tags            = local.tags
}

# The files: S3 encrypts and decrypts each object with its workspace's key as the caller, so
# every reader and writer also uses the keys (tenant_keys_use, or tenant_keys_for_files).
data "aws_iam_policy_document" "files" {
  statement {
    sid       = "FilesBucket"
    actions   = ["s3:ListBucket"]
    resources = [local.files_bucket_arn]
  }
  statement {
    sid       = "FilesObjects"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"]
    resources = ["${local.files_bucket_arn}/*"]
  }
}

data "aws_iam_policy_document" "tenant_keys_use" {
  statement {
    sid       = "TenantKeysUse"
    actions   = ["kms:DescribeKey", "kms:Encrypt", "kms:Decrypt", "kms:GenerateDataKey"]
    resources = [local.key_arn_pattern]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/levelplane:keys"
      values   = [local.tenant_keys_prefix]
    }
  }
}

# Only what S3 does with the keys as its caller: the costing worker reads and writes files,
# and never encrypts anything itself.
data "aws_iam_policy_document" "tenant_keys_for_files" {
  statement {
    sid       = "TenantKeysForFiles"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
    resources = [local.key_arn_pattern]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/levelplane:keys"
      values   = [local.tenant_keys_prefix]
    }
  }
}

# The worker makes a key per workspace, rotates it, and at a purge disables it and schedules
# its deletion.
data "aws_iam_policy_document" "tenant_keys_manage" {
  statement {
    sid       = "TenantKeysCreate"
    actions   = ["kms:CreateKey"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/levelplane:keys"
      values   = [local.tenant_keys_prefix]
    }
    condition {
      test     = "ForAllValues:StringEquals"
      variable = "aws:TagKeys"
      values   = ["levelplane:keys", "levelplane:workspace"]
    }
  }
  # CreateKey with tags is also a TagResource. Only on keys that carry the tag already: on
  # any key, the worker could put the tag on one of the account's other keys and so gain
  # every right above over it (decrypt with it, disable it, delete it).
  statement {
    sid       = "TenantKeysTag"
    actions   = ["kms:TagResource"]
    resources = [local.key_arn_pattern]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/levelplane:keys"
      values   = [local.tenant_keys_prefix]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/levelplane:keys"
      values   = [local.tenant_keys_prefix]
    }
    condition {
      test     = "ForAllValues:StringEquals"
      variable = "aws:TagKeys"
      values   = ["levelplane:keys", "levelplane:workspace"]
    }
  }
  statement {
    sid       = "TenantKeysAliases"
    actions   = ["kms:CreateAlias"]
    resources = ["${local.alias_arn_pattern}/${local.tenant_keys_prefix}/*"]
  }
  statement {
    sid       = "ListAliases"
    actions   = ["kms:ListAliases"]
    resources = ["*"]
  }
  statement {
    sid = "TenantKeysManage"
    actions = [
      "kms:CreateAlias",
      "kms:EnableKeyRotation",
      "kms:GetKeyRotationStatus",
      "kms:ListKeyRotations",
      "kms:RotateKeyOnDemand",
      "kms:DisableKey",
      "kms:ScheduleKeyDeletion",
    ]
    resources = [local.key_arn_pattern]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/levelplane:keys"
      values   = [local.tenant_keys_prefix]
    }
  }
}

# Exchange signing: an asymmetric key per workspace's signing pair, made, used, disabled and
# deleted by the worker only.
data "aws_iam_policy_document" "exchange_signing" {
  statement {
    sid       = "ExchangeKeysCreate"
    actions   = ["kms:CreateKey"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/levelplane:keys"
      values   = [local.exchange_signing_prefix]
    }
    condition {
      test     = "ForAllValues:StringEquals"
      variable = "aws:TagKeys"
      values   = ["levelplane:keys", "levelplane:workspace"]
    }
  }
  # CreateKey with tags is also a TagResource. Only on keys that carry the tag already: on
  # any key, the worker could put the tag on one of the account's other keys and so gain
  # every right above over it (decrypt with it, disable it, delete it).
  statement {
    sid       = "ExchangeKeysTag"
    actions   = ["kms:TagResource"]
    resources = [local.key_arn_pattern]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/levelplane:keys"
      values   = [local.exchange_signing_prefix]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/levelplane:keys"
      values   = [local.exchange_signing_prefix]
    }
    condition {
      test     = "ForAllValues:StringEquals"
      variable = "aws:TagKeys"
      values   = ["levelplane:keys", "levelplane:workspace"]
    }
  }
  statement {
    sid       = "ExchangeKeysAliases"
    actions   = ["kms:CreateAlias"]
    resources = ["${local.alias_arn_pattern}/${local.exchange_signing_prefix}/*"]
  }
  statement {
    sid = "ExchangeKeysUse"
    actions = [
      "kms:CreateAlias",
      "kms:DescribeKey",
      "kms:GetPublicKey",
      "kms:Sign",
      "kms:ListResourceTags",
      "kms:DisableKey",
      "kms:ScheduleKeyDeletion",
    ]
    resources = [local.key_arn_pattern]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/levelplane:keys"
      values   = [local.exchange_signing_prefix]
    }
  }
}

# Claude through cross-region inference profiles of the geography, and the foundation models
# they route to in any of its regions. The account subscribes to each model once, through AWS
# Marketplace, on the first call of someone allowed to (README): never these pods.
data "aws_iam_policy_document" "bedrock" {
  count = local.bedrock == null ? 0 : 1

  statement {
    sid     = "Bedrock"
    actions = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"]
    resources = [
      "arn:${local.partition}:bedrock:${local.region}:${local.account_id}:inference-profile/${local.bedrock.geography}.anthropic.*",
      "arn:${local.partition}:bedrock:*::foundation-model/anthropic.*",
    ]
  }
}

# The relay's chunks: ciphertext encrypted to keys the relay never holds, under the
# bucket's own encryption, under one prefix.
data "aws_iam_policy_document" "relay" {
  statement {
    sid       = "RelayList"
    actions   = ["s3:ListBucket"]
    resources = [local.files_bucket_arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${local.relay_prefix}*"]
    }
  }
  statement {
    sid       = "RelayObjects"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"]
    resources = ["${local.files_bucket_arn}/${local.relay_prefix}*"]
  }
}

data "aws_iam_policy_document" "external_secrets" {
  statement {
    sid       = "ChartSecrets"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = [for s in aws_secretsmanager_secret.this : s.arn]
  }
}

# RDS's master user, for the Job that creates the apps' users, and for nothing else in the
# cluster: External Secrets can't read it, so it never becomes a Kubernetes Secret.
data "aws_iam_policy_document" "database_setup" {
  count = var.database.create ? 1 : 0

  statement {
    sid       = "MasterUser"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_db_instance.this[0].master_user_secret[0].secret_arn]
  }
}
