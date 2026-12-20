# Reuse an EXISTING security group. Terraform references it by ID and does NOT
# create, modify, or destroy it — inbound/outbound rules are managed outside
# this stack. The instance is launched in the same VPC as that security group.
data "aws_security_group" "existing" {
  id = var.security_group_id
}

# Pick a public subnet in the security group's VPC so the instance has OUTBOUND
# internet (docker pull, CloudWatch, SSM). Inbound is governed by the reused SG.
data "aws_subnets" "this" {
  filter {
    name   = "vpc-id"
    values = [data.aws_security_group.existing.vpc_id]
  }

  filter {
    name   = "map-public-ip-on-launch"
    values = ["true"]
  }
}
