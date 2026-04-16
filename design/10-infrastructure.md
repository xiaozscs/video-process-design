# Design: 10 — Infrastructure

## Overview

All infrastructure is on AWS, managed as code with Terraform. The platform uses a multi-environment setup (dev, staging, prod) with environment-specific resource sizing. This document covers the production environment.

---

## AWS Account Structure

```
Organization Root
  └── ebay-live-platform (AWS Account)
        ├── prod environment  (us-east-1)
        └── dev  environment  (us-east-1)
```

All resources use the naming prefix: `ebay-live-{env}-{resource}`.

---

## Networking (VPC)

```
VPC: 10.0.0.0/16  (ebay-live-prod-vpc)

Availability Zones: us-east-1a, us-east-1b, us-east-1c

Public Subnets (one per AZ):
  10.0.1.0/24   (us-east-1a) — NAT Gateway, Load Balancers
  10.0.2.0/24   (us-east-1b)
  10.0.3.0/24   (us-east-1c)

Private Subnets (one per AZ):
  10.0.11.0/24  (us-east-1a) — EKS worker nodes, RDS
  10.0.12.0/24  (us-east-1b)
  10.0.13.0/24  (us-east-1c)

NAT Gateway: one per AZ for HA egress
Internet Gateway: for public subnets
VPC Endpoints:
  - S3 (gateway endpoint) — all S3 traffic stays in AWS network
  - ECR (interface endpoint) — pull container images
  - SQS (interface endpoint)
  - Bedrock (interface endpoint)
  - Rekognition (interface endpoint)
  - Textract (interface endpoint)
```

---

## Amazon EKS Cluster

```hcl
resource "aws_eks_cluster" "main" {
  name     = "ebay-live-prod-cluster"
  role_arn = aws_iam_role.eks_cluster.arn
  version  = "1.29"

  vpc_config {
    subnet_ids              = local.private_subnet_ids
    endpoint_private_access = true
    endpoint_public_access  = true  # Restricted to VPN CIDR
    public_access_cidrs     = [var.vpn_cidr]
  }

  enabled_cluster_log_types = ["api", "audit", "authenticator", "controllerManager", "scheduler"]
}
```

### Node Groups

**CPU Node Group — General workloads**
```hcl
resource "aws_eks_node_group" "cpu_general" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "cpu-general"
  node_role_arn   = aws_iam_role.eks_node.arn
  instance_types  = ["m6i.xlarge"]   # 4 vCPU, 16 GB RAM

  scaling_config {
    desired_size = 10
    min_size     = 5
    max_size     = 40
  }

  disk_size = 50  # GB ephemeral storage

  labels = {
    "node-type" = "cpu-general"
  }
}
```

**GPU Node Group — ASR, YOLOv8**
```hcl
resource "aws_eks_node_group" "gpu_workers" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "gpu-workers"
  node_role_arn   = aws_iam_role.eks_node.arn
  instance_types  = ["g4dn.xlarge"]  # 4 vCPU, 16 GB RAM, 1x T4 GPU

  ami_type = "AL2_x86_64_GPU"

  scaling_config {
    desired_size = 5
    min_size     = 2
    max_size     = 20
  }

  disk_size = 100  # GB — model weights + video files in /tmp

  labels = {
    "node-type" = "gpu"
  }

  taint {
    key    = "nvidia.com/gpu"
    value  = "true"
    effect = "NO_SCHEDULE"
  }
}
```

**Output Delivery Node Group — Large ephemeral storage for video**
```hcl
resource "aws_eks_node_group" "video_processing" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "video-processing"
  node_role_arn   = aws_iam_role.eks_node.arn
  instance_types  = ["m6id.2xlarge"]  # 8 vCPU, 32 GB RAM, 474 GB NVMe SSD

  scaling_config {
    desired_size = 5
    min_size     = 2
    max_size     = 20
  }

  labels = {
    "node-type" = "video-processing"
  }
}
```

### Kubernetes Add-ons

