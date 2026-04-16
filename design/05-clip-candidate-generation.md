# Design: 05 — Stage 3 Clip Candidate Generation

## Overview

The Candidate Generator is the core intelligence layer of the pipeline. It reads all seven signal timelines from Stage 2, merges them into a single composite score per second, identifies peak moments, expands each peak into a clip candidate window, runs every candidate through a quality gate checklist, deduplicates near-identical candidates, and writes a ranked list of clip candidates to S3.

This is a single sequential worker (not parallel) because it requires all Stage 2 outputs before it can start.

---

## Inputs

| File | Source | Description |
|---|---|---|
| `signals/keyword_timeline.json` | Stage 2 | Keyword spotter timeline |
| `signals/rekognition_timeline.json` | Stage 2 | Face emotion timeline |
| `signals/yolov8_timeline.json` | Stage 2 | Product detection timeline |
| `signals/textract_timeline.json` | Stage 2 | OCR text detection timeline |
| `signals/prosody_timeline.json` | Stage 2 | Prosody excitement timeline |
| `signals/audio_event_timeline.json` | Stage 2 | Laughter/applause timeline |
| `signals/chat_velocity_timeline.json` | Stage 2 | Chat velocity timeline |
| `shots.json` | Stage 1 | Scene boundary list |
| `transcript.json` | Stage 1 | Full ASR transcript |
| `seller_baseline.json` | S3 models | Per-seller normalization factors |
| `scorer-weights/current.json` | S3 models | Current signal weights |

---

## Output

```
s3://ebay-live-processing/{stream_id}/clip_candidates.json
```

Also writes initial records to the `clips` PostgreSQL table with `status = CANDIDATE`.

---

## Processing Steps

### Step 1: Load & Validate All Signal Timelines

```python
import json
import numpy as np
import boto3

SCORER_NAMES = [
    "keyword_spotter",
    "rekognition_scorer",
    "yolov8_product_detector",
    "textract_ocr",
    "prosody_analyzer",
    "audio_event_detector",
    "chat_velocity",
]

def load_signal_timelines(stream_id: str, duration_seconds: int) -> dict[str, np.ndarray]:
    """
    Load all signal timelines. Missing scorers (e.g. chat if no chat log)
    are replaced with zero arrays.
    """
    s3 = boto3.client("s3")
    timelines = {}

    for scorer in SCORER_NAMES:
        key = f"{stream_id}/signals/{scorer}_timeline.json"
        try:
            obj = s3.get_object(Bucket="ebay-live-processing", Key=key)
            data = json.loads(obj["Body"].read())
            arr = np.array(data["timeline"][:duration_seconds], dtype=float)
            # Pad with zeros if shorter than expected
            if len(arr) < duration_seconds:
                arr = np.pad(arr, (0, duration_seconds - len(arr)))
            timelines[scorer] = arr
        except s3.exceptions.NoSuchKey:
            logger.warning(f"Signal timeline missing for scorer={scorer}, using zeros")
            timelines[scorer] = np.zeros(duration_seconds)

    return timelines
```

---

### Step 2: Load Seller Baseline & Normalize

Each seller has a historical baseline for each signal. Scores are normalized relative to the seller's typical range, not globally, so a naturally expressive seller doesn't always dominate.

```python
def load_seller_baseline(seller_id: str) -> dict:
    """
    Load per-seller mean and std for each scorer.
    If seller is new (no history), use global defaults.
    """
    s3 = boto3.client("s3")
    key = f"seller-baselines/{seller_id}/baseline.json"
    try:
        obj = s3.get_object(Bucket="ebay-live-models", Key=key)
        return json.loads(obj["Body"].read())
    except s3.exceptions.NoSuchKey:
        return get_global_default_baseline()

DEFAULT_BASELINE = {
    "keyword_spotter":         {"mean": 0.05, "std": 0.12},
    "rekognition_scorer":      {"mean": 0.30, "std": 0.20},
    "yolov8_product_detector": {"mean": 0.50, "std": 0.25},
    "textract_ocr":            {"mean": 0.10, "std": 0.18},
    "prosody_analyzer":        {"mean": 0.35, "std": 0.20},
    "audio_event_detector":    {"mean": 0.05, "std": 0.10},
    "chat_velocity":           {"mean": 0.15, "std": 0.18},
}

def normalize_to_baseline(
    timelines: dict[str, np.ndarray],
    baseline: dict
) -> dict[str, np.ndarray]:
    """
    Z-score normalize each timeline against the seller baseline.
    Then sigmoid-transform back to [0, 1].
    """
    normalized = {}
    for scorer, arr in timelines.items():
        b = baseline.get(scorer, DEFAULT_BASELINE[scorer])
        mean, std = b["mean"], max(b["std"], 0.01)
        z = (arr - mean) / std
        # Sigmoid to squash back to [0, 1]
        normalized[scorer] = 1.0 / (1.0 + np.exp(-z))
    return normalized
```

