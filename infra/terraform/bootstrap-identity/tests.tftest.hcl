variables {
  import_enabled     = false
  backup_secret_name = "backup-secret"
}

mock_provider "aws" {
  mock_resource "aws_iam_user" {
    defaults = { arn = "arn:aws:iam::189923011121:user/cdk-bootstrap" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::189923011121:role/cdk-bootstrap-admin" }
  }
  mock_data "aws_secretsmanager_secret" {
    defaults = { arn = "arn:aws:secretsmanager:us-west-2:189923011121:secret:mock-AbCdEf" }
  }
}

run "admin_role_requires_mfa_and_one_hour" {
  command = apply

  assert {
    condition     = aws_iam_role.bootstrap_admin.max_session_duration == 3600
    error_message = "the bootstrap admin session is one hour"
  }

  assert {
    condition     = strcontains(aws_iam_role.bootstrap_admin.assume_role_policy, "aws:MultiFactorAuthPresent")
    error_message = "the bootstrap admin role must require MFA"
  }
}

run "user_can_only_assume_the_role" {
  command = apply

  assert {
    condition     = strcontains(aws_iam_user_policy.bootstrap.policy, "sts:AssumeRole") && !strcontains(aws_iam_user_policy.bootstrap.policy, "\"*\"")
    error_message = "the bootstrap user's whole permission set is sts:AssumeRole on the admin role"
  }
}

run "concierge_grants_read_only_the_named_secrets" {
  command = apply

  override_data {
    target = data.aws_secretsmanager_secret.backup_writer_key
    values = { arn = "arn:aws:secretsmanager:us-west-2:189923011121:secret:backup-AAAAAA" }
  }
  override_data {
    target = data.aws_secretsmanager_secret.session_lake_writer_key
    values = { arn = "arn:aws:secretsmanager:us-west-2:189923011121:secret:writer-BBBBBB" }
  }
  override_data {
    target = data.aws_secretsmanager_secret.session_lake_reader_key
    values = { arn = "arn:aws:secretsmanager:us-west-2:189923011121:secret:reader-CCCCCC" }
  }

  override_data {
    target = data.aws_secretsmanager_secret.lease_key
    values = { arn = "arn:aws:secretsmanager:us-west-2:189923011121:secret:lease-DDDDDD" }
  }

  assert {
    condition = jsondecode(aws_iam_role_policy.concierge_lease_secret_read.policy).Statement == [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      Resource = "arn:aws:secretsmanager:us-west-2:189923011121:secret:lease-DDDDDD"
    }]
    error_message = "LeaseSecretRead allows only GetSecretValue and DescribeSecret on the lock's secret"
  }

  assert {
    condition = jsondecode(aws_iam_role_policy.concierge_session_lake_secret_read.policy).Statement == [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      Resource = ["arn:aws:secretsmanager:us-west-2:189923011121:secret:writer-BBBBBB", "arn:aws:secretsmanager:us-west-2:189923011121:secret:reader-CCCCCC"]
    }]
    error_message = "SessionLakeSecretRead allows only GetSecretValue and DescribeSecret on the two session-lake secrets"
  }

  assert {
    condition = jsondecode(aws_iam_role_policy.concierge_secret_read.policy).Statement == [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      Resource = "arn:aws:secretsmanager:us-west-2:189923011121:secret:backup-AAAAAA"
    }]
    error_message = "ConciergeRolePolicy50292239 allows only GetSecretValue and DescribeSecret on the backup writer's secret"
  }
}