| Add-on | Purpose |
|---|---|
| `aws-node` (VPC CNI) | Pod networking |
| `coredns` | DNS |
| `kube-proxy` | Network proxy |
| `aws-load-balancer-controller` | ALB provisioning for services |
| `cluster-autoscaler` | Node group auto-scaling |
| `nvidia-device-plugin` | GPU resource allocation |
| `aws-for-fluent-bit` | Log shipping to CloudWatch |
| `karpenter` (optional) | More responsive node provisioning |
| `metrics-server` | HPA resource metrics |

### Cluster Autoscaler Configuration

```yaml
# values.yaml for cluster-autoscaler Helm chart
autoDiscovery:
  clusterName: ebay-live-prod-cluster
awsRegion: us-east-1
extraArgs:
  scale-down-delay-after-add: 5m
  scale-down-unneeded-time: 5m
  scale-down-utilization-threshold: 0.5
  expander: least-waste
  skip-nodes-with-local-storage: false
  max-node-provision-time: 15m
```

---

## Amazon SQS Queues

| Queue Name | Visibility Timeout | Retention | Max Receive | DLQ |
|---|---|---|---|---|
| `ebay-live-main-job-queue` | 900s | 24h | 3 | `main-job-dlq` |
| `ebay-live-chat-data-queue` | 60s | 1h | 3 | none (chat is optional) |
| `ebay-live-trim-jobs-queue` | 300s | 12h | 3 | `trim-jobs-dlq` |
| `ebay-live-pipeline-failure-dlq` | 300s | 14 days | — | — |
| `ebay-live-mediaconvert-callbacks` | 60s | 4h | 3 | none |

---

## Amazon RDS PostgreSQL

```hcl
resource "aws_db_instance" "postgres" {
  identifier        = "ebay-live-prod-postgres"
  engine            = "postgres"
  engine_version    = "15.4"
  instance_class    = "db.r6g.xlarge"   # 4 vCPU, 32 GB RAM
  allocated_storage = 500               # GB
  storage_type      = "gp3"
  iops              = 3000              # Provisioned IOPS for write-heavy workload

  db_name  = "ebay_live"
  username = "ebay_live_app"
  password = data.aws_secretsmanager_secret_version.db_password.secret_string

  # Multi-AZ for HA
  multi_az               = true
  backup_retention_period = 7
  backup_window           = "03:00-04:00"
  maintenance_window      = "Mon:04:00-Mon:05:00"

  # Performance Insights
  performance_insights_enabled          = true
  performance_insights_retention_period = 7

  # Enhanced monitoring
  monitoring_interval = 60
  monitoring_role_arn = aws_iam_role.rds_enhanced_monitoring.arn

  deletion_protection = true

  vpc_security_group_ids = [aws_security_group.rds.id]
  db_subnet_group_name   = aws_db_subnet_group.main.name
}
```

### PostgreSQL Extensions

```sql
CREATE EXTENSION IF NOT EXISTS "pgvector";   -- Clip embeddings for similarity search
CREATE EXTENSION IF NOT EXISTS "pg_trgm";    -- Trigram search for product text matching
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";  -- UUID generation
```

### Connection Pooling (PgBouncer)

All application services connect through PgBouncer deployed as a sidecar on EKS:

```yaml
# pgbouncer configmap
[pgbouncer]
pool_mode = transaction
max_client_conn = 1000
default_pool_size = 20
min_pool_size = 5
reserve_pool_size = 5
reserve_pool_timeout = 3
```

---

## Amazon ElastiCache Redis

```hcl
resource "aws_elasticache_replication_group" "redis" {
  replication_group_id = "ebay-live-prod-redis"
  description          = "Job deduplication and caching"

  node_type            = "cache.r7g.large"  # 2 vCPU, 13 GB
  num_node_groups      = 1
  replicas_per_node_group = 1  # 1 primary + 1 replica

  automatic_failover_enabled = true
  multi_az_enabled           = true

  engine_version = "7.1"

  subnet_group_name  = aws_elasticache_subnet_group.main.name
  security_group_ids = [aws_security_group.redis.id]

  at_rest_encryption_enabled = true
  transit_encryption_enabled = true
}
```

