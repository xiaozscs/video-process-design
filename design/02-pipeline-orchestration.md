# Design: 02 — Pipeline Orchestration

## Overview

The pipeline orchestration layer manages the end-to-end execution of each video processing job using **AWS Step Functions**. It coordinates the 5 processing stages, handles failures with retry and dead-letter logic, provides execution visibility, and ensures that intermediate results are consistently persisted so any failed stage can be re-run without reprocessing earlier stages.

---

## Design Principles

1. **Stages are independent** — each stage reads from S3, writes to S3, and signals completion to Step Functions. No direct inter-stage RPC.
2. **Intra-stage parallelism** — within Stage 1 and Stage 2, all sub-workers run in parallel via Step Functions `Parallel` state.
3. **Fail fast with retries** — every task has 3 retry attempts with exponential backoff. After all retries fail, the job goes to a dead-letter handler, not abandoned silently.
4. **Idempotent stages** — re-running any stage with the same `job_id` produces the same output (S3 keys are deterministic from `stream_id`).
5. **Observable** — every state transition emits a CloudWatch event; all executions are inspectable in the Step Functions console and in the `videos` DB table.

---

## State Machine Overview

```
[Start]
   │
   ▼
[ValidateJobInput]         ← Validate required fields in input JSON
   │
   ▼
[UpdateStatus: PROCESSING] ← Write to videos table via Lambda
   │
   ▼
[Stage1_ParallelAnalysis]  ← Parallel: 4 sub-workers run concurrently
   │
   ▼
[UpdateStatus: STAGE1_COMPLETE]
   │
   ▼
[Stage2_ParallelScoring]   ← Parallel: 7 signal scorers run concurrently
   │
   ▼
[UpdateStatus: STAGE2_COMPLETE]
   │
   ▼
[Stage3_CandidateGeneration] ← Sequential: merge, score, quality gate
   │
   ▼
[CheckCandidatesExist]     ← Choice: if 0 candidates → NoClipsFound path
   │
   ├─── [0 candidates] ──→ [UpdateStatus: NO_CLIPS_FOUND] → [NotifyNoClips] → [End]
   │
   ▼
[UpdateStatus: STAGE3_COMPLETE]
   │
   ▼
[Stage4_LLMScoring]        ← Sequential: LLM scores top candidates
   │
   ▼
[UpdateStatus: STAGE4_COMPLETE]
   │
   ▼
[Stage5_OutputDelivery]    ← Sequential: export, transcode, deliver
   │
   ▼
[UpdateStatus: COMPLETED]
   │
   ▼
[NotifyComplete]           ← Webhook + CloudWatch event
   │
   ▼
[End]

On any stage failure (after retries):
   └──→ [UpdateStatus: FAILED] → [SendToDLQ] → [NotifyFailure] → [End]
```

---

## Full State Machine Definition (Amazon States Language)

