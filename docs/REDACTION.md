# What was redacted

This repository is a public copy of an engagement proof of concept. Code, infrastructure definitions and methods are published as they were. Anything that identifies the environment or the organization it ran for has been removed or replaced.

## Replaced with placeholders

| Original | Replaced with |
|---|---|
| AWS account ID | `<ACCOUNT_ID>` in the Phase 2 kit; `123456789012` or `<account-id>` elsewhere |
| RDS endpoint hostname | `<RDS_ENDPOINT_HOSTNAME>` |
| Secrets Manager secret ARN | `<DB_SECRET_ARN>` |
| ALB and target group ARNs | `<ALB_ARN>`, `<TARGET_GROUP_ARN>` |
| Internal ALB DNS name | `<ALB_DNS>` (an environment variable in scripts) |
| RDS master username | `<MASTER_USERNAME>` |
| Security group and instance IDs | `sg-0123456789abcdef0`, `i-0123456789abcdef0` |
| ECS task IDs, IAM principal IDs | `<task-id>`, `AROAEXAMPLEPRINCIPAL` |
| Local workstation paths | `<repo-root>`, `C:\Users\<user>` |

## Not published

- **Raw evidence:** console screenshots, probe transcripts, CloudTrail and CloudWatch exports, and capture output. These contained account IDs, task ARNs and internal hostnames throughout. Results and measurements from them are summarized in [CASE-STUDY.md](CASE-STUDY.md).
- **Formatted client deliverables:** the Word and PDF test reports, the executive summary formatted for the client, and the scripts that generated them from the organization's document template.
- **Filled-in configuration copies** (`*.filled.json`), Terraform state and provider binaries, and `__pycache__` files.

## Reproducing

Fill the placeholders listed in [phase-2-ecs-rds-redis/KIT-README.md](../phase-2-ecs-rds-redis/KIT-README.md#step-0--fill-in-the-placeholders) with values from your own account, then follow [RUNBOOK.md](../phase-2-ecs-rds-redis/RUNBOOK.md). Phase 1 needs only `terraform.tfvars` (copy it from the example file).
