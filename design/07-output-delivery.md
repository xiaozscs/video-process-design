# Design: 07 — Stage 5 Output Delivery

## Overview

Stage 5 is the final production stage. It takes the scored and ranked clip candidates, extracts the actual video segments from the source recording, transcodes them into multiple formats for different ad placements, selects the best thumbnail, matches clips to eBay catalog listings, writes all metadata to PostgreSQL, distributes clips via CloudFront CDN, and fires webhooks to downstream systems.

---

## Processing Steps

```
1. Load scored candidates (llm_scores.json → clip_candidates.json)
2. Rank clips by final_score
3. For each clip candidate:
   a. Extract clip segment from source video (FFmpeg)
   b. Submit to MediaConvert for multi-format transcoding
   c. Select best thumbnail frame
   d. Run catalog matching
   e. Write clip record to PostgreSQL
4. Generate CloudFront pre-signed URLs for all clips
5. (Optional) Narrative assembly: build composite ad reel
6. Fire webhook to downstream ad systems
7. Update videos table: status = COMPLETED
```

---

## Step 1: Load & Rank Candidates

```python
def load_ranked_candidates(stream_id: str) -> list[dict]:
    """
    Merge clip_candidates.json and llm_scores.json.
    Apply final_score from LLM scoring if available, else use composite_score.
    Sort descending by final_score.
    """
    candidates = load_json(f"{stream_id}/clip_candidates.json")["candidates"]
    llm_scores = load_json(f"{stream_id}/llm_scores.json")

    llm_by_id = {s["candidate_id"]: s for s in llm_scores.get("scores", [])}

    for cand in candidates:
        llm = llm_by_id.get(cand["candidate_id"])
        if llm:
            cand["final_score"] = llm["final_score"]
            cand["llm_ad_score"] = llm.get("llm_ad_score")
            cand["llm_response"] = llm.get("llm_response")
            cand["llm_scored"] = True
        else:
            cand["final_score"] = cand["composite_score"]
            cand["llm_scored"] = False

    return sorted(candidates, key=lambda c: c["final_score"], reverse=True)
```

---

## Step 2: Clip Extraction (FFmpeg)

Each clip is extracted from the source MP4 at the original quality (no re-encode in this step — copy codecs).

```python
import subprocess
import shlex

def extract_clip(
    source_s3_bucket: str,
    source_s3_key: str,
    start_seconds: int,
    end_seconds: int,
    output_path: str,
    clip_id: str
) -> str:
    """
    Extract clip from source video using stream copy (no re-encode).
    Fast and lossless. Output is the source container format (MP4/H.264).
    """
    duration = end_seconds - start_seconds

    # Build FFmpeg command
    # -ss before -i: seek before input (fast seek, may be slightly imprecise)
    # -t: duration
    # -c copy: stream copy, no re-encode
    # -avoid_negative_ts make_zero: handle PTS correctly after seek
    cmd = [
        "ffmpeg",
        "-ss", str(start_seconds),
        "-i", f"s3://{source_s3_bucket}/{source_s3_key}",
        "-t", str(duration),
        "-c", "copy",
        "-avoid_negative_ts", "make_zero",
        "-movflags", "+faststart",   # Optimize for web playback
        "-y",                         # Overwrite if exists
        output_path
    ]

    # FFmpeg can read from S3 via s3:// protocol when aws-sdk plugin is available
    # Alternative: download source first, then process
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
    if result.returncode != 0:
        raise RuntimeError(f"FFmpeg extraction failed: {result.stderr}")

    return output_path
```

**Note on S3 streaming:** For large source files (4-hour streams = ~8 GB), downloading first is more reliable. Use boto3 to download to `/tmp/source.mp4`, then run FFmpeg on the local file. `/tmp` on EKS pod has 20 GB ephemeral storage.

### Precision Seek Strategy

Stream copy (`-c copy`) seeks to the nearest keyframe, which may cause up to 2 seconds of imprecision at the start. For precise cuts (e.g., starting exactly at a keyword moment):

```python
# Re-encode only first and last 3 seconds; copy the middle
# This gives frame-accurate cuts with minimal re-encode cost
def extract_clip_precise(source_path: str, start: int, end: int, output_path: str):
    cmd = [
        "ffmpeg",
        "-i", source_path,
        "-ss", str(start),
        "-to", str(end),
        "-c:v", "libx264",    # Re-encode video (precise)
        "-c:a", "aac",        # Re-encode audio
        "-preset", "fast",
        "-crf", "18",         # High quality
        "-movflags", "+faststart",
        "-y",
        output_path
    ]
    subprocess.run(cmd, check=True, timeout=180)
```

