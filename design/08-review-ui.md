# Design: 08 — Human Review UI

## Overview

The Review UI is the internal web application used by the eBay marketing team to review, approve, reject, and optionally trim extracted clips before they are used in ad campaigns. It is the human layer on top of the automated pipeline.

The UI must balance two goals:
1. **Speed**: Reviewers can process 1,000+ clips/day with minimal friction
2. **Quality**: Reviewers have enough context to make confident decisions

---

## Technology Stack

| Layer | Technology |
|---|---|
| Frontend | React 18 + TypeScript + Vite |
| UI Components | shadcn/ui + Tailwind CSS |
| State Management | Zustand |
| Video Player | Video.js |
| Backend | FastAPI (Python 3.11) |
| Database | PostgreSQL (via SQLAlchemy async) |
| Authentication | AWS Cognito (OIDC) |
| Deployment | Frontend: S3 + CloudFront; Backend: EKS pod |

---

## User Roles

| Role | Permissions |
|---|---|
| `reviewer` | View clips, approve/reject, submit feedback |
| `editor` | All reviewer permissions + trim clips, edit metadata |
| `admin` | All permissions + manage users, override auto-approvals, view analytics |

---

## UI Pages & Components

### Page 1: Review Queue (`/queue`)

The primary daily-use page. Shows all clips in `PENDING_REVIEW` status, sorted by final score descending.

```
┌────────────────────────────────────────────────────────────────────┐
│  eBay Live Clip Review                          [Admin] [Log out]  │
│  ─────────────────────────────────────────────────────────────────│
│  📦 Pending Review: 247 clips  |  ✅ Approved today: 89           │
│  ─────────────────────────────────────────────────────────────────│
│  Filter: [All Categories ▼] [All Sellers ▼] [Score ≥ ___] [Search]│
│  Sort:   [Score ↓] [Newest ↓] [Duration ▼]                        │
│  ─────────────────────────────────────────────────────────────────│
│                                                                    │
│  ┌──────────────────────────────────────────────────────────────┐ │
│  │  [THUMBNAIL]  Score: 9.04  ★★★★★                            │ │
│  │  stream_xyz789 | seller: TechDeals | 0:31 | iPhone 15 Pro    │ │
│  │  Signals: PRICE DROP • SCARCITY • HOST EXCITED • CHAT SPIKE  │ │
│  │  "Price Just Dropped — 3 Left!"                              │ │
│  │                             [▶ Preview] [✅ Approve] [❌ Reject] │ │
│  └──────────────────────────────────────────────────────────────┘ │
│                                                                    │
│  ┌──────────────────────────────────────────────────────────────┐ │
│  │  [THUMBNAIL]  Score: 8.71  ★★★★½                            │ │
│  │  ...                                                          │ │
│  └──────────────────────────────────────────────────────────────┘ │
│                                                                    │
│  ─── Auto-Approved (score ≥ 9.5): 12 clips today ────────────────│
└────────────────────────────────────────────────────────────────────┘
```

### Clip Card Component

Each clip in the queue is rendered as a card:

```tsx
interface ClipCardProps {
  clip: Clip;
  onApprove: (clipId: string) => void;
  onReject: (clipId: string, reason: string) => void;
  onOpenDetail: (clipId: string) => void;
}

const ClipCard: React.FC<ClipCardProps> = ({ clip, onApprove, onReject, onOpenDetail }) => {
  return (
    <div className="clip-card border rounded-lg p-4 flex gap-4 hover:shadow-md">
      {/* Thumbnail with hover-to-play preview */}
      <div className="thumbnail-container relative w-40 h-24 flex-shrink-0">
        <img src={clip.thumbnailUrl} alt="Clip thumbnail" className="w-full h-full object-cover rounded" />
        <div className="play-overlay absolute inset-0 flex items-center justify-center opacity-0 hover:opacity-100 bg-black/40 rounded">
          <PlayIcon className="text-white w-8 h-8" />
        </div>
      </div>

      {/* Clip Info */}
      <div className="flex-1">
        <div className="flex items-center gap-2 mb-1">
          <ScoreBadge score={clip.finalScore} />
          <span className="text-sm text-gray-500">{clip.sellerName}</span>
          <span className="text-sm text-gray-500">•</span>
          <span className="text-sm text-gray-500">{formatDuration(clip.durationSeconds)}</span>
        </div>

        {/* Signal Tags */}
        <div className="flex flex-wrap gap-1 mb-2">
          {clip.topSignals.map(sig => (
            <SignalTag key={sig.event_type} signal={sig} />
          ))}
        </div>

        {/* LLM Suggested Headline */}
        {clip.suggestedHeadline && (
          <p className="text-sm font-medium text-blue-700">"{clip.suggestedHeadline}"</p>
        )}
      </div>

      {/* Actions */}
      <div className="flex flex-col gap-2 justify-center">
        <button onClick={() => onOpenDetail(clip.clipId)} className="btn-secondary">
          ▶ Preview
        </button>
        <button onClick={() => onApprove(clip.clipId)} className="btn-success">
          ✅ Approve
        </button>
        <button onClick={() => onReject(clip.clipId, "")} className="btn-danger">
          ❌ Reject
        </button>
      </div>
    </div>
  );
};
```

