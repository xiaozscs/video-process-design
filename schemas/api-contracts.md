# API Contracts — eBay Live Clip Extraction Platform

All endpoints are served by the **FastAPI** Review UI backend.

- **Base URL:** `https://api.ebayclips.internal/api/v1`
- **Auth:** AWS Cognito JWT Bearer token on all endpoints except `/health`
- **Content-Type:** `application/json` for all request/response bodies
- **Pagination:** cursor-based (`next_cursor` / `prev_cursor`) unless noted
- **Versioning:** URI-path versioned (`/api/v1/`)
- **Error envelope:** all errors return `{ "error": { "code": string, "message": string, "detail": any } }`

---

## Auth Header

All authenticated endpoints require:

```
Authorization: Bearer <cognito-id-token>
```

Cognito User Pool enforces role claims:
- `reviewer` — read + review actions
- `admin` — read + review + analytics + config

---

## Endpoints

### 1. Health Check

#### `GET /health`

No auth required.

**Response 200:**
```json
{
  "status": "ok",
  "version": "1.4.2",
  "db": "ok",
  "redis": "ok",
  "timestamp": "2026-04-16T10:22:00Z"
}
```

---

### 2. Clips

#### `GET /api/v1/clips`

List clip candidates with filtering and pagination.

**Query Parameters:**

| Parameter      | Type    | Required | Description |
|----------------|---------|----------|-------------|
| `status`       | string  | No       | Filter by clip status: `PENDING_REVIEW`, `APPROVED`, `REJECTED`, `AUTO_APPROVED`, `EXPORTED` |
| `seller_id`    | string  | No       | Filter by seller ID |
| `category_id`  | string  | No       | Filter by eBay category ID |
| `min_score`    | float   | No       | Minimum `final_score` (0–10) |
| `max_score`    | float   | No       | Maximum `final_score` (0–10) |
| `narrative_role` | string | No     | Filter by role: `HOOK`, `PRODUCT_DEMO`, `PRICE_REVEAL`, `SCARCITY`, `CALL_TO_ACTION`, etc. |
| `created_after` | string | No      | ISO 8601 datetime |
| `created_before` | string | No     | ISO 8601 datetime |
| `limit`        | integer | No       | Page size, default `20`, max `100` |
| `cursor`       | string  | No       | Opaque cursor from previous response |
| `sort_by`      | string  | No       | `final_score` (default), `created_at`, `duration` |
| `sort_dir`     | string  | No       | `desc` (default), `asc` |

**Response 200:**
```json
{
  "clips": [
    {
      "clip_id": "c1a2b3c4-0000-0000-0000-000000000001",
      "video_id": "v9a8b7c6-0000-0000-0000-000000000001",
      "seller_id": "seller_12345",
      "stream_title": "Saturday Electronics Showcase",
      "category_name": "Consumer Electronics",
      "start_time": 312.5,
      "end_time": 372.5,
      "duration": 60.0,
      "final_score": 8.74,
      "composite_score": 8.12,
      "llm_score": 9.10,
      "narrative_role": "PRICE_REVEAL",
      "status": "PENDING_REVIEW",
      "cdn_thumbnail_url": "https://cdn.ebayclips.com/thumbnails/c1a2b3c4.jpg",
      "cdn_url_16_9": "https://cdn.ebayclips.com/clips/c1a2b3c4_16x9.mp4",
      "created_at": "2026-04-16T08:14:22Z"
    }
  ],
  "total_count": 243,
  "next_cursor": "eyJjcmVhdGVkX2F0IjoiMjAyNi0wNC0xNlQwODoxNDoyMloiLCJjbGlwX2lkIjoiYzFhMmIzYzQifQ==",
  "prev_cursor": null
}
```

**Error Responses:**
- `400 Bad Request` — invalid filter parameter value
- `401 Unauthorized` — missing or invalid token
- `403 Forbidden` — insufficient role

---

#### `GET /api/v1/clips/{clip_id}`

Full clip detail including signal timeline, per-scorer scores, and quality gate results.

**Path Parameters:**

