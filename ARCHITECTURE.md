# Architecture — eBay Live Clip Extraction Platform

## System Overview

The platform is a cloud-native, event-driven video processing pipeline deployed entirely on AWS. It is designed as a series of decoupled, independently scalable stages connected by message queues and an orchestration layer. No stage calls another stage directly — all communication is asynchronous via SQS and Step Functions.

---

## Full System Architecture Diagram

```
╔══════════════════════════════════════════════════════════════════════════════════╗
║                           EXTERNAL SYSTEMS                                       ║
║  ┌─────────────────┐    ┌──────────────────┐    ┌─────────────────────────────┐ ║
║  │  eBay Live      │    │  eBay Catalog    │    │  eBay Ads Platform          │ ║
║  │  Recording      │    │  API             │    │  (CTR / CVR feedback)       │ ║
║  │  System         │    │                  │    │                             │ ║
║  └────────┬────────┘    └────────┬─────────┘    └──────────────┬──────────────┘ ║
╚═══════════╪═════════════════════╪══════════════════════════════╪════════════════╝
            │ upload              │ product match                │ ad performance
            ▼                     │                              │
╔══════════════════════════════════════════════════════════════════════════════════╗
║                           INGESTION LAYER                                        ║
║  ┌──────────────────────────────────────────────────────────────────────────┐   ║
║  │  S3: ebay-live-raw-videos/                                               │   ║
║  │  Prefix: {year}/{month}/{day}/{seller_id}/{stream_id}/recording.mp4      │   ║
║  └──────────────────────────┬─────────────────────────────────────────────-┘   ║
║                             │ S3 ObjectCreated event                            ║
║                             ▼                                                   ║
║  ┌──────────────────────────────────────────────────────────────────────────┐   ║
║  │  SNS Topic: video-ingest-events                                          │   ║
║  └──────────────────────────┬─────────────────────────────────────────────-┘   ║
║                             │                                                   ║
║          ┌──────────────────┼──────────────────┐                               ║
║          ▼                  ▼                  ▼                                ║
║  ┌──────────────┐  ┌──────────────┐  ┌──────────────────┐                     ║
║  │ SQS: main    │  │ SQS: chat    │  │ SQS: dlq-ingest  │                     ║
║  │ job queue    │  │ data fanout  │  │ (dead letter)    │                     ║
║  └──────┬───────┘  └──────┬───────┘  └──────────────────┘                     ║
╚═════════╪════════════════╪════════════════════════════════════════════════════╝
          │                │ chat events (separate flow)
          ▼                ▼
╔══════════════════════════════════════════════════════════════════════════════════╗
║                      ORCHESTRATION LAYER                                         ║
║  ┌──────────────────────────────────────────────────────────────────────────┐   ║
║  │  SQS Consumer (Lambda trigger or EKS job dispatcher)                    │   ║
║  │  → Validates job message                                                 │   ║
║  │  → Checks for duplicate (Redis / DB lookup)                              │   ║
║  │  → Starts AWS Step Functions execution                                   │   ║
║  └──────────────────────────┬─────────────────────────────────────────────-┘   ║
║                             │                                                   ║
║  ┌──────────────────────────▼─────────────────────────────────────────────-┐   ║
║  │  AWS Step Functions State Machine: VideoProcessingPipeline               │   ║
║  │                                                                          │   ║
║  │  [ValidateJob] → [Stage1_Parallel] → [Stage2_Parallel]                  │   ║
║  │       → [Stage3_CandidateGeneration] → [Stage4_LLMScoring]              │   ║
║  │       → [Stage5_OutputDelivery] → [NotifyComplete]                      │   ║
║  │                                                                          │   ║
║  │  Each state: timeout, retry (3x, exp backoff), catch → DLQ              │   ║
║  └──────────────────────────┬─────────────────────────────────────────────-┘   ║
╚═════════════════════════════╪════════════════════════════════════════════════╝
                              │
╔═════════════════════════════╪════════════════════════════════════════════════════╗
║                    PROCESSING LAYER                                              ║
║                             │                                                    ║
║   ┌─────────────────────────▼─────────────────────────────────────────────┐    ║
║   │ STAGE 1 — Parallel Analysis  (EKS GPU pods: g4dn.xlarge)             │    ║
║   │                                                                       │    ║
║   │  ┌─────────────────┐  ┌──────────────────┐  ┌──────────────────────┐ │    ║
║   │  │ frame-extractor │  │ asr-worker       │  │ scene-detector       │ │    ║
║   │  │ (FFmpeg)        │  │ (Whisper v3)     │  │ (PySceneDetect +     │ │    ║
║   │  │                 │  │                  │  │  TransNet v2)        │ │    ║
║   │  │ Output:         │  │ Output:          │  │                      │ │    ║
║   │  │ frames/ in S3   │  │ transcript.json  │  │ Output:              │ │    ║
║   │  │ (1fps + keyframe│  │ (word-level      │  │ shots.json           │ │    ║
║   │  │  every 5s)      │  │  timestamps)     │  │                      │ │    ║
║   │  └─────────────────┘  └──────────────────┘  └──────────────────────┘ │    ║
║   │                                                                       │    ║
║   │  ┌─────────────────────────────────────────────────────────────────┐  │    ║
║   │  │ audio-analyzer (Librosa)                                        │  │    ║
║   │  │ Output: audio_energy.json (RMS per 100ms), prosody.json         │  │    ║
║   │  └─────────────────────────────────────────────────────────────────┘  │    ║
║   └────────────────────────────────────────────────────────────────────-──┘    ║
║                                                                                  ║
║   ┌───────────────────────────────────────────────────────────────────────┐    ║
║   │ STAGE 2 — Signal Scoring  (EKS CPU + GPU pods, parallel dispatch)    │    ║
║   │                                                                       │    ║
║   │  ┌──────────────┐ ┌────────────┐ ┌──────────────┐ ┌───────────────┐ │    ║
║   │  │ keyword-     │ │ rekognition│ │ yolov8-      │ │ textract-     │ │    ║
║   │  │ spotter      │ │ -scorer    │ │ product      │ │ ocr           │ │    ║
║   │  │ (NLP/regex)  │ │ (AWS API)  │ │ (GPU pod)    │ │ (AWS API)     │ │    ║
║   │  └──────────────┘ └────────────┘ └──────────────┘ └───────────────┘ │    ║
║   │                                                                       │    ║
║   │  ┌──────────────┐ ┌────────────────┐ ┌──────────────────────────┐   │    ║
║   │  │ prosody-     │ │ audio-event-   │ │ chat-velocity-           │   │    ║
║   │  │ analyzer     │ │ detector       │ │ integrator               │   │    ║
║   │  │              │ │ (laughter,     │ │ (eBay Live chat API)     │   │    ║
║   │  │              │ │  applause)     │ │                          │   │    ║
║   │  └──────────────┘ └────────────────┘ └──────────────────────────┘   │    ║
║   │                                                                       │    ║
║   │  All workers write signal timeline JSON to S3                        │    ║
║   └───────────────────────────────────────────────────────────────────────┘    ║
║                                                                                  ║
║   ┌───────────────────────────────────────────────────────────────────────┐    ║
║   │ STAGE 3 — Candidate Generation  (EKS CPU pod)                        │    ║
║   │  • Load all Stage 2 signal timeline JSONs from S3                    │    ║
║   │  • Normalize each signal to [0, 1]                                   │    ║
║   │  • Apply per-seller baseline adjustment                               │    ║
║   │  • Compute composite score per second                                 │    ║
║   │  • Run peak detection (scipy.signal.find_peaks)                      │    ║
║   │  • Expand each peak to candidate window (± padding)                  │    ║
║   │  • Apply all quality gates                                            │    ║
║   │  • Run embedding-based deduplication                                  │    ║
║   │  • Write clip_candidates.json to S3                                   │    ║
║   └───────────────────────────────────────────────────────────────────────┘    ║
║                                                                                  ║
║   ┌───────────────────────────────────────────────────────────────────────┐    ║
║   │ STAGE 4 — LLM Scoring  (EKS CPU pod → Amazon Bedrock API)           │    ║
║   │  • Filter: only top 20% by composite score from Stage 3             │    ║
║   │  • Extract 3 keyframes per candidate (start, middle, end)            │    ║
║   │  • Call Bedrock: Claude 3.5 Sonnet (vision) with structured prompt   │    ║
║   │  • Parse JSON response: llm_score, reasoning, suggested_headline     │    ║
║   │  • Merge LLM score with composite score → final_score                │    ║
║   │  • Write llm_scores.json to S3                                       │    ║
║   └───────────────────────────────────────────────────────────────────────┘    ║
║                                                                                  ║
║   ┌───────────────────────────────────────────────────────────────────────┐    ║
║   │ STAGE 5 — Output Delivery  (EKS CPU pod + MediaConvert)              │    ║
║   │  • FFmpeg: extract clip segments from raw source video                │    ║
║   │  • MediaConvert jobs: transcode to 16:9, 9:16, 1:1 formats           │    ║
║   │  • Thumbnail selection: best keyframe per clip                        │    ║
║   │  • Catalog matcher: call eBay Catalog API → attach listing_id        │    ║
║   │  • Write all clip metadata to PostgreSQL                              │    ║
║   │  • Generate CloudFront pre-signed URLs                                │    ║
║   │  • Invoke downstream webhook (eBay Ads platform)                     │    ║
║   │  • Optionally: trigger narrative assembly if ≥3 clips from stream    │    ║
║   └───────────────────────────────────────────────────────────────────────┘    ║
╚══════════════════════════════════════════════════════════════════════════════════╝
          │
          ▼
╔══════════════════════════════════════════════════════════════════════════════════╗
║                        DATA LAYER                                                ║
║                                                                                  ║
║  ┌───────────────────────┐  ┌──────────────────────────────────────────────┐  ║
║  │  Amazon RDS           │  │  Amazon S3                                   │  ║
║  │  PostgreSQL 15        │  │                                              │  ║
║  │  + pgvector           │  │  ebay-live-raw-videos/     (source)          │  ║
║  │                       │  │  ebay-live-processing/     (intermediate)    │  ║
║  │  Tables:              │  │  ebay-live-clips/          (final clips)     │  ║
║  │  - videos             │  │  ebay-live-thumbnails/     (thumbnails)      │  ║
║  │  - clips              │  │  ebay-live-models/         (ML model artifacts) ║
║  │  - signal_events      │  │                                              │  ║
║  │  - clip_scores        │  └──────────────────────────────────────────────┘  ║
║  │  - seller_baselines   │                                                     ║
║  │  - human_reviews      │  ┌──────────────────────────────────────────────┐  ║
║  │  - ad_performance     │  │  Amazon ElastiCache Redis                    │  ║
║  │  - catalog_matches    │  │  - Job deduplication set                     │  ║
║  └───────────────────────┘  │  - Seller baseline cache (TTL: 24h)          │  ║
║                              │  - Rate limiting counters                   │  ║
║                              └──────────────────────────────────────────────┘  ║
╚══════════════════════════════════════════════════════════════════════════════════╝
          │
          ▼
╔══════════════════════════════════════════════════════════════════════════════════╗
║                      PRESENTATION LAYER                                          ║
║                                                                                  ║
║  ┌─────────────────────────────────────────┐                                   ║
║  │  Review UI                              │                                   ║
║  │  Frontend: React 18 + TypeScript        │                                   ║
║  │  Backend:  FastAPI (Python 3.11)        │                                   ║
║  │                                         │                                   ║
║  │  Features:                              │                                   ║
║  │  - Clip player with signal timeline     │                                   ║
║  │  - Score breakdown / explainability     │                                   ║
║  │  - Approve / Reject / Trim              │                                   ║
║  │  - Batch approval (auto-approve >9.0)   │                                   ║
║  │  - Feedback submission                  │                                   ║
║  │  - Per-seller and per-category views    │                                   ║
║  └─────────────────────────────────────────┘                                   ║
╚══════════════════════════════════════════════════════════════════════════════════╝
```

