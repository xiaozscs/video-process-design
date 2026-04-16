# Data Models — eBay Live Clip Extraction Platform

Inter-service message schemas, event payloads, and worker contracts.
All JSON. All timestamps are ISO 8601 UTC strings unless noted.

---

## 1. SQS Job Message

Produced by the **Job Dispatcher Lambda** after validating the SNS → S3 trigger.
Consumed by the **Step Functions trigger Lambda**.

**SQS Queue:** `ebay-live-pipeline-jobs.fifo`
**MessageGroupId:** `{seller_id}`
**MessageDeduplicationId:** `{stream_id}`

```json
{
  "schema_version": "1.0",
  "job_id": "v9a8b7c6-0000-0000-0000-000000000001",
  "stream_id": "ebay_live_stream_78901",
  "seller_id": "seller_12345",
  "s3": {
    "bucket": "ebay-live-raw",
    "recording_key": "raw/seller_12345/2026/04/16/ebay_live_stream_78901/recording.mp4",
    "metadata_key":  "raw/seller_12345/2026/04/16/ebay_live_stream_78901/metadata.json"
  },
  "metadata": {
    "stream_start_utc":  "2026-04-16T07:00:00Z",
    "stream_end_utc":    "2026-04-16T09:00:00Z",
    "duration_seconds":  7200,
    "category_id":       "293",
    "category_name":     "Consumer Electronics",
    "title":             "Saturday Electronics Showcase",
    "listing_ids":       ["123456789012", "987654321098"],
    "chat_log_key":      "raw/seller_12345/2026/04/16/ebay_live_stream_78901/chat.jsonl"
  },
  "dispatched_at": "2026-04-16T09:00:42Z"
}
```

---

## 2. Raw Metadata Sidecar (`metadata.json`)

Uploaded by the eBay Live platform alongside `recording.mp4`.
Triggers the pipeline when detected.

```json
{
  "stream_id":         "ebay_live_stream_78901",
  "seller_id":         "seller_12345",
  "stream_start_utc":  "2026-04-16T07:00:00Z",
  "stream_end_utc":    "2026-04-16T09:00:00Z",
  "duration_seconds":  7200,
  "category_id":       "293",
  "category_name":     "Consumer Electronics",
  "title":             "Saturday Electronics Showcase",
  "listing_ids":       ["123456789012", "987654321098"],
  "resolution":        "1920x1080",
  "fps":               30,
  "audio_channels":    2,
  "chat_log_key":      "raw/seller_12345/2026/04/16/ebay_live_stream_78901/chat.jsonl"
}
```

---

## 3. Step Functions Input / Output Payloads

### 3.1 Pipeline Execution Input

Passed to the Step Functions state machine on `StartExecution`.

```json
{
  "video_id":   "v9a8b7c6-0000-0000-0000-000000000001",
  "job_id":     "v9a8b7c6-0000-0000-0000-000000000001",
  "stream_id":  "ebay_live_stream_78901",
  "seller_id":  "seller_12345",
  "s3": {
    "bucket":        "ebay-live-raw",
    "recording_key": "raw/seller_12345/2026/04/16/ebay_live_stream_78901/recording.mp4",
    "metadata_key":  "raw/seller_12345/2026/04/16/ebay_live_stream_78901/metadata.json"
  },
  "metadata": {
    "stream_start_utc":  "2026-04-16T07:00:00Z",
    "stream_end_utc":    "2026-04-16T09:00:00Z",
    "duration_seconds":  7200,
    "category_id":       "293",
    "title":             "Saturday Electronics Showcase",
    "listing_ids":       ["123456789012"],
    "chat_log_key":      "raw/seller_12345/.../chat.jsonl"
  },
  "config": {
    "signal_config_s3_key":  "config/signal-weights.yaml",
    "signal_config_version": "abc123def456"
  }
}
```

---

### 3.2 Stage 1 (Analysis Workers) Output

All 4 analysis workers run in parallel. Step Functions merges their outputs.

