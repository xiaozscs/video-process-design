# Design: 09 — Feedback Loop & Continuous Learning

## Overview

The feedback loop is the mechanism by which the platform improves over time. Starting from zero historical data, it progresses through three phases to eventually become a self-improving, conversion-optimized clip scoring system.

Without a feedback loop, the scoring model is frozen at its initial configuration. With it, every human review and every ad campaign that runs teaches the platform what "good" looks like in the specific context of eBay Live commerce.

---

## Three-Phase Roadmap

### Phase 1: Human Ground Truth Collection (Months 1–2)

**Goal:** Build a labeled dataset of human-rated clips.

Since there is no historical ad performance data, the first signal is human reviewer judgment. Every approve/reject decision and star rating in the Review UI becomes training data.

**What is collected:**

```json
{
  "clip_id": "cand_20260416_001",
  "human_rating": 5,
  "action": "APPROVED",
  "reject_reason": null,
  "reviewer_id": "reviewer_hashed_001",
  "feedback_notes": "Perfect example — price drop + scarcity + great product shot",
  "time_to_decision_seconds": 12,
  "trim_applied": false,
  "reviewed_at": "2026-04-16T21:05:00Z",
  "feature_vector": {
    "keyword_score": 0.97,
    "chat_score": 0.91,
    "emotion_score": 0.82,
    "prosody_score": 0.84,
    "product_score": 0.88,
    "ocr_score": 0.72,
    "audio_event_score": 0.55,
    "duration_seconds": 31,
    "narrative_role": "PRICE_REVEAL",
    "llm_ad_score": 9.0,
    "composite_score": 0.91
  }
}
```

**Milestone:** 500+ rated clips across diverse categories and sellers before Phase 2.

**Initial model:** Train a simple gradient-boosted classifier (XGBoost) on the feature vector → human_rating label. This becomes the `v1` scoring model, replacing the default weighted sum.

---

### Phase 2: Ad Performance Integration (Months 3–4)

**Goal:** Replace human rating with actual commercial performance (CTR, conversion rate, ROAS).

Once clips are being used in real ad campaigns via the eBay Ads Platform, performance metrics flow back:

```
eBay Ads Platform
    → Click-Through Rate (CTR) per clip per campaign
    → Conversion Rate (CVR): viewers who clicked → purchased
    → Return on Ad Spend (ROAS)
    → Avg watch-through rate (how much of the clip was watched)
```

**Ingestion pipeline:**

```python
# Weekly batch job
def ingest_ad_performance():
    """
    Pull performance data from eBay Ads API for all clips used in the past 7 days.
    """
    ads_client = EbayAdsAPIClient()
    clips_in_campaigns = db.fetchall("""
        SELECT c.clip_id, c.stream_id
        FROM clips c
        JOIN ad_campaigns ac ON ac.clip_id = c.clip_id
        WHERE ac.campaign_start >= NOW() - INTERVAL '7 days'
          AND c.ad_performance_loaded = false
    """)

    for clip in clips_in_campaigns:
        metrics = ads_client.get_clip_metrics(clip["clip_id"])
        db.execute("""
            INSERT INTO ad_performance (
                clip_id, campaign_id, impressions, clicks, ctr,
                conversions, cvr, revenue, roas, avg_watch_pct,
                recorded_at
            ) VALUES (...)
        """, {**metrics, "clip_id": clip["clip_id"]})

        db.execute("UPDATE clips SET ad_performance_loaded=true WHERE clip_id=:id",
                   {"id": clip["clip_id"]})
```

**Composite performance label:**

```python
def compute_performance_label(ad_row: dict) -> float:
    """
    Combine CTR, CVR, and watch-through rate into a single 0-1 performance score.
    This becomes the training target in Phase 2.
    """
    # Normalize each metric against the 95th percentile in the dataset
    ctr_norm  = min(1.0, ad_row["ctr"]  / CTR_P95)
    cvr_norm  = min(1.0, ad_row["cvr"]  / CVR_P95)
    watch_norm = min(1.0, ad_row["avg_watch_pct"] / 100.0)

    # Weighted: conversion rate matters most
    return (
        0.20 * ctr_norm +
        0.60 * cvr_norm +
        0.20 * watch_norm
    )
```

---

### Phase 3: Closed-Loop Continuous Learning (Month 5+)

**Goal:** Automated weekly retraining cycle. Model improves every week with fresh data.

---

## Retraining Pipeline

### Architecture

