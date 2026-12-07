# ── Spira idle lab: one instance that runs a Spira installation with no work ──
# It exists to measure what the harness costs when nothing is being built
# (process starts, disk writes, wakeups by unit) and what a restart raises,
# without stopping the production host to do it. It reuses the spill network,
# security group (no inbound) and SSM instance profile; it is reached only
# through SSM. Stop it when no reading is running; a stopped instance costs its
# volume only.

data "aws_ssm_parameter" "idle_lab_ami" {
  name = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}

resource "aws_instance" "idle_lab" {
  ami                                  = data.aws_ssm_parameter.idle_lab_ami.value
  instance_type                        = "m7i.xlarge"
  subnet_id                            = aws_subnet.public["a"].id
  vpc_security_group_ids               = [aws_security_group.spill.id]
  iam_instance_profile                 = aws_iam_instance_profile.spill.name
  associate_public_ip_address          = true
  instance_initiated_shutdown_behavior = "stop"

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
    http_endpoint               = "enabled"
  }

  root_block_device {
    volume_size           = 60
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }

  tags = {
    Name          = "spira-idle-lab"
    "spill:owner" = "ephemeral-ci"
  }

  volume_tags = {
    Name          = "spira-idle-lab"
    "spill:owner" = "ephemeral-ci"
  }

  # Either change would replace an installed lab. The parameter names Canonical's
  # newest image. A stopped lab has no public IP, which the provider reads back
  # as associate_public_ip_address = false; a start assigns one again.
  lifecycle {
    ignore_changes = [ami, associate_public_ip_address]
  }
}

output "idle_lab_instance_id" {
  value = aws_instance.idle_lab.id
}
