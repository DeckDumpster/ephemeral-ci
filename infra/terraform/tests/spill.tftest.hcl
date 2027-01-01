# Offline: the AWS provider is mocked (apply runs against the mock), so this checks the shape the CDK stacks
# had, not the account. The account is checked by `terraform plan` showing no
# changes after the imports (scripts/discover-ids.sh, README.md).

mock_provider "aws" {
  mock_resource "aws_launch_template" {
    defaults = { id = "lt-0123456789abcdef0" }
  }
  mock_resource "aws_ssm_document" {
    defaults = {}
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::189923011121:role/mock" }
  }
  mock_resource "aws_iam_openid_connect_provider" {
    defaults = { arn = "arn:aws:iam::189923011121:oidc-provider/token.actions.githubusercontent.com" }
  }
  mock_resource "aws_s3_bucket" {
    defaults = { arn = "arn:aws:s3:::mock-bucket" }
  }
  mock_resource "aws_secretsmanager_secret" {
    defaults = { arn = "arn:aws:secretsmanager:us-west-2:189923011121:secret:mock-AbCdEf" }
  }
  mock_resource "aws_iam_user" {
    defaults = { arn = "arn:aws:iam::189923011121:user/mock" }
  }
  mock_resource "aws_iam_policy" {
    defaults = { arn = "arn:aws:iam::189923011121:policy/mock" }
  }
  mock_resource "aws_subnet" {
    defaults = { id = "subnet-0123456789abcdef0" }
  }
}

variables {
  import_enabled  = false
  deploy_role_arn = "arn:aws:iam::189923011121:role/terraform-deploy"
  physical_ids = {
    vpc                         = "vpc-0"
    subnet_a                    = "subnet-a"
    subnet_b                    = "subnet-b"
    subnet_c                    = "subnet-c"
    igw                         = "igw-0"
    route_table                 = "rtb-0"
    security_group              = "sg-0"
    launch_template             = "lt-0"
    instance_role_name          = "EphemeralCiSpill-InstanceRole-X"
    deliver_document_name       = "EphemeralCiSpill-Deliver-X"
    diagnose_document_name      = "EphemeralCiSpill-Diagnose-X"
    staging_bucket_name         = "mock-staging"
    staging_lifecycle_rule_id   = "rule"
    round_spill_user_policy_arn = "arn:aws:iam::189923011121:policy/RoundSpillPolicy-X"
    budget_name                 = "budget-X"
    snapshot_bucket_name        = "mock-snapshots"
    snapshot_lifecycle_rule_id  = "rule"
    backup_writer_user_name     = "writer-X"
    backup_secret_arn           = "arn:aws:secretsmanager:us-west-2:189923011121:secret:mock-AbCdEf"
    backup_secret_name          = "mock"
  }
}

run "launch_template_requires_imdsv2" {
  command = apply

  assert {
    condition     = aws_launch_template.spill.metadata_options[0].http_tokens == "required"
    error_message = "the spill launch template must require IMDSv2"
  }
}

run "security_group_has_no_ingress" {
  command = apply

  assert {
    condition     = length(aws_security_group.spill.ingress) == 0
    error_message = "the spill security group takes no inbound traffic"
  }
}

run "three_public_subnets_in_three_zones" {
  command = apply

  assert {
    condition     = length(distinct([for s in aws_subnet.public : s.availability_zone])) == 3
    error_message = "the spill subnets must span three availability zones"
  }
}

run "oidc_trust_policies_pin_the_audience" {
  command = apply

  assert {
    condition = alltrue([
      for r in [aws_iam_role.spill, aws_iam_role.ami_build, aws_iam_role.ci_test] :
      strcontains(r.assume_role_policy, "token.actions.githubusercontent.com:aud")
    ])
    error_message = "every OIDC role must pin aud"
  }

  assert {
    condition     = !strcontains(aws_iam_role.ami_build.assume_role_policy, "pull_request") && strcontains(aws_iam_role.ami_build.assume_role_policy, "ref:refs/heads/main")
    error_message = "the AMI build role is assumable from main only"
  }

  assert {
    condition     = strcontains(aws_iam_role.ami_build.assume_role_policy, "spira@1358347130:ref:refs/heads/spira-round-candidate/*")
    error_message = "the AMI build role must trust spira's spira-round-candidate/* branches"
  }

  assert {
    condition = length(regexall("spira@1358347130:ref:[^\"]*", aws_iam_role.ami_build.assume_role_policy)) == 2 && alltrue([
      for m in regexall("spira@1358347130:ref:[^\"]*", aws_iam_role.ami_build.assume_role_policy) :
      contains(["spira@1358347130:ref:refs/heads/main", "spira@1358347130:ref:refs/heads/spira-round-candidate/*"], m)
    ])
    error_message = "no spira ref other than main and spira-round-candidate/* may be trusted"
  }
}

