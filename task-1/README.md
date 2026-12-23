# Task 1 — Placement Portal AWS Design

This folder contains all requested deliverables for the placement portal assignment, organized into four assignment categories.

| Assignment deliverable | File(s) |
|---|---|
| 1. Deployment architecture flow diagram | `architecture.md` |
| 2. Pipeline YAML and CI/CD architecture flow diagram | `pipeline.yml`, `cicd-architecture.md` |
| 3. PostgreSQL SQL file | `schema.sql` |
| 4. Monitoring plan | `monitoring.md` |

## Scope

This is an AWS design/documentation assignment. No live AWS deployment, paid account or application code is included or required.

## Important assumptions and limitations

- Region is assumed to be Mumbai (`ap-south-1`); the brief does not mandate a region.
- One student can have one application per job; this is enforced by a unique constraint.
- ECS scaling values are starting design choices and must be load-tested at 200 requests/second for 30 minutes.
- The GitHub Actions workflow is a template. It requires a real Dockerfile, ECS task definition, repository variables, GitHub OIDC IAM role, environment approvals and actual test/smoke-test commands before execution.
- p95 latency, 5xx rate and AZ failover are targets to validate, not claims of measured production performance.
- Database backup/restore, load testing, security scanning and failover procedures are documented but have not been executed against live AWS resources.
