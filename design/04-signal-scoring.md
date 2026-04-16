# Design: 04 — Stage 2 Signal Scoring

## Overview

Stage 2 runs seven signal scorers in parallel. Each scorer reads Stage 1 artifacts from S3, computes a per-second signal timeline (an array of float values in [0.0, 1.0] for each second of the video), and writes its timeline JSON to S3. The Candidate Generator (Stage 3) merges all timelines into a composite score.

**Signal Scorers:**
1. `keyword-spotter` — eBay-specific phrase detection on ASR transcript
2. `rekognition-scorer` — Face emotion + scene labels via AWS Rekognition
3. `yolov8-product-detector` — Custom product detection per eBay category
4. `textract-ocr` — Price, countdown, promotional text extraction
5. `prosody-analyzer` — Pitch, pace, volume-based excitement scoring
6. `audio-event-detector` — Laughter, applause, exclamation detection
7. `chat-velocity-integrator` — Live chat message rate and sentiment

All scorers output a **signal timeline JSON** conforming to the schema in `schemas/data-models.md`.

---

## Signal Timeline Output Schema

Every scorer writes one file:

```
s3://ebay-live-processing/{stream_id}/signals/{scorer_name}_timeline.json
```

```json
{
  "stream_id": "stream_xyz789",
  "scorer": "keyword_spotter",
  "version": "1.0.0",
  "duration_seconds": 7825,
  "resolution_seconds": 1,
  "timeline": [0.0, 0.0, 0.95, 0.0, 0.82, ...],
  "events": [
    {
      "timestamp_seconds": 2.1,
      "event_type": "PRICE_DROP",
      "label": "price just dropped",
      "confidence": 0.97,
      "raw_text": "price just dropped to 199 dollars"
    }
  ],
  "metadata": {}
}
```

`timeline` is always length == `duration_seconds`, one float per second.
`events` are high-confidence point detections with full context.

---

## Scorer 1: Keyword Spotter

### Responsibility

Scan the ASR transcript for eBay Live commerce signals — keywords and phrases that indicate purchase intent, scarcity, excitement, or product reveals. Produces a per-second timeline score based on detected keywords and their commercial weight.

### Implementation