```
Every Sunday 02:00 UTC
    │
    ▼
[SageMaker Pipeline: WeeklyRetraining]
    │
    ├── Step 1: DataPreparation
    │   ├── Query human_reviews (Phase 1 labels)
    │   ├── Query ad_performance (Phase 2 labels, where available)
    │   ├── Merge: prefer performance labels over human labels when both exist
    │   ├── Feature engineering (normalize, encode categoricals)
    │   └── Write train/val/test splits to S3: ebay-live-models/training-data/
    │
    ├── Step 2: ModelTraining
    │   ├── Train XGBoost on training set
    │   ├── Hyperparameter tuning (SageMaker Automatic Model Tuning)
    │   └── Write model artifact to S3: ebay-live-models/candidates/{timestamp}/
    │
    ├── Step 3: ModelEvaluation
    │   ├── Score test set with new model
    │   ├── Compare against champion model on same test set
    │   ├── Metrics: NDCG@10, Spearman correlation, AUC
    │   └── Pass if new model beats champion by ≥ 2% on NDCG@10
    │
    ├── Step 4: ChampionChallenge (if evaluation passed)
    │   ├── Register new model in SageMaker Model Registry
    │   ├── Promote to challenger status
    │   └── Trigger A/B test (10% traffic → challenger)
    │
    └── Step 5: Notification
        ├── Publish training report to SNS → Slack: #ml-platform
        └── If champion replaced: PagerDuty alert to ML team
```

### Training Data Schema

```python
# Feature vector per clip (X)
FEATURES = [
    # Stage 2 signal scores (raw, 0-1)
    "keyword_score_max",      # Max keyword score in clip window
    "keyword_score_mean",     # Mean keyword score in clip window
    "chat_score_max",
    "chat_score_mean",
    "emotion_score_max",
    "emotion_score_mean",
    "prosody_score_max",
    "prosody_score_mean",
    "product_score_max",
    "product_score_mean",
    "ocr_score_max",
    "audio_event_score_max",

    # Clip structural features
    "duration_seconds",
    "composite_score",
    "peak_score",
    "start_position_ratio",   # start_seconds / stream_duration (early vs. late in stream)

    # Signal event features
    "has_price_drop_event",   # Boolean: keyword type PURCHASE_INTENT fired
    "has_scarcity_event",     # Boolean: SCARCITY fired
    "has_product_reveal",     # Boolean: PRODUCT_REVEAL fired
    "n_unique_signal_types",  # How many distinct signal types fired

    # Seller context features
    "seller_avg_score",       # This seller's historical avg clip score
    "seller_clip_count",      # How many clips this seller has produced

    # LLM scores (where available)
    "llm_ad_score",           # 1-10, or -1 if not scored
    "llm_visual_quality",
    "llm_purchase_motivation",

    # Categorical (one-hot encoded)
    "category_id",
    "narrative_role",
]

# Label (y)
# Phase 1: human_rating (1-5, normalized to 0-1)
# Phase 2: performance_label (0-1, derived from CTR/CVR/watch)
# Phase 3: weighted average (prefer performance when available)
```

### Training Code (SageMaker job script)

```python
import xgboost as xgb
from sklearn.model_selection import train_test_split
from sklearn.metrics import ndcg_score
import mlflow

def train(args):
    mlflow.set_tracking_uri(args.mlflow_uri)
    mlflow.set_experiment("ebay-live-clip-scoring")

    with mlflow.start_run():
        # Load data
        df = pd.read_parquet(f"s3://ebay-live-models/training-data/{args.dataset_version}/")

        X = df[FEATURES]
        y = df["label"]

        X_train, X_test, y_train, y_test = train_test_split(X, y, test_size=0.2, random_state=42)

        # Train XGBoost regressor (predicts clip quality score 0-1)
        model = xgb.XGBRegressor(
            n_estimators=args.n_estimators,
            max_depth=args.max_depth,
            learning_rate=args.learning_rate,
            subsample=0.8,
            colsample_bytree=0.8,
            objective="reg:squarederror",
            tree_method="hist",
        )
        model.fit(X_train, y_train, eval_set=[(X_test, y_test)], verbose=False)

        # Evaluate
        y_pred = model.predict(X_test)
        ndcg = ndcg_score([y_test.values], [y_pred])
        spearman = spearmanr(y_test, y_pred).correlation

        mlflow.log_params({"n_estimators": args.n_estimators, "max_depth": args.max_depth})
        mlflow.log_metrics({"ndcg@10": ndcg, "spearman": spearman})

        # Save model
        model_path = f"/opt/ml/model/xgboost_scorer_{args.run_id}.json"
        model.save_model(model_path)
        mlflow.xgboost.log_model(model, "model")

        # Feature importance (for explainability and weight tuning)
        importance = dict(zip(FEATURES, model.feature_importances_))
        mlflow.log_dict(importance, "feature_importance.json")
```

---

## Champion/Challenger A/B Testing

```
┌───────────────────────────────────────────────────────────┐
│  All new video jobs                                        │
│           │                                               │
│    ┌──────┴──────┐                                       │
│    │             │                                        │
│    │ 90%         │ 10%                                   │
│    ▼             ▼                                        │
│ [Champion     [Challenger                                 │
│  Model]        Model]                                    │
│    │             │                                        │
│    └──────┬──────┘                                        │
│           │                                               │
│  Both models score each clip independently.               │
│  Champion score is used for ranking.                      │
│  Challenger score is stored in clip_scores table.         │
│                                                           │
│  After 2 weeks: compare which clips were approved         │
│  more often in challenger group vs. champion group.       │
│  If challenger NDCG is ≥ 2% better → promote challenger. │
└───────────────────────────────────────────────────────────┘
```

Implementation:

```python
def score_clip_with_model_routing(
    candidate: dict,
    job_id: str,
    models: dict  # {"champion": model_v1, "challenger": model_v2}
) -> dict:
    """
    Route 10% of jobs to challenger model.
    Store both scores; use champion for ranking.
    """
    import hashlib
    # Deterministic routing by job_id hash
    hash_val = int(hashlib.md5(job_id.encode()).hexdigest(), 16) % 100
    use_challenger = (hash_val < 10)

    champion_score = models["champion"].predict(candidate["features"])
    challenger_score = models["challenger"].predict(candidate["features"]) if "challenger" in models else None

    return {
        "champion_score": champion_score,
        "challenger_score": challenger_score,
        "active_model": "challenger" if use_challenger else "champion",
        "final_score": challenger_score if use_challenger else champion_score
    }
```

---

## Per-Seller Baseline Update

Seller baselines are updated weekly as part of the retraining pipeline:

```python
def update_seller_baseline(seller_id: str):
    """
    Compute mean and std for each signal scorer from the past 30 days
    of clips for this seller. Minimum 20 clips required.
    """
    rows = db.fetchall("""
        SELECT cs.scorer_name, cs.score
        FROM clip_scores cs
        JOIN clips c ON cs.clip_id = c.clip_id
        WHERE c.seller_id = :seller_id
          AND c.created_at >= NOW() - INTERVAL '30 days'
    """, {"seller_id": seller_id})

    by_scorer = {}
    for row in rows:
        by_scorer.setdefault(row["scorer_name"], []).append(row["score"])

    baseline = {}
    for scorer, scores in by_scorer.items():
        if len(scores) >= 20:
            baseline[scorer] = {
                "mean": float(np.mean(scores)),
                "std":  float(np.std(scores)),
                "n_samples": len(scores),
                "updated_at": datetime.utcnow().isoformat()
            }
        else:
            # Not enough data: keep previous or use global default
            pass

    s3.put_object(
        Bucket="ebay-live-models",
        Key=f"seller-baselines/{seller_id}/baseline.json",
        Body=json.dumps(baseline)
    )
```

---

## Signal Weight Auto-Tuning

After sufficient performance data is available, the signal weights used in Stage 3 composite scoring can be replaced with the learned XGBoost feature importances:

```python
def extract_optimal_weights_from_model(model: xgb.XGBRegressor) -> dict:
    """
    Convert XGBoost feature importances to signal weights.
    Only use the 'max score' features as they map directly to signal timelines.
    """
    importance = dict(zip(FEATURES, model.feature_importances_))

    # Extract weights for the signal timeline features
    raw_weights = {
        "keyword_spotter":         importance.get("keyword_score_max", 0),
        "chat_velocity":           importance.get("chat_score_max", 0),
        "rekognition_scorer":      importance.get("emotion_score_max", 0),
        "prosody_analyzer":        importance.get("prosody_score_max", 0),
        "yolov8_product_detector": importance.get("product_score_max", 0),
        "textract_ocr":            importance.get("ocr_score_max", 0),
        "audio_event_detector":    importance.get("audio_event_score_max", 0),
    }

    # Normalize to sum to 1.0
    total = sum(raw_weights.values())
    normalized = {k: round(v / total, 4) for k, v in raw_weights.items()}

    # Write to S3
    s3.put_object(
        Bucket="ebay-live-models",
        Key="scorer-weights/current.json",
        Body=json.dumps({"weights": normalized, "source": "xgboost_importance", "updated_at": datetime.utcnow().isoformat()})
    )
    return normalized
```

---

## Model Versioning & Rollback

Every model is versioned in SageMaker Model Registry. Rollback is one CLI command:

```bash
# Promote a previous model version back to champion
aws sagemaker update-model-package \
  --model-package-arn arn:aws:sagemaker:us-east-1:{account}:model-package/ebay-live-clip-scorer/5 \
  --model-approval-status Approved

# Update the worker config to use the previous scorer weights
aws s3 cp \
  s3://ebay-live-models/scorer-weights/v2.1.0.json \
  s3://ebay-live-models/scorer-weights/current.json
```

---

## Data Flywheel Metrics

Track the improvement of the feedback loop over time:

| Metric | Phase 1 Baseline | Phase 3 Target |
|---|---|---|
| Human review approval rate | ~60% (unknown signals) | >85% (model pre-filters) |
| Avg time per review | 45 seconds | 15 seconds (confident clips) |
| Auto-approval rate (score ≥ 9.5) | ~8% | >25% |
| NDCG@10 (ranking quality) | 0.72 (initial) | >0.88 |
| Clips approved that drove sales | Unmeasured | Measured + tracked |

---

## Feedback Loop Monitoring

| Monitor | Frequency | Alert Condition |
|---|---|---|
| Training job failure | Weekly | Any failure → PagerDuty |
| Model drift: score distribution | Daily | P50 score shifts >0.1 in 7 days |
| Auto-approval rate | Daily | Drops below 10% or exceeds 50% |
| Human disagreement with LLM score | Weekly | Humans reject >30% of LLM 9+ clips |
| Challenger vs. champion delta | Bi-weekly | Neither is better after 2 weeks |