| Parameter | Type   | Required | Description |
|-----------|--------|----------|-------------|
| `clip_id` | UUID   | Yes      | Clip UUID   |

**Response 200:**
```json
{
  "clip_id": "c1a2b3c4-0000-0000-0000-000000000001",
  "video_id": "v9a8b7c6-0000-0000-0000-000000000001",
  "seller_id": "seller_12345",

  "video": {
    "stream_id": "ebay_live_stream_78901",
    "stream_title": "Saturday Electronics Showcase",
    "stream_start_utc": "2026-04-16T07:00:00Z",
    "stream_end_utc": "2026-04-16T09:00:00Z",
    "category_name": "Consumer Electronics",
    "recording_url": "https://cdn.ebayclips.com/recordings/v9a8b7c6.mp4"
  },

  "temporal": {
    "start_time": 312.5,
    "end_time": 372.5,
    "duration": 60.0
  },

  "scores": {
    "final_score": 8.74,
    "composite_score": 8.12,
    "llm_score": 9.10,
    "normalized_score": 7.95,
    "llm_skipped": false,
    "llm_rationale": "Strong price drop moment with clear product visibility and high energy delivery. Scarcity cue 'only 2 left' drives urgency.",
    "per_scorer": {
      "keyword":     { "score": 8.5, "matched_phrases": ["only 2 left", "price drop", "buy it now"] },
      "rekognition": { "score": 7.2, "peak_excitement": 0.81, "avg_emotion": "HAPPY" },
      "yolov8":      { "score": 9.1, "product_visibility_pct": 0.94, "top_class": "product_close_up" },
      "ocr":         { "score": 7.8, "price_found": true, "detected_price": "$299.99" },
      "prosody":     { "score": 7.5, "peak_speaking_rate": 4.6, "avg_energy_db": -18.2 },
      "audio_event": { "score": 6.0, "events": [] },
      "chat":        { "score": 9.3, "peak_velocity_per_min": 148.0, "purchase_keywords_count": 12 }
    }
  },

  "narrative_role": "PRICE_REVEAL",

  "quality_gates": {
    "min_duration": true,
    "max_duration": true,
    "product_visible": true,
    "audio_ok": true,
    "not_duplicate": true,
    "scene_coherent": true,
    "transcript_length": true,
    "composite_threshold": true
  },

  "signal_timeline": [
    {
      "timestamp_sec": 315.2,
      "scorer": "keyword",
      "signal_type": "PRICE_DROP",
      "signal_value": 0.9,
      "payload": { "phrase": "price drop", "transcript_context": "...this is a huge price drop folks..." }
    },
    {
      "timestamp_sec": 318.7,
      "scorer": "chat",
      "signal_type": "CHAT_VELOCITY_PEAK",
      "signal_value": 0.95,
      "payload": { "velocity_per_min": 148.0 }
    },
    {
      "timestamp_sec": 342.1,
      "scorer": "keyword",
      "signal_type": "SCARCITY_CUE",
      "signal_value": 0.85,
      "payload": { "phrase": "only 2 left" }
    }
  ],

  "catalog_match": {
    "listing_id": "123456789012",
    "item_title": "Samsung 65-inch QLED 4K Smart TV",
    "current_price": 299.99,
    "currency": "USD",
    "match_score": 0.94,
    "listing_url": "https://www.ebay.com/itm/123456789012"
  },

  "outputs": {
    "cdn_url_16_9": "https://cdn.ebayclips.com/clips/c1a2b3c4_16x9.mp4",
    "cdn_url_9_16": "https://cdn.ebayclips.com/clips/c1a2b3c4_9x16.mp4",
    "cdn_url_1_1":  "https://cdn.ebayclips.com/clips/c1a2b3c4_1x1.mp4",
    "cdn_thumbnail_url": "https://cdn.ebayclips.com/thumbnails/c1a2b3c4.jpg",
    "cdn_preview_gif":   "https://cdn.ebayclips.com/previews/c1a2b3c4.gif"
  },

  "review": {
    "status": "PENDING_REVIEW",
    "reviewed_by": null,
    "reviewed_at": null,
    "reject_reason": null,
    "review_notes": null,
    "trim_start": null,
    "trim_end": null
  },

  "created_at": "2026-04-16T08:14:22Z",
  "updated_at": "2026-04-16T08:14:22Z"
}
```