---

### Step 3: Compute Composite Score

```python
def compute_composite_score(
    normalized: dict[str, np.ndarray],
    weights: dict[str, float],
    has_chat: bool
) -> np.ndarray:
    """
    Weighted sum of all normalized signal timelines.
    """
    if not has_chat:
        weights = SIGNAL_WEIGHTS_NO_CHAT.copy()

    # Normalize weights to sum to 1.0 (in case of missing scorers)
    available = {k: v for k, v in weights.items() if k in normalized}
    total_weight = sum(available.values())
    available = {k: v / total_weight for k, v in available.items()}

    n = max(len(arr) for arr in normalized.values())
    composite = np.zeros(n)

    for scorer, weight in available.items():
        arr = normalized[scorer]
        composite[:len(arr)] += arr * weight

    return np.clip(composite, 0.0, 1.0)
```

---

### Step 4: Peak Detection

```python
from scipy.signal import find_peaks, gaussian

def detect_peaks(
    composite: np.ndarray,
    min_peak_score: float = 0.55,
    min_distance_seconds: int = 30
) -> np.ndarray:
    """
    Find local maxima in the composite score timeline.

    Parameters:
    - min_peak_score: minimum composite score for a valid peak
    - min_distance_seconds: minimum seconds between two peaks
      (prevents extracting two clips from the same burst of excitement)
    """
    # Smooth the composite score with a 3-second Gaussian to reduce noise
    smooth_sigma = 3.0
    kernel = gaussian(21, std=smooth_sigma)
    kernel /= kernel.sum()
    from scipy.ndimage import convolve1d
    smoothed = convolve1d(composite, kernel, mode="reflect")

    peaks, properties = find_peaks(
        smoothed,
        height=min_peak_score,
        distance=min_distance_seconds,
        prominence=0.15         # Peak must stand out from surrounding baseline
    )

    return peaks, smoothed
```

---

### Step 5: Expand Peaks to Candidate Windows

Each peak is expanded to a time window. The window is asymmetric — slightly longer tail after the peak to capture the host's reaction and the scarcity response.

```python
def expand_peak_to_window(
    peak_second: int,
    duration_seconds: int,
    composite: np.ndarray,
    shots: list[dict],
    target_duration: int = 30
) -> dict | None:
    """
    Expand a peak timestamp to a clip candidate window.
    
    Rules:
    1. Start 8 seconds before peak (pre-context)
    2. End 22 seconds after peak (reaction context)
    3. Snap start/end to nearest scene boundary if within 2 seconds
    4. Extend or trim to avoid cutting mid-sentence (use transcript)
    5. Minimum 15 seconds, maximum 60 seconds
    """
    PRE_BUFFER  = 8   # seconds before peak
    POST_BUFFER = 22  # seconds after peak
    MIN_DURATION = 15
    MAX_DURATION = 60

    raw_start = max(0, peak_second - PRE_BUFFER)
    raw_end   = min(duration_seconds, peak_second + POST_BUFFER)

    # Snap to scene boundaries
    start = snap_to_scene_boundary(raw_start, shots, tolerance=2)
    end   = snap_to_scene_boundary(raw_end,   shots, tolerance=2)

    duration = end - start
    if duration < MIN_DURATION:
        # Extend symmetrically to minimum
        pad = (MIN_DURATION - duration) // 2
        start = max(0, start - pad)
        end   = min(duration_seconds, end + pad)

    if duration > MAX_DURATION:
        # Trim: keep peak centered, trim symmetrically
        excess = duration - MAX_DURATION
        start += excess // 2
        end   -= excess - excess // 2

    # Calculate peak score within window
    window_scores = composite[start:end]
    peak_score_in_window = float(window_scores.max())
    mean_score_in_window = float(window_scores.mean())

    return {
        "start_seconds": start,
        "end_seconds": end,
        "duration_seconds": end - start,
        "peak_second": peak_second,
        "peak_score": peak_score_in_window,
        "mean_score": mean_score_in_window,
        "composite_score": peak_score_in_window  # used for ranking
    }

def snap_to_scene_boundary(t: int, shots: list[dict], tolerance: int = 2) -> int:
    """
    If a scene boundary is within `tolerance` seconds of t, snap to it.
    This avoids clips starting/ending mid-cut.
    """
    for shot in shots:
        for boundary in [shot["start_seconds"], shot["end_seconds"]]:
            if abs(t - boundary) <= tolerance:
                return int(boundary)
    return t
```

