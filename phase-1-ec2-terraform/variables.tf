variable "region" {
  description = "AWS region (Singapore)."
  type        = string
  default     = "ap-southeast-1"
}

variable "project" {
  description = "Project name used for resource naming."
  type        = string
  default     = "fis-poc"
}

# --- Instance ---

variable "instance_type" {
  description = "EC2 instance type. t3.medium = x86_64 (does NOT reuse the sandbox's ARM64 t4g type; the AMI arch is derived from this value)."
  type        = string
  default     = "t3.medium"
}

variable "security_group_id" {
  description = "ID of an EXISTING security group to attach to the instance. Terraform references it (does NOT create/modify/destroy it) and launches the instance in that SG's VPC. The SG must allow inbound 443 from your VPN range and outbound HTTPS (docker pull, CloudWatch, SSM)."
  type        = string
  default     = "sg-0123456789abcdef0"

  validation {
    condition     = can(regex("^sg-[0-9a-f]{8,17}$", var.security_group_id))
    error_message = "security_group_id must look like an EC2 security group id, e.g. sg-0123456789abcdef0."
  }
}

variable "cpu_credits" {
  description = "Burstable CPU credit mode. \"unlimited\" (default) = no throttling; surplus credits are billed ONLY while bursting above baseline (no standing charge), so keep the test window short. \"standard\" = never pay surplus but throttles to baseline when credits run out."
  type        = string
  default     = "unlimited"

  validation {
    condition     = contains(["standard", "unlimited"], var.cpu_credits)
    error_message = "cpu_credits must be \"standard\" or \"unlimited\"."
  }
}

variable "root_volume_size" {
  description = "Size (GB) of the instance root EBS volume."
  type        = number
  default     = 8
}

# --- App container ---

variable "container_name" {
  description = "Docker container name for the hello-world nginx."
  type        = string
  default     = "fis-nginx"
}

variable "https_port" {
  description = "Host port for HTTPS (self-signed)."
  type        = number
  default     = 443
}

variable "http_port" {
  description = "Host port for HTTP (redirects to HTTPS)."
  type        = number
  default     = 80
}

# --- FIS experiment tuning (durations match docs/COSTING.md) ---

variable "kill_nginx_duration" {
  description = "FIS action duration for the kill-nginx experiment (ISO8601)."
  type        = string
  default     = "PT2M"
}

variable "cpu_stress_seconds" {
  description = "How long the CPU stress command burns cores, in seconds."
  type        = number
  default     = 120
}

variable "cpu_stress_workers" {
  description = "Number of CPU burners. With cpu_credits=unlimited, an all-core burn (0 = all vCPUs) is safe from throttling and gives the harshest honest test. Set >=1 to leave a core free if you switch to standard."
  type        = number
  default     = 0
}

variable "cpu_stress_duration" {
  description = "FIS action duration for the cpu-stress experiment (ISO8601)."
  type        = string
  default     = "PT3M"
}

variable "stop_restart_after" {
  description = "How long the instance stays stopped before FIS restarts it (ISO8601, PT1M..PT12H)."
  type        = string
  default     = "PT5M"
}

variable "health_metric_namespace" {
  description = "CloudWatch namespace for the custom AppHealth metric."
  type        = string
  default     = "FISPOC"
}

variable "health_evaluation_periods" {
  description = "Consecutive 1-minute periods below healthy before the alarm trips (FIS stop condition)."
  type        = number
  default     = 2
}
