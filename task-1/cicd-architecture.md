# CI/CD Architecture — Placement Portal

## 1. Objective

The team releases daily. The pipeline must test every change, build and publish an immutable container image, deploy that same image to staging and production, and roll back to a known-good image if production health checks fail.

## 2. CI/CD architecture flow diagram

```mermaid

flowchart TD
    COMMIT["Developer Commit / Pull Request"]
    TEST["Automated Tests<br/>Lint + Unit + Integration"]
    BUILD["Build Docker Image"]
    SCAN["Image and Dependency Scan"]
    PUSH["Push Image to ECR<br/>Git SHA Tag + Image Digest"]
    STAGE["Deploy Exact Image to Staging ECS"]
    STAGECHECK{"Staging Health and<br/>Smoke Tests Pass?"}
    APPROVE{"Production Approval"}
    CAPTURE["Capture Previous<br/>Production Task Definition"]
    PROD["Deploy Same Image Digest<br/>to Production ECS"]
    HEALTH{"Deployment Stable?<br/>ALB Health + Smoke Test"}
    SUCCESS["Successful Release<br/>Record Image Digest"]
    ROLLBACK["Rollback to Previous<br/>Known-Good Task Definition"]
    VERIFY{"Rollback Stable<br/>and Healthy?"}
    ALERT["Notify Release Owner"]
    INCIDENT["Escalate Critical Incident<br/>Notify On-Call Engineer"]
    FAIL["Stop Pipeline and Notify"]

    COMMIT --> TEST
    TEST -->|Pass| BUILD
    TEST -->|Fail| FAIL
    BUILD --> SCAN
    SCAN -->|Pass| PUSH
    SCAN -->|Fail| FAIL
    PUSH --> STAGE
    STAGE --> STAGECHECK
    STAGECHECK -->|Yes| APPROVE
    STAGECHECK -->|No| FAIL
    APPROVE -->|Approved| CAPTURE
    CAPTURE --> PROD
    PROD --> HEALTH
    HEALTH -->|Yes| SUCCESS
    HEALTH -->|No| ROLLBACK
    ROLLBACK --> VERIFY
    VERIFY -->|Yes| ALERT
    VERIFY -->|No| INCIDENT

```

## 3. Successful release path

1. Developer opens a pull request or pushes a change to the protected main branch.
2. CI runs lint/format checks, unit tests and integration tests against a disposable PostgreSQL service.
3. If tests pass, build the Docker image once.
4. Scan the image and dependencies according to the organisation's vulnerability policy.
5. 5. Push the image to ECR using the Git commit SHA as its tag and record its SHA-256 image digest. Use the digest (`image@sha256:...`) when deploying to staging and production so both environments run exactly the same image.
6. Deploy that exact image to staging ECS and wait for service stability.
7. Run readiness, smoke and database-compatibility tests in staging.
8. Require approval through the protected production environment.
9. Capture the currently deployed production task definition revision (the known-good version).
10. Deploy the exact image already tested in staging to production.
11. Wait for ECS service stability, ALB target health and a production readiness/smoke check.
12. If all checks pass, record the deployed image digest and release metadata.

## 4. Failed health check and rollback path

- If tests, image scan or staging checks fail, stop the pipeline before production.
- If production deployment or the post-deployment health check fails, update the ECS service to the captured previous task definition, which references the previous known-good image.
- Wait for the rollback deployment to become stable, verify ALB target health and check the application readiness endpoint.
- Mark the workflow failed and notify the release owner. Do not silently report a successful release.
- Retain prior ECR images and task definition revisions for the agreed rollback period.
Rollback is triggered not only by a failed application health check but also by ECS deployment timeout, service instability or ALB target health failure. If rollback itself fails, the incident is escalated to the on-call engineer.

## 5. Database migration safety

Use expand-and-contract migrations. First add backward-compatible schema changes; then deploy code that supports old and new forms; migrate data; remove obsolete schema only in a later release. Do not automatically reverse destructive database migrations during an application rollback. Database restore/PITR is a separate approved recovery process.

## 6. Pseudocode

```text
if tests_pass and image_scan_pass:
    build_image_once()
    push_image_to_ECR(tag=git_commit_sha, digest=image_digest)

    deploy_same_image_digest_to_staging()

    if staging_health_and_smoke_tests_pass:
        wait_for_production_approval()

        previous = capture_current_production_task_definition()

        deploy_same_image_digest_to_production()

        if production_deployment_stable and health_checks_pass:
            record_release_success(image_digest)

        else:
            rollback_to(previous)

            if rollback_stable and rollback_health_pass:
                mark_workflow_failed()
                notify_release_owner()
            else:
                mark_critical_incident()
                notify_on_call_engineer()

    else:
        stop_pipeline_and_notify()

else:
    stop_pipeline_and_notify()
```

## 7. Untested / environment-specific steps

This assignment does not require a live AWS deployment or application code. Before this example can execute, configure:
- AWS account and region.
- ECR repository, ECS cluster, staging and production service names.
- A real Dockerfile and ECS task definition file.
- GitHub Actions variables and GitHub production Environment reviewers.
- IAM OIDC provider/trust policy and least-privilege deployment role.
- Real test commands, image scanning policy, readiness URL and smoke tests.
- Database migration tooling and backward-compatible migration scripts.

The `pipeline.yml` is a workflow template stored in the assignment folder. It must be copied to `.github/workflows/` and configured before execution.