---

### Step 6: Quality Gates

Every candidate must pass ALL quality gates. Failure at any gate removes the candidate from consideration.

```python
@dataclass
class QualityGateResult:
    passed: bool
    failed_gates: list[str]
    gate_details: dict

def run_quality_gates(
    candidate: dict,
    stream_id: str,
    timelines: dict[str, np.ndarray],
    transcript: dict,
    shots: list[dict]
) -> QualityGateResult:

    start = candidate["start_seconds"]
    end   = candidate["end_seconds"]
    duration = candidate["duration_seconds"]

    failed = []
    details = {}

    # ─── Gate 1: Minimum Duration ───────────────────────────────────
    if duration < 15:
        failed.append("MIN_DURATION")
        details["duration"] = duration

    # ─── Gate 2: Maximum Duration ───────────────────────────────────
    if duration > 60:
        failed.append("MAX_DURATION")
        details["duration"] = duration

    # ─── Gate 3: Product Visibility ─────────────────────────────────
    product_window = timelines["yolov8_product_detector"][start:end]
    pct_frames_with_product = float((product_window > 0.3).mean())
    details["product_visibility_pct"] = round(pct_frames_with_product, 2)
    if pct_frames_with_product < 0.40:
        failed.append("PRODUCT_NOT_VISIBLE")

    # ─── Gate 4: Face Visibility ─────────────────────────────────────
    face_window = timelines["rekognition_scorer"][start:end]
    pct_frames_with_face = float((face_window > 0.1).mean())
    details["face_visibility_pct"] = round(pct_frames_with_face, 2)
    if pct_frames_with_face < 0.30:
        failed.append("HOST_NOT_VISIBLE")

    # ─── Gate 5: Audio Clarity ──────────────────────────────────────
    # Check for silent segments (audio dropout > 3 consecutive seconds)
    # Proxy: load audio energy timeline, check for sustained low energy
    # (Implementation: read audio_energy.json, check window)
    audio_ok = check_audio_clarity(stream_id, start, end)
    details["audio_ok"] = audio_ok
    if not audio_ok:
        failed.append("AUDIO_DROPOUT")

    # ─── Gate 6: No Scene Boundary at Start or End ──────────────────
    # Clips should not start/end within 1 second of a scene cut
    # (would look jarring; snapping in step 5 should have handled this)
    for shot in shots:
        for boundary in [shot["start_seconds"], shot["end_seconds"]]:
            if abs(start - boundary) < 1 or abs(end - boundary) < 1:
                failed.append("SCENE_BOUNDARY_CLASH")
                break

    # ─── Gate 7: Minimum Signal Strength ────────────────────────────
    # At least one strong signal must fire in the window
    max_keyword_score = float(timelines["keyword_spotter"][start:end].max())
    max_chat_score    = float(timelines["chat_velocity"][start:end].max())
    max_signal = max(max_keyword_score, max_chat_score)
    details["max_signal_score"] = round(max_signal, 3)
    if max_signal < 0.3 and candidate["composite_score"] < 0.6:
        failed.append("WEAK_SIGNAL")

    # ─── Gate 8: Transcript Completeness ────────────────────────────
    # At least 5 words spoken in the window (not a silent B-roll segment)
    words_in_window = count_words_in_window(transcript, start, end)
    details["words_in_window"] = words_in_window
    if words_in_window < 5:
        failed.append("INSUFFICIENT_SPEECH")

    return QualityGateResult(
        passed=len(failed) == 0,
        failed_gates=failed,
        gate_details=details
    )
```