---

## Component Responsibilities

| Component | Responsibility | Key AWS Services |
|---|---|---|
| **Ingestion** | Accept recordings, trigger pipeline | S3, SNS, SQS |
| **Job Dispatcher** | Validate, deduplicate, start Step Functions | Lambda, Redis |
| **Step Functions** | Orchestrate multi-stage workflow, retries, timeouts | Step Functions |
| **Frame Extractor** | Extract frames at 1fps (analysis) and keyframes | EKS pod, FFmpeg |
| **ASR Worker** | Transcribe audio with word-level timestamps | EKS GPU pod, Whisper |
| **Scene Detector** | Detect shot boundaries and scene transitions | EKS pod, PySceneDetect |
| **Audio Analyzer** | Compute energy, RMS, onset, prosody features | EKS pod, Librosa |
| **Keyword Spotter** | Score transcript against eBay signal phrase bank | EKS pod |
| **Rekognition Scorer** | Face emotion, object/scene labels | AWS Rekognition |
| **YOLOv8 Product Detector** | Custom product detection per eBay category | EKS GPU pod |
| **Textract OCR** | Extract text from price overlays, banners | AWS Textract |
| **Prosody Analyzer** | Pitch, pace, volume envelope analysis | EKS pod |
| **Audio Event Detector** | Laughter, applause, exclamation detection | EKS pod |
| **Chat Velocity Integrator** | Ingest live chat; compute comment rate and sentiment | EKS pod, eBay API |
| **Candidate Generator** | Merge timelines, score, peak detect, quality gate | EKS pod |
| **LLM Scorer** | Visual quality + commerce signal scoring via Claude | EKS pod, Bedrock |
| **Output Delivery** | Export clips, transcode, deliver, webhook | EKS pod, MediaConvert |
| **Catalog Matcher** | Match clips to eBay listing IDs | EKS pod, eBay API |
| **Review UI Backend** | Serve clips, accept reviews, write feedback | EKS pod, FastAPI |
| **Review UI Frontend** | Marketer clip review interface | S3 + CloudFront |
| **Feedback Retrainer** | Weekly model retraining from feedback data | SageMaker, MLflow |

