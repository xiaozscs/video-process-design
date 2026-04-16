# Design: 01 — Video Ingestion Layer

## Overview

The ingestion layer is the entry point for all video recordings into the platform. It is responsible for:
1. Accepting uploaded recordings from the eBay Live Recording System
2. Organizing files in S3 with a consistent naming convention
3. Publishing job messages to the processing queue
4. Deduplicating incoming jobs to prevent reprocessing
5. Validating minimum file requirements before enqueuing

This layer must be reliable above all else — a missed ingestion event means a missed clip extraction job.

---

## Inputs

| Input | Description |
|---|---|
| MP4 video file | The raw eBay Live stream recording |
| Metadata sidecar | JSON file uploaded alongside the video containing stream metadata |
| (Optional) Chat log | JSON file containing the live chat event stream for the recording |

---

## Outputs

| Output | Destination | Description |
|---|---|---|
| Raw video file | `s3://ebay-live-raw-videos/` | Stored with deterministic key |
| Job message | SQS `main-job-queue` | Triggers the processing pipeline |
| Video record | PostgreSQL `videos` table | Initial record with status `QUEUED` |

---

## S3 Bucket Design

### Buckets

| Bucket Name | Purpose | Lifecycle Policy |
|---|---|---|
| `ebay-live-raw-videos` | Source recordings (immutable) | Transition to Glacier after 90 days; delete after 365 days |
| `ebay-live-processing` | Intermediate analysis artifacts | Delete after 30 days |
| `ebay-live-clips` | Final extracted clip videos | No auto-expiry (marketing team manages) |
| `ebay-live-thumbnails` | Clip thumbnail images | No auto-expiry |
| `ebay-live-models` | ML model artifacts | Versioned, no auto-expiry |

### Raw Video Key Structure

```
ebay-live-raw-videos/
  {YYYY}/{MM}/{DD}/{seller_id}/{stream_id}/
    recording.mp4
    metadata.json
    chat_log.json        (optional)
```

**Example:**
```
ebay-live-raw-videos/2026/04/16/seller_abc123/stream_xyz789/recording.mp4
ebay-live-raw-videos/2026/04/16/seller_abc123/stream_xyz789/metadata.json
```

### Metadata Sidecar JSON Schema

```json
{
  "stream_id": "stream_xyz789",
  "seller_id": "seller_abc123",
  "seller_name": "TechDeals_Official",
  "stream_title": "iPhone 15 Pro Flash Sale - Limited Stock!",
  "stream_started_at": "2026-04-16T18:00:00Z",
  "stream_ended_at": "2026-04-16T20:13:45Z",
  "stream_duration_seconds": 7825,
  "category_id": "cell_phones",
  "category_name": "Cell Phones & Smartphones",
  "peak_concurrent_viewers": 3420,
  "total_chat_messages": 8901,
  "recording_format": "mp4",
  "video_codec": "h264",
  "audio_codec": "aac",
  "resolution": "1920x1080",
  "frame_rate": 30,
  "file_size_bytes": 4291680256,
  "s3_key": "2026/04/16/seller_abc123/stream_xyz789/recording.mp4"
}
```

### Chat Log JSON Schema

```json
{
  "stream_id": "stream_xyz789",
  "messages": [
    {
      "timestamp_seconds": 123.4,
      "user_id": "user_hashed_12345",
      "message": "omg I need this!!!",
      "message_type": "chat",
      "reactions": ["❤️", "🔥"]
    }
  ]
}
```

---

## Ingestion Trigger Flow

```
eBay Live Recording System
    │
    │  HTTP PUT (multipart upload or presigned URL)
    ▼
S3: ebay-live-raw-videos/{key}/recording.mp4
S3: ebay-live-raw-videos/{key}/metadata.json
    │
    │  S3 Event Notification (s3:ObjectCreated:*)
    │  Filter: suffix = "metadata.json"  ← triggers on metadata, not MP4
    │  (avoids triggering before both files are uploaded)
    ▼
SNS Topic: arn:aws:sns:us-east-1:{account}:video-ingest-events
    │
    ├─────────────────────────────────────────┐
    ▼                                         ▼
SQS Queue: main-job-queue              SQS Queue: chat-data-queue
(processing pipeline)                  (chat velocity pre-loader)
```

**Why trigger on `metadata.json` and not `recording.mp4`:**
The MP4 upload may take several minutes for large files. Triggering on the metadata sidecar (which is always tiny and uploaded last by the recording system) guarantees both the video and metadata are available before the pipeline starts.

---

## Job Dispatcher (Lambda Function)