run "buckets_are_private" {
  command = apply

  assert {
    condition     = aws_s3_bucket_public_access_block.snapshot.block_public_acls && aws_s3_bucket_public_access_block.snapshot.restrict_public_buckets
    error_message = "the snapshot bucket must block public access"
  }

  assert {
    condition     = aws_s3_bucket_versioning.snapshot.versioning_configuration[0].status == "Enabled"
    error_message = "the snapshot bucket must be versioned"
  }
}

run "backup_writer_is_put_only" {
  command = apply

  assert {
    condition     = strcontains(aws_iam_user_policy.backup_writer.policy, "s3:PutObject") && !strcontains(aws_iam_user_policy.backup_writer.policy, "s3:Get")
    error_message = "the backup writer may put objects and nothing else"
  }
}

run "spill_scripts_read_ids_from_ssm_parameters" {
  command = apply

  assert {
    condition = toset(keys(aws_ssm_parameter.spill)) == toset([
      "SubnetIds", "SecurityGroupId", "LaunchTemplateId", "LaunchTemplateName",
      "InstanceProfileName", "DeliverDocumentName", "DiagnoseDocumentName",
      "LabJoinDocumentName", "LabImagePrepDocumentName",
    ])
    error_message = "every id the spill scripts read must be an SSM parameter"
  }

  assert {
    condition     = alltrue([for p in aws_ssm_parameter.spill : startswith(p.name, "/ephemeral-ci/spill/")])
    error_message = "the parameters live under /ephemeral-ci/spill/ and nowhere else"
  }

  assert {
    condition     = aws_ssm_parameter.lab_image.name == "/ephemeral-ci/spill/LabImageId"
    error_message = "lab-launch reads its image from /ephemeral-ci/spill/LabImageId"
  }

  assert {
    condition = alltrue([
      for r in [aws_iam_role_policy.spill, aws_iam_role_policy.ami_build] :
      strcontains(r.policy, "ssm:GetParametersByPath") && strcontains(r.policy, "parameter/ephemeral-ci/spill/*")
    ])
    error_message = "the spill and ami-build roles may read the spill parameters"
  }
}

run "every_managed_principal_carries_the_deploy_boundary" {
  command = apply

  assert {
    condition = alltrue([
      for p in [
        aws_iam_role.instance, aws_iam_role.spill, aws_iam_role.ami_build, aws_iam_role.ci_test,
        aws_iam_user.round_spill, aws_iam_user.backup_writer,
        aws_iam_user.session_lake_writer, aws_iam_user.session_lake_reader, aws_iam_user.lease,
      ] : p.permissions_boundary == "arn:aws:iam::189923011121:policy/terraform-deploy-boundary"
    ])
    error_message = "terraform-deploy may write a role or user only while it carries terraform-deploy-boundary"
  }
}

# terraform-deploy-boundary (lib/terraform-bootstrap-stack.ts) allows "*" and denies
# the iam write verbs and sts:AssumeRole on terraform-deploy. A policy is therefore
# unchanged by the boundary exactly when it grants none of those.
run "boundary_cuts_nothing_the_policies_grant" {
  command = apply

  assert {
    condition = alltrue([
      for d in [
        aws_iam_role_policy.spill.policy, aws_iam_role_policy.ami_build.policy,
        aws_iam_role_policy.ci_test.policy, aws_iam_policy.round_spill.policy,
        aws_iam_user_policy.backup_writer.policy,
        aws_iam_user_policy.session_lake_writer.policy, aws_iam_user_policy.session_lake_reader.policy,
        aws_iam_user_policy.lease.policy,
        ] : alltrue([
          for st in jsondecode(d).Statement : st.Effect != "Allow" || alltrue([
            for a in flatten([try(st.Action, [])]) :
            !can(regex("^(\\*|iam:\\*|iam:(Create|Put|Attach|Detach|Update|Delete|Add|Remove|Set|Tag|Untag).*|sts:(\\*|AssumeRole))$", a))
          ])
      ])
    ])
    error_message = "a granted action falls under the boundary's deny: the boundary would cut it"
  }
}