---

## Data Flow — Per Video Job

```
1. MP4 uploaded to S3
2. S3 event → SNS → SQS main-job-queue
3. Job Dispatcher Lambda:
   a. Parse SQS message
   b. Check Redis for duplicate stream_id → reject if exists
   c. Write record to videos table (status: QUEUED)
   d. Start Step Functions execution with input JSON
4. Step Functions runs stages sequentially (with intra-stage parallelism):
   Stage 1: Writes intermediate JSON artifacts to S3 processing/ prefix
   Stage 2: Reads Stage 1 artifacts; writes signal timeline JSONs to S3
   Stage 3: Reads Stage 2 artifacts; writes clip_candidates.json to S3
   Stage 4: Reads Stage 3 artifacts; writes llm_scores.json to S3
   Stage 5: Reads Stage 4 artifacts; writes clips to S3 clips/; writes to DB
5. Webhook fired to downstream systems
6. Clips appear in Review UI for marketer approval
7. Human reviews flow back to human_reviews table
8. Ad performance data ingested weekly → retraining pipeline
```

---

## S3 Bucket Structure

```
ebay-live-raw-videos/
  {year}/{month}/{day}/{seller_id}/{stream_id}/
    recording.mp4

ebay-live-processing/
  {stream_id}/
    frames/
      frame_0001.jpg  (1fps)
      frame_0005.jpg  (keyframes)
      ...
    transcript.json
    shots.json
    audio_energy.json
    prosody.json
    signals/
      keyword_timeline.json
      rekognition_timeline.json
      yolov8_timeline.json
      ocr_timeline.json
      prosody_timeline.json
      audio_event_timeline.json
      chat_velocity_timeline.json
    clip_candidates.json
    llm_scores.json

ebay-live-clips/
  {stream_id}/
    {clip_id}/
      source_16x9.mp4
      social_9x16.mp4
      square_1x1.mp4
      thumbnail.jpg

ebay-live-thumbnails/
  {stream_id}/{clip_id}/best_frame.jpg

ebay-live-models/
  yolov8/
    {version}/model.pt
  seller-baselines/
    {seller_id}/baseline.json
```