The Job Dispatcher is a Lambda function subscribed to `main-job-queue`. It runs on every SQS message.

### Responsibilities

1. **Parse** the SQS message body (S3 event notification)
2. **Load** the metadata sidecar from S3
3. **Validate** the job (see validation rules below)
4. **Deduplicate** against Redis using `stream_id` as the key
5. **Write** initial record to the `videos` table with `status = QUEUED`
6. **Start** AWS Step Functions execution
7. **Delete** the SQS message on success (Lambda auto-handles this)
8. **On failure**: do not delete message → SQS retries → after 3 attempts → DLQ

### Validation Rules

| Rule | Check | Action on Failure |
|---|---|---|
| Video file exists | S3 HeadObject on `recording.mp4` key | Reject: `VALIDATION_FAILED` |
| Metadata parseable | Valid JSON with required fields | Reject: `VALIDATION_FAILED` |
| Minimum duration | `stream_duration_seconds >= 300` (5 min) | Reject: `TOO_SHORT` |
| Maximum duration | `stream_duration_seconds <= 28800` (8 hours) | Reject: `TOO_LONG` |
| File size | `file_size_bytes >= 10_000_000` (10 MB) | Reject: `FILE_TOO_SMALL` |
| No duplicate | Redis `SETNX ebay-live:dedup:{stream_id}` with TTL 48h | Reject: `DUPLICATE` |
| Supported codec | `video_codec in ["h264", "h265", "vp9"]` | Reject: `UNSUPPORTED_CODEC` |

### Deduplication Logic

```python
import redis

r = redis.Redis(host=REDIS_HOST)

def is_duplicate(stream_id: str) -> bool:
    # SETNX: set only if not exists; returns 1 if set, 0 if already exists
    result = r.set(
        name=f"ebay-live:dedup:{stream_id}",
        value="1",
        nx=True,          # Only set if Not eXists
        ex=172800         # TTL: 48 hours
    )
    return result is None  # None means key already existed

def handle_duplicate(stream_id: str, job_id: str):
    # Log and write to rejected_jobs table; do NOT raise exception
    # (raising would cause SQS to retry which is wrong for duplicates)
    logger.warning(f"Duplicate stream_id={stream_id}, job_id={job_id}")
    write_rejected_job(stream_id, "DUPLICATE")
```

### Step Functions Input Payload

```json
{
  "job_id": "job_20260416_abc123",
  "stream_id": "stream_xyz789",
  "seller_id": "seller_abc123",
  "s3_raw_bucket": "ebay-live-raw-videos",
  "s3_raw_key": "2026/04/16/seller_abc123/stream_xyz789/recording.mp4",
  "s3_processing_prefix": "stream_xyz789",
  "s3_metadata_key": "2026/04/16/seller_abc123/stream_xyz789/metadata.json",
  "s3_chat_key": "2026/04/16/seller_abc123/stream_xyz789/chat_log.json",
  "has_chat_log": true,
  "stream_duration_seconds": 7825,
  "category_id": "cell_phones",
  "enqueued_at": "2026-04-16T20:15:00Z"
}
```

---

## SQS Queue Configuration

### main-job-queue

```hcl
# Terraform resource reference
resource "aws_sqs_queue" "main_job_queue" {
  name                       = "ebay-live-main-job-queue"
  visibility_timeout_seconds = 900   # 15 min: longer than any stage
  message_retention_seconds  = 86400 # 24 hours
  receive_wait_time_seconds  = 20    # Long polling
  
  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.main_job_dlq.arn
    maxReceiveCount     = 3
  })
}

resource "aws_sqs_queue" "main_job_dlq" {
  name                      = "ebay-live-main-job-dlq"
  message_retention_seconds = 1209600  # 14 days
}
```

### chat-data-queue

```hcl
resource "aws_sqs_queue" "chat_data_queue" {
  name                       = "ebay-live-chat-data-queue"
  visibility_timeout_seconds = 60
  message_retention_seconds  = 3600  # 1 hour (chat data is time-sensitive)
  receive_wait_time_seconds  = 20
}
```

---

## SNS Topic Configuration

```hcl
resource "aws_sns_topic" "video_ingest_events" {
  name = "video-ingest-events"
}

# S3 bucket notification → SNS
resource "aws_s3_bucket_notification" "raw_videos_notification" {
  bucket = aws_s3_bucket.raw_videos.id

  topic {
    topic_arn     = aws_sns_topic.video_ingest_events.arn
    events        = ["s3:ObjectCreated:*"]
    filter_suffix = "metadata.json"
  }
}

# SNS → main-job-queue
resource "aws_sns_topic_subscription" "main_queue_subscription" {
  topic_arn = aws_sns_topic.video_ingest_events.arn
  protocol  = "sqs"
  endpoint  = aws_sqs_queue.main_job_queue.arn
}

# SNS → chat-data-queue
resource "aws_sns_topic_subscription" "chat_queue_subscription" {
  topic_arn = aws_sns_topic.video_ingest_events.arn
  protocol  = "sqs"
  endpoint  = aws_sqs_queue.chat_data_queue.arn
}
```