```python
import json
import re
from dataclasses import dataclass

@dataclass
class Keyword:
    pattern: str          # Regex pattern
    category: str         # PURCHASE_INTENT | SCARCITY | EXCITEMENT | PRODUCT_REVEAL
    weight: float         # Contribution to timeline score (0.0 to 1.0)
    regex: re.Pattern = None

    def __post_init__(self):
        self.regex = re.compile(self.pattern, re.IGNORECASE)

# ─────────────────────────────────────────────────────────────────
# eBay Live Keyword Bank
# ─────────────────────────────────────────────────────────────────

KEYWORDS: list[Keyword] = [

    # ── PURCHASE INTENT (highest weight) ──────────────────────────
    Keyword(r"price\s+(just\s+)?drop(ped)?", "PURCHASE_INTENT", 1.0),
    Keyword(r"going\s+down\s+to", "PURCHASE_INTENT", 1.0),
    Keyword(r"now\s+only\s+\$?\d+", "PURCHASE_INTENT", 1.0),
    Keyword(r"flash\s+sale", "PURCHASE_INTENT", 1.0),
    Keyword(r"limited\s+time\s+(offer|deal|only)", "PURCHASE_INTENT", 0.95),
    Keyword(r"today\s+only", "PURCHASE_INTENT", 0.9),
    Keyword(r"buy\s+it\s+now", "PURCHASE_INTENT", 0.85),
    Keyword(r"best\s+offer\s+(accepted|welcome)", "PURCHASE_INTENT", 0.85),
    Keyword(r"free\s+shipping", "PURCHASE_INTENT", 0.7),
    Keyword(r"ebay\s+exclusive", "PURCHASE_INTENT", 0.9),
    Keyword(r"(never|won't)\s+(find|see)\s+(this|it)\s+(anywhere|cheaper)", "PURCHASE_INTENT", 0.9),

    # ── SCARCITY (high weight) ─────────────────────────────────────
    Keyword(r"only\s+\d+\s+left", "SCARCITY", 1.0),
    Keyword(r"last\s+(one|chance|call)", "SCARCITY", 0.95),
    Keyword(r"almost\s+gone", "SCARCITY", 0.95),
    Keyword(r"selling\s+(out\s+)?fast", "SCARCITY", 0.9),
    Keyword(r"going\s+going\s+gone", "SCARCITY", 1.0),
    Keyword(r"running\s+out", "SCARCITY", 0.85),
    Keyword(r"final\s+(units?|pieces?|items?)", "SCARCITY", 0.9),
    Keyword(r"one\s+per\s+customer", "SCARCITY", 0.75),

    # ── EXCITEMENT / SOCIAL PROOF ──────────────────────────────────
    Keyword(r"oh\s+my\s+god", "EXCITEMENT", 0.8),
    Keyword(r"are\s+you\s+kidding\s+me", "EXCITEMENT", 0.8),
    Keyword(r"(this\s+is\s+)?insane", "EXCITEMENT", 0.75),
    Keyword(r"can('t| not)\s+believe", "EXCITEMENT", 0.75),
    Keyword(r"you\s+(need|have\s+to\s+have)\s+this", "EXCITEMENT", 0.8),
    Keyword(r"deal\s+of\s+the\s+(century|day|year)", "EXCITEMENT", 0.85),
    Keyword(r"(absolutely\s+)?amazing", "EXCITEMENT", 0.5),
    Keyword(r"look\s+at\s+this", "EXCITEMENT", 0.6),
    Keyword(r"check\s+this\s+out", "EXCITEMENT", 0.6),
    Keyword(r"wow(,?\s+look)?", "EXCITEMENT", 0.65),
    Keyword(r"thank\s+you\s+(so\s+much\s+)?(for\s+)?(buying|purchasing|ordering)", "EXCITEMENT", 0.7),
    Keyword(r"\d+\s+(people\s+are\s+)?watching", "EXCITEMENT", 0.5),

    # ── PRODUCT REVEAL ─────────────────────────────────────────────
    Keyword(r"here\s+it\s+is", "PRODUCT_REVEAL", 0.85),
    Keyword(r"let\s+me\s+(show|open|unbox)", "PRODUCT_REVEAL", 0.8),
    Keyword(r"straight\s+out\s+of\s+the\s+box", "PRODUCT_REVEAL", 0.9),
    Keyword(r"(brand\s+)?new\s+in\s+(the\s+)?box", "PRODUCT_REVEAL", 0.85),
    Keyword(r"authentication\s+(card|certificate)", "PRODUCT_REVEAL", 0.75),
    Keyword(r"let('s| us)\s+take\s+a\s+look", "PRODUCT_REVEAL", 0.7),
    Keyword(r"and\s+you\s+also\s+get", "PRODUCT_REVEAL", 0.8),
    Keyword(r"comes\s+with", "PRODUCT_REVEAL", 0.6),
    Keyword(r"serial\s+number", "PRODUCT_REVEAL", 0.5),
    Keyword(r"condition\s+is\s+(new|excellent|very\s+good|good)", "PRODUCT_REVEAL", 0.7),
]

def score_transcript(transcript: dict, duration_seconds: int) -> dict:
    """
    Assign keyword scores to each second of the video.
    If a keyword is detected at word timestamp T, the score is applied
    to seconds [T-1, T, T+1] with decay to capture context window.
    """
    timeline = [0.0] * duration_seconds
    events = []

    for segment in transcript["segments"]:
        for word_data in segment.get("words", []):
            word_text = word_data["word"]
            word_start = word_data["start"]
            word_prob = word_data.get("probability", 1.0)

            # Build context window: current word + next 10 words from this segment
            # to allow multi-word phrase matching
            # (Implementation: use sliding window on segment text)

        # Match at segment level for phrase patterns
        seg_text = segment["text"]
        seg_start = segment["start"]
        seg_end = segment["end"]

        for kw in KEYWORDS:
            matches = list(kw.regex.finditer(seg_text))
            for match in matches:
                # Estimate timestamp within segment proportionally
                char_ratio = match.start() / max(len(seg_text), 1)
                event_time = seg_start + char_ratio * (seg_end - seg_start)
                t = int(event_time)

                # Apply score with ±1 second context window
                for offset in [-1, 0, 1]:
                    idx = t + offset
                    if 0 <= idx < duration_seconds:
                        decay = 1.0 if offset == 0 else 0.5
                        timeline[idx] = min(1.0, timeline[idx] + kw.weight * decay)

                events.append({
                    "timestamp_seconds": round(event_time, 2),
                    "event_type": kw.category,
                    "label": match.group(0),
                    "confidence": round(kw.weight, 2),
                    "raw_text": seg_text.strip()
                })

    return build_timeline_output("keyword_spotter", stream_id, timeline, events, duration_seconds)
```

### Output Example