---

### Step 7: Signal Breakdown per Candidate

For each passing candidate, capture which signals fired — this drives the explainability shown in the Review UI.

```python
def build_signal_breakdown(
    candidate: dict,
    timelines: dict,
    events_by_scorer: dict
) -> list[dict]:
    """
    For a candidate window, collect all named events that fired inside it.
    Returns a list of contributing signal events, sorted by confidence.
    """
    start = candidate["start_seconds"]
    end   = candidate["end_seconds"]
    breakdown = []

    for scorer, events in events_by_scorer.items():
        for event in events:
            t = event["timestamp_seconds"]
            if start <= t <= end:
                breakdown.append({
                    "scorer": scorer,
                    "timestamp_seconds": t,
                    "event_type": event["event_type"],
                    "label": event["label"],
                    "confidence": event["confidence"]
                })

    # Sort by confidence descending
    breakdown.sort(key=lambda x: x["confidence"], reverse=True)
    return breakdown[:10]  # Top 10 signals for display
```

---

### Step 8: Embedding-Based Deduplication

Clip candidates from the same stream may substantially overlap. Remove near-duplicates using a frame-embedding similarity check.

```python
from PIL import Image
import torch
import clip as openai_clip

clip_model, clip_preprocess = openai_clip.load("ViT-B/32", device="cpu")

def embed_candidate(candidate: dict, stream_id: str) -> np.ndarray:
    """
    Represent a clip candidate by the CLIP embedding of its middle keyframe.
    """
    mid_second = (candidate["start_seconds"] + candidate["end_seconds"]) // 2
    frame_key = f"{stream_id}/frames/frame_{mid_second:06d}.jpg"

    # Download frame
    s3 = boto3.client("s3")
    img_bytes = s3.get_object(Bucket="ebay-live-processing", Key=frame_key)["Body"].read()
    image = Image.open(io.BytesIO(img_bytes)).convert("RGB")

    with torch.no_grad():
        image_input = clip_preprocess(image).unsqueeze(0)
        embedding = clip_model.encode_image(image_input)
        embedding = embedding / embedding.norm(dim=-1, keepdim=True)

    return embedding.squeeze().numpy()

def deduplicate_candidates(
    candidates: list[dict],
    stream_id: str,
    similarity_threshold: float = 0.92
) -> list[dict]:
    """
    Remove candidates whose middle-frame CLIP embedding is highly similar
    to a higher-scoring already-kept candidate.
    Cosine similarity > 0.92 = near-duplicate.
    """
    # Sort by composite score descending (keep best)
    sorted_cands = sorted(candidates, key=lambda c: c["composite_score"], reverse=True)

    kept = []
    kept_embeddings = []

    for candidate in sorted_cands:
        emb = embed_candidate(candidate, stream_id)

        is_duplicate = False
        for kept_emb in kept_embeddings:
            cos_sim = float(np.dot(emb, kept_emb))
            if cos_sim > similarity_threshold:
                is_duplicate = True
                break

        if not is_duplicate:
            kept.append(candidate)
            kept_embeddings.append(emb)

    return kept
```

---

### Step 9: Narrative Roles

After deduplication, assign each clip a narrative role. This enables the Output Delivery stage to assemble a multi-clip composite ad reel.