---

## Chat Data Pre-loader

A separate Lambda function consumes from `chat-data-queue`. It reads the `chat_log.json` from S3 and preprocesses it into the signal format expected by the Chat Velocity Integrator in Stage 2.

```
Input:  chat_log.json (raw messages with timestamps)
Output: s3://ebay-live-processing/{stream_id}/signals/chat_raw.json
```

This runs in parallel with Stage 1 — by the time Stage 2 starts, the chat data is already pre-loaded.

### Chat Pre-processing

```python
def preprocess_chat(messages: list[dict], duration_seconds: int) -> dict:
    """
    Converts raw chat messages into a per-second event timeline.
    Returns a dict with keys: 'message_rate', 'sentiment_score', 'intent_score'
    each being an array of length duration_seconds.
    """
    message_rate = [0] * duration_seconds
    sentiment_score = [0.0] * duration_seconds
    intent_score = [0.0] * duration_seconds

    for msg in messages:
        t = int(msg["timestamp_seconds"])
        if t >= duration_seconds:
            continue
        message_rate[t] += 1
        sentiment_score[t] += compute_sentiment(msg["message"])
        intent_score[t] += compute_purchase_intent(msg["message"])

    return {
        "message_rate": message_rate,
        "sentiment_score": sentiment_score,
        "intent_score": intent_score
    }

PURCHASE_INTENT_KEYWORDS = [
    "buying", "buy this", "need this", "where can i get",
    "link?", "price?", "how much", "sold!", "ordered",
    "add to cart", "checkout", "gimme", "i want this"
]

def compute_purchase_intent(message: str) -> float:
    msg_lower = message.lower()
    matches = sum(1 for kw in PURCHASE_INTENT_KEYWORDS if kw in msg_lower)
    return min(1.0, matches * 0.33)
```

---

## Error Handling

| Error Type | Handling Strategy |
|---|---|
| S3 upload fails (network issue) | Retry handled by the eBay Live Recording System (not this platform's responsibility) |
| SNS notification not delivered | SNS has built-in retry; SQS DLQ for final failures |
| Lambda dispatcher crashes | SQS `maxReceiveCount=3` → DLQ after 3 failures |
| Step Functions execution fails to start | Lambda catches exception, writes to `rejected_jobs` DB table, logs to CloudWatch |
| Duplicate stream_id detected | Silent drop — logged but not an error |
| Invalid metadata JSON | Reject with `VALIDATION_FAILED`, write to `rejected_jobs`, do not retry |

---

## Monitoring & Alerts

| Metric | Threshold | Alert |
|---|---|---|
| `main-job-queue` depth | > 200 messages | PagerDuty: scaling required |
| `main-job-dlq` message count | > 5 messages | PagerDuty: investigate failures |
| Lambda dispatcher error rate | > 1% | CloudWatch alarm |
| Jobs rejected (VALIDATION_FAILED) | > 10/hour | CloudWatch alarm: upstream issue |
| Duplicate detection rate | > 5% | CloudWatch alarm: possible re-upload bug |

---

## Security

- `ebay-live-raw-videos` bucket: `BlockPublicAccess = true` on all settings
- Bucket policy: only `eBayLiveRecordingSystem` IAM role may `s3:PutObject`
- Lambda dispatcher role: `s3:GetObject` on raw-videos, `s3:PutObject` on processing, `sqs:DeleteMessage`, `states:StartExecution`, `redis:Set/Get`
- S3 server-side encryption: SSE-S3 (AES-256) for raw videos; SSE-KMS for clips
- All S3 access logs enabled; shipped to CloudWatch Logs

---

## Implementation Notes

- The Job Dispatcher Lambda must use **SQS batch processing** (batch size = 1 for now; increase to 5 after stabilization) to avoid one bad message blocking others
- Lambda timeout must be set to **30 seconds** (S3 HeadObject + Redis + DB write + Step Functions start = typically < 5 seconds, but allow headroom)
- Lambda memory: **512 MB** (no compute-intensive operations)
- Lambda concurrency limit: **100** to prevent thundering-herd on Redis in bursts
- Use Lambda Powertools for Python: structured logging, tracing (X-Ray), and metrics