**Usage:**
- `ebay-live:dedup:{stream_id}` → Job dedup (TTL 48h)
- `ebay-live:baseline:{seller_id}` → Seller baseline cache (TTL 24h)
- `ebay-live:weights:current` → Scorer weights cache (TTL 1h)
- `ebay-live:ratelimit:bedrock:{minute}` → Bedrock rate limiter

---

## S3 Buckets

```hcl
locals {
  buckets = {
    "ebay-live-raw-videos"   = { versioning = true,  lifecycle_glacier_days = 90,  lifecycle_delete_days = 365 }
    "ebay-live-processing"   = { versioning = false, lifecycle_glacier_days = null, lifecycle_delete_days = 30  }
    "ebay-live-clips"        = { versioning = true,  lifecycle_glacier_days = 180, lifecycle_delete_days = null }
    "ebay-live-thumbnails"   = { versioning = false, lifecycle_glacier_days = 180, lifecycle_delete_days = null }
    "ebay-live-models"       = { versioning = true,  lifecycle_glacier_days = null, lifecycle_delete_days = null }
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "all" {
  for_each = local.buckets
  bucket   = each.key

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.s3.arn
    }
  }
}
```

---

## AWS Step Functions

```hcl
resource "aws_sfn_state_machine" "video_pipeline" {
  name     = "ebay-live-VideoProcessingPipeline"
  role_arn = aws_iam_role.step_functions.arn

  definition = file("${path.module}/step_functions/video_pipeline.json")

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.sfn.arn}:*"
    include_execution_data = true
    level                  = "ALL"
  }

  tracing_configuration {
    enabled = true  # X-Ray tracing
  }
}
```

---

## AWS Lambda Functions

| Function | Runtime | Memory | Timeout | Purpose |
|---|---|---|---|---|
| `validate-job-input` | Python 3.11 | 512 MB | 30s | Job validation at pipeline start |
| `update-video-status` | Python 3.11 | 256 MB | 10s | DB status updates between stages |
| `handle-pipeline-failure` | Python 3.11 | 512 MB | 30s | DLQ + alerting on failure |
| `job-dispatcher` | Python 3.11 | 512 MB | 30s | SQS → Step Functions trigger |
| `chat-data-preloader` | Python 3.11 | 1 GB | 60s | Chat log preprocessing |
| `handle-mediaconvert-completion` | Python 3.11 | 256 MB | 30s | Process MediaConvert callback |

---

## CloudFront CDN

```hcl
resource "aws_cloudfront_distribution" "clips" {
  origin {
    domain_name = aws_s3_bucket.clips.bucket_regional_domain_name
    origin_id   = "clips-s3"

    s3_origin_config {
      origin_access_identity = aws_cloudfront_origin_access_identity.clips.cloudfront_access_identity_path
    }
  }

  origin {
    domain_name = aws_s3_bucket.thumbnails.bucket_regional_domain_name
    origin_id   = "thumbnails-s3"

    s3_origin_config {
      origin_access_identity = aws_cloudfront_origin_access_identity.thumbnails.cloudfront_access_identity_path
    }
  }

  default_cache_behavior {
    allowed_methods  = ["GET", "HEAD"]
    cached_methods   = ["GET", "HEAD"]
    target_origin_id = "clips-s3"

    cache_policy_id = "658327ea-f89d-4fab-a63d-7e88639e58f6"  # Managed-CachingOptimized

    viewer_protocol_policy = "redirect-to-https"
    compress               = true
  }

  restrictions {
    geo_restriction { restriction_type = "none" }
  }

  viewer_certificate {
    acm_certificate_arn = aws_acm_certificate.clips.arn
    ssl_support_method  = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }

  aliases = ["clips.ebaylive.com"]

  enabled = true
  comment = "eBay Live Clip CDN"
}
```

---

## IAM Roles

### EKS Worker Node Role

