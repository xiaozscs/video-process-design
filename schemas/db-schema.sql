-- =============================================================================
-- eBay Live Clip Extraction Platform — PostgreSQL Database Schema
-- =============================================================================
-- Extensions required:
--   pgvector  — CLIP embeddings for deduplication
--   uuid-ossp — UUID primary keys
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS vector;

-- =============================================================================
-- ENUM TYPES
-- =============================================================================

CREATE TYPE video_status AS ENUM (
    'PENDING',          -- Job received, not yet dispatched
    'DISPATCHED',       -- Step Functions execution started
    'STAGE_1',          -- Analysis workers running
    'STAGE_2',          -- Signal scorers running
    'STAGE_3',          -- Clip candidate generation running
    'STAGE_4',          -- LLM scoring running
    'STAGE_5',          -- Output delivery running
    'COMPLETED',        -- Pipeline finished successfully
    'FAILED',           -- Terminal failure after retries
    'DUPLICATE'         -- Rejected as duplicate
);

CREATE TYPE clip_status AS ENUM (
    'PENDING_REVIEW',   -- Awaiting human review
    'APPROVED',         -- Reviewer approved for use
    'REJECTED',         -- Reviewer rejected
    'AUTO_APPROVED',    -- Score >= 9.5, auto-approved without human review
    'EXPORTED'          -- Downloaded / sent to eBay Ads platform
);

CREATE TYPE review_decision AS ENUM (
    'APPROVED',
    'REJECTED'
);

CREATE TYPE output_format AS ENUM (
    '16_9',
    '9_16',
    '1_1'
);

CREATE TYPE narrative_role AS ENUM (
    'HOOK',
    'PRODUCT_DEMO',
    'PRICE_REVEAL',
    'SOCIAL_PROOF',
    'SCARCITY',
    'CALL_TO_ACTION',
    'UNCLASSIFIED'
);

CREATE TYPE reject_reason AS ENUM (
    'POOR_VIDEO_QUALITY',
    'POOR_AUDIO_QUALITY',
    'OFF_BRAND',
    'PRODUCT_NOT_VISIBLE',
    'PRICE_NOT_VISIBLE',
    'MISLEADING_CONTENT',
    'TOO_LONG',
    'TOO_SHORT',
    'DUPLICATE_CLIP',
    'WRONG_PRODUCT',
    'OTHER'
);

-- =============================================================================
-- TABLE: videos
-- One row per ingested live stream recording.
-- =============================================================================

