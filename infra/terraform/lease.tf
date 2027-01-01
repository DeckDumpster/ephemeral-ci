# Spira's one-active lock (sp-gx8vrt): one object in the snapshot bucket that
# says which installation is active. Design:
# wiki/projects/spira/designs/one-active-installation-v2-2026-12-28.md.
#
# The backup writer may only upload (law-off-box-backups-are-private-and-write-only),
# so the lock has a user of its own that may get and put that object and nothing
# else. Its access key and the secret's value are made outside Terraform. Only
# spira-concierge reads the secret; that grant is declared in bootstrap-identity.
# Replaced versions expire after a day (backup.tf).

resource "aws_iam_user" "lease" {
  name                 = "spira-lease"
  permissions_boundary = local.permissions_boundary_arn

  tags = {
    terraform-deploy-boundary = "true"
  }
}

resource "aws_iam_user_policy" "lease" {
  name = "LeaseReadWrite"
  user = aws_iam_user.lease.name
  policy = templatefile("${path.module}/policies/lease.policy.json.tftpl", {
    lease_object_arn = "${aws_s3_bucket.snapshot.arn}/lease/${var.spira_instance}.json"
  })
}

resource "aws_secretsmanager_secret" "lease_key" {
  description = "Get-and-put access key for Spira's one-active lock"
  name        = "spira/lease/key"
}