Use precise extraction for clips with `final_score > 0.85` (these will likely become ads). Use stream copy for lower-scored clips.

---

## Step 3: MediaConvert Multi-Format Transcoding

After extracting the source-quality clip, AWS Elemental MediaConvert produces the final delivery formats.

### Output Formats

| Format | Resolution | Aspect Ratio | Bitrate | Use Case |
|---|---|---|---|---|
| `source_16x9.mp4` | 1920×1080 | 16:9 | 4 Mbps H.264 | Desktop web ads, YouTube pre-roll |
| `social_9x16.mp4` | 1080×1920 | 9:16 | 3 Mbps H.264 | TikTok, Instagram Reels, Shorts |
| `square_1x1.mp4` | 1080×1080 | 1:1 | 3 Mbps H.264 | Instagram Feed, Facebook |
| `preview_16x9.mp4` | 854×480 | 16:9 | 1 Mbps H.264 | Review UI playback (fast load) |

### Reframe Strategy for 9:16 and 1:1

Live streams are natively 16:9. For vertical/square reframing:

```python
# Smart crop: focus on center-weighted subject detection
# Use FFmpeg smartcrop filter which analyzes frames to keep the
# most visually important region in frame

# 9:16 from 16:9: crop 9/16 of width from center
# 1920x1080 → crop to 607x1080 then scale to 1080x1920

ffmpeg_9x16_filter = (
    "crop=ih*9/16:ih:(iw-ih*9/16)/2:0,"    # Crop to 9:16 (center horizontal)
    "scale=1080:1920"
)

# For clips where face/product is detected off-center,
# use the YOLOv8 product detection bounding box center
# to adjust the crop X offset:
def compute_crop_x(product_bbox_center_x: float, frame_width: int, crop_width: int) -> int:
    """
    Place the crop window so the product center is in the crop center.
    Clamp to valid range.
    """
    ideal_crop_x = int(product_bbox_center_x * frame_width - crop_width / 2)
    return max(0, min(frame_width - crop_width, ideal_crop_x))
```

### MediaConvert Job Template

```python
import boto3

mediaconvert = boto3.client("mediaconvert", endpoint_url=MEDIACONVERT_ENDPOINT)

def create_mediaconvert_job(
    clip_id: str,
    input_s3_uri: str,
    output_s3_prefix: str,
    product_center_x: float = 0.5
) -> str:
    """Create a MediaConvert job and return job ID."""

    crop_x_9x16 = compute_crop_x(product_center_x, 1920, 607)

    job_settings = {
        "Role": MEDIACONVERT_ROLE_ARN,
        "Settings": {
            "Inputs": [{
                "FileInput": input_s3_uri,
                "AudioSelectors": {"Audio Selector 1": {"DefaultSelection": "DEFAULT"}},
                "VideoSelector": {}
            }],
            "OutputGroups": [
                # ── 16:9 Source Quality ──────────────────────────────
                {
                    "Name": "16x9_outputs",
                    "OutputGroupSettings": {
                        "Type": "FILE_GROUP_SETTINGS",
                        "FileGroupSettings": {"Destination": f"{output_s3_prefix}/{clip_id}/"}
                    },
                    "Outputs": [
                        {
                            "NameModifier": "source_16x9",
                            "VideoDescription": {
                                "Width": 1920, "Height": 1080,
                                "CodecSettings": {
                                    "Codec": "H_264",
                                    "H264Settings": {"Bitrate": 4000000, "QualityTuningLevel": "SINGLE_PASS_HQ"}
                                }
                            },
                            "AudioDescriptions": [{"CodecSettings": {"Codec": "AAC", "AacSettings": {"Bitrate": 128000}}}],
                            "ContainerSettings": {"Container": "MP4", "Mp4Settings": {"CslgAtom": "INCLUDE", "FreeSpaceBox": "EXCLUDE", "MoovPlacement": "PROGRESSIVE_DOWNLOAD"}}
                        },
                        {
                            "NameModifier": "preview_16x9",
                            "VideoDescription": {
                                "Width": 854, "Height": 480,
                                "CodecSettings": {
                                    "Codec": "H_264",
                                    "H264Settings": {"Bitrate": 1000000, "QualityTuningLevel": "SINGLE_PASS"}
                                }
                            },
                            "AudioDescriptions": [{"CodecSettings": {"Codec": "AAC", "AacSettings": {"Bitrate": 96000}}}],
                            "ContainerSettings": {"Container": "MP4", "Mp4Settings": {"MoovPlacement": "PROGRESSIVE_DOWNLOAD"}}
                        }
                    ]
                },
                # ── 9:16 Vertical ────────────────────────────────────
                {
                    "Name": "9x16_outputs",
                    "OutputGroupSettings": {
                        "Type": "FILE_GROUP_SETTINGS",
                        "FileGroupSettings": {"Destination": f"{output_s3_prefix}/{clip_id}/"}
                    },
                    "Outputs": [{
                        "NameModifier": "social_9x16",
                        "VideoDescription": {
                            "Width": 1080, "Height": 1920,
                            "VideoPreprocessors": {
                                "ImageInserter": {},
                                "Crop": {"X": crop_x_9x16, "Y": 0, "Width": 607, "Height": 1080}
                            },
                            "CodecSettings": {
                                "Codec": "H_264",
                                "H264Settings": {"Bitrate": 3000000}
                            }
                        },
                        "AudioDescriptions": [{"CodecSettings": {"Codec": "AAC", "AacSettings": {"Bitrate": 128000}}}],
                        "ContainerSettings": {"Container": "MP4", "Mp4Settings": {"MoovPlacement": "PROGRESSIVE_DOWNLOAD"}}
                    }]
                }
            ]
        }
    }

    response = mediaconvert.create_job(**job_settings)
    return response["Job"]["Id"]
```

