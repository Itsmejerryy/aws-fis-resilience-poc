# Application-code campaign status

Updated: December 15, 2026 (Asia/Manila).

| Scope | Status |
|---|---|
| Separate implementation plan | Complete; historical plan retained unchanged |
| Local app/hooks/Compose/operator tools | Implemented; see README for setup |
| Development verification | 12 automated tests passed; Compose and PowerShell syntax validated; Docker build and real-container baseline pending. See VALIDATION.md. |
| AWS minimal POC: app AWS mode, console kit (IAM, task definition, Automation document, FIS template A01 (one endpoint)), scripts | Implemented December 15, 2026; not deployed. Manual console build only (CONSOLE-DEPLOY.md); no CloudFormation. 27 tests pass on Windows (2 Linux-only modules run in Docker). See DEMO.md |
| A00 baseline and targeting | Not executed as a documented experiment |
| A01 simulated DB-operation exception | Not executed |
| A02 application processing delay | Not executed |
| A03 control failure / abort | Not executed as a documented mechanism-validation campaign |

Automated software tests are development verification, not evidence of an AWS experiment PASS. Local captures alternate the two app endpoints directly and do not establish ALB distribution. This campaign does not alter T01-T14.