run "root_volume_leaves_the_verify_floor_free" {
  command = plan

  assert {
    condition     = aws_launch_template.spill.block_device_mappings[0].ebs[0].volume_size == 100
    error_message = "root volume must be floor (60) + AMI used (25) + margin (15) = 100 GiB; see locals in spill.tf"
  }
}

run "testenv_resume_store_is_private_and_expires_in_seven_days" {
  command = apply

  assert {
    condition     = aws_s3_bucket_public_access_block.testenv_resume.block_public_acls && aws_s3_bucket_public_access_block.testenv_resume.restrict_public_buckets
    error_message = "the resume bucket must block public access"
  }

  assert {
    condition     = one(aws_s3_bucket_lifecycle_configuration.testenv_resume.rule).expiration[0].days == 7 && one(one(aws_s3_bucket_lifecycle_configuration.testenv_resume.rule).filter).prefix == "resume/"
    error_message = "resume/ objects must expire after seven days"
  }

  assert {
    condition = alltrue([
      for st in jsondecode(aws_iam_role_policy.instance_testenv_resume.policy).Statement :
      alltrue([for r in flatten([st.Resource]) : endswith(r, "/resume/*") || st.Action == "s3:ListBucket"])
    ])
    error_message = "the instance role may touch only resume/ in the resume bucket"
  }
}

# jsonencode sorts keys, so these compare whole statements: an extra action,
# resource or condition fails them as surely as a missing one.
run "spill_role_launches_a_lab_instance" {
  command = apply

  assert {
    condition = contains(
      [for st in jsondecode(aws_iam_role_policy.spill.policy).Statement : jsonencode(st)],
      jsonencode({
        Action = "ec2:RunInstances"
        Condition = {
          StringEquals = { "aws:RequestTag/spill:owner" = "ephemeral-ci" }
          Null         = { "aws:RequestTag/ephemeral-ci:lab" = "false" }
          StringLike   = { "ec2:InstanceType" = ["m7i.*", "c7i.*", "c8i.*"] }
        }
        Effect   = "Allow"
        Resource = "arn:aws:ec2:us-west-2:189923011121:instance/*"
      })
    )
    error_message = "the spill role must launch an ephemeral-ci:lab instance in m7i, c7i or c8i"
  }

  assert {
    condition = contains(
      [for st in jsondecode(aws_iam_role_policy.spill.policy).Statement : jsonencode(st)],
      jsonencode({
        Action = "ec2:RunInstances"
        Condition = {
          StringEquals = { "aws:RequestTag/spill:owner" = "ephemeral-ci" }
          Null         = { "aws:RequestTag/ephemeral-ci:vmtoken" = "false" }
          StringLike   = { "ec2:InstanceType" = ["c7i.*", "c8i.*"] }
        }
        Effect   = "Allow"
        Resource = "arn:aws:ec2:us-west-2:189923011121:instance/*"
      })
    )
    error_message = "the runner launch statement (vmtoken, c7i/c8i) must be unchanged"
  }
}

run "spill_role_waits_for_a_lab_to_join" {
  command = apply

  assert {
    condition = alltrue([
      for want in [
        jsonencode({ Action = "ssm:SendCommand", Effect = "Allow", Resource = "arn:aws:ssm:us-west-2:189923011121:document/ephemeral-ci-lab-join" }),
        jsonencode({ Action = "ec2:DescribeInstanceStatus", Effect = "Allow", Resource = "*" }),
      ] : contains([for st in jsondecode(aws_iam_role_policy.spill.policy).Statement : jsonencode(st)], want)
    ])
    error_message = "the spill role must send the lab-join document and read instance status"
  }
}

