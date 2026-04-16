# Design: 03 — Stage 1 Analysis Workers

## Overview

Stage 1 consists of four parallel workers that extract raw features from the source video. These workers produce the foundational artifacts that all Stage 2 signal scorers depend on. All four workers run concurrently in separate EKS pods, triggered simultaneously by the Step Functions `Parallel` state.

**Workers:**
1. `frame-extractor` — Extract frames at analysis resolution
2. `asr-worker` — Transcribe speech with word-level timestamps
3. `scene-detector` — Detect shot boundaries and scene transitions
4. `audio-analyzer` — Compute audio energy, onset, and prosody features

All workers are stateless containers. Input is read from S3; output is written to S3. Worker state is never stored in memory beyond a single job execution.

---

## Common Worker Pattern

Every Stage 1 worker follows this structure:

```python
import boto3
import os
import json
import logging
from pathlib import Path
from aws_lambda_powertools import Logger, Tracer, Metrics

logger = Logger()
tracer = Tracer()
s3 = boto3.client("s3")

def main():
    # 1. Read env vars (injected by Step Functions ECS override)
    job_id = os.environ["JOB_ID"]
    stream_id = os.environ["STREAM_ID"]
    s3_raw_bucket = os.environ["S3_RAW_BUCKET"]
    s3_raw_key = os.environ["S3_RAW_KEY"]
    s3_processing_bucket = os.environ["S3_PROCESSING_BUCKET"]

    # 2. Download source video (or audio) to /tmp
    local_path = download_from_s3(s3_raw_bucket, s3_raw_key, f"/tmp/{stream_id}/recording.mp4")

    # 3. Process
    result = run_analysis(local_path, stream_id)

    # 4. Upload output artifacts to S3
    upload_result(result, s3_processing_bucket, stream_id)

    # 5. Exit 0 — Step Functions marks task as success
    logger.info("Worker completed", job_id=job_id, stream_id=stream_id)
```

---

## Worker 1: Frame Extractor

### Responsibility

Extract still frames from the source video at two resolutions and rates:
- **Analysis frames**: 1 fps at 640×360 — used by all visual signal scorers in Stage 2
- **Keyframes**: 1 per every 5 seconds at 1280×720 — used for LLM scoring thumbnails and clip thumbnail selection

### Container Spec

| Parameter | Value |
|---|---|
| Image | `ebay-live/frame-extractor:latest` |
| Base image | `python:3.11-slim` + FFmpeg 6.0 |
| CPU | 2 vCPU |
| Memory | 4 GB |
| GPU | Not required |
| EKS node type | `m6i.large` (CPU cluster) |

### FFmpeg Commands

**Analysis frames (1fps, 640×360):**
```bash
ffmpeg \
  -i /tmp/{stream_id}/recording.mp4 \
  -vf "fps=1,scale=640:360:force_original_aspect_ratio=decrease,pad=640:360:(ow-iw)/2:(oh-ih)/2" \
  -q:v 5 \
  -frame_pts 1 \
  /tmp/{stream_id}/frames/frame_%06d.jpg \
  -loglevel warning
```

**Keyframes (1 per 5s, 1280×720):**
```bash
ffmpeg \
  -i /tmp/{stream_id}/recording.mp4 \
  -vf "fps=0.2,scale=1280:720:force_original_aspect_ratio=decrease,pad=1280:720:(ow-iw)/2:(oh-ih)/2" \
  -q:v 2 \
  /tmp/{stream_id}/keyframes/keyframe_%06d.jpg \
  -loglevel warning
```

**Audio extraction (for audio-analyzer):**
```bash
ffmpeg \
  -i /tmp/{stream_id}/recording.mp4 \
  -vn \
  -acodec pcm_s16le \
  -ar 16000 \
  -ac 1 \
  /tmp/{stream_id}/audio.wav \
  -loglevel warning
```

The audio extraction is done here (once) to avoid each worker re-extracting audio independently.

### Output Structure

```
s3://ebay-live-processing/{stream_id}/frames/
  frame_000001.jpg    (second 1)
  frame_000002.jpg    (second 2)
  ...
  frame_007825.jpg    (last frame)

s3://ebay-live-processing/{stream_id}/keyframes/
  keyframe_000001.jpg   (5 second mark)
  keyframe_000002.jpg   (10 second mark)
  ...

s3://ebay-live-processing/{stream_id}/audio.wav
```

### Frame Index Manifest