```json
{
  "video_id": "v9a8b7c6-...",
  "stage_1": {
    "frame_extractor": {
      "status": "SUCCESS",
      "analysis_frames_manifest_s3": "analysis/v9a8b7c6/frames/manifest.json",
      "keyframes_dir_s3":            "analysis/v9a8b7c6/keyframes/",
      "audio_wav_s3":                "analysis/v9a8b7c6/audio/audio.wav",
      "frame_count":                 7200,
      "fps_extracted":               1.0,
      "duration_seconds":            7200
    },
    "asr": {
      "status": "SUCCESS",
      "transcript_s3": "analysis/v9a8b7c6/transcript.json",
      "word_count":    14322,
      "language":      "en",
      "model_version": "large-v3"
    },
    "scene_detector": {
      "status": "SUCCESS",
      "scenes_s3":   "analysis/v9a8b7c6/scenes.json",
      "scene_count": 412
    },
    "audio_analyzer": {
      "status": "SUCCESS",
      "audio_features_s3": "analysis/v9a8b7c6/audio_features.json"
    }
  }
}
```

---

### 3.3 Stage 2 (Signal Scorers) Output

All 7 scorers run in parallel. Outputs merged by Step Functions.

```json
{
  "video_id": "v9a8b7c6-...",
  "stage_2": {
    "keyword": {
      "status": "SUCCESS",
      "signal_timeline_s3": "analysis/v9a8b7c6/signals/keyword.json",
      "event_count": 284
    },
    "rekognition": {
      "status": "SUCCESS",
      "signal_timeline_s3": "analysis/v9a8b7c6/signals/rekognition.json",
      "event_count": 1802
    },
    "yolov8": {
      "status": "SUCCESS",
      "signal_timeline_s3": "analysis/v9a8b7c6/signals/yolov8.json",
      "event_count": 7200
    },
    "ocr": {
      "status": "SUCCESS",
      "signal_timeline_s3": "analysis/v9a8b7c6/signals/ocr.json",
      "event_count": 612
    },
    "prosody": {
      "status": "SUCCESS",
      "signal_timeline_s3": "analysis/v9a8b7c6/signals/prosody.json",
      "event_count": 7200
    },
    "audio_event": {
      "status": "SUCCESS",
      "signal_timeline_s3": "analysis/v9a8b7c6/signals/audio_event.json",
      "event_count": 48
    },
    "chat": {
      "status": "SUCCESS",
      "signal_timeline_s3": "analysis/v9a8b7c6/signals/chat.json",
      "event_count": 720
    },
    "combined_timeline_s3": "analysis/v9a8b7c6/signals/combined.json"
  }
}
```

---

### 3.4 Stage 3 (Clip Candidate Generation) Output

```json
{
  "video_id": "v9a8b7c6-...",
  "stage_3": {
    "status": "SUCCESS",
    "candidates_s3": "analysis/v9a8b7c6/candidates.json",
    "candidate_count": 18,
    "passed_quality_gates": 14,
    "top_score": 8.74,
    "config_version": "abc123def456"
  }
}
```

---

### 3.5 Stage 4 (LLM Scoring) Output

```json
{
  "video_id": "v9a8b7c6-...",
  "stage_4": {
    "status": "SUCCESS",
    "scored_count": 4,
    "skipped_count": 14,
    "llm_scores": [
      {
        "clip_id": "c1a2b3c4-...",
        "llm_score": 9.1,
        "rationale": "Strong price drop moment with clear product visibility and high energy delivery.",
        "model_id": "anthropic.claude-3-5-sonnet-20241022-v2:0",
        "prompt_version": "v1.2",
        "input_tokens": 1204,
        "output_tokens": 312
      }
    ],
    "total_input_tokens":  4816,
    "total_output_tokens": 1248,
    "estimated_cost_usd":  0.036
  }
}
```

---

### 3.6 Stage 5 (Output Delivery) Output