```hcl
# Permissions needed by all EKS pods via IRSA (IAM Roles for Service Accounts)
data "aws_iam_policy_document" "worker_base" {
  statement {
    actions = [
      "s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"
    ]
    resources = [
      "arn:aws:s3:::ebay-live-processing/*",
      "arn:aws:s3:::ebay-live-processing",
      "arn:aws:s3:::ebay-live-raw-videos/*"
    ]
  }
  statement {
    actions   = ["cloudwatch:PutMetricData"]
    resources = ["*"]
  }
  statement {
    actions   = ["xray:PutTraceSegments", "xray:PutTelemetryRecords"]
    resources = ["*"]
  }
}
```

### Per-Worker Least-Privilege Roles

| Worker | Additional Permissions |
|---|---|
| `asr-worker` | None (uses base worker perms) |
| `rekognition-scorer` | `rekognition:DetectFaces`, `rekognition:DetectLabels` |
| `textract-ocr` | `textract:DetectDocumentText` |
| `llm-scorer` | `bedrock:InvokeModel` (scoped to Claude model ARN) |
| `output-delivery` | `s3:PutObject` on clips/thumbnails, `mediaconvert:CreateJob`, `secretsmanager:GetSecretValue` |
| `job-dispatcher` | `sqs:*` on job queues, `states:StartExecution`, `dynamodb:PutItem` (if dedup uses DynamoDB) |

---

## Monitoring & Observability

### CloudWatch Dashboards

**Pipeline Health Dashboard:**
- Jobs started/completed/failed per hour (line chart)
- End-to-end P50/P95 latency (gauge)
- Queue depth (main-job-queue) over time
- Stage-level error rates
- Cost per service per day

**ML Quality Dashboard:**
- Score distribution (histogram, daily)
- Auto-approval rate trend
- Human approval rate trend
- LLM score vs. human rating correlation

### CloudWatch Alarms → PagerDuty

```hcl
resource "aws_cloudwatch_metric_alarm" "pipeline_failure_rate" {
  alarm_name          = "ebay-live-pipeline-failure-rate"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  metric_name         = "PipelineFailures"
  namespace           = "EbayLive/Pipeline"
  period              = 300     # 5 min
  statistic           = "Sum"
  threshold           = 5       # >5 failures in 10 min
  alarm_actions       = [aws_sns_topic.pagerduty_alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "queue_depth" {
  alarm_name          = "ebay-live-main-queue-depth"
  comparison_operator = "GreaterThanThreshold"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  namespace           = "AWS/SQS"
  dimensions          = { QueueName = "ebay-live-main-job-queue" }
  period              = 60
  evaluation_periods  = 5
  statistic           = "Maximum"
  threshold           = 200     # >200 queued = scaling needed
  alarm_actions       = [aws_sns_topic.pagerduty_alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "e2e_latency_p95" {
  alarm_name          = "ebay-live-e2e-latency-p95"
  comparison_operator = "GreaterThanThreshold"
  metric_name         = "EndToEndDurationP95"
  namespace           = "EbayLive/Pipeline"
  period              = 600     # 10 min
  evaluation_periods  = 3
  statistic           = "Maximum"
  threshold           = 2100    # > 35 minutes (2100 seconds)
  alarm_actions       = [aws_sns_topic.pagerduty_alerts.arn]
}
```

### Distributed Tracing (AWS X-Ray)

All Lambda functions and ECS tasks emit X-Ray traces. The `job_id` is used as the trace annotation to correlate all spans for a single video job.

```python
from aws_xray_sdk.core import xray_recorder

@xray_recorder.capture("process_candidate")
def process_candidate(candidate: dict):
    xray_recorder.current_segment().put_annotation("job_id", JOB_ID)
    xray_recorder.current_segment().put_annotation("stream_id", STREAM_ID)
    ...
```

---

## Cost Estimates (Production, 1,000 videos/day)

### Compute

| Service | Usage | Monthly Cost |
|---|---|---|
| EKS CPU nodes (m6i.xlarge × 10 avg) | 730 hrs/month | ~$1,460 |
| EKS GPU nodes (g4dn.xlarge × 5 avg) | 730 hrs/month | ~$940 |
| EKS video processing (m6id.2xlarge × 5) | 730 hrs/month | ~$1,200 |
| Lambda invocations | ~3M/month | ~$45 |