The worker also writes a manifest JSON listing all extracted frames with their exact timestamps:

```json
{
  "stream_id": "stream_xyz789",
  "total_frames": 7825,
  "frame_rate_fps": 1,
  "frames": [
    {"index": 1, "timestamp_seconds": 1.0, "s3_key": "stream_xyz789/frames/frame_000001.jpg"},
    {"index": 2, "timestamp_seconds": 2.0, "s3_key": "stream_xyz789/frames/frame_000002.jpg"}
  ]
}
```

Written to: `s3://ebay-live-processing/{stream_id}/frame_manifest.json`

### Storage Estimate

For a 2-hour stream:
- 7,200 frames × ~15 KB avg JPEG = ~108 MB analysis frames
- 1,440 keyframes × ~60 KB = ~86 MB keyframes
- Total: ~200 MB intermediate storage per video (auto-deleted after 30 days)

---

## Worker 2: ASR Worker

### Responsibility

Transcribe the full audio track with word-level timestamps using OpenAI Whisper large-v3.

### Container Spec

| Parameter | Value |
|---|---|
| Image | `ebay-live/asr-worker:latest` |
| Base image | `nvidia/cuda:12.1.0-cudnn8-runtime-ubuntu22.04` + Python 3.11 |
| CPU | 4 vCPU |
| Memory | 16 GB |
| GPU | 1× NVIDIA T4 (g4dn.xlarge) |
| EKS node type | `g4dn.xlarge` (GPU cluster) |
| Model | `openai/whisper-large-v3` |
| Model size | ~3 GB (pre-loaded in container image) |

### Whisper Configuration

```python
import whisper
import torch

def transcribe(audio_path: str) -> dict:
    model = whisper.load_model("large-v3", device="cuda")

    result = model.transcribe(
        audio=audio_path,
        language="en",
        task="transcribe",
        word_timestamps=True,       # Required: we need word-level timing
        verbose=False,
        fp16=True,                  # Use float16 for speed on GPU
        temperature=0.0,            # Greedy decoding (most deterministic)
        condition_on_previous_text=True,
        initial_prompt=(
            "This is an eBay Live shopping stream. "
            "The host is selling products including electronics, fashion, and collectibles. "
            "Common phrases: 'Buy It Now', 'flash sale', 'limited time', 'only a few left', "
            "'free shipping', 'going going gone', 'price drop', 'best offer'."
        )
    )
    return result
```

**Why `initial_prompt`:** Whisper uses the initial prompt as context for decoding. By priming it with eBay Live vocabulary, we significantly improve accuracy on domain-specific terms like "Buy It Now," seller names, and product categories that would otherwise be misheard.

### Output Format

```json
{
  "stream_id": "stream_xyz789",
  "language": "en",
  "duration_seconds": 7825.0,
  "word_count": 42301,
  "segments": [
    {
      "id": 0,
      "start": 0.0,
      "end": 4.2,
      "text": "Welcome back everyone to our iPhone flash sale!",
      "words": [
        {"word": "Welcome", "start": 0.0, "end": 0.4, "probability": 0.99},
        {"word": "back", "start": 0.4, "end": 0.6, "probability": 0.98},
        {"word": "everyone", "start": 0.6, "end": 1.1, "probability": 0.97},
        {"word": "to", "start": 1.2, "end": 1.3, "probability": 0.99},
        {"word": "our", "start": 1.3, "end": 1.5, "probability": 0.98},
        {"word": "iPhone", "start": 1.6, "end": 2.0, "probability": 0.95},
        {"word": "flash", "start": 2.1, "end": 2.4, "probability": 0.97},
        {"word": "sale", "start": 2.4, "end": 2.8, "probability": 0.99}
      ],
      "avg_logprob": -0.12,
      "no_speech_prob": 0.02
    }
  ]
}
```

Written to: `s3://ebay-live-processing/{stream_id}/transcript.json`

### Performance Characteristics

| Stream Length | Whisper large-v3 GPU Time | Memory Peak |
|---|---|---|
| 30 min | ~1.5 min | 8 GB VRAM |
| 1 hour | ~3 min | 8 GB VRAM |
| 2 hours | ~6 min | 8 GB VRAM |
| 4 hours | ~12 min | 8 GB VRAM |

Speed: approximately **15–20× real-time** on a single T4 GPU with fp16.

### Fallback Strategy