```json
{
  "video_id": "v9a8b7c6-...",
  "stage_5": {
    "status": "SUCCESS",
    "clips_extracted": 14,
    "clips_failed": 0,
    "mediaconvert_job_ids": [
      "1713261600000-abc123",
      "1713261600000-def456"
    ],
    "webhook_delivered": true,
    "webhook_status_code": 200
  }
}
```

---

## 4. Signal Timeline JSON Schema

Produced by each Stage 2 scorer and stored per-scorer in S3.
Combined into a single merged timeline by Stage 3.

**File:** `analysis/{video_id}/signals/{scorer}.json`

```json
{
  "schema_version": "1.0",
  "video_id":       "v9a8b7c6-...",
  "scorer":         "keyword",
  "generated_at":   "2026-04-16T09:12:00Z",
  "model_version":  "keyword-scorer-v1.1",

  "events": [
    {
      "timestamp_sec":  315.2,
      "duration_sec":   2.1,
      "signal_type":    "PRICE_DROP",
      "signal_value":   0.90,
      "raw_value":      0.90,
      "payload": {
        "phrase":              "price drop",
        "weight":              0.9,
        "transcript_context": "...this is a huge price drop folks..."
      }
    },
    {
      "timestamp_sec":  342.1,
      "duration_sec":   1.8,
      "signal_type":    "SCARCITY_CUE",
      "signal_value":   0.85,
      "raw_value":      0.85,
      "payload": {
        "phrase":              "only 2 left",
        "weight":              0.85,
        "transcript_context": "...hurry up only 2 left in stock..."
      }
    }
  ],

  "summary": {
    "event_count": 284,
    "peak_signal_value": 0.95,
    "peak_timestamp_sec": 412.7,
    "coverage_pct": 0.22
  }
}
```

**Combined timeline** (`combined.json`) merges all scorers:

```json
{
  "schema_version": "1.0",
  "video_id": "v9a8b7c6-...",
  "generated_at": "2026-04-16T09:14:00Z",
  "events": [
    {
      "timestamp_sec": 315.2,
      "duration_sec":  2.1,
      "scorer":        "keyword",
      "signal_type":   "PRICE_DROP",
      "signal_value":  0.90,
      "payload": { "phrase": "price drop" }
    },
    {
      "timestamp_sec": 315.8,
      "duration_sec":  0.0,
      "scorer":        "rekognition",
      "signal_type":   "PEAK_EXCITEMENT",
      "signal_value":  0.81,
      "payload": { "emotion": "HAPPY", "confidence": 0.94 }
    }
  ]
}
```

---

## 5. Clip Candidate Object

Produced by Stage 3, stored in `analysis/{video_id}/candidates.json`.
One element per candidate clip.

```json
{
  "schema_version": "1.0",
  "video_id":       "v9a8b7c6-...",
  "candidates": [
    {
      "clip_id":           "c1a2b3c4-0000-0000-0000-000000000001",
      "start_time":        312.5,
      "end_time":          372.5,
      "duration":          60.0,
      "peak_timestamp":    318.7,

      "composite_score":   8.12,
      "normalized_score":  7.95,
      "narrative_role":    "PRICE_REVEAL",

      "scorer_scores": {
        "keyword":     { "score": 8.5, "weight": 0.25, "weighted": 2.125 },
        "rekognition": { "score": 7.2, "weight": 0.15, "weighted": 1.08 },
        "yolov8":      { "score": 9.1, "weight": 0.20, "weighted": 1.82 },
        "ocr":         { "score": 7.8, "weight": 0.15, "weighted": 1.17 },
        "prosody":     { "score": 7.5, "weight": 0.10, "weighted": 0.75 },
        "audio_event": { "score": 6.0, "weight": 0.05, "weighted": 0.30 },
        "chat":        { "score": 9.3, "weight": 0.10, "weighted": 0.93 }
      },

      "quality_gates": {
        "min_duration":           true,
        "max_duration":           true,
        "product_visible":        true,
        "audio_ok":               true,
        "not_duplicate":          true,
        "scene_coherent":         true,
        "transcript_length":      true,
        "composite_threshold":    true
      },
      "passed_quality_gates": true,

      "signal_events": [
        {
          "timestamp_sec": 315.2,
          "scorer":        "keyword",
          "signal_type":   "PRICE_DROP",
          "signal_value":  0.90
        }
      ],

      "transcript_excerpt": "...this is a huge price drop folks, only 2 left at this price...",
      "keyframe_s3_key":    "analysis/v9a8b7c6/keyframes/frame_00318.jpg",

      "seller_baseline": {
        "scorer":       "keyword",
        "mean":         5.2,
        "std_dev":      1.4,
        "z_score":      2.36
      }
    }
  ]
}
```