### MediaConvert Job Monitoring

MediaConvert jobs are asynchronous. Completion is notified via SNS:

```
MediaConvert Job → CloudWatch Events → SNS Topic: mediaconvert-job-complete
    → SQS Queue: output-delivery-callbacks
    → Lambda: handle-mediaconvert-completion
        → Update clip record in DB with transcode status
        → Proceed to CDN URL generation
```

---

## Step 4: Thumbnail Selection

The best thumbnail is selected from the keyframes within the clip window using a multi-factor scoring approach:

```python
def select_best_thumbnail(
    candidate: dict,
    stream_id: str,
    product_scores: list[float],   # YOLOv8 per-frame scores
    emotion_scores: list[float],   # Rekognition per-frame scores
) -> str:
    """
    Select the keyframe with best combined product visibility + host emotion.
    Returns the S3 key of the selected thumbnail frame.
    """
    start = candidate["start_seconds"]
    end   = candidate["end_seconds"]

    # Get all keyframe timestamps within window
    kf_times = range(
        (start // 5) * 5 + 5,   # First keyframe after start
        end,
        5                         # Every 5 seconds
    )

    best_score = -1
    best_key = None

    for t in kf_times:
        if t >= len(product_scores) or t >= len(emotion_scores):
            continue
        # Thumbnail score: product visibility + emotion (avoid pure emotion without product)
        thumb_score = 0.6 * product_scores[t] + 0.4 * emotion_scores[t]
        # Avoid first and last 3 seconds (often mid-cut or trailing)
        if t < start + 3 or t > end - 3:
            thumb_score *= 0.5

        if thumb_score > best_score:
            best_score = thumb_score
            best_key = f"{stream_id}/keyframes/keyframe_{t:06d}.jpg"

    return best_key
```

The selected thumbnail is copied to:
```
s3://ebay-live-thumbnails/{stream_id}/{clip_id}/thumbnail.jpg
```

---

## Step 5: Catalog Matching

Each clip is matched to one or more eBay listing IDs by combining:
1. OCR-detected product text in the clip
2. YOLOv8-detected product category
3. Stream metadata (seller_id, category_id)

```python
import requests

EBAY_CATALOG_API = "https://api.ebay.com/buy/browse/v1/item_summary/search"

def match_to_catalog(
    seller_id: str,
    category_id: str,
    detected_product_text: list[str],
    product_class: str,
    ebay_oauth_token: str
) -> list[dict]:
    """
    Search eBay catalog for matching listings using detected product text.
    Returns top 3 matching listings.
    """
    query = " ".join(detected_product_text[:5])  # Use top OCR text tokens
    if not query:
        return []

    headers = {"Authorization": f"Bearer {ebay_oauth_token}"}
    params = {
        "q": query,
        "category_ids": category_id,
        "filter": f"sellers:{{{seller_id}}}",  # Only this seller's listings
        "limit": 3,
        "fieldgroups": "COMPACT"
    }

    resp = requests.get(EBAY_CATALOG_API, headers=headers, params=params, timeout=10)
    if resp.status_code != 200:
        logger.warning(f"Catalog API error: {resp.status_code}")
        return []

    items = resp.json().get("itemSummaries", [])
    return [{
        "listing_id": item["itemId"],
        "title": item["title"],
        "price": item.get("price", {}).get("value"),
        "currency": item.get("price", {}).get("currency"),
        "condition": item.get("condition"),
        "image_url": item.get("image", {}).get("imageUrl")
    } for item in items]
```

