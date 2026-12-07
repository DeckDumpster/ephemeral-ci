# What a refresh of a stopped idle lab records: the instance with no public-IP
# association. The mocked provider only hands back what an apply put in state,
# so a run applies this to put that value there.
resource "aws_instance" "idle_lab" {
  ami                         = "ami-0aaaaaaaaaaaaaaaa"
  instance_type               = "m7i.xlarge"
  associate_public_ip_address = false
}
