# AWS Deployment Architecture — Placement Portal

## 1. Workload and design goals

The college opens applications at 09:00. The API normally handles 20 requests/second and must be designed for a 200 requests/second surge lasting 30 minutes. A student may submit at most one application for a given job and may retry a slow request. The database is PostgreSQL and releases happen daily.

| Assignment requirement | Design response |
|---|---|
| 20 RPS normal / 200 RPS peak for 30 minutes | ECS service across two AZs with target tracking and pre-scaling before 09:00; validate with a 30-minute load test |
| Retry-safe submissions | PostgreSQL unique constraint on `(student_id, job_id)` plus idempotent insert |
| PostgreSQL | Amazon RDS for PostgreSQL, Multi-AZ DB instance deployment |
| Daily releases | GitHub Actions pipeline, immutable image tags, staging gate and production rollback |
| Survive one AZ failure | ALB, ECS tasks and NAT gateways span two AZs; RDS Multi-AZ standby |
| p95 latency below 800 ms / fewer than 1% 5xx | CloudWatch metrics, alarms, dashboards and load/failover tests |

This is a proposed design only. No AWS resources are deployed. The targets are objectives, not proven results; they must be demonstrated in a representative test.

## 2. Deployment architecture flow diagram


```mermaid
flowchart TB
    STUDENT["Students / Browsers"]
    R53["Amazon Route 53<br/>DNS"]
    IGW["Internet Gateway"]
    ACM["ACM TLS Certificate"]
    ALB["Application Load Balancer<br/>HTTPS :443"]

    STUDENT -->|"DNS lookup"| R53
    R53 -->|"Alias record"| ALB
    STUDENT -->|"HTTPS :443"| IGW
    IGW --> ALB
    ACM -.->|"TLS certificate"| ALB

    subgraph VPC["VPC 10.0.0.0/16 - ap-south-1"]

        subgraph AZ1["Availability Zone 1"]
            subgraph PUB1["Public Subnet - 10.0.1.0/24"]
                ALBN1["ALB Node"]
                NAT1["NAT Gateway 1"]
            end

            subgraph APP1["Private App Subnet - 10.0.11.0/24"]
                ECS1["ECS Fargate Task 1<br/>API :8080"]
            end

            subgraph DB1["Private DB Subnet - 10.0.21.0/24"]
                PRIMARY["RDS PostgreSQL<br/>Primary"]
            end
        end

        subgraph AZ2["Availability Zone 2"]
            subgraph PUB2["Public Subnet - 10.0.2.0/24"]
                ALBN2["ALB Node"]
                NAT2["NAT Gateway 2"]
            end

            subgraph APP2["Private App Subnet - 10.0.12.0/24"]
                ECS2["ECS Fargate Task 2<br/>API :8080"]
            end

            subgraph DB2["Private DB Subnet - 10.0.22.0/24"]
                STANDBY["RDS PostgreSQL<br/>Standby"]
            end
        end

        ALB -->|"HTTP :8080"| ECS1
        ALB -->|"HTTP :8080"| ECS2

        ECS1 -->|"TCP :5432"| PRIMARY
        ECS2 -->|"TCP :5432"| PRIMARY

        PRIMARY <-->|"Managed replication / failover"| STANDBY

        ECS1 -.->|"Outbound via route table"| NAT1
        ECS2 -.->|"Outbound via route table"| NAT2

        subgraph VPCE["Private VPC Endpoints"]
            ECRAPI["ECR API"]
            ECRDKR["ECR Docker"]
            S3EP["S3 Gateway Endpoint"]
            LOGS["CloudWatch Logs"]
            SECRETS["Secrets Manager"]
        end

        ECS1 -.->|"HTTPS :443"| ECRAPI
        ECS1 -.->|"HTTPS :443"| ECRDKR
        ECS2 -.->|"HTTPS :443"| ECRAPI
        ECS2 -.->|"HTTPS :443"| ECRDKR
        ECS1 -.->|"S3 route"| S3EP
        ECS2 -.->|"S3 route"| S3EP
        ECS1 -.->|"HTTPS :443"| LOGS
        ECS2 -.->|"HTTPS :443"| LOGS
        ECS1 -.->|"HTTPS :443"| SECRETS
        ECS2 -.->|"HTTPS :443"| SECRETS
    end

    ECR["Amazon ECR"]
    S3["Amazon S3"]
    CW["Amazon CloudWatch"]
    SM["AWS Secrets Manager"]
    IAM["IAM Roles"]

    ECRAPI --> ECR
    ECRDKR --> ECR
    S3EP --> S3
    LOGS --> CW
    SECRETS --> SM

    IAM -.-> ECS1
    IAM -.-> ECS2
```