---

## 6. LLM Score Response Object

Produced by Stage 4 Bedrock call per candidate.

### Request to Bedrock (Claude 3.5 Sonnet)

```json
{
  "anthropic_version": "bedrock-2023-05-31",
  "max_tokens": 512,
  "system": "You are a commerce video analyst...",
  "messages": [
    {
      "role": "user",
      "content": [
        {
          "type": "image",
          "source": {
            "type": "base64",
            "media_type": "image/jpeg",
            "data": "<base64-encoded-keyframe>"
          }
        },
        {
          "type": "text",
          "text": "Seller: seller_12345\nCategory: Consumer Electronics\nDuration: 60s\n..."
        }
      ]
    }
  ]
}
```

### LLM Response Object (parsed from Bedrock output)

```json
{
  "clip_id":       "c1a2b3c4-...",
  "llm_score":     9.1,
  "rationale":     "Strong price drop moment with clear product visibility and high energy delivery. Scarcity cue 'only 2 left' drives urgency. Recommend using as-is.",
  "hook_score":    8,
  "product_score": 9,
  "price_score":   10,
  "energy_score":  9,
  "cta_score":     8,
  "model_id":      "anthropic.claude-3-5-sonnet-20241022-v2:0",
  "prompt_version": "v1.2",
  "input_tokens":  1204,
  "output_tokens": 312,
  "latency_ms":    2840
}
```

### Final Score Merge

When LLM score is available:
```
final_score = 0.40 * composite_score + 0.60 * llm_score
```

When LLM score is skipped (non-fatal fallback):
```
final_score = composite_score
```

---

## 7. Webhook Payload

Delivered by Stage 5 to the eBay Ads platform (or downstream consumer) via HMAC-signed HTTP POST.

**Endpoint:** Configured per environment in `config/webhook.yaml`
**Method:** `POST`
**Signature Header:** `X-EBay-Clips-Signature: sha256=<hmac-hex>`
**Content-Type:** `application/json`

```json
{
  "schema_version": "1.0",
  "event":          "CLIPS_READY",
  "video_id":       "v9a8b7c6-...",
  "stream_id":      "ebay_live_stream_78901",
  "seller_id":      "seller_12345",
  "generated_at":   "2026-04-16T09:24:11Z",

  "clips": [
    {
      "clip_id":         "c1a2b3c4-...",
      "final_score":     8.74,
      "narrative_role":  "PRICE_REVEAL",
      "status":          "PENDING_REVIEW",
      "duration":        60.0,
      "start_time":      312.5,
      "end_time":        372.5,
      "listing_id":      "123456789012",
      "outputs": {
        "url_16_9":      "https://cdn.ebayclips.com/clips/c1a2b3c4_16x9.mp4",
        "url_9_16":      "https://cdn.ebayclips.com/clips/c1a2b3c4_9x16.mp4",
        "url_1_1":       "https://cdn.ebayclips.com/clips/c1a2b3c4_1x1.mp4",
        "thumbnail_url": "https://cdn.ebayclips.com/thumbnails/c1a2b3c4.jpg"
      }
    }
  ],

  "summary": {
    "total_candidates":  18,
    "passed_gates":      14,
    "pipeline_latency_min": 23.5
  }
}
```

**Retry policy:** 3 attempts, exponential backoff (1s, 4s, 16s), dead-letter to SQS.
**Signature verification:**
```python
import hmac, hashlib
expected = hmac.new(secret.encode(), body_bytes, hashlib.sha256).hexdigest()
assert f"sha256={expected}" == request.headers["X-EBay-Clips-Signature"]
```