```json
{
  "Comment": "eBay Live Clip Extraction Pipeline",
  "StartAt": "ValidateJobInput",
  "States": {

    "ValidateJobInput": {
      "Type": "Task",
      "Resource": "arn:aws:lambda:us-east-1:{account}:function:validate-job-input",
      "Parameters": {
        "job_id.$": "$.job_id",
        "stream_id.$": "$.stream_id",
        "s3_raw_key.$": "$.s3_raw_key"
      },
      "ResultPath": "$.validation",
      "Retry": [{
        "ErrorEquals": ["Lambda.ServiceException", "Lambda.TooManyRequestsException"],
        "IntervalSeconds": 2,
        "MaxAttempts": 3,
        "BackoffRate": 2.0
      }],
      "Catch": [{
        "ErrorEquals": ["States.ALL"],
        "Next": "HandleFailure",
        "ResultPath": "$.error"
      }],
      "Next": "UpdateStatus_Processing"
    },

    "UpdateStatus_Processing": {
      "Type": "Task",
      "Resource": "arn:aws:lambda:us-east-1:{account}:function:update-video-status",
      "Parameters": {
        "job_id.$": "$.job_id",
        "status": "PROCESSING",
        "started_at.$": "$$.Execution.StartTime"
      },
      "ResultPath": null,
      "Next": "Stage1_ParallelAnalysis"
    },

    "Stage1_ParallelAnalysis": {
      "Type": "Parallel",
      "Branches": [
        {
          "StartAt": "FrameExtractor",
          "States": {
            "FrameExtractor": {
              "Type": "Task",
              "Resource": "arn:aws:states:::ecs:runTask.sync",
              "Parameters": {
                "Cluster": "ebay-live-gpu-cluster",
                "TaskDefinition": "frame-extractor",
                "Overrides": {
                  "ContainerOverrides": [{
                    "Name": "frame-extractor",
                    "Environment": [
                      {"Name": "JOB_ID", "Value.$": "$.job_id"},
                      {"Name": "STREAM_ID", "Value.$": "$.stream_id"},
                      {"Name": "S3_RAW_KEY", "Value.$": "$.s3_raw_key"}
                    ]
                  }]
                }
              },
              "Retry": [{
                "ErrorEquals": ["States.ALL"],
                "IntervalSeconds": 30,
                "MaxAttempts": 3,
                "BackoffRate": 2.0
              }],
              "End": true
            }
          }
        },
        {
          "StartAt": "ASRWorker",
          "States": {
            "ASRWorker": {
              "Type": "Task",
              "Resource": "arn:aws:states:::ecs:runTask.sync",
              "Parameters": {
                "Cluster": "ebay-live-gpu-cluster",
                "TaskDefinition": "asr-worker",
                "Overrides": {
                  "ContainerOverrides": [{
                    "Name": "asr-worker",
                    "Environment": [
                      {"Name": "JOB_ID", "Value.$": "$.job_id"},
                      {"Name": "STREAM_ID", "Value.$": "$.stream_id"},
                      {"Name": "S3_RAW_KEY", "Value.$": "$.s3_raw_key"},
                      {"Name": "DURATION_SECONDS", "Value.$": "$.stream_duration_seconds"}
                    ]
                  }]
                }
              },
              "Retry": [{
                "ErrorEquals": ["States.ALL"],
                "IntervalSeconds": 30,
                "MaxAttempts": 3,
                "BackoffRate": 2.0
              }],
              "End": true
            }
          }
        },
        {
          "StartAt": "SceneDetector",
          "States": {
            "SceneDetector": {
              "Type": "Task",
              "Resource": "arn:aws:states:::ecs:runTask.sync",
              "Parameters": {
                "Cluster": "ebay-live-cpu-cluster",
                "TaskDefinition": "scene-detector",
                "Overrides": {
                  "ContainerOverrides": [{
                    "Name": "scene-detector",
                    "Environment": [
                      {"Name": "JOB_ID", "Value.$": "$.job_id"},
                      {"Name": "STREAM_ID", "Value.$": "$.stream_id"},
                      {"Name": "S3_RAW_KEY", "Value.$": "$.s3_raw_key"}
                    ]
                  }]
                }
              },
              "Retry": [{
                "ErrorEquals": ["States.ALL"],
                "IntervalSeconds": 30,
                "MaxAttempts": 3,
                "BackoffRate": 2.0
              }],
              "End": true
            }
          }
        },
        {
          "StartAt": "AudioAnalyzer",
          "States": {
            "AudioAnalyzer": {
              "Type": "Task",
              "Resource": "arn:aws:states:::ecs:runTask.sync",
              "Parameters": {
                "Cluster": "ebay-live-cpu-cluster",
                "TaskDefinition": "audio-analyzer",
                "Overrides": {
                  "ContainerOverrides": [{
                    "Name": "audio-analyzer",
                    "Environment": [
                      {"Name": "JOB_ID", "Value.$": "$.job_id"},
                      {"Name": "STREAM_ID", "Value.$": "$.stream_id"},
                      {"Name": "S3_RAW_KEY", "Value.$": "$.s3_raw_key"}
                    ]
                  }]
                }
              },
              "Retry": [{
                "ErrorEquals": ["States.ALL"],
                "IntervalSeconds": 30,
                "MaxAttempts": 3,
                "BackoffRate": 2.0
              }],
              "End": true
            }
          }
        }
      ],
      "ResultPath": "$.stage1_results",
      "Catch": [{
        "ErrorEquals": ["States.ALL"],
        "Next": "HandleFailure",
        "ResultPath": "$.error"
      }],
      "Next": "UpdateStatus_Stage1Complete"
    },

    "UpdateStatus_Stage1Complete": {
      "Type": "Task",
      "Resource": "arn:aws:lambda:us-east-1:{account}:function:update-video-status",
      "Parameters": {
        "job_id.$": "$.job_id",
        "status": "STAGE1_COMPLETE"
      },
      "ResultPath": null,
      "Next": "Stage2_ParallelScoring"
    },

    "Stage2_ParallelScoring": {
      "Type": "Parallel",
      "Branches": [
        { "Comment": "keyword-spotter — see full definition omitted for brevity, same ECS task pattern" },
        { "Comment": "rekognition-scorer" },
        { "Comment": "yolov8-product-detector" },
        { "Comment": "textract-ocr" },
        { "Comment": "prosody-analyzer" },
        { "Comment": "audio-event-detector" },
        { "Comment": "chat-velocity-integrator" }
      ],
      "ResultPath": "$.stage2_results",
      "Catch": [{
        "ErrorEquals": ["States.ALL"],
        "Next": "HandleFailure",
        "ResultPath": "$.error"
      }],
      "Next": "UpdateStatus_Stage2Complete"
    },

    "UpdateStatus_Stage2Complete": {
      "Type": "Task",
      "Resource": "arn:aws:lambda:us-east-1:{account}:function:update-video-status",
      "Parameters": {
        "job_id.$": "$.job_id",
        "status": "STAGE2_COMPLETE"
      },
      "ResultPath": null,
      "Next": "Stage3_CandidateGeneration"
    },

    "Stage3_CandidateGeneration": {
      "Type": "Task",
      "Resource": "arn:aws:states:::ecs:runTask.sync",
      "Parameters": {
        "Cluster": "ebay-live-cpu-cluster",
        "TaskDefinition": "candidate-generator",
        "Overrides": {
          "ContainerOverrides": [{
            "Name": "candidate-generator",
            "Environment": [
              {"Name": "JOB_ID", "Value.$": "$.job_id"},
              {"Name": "STREAM_ID", "Value.$": "$.stream_id"},
              {"Name": "SELLER_ID", "Value.$": "$.seller_id"},
              {"Name": "DURATION_SECONDS", "Value.$": "$.stream_duration_seconds"}
            ]
          }]
        }
      },
      "ResultPath": "$.stage3_result",
      "Retry": [{
        "ErrorEquals": ["States.ALL"],
        "IntervalSeconds": 30,
        "MaxAttempts": 3,
        "BackoffRate": 2.0
      }],
      "Catch": [{
        "ErrorEquals": ["States.ALL"],
        "Next": "HandleFailure",
        "ResultPath": "$.error"
      }],
      "Next": "CheckCandidatesExist"
    },

    "CheckCandidatesExist": {
      "Type": "Choice",
      "Choices": [{
        "Variable": "$.stage3_result.candidate_count",
        "NumericGreaterThan": 0,
        "Next": "UpdateStatus_Stage3Complete"
      }],
      "Default": "UpdateStatus_NoClipsFound"
    },

    "UpdateStatus_NoClipsFound": {
      "Type": "Task",
      "Resource": "arn:aws:lambda:us-east-1:{account}:function:update-video-status",
      "Parameters": {
        "job_id.$": "$.job_id",
        "status": "NO_CLIPS_FOUND"
      },
      "ResultPath": null,
      "Next": "NotifyNoClips"
    },

    "NotifyNoClips": {
      "Type": "Task",
      "Resource": "arn:aws:states:::sns:publish",
      "Parameters": {
        "TopicArn": "arn:aws:sns:us-east-1:{account}:pipeline-notifications",
        "Message": {
          "event": "NO_CLIPS_FOUND",
          "job_id.$": "$.job_id",
          "stream_id.$": "$.stream_id"
        }
      },
      "End": true
    },

    "UpdateStatus_Stage3Complete": {
      "Type": "Task",
      "Resource": "arn:aws:lambda:us-east-1:{account}:function:update-video-status",
      "Parameters": {
        "job_id.$": "$.job_id",
        "status": "STAGE3_COMPLETE"
      },
      "ResultPath": null,
      "Next": "Stage4_LLMScoring"
    },

    "Stage4_LLMScoring": {
      "Type": "Task",
      "Resource": "arn:aws:states:::ecs:runTask.sync",
      "Parameters": {
        "Cluster": "ebay-live-cpu-cluster",
        "TaskDefinition": "llm-scorer",
        "Overrides": {
          "ContainerOverrides": [{
            "Name": "llm-scorer",
            "Environment": [
              {"Name": "JOB_ID", "Value.$": "$.job_id"},
              {"Name": "STREAM_ID", "Value.$": "$.stream_id"},
              {"Name": "CANDIDATE_COUNT.$", "Value.$": "$.stage3_result.candidate_count"}
            ]
          }]
        }
      },
      "TimeoutSeconds": 600,
      "ResultPath": "$.stage4_result",
      "Retry": [{
        "ErrorEquals": ["States.ALL"],
        "IntervalSeconds": 30,
        "MaxAttempts": 2,
        "BackoffRate": 2.0
      }],
      "Catch": [{
        "ErrorEquals": ["States.ALL"],
        "Next": "Stage5_OutputDelivery",
        "ResultPath": "$.stage4_error",
        "Comment": "LLM scoring failure is non-fatal — proceed without LLM scores"
      }],
      "Next": "UpdateStatus_Stage4Complete"
    },

    "UpdateStatus_Stage4Complete": {
      "Type": "Task",
      "Resource": "arn:aws:lambda:us-east-1:{account}:function:update-video-status",
      "Parameters": {
        "job_id.$": "$.job_id",
        "status": "STAGE4_COMPLETE"
      },
      "ResultPath": null,
      "Next": "Stage5_OutputDelivery"
    },

    "Stage5_OutputDelivery": {
      "Type": "Task",
      "Resource": "arn:aws:states:::ecs:runTask.sync",
      "Parameters": {
        "Cluster": "ebay-live-cpu-cluster",
        "TaskDefinition": "output-delivery",
        "Overrides": {
          "ContainerOverrides": [{
            "Name": "output-delivery",
            "Environment": [
              {"Name": "JOB_ID", "Value.$": "$.job_id"},
              {"Name": "STREAM_ID", "Value.$": "$.stream_id"},
              {"Name": "SELLER_ID", "Value.$": "$.seller_id"},
              {"Name": "CATEGORY_ID", "Value.$": "$.category_id"}
            ]
          }]
        }
      },
      "TimeoutSeconds": 1200,
      "ResultPath": "$.stage5_result",
      "Retry": [{
        "ErrorEquals": ["States.ALL"],
        "IntervalSeconds": 60,
        "MaxAttempts": 3,
        "BackoffRate": 2.0
      }],
      "Catch": [{
        "ErrorEquals": ["States.ALL"],
        "Next": "HandleFailure",
        "ResultPath": "$.error"
      }],
      "Next": "UpdateStatus_Completed"
    },

    "UpdateStatus_Completed": {
      "Type": "Task",
      "Resource": "arn:aws:lambda:us-east-1:{account}:function:update-video-status",
      "Parameters": {
        "job_id.$": "$.job_id",
        "status": "COMPLETED",
        "clips_extracted.$": "$.stage5_result.clips_extracted"
      },
      "ResultPath": null,
      "Next": "NotifyComplete"
    },

    "NotifyComplete": {
      "Type": "Task",
      "Resource": "arn:aws:states:::sns:publish",
      "Parameters": {
        "TopicArn": "arn:aws:sns:us-east-1:{account}:pipeline-notifications",
        "Message": {
          "event": "PROCESSING_COMPLETE",
          "job_id.$": "$.job_id",
          "stream_id.$": "$.stream_id",
          "clips_extracted.$": "$.stage5_result.clips_extracted"
        }
      },
      "End": true
    },

    "HandleFailure": {
      "Type": "Task",
      "Resource": "arn:aws:lambda:us-east-1:{account}:function:handle-pipeline-failure",
      "Parameters": {
        "job_id.$": "$.job_id",
        "stream_id.$": "$.stream_id",
        "error.$": "$.error"
      },
      "ResultPath": null,
      "Next": "NotifyFailure"
    },

    "NotifyFailure": {
      "Type": "Task",
      "Resource": "arn:aws:states:::sns:publish",
      "Parameters": {
        "TopicArn": "arn:aws:sns:us-east-1:{account}:pipeline-alerts",
        "Message": {
          "event": "PROCESSING_FAILED",
          "job_id.$": "$.job_id",
          "stream_id.$": "$.stream_id",
          "error.$": "$.error"
        }
      },
      "End": true
    }
  }
}
```