---

## Inter-Service Communication

All stages are decoupled. No stage calls another stage's API directly.

| Communication Pattern | Used By |
|---|---|
| S3 artifact write → Step Functions reads path | All stage-to-stage handoffs |
| SQS → Lambda → Step Functions | Ingestion → Orchestration |
| Step Functions → EKS Job (via Lambda invoker) | Orchestration → Workers |
| AWS Rekognition async job (SNS callback) | Stage 2 Rekognition Scorer |
| Bedrock API (synchronous HTTP) | Stage 4 LLM Scorer |
| MediaConvert job (async, SNS callback) | Stage 5 Output Delivery |
| FastAPI REST (synchronous) | Review UI ↔ Backend |
| Webhook HTTP POST | Stage 5 → eBay Ads Platform |

---

## AWS Region & Multi-AZ

- Primary region: `us-east-1`
- RDS PostgreSQL: Multi-AZ deployment (primary + standby in separate AZs)
- EKS: node groups spanning 3 AZs
- S3: cross-region replication to `us-west-2` for disaster recovery
- Step Functions: regional, no cross-region needed
- CloudFront: global edge network

---

## Latency Budget

Target: stream ends → clips in Review UI in **< 30 minutes** for a 2-hour recording.

| Stage | Parallelism | Wall Clock Time |
|---|---|---|
| S3 upload + SQS trigger | — | 1–2 min |
| Stage 1: FFmpeg frame extraction | Parallel with ASR | 3–4 min |
| Stage 1: Whisper ASR (2hr audio, GPU) | Parallel with above | 6–8 min |
| Stage 1: PySceneDetect + audio analysis | Parallel with above | 2–3 min |
| Stage 2: All 7 signal scorers | All parallel | 8–10 min |
| Stage 3: Candidate generation | Sequential | < 1 min |
| Stage 4: LLM scoring (top 20% candidates) | Parallel calls | 2–3 min |
| Stage 5: Export + transcode + DB + webhook | Sequential | 3–5 min |
| **Total** | | **~25–33 min** |

For 95th percentile to meet <30min: GPU nodes must be available (no cold-start), MediaConvert must not be throttled (request quota increase), Bedrock concurrency limit must be sufficient.

---

## Throughput Sizing

```
Target: 1,000 videos/day
Average stream length: 2 hours
Total: 2,000 video-hours/day = 83.3 video-hours/hour

Stage 1 GPU workers needed:
  Processing speed: ~15x real-time for ASR (dominant task on GPU)
  Worker throughput: 15 * 1 hour = 15 video-hours per worker-hour
  Workers needed: 83.3 / 15 = ~6 GPU workers at steady state
  Recommended: 15 GPU pods (2.5× headroom for burst)

Stage 2 scoring workers (CPU):
  ~5 min/video for all scorers running in parallel (CPU-bound)
  Workers needed: (1000 * 5min) / 60min = ~83 CPU worker-hours/hour
  Recommended: 20 CPU pods per scorer type (auto-scaled)

Auto-scaling trigger:
  Scale out when SQS queue depth > 10 messages
  Scale in when queue depth = 0 for > 5 minutes
```