---

### Page 2: Clip Detail View (`/clips/:clipId`)

Full-screen review view for a single clip. Opened when a reviewer clicks "Preview".

```
┌────────────────────────────────────────────────────────────────────────────┐
│  ← Back to Queue             Clip: cand_20260416_001         [✅] [❌] [✂]  │
│  ─────────────────────────────────────────────────────────────────────────│
│                                                                            │
│  ┌───────────────────────────────────┐  ┌──────────────────────────────┐  │
│  │                                   │  │  SCORE BREAKDOWN             │  │
│  │    VIDEO PLAYER (16:9)            │  │  ─────────────────────────── │  │
│  │    [clips.ebaylive.com/preview]   │  │  Final Score:      9.04 ★★★★★│  │
│  │                                   │  │  Composite Score:  0.91      │  │
│  │  ████████████████░░  0:18 / 0:31  │  │  LLM Ad Score:     9.0 / 10  │  │
│  │  [Format: 16:9 ▼] [Speed: 1x ▼]  │  │                              │  │
│  │                                   │  │  SIGNALS FIRED:              │  │
│  │  SIGNAL TIMELINE (below player)   │  │  ██ PRICE DROP     1.00      │  │
│  │  [KEYWORD ████░░░░░░░████░░░░░░]  │  │  ██ SCARCITY       1.00      │  │
│  │  [CHAT    ░░░░░░░████████████░░]  │  │  ██ CHAT SPIKE     0.94      │  │
│  │  [EMOTION ░░░░████████████░░░░]   │  │  ██ HOST EXCITEMENT 0.88     │  │
│  │  [PRODUCT ████████████████████]   │  │  ██ PRODUCT VISIBLE 0.88     │  │
│  └───────────────────────────────────┘  │                              │  │
│                                         │  LLM REASONING:              │  │
│  TRANSCRIPT (in-clip):                  │  "This clip captures a       │  │
│  "...the price just DROPPED to one      │   perfect commerce moment..." │  │
│  ninety nine! We only have 3 left!      │                              │  │
│  This is the deal of the year..."       │  SUGGESTED HEADLINE:         │  │
│                                         │  "Price Just Dropped — 3 Left"│  │
│  FORMAT PREVIEWS:                       │  SUGGESTED CTA:              │  │
│  [16:9 ▶] [9:16 ▶] [1:1 ▶]            │  "Grab Yours Now"            │  │
│                                         │                              │  │
│  CATALOG MATCH:                         │  QUALITY GATES:              │  │
│  iPhone 15 Pro - $199 - seller_abc123   │  ✅ Duration: 31s            │  │
│  [View eBay Listing ↗]                  │  ✅ Product: 87%             │  │
│                                         │  ✅ Face: 94%                │  │
│  ─────────────────────────────────────  │  ✅ Audio: OK               │  │
│  TRIM CLIP: [00:02] ────── [00:29]      │  ✅ Speech: 127 words        │  │
│  (drag handles to trim start/end)       └──────────────────────────────┘  │
│                                                                            │
│  REJECT REASON (if rejecting):                                            │
│  ○ Poor video quality  ○ Product not featured  ○ Audio issues             │
│  ○ Not brand-safe      ○ Wrong product shown    ● [Type reason...]        │
│                                                                            │
│  FEEDBACK NOTE: ___________________________________________________       │
│                                         [Save & Next →]                   │
└────────────────────────────────────────────────────────────────────────────┘
```

### Signal Timeline Component

