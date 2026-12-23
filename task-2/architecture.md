
# Architecture Flow — Delayed Delivery Queue Recovery

## 1. Current architecture and failure loop

The current system uses Amazon SQS to trigger a Lambda worker, which sends delivery notifications to a partner API.

After the rollout, Lambda concurrency increased from 20 to 100, while the partner API permits only 50 requests per second.

When the partner returns HTTP 429, the Lambda handler immediately sends another copy of the message to SQS and returns success. This acknowledges the original message while creating another message for immediate processing.

This creates repeated attempts, duplicate messages and unnecessary pressure on the partner API.

```mermaid
flowchart TD
    PRODUCER["Delivery Notification Producer"]
    SQS["Amazon SQS Source Queue"]
    LAMBDA["AWS Lambda Worker<br/>Concurrency increased from 20 to 100"]
    PARTNER["Partner API<br/>Limit: 50 requests/second"]
    CHECK{"Partner response?"}
    SUCCESS["Notification Delivered"]
    COPY["Immediately send another<br/>copy to SQS"]
    ACK["Lambda returns success<br/>Original message acknowledged"]
    DLQ["Dead-Letter Queue"]
    CW["Amazon CloudWatch"]
    ONCALL["On-Call Engineer"]

    PRODUCER --> SQS
    SQS --> LAMBDA
    LAMBDA --> PARTNER
    PARTNER --> CHECK

    CHECK -->|"2xx"| SUCCESS
    CHECK -->|"429"| COPY
    COPY --> SQS
    COPY --> ACK

    CHECK -->|"Other failures"| DLQ

    SQS -.-> CW
    LAMBDA -.-> CW
    PARTNER -.-> CW
    DLQ -.-> CW
    CW --> ONCALL
```

## 2. Proposed recovery architecture

The proposed design introduces controlled concurrency, aggregate rate limiting, safe retries, idempotency and DLQ monitoring.

```mermaid
flowchart TD
    PRODUCER["Delivery Notification Producer"]
    SOURCE["Amazon SQS Source Queue"]
    ESM["Lambda Event Source Mapping<br/>Controlled maximum concurrency"]
    LAMBDA["Lambda Delivery Worker"]
    LIMITER["Shared Rate Limiter<br/>Maximum 40-45 requests/second initially"]
    IDEMPOTENCY["Idempotency Check<br/>Stable delivery key"]
    PARTNER["Partner API<br/>Maximum 50 requests/second"]
    RESULT{"Partner response?"}

    SUCCESS["2xx Success"]
    STATE["Record delivery success<br/>in persistent state"]
    ACK["Acknowledge SQS message"]

    RETRY["Transient failure / HTTP 429"]
    BACKOFF["Exponential Backoff<br/>with Jitter and Retry-After"]
    RETRYQ["Controlled Retry Queue<br/>or delayed visibility"]
    PERMANENT["Permanent failure<br/>or retries exhausted"]
    DLQ["Dead-Letter Queue"]

    INSPECT["Inspect and classify DLQ messages"]
    APPROVAL{"Incident lead<br/>approves replay?"}
    REPLAY["Controlled batch replay<br/>through rate limiter"]

    CW["Amazon CloudWatch<br/>Metrics, Logs and Dashboard"]
    ALERT{"Alert threshold crossed?"}
    ONCALL["Notify On-Call Engineer"]
    INCIDENT["Investigate and mitigate"]

    PRODUCER --> SOURCE
    SOURCE --> ESM
    ESM --> LAMBDA
    LAMBDA --> IDEMPOTENCY

    IDEMPOTENCY -->|"Already delivered"| ACK
    IDEMPOTENCY -->|"New / not delivered"| LIMITER
    LIMITER -->|"Permit available"| PARTNER
    LIMITER -->|"No permit"| RETRY

    PARTNER --> RESULT
    RESULT -->|"2xx"| SUCCESS
    SUCCESS --> STATE
    STATE --> ACK

    RESULT -->|"429 / transient 5xx / timeout"| RETRY
    RETRY --> BACKOFF
    BACKOFF --> RETRYQ
    RETRYQ --> SOURCE

    RESULT -->|"Permanent 4xx"| PERMANENT
    BACKOFF -->|"Retry limit exhausted"| PERMANENT
    PERMANENT --> DLQ

    DLQ --> INSPECT
    INSPECT --> APPROVAL
    APPROVAL -->|"Approved after correction"| REPLAY
    APPROVAL -->|"Not approved"| INSPECT
    REPLAY --> LIMITER

    SOURCE -.-> CW
    ESM -.-> CW
    LAMBDA -.-> CW
    PARTNER -.-> CW
    DLQ -.-> CW

    CW --> ALERT
    ALERT -->|"Yes"| ONCALL
    ONCALL --> INCIDENT
    ALERT -->|"No"| CW
```