---

## 8. MediaConvert Callback Event

Published to SNS by AWS MediaConvert on job completion/failure.
Consumed by the **Stage 5 completion Lambda** to finalize output records.

```json
{
  "version":     "0",
  "id":          "evt-12345",
  "source":      "aws.mediaconvert",
  "detail-type": "MediaConvert Job State Change",
  "detail": {
    "status":    "COMPLETE",
    "jobId":     "1713261600000-abc123",
    "userMetadata": {
      "video_id": "v9a8b7c6-...",
      "clip_id":  "c1a2b3c4-...",
      "purpose":  "multi_format_encode"
    },
    "outputGroupDetails": [
      {
        "outputDetails": [
          {
            "outputFilePaths": [
              "s3://ebay-live-output/clips/v9a8b7c6/c1a2b3c4/c1a2b3c4_16x9.mp4"
            ],
            "durationInMs": 60000,
            "videoDetails": { "widthInPx": 1920, "heightInPx": 1080 }
          }
        ]
      }
    ]
  }
}
```

---

## 9. Chat Log Format (`chat.jsonl`)

One JSON object per line. Streamed alongside live recording.

```jsonl
{"timestamp_sec": 312.1, "user_id": "u_abc", "message": "what's the price??", "type": "comment"}
{"timestamp_sec": 312.4, "user_id": "u_def", "message": "BUY BUY BUY", "type": "comment"}
{"timestamp_sec": 313.0, "user_id": "u_ghi", "message": "", "type": "purchase", "listing_id": "123456789012", "amount": 299.99}
{"timestamp_sec": 314.2, "user_id": "u_jkl", "message": "only 2 left omg", "type": "comment"}
```

**Purchase-intent keywords tracked by chat scorer:**
`buy`, `buying`, `bought`, `price`, `how much`, `add to cart`, `checkout`, `sold`, `mine`, `want`, `need`, `send link`, `where to buy`, `deal`

---

## 10. Worker Environment Variable Contracts

All workers read configuration from environment variables injected at pod startup by EKS.
Sensitive values sourced from AWS Secrets Manager.

### Common (all workers)

| Variable | Description |
|----------|-------------|
| `AWS_REGION` | e.g. `us-east-1` |
| `S3_ANALYSIS_BUCKET` | e.g. `ebay-live-analysis` |
| `S3_RAW_BUCKET` | e.g. `ebay-live-raw` |
| `SIGNAL_CONFIG_S3_KEY` | e.g. `config/signal-weights.yaml` |
| `REDIS_HOST` | ElastiCache endpoint |
| `DB_SECRET_ARN` | Secrets Manager ARN for DB credentials |
| `LOG_LEVEL` | `INFO` / `DEBUG` |

### Stage 1 — Frame Extractor

| Variable | Description |
|----------|-------------|
| `ANALYSIS_FPS` | Frames/sec to extract for analysis (default: `1`) |
| `KEYFRAME_FPS` | Keyframes/sec to extract (default: `0.1`) |
| `OUTPUT_FORMAT` | Frame image format, e.g. `jpg` |
| `FFMPEG_THREADS` | FFmpeg thread count (default: `4`) |

### Stage 1 — ASR (Whisper)

| Variable | Description |
|----------|-------------|
| `WHISPER_MODEL` | e.g. `large-v3` |
| `WHISPER_DEVICE` | `cuda` or `cpu` |
| `WHISPER_LANGUAGE` | e.g. `en` |
| `WHISPER_INITIAL_PROMPT` | eBay commerce domain prompt string |

### Stage 2 — Keyword Scorer

| Variable | Description |
|----------|-------------|
| `KEYWORD_PHRASE_BANK_S3` | S3 key for phrase bank YAML |
| `MIN_SIGNAL_VALUE` | Minimum signal value to emit (default: `0.3`) |

### Stage 2 — Rekognition Scorer