run "spill_role_images_a_lab_and_prunes_only_lab_images" {
  command = apply

  assert {
    condition = alltrue([
      for want in [
        jsonencode({ Action = "ssm:SendCommand", Effect = "Allow", Resource = "arn:aws:ssm:us-west-2:189923011121:document/ephemeral-ci-lab-image-prep" }),
        jsonencode({
          Action    = ["ec2:CreateImage", "ec2:StopInstances"]
          Condition = { Null = { "aws:ResourceTag/ephemeral-ci:lab" = "false" } }
          Effect    = "Allow"
          Resource  = "arn:aws:ec2:us-west-2:189923011121:instance/*"
        }),
        jsonencode({
          Action    = "ec2:CreateImage"
          Condition = { "ForAllValues:StringEquals" = { "aws:TagKeys" = ["ephemeral-ci:lab-image", "Name"] }, StringEquals = { "aws:RequestTag/ephemeral-ci:lab-image" = "true" } }
          Effect    = "Allow"
          Resource  = ["arn:aws:ec2:us-west-2::image/*", "arn:aws:ec2:us-west-2::snapshot/*"]
        }),
        jsonencode({
          Action    = "ec2:CreateTags"
          Condition = { "ForAllValues:StringEquals" = { "aws:TagKeys" = ["ephemeral-ci:lab-image", "Name"] }, StringEquals = { "ec2:CreateAction" = "CreateImage" } }
          Effect    = "Allow"
          Resource  = ["arn:aws:ec2:us-west-2::image/*", "arn:aws:ec2:us-west-2::snapshot/*"]
        }),
        jsonencode({
          Action    = ["ec2:DeregisterImage", "ec2:DeleteSnapshot"]
          Condition = { StringEquals = { "aws:ResourceTag/ephemeral-ci:lab-image" = "true" } }
          Effect    = "Allow"
          Resource  = ["arn:aws:ec2:us-west-2::image/*", "arn:aws:ec2:us-west-2::snapshot/*"]
        }),
        jsonencode({ Action = "ec2:DescribeSnapshots", Effect = "Allow", Resource = "*" }),
      ] : contains([for st in jsondecode(aws_iam_role_policy.spill.policy).Statement : jsonencode(st)], want)
    ])
    error_message = "the spill role must image only labs and remove only lab images and snapshots"
  }

  assert {
    condition = [
      for st in jsondecode(aws_iam_role_policy.spill.policy).Statement : jsonencode(st)
      if contains(flatten([st.Action]), "ssm:PutParameter")
      ] == [jsonencode({
        Action   = "ssm:PutParameter"
        Effect   = "Allow"
        Resource = "arn:aws:ssm:us-west-2:189923011121:parameter/ephemeral-ci/spill/LabImageId"
    })]
    error_message = "the spill role may write the LabImageId parameter and no other"
  }
}

run "spill_role_reads_only_canonicals_ubuntu_image_parameter" {
  command = apply

  assert {
    condition = [
      for st in jsondecode(aws_iam_role_policy.spill.policy).Statement : jsonencode(st)
      if anytrue([for a in flatten([st.Action]) : contains(["ssm:GetParameter", "ssm:GetParameters"], a)])
      ] == [jsonencode({
        Action = ["ssm:GetParameters", "ssm:GetParameter"]
        Effect = "Allow"
        Resource = [
          "arn:aws:ssm:us-west-2::parameter/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id",
          "arn:aws:ssm:us-west-2::parameter/aws/service/canonical/ubuntu/server/26.04/stable/current/amd64/hvm/ebs-gp3/ami-id",
        ]
    })]
    error_message = "the spill role may get Canonical's Ubuntu 24.04 and 26.04 image parameters and no other"
  }
}

run "ami_build_role_reads_round_instance_console" {
  command = apply

  assert {
    condition = anytrue([
      for st in jsondecode(aws_iam_role_policy.ami_build.policy).Statement :
      st.Effect == "Allow" && contains(flatten([st.Action]), "ec2:GetConsoleOutput") &&
      contains(flatten([try(st.Condition.StringEquals["ec2:ResourceTag/spill:owner"], [])]), "round")
    ])
    error_message = "the AMI build role must read the console output of spill:owner=round instances"
  }
}

