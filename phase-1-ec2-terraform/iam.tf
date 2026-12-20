# ---------------------------------------------------------------------------
# Instance role: SSM (for FIS run-command + Session Manager) + CloudWatch
# metric publishing for the health alarm.
# ---------------------------------------------------------------------------
resource "aws_iam_role" "instance" {
  name = "${var.project}-instance-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.${data.aws_partition.current.dns_suffix}" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "instance_ssm" {
  role       = aws_iam_role.instance.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

data "aws_iam_policy_document" "instance_metrics" {
  statement {
    sid       = "PublishHealthMetric"
    effect    = "Allow"
    actions   = ["cloudwatch:PutMetricData"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "cloudwatch:namespace"
      values   = [var.health_metric_namespace]
    }
  }
}

resource "aws_iam_role_policy" "instance_metrics" {
  name   = "${var.project}-publish-health"
  role   = aws_iam_role.instance.id
  policy = data.aws_iam_policy_document.instance_metrics.json
}

resource "aws_iam_instance_profile" "instance" {
  name = "${var.project}-instance-profile"
  role = aws_iam_role.instance.name
}

# ---------------------------------------------------------------------------
# FIS experiment role: lets AWS FIS run EC2 + SSM fault actions and resolve
# tag-based targets on our behalf.
# ---------------------------------------------------------------------------
resource "aws_iam_role" "fis" {
  name = "${var.project}-fis-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "fis.${data.aws_partition.current.dns_suffix}" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# AWS managed policies covering reboot/stop/start instances and SSM SendCommand.
resource "aws_iam_role_policy_attachment" "fis_ec2" {
  role       = aws_iam_role.fis.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AWSFaultInjectionSimulatorEC2Access"
}

resource "aws_iam_role_policy_attachment" "fis_ssm" {
  role       = aws_iam_role.fis.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AWSFaultInjectionSimulatorSSMAccess"
}

# Tag-based target resolution used by all three experiments.
data "aws_iam_policy_document" "fis_tagging" {
  statement {
    sid       = "ResolveTaggedTargets"
    effect    = "Allow"
    actions   = ["tag:GetResources"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "fis_tagging" {
  name   = "${var.project}-fis-tagging"
  role   = aws_iam_role.fis.id
  policy = data.aws_iam_policy_document.fis_tagging.json
}