```json
{
  "scorer": "keyword_spotter",
  "events": [
    {
      "timestamp_seconds": 1823.4,
      "event_type": "PURCHASE_INTENT",
      "label": "price just dropped",
      "confidence": 1.0,
      "raw_text": "the price just dropped to one ninety nine"
    },
    {
      "timestamp_seconds": 1826.1,
      "event_type": "SCARCITY",
      "label": "only 3 left",
      "confidence": 1.0,
      "raw_text": "we only have 3 left in stock"
    }
  ]
}
```

---

## Scorer 2: Rekognition Scorer

### Responsibility

Use AWS Rekognition to detect:
- **Face emotions** on each analysis frame — produce an excitement score based on emotion classifications
- **Scene labels** — identify product-relevant labels (e.g., "Electronics", "Mobile Phone", "Packaging")

### Implementation

```python
import boto3
from concurrent.futures import ThreadPoolExecutor, as_completed
import json

rekognition = boto3.client("rekognition", region_name="us-east-1")

EXCITEMENT_EMOTION_WEIGHTS = {
    "HAPPY":     0.8,
    "SURPRISED": 1.0,   # Surprise = peak excitement signal
    "DISGUSTED": 0.0,
    "SAD":       0.0,
    "ANGRY":     0.2,
    "CALM":      0.0,
    "CONFUSED":  0.3,
    "FEAR":      0.1,
}

def score_frame_emotions(frame_s3_key: str, bucket: str) -> dict:
    """Detect faces and emotions in a single frame."""
    response = rekognition.detect_faces(
        Image={"S3Object": {"Bucket": bucket, "Name": frame_s3_key}},
        Attributes=["ALL"]
    )

    if not response["FaceDetails"]:
        return {"emotion_score": 0.0, "face_count": 0, "dominant_emotion": None}

    # Use the largest/most confident face (assumed to be the host)
    primary_face = max(response["FaceDetails"], key=lambda f: f["BoundingBox"]["Width"])
    emotions = {e["Type"]: e["Confidence"] / 100.0 for e in primary_face["Emotions"]}

    # Weighted excitement score
    excitement = sum(
        EXCITEMENT_EMOTION_WEIGHTS.get(emo, 0.0) * conf
        for emo, conf in emotions.items()
    )

    dominant_emo = max(emotions.items(), key=lambda x: x[1])

    return {
        "emotion_score": min(1.0, excitement),
        "face_count": len(response["FaceDetails"]),
        "dominant_emotion": dominant_emo[0],
        "face_coverage": primary_face["BoundingBox"]["Width"] * primary_face["BoundingBox"]["Height"]
    }

def score_all_frames(frame_manifest: dict, processing_bucket: str, duration_seconds: int) -> dict:
    """
    Score all analysis frames in parallel (max 20 concurrent Rekognition calls).
    Rekognition rate limit: 50 TPS — 20 concurrent is safe.
    """
    timeline = [0.0] * duration_seconds
    events = []
    frame_results = {}

    with ThreadPoolExecutor(max_workers=20) as executor:
        futures = {
            executor.submit(
                score_frame_emotions,
                frame["s3_key"],
                processing_bucket
            ): frame["timestamp_seconds"]
            for frame in frame_manifest["frames"]
        }

        for future in as_completed(futures):
            t = futures[future]
            t_int = int(t)
            try:
                result = future.result()
                frame_results[t_int] = result
                if t_int < duration_seconds:
                    timeline[t_int] = result["emotion_score"]
                if result["emotion_score"] > 0.7:
                    events.append({
                        "timestamp_seconds": t,
                        "event_type": "HOST_EXCITEMENT",
                        "label": result["dominant_emotion"],
                        "confidence": result["emotion_score"]
                    })
            except Exception as e:
                logger.warning(f"Rekognition failed for frame at t={t}: {e}")

    return build_timeline_output("rekognition_scorer", stream_id, timeline, events, duration_seconds,
                                  metadata={"frame_results_sample": dict(list(frame_results.items())[:5])})
```

### Cost Control

- AWS Rekognition: ~$0.001 per image for DetectFaces
- At 1fps for 2-hour stream: 7,200 images × $0.001 = **$7.20 per video**
- **Optimization**: Only analyze frames where face detection confidence from a pre-screen is high, or use 0.5fps. At 0.5fps: $3.60/video.
- Further optimization: batch Rekognition calls using the Video API (async) which is cheaper than image-level calls for full videos.

