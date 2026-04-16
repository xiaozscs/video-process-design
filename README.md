# eBay Live Clip Extraction Platform

## Vision

An intelligent, automated video processing platform that extracts the highest-converting short clips from eBay Live stream recordings, purpose-built for marketing ad production. Unlike generic video clipping tools that optimize for social media virality, this platform is engineered specifically for **purchase-intent conversion** — detecting the exact moments in a live commerce stream that drive viewers to buy.

---

## Platform Goals

| Goal | Target |
|---|---|
| Processing throughput | 1,000+ videos per day |
| End-to-end latency (stream end → clips ready) | < 30 minutes |
| Clip conversion optimization | Commerce signals, not generic virality |
| Reviewer productivity | 80%+ of clips auto-approved at high confidence |
| System availability | 99.9% uptime |
| Cost per video-hour processed | < $0.20 |

---

## Non-Functional Requirements

### Performance
- Process a 2-hour live stream recording end-to-end in under 30 minutes
- Support burst throughput of up to 3,000 videos/day without manual intervention (auto-scaling)
- Stage 1 (analysis) must complete within 15 minutes for a 2-hour stream
- LLM scoring (Stage 4) budget capped at $0.10 per video to control cost

### Scalability
- Horizontally scalable worker pools — each stage scales independently
- No single-threaded bottlenecks; all per-video analysis substages run in parallel
- Queue-based decoupling between all stages — no direct service-to-service coupling
- Stateless workers — any worker can process any job

### Reliability
- Every job has at least 3 retry attempts with exponential backoff before dead-letter
- Dead-letter queue monitored with PagerDuty alerts
- All intermediate results persisted to S3 — any stage can be re-run independently
- Idempotent job processing — re-queuing a job never duplicates output clips

### Security
- All S3 buckets private, access via pre-signed URLs only
- IAM least-privilege: each worker role has only the permissions it needs
- No PII stored in clip metadata; seller IDs are internal identifiers only
- All inter-service communication over TLS

### Observability
- End-to-end job tracing with a correlation `job_id` propagated through all stages
- Per-stage latency metrics exported to CloudWatch
- Clip score distribution monitored for model drift
- Daily cost reports per AWS service

---

## Key Concepts & Glossary

| Term | Definition |
|---|---|
| **Live Stream** | An eBay Live session — a recorded video of a seller hosting a live shopping event, typically 30 minutes to 4 hours long |
| **Video Job** | A single processing unit representing one live stream recording file submitted for clip extraction |
| **Signal** | A detected event or characteristic within the video (e.g., a price drop keyword, an audio excitement spike, a product detection) |
| **Signal Timeline** | A per-second array of signal scores aggregated across all detectors for a given video |
| **Clip Candidate** | A time window in the video identified as a potential clip, centered on a peak in the signal timeline |
| **Composite Score** | A weighted combination of all signal scores for a clip candidate, producing a single 0–10 quality score |
| **Quality Gate** | A hard pass/fail check a clip candidate must pass (e.g., product visible in ≥60% of frames) |
| **LLM Scoring** | A second-pass evaluation of top clip candidates using a multimodal large language model (Claude via Amazon Bedrock) |
| **Purchase Intent Signal** | A signal directly correlated with viewer purchase likelihood: price drops, scarcity cues, limited-time offers |
| **Excitement Signal** | A signal indicating host or audience excitement: audio energy spikes, facial emotion, chat velocity |
| **Seller Baseline** | A per-seller historical average for excitement-related signals, used to normalize scores so that a naturally expressive seller does not always dominate rankings |
| **Clip** | A finalized extracted video segment, quality-gated and scored, ready for human review or direct ad use |
| **Narrative Assembly** | The automated combination of multiple individual clips into a single composite ad reel following a hook → demo → conversion arc |
| **Review UI** | The internal web application used by the marketing team to approve, reject, or trim extracted clips |
| **Feedback Loop** | The mechanism by which ad performance data (CTR, conversion rate) is used to continuously retrain the clip scoring model |
| **Champion/Challenger** | A model A/B testing pattern where the current production model (champion) is compared against a candidate new model (challenger) on a traffic split |
| **Dead-Letter Queue (DLQ)** | A SQS queue that receives messages that could not be processed after all retry attempts |

---

## Document Map

| Document | Purpose |
|---|---|
| [`ARCHITECTURE.md`](./ARCHITECTURE.md) | Full system architecture, component map, data flow, AWS service diagram |
| [`design/01-ingestion.md`](./design/01-ingestion.md) | Video ingestion: S3 layout, upload triggers, SQS job schema, deduplication |
| [`design/02-pipeline-orchestration.md`](./design/02-pipeline-orchestration.md) | AWS Step Functions workflow: state machine, retries, timeouts, DLQ |
| [`design/03-analysis-workers.md`](./design/03-analysis-workers.md) | Stage 1 workers: FFmpeg, Whisper ASR, PySceneDetect, audio energy |
| [`design/04-signal-scoring.md`](./design/04-signal-scoring.md) | Stage 2: all 8 signal detectors, eBay keyword bank, scoring algorithms |
| [`design/05-clip-candidate-generation.md`](./design/05-clip-candidate-generation.md) | Stage 3: composite score merge, peak detection, quality gates, dedup |
| [`design/06-llm-scoring.md`](./design/06-llm-scoring.md) | Stage 4: Bedrock/Claude prompts, response parsing, cost controls |
| [`design/07-output-delivery.md`](./design/07-output-delivery.md) | Stage 5: clip export, multi-format transcoding, CDN, webhook, catalog match |
| [`design/08-review-ui.md`](./design/08-review-ui.md) | Human review dashboard: React frontend, FastAPI backend, approval flows |
| [`design/09-feedback-loop.md`](./design/09-feedback-loop.md) | Cold-start strategy, retraining pipeline, A/B testing, per-seller models |
| [`design/10-infrastructure.md`](./design/10-infrastructure.md) | AWS infra: EKS, RDS, SQS/Kafka, IAM, autoscaling, cost estimates, monitoring |
| [`schemas/db-schema.sql`](./schemas/db-schema.sql) | Full PostgreSQL DDL for all tables |
| [`schemas/api-contracts.md`](./schemas/api-contracts.md) | REST API specs: all endpoints with request/response JSON |
| [`schemas/data-models.md`](./schemas/data-models.md) | Inter-service message schemas: SQS payloads, worker I/O, clip metadata |