**Diagram interpretation:** The ALB is one logical load balancer attached to both public subnets (the subnet attachment/node boxes are shown separately). ECS tasks and RDS are private. The RDS standby is not an ordinary read target; RDS manages replication and failover. ECS uses the RDS endpoint so it can reconnect to the promoted primary after failover. VPC endpoints are inside the VPC; NAT gateways are for other required outbound internet access.

## 3. Subnets and route tables

Use one VPC (`10.0.0.0/16`) in two Availability Zones. Create six subnets:

| AZ | Subnet | CIDR | Route |
|---|---|---:|---|
| AZ-1 | Public | `10.0.1.0/24` | VPC local + `0.0.0.0/0 → Internet Gateway` |
| AZ-1 | Private application | `10.0.11.0/24` | VPC local + `0.0.0.0/0 → NAT Gateway 1`; VPC endpoint routes |
| AZ-1 | Private database | `10.0.21.0/24` | VPC local only; no internet default route |
| AZ-2 | Public | `10.0.2.0/24` | VPC local + `0.0.0.0/0 → Internet Gateway` |
| AZ-2 | Private application | `10.0.12.0/24` | VPC local + `0.0.0.0/0 → NAT Gateway 2`; VPC endpoint routes |
| AZ-2 | Private database | `10.0.22.0/24` | VPC local only; no internet default route |

Associate the internet-facing ALB with both public subnets. Place ECS tasks only in private application subnets and do not assign public IP addresses to them. Configure the RDS DB subnet group with both private database subnets. RDS itself is managed by AWS and places the primary/standby in separate AZs.

The application subnet route tables use their same-AZ NAT gateway to avoid cross-AZ NAT dependency. The database subnets have no direct internet route. Use interface VPC endpoints for ECR API, ECR Docker registry, CloudWatch Logs and Secrets Manager, plus an S3 gateway endpoint for ECR image layers. Interface VPC endpoint security groups allow inbound TCP 443 only from ECS-SG. The S3 gateway endpoint does not use a security group; access is controlled through route-table associations and endpoint policies.

## 4. Allowed ports and source restrictions

Security groups are stateful. Configure only the required inbound paths:

| Destination | Source | Protocol / port | Purpose |
|---|---|---|---|
| ALB security group | Internet `0.0.0.0/0` | TCP 443 | Public HTTPS |
| ECS security group | ALB security group only | TCP 8080 | ALB to API tasks |
| RDS security group | ECS security group only | TCP 5432 | API to PostgreSQL |
| Interface endpoint security group | ECS security group only | TCP 443 | Private ECR, Logs and Secrets Manager access |

ECS-SG permits inbound TCP 8080 only from ALB-SG, while RDS-SG permits inbound TCP 5432 only from ECS-SG. No direct internet access is allowed to either resource.

Additional controls:
- ALB-SG outbound: TCP 8080 to ECS-SG only.
- ECS-SG outbound: TCP 5432 to RDS-SG and TCP 443 to required VPC endpoint SGs; allow other egress only when justified.
- RDS-SG: no public inbound rule; never expose 5432 to the internet.
- Public subnet route tables route internet traffic through the Internet Gateway. Private application subnet default routes use the same-AZ NAT Gateway. Database subnet route tables have no internet default route.
- If an HTTP listener is configured, use port 80 only to redirect to HTTPS 443.
- ALB target group health check uses a readiness endpoint such as `/actuator/health/readiness`, which must not expose sensitive details.

## 5. HTTPS request path

