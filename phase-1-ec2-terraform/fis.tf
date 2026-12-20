locals {
  # AWS-managed shell document used by the SSM run-command actions.
  ssm_shell_doc_arn = "arn:${data.aws_partition.current.partition}:ssm:${var.region}::document/AWS-RunShellScript"
}

# ===========================================================================
# Experiment A — "App recovers if nginx dies"
# Kills the nginx process on the host with `pkill -9 -x nginx`. The container's
# main process then exits UNEXPECTEDLY, so Docker's --restart always policy
# relaunches it within seconds. (A daemon-level `docker kill`/`docker stop` is
# treated as an intentional user action and would NOT trigger the restart.) The
# health alarm's 2-minute window means a fast recovery does NOT trip the stop
# condition => a completed (not aborted) experiment proves recovery.
# ===========================================================================
resource "aws_fis_experiment_template" "kill_nginx" {
  description = "Kill the nginx process; verify the container auto-recovers"
  role_arn    = aws_iam_role.fis.arn

  stop_condition {
    source = "aws:cloudwatch:alarm"
    value  = aws_cloudwatch_metric_alarm.health.arn
  }

  target {
    name           = "test-instance"
    resource_type  = "aws:ec2:instance"
    resource_arns  = [aws_instance.web.arn]
    selection_mode = "ALL"
  }

  action {
    name      = "kill-nginx"
    action_id = "aws:ssm:send-command"

    parameter {
      key   = "documentArn"
      value = local.ssm_shell_doc_arn
    }

    parameter {
      key = "documentParameters"
      value = jsonencode({
        commands         = ["pkill -9 -x nginx"]
        executionTimeout = ["60"]
      })
    }

    parameter {
      key   = "duration"
      value = var.kill_nginx_duration
    }

    target {
      key   = "Instances"
      value = "test-instance"
    }
  }

  tags = {
    Name = "${var.project}-kill-nginx"
  }
}

# ===========================================================================
# Experiment B — "App stays responsive under CPU load"
# Burns CPU for cpu_stress_seconds. nginx keeps answering /healthz, so the
# AppHealth metric stays 1 and the alarm never trips => proves responsiveness.
# ===========================================================================
resource "aws_fis_experiment_template" "cpu_load" {
  description = "Apply CPU stress; verify the app stays responsive"
  role_arn    = aws_iam_role.fis.arn

  stop_condition {
    source = "aws:cloudwatch:alarm"
    value  = aws_cloudwatch_metric_alarm.health.arn
  }

  target {
    name           = "test-instance"
    resource_type  = "aws:ec2:instance"
    resource_arns  = [aws_instance.web.arn]
    selection_mode = "ALL"
  }

  action {
    name      = "cpu-stress"
    action_id = "aws:ssm:send-command"

    parameter {
      key   = "documentArn"
      value = local.ssm_shell_doc_arn
    }

    parameter {
      key = "documentParameters"
      value = jsonencode({
        commands         = ["/usr/local/bin/fis-cpu-stress.sh"]
        executionTimeout = [tostring(var.cpu_stress_seconds + 30)]
      })
    }

    parameter {
      key   = "duration"
      value = var.cpu_stress_duration
    }

    target {
      key   = "Instances"
      value = "test-instance"
    }
  }

  tags = {
    Name = "${var.project}-cpu-load"
  }
}

# ===========================================================================
# Experiment C1 — "Service survives instance reboot"
# Reboots the instance. Docker (--restart always) and the enabled systemd
# health-publisher come back on boot; the Elastic IP is retained.
# ===========================================================================
resource "aws_fis_experiment_template" "reboot_instance" {
  description = "Reboot the instance; verify the service comes back"
  role_arn    = aws_iam_role.fis.arn

  stop_condition {
    source = "aws:cloudwatch:alarm"
    value  = aws_cloudwatch_metric_alarm.health.arn
  }

  target {
    name           = "test-instance"
    resource_type  = "aws:ec2:instance"
    resource_arns  = [aws_instance.web.arn]
    selection_mode = "ALL"
  }

  action {
    name      = "reboot-instance"
    action_id = "aws:ec2:reboot-instances"

    target {
      key   = "Instances"
      value = "test-instance"
    }
  }

  tags = {
    Name = "${var.project}-reboot-instance"
  }
}

# ===========================================================================
# Experiment C2 — "Service survives instance stop"
# Stops the instance, then FIS restarts it after stop_restart_after. On start,
# nginx and the publisher auto-recover; the Elastic IP keeps access stable.
# ===========================================================================
resource "aws_fis_experiment_template" "stop_instance" {
  description = "Stop then auto-restart the instance; verify the service recovers"
  role_arn    = aws_iam_role.fis.arn

  stop_condition {
    source = "aws:cloudwatch:alarm"
    value  = aws_cloudwatch_metric_alarm.health.arn
  }

  target {
    name           = "test-instance"
    resource_type  = "aws:ec2:instance"
    resource_arns  = [aws_instance.web.arn]
    selection_mode = "ALL"
  }

  action {
    name      = "stop-instance"
    action_id = "aws:ec2:stop-instances"

    parameter {
      key   = "startInstancesAfterDuration"
      value = var.stop_restart_after
    }

    parameter {
      key   = "completeIfInstancesTerminated"
      value = "false"
    }

    target {
      key   = "Instances"
      value = "test-instance"
    }
  }

  tags = {
    Name = "${var.project}-stop-instance"
  }
}