**Error Responses:**
- `404 Not Found` — clip not found

---

#### `PATCH /api/v1/clips/{clip_id}/status`

Approve or reject a clip. Records a human review entry.

**Path Parameters:**

| Parameter | Type | Required | Description |
|-----------|------|----------|-------------|
| `clip_id` | UUID | Yes      | Clip UUID   |

**Request Body:**
```json
{
  "decision": "APPROVED",
  "reject_reason": null,
  "notes": "Great scarcity moment, clear product shot.",
  "reviewer_scores": {
    "hook_quality": 4,
    "product_visibility": 5,
    "price_clarity": 4,
    "energy_level": 5,
    "overall_ad_quality": 4
  },
  "trim_start": null,
  "trim_end": null
}
```

| Field | Type | Required | Allowed Values |
|-------|------|----------|----------------|
| `decision` | string | Yes | `APPROVED`, `REJECTED` |
| `reject_reason` | string | If REJECTED | See reject reason enum |
| `notes` | string | No | Free text, max 1000 chars |
| `reviewer_scores` | object | No | Each field 1–5 integer |
| `trim_start` | float | No | Seconds; triggers re-encode |
| `trim_end` | float | No | Seconds; triggers re-encode |

**Response 200:**
```json
{
  "clip_id": "c1a2b3c4-0000-0000-0000-000000000001",
  "status": "APPROVED",
  "reviewed_by": "user_abc123",
  "reviewed_at": "2026-04-16T10:30:00Z"
}
```

**Error Responses:**
- `400 Bad Request` — missing `reject_reason` when decision is `REJECTED`
- `409 Conflict` — clip already reviewed (use force flag to override)

---

#### `POST /api/v1/clips/{clip_id}/trim`

Submit new trim coordinates for a clip. Triggers async re-encode via MediaConvert.

**Request Body:**
```json
{
  "trim_start": 315.0,
  "trim_end": 368.0,
  "reason": "Trim opening few seconds of dead air"
}
```

**Response 202 Accepted:**
```json
{
  "clip_id": "c1a2b3c4-0000-0000-0000-000000000001",
  "job_id": "mediaconvert-job-xyz789",
  "status": "TRIM_PENDING",
  "estimated_completion_sec": 90
}
```

**Error Responses:**
- `400 Bad Request` — `trim_start >= trim_end`, or coordinates outside original clip bounds
- `409 Conflict` — re-encode already in progress for this clip

---

### 3. Reviews / Feedback

#### `POST /api/v1/reviews/{clip_id}/feedback`

Submit detailed structured feedback for a clip (used for ML training signal quality).
Can be submitted independently of an approve/reject decision, or alongside it.

**Request Body:**
```json
{
  "signal_feedback": [
    {
      "scorer": "keyword",
      "signal_type": "SCARCITY_CUE",
      "timestamp_sec": 342.1,
      "is_correct": true,
      "comment": null
    },
    {
      "scorer": "rekognition",
      "signal_type": "PEAK_EXCITEMENT",
      "timestamp_sec": 320.5,
      "is_correct": false,
      "comment": "Seller looks nervous, not excited"
    }
  ],
  "missed_signals": [
    {
      "timestamp_sec": 355.0,
      "suggested_type": "PRICE_DROP",
      "comment": "Clear price comparison shown on screen"
    }
  ],
  "overall_score_accurate": true,
  "notes": "Good clip but LLM missed the secondary price comparison."
}
```

**Response 201 Created:**
```json
{
  "feedback_id": "fb_abc123",
  "clip_id": "c1a2b3c4-0000-0000-0000-000000000001",
  "recorded_at": "2026-04-16T10:35:00Z"
}
```

---

### 4. Streams

#### `GET /api/v1/streams`

List processed streams with summary stats.

**Query Parameters:**

