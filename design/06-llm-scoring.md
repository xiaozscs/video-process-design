# Design: 06 — Stage 4 LLM Scoring

## Overview

Stage 4 applies a multimodal large language model (Claude 3.5 Sonnet via Amazon Bedrock) to the top-ranked clip candidates from Stage 3. This is the most expensive computation in the pipeline and is therefore deliberately applied only to the top 20% of candidates by composite score.

The LLM acts as a "virtual senior marketer" who reviews key frames from each clip alongside a context summary (transcript excerpt, detected signals) and evaluates: Is this a good eBay Live ad clip? The LLM produces a structured JSON response with a numeric score, reasoning, and a suggested ad headline.

The LLM score is then merged with the Stage 3 composite score to produce the `final_score` used for ranking in the Review UI.

---

## Why LLM Scoring?

The Stage 2/3 signal-based scoring is fast but operates on individual signals in isolation. The LLM can reason about:
- **Visual context**: Does the product look appealing? Is the framing good?
- **Narrative coherence**: Does the clip tell a complete story (opening hook, product feature, price)?
- **Emotional read**: Does the host's body language and facial expression match the excitement detected in audio?
- **Ad suitability**: Would a viewer watching this clip understand what's being sold and why they should buy?

These cross-modal, holistic judgments are beyond what rule-based scoring can capture. The cost trade-off is justified because LLM scoring is only applied to ~3–5 candidates per video (top 20% of typically 14 candidates).

---

## Inputs

| Input | Source | Description |
|---|---|---|
| `clip_candidates.json` | Stage 3 | All scored candidates |
| Keyframes | S3 `processing/{stream_id}/keyframes/` | 3 frames per candidate |
| `transcript.json` | Stage 1 | For transcript excerpt per window |
| `metadata.json` | Ingestion | Stream title, category, seller name |

---

## Outputs

```
s3://ebay-live-processing/{stream_id}/llm_scores.json
```

---

## Candidate Filter

Only candidates in the top 20% by composite score are submitted for LLM scoring. The absolute minimum is 3 candidates per video; the maximum is 8 (to cap costs).

```python
def select_candidates_for_llm(candidates: list[dict]) -> list[dict]:
    """
    Select top 20% by composite_score, clamped to [3, 8].
    """
    sorted_cands = sorted(candidates, key=lambda c: c["composite_score"], reverse=True)
    n = len(sorted_cands)
    top_20_pct = max(3, min(8, int(n * 0.20)))
    return sorted_cands[:top_20_pct]
```

---

## Keyframe Selection per Candidate

Three frames are selected to give the LLM a visual timeline of the clip:

```python
def select_keyframes(candidate: dict, stream_id: str) -> list[str]:
    """
    Select 3 keyframes:
    - Start frame: 2 seconds after clip start (avoids hard-cut artifact)
    - Middle frame: center of clip
    - End frame: 2 seconds before clip end (avoid trailing silence)
    
    Returns list of S3 keys for the 3 keyframes.
    """
    start = candidate["start_seconds"]
    end   = candidate["end_seconds"]

    t1 = start + 2
    t2 = (start + end) // 2
    t3 = end - 2

    def nearest_keyframe(t: int) -> str:
        # Keyframes are every 5 seconds; round to nearest
        kf_second = round(t / 5) * 5
        return f"{stream_id}/keyframes/keyframe_{kf_second:06d}.jpg"

    return [nearest_keyframe(t1), nearest_keyframe(t2), nearest_keyframe(t3)]
```

---

## Bedrock API Configuration

```python
import boto3
import json
import base64

bedrock = boto3.client(
    service_name="bedrock-runtime",
    region_name="us-east-1"
)

MODEL_ID = "anthropic.claude-3-5-sonnet-20241022-v2:0"

def call_bedrock_vision(
    frames_base64: list[str],
    system_prompt: str,
    user_prompt: str,
    max_tokens: int = 512
) -> dict:
    """
    Call Claude 3.5 Sonnet via Bedrock with 3 image frames + text prompt.
    Returns parsed JSON response.
    """
    content = []

    for i, frame_b64 in enumerate(frames_base64):
        content.append({
            "type": "image",
            "source": {
                "type": "base64",
                "media_type": "image/jpeg",
                "data": frame_b64
            }
        })
        content.append({
            "type": "text",
            "text": f"[Frame {i+1}: {'Start' if i==0 else 'Middle' if i==1 else 'End'} of clip]"
        })

    content.append({"type": "text", "text": user_prompt})

    response = bedrock.invoke_model(
        modelId=MODEL_ID,
        body=json.dumps({
            "anthropic_version": "bedrock-2023-05-31",
            "max_tokens": max_tokens,
            "system": system_prompt,
            "messages": [{"role": "user", "content": content}]
        }),
        contentType="application/json",
        accept="application/json"
    )

    body = json.loads(response["body"].read())
    text_response = body["content"][0]["text"]

    # Parse the JSON block from the response
    return parse_llm_response(text_response)
```

---

## System Prompt

