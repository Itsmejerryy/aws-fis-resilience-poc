locals {
  # t4g/m6g/c6g/r6g etc. are Graviton (ARM64); everything else is x86_64.
  arch = can(regex("^(t4g|m6g|m7g|c6g|c7g|r6g|r7g)", var.instance_type)) ? "arm64" : "x86_64"
}

# Amazon Linux 2023 for the matching architecture — ships with the SSM Agent
# and AWS CLI preinstalled.
data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["al2023-ami-2023*-${local.arch}-*"]
  }

  filter {
    name   = "architecture"
    values = [local.arch]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

resource "aws_instance" "web" {
  ami                    = data.aws_ami.al2023.id
  instance_type          = var.instance_type
  subnet_id              = data.aws_subnets.this.ids[0]
  vpc_security_group_ids = [var.security_group_id]
  iam_instance_profile   = aws_iam_instance_profile.instance.name
  # Public IP is OUTBOUND-only (docker pull, CloudWatch). Inbound is governed by
  # the reused security group; operators reach the app via its private IP/VPN.
  associate_public_ip_address = true

  user_data = templatefile("${path.module}/user_data.sh.tpl", {
    region             = var.region
    namespace          = var.health_metric_namespace
    container_name     = var.container_name
    https_port         = var.https_port
    http_port          = var.http_port
    cpu_stress_seconds = var.cpu_stress_seconds
    cpu_stress_workers = var.cpu_stress_workers
  })
  user_data_replace_on_change = true

  root_block_device {
    volume_size           = var.root_volume_size
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true

    tags = {
      Name = "${var.project}-root"
    }
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required" # IMDSv2
    http_put_response_hop_limit = 1
  }

  # Burstable credit mode. "unlimited" (default) avoids throttling so the CPU
  # experiment is honest; surplus credits are billed ONLY during the brief
  # above-baseline burns (no standing charge). Keep the test window short and
  # `terraform destroy` when done; set cpu_credits="standard" for $0 surplus.
  credit_specification {
    cpu_credits = var.cpu_credits
  }

  tags = {
    Name = "${var.project}-nginx"
  }

  depends_on = [aws_iam_instance_profile.instance]
}
