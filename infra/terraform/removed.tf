# Forgotten, not destroyed: an apply drops the instance from state and leaves it
# running. A lab is launched by the lab workflow.
removed {
  from = aws_instance.idle_lab

  lifecycle {
    destroy = false
  }
}
