# Health alarm used as the FIS stop condition across all experiments.
#
# The on-instance publisher writes AppHealth = 1 (healthy) or 0 (unhealthy)
# once per minute. The alarm trips only after N consecutive unhealthy minutes,
# so a fast auto-recovery (nginx restarting in seconds) does NOT false-trip —
# which is exactly the success signal for "app recovers if nginx dies".
#
# treat_missing_data = "notBreaching" means a full instance stop (publisher
# offline -> no data) does not trip the alarm; the stop/start experiment
# therefore runs to completion and FIS restarts the instance.
resource "aws_cloudwatch_metric_alarm" "health" {
  alarm_name          = "${var.project}-app-unhealthy"
  alarm_description   = "nginx /healthz not returning 200 (FIS stop condition)"
  namespace           = var.health_metric_namespace
  metric_name         = "AppHealth"
  statistic           = "Minimum"
  period              = 60
  evaluation_periods  = var.health_evaluation_periods
  datapoints_to_alarm = var.health_evaluation_periods
  threshold           = 1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "notBreaching"

  dimensions = {
    InstanceId = aws_instance.web.id
  }

  tags = {
    Name = "${var.project}-app-unhealthy"
  }
}

# Single-pane dashboard for evidence screenshots: AppHealth + CPUUtilization +
# the stop-condition alarm together, so one screenshot captures each experiment
# window. The first 3 CloudWatch dashboards are free, so this adds no cost.
resource "aws_cloudwatch_dashboard" "poc" {
  dashboard_name = "${var.project}-resilience"

  dashboard_body = jsonencode({
    widgets = [
      {
        type   = "text"
        x      = 0
        y      = 0
        width  = 24
        height = 2
        properties = {
          markdown = "# FIS Resilience POC — ${var.project}\nAppHealth (1=healthy / 0=unhealthy), CPUUtilization, and the FIS stop-condition alarm. Set the time range to each experiment window and screenshot."
        }
      },
      {
        type   = "metric"
        x      = 0
        y      = 2
        width  = 12
        height = 6
        properties = {
          title   = "AppHealth (${var.health_metric_namespace}) — 1 healthy / 0 unhealthy"
          region  = var.region
          period  = 60
          stat    = "Minimum"
          view    = "timeSeries"
          stacked = false
          metrics = [[var.health_metric_namespace, "AppHealth", "InstanceId", aws_instance.web.id]]
          yAxis   = { left = { min = 0, max = 1 } }
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 2
        width  = 12
        height = 6
        properties = {
          title   = "CPUUtilization (AWS/EC2)"
          region  = var.region
          period  = 60
          stat    = "Maximum"
          view    = "timeSeries"
          stacked = false
          metrics = [["AWS/EC2", "CPUUtilization", "InstanceId", aws_instance.web.id]]
        }
      },
      {
        type   = "alarm"
        x      = 0
        y      = 8
        width  = 24
        height = 3
        properties = {
          title  = "FIS stop-condition alarm"
          alarms = [aws_cloudwatch_metric_alarm.health.arn]
        }
      }
    ]
  })
}
