
# Incident Runbook — Recover a Delayed Delivery Queue

## 1. Incident summary and impact

### Incident

At 14:00 UTC, a rollout increased Lambda worker concurrency from 20 to 100. The Lambda function consumes messages from SQS and sends delivery notifications through a partner API with a limit of 50 requests per second.

The Lambda handler catches HTTP 429 responses, immediately sends another copy of the message to SQS, and returns success. This creates an immediate retry loop instead of controlled backoff.

### Observed impact

| UTC | Incoming/s | Sent/s | Oldest message (s) | Partner 429/s | DLQ total |
|---|---:|---:|---:|---:|---:|
| 13:55 | 30 | 30 | 8 | 0 | 0 |
| 14:05 | 80 | 48 | 146 | 31 | 4 |
| 14:15 | 35 | 22 | 410 | 65 | 39 |
| 14:20 | 35 | 21 | 530 | 68 | 61 |

### Quantified impact

- Oldest-message age increased from 8 seconds to 530 seconds (8 minutes 50 seconds).
- The oldest message is now 410 seconds beyond the 120-second objective.
- At 14:20, incoming traffic is 35 messages/second while successful delivery is 21/second.
- The queue is therefore growing by approximately 14 messages/second, based on the latest sample.
- The DLQ increased from 0 to 61 messages.
- At 14:20, partner HTTP 429 responses are approximately 68/second.

If the latest rates remain constant, the backlog grows by approximately 840 messages per minute. This is an approximate rate calculation, not a measured queue depth.

### Observations versus hypotheses

**Observed facts:**
- Worker concurrency increased from 20 to 100 at 14:00 UTC.
- The partner API allows 50 requests/second.
- HTTP 429 responses increased significantly after the rollout.
- The handler immediately re-enqueues throttled messages.
- The oldest-message age and DLQ count are increasing.
- Lambda errors are near zero.

**Leading hypothesis:**

The increased concurrency allows Lambda workers to generate request bursts above the partner API's rate limit. Immediate re-enqueueing after HTTP 429 creates repeated attempts, wastes API capacity and increases queue age.

Near-zero Lambda errors do not prove successful delivery because the handler treats HTTP 429 as a successful invocation after re-enqueueing.

**Other possible causes:**
- Partner API latency or availability has changed.
- Messages are being retried because of application or payload problems.
- The reported sent rate does not represent unique successful deliveries.
- The DLQ contains poison messages or messages that exhausted their receive count.

These explanations must be checked before declaring the root cause confirmed.

## 2. Checks that could disprove the leading hypothesis

### Check 1: Correlate concurrency and partner responses

Compare Lambda concurrent executions, invocation count, duration and partner HTTP status codes around 14:00 UTC.

If 429 responses do not correlate with increased concurrency or attempted request rate, the concurrency hypothesis becomes weaker.

Example CloudWatch Logs Insights query (adapt field names to actual structured logs):

```sql
fields @timestamp, messageId, statusCode, attemptNumber
| filter statusCode = 429
| stats count(*) as throttledAttempts,
        count_distinct(messageId) as uniqueMessages
  by bin(1m)
| sort @timestamp asc
```

Also inspect partner response headers for `Retry-After`, if provided.

### Check 2: Verify whether retries are actually causing duplicates

Trace a sample of message IDs across Lambda logs and SQS send operations.

If the same message IDs are not repeatedly attempted, or if the partner is returning 429 for reasons unrelated to request rate, the immediate-retry loop may not be the primary explanation.

Pseudocode:

```text
for each message_id:
    count delivery attempts
    count partner 429 responses
    count successful partner responses
    count SQS re-enqueue operations

compare:
    repeated attempts per message
    time between attempts
    429 rate
    unique successful deliveries
```

Do not assume that a successful Lambda invocation means a successful partner delivery.

## 3. First 15 minutes — Incident response

### Minute 0–3: Acknowledge and assess

- Page the on-call engineer responsible for delivery infrastructure.
- Declare a delivery-delay incident.
- Confirm the affected SQS queue, Lambda function and partner API.
- Check ApproximateAgeOfOldestMessage, ApproximateNumberOfMessagesVisible, ApproximateNumberOfMessagesNotVisible and DLQ depth.
- Check Lambda concurrency, throttles, duration and partner HTTP 429 rate.
- Preserve logs, deployment details and current configuration for investigation.

### Minute 3–7: Contain the retry loop

- Stop further rollout and pause automated deployments.
- Obtain incident-lead approval before changing production concurrency or retry settings.
- Apply a reversible reduction in Lambda event-source maximum concurrency or reserved concurrency.
- Introduce a controlled rate limiter so aggregate partner calls stay below the partner's 50 requests/second limit.
- Use an initial conservative target, for example 40–45 requests/second, leaving capacity for uncertainty and bursts.
- Confirm that other consumers sharing the same partner quota are accounted for.