1. Student browser resolves the portal hostname using Route 53.
2. Route 53 alias record points to the ALB.
3. Browser establishes HTTPS on TCP 443. The ALB presents the ACM certificate and terminates TLS.
4. ALB forwards the request to a healthy ECS target over HTTP TCP 8080 inside the VPC. For end-to-end encryption requirements, configure HTTPS to targets as well.
5. ECS validates the request and writes to PostgreSQL over TCP 5432 using the RDS endpoint.
6. RDS returns the result; the API response travels back through ALB to the browser.
7. ECS sends logs/metrics to CloudWatch using a VPC endpoint. Request IDs are logged; student data is not.

## 6. Scaling for 20 to 200 requests/second

- ECS service minimum desired count: 2 tasks, with capacity in both AZs. Set a maximum only after load testing and checking service quotas/subnet IP capacity.
- Configure ECS Service Auto Scaling target tracking using average CPU (initial example target 60%) and ALB `RequestCountPerTarget`. Determine the request-count target from measured task capacity, not an arbitrary universal value.
- Pre-scale shortly before 09:00 because reactive scaling and task startup take time. Keep scale-in cooldown longer than scale-out cooldown to avoid oscillation.
- Size task CPU/memory using representative load tests. Monitor CPU, memory, throttling, task restarts and ALB target response time.
- Use bounded database connection pools. The sum of all task pool maxima must remain below the tested RDS connection budget. Consider RDS Proxy if connection churn/failover makes it beneficial.
- Make retries idempotent (see `schema.sql`), use exponential backoff with jitter on transient failures, and avoid unbounded client retries. Apply rate limits/back-pressure if needed.
- Test 200 requests/second for 30 minutes with a realistic read/write mix and retry behaviour. Confirm p95 < 800 ms and 5xx < 1%, including a separate AZ-failure exercise.

## 7. Availability and single-AZ failure

- The ALB spans both public subnets and routes only to healthy ECS targets.
- ECS tasks run in both AZs. If one AZ fails, ALB removes unhealthy targets and the surviving AZ continues serving traffic. ECS service scheduling/Auto Scaling should restore capacity in the surviving AZ if subnet IPs and quotas permit.
- Each private application subnet uses its own same-AZ NAT gateway, avoiding reliance on a NAT gateway in the failed AZ.
- RDS Multi-AZ automatically fails over to the standby in the other AZ. This is a managed failover, not a zero-interruption event. The application must reconnect to the RDS endpoint and safely retry transient failures.
- Test failover and measure recovery time. Ensure remaining-AZ ECS capacity can handle the load while one AZ is unavailable.

## 8. IAM and secrets

- **ECS task execution role:** permissions for the ECS agent to pull the required ECR image, write to the designated CloudWatch log group and retrieve startup secrets.
- **ECS task role:** only AWS permissions required by the application at runtime; keep separate from the execution role.
- **CI/CD role:** GitHub Actions assumes an IAM role through GitHub OIDC. Restrict the trust policy to the intended repository, branch and protected GitHub Environment. Grant only ECR push and required ECS deployment/describe permissions.
- Store database credentials in Secrets Manager and inject them at runtime. Rotate credentials. Never commit secrets or put them in images/logs.
- Encrypt traffic with TLS and enable encryption at rest for RDS, ECR and log storage where supported. Apply least privilege and MFA for human access.

## 9. Cost trade-off

Use one NAT Gateway per AZ. This costs more than sharing one NAT Gateway, but avoids a cross-AZ NAT dependency and cross-AZ data transfer for normal outbound traffic. VPC endpoints may add hourly/data-processing charges but reduce reliance on NAT for ECR, Logs and Secrets Manager access. ECS minimum capacity and RDS Multi-AZ also cost more than single-AZ/minimal capacity; those costs are accepted for availability.

## 10. Acceptance checks

- ALB has healthy targets in both AZs.
- ECS and RDS have no public IP/public inbound access.
- Only ALB-SG reaches ECS TCP 8080; only ECS-SG reaches RDS TCP 5432.
- 200 RPS load test runs for 30 minutes and meets p95 < 800 ms and 5xx < 1%.
- Retry test proves duplicate submissions do not create duplicate rows.
- AZ-failure/RDS-failover exercise proves the service recovers within the agreed recovery objective.
- CloudWatch alarms, dashboards, backup and restore test are verified.