---

## Stage Timeout Configuration

| Stage | Timeout | Rationale |
|---|---|---|
| ValidateJobInput | 30s | Lambda call; near-instant |
| Stage1 FrameExtractor | 600s (10 min) | FFmpeg on 4-hour stream |
| Stage1 ASRWorker | 900s (15 min) | Whisper on 4-hour audio, GPU |
| Stage1 SceneDetector | 300s (5 min) | PySceneDetect |
| Stage1 AudioAnalyzer | 300s (5 min) | Librosa |
| Stage1 (Parallel total) | 960s (16 min) | Max of branches + overhead |
| Stage2 (each scorer) | 600s (10 min) | Rekognition async can be slow |
| Stage2 (Parallel total) | 660s (11 min) | Max branch + overhead |
| Stage3 CandidateGeneration | 120s (2 min) | CPU-bound computation |
| Stage4 LLMScoring | 600s (10 min) | Bedrock API calls |
| Stage5 OutputDelivery | 1200s (20 min) | MediaConvert can be slow |
| **Total maximum** | **~65 min** | Covers 4-hour streams with margin |

---

## Retry Policy

All ECS task states use:

```json
{
  "Retry": [{
    "ErrorEquals": [
      "ECS.EcsException",
      "States.TaskFailed",
      "States.Timeout",
      "Lambda.ServiceException",
      "Lambda.TooManyRequestsException"
    ],
    "IntervalSeconds": 30,
    "MaxAttempts": 3,
    "BackoffRate": 2.0,
    "MaxDelaySeconds": 300
  }]
}
```