Do not rely on concurrency alone as a strict rate limiter. A concurrency limit controls simultaneous executions, not an exact number of requests per second.

### Minute 7–12: Stabilize retries

- Stop immediately re-enqueuing a copy after HTTP 429.
- Use SQS visibility timeout and retry scheduling to delay the next attempt.
- Honour the partner's Retry-After header when available.
- Use exponential backoff with jitter and a bounded retry policy.
- Ensure failed messages are not acknowledged as successfully delivered.
- Verify that message processing is idempotent.

### Minute 12–15: Verify containment

- Confirm partner 429 responses are falling.
- Confirm actual successful unique deliveries are increasing.
- Check queue age, visible messages, in-flight messages and DLQ growth.
- Confirm no uncontrolled message duplication is occurring.
- Communicate the mitigation and current delivery impact to the incident lead.

### Approval and ownership

| Action | Owner / approval |
|---|---|
| Investigate metrics and logs | On-call engineer |
| Change Lambda concurrency | On-call engineer with incident-lead approval |
| Change retry and visibility configuration | Delivery service owner / incident lead |
| Contact partner about quota or throttling | Partner/API owner |
| Replay DLQ messages | Incident lead and delivery service owner approval |
| Close incident | Incident lead after recovery criteria are met |

All production changes must be recorded with their previous values so they can be reversed.

## 4. Would reverting to 20 workers drain the queue?

No, not at the current incoming rate.

At 14:20:
- Incoming rate = 35 messages/second.
- Successful delivery rate = 21 messages/second.
- Current backlog growth = 35 - 21 = 14 messages/second.

With 20 workers and approximately one second per message, theoretical maximum throughput is approximately 20 messages/second, assuming one active partner call per worker and no additional bottlenecks.

Since 20 is below the incoming rate of 35 messages/second, the queue would continue growing.

Reverting to 20 workers may reduce bursts and HTTP 429 responses, but it does not guarantee queue recovery.

To drain the queue, successful unique delivery throughput must exceed incoming traffic. The controlled rate should remain below the partner's 50 requests/second limit while allowing enough spare capacity to clear the backlog.

## 5. Safe retry and duplicate prevention

### Retry policy

- HTTP 429: honour Retry-After when available; otherwise use exponential backoff with full jitter.
- HTTP 5xx and transient network errors: retry with bounded exponential backoff and jitter.
- Permanent 4xx errors, such as invalid payloads: do not retry indefinitely; route to DLQ or an appropriate failure workflow.
- Enforce a maximum receive count and configure an SQS redrive policy.
- Set the visibility timeout longer than the maximum expected processing duration, including any permitted retries.
- Use a controlled retry delay rather than immediately publishing another copy to the source queue.

Example backoff policy:

```text
delay = random(0, min(max_delay, base_delay * 2^attempt))
```

Use the partner's Retry-After value when it is longer than the calculated delay, subject to an operational maximum and review policy.

### Duplicate prevention

- Give each delivery notification a stable unique message or idempotency key.
- Send the same idempotency key on every retry to the partner API, if the partner supports idempotency.
- Persist delivery state so already-confirmed notifications are not sent again unnecessarily.
- Make message processing safe when SQS delivers a message more than once.
- Do not treat an HTTP 429 response as a successful delivery.
- If a partner request times out after the partner may have accepted it, reconcile its status before replaying to avoid duplicate notifications.

SQS standard queues provide at-least-once delivery. Exactly-once external delivery cannot be guaranteed by SQS alone.

## 6. DLQ investigation and replay

The DLQ currently contains 61 messages and has not been inspected.

Before replay:

1. Stop or control the source of repeated failures.
2. Inspect DLQ message bodies and metadata in a secure environment.
3. Group failures by reason: repeated 429, permanent 4xx, malformed payload, timeout or unknown.
4. Check message age, receive count, message ID and relevant correlation/idempotency key.
5. Verify whether the partner already processed any affected notifications.
6. Correct the underlying cause before replay.
7. Obtain incident-lead approval for replay.
8. Replay in controlled batches under the same partner rate limiter.
9. Monitor delivery success, duplicate prevention, queue age and DLQ depth.
10. Preserve failed messages for further investigation rather than repeatedly replaying them.

Never blindly redrive all DLQ messages into production.

## 7. Dashboard and actionable alerts

### Dashboard

Create a CloudWatch dashboard showing:

- SQS incoming and deleted messages per second.
- ApproximateNumberOfMessagesVisible.
- ApproximateNumberOfMessagesNotVisible.
- ApproximateAgeOfOldestMessage.
- DLQ visible-message count.
- Lambda concurrent executions, invocations, duration and throttles.
- Partner API request rate, HTTP 429 rate, 5xx rate and successful response rate.
- Unique successful delivery count and retry attempts.

### Actionable alerts