---

## High-Level Processing Pipeline

```
eBay Live Recording
        │
        ▼
[S3 Raw Video Bucket]
        │  S3 Event Notification
        ▼
[SNS Topic → SQS Job Queue]
        │
        ▼
[AWS Step Functions Orchestrator]
        │
        ├──── Stage 1: Parallel Analysis ──────────────────────┐
        │     ├─ FFmpeg frame extraction                       │
        │     ├─ Whisper ASR transcription                     │
        │     ├─ PySceneDetect shot boundaries                 │
        │     └─ Librosa audio energy + prosody                │
        │                                                      │
        ├──── Stage 2: Signal Scoring ─────────────────────────┤
        │     ├─ eBay keyword spotter (ASR text)               │
        │     ├─ AWS Rekognition (face emotion, labels)        │
        │     ├─ Custom YOLOv8 (product detection)             │
        │     ├─ AWS Textract (OCR: price overlays)            │
        │     ├─ Prosody analyzer (pitch/pace/volume)          │
        │     ├─ Audio event detector (laughter, applause)     │
        │     ├─ Chat velocity integrator                      │
        │     └─ Seller baseline normalizer                    │
        │                                                      │
        ├──── Stage 3: Candidate Generation ──────────────────-┤
        │     ├─ Merge signal timelines                        │
        │     ├─ Composite score per second                    │
        │     ├─ Peak detection → candidate windows            │
        │     ├─ Quality gates                                 │
        │     └─ Clip deduplication                            │
        │                                                      │
        ├──── Stage 4: LLM Scoring (top 20% only) ────────────-┤
        │     └─ Amazon Bedrock (Claude 3.5 Sonnet Vision)     │
        │                                                      │
        └──── Stage 5: Output Delivery ────────────────────────┘
              ├─ FFmpeg clip extraction
              ├─ MediaConvert (16:9, 9:16, 1:1)
              ├─ S3 clip storage + CloudFront CDN
              ├─ PostgreSQL metadata write
              ├─ eBay catalog match
              └─ Webhook → downstream ad systems
```

---

## Team Ownership

| Component | Owning Team |
|---|---|
| Ingestion + Storage | Platform Engineering |
| Pipeline Orchestration | Platform Engineering |
| Analysis Workers (Stage 1) | ML Infrastructure |
| Signal Scoring (Stage 2) | ML / Computer Vision |
| Candidate Generation (Stage 3) | ML / Backend |
| LLM Scoring (Stage 4) | ML / AI |
| Output Delivery (Stage 5) | Platform Engineering |
| Review UI | Frontend + Backend |
| Feedback Loop | ML Platform |
| Infrastructure & Monitoring | DevOps / SRE |

---

## Technology Stack Summary

| Layer | Technology |
|---|---|
| Cloud Provider | AWS |
| Container Orchestration | Amazon EKS (Kubernetes) |
| GPU Compute | EKS node group: `g4dn.xlarge` (NVIDIA T4) |
| Workflow Orchestration | AWS Step Functions |
| Message Queue | Amazon SQS (→ Apache Kafka when >500 videos/day) |
| Storage | Amazon S3 |
| CDN | Amazon CloudFront |
| Transcoding | FFmpeg (worker) + AWS Elemental MediaConvert |
| ASR | Whisper large-v3 (self-hosted on GPU) |
| Scene Detection | PySceneDetect + TransNet v2 |
| Vision AI — Cloud | AWS Rekognition |
| Vision AI — Custom | YOLOv8 (ECS GPU node, custom-trained) |
| OCR | AWS Textract |
| Audio Analysis | Librosa |
| LLM Scoring | Amazon Bedrock (Claude 3.5 Sonnet) |
| Database | Amazon RDS PostgreSQL 15 + pgvector extension |
| Review UI Frontend | React 18 + TypeScript + Vite |
| Review UI Backend | FastAPI (Python 3.11) |
| ML Experiment Tracking | MLflow (self-hosted on EC2) |
| Model Registry | Amazon SageMaker Model Registry |
| Monitoring | Amazon CloudWatch + Grafana |
| Alerting | PagerDuty |
| CI/CD | GitHub Actions + ArgoCD |
| Infrastructure as Code | Terraform |

---

## Getting Started (for Implementation Agents)

1. Read [`ARCHITECTURE.md`](./ARCHITECTURE.md) first for the complete system picture
2. Each `design/0X-*.md` file is self-contained — implementation agents can work on each component independently
3. All inter-service contracts are in [`schemas/data-models.md`](./schemas/data-models.md) — read this before implementing any worker
4. Database schema is in [`schemas/db-schema.sql`](./schemas/db-schema.sql) — apply this first before building any service that reads/writes metadata
5. REST API contracts are in [`schemas/api-contracts.md`](./schemas/api-contracts.md) — frontend and backend teams should align on this before implementation
