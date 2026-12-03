# The files bucket. Each workspace's objects are under its own prefix, encrypted by S3 with
# that workspace's key in AWS KMS, which the data plane names on every write: once the key is
# disabled (the workspace purged), its objects can't be read, backups and old versions
# included.

locals {
  files_bucket     = var.files.create ? aws_s3_bucket.files[0].bucket : var.files.bucket
  files_bucket_arn = "arn:${local.partition}:s3:::${local.files_bucket}"
  relay_prefix     = "cell/relay/"
}

resource "aws_s3_bucket" "files" {
  count = var.files.create ? 1 : 0

  bucket        = var.files.bucket
  bucket_prefix = var.files.bucket == null ? "${var.name}-files-" : null
  # Holds your people's files: deleting a bucket that has any fails unless this is set.
  force_destroy = var.files.force_destroy
  tags          = local.tags
}

resource "aws_s3_bucket_public_access_block" "files" {
  count = var.files.create ? 1 : 0

  bucket                  = aws_s3_bucket.files[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "files" {
  count = var.files.create ? 1 : 0

  bucket = aws_s3_bucket.files[0].id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# Files are never overwritten, so a version is kept only for a deleted object: restorable
# for soft_delete_days, like the database's backups.
resource "aws_s3_bucket_versioning" "files" {
  count = var.files.create ? 1 : 0

  bucket = aws_s3_bucket.files[0].id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "files" {
  count = var.files.create ? 1 : 0

  bucket = aws_s3_bucket.files[0].id

  rule {
    id     = "deleted-objects"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = var.files.soft_delete_days
    }
    expiration {
      expired_object_delete_marker = true
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }

  # A relay chunk is written before its envelope commits: one whose upload never committed
  # is named by nothing, and goes at this age.
  dynamic "rule" {
    for_each = local.own_control_plane ? [1] : []
    content {
      id     = "unposted-relay-chunks"
      status = "Enabled"
      filter {
        prefix = local.relay_prefix
      }
      expiration {
        days = 40
      }
    }
  }

  depends_on = [aws_s3_bucket_versioning.files]
}

resource "aws_s3_bucket_policy" "files" {
  count = var.files.create ? 1 : 0

  bucket = aws_s3_bucket.files[0].id
  policy = data.aws_iam_policy_document.files_bucket[0].json

  depends_on = [aws_s3_bucket_public_access_block.files]
}

data "aws_iam_policy_document" "files_bucket" {
  count = var.files.create ? 1 : 0

  statement {
    sid     = "TLSOnly"
    effect  = "Deny"
    actions = ["s3:*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    resources = [aws_s3_bucket.files[0].arn, "${aws_s3_bucket.files[0].arn}/*"]
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}
