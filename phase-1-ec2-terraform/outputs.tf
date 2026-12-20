output "instance_id" {
  description = "EC2 instance id of the nginx POC host."
  value       = aws_instance.web.id
}

output "private_ip" {
  description = "Private IP — use this over VPN to reach the app."
  value       = aws_instance.web.private_ip
}

output "outbound_public_ip" {
  description = "Auto-assigned public IP used ONLY for outbound (docker pull, CloudWatch). Inbound is blocked by the SG."
  value       = aws_instance.web.public_ip
}

output "app_url" {
  description = "HTTPS hello-world URL over VPN (self-signed cert -> use curl -k)."
  value       = "https://${aws_instance.web.private_ip}:${var.https_port}/"
}

output "health_check_command" {
  description = "Run while connected to VPN to poll the health endpoint."
  value       = "watch -n5 'curl -sk -o /dev/null -w \"%%{http_code}\\n\" https://${aws_instance.web.private_ip}:${var.https_port}/healthz'"
}

output "ssm_session_command" {
  description = "Open a shell on the instance via SSM Session Manager (no SSH key / inbound rule needed)."
  value       = "aws ssm start-session --target ${aws_instance.web.id} --region ${var.region}"
}

output "container_name" {
  description = "Docker container name for the hello-world nginx."
  value       = var.container_name
}

output "fis_role_arn" {
  description = "IAM role assumed by AWS FIS."
  value       = aws_iam_role.fis.arn
}

output "health_alarm_arn" {
  description = "CloudWatch alarm used as the FIS stop condition."
  value       = aws_cloudwatch_metric_alarm.health.arn
}

output "fis_experiment_template_ids" {
  description = "IDs of the four FIS experiment templates."
  value = {
    kill_nginx      = aws_fis_experiment_template.kill_nginx.id
    cpu_load        = aws_fis_experiment_template.cpu_load.id
    reboot_instance = aws_fis_experiment_template.reboot_instance.id
    stop_instance   = aws_fis_experiment_template.stop_instance.id
  }
}

output "run_experiments" {
  description = "Copy-paste commands to start each experiment (run after apply)."
  value       = <<-EOT
    # A. App recovers if nginx dies
    aws fis start-experiment --experiment-template-id ${aws_fis_experiment_template.kill_nginx.id} --region ${var.region}

    # B. App stays responsive under CPU load
    aws fis start-experiment --experiment-template-id ${aws_fis_experiment_template.cpu_load.id} --region ${var.region}

    # C1. Service survives instance reboot
    aws fis start-experiment --experiment-template-id ${aws_fis_experiment_template.reboot_instance.id} --region ${var.region}

    # C2. Service survives instance stop/restart
    aws fis start-experiment --experiment-template-id ${aws_fis_experiment_template.stop_instance.id} --region ${var.region}

    # Watch an experiment's status:
    # aws fis get-experiment --experiment-id <experiment-id> --region ${var.region} --query 'experiment.state'
  EOT
}

output "region" {
  description = "AWS region."
  value       = var.region
}

output "health_metric_namespace" {
  description = "CloudWatch namespace for the AppHealth metric."
  value       = var.health_metric_namespace
}

output "health_alarm_name" {
  description = "Name of the FIS stop-condition alarm."
  value       = aws_cloudwatch_metric_alarm.health.alarm_name
}

output "dashboard_name" {
  description = "CloudWatch dashboard name (for evidence screenshots)."
  value       = aws_cloudwatch_dashboard.poc.dashboard_name
}

output "dashboard_url" {
  description = "Console URL for the evidence dashboard."
  value       = "https://${var.region}.console.aws.amazon.com/cloudwatch/home?region=${var.region}#dashboards:name=${aws_cloudwatch_dashboard.poc.dashboard_name}"
}

output "collect_evidence" {
  description = "Collect CLI evidence artifacts before destroying resources."
  value       = "bash scripts/collect-evidence.sh   # run in AWS CloudShell, or a shell with the AWS CLI configured"
}