run "session_lake_is_private_encrypted_and_versioned" {
  command = apply

  assert {
    condition = alltrue([for k in ["block_public_acls", "block_public_policy", "ignore_public_acls", "restrict_public_buckets"] :
    aws_s3_bucket_public_access_block.session_lake[k]])
    error_message = "the session lake must block all four kinds of public access"
  }

  assert {
    condition     = one(one(aws_s3_bucket_server_side_encryption_configuration.session_lake.rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256"
    error_message = "the session lake must be encrypted"
  }

  assert {
    condition     = aws_s3_bucket_versioning.session_lake.versioning_configuration[0].status == "Enabled"
    error_message = "the session lake must be versioned"
  }
}

# jsonencode sorts keys, so these compare whole statements.
run "session_lake_writer_only_puts_new_objects" {
  command = apply

  assert {
    condition = [for st in jsondecode(aws_iam_user_policy.session_lake_writer.policy).Statement : jsonencode(st)] == [jsonencode({
      Action    = "s3:PutObject"
      Condition = { StringEquals = { "s3:if-none-match" = "*" } }
      Effect    = "Allow"
      Resource  = ["${aws_s3_bucket.session_lake.arn}/sessions/*", "${aws_s3_bucket.session_lake.arn}/jobs/*"]
    })]
    error_message = "the lake writer may put objects that do not exist yet, under sessions/ and jobs/, and nothing else"
  }
}

run "session_lake_reader_only_lists_and_reads" {
  command = apply

  assert {
    condition = [for st in jsondecode(aws_iam_user_policy.session_lake_reader.policy).Statement : jsonencode(st)] == [
      jsonencode({ Action = "s3:ListBucket", Effect = "Allow", Resource = aws_s3_bucket.session_lake.arn }),
      jsonencode({ Action = "s3:GetObject", Effect = "Allow", Resource = "${aws_s3_bucket.session_lake.arn}/*" }),
    ]
    error_message = "the lake reader may list and read the lake bucket and nothing else"
  }
}

run "session_lake_users_cannot_delete_or_change_the_bucket" {
  command = apply

  assert {
    condition = alltrue([
      for d in [aws_iam_user_policy.session_lake_writer.policy, aws_iam_user_policy.session_lake_reader.policy] :
      alltrue([for st in jsondecode(d).Statement : alltrue([
        for a in flatten([st.Action]) : !can(regex("(Delete|Policy|Lifecycle|Acl|Versioning|Encryption|PublicAccessBlock|^s3:\\*$)", a))
      ])])
    ])
    error_message = "no lake principal may delete, or change the bucket's policy, lifecycle or ACLs"
  }
}

run "lease_user_reads_and_writes_one_object" {
  command = apply

  assert {
    condition = [for st in jsondecode(aws_iam_user_policy.lease.policy).Statement : jsonencode(st)] == [jsonencode({
      Action   = ["s3:GetObject", "s3:PutObject"]
      Effect   = "Allow"
      Resource = "${aws_s3_bucket.snapshot.arn}/lease/prod.json"
    })]
    error_message = "the lock's user may get and put lease/prod.json and nothing else"
  }

  assert {
    condition = alltrue([
      for r in flatten([for st in jsondecode(aws_iam_user_policy.backup_writer.policy).Statement : st.Resource]) :
      !startswith(r, "${aws_s3_bucket.snapshot.arn}/lease/") && !startswith(r, "${aws_s3_bucket.snapshot.arn}/*")
    ])
    error_message = "the backup writer must not reach lease/"
  }
}

run "lease_user_carries_the_deploy_boundary_tag" {
  command = apply

  assert {
    condition     = try(aws_iam_user.lease.tags["terraform-deploy-boundary"], null) == "true"
    error_message = "terraform-deploy may create access keys only for users carrying terraform-deploy-boundary = \"true\""
  }
}

run "lease_object_is_named_after_the_instance" {
  command = apply

  variables {
    spira_instance = "other"
  }

  assert {
    condition     = jsondecode(aws_iam_user_policy.lease.policy).Statement[0].Resource == "${aws_s3_bucket.snapshot.arn}/lease/other.json"
    error_message = "another instance has its own lock object"
  }
}

run "lease_instance_cannot_be_a_pattern" {
  command = plan

  variables {
    spira_instance = "*"
  }

  expect_failures = [var.spira_instance]
}

run "lease_keeps_its_current_version_and_drops_replaced_ones_after_a_day" {
  command = apply

  assert {
    condition = one([
      for r in aws_s3_bucket_lifecycle_configuration.snapshot.rule :
      one(r.noncurrent_version_expiration).noncurrent_days
      if try(one(r.filter).prefix, "") == "lease/" && r.status == "Enabled"
    ]) == 1
    error_message = "replaced versions under lease/ expire after one day"
  }

  assert {
    condition = alltrue([
      for r in aws_s3_bucket_lifecycle_configuration.snapshot.rule : length(r.expiration) == 0
      if startswith("lease/", coalesce(try(one(r.filter).prefix, null), "lease/")) || startswith(coalesce(try(one(r.filter).prefix, null), "lease/"), "lease/")
    ])
    error_message = "no rule may expire the current version of an object under lease/"
  }
}