Wait times: 30s → 60s → 120s. Maximum 3 retries. If all fail → `HandleFailure`.

**Exception: Stage 4 (LLM Scoring)**
LLM scoring failure is **non-fatal**. The `Catch` for Stage 4 sends execution to Stage 5 directly (not `HandleFailure`). Clips will be extracted without LLM scores; they can be LLM-scored in a separate background job.

---

## Dead Letter Handling

The `HandleFailure` Lambda:
1. Updates `videos` table: `status = FAILED`, `error_message = $.error`
2. Publishes the original job message to `pipeline-failure-dlq` SQS queue for manual re-processing
3. Logs full error context to CloudWatch
4. Creates a PagerDuty incident if the error rate exceeds threshold

```python
def handle_pipeline_failure(job_id: str, stream_id: str, error: dict):
    # 1. Update DB
    db.execute(
        "UPDATE videos SET status='FAILED', error_message=:err, updated_at=NOW() WHERE job_id=:jid",
        {"err": json.dumps(error), "jid": job_id}
    )
    # 2. Push to DLQ for manual replay
    sqs.send_message(
        QueueUrl=FAILURE_DLQ_URL,
        MessageBody=json.dumps({"job_id": job_id, "stream_id": stream_id, "error": error}),
        MessageAttributes={
            "ErrorType": {"StringValue": error.get("Error", "UNKNOWN"), "DataType": "String"}
        }
    )
    # 3. Emit metric for alerting
    cloudwatch.put_metric_data(
        Namespace="EbayLive/Pipeline",
        MetricData=[{
            "MetricName": "PipelineFailures",
            "Value": 1,
            "Unit": "Count"
        }]
    )
```