### AWS AI Services

| Service | Usage | Monthly Cost |
|---|---|---|
| AWS Rekognition (DetectFaces) | 1,440 imgs/video × 1,000 × 0.5fps | ~$10,800 |
| AWS Textract | 1,440 imgs/video × 1,000 × 0.2fps | ~$2,160 |
| Amazon Bedrock (Claude 3.5 Sonnet) | 3 calls × 1,000 × 3,000 tokens | ~$1,080 |
| AWS Transcribe (fallback only) | ~50 videos/day fallback | ~$150 |

> **Note:** Rekognition cost is the largest variable. Using Rekognition Video API (async) instead of per-image calls reduces this to ~$3,600/month. Evaluate this trade-off.

### Storage & Data Transfer

| Service | Usage | Monthly Cost |
|---|---|---|
| S3 raw videos (2 TB/day × 7 day retention) | 14 TB stored | ~$320 |
| S3 processing (200 MB/video × 30 day retention) | 6 TB stored | ~$138 |
| S3 clips (permanent, 1 GB/video) | Growing; ~30 TB/month added | ~$690/month added |
| CloudFront (clip delivery) | ~10 TB/month outbound | ~$850 |
| RDS storage + IOPS | 500 GB + 3,000 IOPS | ~$420 |
| ElastiCache Redis | r7g.large × 1 | ~$190 |

### Total Estimated Monthly Cost

| Category | Monthly |
|---|---|
| Compute (EKS + Lambda) | ~$3,645 |
| AI services | ~$14,190 |
| Storage + CDN + DB | ~$2,608 |
| Step Functions (state transitions) | ~$150 |
| Misc (NAT, data transfer, SQS) | ~$300 |
| **Total** | **~$20,893/month** |

**Cost per video:** ~$0.70/video at 1,000/day.

**Cost optimization levers:**
1. Switch Rekognition to Video API: saves ~$7,200/month
2. Reduce Whisper model to medium: saves GPU hours, minor quality trade-off
3. Reserved Instances for EKS nodes: ~30% compute savings = ~$1,100/month
4. Reduce S3 raw video retention from 365 to 90 days: ~$230/month savings

---

## Terraform Module Structure

```
terraform/
├── main.tf                     # Root module
├── variables.tf
├── outputs.tf
├── modules/
│   ├── networking/             # VPC, subnets, NAT, endpoints
│   ├── eks/                    # EKS cluster + node groups
│   ├── s3/                     # All S3 buckets + lifecycle
│   ├── rds/                    # RDS PostgreSQL
│   ├── elasticache/            # Redis
│   ├── sqs/                    # All SQS queues
│   ├── step_functions/         # State machine + IAM
│   ├── lambda/                 # All Lambda functions
│   ├── cloudfront/             # CDN distributions
│   ├── iam/                    # Roles and policies
│   └── monitoring/             # CloudWatch alarms + dashboards
└── envs/
    ├── dev/
    │   ├── main.tf             # Calls modules with dev sizing
    │   └── terraform.tfvars
    └── prod/
        ├── main.tf
        └── terraform.tfvars
```

---

## CI/CD Pipeline

```
GitHub Repository
    │
    ├── On PR → GitHub Actions:
    │   ├── terraform plan (dev)
    │   ├── Docker build + test all worker images
    │   └── Run unit tests (pytest)
    │
    └── On merge to main → GitHub Actions:
        ├── terraform apply (dev)
        ├── Docker push to ECR
        ├── ArgoCD sync → deploy to dev EKS
        └── Smoke test (submit 1 test video, verify clips appear)

    On tag v*.*.* → GitHub Actions:
        ├── terraform plan (prod) + manual approval gate
        ├── terraform apply (prod)
        ├── Docker push to ECR (prod tag)
        └── ArgoCD sync → deploy to prod EKS (blue/green)
```