| Parameter      | Type    | Required | Description |
|----------------|---------|----------|-------------|
| `seller_id`    | string  | No       | Filter by seller |
| `status`       | string  | No       | Pipeline status filter |
| `created_after` | string | No      | ISO 8601 datetime |
| `limit`        | integer | No       | Default 20, max 100 |
| `cursor`       | string  | No       | Pagination cursor |

**Response 200:**
```json
{
  "streams": [
    {
      "video_id": "v9a8b7c6-0000-0000-0000-000000000001",
      "stream_id": "ebay_live_stream_78901",
      "seller_id": "seller_12345",
      "title": "Saturday Electronics Showcase",
      "category_name": "Consumer Electronics",
      "stream_start_utc": "2026-04-16T07:00:00Z",
      "stream_end_utc": "2026-04-16T09:00:00Z",
      "duration_seconds": 7200,
      "status": "COMPLETED",
      "candidate_count": 18,
      "approved_count": 7,
      "completed_at": "2026-04-16T09:24:11Z"
    }
  ],
  "next_cursor": "eyJ2aWRlb19pZCI6InY5YThiN2M2In0=",
  "total_count": 1042
}
```

---

#### `GET /api/v1/streams/{video_id}`

Full stream detail.

**Response 200:**
```json
{
  "video_id": "v9a8b7c6-0000-0000-0000-000000000001",
  "stream_id": "ebay_live_stream_78901",
  "seller_id": "seller_12345",
  "title": "Saturday Electronics Showcase",
  "category_name": "Consumer Electronics",
  "listing_ids": ["123456789012", "987654321098"],
  "stream_start_utc": "2026-04-16T07:00:00Z",
  "stream_end_utc": "2026-04-16T09:00:00Z",
  "duration_seconds": 7200,
  "status": "COMPLETED",
  "step_function_arn": "arn:aws:states:us-east-1:123456789012:execution:ClipPipeline:v9a8b7c6",
  "dispatched_at": "2026-04-16T09:00:42Z",
  "completed_at": "2026-04-16T09:24:11Z",
  "candidate_count": 18,
  "approved_count": 7,
  "pipeline_latency_min": 23.5,
  "clips_summary": {
    "PENDING_REVIEW": 11,
    "APPROVED": 5,
    "AUTO_APPROVED": 2,
    "REJECTED": 0
  }
}
```

---

### 5. Analytics

#### `GET /api/v1/analytics/overview`

Platform-wide KPI summary. Admin role required.

**Query Parameters:**

| Parameter      | Type   | Required | Description |
|----------------|--------|----------|-------------|
| `from`         | string | Yes      | ISO 8601 date |
| `to`           | string | Yes      | ISO 8601 date |

**Response 200:**
```json
{
  "period": { "from": "2026-04-09", "to": "2026-04-16" },
  "streams_processed": 7021,
  "clips_generated": 126382,
  "clips_approved": 48201,
  "clips_auto_approved": 8103,
  "avg_pipeline_latency_min": 22.1,
  "p95_pipeline_latency_min": 28.7,
  "avg_clips_per_stream": 18.0,
  "avg_final_score": 7.42,
  "approval_rate_pct": 44.6,
  "top_categories": [
    { "category_name": "Consumer Electronics", "clip_count": 22104 },
    { "category_name": "Fashion", "clip_count": 18932 }
  ]
}
```

---

#### `GET /api/v1/analytics/sellers/{seller_id}`

Per-seller performance breakdown.

**Response 200:**
```json
{
  "seller_id": "seller_12345",
  "period": { "from": "2026-04-09", "to": "2026-04-16" },
  "streams_processed": 14,
  "clips_generated": 252,
  "clips_approved": 98,
  "avg_final_score": 7.81,
  "avg_duration_sec": 54.2,
  "top_narrative_roles": [
    { "role": "PRICE_REVEAL", "count": 42 },
    { "role": "SCARCITY", "count": 31 }
  ],
  "score_distribution": {
    "0_4": 12,
    "4_6": 48,
    "6_8": 121,
    "8_10": 71
  }
}
```

---

#### `GET /api/v1/analytics/scores/distribution`

