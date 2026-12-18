# Forgotten, not destroyed: an apply drops the instance from state and leaves it
# running. A lab is launched by the lab workflow.
removed {
  from = aws_instance.idle_lab

  lifecycle {
    destroy = false
  }
}

# spira-concierge's inline policies are declared in bootstrap-identity: this
# root's applier, terraform-deploy, is refused any write to that role. Dropped
# from state only; the policies stay in the account.
removed {
  from = aws_iam_role_policy.concierge_secret_read

  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_iam_role_policy.concierge_session_lake_secret_read

  lifecycle {
    destroy = false
  }
}