| Variable | Description |
|----------|-------------|
| `REKOGNITION_MAX_FACES` | Max faces per frame (default: `5`) |
| `REKOGNITION_MIN_CONFIDENCE` | Min detection confidence (default: `0.7`) |

### Stage 2 — YOLOv8 Product Detector

| Variable | Description |
|----------|-------------|
| `YOLOV8_MODEL_S3` | S3 key for custom .pt weights |
| `YOLOV8_CONFIDENCE` | Detection confidence threshold (default: `0.5`) |
| `YOLOV8_DEVICE` | `cuda` or `cpu` |

### Stage 2 — Chat Velocity Integrator

| Variable | Description |
|----------|-------------|
| `CHAT_VELOCITY_WINDOW_SEC` | Rolling window for velocity (default: `60`) |
| `CHAT_PURCHASE_KEYWORDS_S3` | S3 key for purchase-intent keyword list |

### Stage 3 — Clip Candidate Generator

| Variable | Description |
|----------|-------------|
| `MIN_CLIP_DURATION_SEC` | Default `20` |
| `MAX_CLIP_DURATION_SEC` | Default `90` |
| `CLIP_WINDOW_PRE_SEC` | Pre-peak expansion (default: `15`) |
| `CLIP_WINDOW_POST_SEC` | Post-peak expansion (default: `30`) |
| `MIN_COMPOSITE_SCORE` | Quality gate threshold (default: `5.0`) |
| `DEDUP_COSINE_THRESHOLD` | CLIP embedding similarity gate (default: `0.92`) |
| `SELLER_BASELINE_BUCKET` | S3 bucket for seller baselines |

### Stage 4 — LLM Scorer

| Variable | Description |
|----------|-------------|
| `BEDROCK_MODEL_ID` | `anthropic.claude-3-5-sonnet-20241022-v2:0` |
| `LLM_TOP_PCT` | Top % of candidates to score (default: `0.20`) |
| `LLM_MAX_PER_VIDEO` | Max LLM calls per video (default: `8`) |
| `LLM_MIN_PER_VIDEO` | Min LLM calls per video (default: `3`) |
| `PROMPT_VERSION` | e.g. `v1.2` |
| `PROMPT_TEMPLATE_S3` | S3 key for prompt template YAML |

---

## 11. Signal Config YAML Schema

Loaded at runtime from S3. Controls scorer weights and thresholds.
Updating this file in S3 takes effect on the next pipeline run without redeployment.

**S3 Key:** `config/signal-weights.yaml`

```yaml
version: "1.3"
updated_at: "2026-04-15T14:00:00Z"

scorer_weights:
  keyword:     0.25
  rekognition: 0.15
  yolov8:      0.20
  ocr:         0.15
  prosody:     0.10
  audio_event: 0.05
  chat:        0.10

# Sum must equal 1.0. Validated at load time.

thresholds:
  min_composite_score:    5.0
  auto_approve_score:     9.5
  llm_scoring_top_pct:    0.20
  llm_max_per_video:      8
  dedup_cosine_threshold: 0.92

clip_window:
  pre_peak_sec:   15
  post_peak_sec:  30
  min_duration:   20
  max_duration:   90

keyword_weights:
  # Commerce-specific phrase bank with per-phrase signal weights (0–1)
  price_drop:        0.90
  only_N_left:       0.85
  going_going_gone:  0.88
  buy_it_now:        0.80
  free_shipping:     0.60
  limited_time:      0.75
  just_dropped:      0.70
  lowest_price:      0.82
  brand_new:         0.55
  exclusive_deal:    0.78

rekognition:
  emotion_weights:
    HAPPY:     1.0
    SURPRISED: 0.8
    EXCITED:   1.0
    CALM:      0.2
    SAD:       0.0
    ANGRY:     0.0
    DISGUSTED: 0.0
    CONFUSED:  0.3
  min_face_confidence: 0.70

chat:
  velocity_window_sec:     60
  velocity_peak_threshold: 80.0   # msgs/min to trigger high signal
  purchase_intent_boost:   0.15   # additive boost per purchase-intent keyword match
```
