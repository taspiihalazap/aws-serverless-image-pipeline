# Serverless Image Processing Pipeline on AWS

**AWS Solutions Architect – Associate · Graduation Project 2**

A fully serverless, event-driven pipeline. A user asks an API for a pre-signed upload URL and uploads an image straight to Amazon S3. The upload event goes through an SQS queue, and an AWS Step Functions workflow then validates the image, resizes it, watermarks it and stores its metadata. Amazon SNS sends an email about the result, and the processed images are served worldwide through Amazon CloudFront.

No servers, no VPC and no always-on cost: every component scales to zero when idle.

![Architecture diagram](docs/architecture-lucid.png)

> Built in **Lucidchart** with the official AWS architecture icons. A second version with the same layout is in [`docs/architecture.png`](docs/architecture.png), with an editable [`docs/architecture.drawio`](docs/architecture.drawio) for [draw.io](https://app.diagrams.net).

---

## Table of contents

1. [How it works](#how-it-works)
2. [AWS services and why each one is used](#aws-services-and-why-each-one-is-used)
3. [Key design decisions](#key-design-decisions)
4. [Security](#security)
5. [Step Functions workflow](#step-functions-workflow)
6. [Using the API](#using-the-api)
7. [Repository structure](#repository-structure)
8. [Deployment](#deployment)
9. [Testing and results](#testing-and-results)
10. [Troubleshooting and lessons learned](#troubleshooting-and-lessons-learned)
11. [Cost and clean-up](#cost-and-clean-up)
12. [Learning outcomes](#learning-outcomes)
13. [Future improvements](#future-improvements)

---

## How it works

The numbers match the numbered arrows in the diagram.

| # | Step | What happens |
|---|------|--------------|
| 1 | **Request an upload URL** | The client calls `GET /upload-url?filename=photo.jpg` on **API Gateway** (HTTP API). The **`presign-fn`** Lambda checks the file type (`.jpg`, `.jpeg` or `.png`), cleans the file name and gives it a unique prefix. It then returns an S3 **pre-signed PUT URL** that is valid for 5 minutes. |
| 2 | **Upload** | The client uploads the image **directly to S3** (`uploads/` in the source bucket) with the pre-signed URL. The image never passes through API Gateway or Lambda, and the client never needs AWS credentials. |
| 3 | **Event** | S3 sends an `ObjectCreated` event notification (filtered on prefix `uploads/` and suffix `.jpg` / `.png`) to the **SQS** queue `imgproc-jobs-queue`. |
| 4 | **Queue** | The **`starter-fn`** Lambda reads the queue in batches of up to 10 messages. It skips S3's `s3:TestEvent`, URL-decodes the object key and reports failures one message at a time (`ReportBatchItemFailures`). A message that fails 3 times moves to the **dead-letter queue** `imgproc-jobs-dlq`. |
| 5 | **Workflow** | `starter-fn` starts one **Step Functions** execution per image. The workflow runs **Validate → Resize → Watermark → StoreMetadata** and then publishes a success or failure message to **SNS**, which emails the subscriber. |
| 6 | **Delivery** | The processed images (`thumbnails/`, `medium/`, `full/`) stay in a **private** S3 bucket. Users get them through **CloudFront**, which reads from the bucket with **Origin Access Control (OAC)** and serves only HTTPS. |

**What each image produces**

| Output | Location | Details |
|--------|----------|---------|
| Thumbnail | processed bucket `thumbnails/<imageId>.jpg` | longest side 200 px, JPEG quality 85 |
| Medium | processed bucket `medium/<imageId>.jpg` | longest side 800 px, JPEG quality 85 |
| Watermarked full size | processed bucket `full/<imageId>.jpg` | original size, semi-transparent "© imgproc" in the bottom-right corner |
| Metadata | DynamoDB `imgproc-image-metadata` | id, source key, format, width, height, size, output keys, status, timestamp |

![Watermarked output served through CloudFront](docs/screenshots/16-watermarked-image-via-cloudfront.jpg)

---

## AWS services and why each one is used

| Service | Resource | Role in the solution |
|---------|----------|----------------------|
| **Amazon S3** | `imgproc-source-us-east-1-<suffix>` | Receives uploads in `uploads/`. Private, encrypted with SSE-S3. A lifecycle rule deletes originals after 30 days, and CORS allows `PUT` from a browser. |
| **Amazon S3** | `imgproc-processed-us-east-1-<suffix>` | Stores the processed images. Private; only the CloudFront distribution can read it. |
| **Amazon SQS** | `imgproc-jobs-queue` and `imgproc-jobs-dlq` | Decouples uploads from processing, absorbs bursts and gives automatic retries. The DLQ keeps poison messages for 14 days. |
| **AWS Lambda** | 6 functions (Python 3.12) | `presign`, `starter`, `validate`, `resize`, `watermark`, `store-metadata`. Small, single-purpose functions. |
| **Lambda Layer** | `imgproc-pillow-layer` | Packages the Pillow image library once and shares it with the 3 image-processing functions. |
| **AWS Step Functions** | `imgproc-pipeline` (Standard) | Orchestrates the steps with retries, error catching and a visual execution history. |
| **Amazon DynamoDB** | `imgproc-image-metadata` | Stores image metadata. On-demand capacity, partition key `imageId`. |
| **Amazon SNS** | `imgproc-notifications` | Sends success and failure emails. |
| **Amazon API Gateway** | `imgproc-api` (HTTP API) | Public `GET /upload-url` endpoint with CORS and throttling (10 req/s, burst 20). |
| **Amazon CloudFront** | distribution with OAC | HTTPS-only global delivery and caching (managed `CachingOptimized` policy, compression, Price Class 100). |
| **IAM** | 4 roles | Least-privilege roles: one per component type (see [Security](#security)). |
| **CloudWatch Logs** | one log group per function | Logs and errors for every Lambda. |

---

## Key design decisions

- **Why SQS sits between S3 and the workflow, instead of S3 invoking Lambda directly.** The queue absorbs upload bursts and retries failed messages automatically. After 3 failed receives a message moves to the DLQ instead of being lost, and processing can be paused or redeployed without losing events.
- **Visibility timeout of 3 minutes, which is at least 6 × the starter Lambda's 30 s timeout.** AWS recommends this ratio. A shorter timeout lets a message become visible again while it is still being processed, so the same image is processed twice.
- **Long polling (receive wait time 20 s).** This means fewer empty receives and a lower cost.
- **Step Functions for orchestration** instead of one large Lambda. Each step is small and testable, retries are declarative, and every execution has a visual history, which made debugging much easier.
- **Retry versus Catch.** Only transient Lambda service errors are retried (3 attempts, backoff ×2). Business errors such as `ValidationError`, for a file that is not an image or is larger than 10 MB, go straight to `NotifyFailure`, because retrying them would never succeed.
- **Two buckets.** If the processing functions wrote into the bucket that triggers them, every output would start a new execution and loop forever.
- **Pre-signed URLs** keep large uploads away from API Gateway and Lambda, which is cheaper and avoids payload limits, and the client never holds AWS credentials.
- **Unique, normalised object keys.** `presign-fn` adds a random prefix and lowercases the extension, because S3 event suffix filters are case-sensitive and `.JPG` would not match `.jpg`.
- **Lambda Layer for Pillow.** The layer is built for `manylinux2014_x86_64` / Python 3.12 in CloudShell. A layer built on Windows or macOS fails at import time.
- **CloudFront with OAC**, the current recommended replacement for OAI, so the processed bucket can stay completely private.

---

## Security

| Principal | Allowed actions | Scope |
|-----------|-----------------|-------|
| `imgproc-processing-lambda-role` (validate, resize, watermark, store) | `s3:GetObject` | source bucket `uploads/*` only |
| | `s3:PutObject` | processed bucket only |
| | `dynamodb:PutItem` | the metadata table only |
| `imgproc-starter-lambda-role` | SQS receive/delete (`AWSLambdaSQSQueueExecutionRole`) and `states:StartExecution` | this queue and this state machine |
| `imgproc-presign-lambda-role` | `s3:PutObject` | source bucket `uploads/*` only (the pre-signed URL inherits this limit) |
| `imgproc-stepfunctions-role` | `lambda:InvokeFunction`, `sns:Publish` | the 4 pipeline functions and the one topic |
| S3 service | `SQS:SendMessage` | only from the source bucket, only from this account (`aws:SourceArn` and `aws:SourceAccount` conditions) |
| CloudFront service | `s3:GetObject` | processed bucket, only from this distribution (`AWS:SourceArn` condition) |

All policies are in [`iam/`](iam). Other controls:

- **Block Public Access** is on for both buckets; direct S3 URLs return `403`.
- **Encryption at rest:** SSE-S3 (S3), SSE-SQS (SQS) and AWS-owned keys (DynamoDB).
- **Encryption in transit:** CloudFront redirects HTTP to HTTPS, and API Gateway is HTTPS only.
- **Input validation:** file type is checked at the API, and content and size are checked by `validate-fn` with Pillow `verify()`.
- **Abuse limits:** API throttling, 5-minute URL expiry, and the presign role can only write to `uploads/`.
- **No credentials in code:** bucket, table and state machine names come from environment variables.

---

## Step Functions workflow

Definition: [`statemachine/imgproc-pipeline.asl.json`](statemachine/imgproc-pipeline.asl.json)

| Successful execution | Failed execution (missing file) |
|---|---|
| ![Success](docs/screenshots/06-stepfunctions-success-graph.jpg) | ![Failure](docs/screenshots/07-stepfunctions-failure-graph.jpg) |

- Each task uses the optimised `arn:aws:states:::lambda:invoke` integration with `OutputPath: $.Payload`, so each function's output becomes the next function's input.
- `ResultPath: $.error` on every `Catch` keeps the original input and adds the error details, so the failure email names the file that failed and the reason.
- The success email uses `States.Format(...)` to list the thumbnail, medium and watermarked keys.

---

## Using the API

```bash
API=https://<api-id>.execute-api.us-east-1.amazonaws.com

# 1) Ask for an upload URL
curl "$API/upload-url?filename=My%20Holiday%20Photo.JPG"
# {
#   "uploadUrl": "https://imgproc-source-....s3.amazonaws.com/uploads/79b5a921d383-My-Holiday-Photo.jpg?X-Amz-...",
#   "key": "uploads/79b5a921d383-My-Holiday-Photo.jpg",
#   "method": "PUT",
#   "contentType": "image/jpeg",
#   "expiresInSeconds": 300
# }

# 2) Upload the file with the returned URL (the Content-Type must match)
curl -X PUT -H "Content-Type: image/jpeg" --upload-file photo.jpg "<uploadUrl>"

# 3) A few seconds later, the processed images are available through CloudFront
#    https://<distribution>.cloudfront.net/thumbnails/<imageId>.jpg
#    https://<distribution>.cloudfront.net/medium/<imageId>.jpg
#    https://<distribution>.cloudfront.net/full/<imageId>.jpg
```

Unsupported file types return `400 {"error": "Only .jpg, .jpeg and .png files are allowed"}`.

---

## Repository structure

```
.
├── README.md
├── docs/
│   ├── architecture-lucid.png              # solution architecture diagram (Lucidchart, AWS icons)
│   ├── architecture.png / .svg / .drawio   # same diagram, editable in draw.io
│   └── screenshots/                        # console and test evidence
├── src/                                    # Lambda source code (Python 3.12)
│   ├── presign/          lambda_function.py   # API → pre-signed PUT URL
│   ├── starter/          lambda_function.py   # SQS → Step Functions
│   ├── validate/         lambda_function.py   # format / size / integrity check
│   ├── resize/           lambda_function.py   # 200 px + 800 px JPEGs
│   ├── watermark/        lambda_function.py   # full-size watermarked JPEG
│   ├── store_metadata/   lambda_function.py   # DynamoDB PutItem
│   └── layer-requirements.txt                 # Pillow (Lambda Layer)
├── statemachine/
│   └── imgproc-pipeline.asl.json
├── iam/                                    # all IAM, bucket, queue and CORS policies
├── scripts/                                # AWS CLI scripts used to build phases 3–6
└── test-images/                            # sample JPG and PNG used in the tests
```

Placeholders in the JSON files: `<ACCOUNT_ID>`, `<SUFFIX>` (the bucket-name suffix) and `<DISTRIBUTION_ID>`.

---

## Deployment

Region: **us-east-1**. The project was built in the AWS Console and **AWS CloudShell**, in this order:

**Phase 1 – Storage (Console)**
1. Create two private buckets, `imgproc-source-us-east-1-<suffix>` (with a `uploads/` folder) and `imgproc-processed-us-east-1-<suffix>`, with Block Public Access on and SSE-S3.
2. On the source bucket, add a lifecycle rule for prefix `uploads/` that expires objects after 30 days and deletes incomplete multipart uploads after 7 days.
3. Create the DynamoDB table `imgproc-image-metadata` with partition key `imageId` (String) and on-demand capacity.

**Phase 2 – Queue (Console)**
1. Create the SQS queue `imgproc-jobs-dlq` (Standard, 14-day retention).
2. Create the SQS queue `imgproc-jobs-queue` (Standard, visibility timeout 3 min, receive wait 20 s, DLQ = `imgproc-jobs-dlq` with max receives 3), using the access policy [`iam/sqs-queue-access-policy.json`](iam/sqs-queue-access-policy.json).
3. On the source bucket, add two event notifications (`All object create events`, prefix `uploads/`, suffix `.jpg` and `.png`) that send to the queue.

**Phase 3 – Processing functions**
1. Run [`scripts/01_create_pillow_layer.sh`](scripts/01_create_pillow_layer.sh) in CloudShell.
2. Create the IAM role `imgproc-processing-lambda-role` with `AWSLambdaBasicExecutionRole` and [`iam/processing-lambda-policy.json`](iam/processing-lambda-policy.json).
3. Create `imgproc-validate-fn` in the Console (Python 3.12, x86_64, the layer, 512 MB, 30 s) with [`src/validate`](src/validate/lambda_function.py).
4. Run [`scripts/02_deploy_processing_functions.sh`](scripts/02_deploy_processing_functions.sh). It creates resize, watermark and store-metadata, then tests the 4-function chain.

**Phases 4–6 – Orchestration, API and CDN (CloudShell)**

```bash
bash scripts/03_stepfunctions_sns_starter.sh   # SNS topic, state machine, starter Lambda + SQS trigger, end-to-end test
bash scripts/04_upload_api.sh                  # presign Lambda, HTTP API, S3 CORS, upload test
bash scripts/05_cloudfront.sh                  # OAC, distribution, bucket policy, CloudFront tests
```

Each script is idempotent: running it again updates the resources instead of failing. The scripts take the account ID from `aws sts get-caller-identity`, and the bucket suffix defaults to its last 4 digits (override it with `SUFFIX=xxxx`).

Finally, subscribe an email address to the `imgproc-notifications` topic and confirm the subscription email.

---

## Testing and results

| Test | Expected | Result |
|------|----------|--------|
| Each Lambda invoked by hand, chained output → input | all succeed, files in `thumbnails/`, `medium/`, `full/`, item in DynamoDB | ✅ |
| State machine, valid PNG | `Succeeded` | ✅ |
| State machine, missing file | Validate fails → `NotifyFailure` → `ProcessingFailed` | ✅ |
| End to end: new object in `uploads/` | S3 → SQS → starter → Step Functions → DynamoDB item `COMPLETED` in about 2 s | ✅ |
| API with `notes.pdf` | `400` with error message | ✅ |
| API with `My Holiday Photo.JPG`, then PUT with the URL, no AWS credentials | `200`, key normalised to `.jpg`, pipeline `COMPLETED` | ✅ |
| Direct S3 URL of a processed image | `403` | ✅ |
| Same image through CloudFront | `200` over HTTP/2 | ✅ |
| `http://` CloudFront URL | `301` redirect to HTTPS | ✅ |
| Opening a source-bucket object URL directly | `AccessDenied` | ✅ |

**Evidence**

| | |
|---|---|
| S3 event notifications → SQS | ![](docs/screenshots/01-s3-event-notifications.jpg) |
| SQS queue with DLQ (max receives 3) | ![](docs/screenshots/02-sqs-queue-with-dlq.jpg) |
| Lambda functions | ![](docs/screenshots/03-lambda-functions.jpg) |
| Starter Lambda with SQS trigger | ![](docs/screenshots/04-lambda-starter-sqs-trigger.jpg) |
| Step Functions executions | ![](docs/screenshots/05-stepfunctions-executions.jpg) |
| Processed bucket folders | ![](docs/screenshots/08-s3-processed-bucket.jpg) |
| Lambda chain test (CloudShell) | ![](docs/screenshots/09-cloudshell-lambda-chain-test.jpg) |
| End-to-end test (CloudShell) | ![](docs/screenshots/10-cloudshell-phase4-end-to-end-test.jpg) |
| DynamoDB items | ![](docs/screenshots/11-dynamodb-items.jpg) |
| DynamoDB item detail | ![](docs/screenshots/12-dynamodb-item-detail.jpg) |
| API Gateway route | ![](docs/screenshots/13-api-gateway-route.jpg) |
| Upload API test | ![](docs/screenshots/14-cloudshell-phase5-upload-api-test.jpg) |
| CloudFront tests (403 / 200 / 301) | ![](docs/screenshots/15-cloudshell-phase6-cloudfront-test.jpg) |

---

## Troubleshooting and lessons learned

| Problem | Cause | Fix |
|---------|-------|-----|
| `store-metadata` failed with `ResourceNotFoundException` | The table had been created with a different name from the one in the IAM policy and the `TABLE_NAME` variable. DynamoDB table names cannot be renamed. | Created the table with the correct name. Keep every name in one place, and use a consistent prefix (`imgproc-`). |
| Messages appeared in the queue with no upload | S3 sends an `s3:TestEvent` message whenever a notification is created or changed | `starter-fn` ignores `s3:TestEvent` |
| Messages "disappeared" while testing in the console | Every **Poll for messages** counts as a receive. After 3 polls the message moved to the DLQ, and it stays hidden for the visibility timeout. | This confirmed that the DLQ works. Purge the queues after manual tests. |
| `photo.JPG` did not trigger processing | S3 suffix filters are case-sensitive | `presign-fn` lowercases the extension |
| Keys with spaces failed | Object keys in S3 events are URL-encoded (a space becomes `+`) | `unquote_plus()` in `starter-fn` |
| `cannot import name '_imaging'` (would happen if the layer were built locally) | Pillow wheel built for the wrong OS or CPU | Build the layer in CloudShell for `manylinux2014_x86_64` / Python 3.12, and keep the functions on x86_64 |
| Default Lambda timeout of 3 s | Too short for image work | 512 MB and 30 s for the image functions |

---

## Cost and clean-up

Every component is pay-per-use (S3, SQS, Lambda, Step Functions Standard transitions, DynamoDB on-demand, SNS, API Gateway, CloudFront). At test volumes the project stays close to zero cost; there is **no NAT Gateway, EC2 or load balancer**. The lifecycle rule keeps the source bucket from growing.

**To remove everything**, roughly in reverse order of creation:
1. CloudFront: disable the distribution, wait for it to deploy, delete it, then delete the OAC.
2. API Gateway `imgproc-api`, and Lambda `imgproc-presign-fn`.
3. The SQS trigger (event source mapping) and `imgproc-starter-fn`. Then the state machine `imgproc-pipeline` and the SNS topic.
4. The other Lambda functions and the `imgproc-pillow-layer` versions.
5. The SQS queues, then the DynamoDB table.
6. Empty and delete both S3 buckets.
7. The IAM roles `imgproc-*` and the CloudWatch log groups `/aws/lambda/imgproc-*`.

---

## Learning outcomes

| Learning outcome (project brief) | Where it is shown |
|---|---|
| Event-driven architecture with S3 event notifications and SQS | Phase 2; screenshots 01 and 02 |
| Why SQS decoupling improves resilience and enables retries | Visibility timeout, DLQ, `ReportBatchItemFailures` |
| Lambda Layers for large dependencies | `imgproc-pillow-layer` (Pillow, built for Linux x86_64) |
| Multi-step serverless workflows with Step Functions | `imgproc-pipeline`, with Retry and Catch; screenshots 05–07 |
| S3 lifecycle policies | 30-day expiry of originals, cleanup of incomplete multipart uploads |
| Serving content through CloudFront with suitable cache behaviours | OAC, `CachingOptimized`, HTTPS redirect; screenshot 15 |

---

## Future improvements

- **Infrastructure as code:** move the whole stack to AWS SAM, CDK or Terraform.
- **Authentication:** a Cognito authorizer on `GET /upload-url`, with per-user upload prefixes.
- **Parallel state:** run Resize and Watermark in parallel to cut latency.
- **Status endpoint:** `GET /images/{id}`, which reads DynamoDB so a client can poll for completion and get the CloudFront URLs.
- **Content moderation:** an Amazon Rekognition step before the image is published.
- **Observability:** AWS X-Ray tracing, CloudWatch alarms on DLQ depth and failed executions, and Step Functions logging.
- **Modern formats:** WebP or AVIF outputs.

---

*Project idea: "AWS Solutions Architect – Associate · Graduation Project Ideas", Project 2.*
