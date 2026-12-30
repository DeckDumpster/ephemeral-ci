# BootstrapIdentity (CDK): the one identity that exists before anything else.
#
# This is its own root, run as cdk-bootstrap-admin rather than terraform-deploy:
# the role it manages is AdministratorAccess, so letting the deploy role edit
# it would hand terraform-deploy admin. Run it from an MFA session of the
# cdk-bootstrap user's role (the shape README.md in infra/ describes), with
# credentials in the environment or AWS_PROFILE; there is no assume_role here.

terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Bucket comes from the TerraformBootstrap StateBucketName output:
  #   terraform init -backend-config="bucket=<StateBucketName>"
  backend "s3" {
    key          = "ephemeral-ci/infra/bootstrap-identity/terraform.tfstate"
    region       = "us-west-2"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region              = "us-west-2"
  allowed_account_ids = ["189923011121"]
}

# The user holds the long-lived access key (created in the console, kept in
# pass) and may do one thing: assume the admin role. No access key is managed.
resource "aws_iam_user" "bootstrap" {
  name = "cdk-bootstrap"
}

resource "aws_iam_role" "bootstrap_admin" {
  name        = "cdk-bootstrap-admin"
  description = "Admin for cdk bootstrap and cdk deploy. One-hour sessions, MFA required, assumable only by the cdk-bootstrap user."

  max_session_duration = 3600

  assume_role_policy = templatefile("${path.module}/policies/bootstrap-admin-role.assume.json.tftpl", {
    bootstrap_user_arn = aws_iam_user.bootstrap.arn
  })
}

resource "aws_iam_role_policy_attachment" "bootstrap_admin" {
  role       = aws_iam_role.bootstrap_admin.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

resource "aws_iam_user_policy" "bootstrap" {
  name = "BootstrapUserDefaultPolicy59B531F4"
  user = aws_iam_user.bootstrap.name

  policy = templatefile("${path.module}/policies/bootstrap-user.policy.json.tftpl", {
    admin_role_arn = aws_iam_role.bootstrap_admin.arn
  })
}

# spira-concierge is the existing role the Concierge runs as. Its inline
# policies are declared here and not in infra/terraform, because terraform-deploy
# is refused any write to that role (DenyIamWritesOnGuards).
data "aws_secretsmanager_secret" "backup_writer_key" {
  name = var.backup_secret_name
}

data "aws_secretsmanager_secret" "session_lake_writer_key" {
  name = "spira/session-lake/writer-key"
}

data "aws_secretsmanager_secret" "session_lake_reader_key" {
  name = "spira/session-lake/reader-key"
}

data "aws_secretsmanager_secret" "lease_key" {
  name = "spira/lease/key"
}

resource "aws_iam_role_policy" "concierge_secret_read" {
  name = "ConciergeRolePolicy50292239"
  role = "spira-concierge"
  policy = templatefile("${path.module}/policies/concierge-secret-read.policy.json.tftpl", {
    writer_secret_arn = data.aws_secretsmanager_secret.backup_writer_key.arn
  })
}

resource "aws_iam_role_policy" "concierge_session_lake_secret_read" {
  name = "SessionLakeSecretRead"
  role = "spira-concierge"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      Resource = [data.aws_secretsmanager_secret.session_lake_writer_key.arn, data.aws_secretsmanager_secret.session_lake_reader_key.arn]
    }]
  })
}

resource "aws_iam_role_policy" "concierge_lease_secret_read" {
  name = "LeaseSecretRead"
  role = "spira-concierge"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      Resource = data.aws_secretsmanager_secret.lease_key.arn
    }]
  })
}

import {
  for_each = local.import
  to       = aws_iam_user.bootstrap
  id       = "cdk-bootstrap"
}

import {
  for_each = local.import
  to       = aws_iam_role.bootstrap_admin
  id       = "cdk-bootstrap-admin"
}

import {
  for_each = local.import
  to       = aws_iam_role_policy_attachment.bootstrap_admin
  id       = "cdk-bootstrap-admin/arn:aws:iam::aws:policy/AdministratorAccess"
}

import {
  for_each = local.import
  to       = aws_iam_user_policy.bootstrap
  id       = "cdk-bootstrap:BootstrapUserDefaultPolicy59B531F4"
}

import {
  for_each = local.import
  to       = aws_iam_role_policy.concierge_secret_read
  id       = "spira-concierge:ConciergeRolePolicy50292239"
}

import {
  for_each = local.import
  to       = aws_iam_role_policy.concierge_session_lake_secret_read
  id       = "spira-concierge:SessionLakeSecretRead"
}

output "BootstrapUserName" {
  value = aws_iam_user.bootstrap.name
}

output "BootstrapRoleArn" {
  value = aws_iam_role.bootstrap_admin.arn
}

variable "backup_secret_name" {
  description = "Name of the backup writer's secret (physical_ids.backup_secret_name in infra/terraform/physical_ids.auto.tfvars.json)."
  type        = string
}

variable "import_enabled" {
  description = "Adopt the BootstrapIdentity stack's resources. Tests turn it off: a mocked provider cannot import."
  type        = bool
  default     = true
}

locals {
  import = var.import_enabled ? toset(["adopt"]) : toset([])
}