---

## UpdateVideoStatus Lambda

A shared Lambda used by all status-update states.

```python
VALID_TRANSITIONS = {
    "QUEUED":          ["PROCESSING"],
    "PROCESSING":      ["STAGE1_COMPLETE", "FAILED"],
    "STAGE1_COMPLETE": ["STAGE2_COMPLETE", "FAILED"],
    "STAGE2_COMPLETE": ["STAGE3_COMPLETE", "NO_CLIPS_FOUND", "FAILED"],
    "STAGE3_COMPLETE": ["STAGE4_COMPLETE", "FAILED"],
    "STAGE4_COMPLETE": ["COMPLETED", "FAILED"],
    "NO_CLIPS_FOUND":  [],
    "COMPLETED":       [],
    "FAILED":          ["PROCESSING"]  # allows manual retry
}

def update_video_status(job_id: str, status: str, **kwargs):
    current = db.fetchone("SELECT status FROM videos WHERE job_id=:jid", {"jid": job_id})
    if status not in VALID_TRANSITIONS.get(current["status"], []):
        raise ValueError(f"Invalid transition: {current['status']} → {status}")
    db.execute(
        "UPDATE videos SET status=:s, updated_at=NOW() WHERE job_id=:jid",
        {"s": status, "jid": job_id}
    )
```