If Whisper fails (GPU OOM, CUDA error):
1. Retry with `whisper-medium` model (3 GB VRAM) — lower accuracy but more stable
2. If that also fails, fall back to **AWS Transcribe** (cloud API):
   ```python
   import boto3
   transcribe_client = boto3.client("transcribe")
   # Start async job; poll for completion
   ```
3. If all fail: mark ASR as unavailable in the job manifest; pipeline continues without transcript (keyword scoring will be skipped, other signals still run)

---

## Worker 3: Scene Detector

### Responsibility

Detect all shot boundaries (hard cuts, dissolves, fades) in the video and produce a timeline of scene transitions. This enables Stage 2 and Stage 3 to avoid creating clips that span scene transitions unnecessarily.

### Container Spec

| Parameter | Value |
|---|---|
| Image | `ebay-live/scene-detector:latest` |
| Base image | `python:3.11-slim` + OpenCV 4.x |
| CPU | 2 vCPU |
| Memory | 4 GB |
| GPU | Not required |
| EKS node type | `m6i.large` |

### PySceneDetect Configuration

```python
from scenedetect import open_video, SceneManager, ContentDetector, ThresholdDetector

def detect_scenes(video_path: str) -> list[dict]:
    video = open_video(video_path)
    scene_manager = SceneManager()

    # ContentDetector: detects cuts based on frame content changes
    # Threshold 27 is empirically good for live stream content
    # (lower = more sensitive; live streams have frequent camera moves)
    scene_manager.add_detector(
        ContentDetector(
            threshold=27.0,
            min_scene_len=15   # Minimum 15 frames (~0.5s at 30fps) per scene
        )
    )

    # ThresholdDetector: detects fades to/from black
    scene_manager.add_detector(
        ThresholdDetector(
            threshold=12,
            fade_bias=0
        )
    )

    scene_manager.detect_scenes(video, show_progress=False)
    scene_list = scene_manager.get_scene_list()

    scenes = []
    for i, (start_time, end_time) in enumerate(scene_list):
        scenes.append({
            "scene_id": i,
            "start_seconds": start_time.get_seconds(),
            "end_seconds": end_time.get_seconds(),
            "duration_seconds": (end_time - start_time).get_seconds(),
            "start_frame": start_time.get_frames(),
            "end_frame": end_time.get_frames()
        })

    return scenes
```

### Live Stream-Specific Adjustments

Live streams have several unique characteristics that require tuning vs. broadcast video:
- **Frequent B-roll cutaways**: Producer switches to product close-up shots. These are valid cuts but don't indicate a new "topic."
- **Picture-in-picture overlays**: Price graphics, countdown timers appear and disappear. These cause false positive scene changes.
- **Gradual zoom/pan**: Host moves around; smooth motion creates gradual content changes.

**Post-processing to merge micro-scenes:**
```python
def merge_short_scenes(scenes: list[dict], min_duration: float = 3.0) -> list[dict]:
    """
    Merge scenes shorter than min_duration seconds into adjacent scenes.
    Short scenes are typically B-roll flashes, not meaningful segment boundaries.
    """
    merged = []
    buffer = None
    for scene in scenes:
        if buffer is None:
            buffer = scene.copy()
        elif scene["duration_seconds"] < min_duration:
            # Absorb short scene into buffer
            buffer["end_seconds"] = scene["end_seconds"]
            buffer["duration_seconds"] = buffer["end_seconds"] - buffer["start_seconds"]
        else:
            merged.append(buffer)
            buffer = scene.copy()
    if buffer:
        merged.append(buffer)
    return merged
```

### Output Format

```json
{
  "stream_id": "stream_xyz789",
  "total_scenes": 142,
  "scenes": [
    {
      "scene_id": 0,
      "start_seconds": 0.0,
      "end_seconds": 45.3,
      "duration_seconds": 45.3,
      "transition_type": "hard_cut"
    },
    {
      "scene_id": 1,
      "start_seconds": 45.3,
      "end_seconds": 48.1,
      "duration_seconds": 2.8,
      "transition_type": "fade_from_black"
    }
  ],
  "scene_boundary_seconds": [45.3, 48.1, 123.7, ...]
}
```

Written to: `s3://ebay-live-processing/{stream_id}/shots.json`

---

## Worker 4: Audio Analyzer

### Responsibility

Compute a set of audio features at high temporal resolution (every 100ms) to capture energy dynamics, onset events, and prosodic characteristics. These form the basis for excitement detection and audio event detection in Stage 2.

### Container Spec