**Recommended approach for scale:** Use `start_face_detection` (video API) once per video rather than per-frame image calls. This reduces cost to ~$0.10/minute × 120min = **$12/video** at video API pricing, but eliminates per-frame API overhead and is more accurate. Evaluate cost vs. accuracy tradeoff.

---

## Scorer 3: YOLOv8 Product Detector

### Responsibility

Detect and track eBay products in video frames using a custom-trained YOLOv8 model. Produces a per-second timeline score based on product visibility, centrality, and confidence.

### Model Specification

| Parameter | Value |
|---|---|
| Architecture | YOLOv8m (medium) |
| Input resolution | 640×640 |
| Classes | eBay product categories: 20 classes (see below) |
| Training data | 50,000 annotated frames from eBay Live recordings |
| mAP@50 target | >0.75 |
| Inference speed | ~40ms per frame on T4 GPU |

**Product Classes (initial 20):**
```
smartphone, laptop, tablet, smartwatch, headphones,
sneakers, handbag, clothing, jewelry, watch,
toy, gaming_console, camera, tv, appliance,
collectible, book, beauty_product, sports_equipment, generic_boxed_product
```

### Implementation

```python
from ultralytics import YOLO
import numpy as np
import boto3

def load_model(s3_model_key: str) -> YOLO:
    """Download model from S3 and load."""
    s3 = boto3.client("s3")
    local_path = "/tmp/yolov8_ebay.pt"
    s3.download_file("ebay-live-models", s3_model_key, local_path)
    return YOLO(local_path)

def score_product_visibility(
    model: YOLO,
    frames: list[str],   # list of local frame file paths
    timestamps: list[float]
) -> tuple[list[float], list[dict]]:
    """
    Run batch inference on frames. Returns per-second timeline and events.
    """
    timeline = {}
    events = []

    # YOLOv8 supports batched inference
    BATCH_SIZE = 32
    for i in range(0, len(frames), BATCH_SIZE):
        batch_frames = frames[i:i+BATCH_SIZE]
        batch_times = timestamps[i:i+BATCH_SIZE]

        results = model(batch_frames, verbose=False, imgsz=640)

        for result, t in zip(results, batch_times):
            t_int = int(t)
            score = compute_product_score(result)
            timeline[t_int] = max(timeline.get(t_int, 0.0), score)

            if score > 0.6 and result.boxes is not None:
                best_box = result.boxes[result.boxes.conf.argmax()]
                events.append({
                    "timestamp_seconds": t,
                    "event_type": "PRODUCT_VISIBLE",
                    "label": model.names[int(best_box.cls)],
                    "confidence": float(best_box.conf),
                    "bbox": best_box.xyxyn.tolist()[0]
                })

    # Fill timeline with 0s for missing seconds
    full_timeline = [timeline.get(i, 0.0) for i in range(max(timeline.keys(), default=0) + 1)]
    return full_timeline, events

def compute_product_score(result) -> float:
    """
    Score product presence in a frame based on:
    - Detection confidence
    - Bounding box area (larger = more prominent = better ad)
    - Centrality (center of frame = better ad composition)
    """
    if result.boxes is None or len(result.boxes) == 0:
        return 0.0

    scores = []
    for box in result.boxes:
        conf = float(box.conf)
        # Normalized box: x1, y1, x2, y2 in [0,1]
        x1, y1, x2, y2 = box.xyxyn.tolist()[0]
        area = (x2 - x1) * (y2 - y1)

        # Centrality: distance from box center to frame center
        cx, cy = (x1 + x2) / 2, (y1 + y2) / 2
        dist_from_center = ((cx - 0.5)**2 + (cy - 0.5)**2) ** 0.5
        centrality = max(0.0, 1.0 - dist_from_center * 2)

        # Size bonus: products covering >15% of frame are well-featured
        size_score = min(1.0, area / 0.15)

        frame_score = conf * 0.5 + centrality * 0.3 + size_score * 0.2
        scores.append(frame_score)

    return min(1.0, max(scores))
```

### Container Spec

| Parameter | Value |
|---|---|
| Image | `ebay-live/yolov8-detector:latest` |
| Base | `pytorch/pytorch:2.1.0-cuda12.1-cudnn8-runtime` |
| CPU | 4 vCPU |
| Memory | 16 GB |
| GPU | 1× T4 (g4dn.xlarge) |
| Model cached in image | Yes — `yolov8_ebay_latest.pt` baked in at build time |

---

## Scorer 4: Textract OCR

### Responsibility