CREATE TABLE videos (
    video_id            UUID PRIMARY KEY DEFAULT uuid_generate_v4(),

    -- Source identifiers
    seller_id           VARCHAR(64)     NOT NULL,
    stream_id           VARCHAR(128)    NOT NULL,           -- eBay live stream ID
    recording_s3_key    TEXT            NOT NULL,           -- s3://bucket/raw/...
    metadata_s3_key     TEXT            NOT NULL,           -- s3://bucket/raw/.../metadata.json

    -- Stream metadata (from metadata.json)
    stream_start_utc    TIMESTAMPTZ     NOT NULL,
    stream_end_utc      TIMESTAMPTZ     NOT NULL,
    duration_seconds    INTEGER         NOT NULL,
    category_id         VARCHAR(32),
    category_name       VARCHAR(128),
    title               TEXT,
    listing_ids         TEXT[],                             -- associated eBay listing IDs

    -- Pipeline state
    status              video_status    NOT NULL DEFAULT 'PENDING',
    step_function_arn   TEXT,                               -- Step Functions execution ARN
    dispatched_at       TIMESTAMPTZ,
    completed_at        TIMESTAMPTZ,
    failed_at           TIMESTAMPTZ,
    failure_reason      TEXT,
    retry_count         INTEGER         NOT NULL DEFAULT 0,

    -- Analysis outputs (populated after Stage 1)
    frame_manifest_s3   TEXT,                               -- s3://bucket/analysis/{video_id}/frames/manifest.json
    audio_wav_s3        TEXT,                               -- s3://bucket/analysis/{video_id}/audio/audio.wav
    transcript_s3       TEXT,                               -- s3://bucket/analysis/{video_id}/transcript.json
    scenes_s3           TEXT,                               -- s3://bucket/analysis/{video_id}/scenes.json

    -- Clip counts (populated after Stage 3)
    candidate_count     INTEGER,
    approved_count      INTEGER,

    -- Audit
    ingested_at         TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

CREATE UNIQUE INDEX idx_videos_stream_id ON videos (stream_id);
CREATE INDEX idx_videos_seller_id       ON videos (seller_id);
CREATE INDEX idx_videos_status          ON videos (status);
CREATE INDEX idx_videos_ingested_at     ON videos (ingested_at DESC);
CREATE INDEX idx_videos_category_id     ON videos (category_id);

-- =============================================================================
-- TABLE: clips
-- One row per extracted clip candidate from a video.
-- =============================================================================

CREATE TABLE clips (
    clip_id             UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    video_id            UUID            NOT NULL REFERENCES videos(video_id) ON DELETE CASCADE,
    seller_id           VARCHAR(64)     NOT NULL,           -- denormalized for query performance

    -- Temporal coordinates (seconds from stream start)
    start_time          NUMERIC(10,3)   NOT NULL,
    end_time            NUMERIC(10,3)   NOT NULL,
    duration            NUMERIC(10,3)   GENERATED ALWAYS AS (end_time - start_time) STORED,

    -- Scores
    composite_score     NUMERIC(5,3),                       -- Stage 3 composite (0–10)
    llm_score           NUMERIC(5,3),                       -- Stage 4 LLM score (0–10), NULL if skipped
    final_score         NUMERIC(5,3),                       -- Merged: 40% composite + 60% LLM (or composite if LLM skipped)
    normalized_score    NUMERIC(5,3),                       -- Seller-baseline normalized score

    -- Per-scorer raw scores (Stage 2 outputs, stored as JSONB for flexibility)
    scorer_scores       JSONB,
    -- Example:
    -- {
    --   "keyword":     { "score": 7.2, "matched_phrases": [...] },
    --   "rekognition": { "score": 6.8, "peak_excitement": 0.74 },
    --   "yolov8":      { "score": 8.1, "product_visibility_pct": 0.92 },
    --   "ocr":         { "score": 5.5, "price_found": true },
    --   "prosody":     { "score": 7.0, "peak_speaking_rate": 4.2 },
    --   "audio_event": { "score": 6.2, "events": ["APPLAUSE"] },
    --   "chat":        { "score": 9.1, "peak_velocity": 142.3 }
    -- }

    -- Signal timeline (JSON array of signal events within clip window)
    signal_timeline     JSONB,

    -- Narrative
    narrative_role      narrative_role  NOT NULL DEFAULT 'UNCLASSIFIED',

    -- Quality gate results
    quality_gates       JSONB,
    -- Example:
    -- {
    --   "min_duration": true,
    --   "max_duration": true,
    --   "product_visible": true,
    --   "audio_ok": true,
    --   "not_duplicate": true,
    --   "scene_coherent": true,
    --   "transcript_length": true,
    --   "composite_threshold": true
    -- }
    passed_quality_gates BOOLEAN        NOT NULL DEFAULT FALSE,

    -- LLM scoring metadata
    llm_rationale       TEXT,
    llm_skipped         BOOLEAN         NOT NULL DEFAULT FALSE,
    llm_skip_reason     TEXT,           -- e.g. "below_top_20_pct", "bedrock_error"

    -- Output S3 keys (populated after Stage 5)
    raw_clip_s3         TEXT,           -- stream-copy extract
    encoded_16_9_s3     TEXT,
    encoded_9_16_s3     TEXT,
    encoded_1_1_s3      TEXT,
    thumbnail_s3        TEXT,
    preview_gif_s3      TEXT,

    -- CloudFront delivery URLs (signed, expiry managed separately)
    cdn_url_16_9        TEXT,
    cdn_url_9_16        TEXT,
    cdn_url_1_1         TEXT,
    cdn_thumbnail_url   TEXT,

    -- Catalog match
    matched_listing_id  VARCHAR(32),
    matched_listing_url TEXT,
    catalog_match_score NUMERIC(4,3),

    -- CLIP embedding for deduplication (512-dim)
    embedding           vector(512),

    -- Review state
    status              clip_status     NOT NULL DEFAULT 'PENDING_REVIEW',
    reviewed_by         VARCHAR(64),    -- Cognito user ID
    reviewed_at         TIMESTAMPTZ,
    reject_reason       reject_reason,
    review_notes        TEXT,

    -- Trim coordinates (if reviewer requested re-trim)
    trim_start          NUMERIC(10,3),
    trim_end            NUMERIC(10,3),

    -- Audit
    created_at          TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_clips_video_id         ON clips (video_id);
CREATE INDEX idx_clips_seller_id        ON clips (seller_id);
CREATE INDEX idx_clips_status           ON clips (status);
CREATE INDEX idx_clips_final_score      ON clips (final_score DESC);
CREATE INDEX idx_clips_created_at       ON clips (created_at DESC);
CREATE INDEX idx_clips_narrative_role   ON clips (narrative_role);
CREATE INDEX idx_clips_passed_quality   ON clips (passed_quality_gates);

-- pgvector approximate nearest-neighbor index for deduplication
CREATE INDEX idx_clips_embedding        ON clips USING ivfflat (embedding vector_cosine_ops)
    WITH (lists = 100);

-- =============================================================================
-- TABLE: signal_events
-- Individual signal detections within a video timeline.
-- Sourced from Stage 2 scorers. Used for signal timeline visualization in UI.
-- =============================================================================

CREATE TABLE signal_events (
    event_id            UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    video_id            UUID            NOT NULL REFERENCES videos(video_id) ON DELETE CASCADE,

    -- Temporal position
    timestamp_sec       NUMERIC(10,3)   NOT NULL,   -- seconds from stream start
    duration_sec        NUMERIC(10,3),              -- duration of event, if applicable

    -- Signal classification
    scorer              VARCHAR(32)     NOT NULL,   -- e.g. 'keyword', 'rekognition', 'chat'
    signal_type         VARCHAR(64)     NOT NULL,   -- e.g. 'PRICE_DROP', 'PEAK_EXCITEMENT', 'SCARCITY_CUE'
    signal_value        NUMERIC(8,4),               -- normalized 0–1 intensity
    raw_value           NUMERIC(12,4),              -- raw value (e.g. raw RMS, raw velocity count)

    -- Payload (scorer-specific detail)
    payload             JSONB,
    -- Examples:
    -- keyword:     { "phrase": "only 3 left", "weight": 0.9, "transcript_context": "..." }
    -- rekognition: { "emotion": "HAPPY", "confidence": 0.94, "face_index": 0 }
    -- chat:        { "velocity_per_min": 142.3, "purchase_keywords": ["buy", "price?"] }
    -- yolov8:      { "class": "product_close_up", "confidence": 0.91, "bbox": [x,y,w,h] }

    created_at          TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_signal_events_video_id     ON signal_events (video_id);
CREATE INDEX idx_signal_events_timestamp    ON signal_events (video_id, timestamp_sec);
CREATE INDEX idx_signal_events_scorer       ON signal_events (scorer);
CREATE INDEX idx_signal_events_signal_type  ON signal_events (signal_type);

-- =============================================================================
-- TABLE: clip_scores
-- Normalized per-scorer scores per clip. One row per (clip, scorer).
-- Used as feature vectors for ML retraining.
-- =============================================================================

CREATE TABLE clip_scores (
    score_id            UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    clip_id             UUID            NOT NULL REFERENCES clips(clip_id) ON DELETE CASCADE,
    video_id            UUID            NOT NULL,           -- denormalized

    scorer              VARCHAR(32)     NOT NULL,
    raw_score           NUMERIC(5,3)    NOT NULL,           -- 0–10
    normalized_score    NUMERIC(5,3),                       -- seller-baseline normalized
    weight_applied      NUMERIC(5,4),                       -- config weight at scoring time
    weighted_score      NUMERIC(5,3),                       -- raw_score * weight_applied

    -- Metadata snapshot for training reproducibility
    config_version      VARCHAR(32),                        -- signal config S3 version ID
    model_version       VARCHAR(64),                        -- ML model version (if applicable)

    created_at          TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    UNIQUE (clip_id, scorer)
);

CREATE INDEX idx_clip_scores_clip_id    ON clip_scores (clip_id);
CREATE INDEX idx_clip_scores_scorer     ON clip_scores (scorer);

-- =============================================================================
-- TABLE: seller_baselines
-- Per-seller per-scorer rolling baselines for score normalization.
-- Updated weekly by the feedback loop retraining pipeline.
-- =============================================================================

CREATE TABLE seller_baselines (
    baseline_id         UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    seller_id           VARCHAR(64)     NOT NULL,
    scorer              VARCHAR(32)     NOT NULL,

    mean                NUMERIC(8,4)    NOT NULL,
    std_dev             NUMERIC(8,4)    NOT NULL,
    sample_count        INTEGER         NOT NULL,
    computed_at         TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    valid_from          TIMESTAMPTZ     NOT NULL DEFAULT NOW(),
    valid_until         TIMESTAMPTZ,                        -- NULL = currently active

    UNIQUE (seller_id, scorer, valid_from)
);

CREATE INDEX idx_seller_baselines_seller    ON seller_baselines (seller_id);
CREATE INDEX idx_seller_baselines_active    ON seller_baselines (seller_id, scorer) WHERE valid_until IS NULL;

-- =============================================================================
-- TABLE: human_reviews
-- Full reviewer decision record. One row per review action per clip.
-- (Multiple reviews possible if clip is re-queued after trim.)
-- =============================================================================

CREATE TABLE human_reviews (
    review_id           UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    clip_id             UUID            NOT NULL REFERENCES clips(clip_id) ON DELETE CASCADE,
    video_id            UUID            NOT NULL,           -- denormalized

    -- Reviewer identity (Cognito)
    reviewer_id         VARCHAR(64)     NOT NULL,
    reviewer_email      VARCHAR(256),

    -- Decision
    decision            review_decision NOT NULL,
    reject_reason       reject_reason,
    notes               TEXT,

    -- Reviewer signal assessments (used as training labels)
    -- Scores assigned by reviewer on 1–5 scale for each dimension
    reviewer_scores     JSONB,
    -- Example:
    -- {
    --   "hook_quality": 4,
    --   "product_visibility": 5,
    --   "price_clarity": 3,
    --   "energy_level": 4,
    --   "overall_ad_quality": 4
    -- }

    -- Time-on-task
    review_duration_sec INTEGER,

    -- Trim requested
    trim_requested      BOOLEAN         NOT NULL DEFAULT FALSE,
    trim_start          NUMERIC(10,3),
    trim_end            NUMERIC(10,3),

    reviewed_at         TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_human_reviews_clip_id      ON human_reviews (clip_id);
CREATE INDEX idx_human_reviews_reviewer     ON human_reviews (reviewer_id);
CREATE INDEX idx_human_reviews_decision     ON human_reviews (decision);
CREATE INDEX idx_human_reviews_reviewed_at  ON human_reviews (reviewed_at DESC);

-- =============================================================================
-- TABLE: ad_performance
-- CTR/CVR/ROAS data imported from eBay Ads platform.
-- Linked to clips after ad campaigns run. Used in Phase 2/3 feedback loop.
-- =============================================================================

CREATE TABLE ad_performance (
    perf_id             UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    clip_id             UUID            NOT NULL REFERENCES clips(clip_id) ON DELETE CASCADE,
    seller_id           VARCHAR(64)     NOT NULL,
    listing_id          VARCHAR(32),

    -- Campaign identifiers
    campaign_id         VARCHAR(64),
    ad_group_id         VARCHAR(64),
    creative_id         VARCHAR(64),
    format              output_format,

    -- Performance window
    period_start        DATE            NOT NULL,
    period_end          DATE            NOT NULL,

    -- Metrics
    impressions         INTEGER         NOT NULL DEFAULT 0,
    clicks              INTEGER         NOT NULL DEFAULT 0,
    ctr                 NUMERIC(7,4),                       -- clicks / impressions
    conversions         INTEGER         NOT NULL DEFAULT 0,
    cvr                 NUMERIC(7,4),                       -- conversions / clicks
    revenue             NUMERIC(12,2),
    ad_spend            NUMERIC(12,2),
    roas                NUMERIC(8,4),                       -- revenue / ad_spend
    watch_through_rate  NUMERIC(7,4),                       -- viewers who watched >75%

    -- Computed performance label (for ML training)
    -- Formula: 0.4 * norm(CTR) + 0.4 * norm(CVR) + 0.2 * norm(watch_through_rate)
    performance_label   NUMERIC(5,3),

    imported_at         TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    UNIQUE (clip_id, campaign_id, period_start)
);

CREATE INDEX idx_ad_perf_clip_id        ON ad_performance (clip_id);
CREATE INDEX idx_ad_perf_seller_id      ON ad_performance (seller_id);
CREATE INDEX idx_ad_perf_period         ON ad_performance (period_start, period_end);

-- =============================================================================
-- TABLE: catalog_matches
-- eBay Catalog API matches per clip. Multiple matches possible per clip.
-- =============================================================================

CREATE TABLE catalog_matches (
    match_id            UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    clip_id             UUID            NOT NULL REFERENCES clips(clip_id) ON DELETE CASCADE,
    video_id            UUID            NOT NULL,

    listing_id          VARCHAR(32)     NOT NULL,
    item_title          TEXT,
    category_id         VARCHAR(32),
    current_price       NUMERIC(12,2),
    currency            CHAR(3),
    match_score         NUMERIC(4,3)    NOT NULL,           -- 0–1 confidence
    match_method        VARCHAR(32),                        -- 'ocr_price', 'transcript', 'yolov8_product', 'metadata'
    is_primary          BOOLEAN         NOT NULL DEFAULT FALSE,

    matched_at          TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_catalog_matches_clip_id    ON catalog_matches (clip_id);
CREATE INDEX idx_catalog_matches_listing_id ON catalog_matches (listing_id);
CREATE INDEX idx_catalog_matches_primary    ON catalog_matches (clip_id) WHERE is_primary = TRUE;

-- =============================================================================
-- TABLE: rejected_jobs
-- Records for validation-failed or duplicate-rejected ingestion events.
-- Kept for audit/debugging. Does NOT get a row in `videos`.
-- =============================================================================

CREATE TABLE rejected_jobs (
    rejection_id        UUID PRIMARY KEY DEFAULT uuid_generate_v4(),

    -- Raw event data
    sns_message_id      VARCHAR(128),
    s3_bucket           VARCHAR(128)    NOT NULL,
    s3_key              TEXT            NOT NULL,
    stream_id           VARCHAR(128),
    seller_id           VARCHAR(64),

    -- Rejection detail
    reason              VARCHAR(64)     NOT NULL,
    -- e.g. 'DUPLICATE_STREAM_ID', 'MISSING_RECORDING', 'INVALID_METADATA',
    --      'UNSUPPORTED_FORMAT', 'DURATION_TOO_SHORT', 'DISPATCH_FAILED'
    detail              TEXT,

    raw_event           JSONB,          -- full SNS/S3 event payload for debugging

    rejected_at         TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_rejected_jobs_stream_id    ON rejected_jobs (stream_id);
CREATE INDEX idx_rejected_jobs_seller_id    ON rejected_jobs (seller_id);
CREATE INDEX idx_rejected_jobs_reason       ON rejected_jobs (reason);
CREATE INDEX idx_rejected_jobs_rejected_at  ON rejected_jobs (rejected_at DESC);

-- =============================================================================
-- TABLE: pipeline_events
-- Append-only audit log for pipeline stage transitions.
-- Used for latency analysis and debugging.
-- =============================================================================

CREATE TABLE pipeline_events (
    event_id            UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    video_id            UUID            NOT NULL REFERENCES videos(video_id) ON DELETE CASCADE,

    stage               VARCHAR(32)     NOT NULL,   -- e.g. 'STAGE_1_START', 'STAGE_2_COMPLETE'
    worker              VARCHAR(64),                -- e.g. 'frame-extractor', 'keyword-scorer'
    status              VARCHAR(16)     NOT NULL,   -- 'STARTED', 'COMPLETED', 'FAILED', 'RETRIED'
    duration_ms         INTEGER,
    detail              JSONB,

    occurred_at         TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_pipeline_events_video_id   ON pipeline_events (video_id);
CREATE INDEX idx_pipeline_events_stage      ON pipeline_events (stage);
CREATE INDEX idx_pipeline_events_occurred   ON pipeline_events (occurred_at DESC);

-- =============================================================================
-- TABLE: model_versions
-- Registry of ML model versions deployed for each scorer.
-- =============================================================================

CREATE TABLE model_versions (
    version_id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    scorer              VARCHAR(32)     NOT NULL,
    version_tag         VARCHAR(64)     NOT NULL,           -- e.g. 'v1.2.0'
    s3_artifact_key     TEXT            NOT NULL,           -- s3://models-bucket/...
    sagemaker_model_arn TEXT,
    training_job_arn    TEXT,

    -- Training metadata
    training_data_from  DATE,
    training_data_until DATE,
    training_sample_cnt INTEGER,
    eval_auc            NUMERIC(5,4),
    eval_f1             NUMERIC(5,4),

    -- Deployment state
    is_champion         BOOLEAN         NOT NULL DEFAULT FALSE,
    is_challenger       BOOLEAN         NOT NULL DEFAULT FALSE,
    challenger_traffic_pct NUMERIC(4,1),                    -- e.g. 10.0 for 10% split
    deployed_at         TIMESTAMPTZ,
    retired_at          TIMESTAMPTZ,

    created_at          TIMESTAMPTZ     NOT NULL DEFAULT NOW(),

    UNIQUE (scorer, version_tag)
);

CREATE INDEX idx_model_versions_scorer      ON model_versions (scorer);
CREATE INDEX idx_model_versions_champion    ON model_versions (scorer) WHERE is_champion = TRUE;

-- =============================================================================
-- TRIGGERS: updated_at auto-maintenance
-- =============================================================================

CREATE OR REPLACE FUNCTION set_updated_at()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_videos_updated_at
    BEFORE UPDATE ON videos
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TRIGGER trg_clips_updated_at
    BEFORE UPDATE ON clips
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- =============================================================================
-- VIEWS: convenience
-- =============================================================================

-- Active clips pending review with key fields for queue UI
CREATE VIEW v_review_queue AS
SELECT
    c.clip_id,
    c.video_id,
    c.seller_id,
    v.category_name,
    v.title          AS stream_title,
    c.start_time,
    c.end_time,
    c.duration,
    c.final_score,
    c.narrative_role,
    c.cdn_url_16_9,
    c.cdn_thumbnail_url,
    c.created_at
FROM clips c
JOIN videos v ON v.video_id = c.video_id
WHERE c.status = 'PENDING_REVIEW'
  AND c.passed_quality_gates = TRUE
ORDER BY c.final_score DESC;

-- Per-seller scoring summary
CREATE VIEW v_seller_performance AS
SELECT
    c.seller_id,
    COUNT(*)                                    AS total_clips,
    COUNT(*) FILTER (WHERE c.status = 'APPROVED' OR c.status = 'AUTO_APPROVED') AS approved_clips,
    ROUND(AVG(c.final_score)::NUMERIC, 2)       AS avg_score,
    ROUND(AVG(c.duration)::NUMERIC, 1)          AS avg_duration_sec,
    MAX(c.created_at)                           AS last_clip_at
FROM clips c
WHERE c.passed_quality_gates = TRUE
GROUP BY c.seller_id;