| Parameter | Value |
|---|---|
| Image | `ebay-live/audio-analyzer:latest` |
| Base image | `python:3.11-slim` + Librosa 0.10, NumPy, SciPy |
| CPU | 4 vCPU |
| Memory | 8 GB |
| GPU | Not required |
| EKS node type | `m6i.xlarge` |

### Analysis Pipeline

```python
import librosa
import numpy as np
import json

def analyze_audio(audio_path: str, stream_id: str) -> dict:
    """
    Load mono 16kHz WAV and compute all audio features.
    Frame hop: 100ms (hop_length = 1600 samples at 16kHz)
    """
    y, sr = librosa.load(audio_path, sr=16000, mono=True)

    HOP = 1600      # 100ms hop
    WIN = 3200      # 200ms window

    # --- RMS Energy (loudness) ---
    rms = librosa.feature.rms(y=y, frame_length=WIN, hop_length=HOP)[0]
    rms_db = librosa.amplitude_to_db(rms, ref=np.max)

    # --- Zero Crossing Rate (speech vs. music/noise indicator) ---
    zcr = librosa.feature.zero_crossing_rate(y=y, frame_length=WIN, hop_length=HOP)[0]

    # --- Spectral Centroid (brightness — higher = more excitement/energy) ---
    spec_centroid = librosa.feature.spectral_centroid(y=y, sr=sr, hop_length=HOP)[0]

    # --- Onset Strength (sudden audio events: exclamations, applause, sounds) ---
    onset_env = librosa.onset.onset_strength(y=y, sr=sr, hop_length=HOP)

    # --- Pitch (F0) estimation via pyin ---
    f0, voiced_flag, voiced_probs = librosa.pyin(
        y=y,
        fmin=librosa.note_to_hz("C2"),
        fmax=librosa.note_to_hz("C7"),
        sr=sr,
        hop_length=HOP
    )
    f0_clean = np.where(voiced_flag, f0, 0.0)  # 0 for unvoiced frames

    # --- Speaking Rate (words per second, derived from voiced segment density) ---
    speaking_rate = compute_speaking_rate(voiced_flag, hop_length=HOP, sr=sr)

    # Convert frame arrays to per-100ms JSON-serializable lists
    frames_per_second = 10  # 100ms hop = 10 frames per second

    return {
        "stream_id": stream_id,
        "duration_seconds": len(y) / sr,
        "hop_ms": 100,
        "frames_per_second": frames_per_second,
        "total_frames": len(rms),
        "rms_db": rms_db.tolist(),
        "zcr": zcr.tolist(),
        "spectral_centroid_hz": spec_centroid.tolist(),
        "onset_strength": onset_env.tolist(),
        "pitch_hz": f0_clean.tolist(),
        "voiced_flag": voiced_flag.tolist(),
        "speaking_rate_wps": speaking_rate.tolist()
    }

def compute_speaking_rate(voiced_flag: np.ndarray, hop_length: int, sr: int) -> np.ndarray:
    """
    Estimate speaking rate in a sliding 2-second window.
    High speaking rate (>4 words/sec) correlates with excitement.
    """
    window_frames = int(2.0 * sr / hop_length)  # 20 frames for 2-second window
    rate = np.zeros_like(voiced_flag, dtype=float)
    for i in range(len(voiced_flag)):
        start = max(0, i - window_frames // 2)
        end = min(len(voiced_flag), i + window_frames // 2)
        window = voiced_flag[start:end]
        # Rough words/sec: count voiced→unvoiced transitions (proxy for syllables)
        transitions = np.sum(np.diff(window.astype(int)) == -1)
        duration_sec = (end - start) * hop_length / sr
        rate[i] = transitions / max(duration_sec, 0.1)
    return rate
```

### Derived Prosody Features

In addition to raw features, the analyzer computes higher-level prosody signals:

```python
def compute_prosody_signals(audio_features: dict) -> dict:
    """
    Compute excitement-related prosody signals from raw audio features.
    All values normalized to [0, 1] at 1-second resolution.
    """
    hop_ms = audio_features["hop_ms"]
    fps = 1000 // hop_ms  # frames per second (10 for 100ms hop)

    pitch = np.array(audio_features["pitch_hz"])
    rms = np.array(audio_features["rms_db"])
    onset = np.array(audio_features["onset_strength"])
    speaking_rate = np.array(audio_features["speaking_rate_wps"])

    # Aggregate to 1-second resolution
    def agg_to_seconds(arr: np.ndarray) -> np.ndarray:
        n_sec = len(arr) // fps
        return np.array([arr[i*fps:(i+1)*fps].mean() for i in range(n_sec)])

    pitch_1s = agg_to_seconds(pitch)
    rms_1s = agg_to_seconds(rms)
    onset_1s = agg_to_seconds(onset)
    rate_1s = agg_to_seconds(speaking_rate)

    # Pitch variance in a 5-second sliding window (high variance = animated speech)
    def sliding_variance(arr: np.ndarray, window: int = 5) -> np.ndarray:
        out = np.zeros_like(arr)
        for i in range(len(arr)):
            s = max(0, i - window // 2)
            e = min(len(arr), i + window // 2 + 1)
            out[i] = np.std(arr[s:e])
        return out

    pitch_variance_1s = sliding_variance(pitch_1s)

    # Normalize each signal to [0, 1]
    def normalize(arr: np.ndarray) -> np.ndarray:
        mn, mx = arr.min(), arr.max()
        if mx == mn:
            return np.zeros_like(arr)
        return (arr - mn) / (mx - mn)

    return {
        "pitch_normalized": normalize(pitch_1s).tolist(),
        "pitch_variance_normalized": normalize(pitch_variance_1s).tolist(),
        "rms_normalized": normalize(rms_1s).tolist(),
        "onset_normalized": normalize(onset_1s).tolist(),
        "speaking_rate_normalized": normalize(rate_1s).tolist(),
        "duration_seconds": len(pitch_1s)
    }
```

### Output Files

**Raw features** (100ms resolution):
Written to: `s3://ebay-live-processing/{stream_id}/audio_features_raw.json`

**Prosody signals** (1-second resolution, normalized):
Written to: `s3://ebay-live-processing/{stream_id}/prosody.json`

**Audio energy timeline** (1-second resolution, for Stage 2):
Written to: `s3://ebay-live-processing/{stream_id}/audio_energy.json`

```json
{
  "stream_id": "stream_xyz789",
  "duration_seconds": 7825,
  "resolution_seconds": 1,
  "rms_db_per_second": [-18.2, -16.4, -12.1, ...],
  "onset_strength_per_second": [0.12, 0.45, 0.89, ...]
}
```

---

## Container Environment Variables (All Workers)

| Variable | Description | Example |
|---|---|---|
| `JOB_ID` | Unique job identifier | `job_20260416_abc123` |
| `STREAM_ID` | Stream identifier | `stream_xyz789` |
| `SELLER_ID` | Seller identifier | `seller_abc123` |
| `S3_RAW_BUCKET` | Source video bucket | `ebay-live-raw-videos` |
| `S3_RAW_KEY` | Source video S3 key | `2026/04/.../recording.mp4` |
| `S3_PROCESSING_BUCKET` | Output artifacts bucket | `ebay-live-processing` |
| `AWS_REGION` | AWS region | `us-east-1` |
| `LOG_LEVEL` | Logging level | `INFO` |

---

## Health Check & Graceful Shutdown

Each worker handles SIGTERM gracefully:

```python
import signal
import sys

shutdown_requested = False

def handle_sigterm(signum, frame):
    global shutdown_requested
    shutdown_requested = True
    logger.warning("SIGTERM received — will stop after current chunk")

signal.signal(signal.SIGTERM, handle_sigterm)

# In processing loop:
if shutdown_requested:
    logger.error("Shutdown before completion — exiting with code 1")
    sys.exit(1)  # Step Functions marks task as failed → retry
```

EKS terminates pods with SIGTERM + 30-second grace period. The non-zero exit code ensures Step Functions retries the task.

---

## Output Summary Table

| Worker | Output File | Format | Used By |
|---|---|---|---|
| frame-extractor | `frames/frame_*.jpg` | JPEG | Rekognition, YOLOv8, Textract |
| frame-extractor | `keyframes/keyframe_*.jpg` | JPEG | LLM Scorer, thumbnail selection |
| frame-extractor | `frame_manifest.json` | JSON | All Stage 2 visual workers |
| frame-extractor | `audio.wav` | WAV 16kHz | ASR, Audio Analyzer |
| asr-worker | `transcript.json` | JSON | Keyword Spotter, Prosody Analyzer |
| scene-detector | `shots.json` | JSON | Candidate Generator (clip boundary logic) |
| audio-analyzer | `audio_energy.json` | JSON | Audio Event Detector |
| audio-analyzer | `prosody.json` | JSON | Prosody Analyzer (Stage 2) |
