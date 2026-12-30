# EphemeralCiBackup (CDK): off-box snapshot bucket and its put-only writer key
# (law-off-box-backups-are-private-and-write-only).

resource "aws_s3_bucket" "snapshot" {
  bucket = var.physical_ids["snapshot_bucket_name"]
}

resource "aws_s3_bucket_versioning" "snapshot" {
  bucket = aws_s3_bucket.snapshot.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "snapshot" {
  bucket = aws_s3_bucket.snapshot.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "snapshot" {
  bucket                  = aws_s3_bucket.snapshot.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "snapshot" {
  bucket = aws_s3_bucket.snapshot.id

  rule {
    id     = var.physical_ids["snapshot_lifecycle_rule_id"]
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }

  # Control store snapshots, by kind: hourly for 7 days, daily for 90. Their sums and runs are
  # uploaded first, so they expire a day after them. latest/ never expires; only the copies it
  # replaced do. A bucket has one lifecycle configuration, so these rules live here and
  # nowhere else.
  dynamic "rule" {
    for_each = {
      "hourly/"       = 7
      "hourly-chain/" = 8
      "daily/"        = 90
      "daily-chain/"  = 91
    }

    content {
      id     = "expire-${rule.key}"
      status = "Enabled"

      filter {
        prefix = rule.key
      }

      expiration {
        days = rule.value
      }

      noncurrent_version_expiration {
        noncurrent_days = 7
      }
    }
  }

  rule {
    id     = "replaced-latest"
    status = "Enabled"

    filter {
      prefix = "latest/"
    }

    noncurrent_version_expiration {
      noncurrent_days = 7
    }
  }

  # The one-active lock (lease.tf) is rewritten every minute. Its current version
  # never expires.
  rule {
    id     = "replaced-lease"
    status = "Enabled"

    filter {
      prefix = "lease/"
    }

    noncurrent_version_expiration {
      noncurrent_days = 1
    }
  }

  depends_on = [aws_s3_bucket_versioning.snapshot]
}

resource "aws_s3_bucket_policy" "snapshot" {
  bucket = aws_s3_bucket.snapshot.id
  policy = templatefile("${path.module}/policies/snapshot-bucket.policy.json.tftpl", {
    snapshot_bucket_arn = aws_s3_bucket.snapshot.arn
  })
}

resource "aws_iam_user" "backup_writer" {
  name                 = var.physical_ids["backup_writer_user_name"]
  permissions_boundary = local.permissions_boundary_arn
}

resource "aws_iam_user_policy" "backup_writer" {
  name = "WriterDefaultPolicyDC585BCE"
  user = aws_iam_user.backup_writer.name
  policy = templatefile("${path.module}/policies/backup-writer.policy.json.tftpl", {
    snapshot_bucket_arn = aws_s3_bucket.snapshot.arn
  })
}

# The writer's access key (WriterKey) is deliberately not managed: Terraform
# cannot import an access key, and its secret exists only inside the secret
# below. The key stays as it is, retained when the stack is deleted.
#
# The secret's value (the key pair and bucket name) is not managed either, so
# Terraform never holds the secret access key.
resource "aws_secretsmanager_secret" "backup_writer_key" {
  description = "Put-only access key for the Spira snapshot bucket (lc-backup.env)"
  name        = var.physical_ids["backup_secret_name"]

  # Provider-side deletion/replication settings with no API read-back: an
  # imported secret always shows them as additions, which would make the
  # adoption plan non-zero.
  lifecycle {
    ignore_changes = [recovery_window_in_days, force_overwrite_replica_secret]
  }
}