## 3. Important implementation details

### A. Concurrency and partner rate limiting

- Reduce Lambda event-source maximum concurrency from 100 to a controlled starting value.
- Start with an aggregate partner request limit of approximately 40–45 requests/second.
- Use a shared rate limiter, such as a DynamoDB-backed token bucket, so concurrent Lambda instances cannot collectively exceed the partner quota.
- Account for other applications or workers sharing the same partner API quota.
- Concurrency limits alone do not guarantee a requests-per-second limit.

### B. Safe retry handling

- Never immediately copy and re-enqueue a message after HTTP 429.
- Honour the partner's Retry-After header where available.
- Otherwise use exponential backoff with random jitter.
- Use a controlled retry queue with delay or change the original message's visibility timeout.
- For Lambda SQS event source mappings, enable partial batch failure reporting so failed records can be retried without unnecessarily retrying successful records.
- Configure a maximum receive count and SQS redrive policy to send repeatedly failing messages to the DLQ.

### C. Duplicate prevention

- Assign each delivery notification a stable idempotency key.
- Check persistent delivery state before sending the notification.
- Send the same idempotency key to the partner on every retry if supported.
- Record successful delivery only after receiving a confirmed partner response.
- Reconcile uncertain timeouts before replaying messages to avoid duplicate notifications.

### D. DLQ handling

- Monitor DLQ depth and message age.
- Inspect failure reasons before replay.
- Separate transient throttling failures from permanent payload errors.
- Correct the underlying problem before replay.
- Obtain incident-lead approval.
- Replay in controlled batches through the same rate limiter.

### E. Monitoring and on-call alerts

CloudWatch collects SQS, Lambda and partner API metrics.

Important signals include:

- SQS ApproximateAgeOfOldestMessage.
- SQS ApproximateNumberOfMessagesVisible.
- SQS ApproximateNumberOfMessagesNotVisible.
- DLQ message count.
- Lambda concurrent executions and throttles.
- Partner HTTP 429 rate and successful delivery rate.

Suggested alerts:

1. **Critical queue-age alert:** Oldest message exceeds 120 seconds for two consecutive minutes. Page the on-call engineer.
2. **Partner throttling alert:** HTTP 429 rate exceeds 5% of partner attempts for two consecutive minutes. Notify the delivery service owner.

CloudWatch alarms can publish to SNS, which forwards notifications to the approved on-call notification channel.

## 4. Assumptions and unverified paths

- The source queue is assumed to be an SQS standard queue. Confirm whether it is standard or FIFO.
- The shared rate limiter is a proposed component and has not been implemented or tested.
- The 40–45 requests/second initial target is a conservative starting value, not a measured optimum.
- Retry queue implementation, visibility timeout and redrive settings must be verified against the actual SQS configuration.
- Partner Retry-After and idempotency-key support are unverified.
- The DLQ has not yet been inspected.
- CloudWatch alarm routing to the on-call engineer is a proposed design and must be configured.
- The diagram shows logical flows; exact AWS resource configuration must be validated before production use.