```
You are a world-class e-commerce marketing expert specializing in eBay Live shopping ads.
Your job is to evaluate short video clips extracted from eBay Live stream recordings
and determine their potential as marketing ad creatives.

You will be shown 3 frames from a clip (start, middle, end) along with:
- The transcript excerpt spoken during the clip
- Detected commerce signals (price drops, scarcity cues, host excitement)
- Stream context (product category, seller name, stream title)

You must respond with a valid JSON object only. No prose before or after the JSON.

Evaluation criteria:
1. VISUAL QUALITY: Is the product clearly visible? Is the framing good? Is lighting adequate?
2. HOST PERFORMANCE: Does the host appear excited, engaged, and authentic?
3. NARRATIVE COMPLETENESS: Does the clip have a clear story? (product → value → reason to buy)
4. PURCHASE MOTIVATION: How strongly does this clip motivate a viewer to purchase?
5. AD SUITABILITY: Would this clip work as a standalone 15–60s ad without additional context?

Score each dimension 1–10, then provide an overall ad_score 1–10.
An overall score of 8+ means the clip should be used as an ad immediately.
A score of 6–7 means the clip is usable with minor editing.
Below 6 means the clip should not be used as an ad.
```

---

## User Prompt Template

```python
def build_user_prompt(
    candidate: dict,
    transcript_excerpt: str,
    signal_breakdown: list[dict],
    stream_metadata: dict
) -> str:

    signals_text = "\n".join([
        f"- [{e['event_type']}] at {e['timestamp_seconds']:.1f}s: \"{e['label']}\" (confidence: {e['confidence']:.2f})"
        for e in signal_breakdown[:5]
    ])

    return f"""
STREAM CONTEXT:
- Stream Title: {stream_metadata['stream_title']}
- Category: {stream_metadata['category_name']}
- Seller: {stream_metadata['seller_name']}
- Stream Duration: {stream_metadata['stream_duration_seconds'] // 60} minutes

CLIP DETAILS:
- Duration: {candidate['duration_seconds']} seconds
- Clip starts at: {candidate['start_seconds'] // 60}m {candidate['start_seconds'] % 60}s into the stream
- Automated Commerce Signals Detected:
{signals_text}

TRANSCRIPT EXCERPT (what was said during this clip):
"{transcript_excerpt}"

Please evaluate this clip as a potential eBay Live marketing ad and respond with this exact JSON:
{{
  "visual_quality_score": <1-10>,
  "host_performance_score": <1-10>,
  "narrative_completeness_score": <1-10>,
  "purchase_motivation_score": <1-10>,
  "ad_suitability_score": <1-10>,
  "ad_score": <1-10>,
  "reasoning": "<2-3 sentence explanation of the overall score>",
  "strengths": ["<strength 1>", "<strength 2>"],
  "weaknesses": ["<weakness 1>"],
  "suggested_headline": "<a scroll-stopping ad headline for this clip, max 8 words>",
  "suggested_cta": "<call to action text, max 5 words>"
}}
"""
```

---

## Response Parsing

```python
import re

def parse_llm_response(text: str) -> dict:
    """
    Extract JSON from Claude's response.
    Claude sometimes wraps JSON in ```json ... ``` markdown blocks.
    """
    # Strip markdown code block if present
    json_match = re.search(r'```(?:json)?\s*(\{.*?\})\s*```', text, re.DOTALL)
    if json_match:
        json_str = json_match.group(1)
    else:
        # Try to find raw JSON object
        json_match = re.search(r'\{.*\}', text, re.DOTALL)
        if json_match:
            json_str = json_match.group(0)
        else:
            raise ValueError(f"No JSON found in LLM response: {text[:200]}")

    parsed = json.loads(json_str)

    # Validate required fields
    required = ["ad_score", "reasoning", "suggested_headline", "suggested_cta"]
    for field in required:
        if field not in parsed:
            raise ValueError(f"Missing required field: {field}")

    # Clamp scores to valid range
    for score_field in ["visual_quality_score", "host_performance_score",
                        "narrative_completeness_score", "purchase_motivation_score",
                        "ad_suitability_score", "ad_score"]:
        if score_field in parsed:
            parsed[score_field] = max(1, min(10, float(parsed[score_field])))

    return parsed
```

---

## Final Score Merge

The LLM score and Stage 3 composite score are merged to produce the `final_score`:

```python
def compute_final_score(composite_score: float, llm_ad_score: float) -> float:
    """
    Weighted merge of automated composite score and LLM ad score.
    LLM score normalized from [1, 10] to [0.0, 1.0].

    Weight distribution:
    - 40% composite score (fast, multi-signal automated scoring)
    - 60% LLM score (holistic, commerce-optimized human-like evaluation)
    """
    llm_normalized = (llm_ad_score - 1) / 9.0  # [1,10] → [0,1]
    final = 0.40 * composite_score + 0.60 * llm_normalized
    return round(min(1.0, final), 4)
```

For candidates NOT submitted to LLM scoring (bottom 80%), `final_score = composite_score` directly.