---

## Step 6: PostgreSQL Writes

```python
def write_clip_to_db(
    clip_id: str,
    stream_id: str,
    seller_id: str,
    candidate: dict,
    llm_data: dict | None,
    thumbnail_key: str,
    catalog_matches: list[dict],
    output_keys: dict[str, str]
) -> None:
    """Insert clip record and related signal events to DB."""

    db.execute("""
        INSERT INTO clips (
            clip_id, stream_id, seller_id,
            start_seconds, end_seconds, duration_seconds,
            composite_score, llm_ad_score, final_score,
            narrative_role, llm_scored,
            s3_key_16x9, s3_key_9x16, s3_key_1x1, s3_key_preview,
            thumbnail_s3_key,
            suggested_headline, suggested_cta, llm_reasoning,
            status, created_at
        ) VALUES (
            :clip_id, :stream_id, :seller_id,
            :start_seconds, :end_seconds, :duration_seconds,
            :composite_score, :llm_ad_score, :final_score,
            :narrative_role, :llm_scored,
            :s3_key_16x9, :s3_key_9x16, :s3_key_1x1, :s3_key_preview,
            :thumbnail_s3_key,
            :suggested_headline, :suggested_cta, :llm_reasoning,
            'PENDING_REVIEW', NOW()
        )
    """, {...})

    # Write signal events
    for event in candidate.get("signal_breakdown", []):
        db.execute("""
            INSERT INTO signal_events (clip_id, scorer, event_type, timestamp_seconds, label, confidence)
            VALUES (:clip_id, :scorer, :event_type, :timestamp_seconds, :label, :confidence)
        """, {**event, "clip_id": clip_id})

    # Write catalog matches
    for match in catalog_matches:
        db.execute("""
            INSERT INTO catalog_matches (clip_id, listing_id, title, price, currency, confidence)
            VALUES (:clip_id, :listing_id, :title, :price, :currency, 0.8)
        """, {**match, "clip_id": clip_id})
```

---

## Step 7: CloudFront URL Generation

```python
from datetime import datetime, timedelta
import urllib.parse

CLOUDFRONT_DOMAIN = "clips.ebaylive.com"
CLOUDFRONT_KEY_ID = os.environ["CLOUDFRONT_KEY_PAIR_ID"]
CLOUDFRONT_PRIVATE_KEY = load_private_key()

def generate_presigned_url(s3_key: str, expires_in_hours: int = 24 * 30) -> str:
    """
    Generate a CloudFront signed URL valid for 30 days.
    Used for Review UI and ad platform delivery.
    """
    from botocore.signers import CloudFrontSigner
    import rsa

    expiry = datetime.utcnow() + timedelta(hours=expires_in_hours)
    url = f"https://{CLOUDFRONT_DOMAIN}/{s3_key}"

    def rsa_signer(message):
        return rsa.sign(message, CLOUDFRONT_PRIVATE_KEY, "SHA-1")

    cf_signer = CloudFrontSigner(CLOUDFRONT_KEY_ID, rsa_signer)
    return cf_signer.generate_presigned_url(url, date_less_than=expiry)
```

---

## Step 8: Narrative Assembly

If the stream produced ≥ 3 clips with distinct narrative roles (HOOK + PRODUCT_DEMO + PRICE_REVEAL or SCARCITY_CTA), the system assembles a composite 30–60 second ad reel.