```tsx
interface SignalTimelineProps {
  clips: SignalTimeline[];   // Array of scorer timelines
  currentTime: number;       // Player current position in seconds
  duration: number;
  onSeek: (time: number) => void;
}

const SignalTimeline: React.FC<SignalTimelineProps> = ({ clips, currentTime, duration, onSeek }) => {
  const SCORERS = [
    { key: "keyword_spotter",  label: "KEYWORD",  color: "#ef4444" },
    { key: "chat_velocity",    label: "CHAT",     color: "#f97316" },
    { key: "rekognition",      label: "EMOTION",  color: "#eab308" },
    { key: "yolov8",           label: "PRODUCT",  color: "#22c55e" },
    { key: "prosody",          label: "PROSODY",  color: "#3b82f6" },
  ];

  return (
    <div className="signal-timeline" onClick={(e) => handleTimelineClick(e, duration, onSeek)}>
      {SCORERS.map(scorer => (
        <TimelineRow
          key={scorer.key}
          label={scorer.label}
          color={scorer.color}
          data={clips.find(c => c.scorer === scorer.key)?.timeline ?? []}
          currentTime={currentTime}
          duration={duration}
        />
      ))}
      <TimelinePlayhead currentTime={currentTime} duration={duration} />
    </div>
  );
};
```

---

### Page 3: Analytics Dashboard (`/analytics`)

For admins and team leads to track platform performance.

```
┌──────────────────────────────────────────────────────────────────┐
│  ANALYTICS                              [Last 7 days ▼] [Export] │
│  ─────────────────────────────────────────────────────────────── │
│  ┌──────────┐ ┌──────────┐ ┌──────────┐ ┌──────────────────────┐│
│  │ 7,241    │ │ 4,312    │ │ 89.4%    │ │  Avg Processing Time ││
│  │ Clips    │ │ Approved │ │ Approval │ │  27.3 min            ││
│  │ Processed│ │          │ │ Rate     │ │                      ││
│  └──────────┘ └──────────┘ └──────────┘ └──────────────────────┘│
│                                                                  │
│  Score Distribution          Top Sellers by Clip Volume         │
│  [Histogram chart]           [Bar chart: seller → clip count]   │
│                                                                  │
│  Signal Co-occurrence Heatmap                                   │
│  [Which signals fire together most → guides weight tuning]      │
│                                                                  │
│  Auto-Approval Rate over Time                                   │
│  [Line chart: pct auto-approved per day]                        │
└──────────────────────────────────────────────────────────────────┘
```

---

## Batch Approval Logic

Clips with `final_score >= 9.5` are **auto-approved** — they skip the review queue and go directly to `APPROVED` status. This is the "reviewer trust threshold."

```python
AUTO_APPROVE_THRESHOLD = 9.5   # final_score * 10 (LLM score out of 10)

def auto_approve_high_confidence_clips(clip_id: str, final_score: float) -> bool:
    """
    Called at the end of Stage 5 before writing to DB.
    Returns True if auto-approved.
    """
    if final_score * 10 >= AUTO_APPROVE_THRESHOLD:
        status = "APPROVED"
        auto_approved = True
    else:
        status = "PENDING_REVIEW"
        auto_approved = False

    db.execute(
        "UPDATE clips SET status=:s, auto_approved=:aa WHERE clip_id=:cid",
        {"s": status, "aa": auto_approved, "cid": clip_id}
    )
    return auto_approved
```

Admins can adjust the threshold in the UI (Settings page). Reducing it to 9.0 increases auto-approval rate but accepts more marginal clips.

---

## FastAPI Backend

### Service Structure

```
review-api/
├── main.py                  # FastAPI app, middleware, CORS
├── routers/
│   ├── clips.py             # GET /clips, GET /clips/{id}, PATCH /clips/{id}
│   ├── reviews.py           # POST /reviews, GET /reviews
│   ├── analytics.py         # GET /analytics/*
│   └── health.py            # GET /health
├── models/
│   ├── clip.py              # Pydantic models for clips
│   └── review.py            # Pydantic models for reviews
├── db/
│   ├── session.py           # Async SQLAlchemy session
│   └── queries.py           # Query functions
└── auth.py                  # AWS Cognito JWT validation
```

### Key Endpoints (summary — see api-contracts.md for full spec)

```python
from fastapi import FastAPI, Depends, HTTPException
from typing import Optional

app = FastAPI(title="eBay Live Review API", version="1.0.0")

@app.get("/api/v1/clips")
async def list_clips(
    status: Optional[str] = "PENDING_REVIEW",
    category_id: Optional[str] = None,
    seller_id: Optional[str] = None,
    min_score: Optional[float] = None,
    limit: int = 50,
    offset: int = 0,
    user=Depends(get_current_user)
):
    """List clips with filters. Returns paginated list of ClipSummary objects."""
    ...

@app.get("/api/v1/clips/{clip_id}")
async def get_clip(clip_id: str, user=Depends(get_current_user)):
    """Get full clip detail including signal timelines and LLM response."""
    ...

@app.patch("/api/v1/clips/{clip_id}/status")
async def update_clip_status(
    clip_id: str,
    body: ClipStatusUpdate,
    user=Depends(get_current_user)
):
    """
    Approve, reject, or request re-processing.
    Records action in human_reviews table.
    """
    ...

@app.post("/api/v1/clips/{clip_id}/trim")
async def trim_clip(
    clip_id: str,
    body: TrimRequest,
    user=Depends(get_current_user)
):
    """
    Submit trim coordinates (new start/end seconds).
    Triggers a background re-extraction job.
    """
    ...

@app.post("/api/v1/reviews/{clip_id}/feedback")
async def submit_feedback(
    clip_id: str,
    body: FeedbackSubmission,
    user=Depends(get_current_user)
):
    """
    Submit detailed quality feedback used by the feedback loop for retraining.
    """
    ...
```