---

## Output Format

```json
{
  "stream_id": "stream_xyz789",
  "job_id": "job_20260416_abc123",
  "candidates_scored": 3,
  "total_candidates": 14,
  "scores": [
    {
      "candidate_id": "cand_20260416_001",
      "llm_scored": true,
      "composite_score": 0.91,
      "llm_ad_score": 9.0,
      "llm_response": {
        "visual_quality_score": 8.0,
        "host_performance_score": 9.5,
        "narrative_completeness_score": 9.0,
        "purchase_motivation_score": 9.5,
        "ad_suitability_score": 9.0,
        "ad_score": 9.0,
        "reasoning": "This clip captures a perfect commerce moment: the host announces a significant price drop with genuine excitement while the product is prominently displayed. The scarcity signal ('only 3 left') creates urgency. Clip has a clear narrative arc and works standalone.",
        "strengths": [
          "Clear product visibility throughout",
          "Authentic host excitement",
          "Strong scarcity + price signal combination"
        ],
        "weaknesses": [
          "Audio slightly muffled in first 3 seconds"
        ],
        "suggested_headline": "Price Just Dropped — 3 Left!",
        "suggested_cta": "Grab Yours Now"
      },
      "final_score": 0.9044
    },
    {
      "candidate_id": "cand_20260416_003",
      "llm_scored": false,
      "composite_score": 0.68,
      "llm_ad_score": null,
      "llm_response": null,
      "final_score": 0.68
    }
  ]
}
```

---

## Cost Budget

| Component | Per Video (2hr stream) |
|---|---|
| Candidates submitted | ~3 (top 20% of 14 avg) |
| Input tokens per call | ~800 (system + user prompt + transcript) |
| Image tokens per call | ~2,000 (3 images × ~667 tokens each) |
| Output tokens per call | ~200 |
| Total tokens per call | ~3,000 |
| Cost per 1M input tokens (Claude 3.5 Sonnet) | $3.00 |
| Cost per 1M output tokens | $15.00 |
| **Cost per call** | ~$0.009 + $0.003 = **~$0.012** |
| **Cost per video (3 calls)** | **~$0.036** |
| **Cost at 1,000 videos/day** | **~$36/day = ~$1,080/month** |

This is well within budget. Even at 8 LLM calls per video (maximum): $0.096/video × 1,000 = **$96/day**.

---

## Error Handling & Fallback

```python
def score_candidates_with_llm(candidates: list[dict], ...) -> list[dict]:
    results = []
    for candidate in candidates:
        try:
            llm_response = call_bedrock_with_retry(candidate, max_retries=2)
            candidate["llm_scored"] = True
            candidate["llm_ad_score"] = llm_response["ad_score"]
            candidate["llm_response"] = llm_response
        except BedrockThrottlingError:
            logger.warning(f"Bedrock throttled for candidate {candidate['candidate_id']} — skipping LLM")
            candidate["llm_scored"] = False
            candidate["llm_ad_score"] = None
            candidate["llm_response"] = None
        except (json.JSONDecodeError, ValueError) as e:
            logger.error(f"LLM response parse error for {candidate['candidate_id']}: {e}")
            candidate["llm_scored"] = False
            candidate["llm_ad_score"] = None

        candidate["final_score"] = compute_final_score(
            composite_score=candidate["composite_score"],
            llm_ad_score=candidate.get("llm_ad_score")
        )
        results.append(candidate)

    return results
```

**On Stage 4 failure:** As noted in `02-pipeline-orchestration.md`, Stage 4 failure is non-fatal. The pipeline proceeds to Stage 5 with candidates ranked by composite score only. A background job can re-run LLM scoring independently.

---

## Bedrock Concurrency & Rate Limits

- Amazon Bedrock Claude 3.5 Sonnet default: 50 requests/minute (RPM)
- At 1,000 videos/day × 3 calls = 3,000 calls/day = ~2 calls/minute average
- Burst (all jobs complete at same time): could spike to 50+ calls/minute
- **Mitigation**: Use Bedrock concurrency quota increase request (request 200 RPM) + exponential backoff in worker
- **Alternative for burst**: Queue LLM scoring calls through a dedicated SQS queue with a Lambda consumer rate-limited to 40 calls/minute

---

## Prompt Versioning

Every LLM call records the prompt version used:

```python
SYSTEM_PROMPT_VERSION = "v1.2.0"
USER_PROMPT_VERSION   = "v1.1.0"
```

These are stored in `llm_scores.json` and in the `clip_scores` DB table. When the prompt is updated (via feedback loop experiments), we can identify which clips were scored with which prompt version and re-score if needed.

---

## Container Spec

| Parameter | Value |
|---|---|
| Image | `ebay-live/llm-scorer:latest` |
| Base | `python:3.11-slim` + boto3 |
| CPU | 2 vCPU |
| Memory | 4 GB |
| GPU | Not required (API-based) |
| EKS node type | `m6i.large` |
| Timeout | 600 seconds |