Extract text from video frames to detect price displays, countdown timers, promotional banners, and product name overlays. Focuses on frames that likely contain text overlays (high-contrast regions, bottom-third of frame where eBay price graphics appear).

### Implementation

```python
import boto3
textract = boto3.client("textract", region_name="us-east-1")

PRICE_PATTERN = re.compile(r'\$\s*\d+(?:,\d{3})*(?:\.\d{2})?')
COUNTDOWN_PATTERN = re.compile(r'\d{1,2}:\d{2}(?::\d{2})?')
PERCENT_OFF_PATTERN = re.compile(r'\d{1,3}%\s*off', re.IGNORECASE)
SCARCITY_PATTERN = re.compile(r'only\s+\d+\s+left|last\s+\d+', re.IGNORECASE)

def ocr_frame(frame_s3_key: str, bucket: str) -> dict:
    response = textract.detect_document_text(
        Document={"S3Object": {"Bucket": bucket, "Name": frame_s3_key}}
    )
    lines = [block["Text"] for block in response["Blocks"] if block["BlockType"] == "LINE"]
    full_text = " ".join(lines)

    detections = []
    score = 0.0

    price_matches = PRICE_PATTERN.findall(full_text)
    if price_matches:
        detections.append({"type": "PRICE", "values": price_matches})
        score = max(score, 0.7)

    countdown_matches = COUNTDOWN_PATTERN.findall(full_text)
    if countdown_matches:
        detections.append({"type": "COUNTDOWN", "values": countdown_matches})
        score = max(score, 0.9)

    percent_matches = PERCENT_OFF_PATTERN.findall(full_text)
    if percent_matches:
        detections.append({"type": "PERCENT_OFF", "values": percent_matches})
        score = max(score, 0.85)

    scarcity_matches = SCARCITY_PATTERN.findall(full_text)
    if scarcity_matches:
        detections.append({"type": "SCARCITY_TEXT", "values": scarcity_matches})
        score = max(score, 0.95)

    return {"score": score, "detections": detections, "raw_text": full_text}
```

**Cost optimization:** Only run Textract on keyframes (every 5 seconds) rather than all analysis frames. The eBay price overlay is visible for multiple seconds, so 0.2fps coverage is sufficient.

At 0.2fps for 2-hour stream: 1,440 frames × ~$0.0015/page = **$2.16/video**.

---

## Scorer 5: Prosody Analyzer

### Responsibility

Convert raw prosody features from `audio-analyzer` (Stage 1) into a single excitement score per second. No new computation — this is a lightweight aggregation worker.

### Implementation

```python
def compute_prosody_excitement_score(prosody: dict) -> list[float]:
    """
    Combine normalized prosody signals into a single per-second excitement score.
    Weights determined from domain knowledge; refined via feedback loop.
    """
    pitch_norm = np.array(prosody["pitch_normalized"])
    pitch_var  = np.array(prosody["pitch_variance_normalized"])
    rms_norm   = np.array(prosody["rms_normalized"])
    rate_norm  = np.array(prosody["speaking_rate_normalized"])
    onset_norm = np.array(prosody["onset_normalized"])

    duration = min(len(pitch_norm), len(rms_norm), len(rate_norm), len(onset_norm))

    excitement = (
        0.30 * pitch_norm[:duration] +       # High pitch = excitement
        0.25 * pitch_var[:duration] +         # Pitch variance = animated speech
        0.20 * rms_norm[:duration] +          # Loudness
        0.15 * rate_norm[:duration] +         # Speaking rate
        0.10 * onset_norm[:duration]          # Sudden audio events
    )

    return np.clip(excitement, 0.0, 1.0).tolist()
```

---

## Scorer 6: Audio Event Detector

### Responsibility

Detect specific audio events associated with excitement in live commerce: laughter, applause, audience cheers, and sharp exclamations ("Oh!", "Wow!").

### Implementation

Uses a pre-trained audio event classifier (PANNs — Pretrained Audio Neural Networks, specifically CNN14 from AudioSet).