```python
NARRATIVE_ROLES = ["HOOK", "PRODUCT_DEMO", "PRICE_REVEAL", "SCARCITY_CTA", "GENERAL"]

def assign_narrative_role(candidate: dict, signal_breakdown: list[dict]) -> str:
    """
    Assign a narrative role based on which signals are strongest.
    """
    event_types = {e["event_type"] for e in signal_breakdown}

    if "PRODUCT_REVEAL" in event_types:
        return "HOOK"
    if "PURCHASE_INTENT" in event_types and "PRICE_DROP" in str(event_types):
        return "PRICE_REVEAL"
    if "SCARCITY" in event_types:
        return "SCARCITY_CTA"
    if candidate["mean_score"] > 0.5 and "PRODUCT_VISIBLE" in event_types:
        return "PRODUCT_DEMO"
    return "GENERAL"
```

---

## Final Output: clip_candidates.json

```json
{
  "stream_id": "stream_xyz789",
  "seller_id": "seller_abc123",
  "job_id": "job_20260416_abc123",
  "generated_at": "2026-04-16T20:38:12Z",
  "total_peaks_detected": 28,
  "candidates_before_quality_gates": 28,
  "candidates_after_quality_gates": 19,
  "candidates_after_deduplication": 14,
  "candidates": [
    {
      "candidate_id": "cand_20260416_001",
      "stream_id": "stream_xyz789",
      "start_seconds": 1819,
      "end_seconds": 1850,
      "duration_seconds": 31,
      "peak_second": 1826,
      "composite_score": 0.91,
      "mean_score": 0.74,
      "rank": 1,
      "narrative_role": "PRICE_REVEAL",
      "quality_gates_passed": true,
      "quality_gate_details": {
        "product_visibility_pct": 0.87,
        "face_visibility_pct": 0.94,
        "audio_ok": true,
        "words_in_window": 127,
        "max_signal_score": 1.0
      },
      "signal_breakdown": [
        {
          "scorer": "keyword_spotter",
          "timestamp_seconds": 1823.4,
          "event_type": "PURCHASE_INTENT",
          "label": "price just dropped",
          "confidence": 1.0
        },
        {
          "scorer": "keyword_spotter",
          "timestamp_seconds": 1826.1,
          "event_type": "SCARCITY",
          "label": "only 3 left",
          "confidence": 1.0
        },
        {
          "scorer": "chat_velocity",
          "timestamp_seconds": 1826.0,
          "event_type": "CHAT_SPIKE",
          "label": "message rate spike: 47 msgs/sec",
          "confidence": 0.94
        },
        {
          "scorer": "prosody_analyzer",
          "timestamp_seconds": 1825.0,
          "event_type": "HOST_EXCITEMENT",
          "label": "pitch spike +45% above baseline",
          "confidence": 0.88
        }
      ],
      "per_signal_scores": {
        "keyword_spotter": 0.97,
        "chat_velocity": 0.91,
        "rekognition_scorer": 0.82,
        "prosody_analyzer": 0.84,
        "yolov8_product_detector": 0.88,
        "textract_ocr": 0.72,
        "audio_event_detector": 0.55
      }
    }
  ]
}
```

---

## Container Spec

| Parameter | Value |
|---|---|
| Image | `ebay-live/candidate-generator:latest` |
| Base | `python:3.11-slim` + scipy, numpy, CLIP (torch CPU) |
| CPU | 4 vCPU |
| Memory | 8 GB |
| GPU | Not required (CLIP runs on CPU here) |
| EKS node type | `m6i.xlarge` |
| Timeout | 120 seconds |

---

## Algorithm Parameters (Tunable)

All parameters are externalized to config and can be adjusted via A/B testing:

```yaml
# s3://ebay-live-models/config/candidate_generator.yaml
peak_detection:
  min_peak_score: 0.55
  min_distance_seconds: 30
  smoothing_sigma: 3.0
  prominence: 0.15

window_expansion:
  pre_buffer_seconds: 8
  post_buffer_seconds: 22
  min_duration_seconds: 15
  max_duration_seconds: 60
  scene_snap_tolerance_seconds: 2

quality_gates:
  min_product_visibility_pct: 0.40
  min_face_visibility_pct: 0.30
  min_words_in_window: 5
  min_signal_strength: 0.30
  min_composite_for_weak_signal_override: 0.60

deduplication:
  similarity_threshold: 0.92

output:
  max_candidates_per_video: 20
```
