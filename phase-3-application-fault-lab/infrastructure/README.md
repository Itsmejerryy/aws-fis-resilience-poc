# AWS setup gates for the separate application lab

Status: preparation checklist; this directory does not yet contain deployable infrastructure. No AWS deployment or FIS execution is authorized or performed by the local setup script.

Local application testing comes first. The current build uses a file control adapter and exact Compose dependency names. Implement and validate the AWS adapter before building an AWS image; changing environment values alone is insufficient.

| Order | Component | Required setup / evidence |
|---|---|---|
| 1 | Account and Region | Confirm the intended lab account/Region through the user's authenticated CloudShell session. Historical T-series account IDs are not verification. |
| 2 | Dedicated network | Separate VPC, private subnets, security groups, internal ALB and target group. Decide VPN/client access before deployment. Provide deliberate egress/endpoints for image pulls, logs, Parameter Store and secrets. |
| 3 | Dependencies | Dedicated PostgreSQL, Redis/service discovery and secret; never use original DB/Redis/secret values. |
| 4 | Application AWS adapter | Resolve/validate real ECS task metadata, use scoped Parameter Store reads in each post-fork worker, bounded SDK calls, freshness/expiry enforcement and structured worker acknowledgements. Retain local tests. |
| 5 | Runtime resources | Dedicated ECR repository, ECS cluster, service and task family with two tasks. Build locally; push a unique tag; verify ECR digest before updating the service. |
| 6 | Control resources | Dedicated Parameter Store path and DynamoDB conditional lease, owner-aware publication/cleanup and explicit disable. Local flock is not an AWS lease. |
| 7 | Automation | Validate exact lab task membership, acquire lease, publish bounded fault, require both worker acknowledgements, observe, disable, verify and release lease. Test normal/failure/cancellation paths. |
| 8 | IAM | Separate runtime, execution, FIS and Automation roles restricted to lab-owned resources. No policy edits to T-series roles. |
| 9 | Observability and stop | Dedicated logs/metrics/alarms; define numerical thresholds, evaluation windows and missing-data treatment before running. Validate FIS stop and application disable separately. |
| 10 | FIS templates | Use `aws:ssm:start-automation-execution` with the deployed custom document ARN and validated parameters. Template export must show actual lab values. No ready template exists yet. |
| 11 | Execution gates | A00 baseline/targeting and A03 expiry/abort/overlap checks precede A01/A02. Retain request-level and per-worker evidence. |

Before deployment, produce a concrete infrastructure definition, resource/cost inventory and ownership-checked shutdown/removal procedure. Exact routes, sizes, ARNs and image digests remain unresolved; no placeholders should be submitted as executable configuration.

AWS supports the [FIS Automation action](https://docs.aws.amazon.com/fis/latest/userguide/fis-actions-reference.html#ssm-start-automation-execution). A [CloudWatch stop condition](https://docs.aws.amazon.com/fis/latest/userguide/stop-conditions.html) stops the FIS experiment; the custom application's disable and expiry behavior still need independent validation.