```python
import torch
from panns_inference import AudioTagging

at = AudioTagging(checkpoint_path=None, device="cpu")

# AudioSet class IDs for relevant events:
RELEVANT_CLASSES = {
    "Laughter":         0.7,
    "Applause":         0.9,
    "Cheering":         0.9,
    "Crowd":            0.5,
    "Exclamation":      0.8,
    "Shout":            0.6,
    "Speech":           0.0,    # Baseline — ignore
}

def detect_audio_events(audio_path: str, duration_seconds: int) -> tuple[list[float], list[dict]]:
    """
    Slide a 2-second window over the audio at 1-second hops.
    Classify each window with PANNs CNN14.
    """
    import soundfile as sf
    import numpy as np

    audio, sr = sf.read(audio_path)
    if audio.ndim > 1:
        audio = audio.mean(axis=1)  # mono

    WINDOW = 2 * sr   # 2-second window
    HOP    = sr       # 1-second hop

    timeline = []
    events = []

    for i in range(0, len(audio) - WINDOW + 1, HOP):
        chunk = audio[i:i + WINDOW]
        t = i // sr

        # PANNs expects (batch, samples)
        chunk_input = torch.FloatTensor(chunk).unsqueeze(0)
        clipwise_output, _ = at.inference(chunk_input)

        # clipwise_output shape: (1, 527) — AudioSet 527 classes
        labels = at.labels  # list of 527 class names

        score = 0.0
        for label, weight in RELEVANT_CLASSES.items():
            class_idx = labels.index(label) if label in labels else -1
            if class_idx >= 0:
                class_prob = float(clipwise_output[0][class_idx])
                if class_prob > 0.5:
                    score = max(score, class_prob * weight)
                    if class_prob > 0.6:
                        events.append({
                            "timestamp_seconds": t,
                            "event_type": "AUDIO_EVENT",
                            "label": label,
                            "confidence": round(class_prob, 3)
                        })

        timeline.append(min(1.0, score))

    # Pad to full duration if needed
    while len(timeline) < duration_seconds:
        timeline.append(0.0)

    return timeline[:duration_seconds], events
```

---

## Scorer 7: Chat Velocity Integrator

### Responsibility

Convert the pre-processed chat data (loaded during ingestion) into a per-second excitement score based on comment rate, sentiment, and purchase-intent keywords.

### Input

Reads from: `s3://ebay-live-processing/{stream_id}/signals/chat_raw.json`
(Written by the Chat Pre-loader Lambda during ingestion)

### Implementation

```python
def compute_chat_score(chat_data: dict, duration_seconds: int) -> list[float]:
    """
    Combine message_rate, sentiment, and intent into a single score.
    Apply smoothing with a 5-second rolling window.
    """
    message_rate = np.array(chat_data["message_rate"][:duration_seconds])
    sentiment    = np.array(chat_data["sentiment_score"][:duration_seconds])
    intent       = np.array(chat_data["intent_score"][:duration_seconds])

    # Normalize message rate (peak message rate = 1.0)
    rate_norm = message_rate / max(message_rate.max(), 1)

    # Normalize sentiment to [0, 1] (assuming range [-1, 1])
    sent_norm = (sentiment + 1) / 2

    # Intent is already [0, 1]

    combined = (
        0.40 * rate_norm +     # Volume of chat = social proof
        0.35 * intent +        # Purchase intent keywords
        0.25 * sent_norm       # Positive sentiment
    )

    # 5-second Gaussian smoothing to avoid spiky single-second peaks
    from scipy.ndimage import gaussian_filter1d
    smoothed = gaussian_filter1d(combined, sigma=2.5)

    return np.clip(smoothed, 0.0, 1.0).tolist()
```

**Fallback:** If no chat log was available (`has_chat_log = false`), this scorer writes a flat zero timeline. Stage 3 handles the missing signal gracefully by excluding it from the composite score calculation.

---

## Composite Signal Weights

These weights are used by the Candidate Generator (Stage 3). They represent the initial configuration; values are updated via the feedback loop.

```python
SIGNAL_WEIGHTS = {
    "keyword_spotter":         0.30,   # Highest weight: direct commerce signal
    "chat_velocity":           0.20,   # Social proof signal
    "rekognition_scorer":      0.15,   # Host excitement
    "prosody_analyzer":        0.15,   # Vocal excitement
    "yolov8_product_detector": 0.10,   # Product visibility
    "textract_ocr":            0.05,   # Price/countdown overlays
    "audio_event_detector":    0.05,   # Crowd/laughter events
}

# If chat log unavailable, redistribute its weight:
SIGNAL_WEIGHTS_NO_CHAT = {
    "keyword_spotter":         0.38,
    "rekognition_scorer":      0.20,
    "prosody_analyzer":        0.20,
    "yolov8_product_detector": 0.12,
    "textract_ocr":            0.05,
    "audio_event_detector":    0.05,
}
```

These weights are loaded from a configuration file stored in S3 (`ebay-live-models/scorer-weights/current.json`) rather than hardcoded, so they can be updated without redeploying workers.