### Authentication (AWS Cognito)

```python
from jose import jwt
import httpx

COGNITO_REGION = "us-east-1"
COGNITO_USER_POOL_ID = os.environ["COGNITO_USER_POOL_ID"]
COGNITO_CLIENT_ID = os.environ["COGNITO_CLIENT_ID"]

async def get_current_user(authorization: str = Header(...)) -> dict:
    token = authorization.removeprefix("Bearer ")
    try:
        # Fetch Cognito public keys (cached)
        jwks = await get_cognito_jwks()
        payload = jwt.decode(token, jwks, algorithms=["RS256"], audience=COGNITO_CLIENT_ID)
        return payload
    except Exception:
        raise HTTPException(status_code=401, detail="Invalid or expired token")
```

---

## Clip Trim Workflow

When a reviewer adjusts clip boundaries using the trim handles:

```
Reviewer drags trim handles → onTrimChange callback
→ TrimRequest submitted to POST /clips/{id}/trim
→ Backend validates: new duration must be >= 10s
→ Backend enqueues a TrimJob to SQS: trim-jobs-queue
→ Background worker:
    - Downloads source video
    - Re-runs FFmpeg clip extraction with new start/end
    - Re-submits to MediaConvert for new transcode
    - Updates S3 keys in DB
    - Updates clip duration, status = PENDING_REVIEW
→ Review UI receives WebSocket notification: clip updated
```

---

## Reject Reason Taxonomy

```python
REJECT_REASONS = [
    "POOR_VIDEO_QUALITY",     # Blurry, dark, shaky
    "POOR_AUDIO_QUALITY",     # Muffled, echo, background noise
    "PRODUCT_NOT_FEATURED",   # Product not clearly visible
    "WRONG_PRODUCT",          # Different product shown than expected
    "NOT_BRAND_SAFE",         # Competitor mention, inappropriate content
    "HOST_PERFORMANCE",       # Host is off-camera, disengaged
    "NO_COMMERCIAL_SIGNAL",   # Good video but nothing motivates purchase
    "DUPLICATE",              # Same moment as another approved clip
    "TOO_LONG",               # Should be trimmed but reviewer chose to reject
    "OTHER",                  # Custom reason (free text)
]
```

All rejections record the reason in `human_reviews.reject_reason` for analysis.

---

## Real-time Notifications (WebSocket)

The Review UI maintains a WebSocket connection to receive real-time updates:

- New clips added to the queue (`CLIP_ADDED` event)
- Clip status changed by another reviewer (`CLIP_STATUS_CHANGED` event)
- Batch processing complete (`BATCH_COMPLETE` event)
- Trim job finished (`TRIM_COMPLETE` event)

```typescript
// Frontend WebSocket connection
const ws = useWebSocket(`wss://api.ebaylive-review.com/ws?token=${authToken}`, {
  onMessage: (event) => {
    const msg = JSON.parse(event.data);
    if (msg.type === "CLIP_ADDED") {
      dispatch(addClipToQueue(msg.clip));
    }
    if (msg.type === "CLIP_STATUS_CHANGED") {
      dispatch(updateClipStatus(msg.clip_id, msg.new_status));
    }
  }
});
```

---

## Keyboard Shortcuts

For power-user reviewer efficiency:

| Shortcut | Action |
|---|---|
| `A` | Approve current clip |
| `R` | Reject current clip |
| `Space` | Play/pause video |
| `→` | Next clip |
| `←` | Previous clip |
| `1–5` | Rate clip 1–5 stars (feedback) |
| `T` | Enter trim mode |
| `Esc` | Cancel current action / close modal |

---

## Performance Requirements

| Metric | Target |
|---|---|
| Queue page initial load | < 2 seconds |
| Clip detail page load | < 1.5 seconds |
| Video preview first-frame | < 1 second (CDN-backed preview MP4) |
| Approve/Reject action response | < 500ms (optimistic UI update) |
| Signal timeline render | < 100ms (canvas-based, not DOM) |
| Simultaneous reviewers | Up to 20 with no degradation |