---

## Observability

### CloudWatch Metrics (custom namespace: `EbayLive/Pipeline`)

| Metric | Description |
|---|---|
| `JobsStarted` | Count of Step Functions executions started |
| `JobsCompleted` | Count of executions reaching COMPLETED |
| `JobsFailed` | Count of executions reaching FAILED |
| `JobsNoClips` | Count of executions with no clips found |
| `StageDuration.Stage1` | P50/P95/P99 wall clock time for Stage 1 |
| `StageDuration.Stage2` | P50/P95/P99 wall clock time for Stage 2 |
| `StageDuration.Stage3` | Ditto |
| `StageDuration.Stage4` | Ditto |
| `StageDuration.Stage5` | Ditto |
| `EndToEndDuration` | P50/P95/P99 total job duration |
| `ClipsExtractedPerJob` | Average/P95 clips extracted per video |

### Alerts

| Alert | Threshold | Channel |
|---|---|---|
| Pipeline failure rate | > 2% of jobs in 1 hour | PagerDuty |
| End-to-end P95 duration | > 35 minutes | PagerDuty |
| DLQ depth | > 10 messages | PagerDuty |
| Stage 1 ASR timeout rate | > 5% | CloudWatch alarm → Slack |
| No clips found rate | > 20% (unusual) | CloudWatch alarm → Slack |

---

## Manual Job Replay

For jobs in the DLQ, a separate replay script re-submits them:

```bash
# Replay a single failed job
aws stepfunctions start-execution \
  --state-machine-arn arn:aws:states:us-east-1:{account}:stateMachine:VideoProcessingPipeline \
  --input '{"job_id":"job_xxx","stream_id":"stream_yyy","status_override":"FAILED_RETRY",...}'

# Replay all DLQ messages (bulk)
python scripts/replay_dlq.py --queue ebay-live-pipeline-failure-dlq --limit 50
```

The `status_override: FAILED_RETRY` field allows the `UpdateVideoStatus` Lambda to accept a `PROCESSING` transition from `FAILED` status.