```python
def assemble_narrative_reel(
    ranked_clips: list[dict],
    stream_id: str,
    output_path: str
) -> str | None:
    """
    Find clips with complementary narrative roles and concatenate them.
    Assembly order: HOOK → PRODUCT_DEMO → PRICE_REVEAL/SCARCITY_CTA
    """
    by_role = {}
    for clip in ranked_clips:
        role = clip.get("narrative_role", "GENERAL")
        if role not in by_role:
            by_role[role] = clip  # Take highest-scored clip per role

    # Minimum: need HOOK + at least one conversion signal
    if "HOOK" not in by_role:
        return None
    if "PRICE_REVEAL" not in by_role and "SCARCITY_CTA" not in by_role:
        return None

    reel_clips = [
        by_role["HOOK"],
        by_role.get("PRODUCT_DEMO"),
        by_role.get("PRICE_REVEAL") or by_role.get("SCARCITY_CTA")
    ]
    reel_clips = [c for c in reel_clips if c is not None]

    # Total reel duration target: 30–60 seconds
    total_duration = sum(c["duration_seconds"] for c in reel_clips)
    if total_duration < 20 or total_duration > 75:
        return None

    # Build FFmpeg concat file
    concat_entries = []
    for clip in reel_clips:
        concat_entries.append(f"file '{clip['local_clip_path']}'")

    concat_file = f"/tmp/{stream_id}/reel_concat.txt"
    with open(concat_file, "w") as f:
        f.write("\n".join(concat_entries))

    cmd = [
        "ffmpeg",
        "-f", "concat",
        "-safe", "0",
        "-i", concat_file,
        "-c", "copy",
        "-movflags", "+faststart",
        "-y", output_path
    ]
    subprocess.run(cmd, check=True, timeout=120)
    return output_path
```

---

## Step 9: Webhook Delivery

```python
import requests
import hmac
import hashlib

WEBHOOK_URL     = os.environ["DOWNSTREAM_WEBHOOK_URL"]
WEBHOOK_SECRET  = os.environ["WEBHOOK_HMAC_SECRET"]

def fire_webhook(stream_id: str, job_id: str, clips: list[dict]) -> None:
    """
    Notify downstream systems (eBay Ads Platform) that clips are ready.
    Payload signed with HMAC-SHA256 for authenticity.
    """
    payload = {
        "event": "CLIPS_READY",
        "stream_id": stream_id,
        "job_id": job_id,
        "clips_count": len(clips),
        "clips": [
            {
                "clip_id": c["clip_id"],
                "final_score": c["final_score"],
                "narrative_role": c.get("narrative_role"),
                "duration_seconds": c["duration_seconds"],
                "cdn_url_16x9": c["cdn_url_16x9"],
                "cdn_url_9x16": c["cdn_url_9x16"],
                "cdn_url_1x1": c["cdn_url_1x1"],
                "thumbnail_url": c["thumbnail_url"],
                "suggested_headline": c.get("suggested_headline"),
                "suggested_cta": c.get("suggested_cta"),
                "catalog_listing_id": c.get("primary_listing_id"),
                "status": "PENDING_REVIEW"
            }
            for c in clips
        ],
        "timestamp": datetime.utcnow().isoformat()
    }

    body = json.dumps(payload, separators=(",", ":"))
    signature = hmac.new(
        WEBHOOK_SECRET.encode(),
        body.encode(),
        hashlib.sha256
    ).hexdigest()

    resp = requests.post(
        WEBHOOK_URL,
        data=body,
        headers={
            "Content-Type": "application/json",
            "X-EbayLive-Signature": f"sha256={signature}",
            "X-EbayLive-Job-Id": job_id
        },
        timeout=15
    )
    resp.raise_for_status()
```

---

## S3 Output Structure

```
s3://ebay-live-clips/
  {stream_id}/
    {clip_id}/
      source_16x9.mp4
      social_9x16.mp4
      square_1x1.mp4
      preview_16x9.mp4

s3://ebay-live-thumbnails/
  {stream_id}/
    {clip_id}/
      thumbnail.jpg

s3://ebay-live-clips/
  {stream_id}/
    reel_{stream_id}.mp4     (narrative assembly, if generated)
```

---

## Container Spec

| Parameter | Value |
|---|---|
| Image | `ebay-live/output-delivery:latest` |
| Base | `python:3.11-slim` + FFmpeg 6.0 + boto3 + requests |
| CPU | 4 vCPU |
| Memory | 16 GB (for local video processing) |
| Ephemeral storage | 50 GB (source video + clips in /tmp) |
| GPU | Not required |
| EKS node type | `m6i.xlarge` with 50 GB local storage |
| Timeout | 1200 seconds (20 min) |

---

## Error Handling

| Failure | Strategy |
|---|---|
| FFmpeg extraction fails | Retry 3× with precise mode; if still failing, skip clip |
| MediaConvert job fails | MediaConvert has built-in retry; after 3 failures, mark clip as `TRANSCODE_FAILED` in DB and continue |
| Catalog API unavailable | Graceful skip — clip is written to DB without catalog match; background job retries |
| Webhook delivery fails | Retry 3× with 5s backoff; write to `webhook_failures` table for manual replay |
| DB write fails | Retry 5× with exponential backoff; this is critical — must not proceed without DB write |