| Alert | Trigger | Action |
|---|---|---|
| Delivery age critical | ApproximateAgeOfOldestMessage > 120 seconds for 2 consecutive minutes | Page on-call engineer; inspect throughput, partner 429 rate and concurrency |
| Partner throttling | HTTP 429 rate > 5% of partner attempts for 2 consecutive minutes | Alert delivery owner; reduce request rate and apply backoff |
| DLQ growth | DLQ visible-message count increases above baseline or receives new messages | Notify on-call engineer; inspect message failure reasons before replay |

Alert thresholds are proposed initial settings and must be tuned against actual traffic and partner behaviour.

## 8. Measurable recovery criteria

The incident is considered recovered only when:

- Partner request rate remains within the agreed limit of 50 requests/second.
- HTTP 429 rate falls below 1% of partner attempts for at least 10 consecutive minutes.
- Oldest-message age falls below 120 seconds and continues decreasing.
- Successful unique delivery throughput exceeds incoming traffic while backlog remains.
- The visible queue backlog is decreasing consistently.
- DLQ depth is no longer increasing unexpectedly and all existing DLQ messages have been classified.
- Duplicate notifications are prevented through idempotency checks.
- No unexpected Lambda errors, throttling or processing failures are observed for at least 10 minutes.

The incident lead must confirm recovery and approve any remaining DLQ replay.

## 9. Assumptions and unverified items

- The queue is assumed to be an SQS standard queue; confirm whether it is standard or FIFO.
- The partner's 50 requests/second quota is assumed to apply to the aggregate traffic from all consumers sharing the same account or credential.
- The one-second processing time is an approximate duration, not a guaranteed execution time.
- The availability of the partner's Retry-After header and idempotency-key support must be verified.
- The exact Lambda event-source mapping, reserved concurrency, visibility timeout, batch size and redrive configuration must be inspected.
- CloudWatch metric names and log fields must be checked against the actual deployment.
- The DLQ contents have not yet been inspected.
- Proposed rate limits, alert thresholds and retry settings must be validated before production use.



## 10. Testing and validation plan

All tests should initially run in a staging environment using a simulated partner API. Do not test uncontrolled retries against the real partner API.

### Test 1: Partner rate limiting

1. Generate 35 incoming messages per second.
2. Configure the simulated partner to allow at most 50 requests per second.
3. Configure the shared rate limiter to target 45 requests per second.
4. Run multiple Lambda workers simultaneously.
5. Measure aggregate partner request rate.

Expected result:
- Aggregate requests remain within the configured 45 requests/second target.
- The partner API does not experience sustained HTTP 429 responses.

### Test 2: HTTP 429 and retry behaviour

1. Configure the simulated partner to return HTTP 429 temporarily.
2. Include a Retry-After header in some responses.
3. Observe retry scheduling and message visibility.
4. Remove the simulated throttling.

Expected result:
- No immediate re-enqueue loop.
- Retry-After is respected where available.
- Exponential backoff and jitter are applied.
- Failed messages remain recoverable.

### Test 3: Duplicate prevention

1. Send the same message multiple times.
2. Simulate a timeout after the partner accepts a notification.
3. Retry the same message using its original idempotency key.

Expected result:
- Duplicate processing does not create duplicate notifications where partner idempotency is supported.
- Delivery state is recorded correctly.

### Test 4: DLQ handling

1. Send a permanently invalid message.
2. Send a message that repeatedly fails.
3. Allow the configured maximum receive count to be reached.
4. Inspect the DLQ.
5. Correct the simulated failure and replay a small batch.

Expected result:
- Repeated failures reach the DLQ.
- Messages are not blindly replayed.
- Replayed messages pass through the same rate limiter.
- Successful notifications are not duplicated.

### Test 5: Backlog recovery

1. Create a controlled backlog in staging.
2. Generate incoming traffic at 35 messages per second.
3. Sustain successful unique deliveries at 45 messages per second.
4. Record visible queue depth and oldest-message age every minute.

Expected result:
- Backlog decreases by approximately 10 messages per second while both rates remain constant.
- Oldest-message age trends downward.
- Oldest-message age eventually falls below 120 seconds.
- No new uncontrolled DLQ growth occurs.

### Test 6: Concurrency and failure recovery

1. Increase Lambda concurrency gradually.
2. Verify the shared rate limiter across all workers.
3. Simulate a partner outage.
4. Restore partner availability.

Expected result:
- Lambda concurrency does not cause aggregate request-rate violations.
- Messages remain recoverable during the outage.
- Processing resumes safely when the partner recovers.

### Acceptance criteria

- Partner request rate stays within the agreed limit.
- HTTP 429 responses trigger delayed retries.
- Duplicate notifications are prevented.
- Failed messages reach the DLQ after the configured retry limit.
- DLQ replay requires inspection and approval.
- Queue backlog consistently decreases during recovery.
- Oldest-message age falls below 120 seconds.
- CloudWatch alerts reach the configured on-call channel.

Record test configuration, timestamps, queue depth, delivery rate, 429 rate and observed results.

These tests are planned. They must not be marked as passed until actually executed.