Score distribution histogram across all clips for a time period.

**Query Parameters:** `from`, `to`, `seller_id` (optional), `category_id` (optional)

**Response 200:**
```json
{
  "buckets": [
    { "min": 0.0, "max": 1.0, "count": 142 },
    { "min": 1.0, "max": 2.0, "count": 388 },
    { "min": 2.0, "max": 3.0, "count": 1204 },
    { "min": 3.0, "max": 4.0, "count": 3211 },
    { "min": 4.0, "max": 5.0, "count": 8102 },
    { "min": 5.0, "max": 6.0, "count": 18440 },
    { "min": 6.0, "max": 7.0, "count": 32180 },
    { "min": 7.0, "max": 8.0, "count": 28901 },
    { "min": 8.0, "max": 9.0, "count": 14302 },
    { "min": 9.0, "max": 10.0, "count": 3512 }
  ]
}
```

---

#### `GET /api/v1/analytics/latency`

Pipeline latency percentiles over time.

**Query Parameters:** `from`, `to`, `granularity` (`hour`, `day`)

**Response 200:**
```json
{
  "granularity": "day",
  "series": [
    {
      "date": "2026-04-16",
      "p50_min": 18.2,
      "p95_min": 26.4,
      "p99_min": 29.8,
      "sla_breach_count": 3
    }
  ]
}
```

---

### 6. WebSocket — Real-Time Notifications

#### `WS /api/v1/ws`

WebSocket endpoint for real-time clip-ready and pipeline events in the Review UI.

**Connection:** Requires Cognito token as query param:
```
wss://api.ebayclips.internal/api/v1/ws?token=<id-token>
```

**Server → Client messages:**

```json
// New clip ready for review
{
  "event": "CLIP_READY",
  "payload": {
    "clip_id": "c1a2b3c4-...",
    "video_id": "v9a8b7c6-...",
    "seller_id": "seller_12345",
    "final_score": 8.74,
    "narrative_role": "PRICE_REVEAL",
    "cdn_thumbnail_url": "https://cdn.ebayclips.com/thumbnails/c1a2b3c4.jpg"
  },
  "timestamp": "2026-04-16T10:00:00Z"
}

// Stream pipeline completed
{
  "event": "STREAM_COMPLETED",
  "payload": {
    "video_id": "v9a8b7c6-...",
    "stream_id": "ebay_live_stream_78901",
    "candidate_count": 18,
    "pipeline_latency_min": 23.5
  },
  "timestamp": "2026-04-16T09:24:11Z"
}

// SLA breach alert (admin only)
{
  "event": "SLA_BREACH",
  "payload": {
    "video_id": "v9a8b7c6-...",
    "elapsed_min": 31.2,
    "current_stage": "STAGE_4"
  },
  "timestamp": "2026-04-16T09:31:42Z"
}
```

---

## HTTP Status Code Reference

| Code | Meaning |
|------|---------|
| `200` | OK |
| `201` | Created |
| `202` | Accepted (async job started) |
| `400` | Bad Request — validation error |
| `401` | Unauthorized — missing/invalid token |
| `403` | Forbidden — insufficient role |
| `404` | Not Found |
| `409` | Conflict — state transition not allowed |
| `422` | Unprocessable Entity — semantic validation error |
| `429` | Too Many Requests — rate limited |
| `500` | Internal Server Error |
| `503` | Service Unavailable |

## Error Response Envelope

```json
{
  "error": {
    "code": "CLIP_ALREADY_REVIEWED",
    "message": "This clip has already been reviewed. Submit with force=true to override.",
    "detail": {
      "clip_id": "c1a2b3c4-...",
      "reviewed_by": "user_abc123",
      "reviewed_at": "2026-04-16T09:00:00Z"
    }
  }
}
```

## Rate Limits

| Endpoint Group | Limit |
|----------------|-------|
| Read endpoints (`GET`) | 300 req/min per user |
| Write endpoints (`PATCH`, `POST`) | 60 req/min per user |
| Analytics endpoints | 30 req/min per user |
| WebSocket | 1 connection per user |
