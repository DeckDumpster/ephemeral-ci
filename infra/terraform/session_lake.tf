# Session lake (sp-noa1xr): the private bucket Spira's uploader writes finished
# session transcripts and job records into, and the lake tool reads. Design:
# wiki/projects/spira/designs/session-lake-and-test-corpus-2026-12-17.md.
#
# Layout: sessions/repo=<repo>/date=<day>/<job>/... and jobs/date=<day>/<job>.json.
# No expiry rule: files are kept indefinitely to begin with.
#
# The writer and the reader are IAM users with a stored key in a secret, like
# the backup writer (backup.tf): both are used unattended from the Spira
# machine, and nothing there can assume a role without MFA. Their access keys
# and the secrets' values are made outside Terraform. Only spira-concierge
# reads the secrets. Nothing here can delete from or change the bucket; that
# stays behind spira-concierge with MFA (terraform-deploy).

locals {
  session_lake_bucket = "spira-session-lake-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket" "session_lake" {
  bucket = local.session_lake_bucket
}

resource "aws_s3_bucket_versioning" "session_lake" {
  bucket = aws_s3_bucket.session_lake.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "session_lake" {
  bucket = aws_s3_bucket.session_lake.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "session_lake" {
  bucket                  = aws_s3_bucket.session_lake.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_policy" "session_lake" {
  bucket = aws_s3_bucket.session_lake.id
  policy = templatefile("${path.module}/policies/testenv-resume-bucket.policy.json.tftpl", {
    bucket_arn = aws_s3_bucket.session_lake.arn
  })
}

resource "aws_iam_user" "session_lake_writer" {
  name                 = "spira-session-lake-writer"
  permissions_boundary = local.permissions_boundary_arn
}

resource "aws_iam_user_policy" "session_lake_writer" {
  name = "SessionLakeWrite"
  user = aws_iam_user.session_lake_writer.name
  policy = templatefile("${path.module}/policies/session-lake-writer.policy.json.tftpl", {
    bucket_arn = aws_s3_bucket.session_lake.arn
  })
}

resource "aws_iam_user" "session_lake_reader" {
  name                 = "spira-session-lake-reader"
  permissions_boundary = local.permissions_boundary_arn
}

resource "aws_iam_user_policy" "session_lake_reader" {
  name = "SessionLakeRead"
  user = aws_iam_user.session_lake_reader.name
  policy = templatefile("${path.module}/policies/session-lake-reader.policy.json.tftpl", {
    bucket_arn = aws_s3_bucket.session_lake.arn
  })
}

# Metadata only: the access keys and the secrets' values are made outside
# Terraform when the Concierge applies.
resource "aws_secretsmanager_secret" "session_lake_writer_key" {
  description = "Put-only access key for the session lake bucket"
  name        = "spira/session-lake/writer-key"
}

resource "aws_secretsmanager_secret" "session_lake_reader_key" {
  description = "List-and-read access key for the session lake bucket"
  name        = "spira/session-lake/reader-key"
}

resource "aws_iam_role_policy" "concierge_session_lake_secret_read" {
  name = "SessionLakeSecretRead"
  role = "spira-concierge"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      Resource = [aws_secretsmanager_secret.session_lake_writer_key.arn, aws_secretsmanager_secret.session_lake_reader_key.arn]
    }]
  })
}
