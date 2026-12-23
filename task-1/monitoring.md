
# Monitoring Plan — Placement Portal

## 1. Service-level objectives

The assignment defines two targets:

- API p95 latency must remain below 800 ms.
- HTTP 5xx responses must remain below 1% of all responses.

These are monitored during normal traffic and especially the 09:00 launch surge. Thresholds below are initial alert settings and should be tuned from baseline/load-test results.

## 2. Metrics, thresholds, windows and first actions

| Target / signal | Metric and source | Threshold / evaluation window | First response |
|---|---|---|---|
| API latency target | Full application API request duration, including application processing and database calls, published as a CloudWatch custom metric or EMF; cross-check ALB `TargetResponseTime` as a supporting infrastructure metric | p95 > 800 ms for 5 consecutive 1-minute periods | Identify slow route/dependency; inspect traces, ALB target time, ECS CPU/memory and DB latency; scale only if compute saturation is confirmed |
| 5xx target | `(ALB ELB 5xx + target 5xx) / ALB RequestCount`, supplemented by application status metrics | > 1% over 5 minutes, with a minimum request-volume guard | Check recent deployment, target health, exception logs and DB connectivity; stop rollout/rollback if release-correlated |
| Target health | ALB `UnHealthyHostCount` | Any unhealthy target for 2 minutes | Inspect ECS task health, readiness endpoint, task events and logs |
| ECS CPU | ECS `CPUUtilization` | > 70% for 5 minutes | Check traffic and service scaling; verify max task capacity and scale-out |
| ECS memory | ECS `MemoryUtilization` | > 80% for 5 minutes | Check memory growth/OOM events; adjust task memory or investigate leak |
| Request load | ALB `RequestCountPerTarget` | Above load-tested scaling target for 3 minutes | Confirm desired/running task count; pre-scale before 09:00 |
| RDS connections | RDS `DatabaseConnections` | > 80% of tested safe connection budget for 5 minutes | Inspect pool sizes/leaks; reduce per-task pool or assess RDS Proxy |
| RDS health/performance | `ReadLatency`, `WriteLatency`, `FreeableMemory`, `FreeStorageSpace`, CPU | Sustained deviation from baseline; free storage < 20% | Inspect slow queries, locks, I/O and capacity |
| RDS failover | RDS events plus DB connection errors and synthetic transaction | Any failover event / connection interruption | Confirm new primary, reconnecting API tasks and successful synthetic transaction |

### 5xx error-rate calculation

Calculate the 5xx error rate as:

```text
5xx Error Rate (%) =
((ALB ELB 5xx Count + Target 5xx Count) / ALB RequestCount) × 100
```

Use CloudWatch metric math or publish an application-level error-rate metric. Include ELB-generated and target-generated 5xx counts without double-counting. Apply a minimum request-volume guard to avoid false alarms during low traffic. Configure missing-data handling deliberately.

## 3. Monitoring windows

- **Pre-launch:** Begin at least 30 minutes before 09:00. Confirm alarms, dashboard, healthy ALB targets, ECS desired/running/min/max tasks, RDS connections and backup status.
- **Launch surge:** Review 1-minute metrics continuously during the 30-minute surge. Use the stated 5-minute alarm windows to avoid paging on one transient datapoint.
- **After surge:** Continue monitoring for at least 30 minutes; confirm latency/errors return to baseline and scale-in is gradual.
- **Daily releases:** Watch staging checks, production deployment health and metrics for 15–30 minutes after each release.

## 4. Dashboard and alert routing

Create a CloudWatch dashboard containing:

- ALB request count, target response time, ELB 5xx, target 5xx and unhealthy target count.
- Application request rate, p95 latency, status-code distribution and dependency timings.
- ECS desired/running task count, CPU, memory, task restarts and deployment state.
- RDS connections, CPU, freeable memory/storage, read/write latency and failover events.

Route critical alarms through an approved notification path, such as CloudWatch Alarm → SNS → on-call email/chat integration. Assign an owner and escalation path to each alarm.

### Alert severity and escalation

| Severity | Trigger | Response |
|---|---|---|
| Critical | 5xx error rate > 1%, major outage or production service unavailable | Immediate on-call notification and incident response |
| Warning | p95 latency > 800 ms, ECS CPU > 70% or memory > 80% | Investigate and monitor; scale or troubleshoot if required |
| Informational | ECS scaling event, deployment event or successful rollback | Record and review during operational monitoring |

## 5. Follow one request without exposing student data

1. Generate a random correlation/request ID at API entry. Validate or replace externally supplied IDs to prevent log injection.
2. Propagate the ID in structured application logs and distributed trace spans (AWS X-Ray or OpenTelemetry-compatible tracing).
3. Return the request ID in a response header so a student/support agent can report it.
4. Log only operational fields: timestamp, request ID, route template (not raw query string), HTTP method, status code, duration, service name and trace ID.
5. Never log student name, email, phone, student ID, resume, application payload, authentication token, cookie or database credential.
6. Restrict log/trace access using IAM, encrypt stored telemetry, set retention limits and audit access. Use pseudonymous internal references only when strictly needed.

A support engineer can search the correlation ID across API logs and trace spans to see which service handled the request and where time was spent, without seeing the student's application data.

## 6. First-response runbook

1. Acknowledge the alarm and classify it: latency, 5xx, target health, ECS capacity, RDS or AZ failure.
2. Check dashboard start time and correlate with traffic/deployment events.
3. Search logs/traces using request ID and route template; do not request or expose student payloads.
4. If the problem follows a release, stop rollout and roll back to the previous known-good ECS task definition/image.
5. If ECS is saturated, verify auto scaling, subnet IP capacity and quotas; scale only within tested limits.
6. If PostgreSQL is the bottleneck, inspect connections, slow queries, locks and storage. Do not blindly add ECS tasks if that worsens DB connection pressure.
7. During AZ/RDS failover, verify healthy ALB targets, promoted DB primary and application reconnection; communicate any interruption.
8. Record incident timeline, impact, root cause and follow-up actions.

## 7. Acceptance / validation

Before launch, run a representative 200 requests/second test for 30 minutes with realistic writes and retry behaviour. Confirm:

- p95 latency < 800 ms.
- 5xx responses < 1%.
- ECS tasks remain healthy and scale across both AZs.
- RDS connections remain within the tested budget.
- Duplicate/retried submissions do not create duplicate applications.
- A one-AZ/RDS failover exercise recovers within the agreed recovery objective.
- One request can be traced end-to-end by correlation ID without exposing student data.
