#!/bin/bash
# imgproc - Phase 4: SNS topic + Step Functions state machine + SQS starter Lambda
set -euo pipefail
export AWS_DEFAULT_REGION=us-east-1
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
SUFFIX=${SUFFIX:-${ACCOUNT: -4}}   # bucket-name suffix (last 4 digits of the account ID by default)
FN=arn:aws:lambda:us-east-1:${ACCOUNT}:function
QUEUE_ARN=arn:aws:sqs:us-east-1:${ACCOUNT}:imgproc-jobs-queue
SRC_BUCKET=imgproc-source-us-east-1-${SUFFIX}
SM_NAME=imgproc-pipeline
SM_ARN=arn:aws:states:us-east-1:${ACCOUNT}:stateMachine:${SM_NAME}
SFN_ROLE=imgproc-stepfunctions-role
STARTER_ROLE=imgproc-starter-lambda-role
WORK=~/imgproc-phase4
mkdir -p $WORK/starter && cd $WORK

echo ">> 1. SNS topic"
TOPIC_ARN=$(aws sns create-topic --name imgproc-notifications --query TopicArn --output text)
echo "   $TOPIC_ARN"

echo ">> 2. Step Functions execution role"
cat > sfn-trust.json <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"states.amazonaws.com"},"Action":"sts:AssumeRole","Condition":{"StringEquals":{"aws:SourceAccount":"$ACCOUNT"}}}]}
EOF
cat > sfn-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "InvokePipelineFunctions",
      "Effect": "Allow",
      "Action": "lambda:InvokeFunction",
      "Resource": [
        "$FN:imgproc-validate-fn", "$FN:imgproc-validate-fn:*",
        "$FN:imgproc-resize-fn", "$FN:imgproc-resize-fn:*",
        "$FN:imgproc-watermark-fn", "$FN:imgproc-watermark-fn:*",
        "$FN:imgproc-store-metadata-fn", "$FN:imgproc-store-metadata-fn:*"
      ]
    },
    {
      "Sid": "PublishNotifications",
      "Effect": "Allow",
      "Action": "sns:Publish",
      "Resource": "$TOPIC_ARN"
    }
  ]
}
EOF
if ! aws iam get-role --role-name $SFN_ROLE >/dev/null 2>&1; then
  aws iam create-role --role-name $SFN_ROLE --assume-role-policy-document file://sfn-trust.json \
    --description "Step Functions role for the imgproc pipeline" >/dev/null
  NEW_ROLE=1
fi
aws iam put-role-policy --role-name $SFN_ROLE --policy-name imgproc-stepfunctions-access --policy-document file://sfn-policy.json
SFN_ROLE_ARN=$(aws iam get-role --role-name $SFN_ROLE --query Role.Arn --output text)
echo "   $SFN_ROLE_ARN"

echo ">> 3. State machine definition"
retry='[{"ErrorEquals":["Lambda.ServiceException","Lambda.AWSLambdaException","Lambda.SdkClientException","Lambda.TooManyRequestsException"],"IntervalSeconds":2,"MaxAttempts":3,"BackoffRate":2}]'
catch='[{"ErrorEquals":["States.ALL"],"ResultPath":"$.error","Next":"NotifyFailure"}]'
task() { # name next
  echo "\"$1\":{\"Type\":\"Task\",\"Resource\":\"arn:aws:states:::lambda:invoke\",\"Parameters\":{\"FunctionName\":\"$FN:$2\",\"Payload.$\":\"$\"},\"OutputPath\":\"$.Payload\",\"Retry\":$retry,\"Catch\":$catch,\"Next\":\"$3\"}"
}
cat > pipeline.asl.json <<EOF
{
  "Comment": "imgproc - image processing pipeline: validate -> resize -> watermark -> store metadata",
  "QueryLanguage": "JSONPath",
  "StartAt": "Validate",
  "States": {
    $(task Validate imgproc-validate-fn Resize),
    $(task Resize imgproc-resize-fn Watermark),
    $(task Watermark imgproc-watermark-fn StoreMetadata),
    $(task StoreMetadata imgproc-store-metadata-fn NotifySuccess),
    "NotifySuccess": {
      "Type": "Task",
      "Resource": "arn:aws:states:::sns:publish",
      "Parameters": {
        "TopicArn": "$TOPIC_ARN",
        "Subject": "imgproc: image processed successfully",
        "Message.$": "States.Format('Image {} was processed successfully. Thumbnail: {} | Medium: {} | Watermarked: {}', \$.originalKey, \$.thumbnailKey, \$.mediumKey, \$.watermarkedKey)"
      },
      "End": true
    },
    "NotifyFailure": {
      "Type": "Task",
      "Resource": "arn:aws:states:::sns:publish",
      "Parameters": {
        "TopicArn": "$TOPIC_ARN",
        "Subject": "imgproc: image processing FAILED",
        "Message.$": "States.JsonToString(\$)"
      },
      "Next": "ProcessingFailed"
    },
    "ProcessingFailed": {
      "Type": "Fail",
      "Error": "ImageProcessingFailed",
      "Cause": "A step in the pipeline failed. Check the execution history and the failure email."
    }
  }
}
EOF
python3 -m json.tool pipeline.asl.json > /dev/null && echo "   definition JSON valid"
[ "${NEW_ROLE:-0}" = 1 ] && { echo "   waiting for IAM role to propagate..."; sleep 12; }

echo ">> 4. Create / update state machine"
if aws stepfunctions describe-state-machine --state-machine-arn $SM_ARN >/dev/null 2>&1; then
  aws stepfunctions update-state-machine --state-machine-arn $SM_ARN --definition file://pipeline.asl.json --role-arn $SFN_ROLE_ARN >/dev/null
else
  for i in 1 2 3 4 5; do
    aws stepfunctions create-state-machine --name $SM_NAME --type STANDARD --role-arn $SFN_ROLE_ARN \
      --definition file://pipeline.asl.json >/dev/null && break
    echo "   role not ready yet, retrying in 10s..."; sleep 10
  done
fi
echo "   $SM_ARN"

run_exec() { # name key
  local arn status
  arn=$(aws stepfunctions start-execution --state-machine-arn $SM_ARN --name "$1-$(date +%s)" \
        --input "{\"bucket\":\"$SRC_BUCKET\",\"key\":\"$2\"}" --query executionArn --output text)
  for i in $(seq 1 30); do
    status=$(aws stepfunctions describe-execution --execution-arn $arn --query status --output text)
    [ "$status" != RUNNING ] && break; sleep 2
  done
  echo "   $1 ($2): $status"
}
echo ">> 5. Manual tests of the state machine"
run_exec manual-success uploads/test-photo.png
run_exec manual-failure uploads/not-found.jpg

echo ">> 6. Starter Lambda role"
cat > lambda-trust.json <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}
EOF
cat > starter-policy.json <<EOF
{"Version":"2012-10-17","Statement":[{"Sid":"StartPipeline","Effect":"Allow","Action":"states:StartExecution","Resource":"$SM_ARN"}]}
EOF
if ! aws iam get-role --role-name $STARTER_ROLE >/dev/null 2>&1; then
  aws iam create-role --role-name $STARTER_ROLE --assume-role-policy-document file://lambda-trust.json \
    --description "imgproc starter Lambda: reads SQS and starts the Step Functions pipeline" >/dev/null
  NEW_STARTER=1
fi
aws iam attach-role-policy --role-name $STARTER_ROLE --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaSQSQueueExecutionRole
aws iam put-role-policy --role-name $STARTER_ROLE --policy-name imgproc-start-pipeline --policy-document file://starter-policy.json
STARTER_ROLE_ARN=$(aws iam get-role --role-name $STARTER_ROLE --query Role.Arn --output text)
[ "${NEW_STARTER:-0}" = 1 ] && { echo "   waiting for IAM role to propagate..."; sleep 12; }

echo ">> 7. Starter Lambda"
cat > starter/lambda_function.py <<'EOF'
import json
import os
from urllib.parse import unquote_plus

import boto3

sfn = boto3.client("stepfunctions")
STATE_MACHINE_ARN = os.environ["STATE_MACHINE_ARN"]


def lambda_handler(event, context):
    """Triggered by SQS. Starts one Step Functions execution per uploaded image."""
    failures = []

    for record in event["Records"]:
        try:
            body = json.loads(record["body"])

            # S3 sends a test message when a notification is created - ignore it
            if body.get("Event") == "s3:TestEvent":
                print("Skipping s3:TestEvent")
                continue

            for s3_record in body.get("Records", []):
                bucket = s3_record["s3"]["bucket"]["name"]
                # S3 URL-encodes object keys in events (spaces become '+')
                key = unquote_plus(s3_record["s3"]["object"]["key"])

                resp = sfn.start_execution(
                    stateMachineArn=STATE_MACHINE_ARN,
                    input=json.dumps({"bucket": bucket, "key": key}),
                )
                print(f"Started {resp['executionArn']} for s3://{bucket}/{key}")

        except Exception as e:
            # Report only this message as failed; SQS retries it, then sends it to the DLQ
            print(f"Failed to process message {record['messageId']}: {e}")
            failures.append({"itemIdentifier": record["messageId"]})

    return {"batchItemFailures": failures}
EOF
(cd starter && rm -f ../starter.zip && python3 -m zipfile -c ../starter.zip lambda_function.py)
if aws lambda get-function --function-name imgproc-starter-fn >/dev/null 2>&1; then
  aws lambda update-function-code --function-name imgproc-starter-fn --zip-file fileb://starter.zip >/dev/null
  aws lambda wait function-updated-v2 --function-name imgproc-starter-fn
else
  for i in 1 2 3 4 5; do
    aws lambda create-function --function-name imgproc-starter-fn --runtime python3.12 --architectures x86_64 \
      --role $STARTER_ROLE_ARN --handler lambda_function.lambda_handler --zip-file fileb://starter.zip \
      --memory-size 128 --timeout 30 --environment "Variables={STATE_MACHINE_ARN=$SM_ARN}" >/dev/null && break
    echo "   role not ready yet, retrying in 10s..."; sleep 10
  done
  aws lambda wait function-active-v2 --function-name imgproc-starter-fn
fi
echo "   imgproc-starter-fn ready"

echo ">> 8. SQS trigger (event source mapping)"
EXISTING=$(aws lambda list-event-source-mappings --function-name imgproc-starter-fn --event-source-arn $QUEUE_ARN --query 'EventSourceMappings[0].UUID' --output text)
if [ "$EXISTING" = "None" ]; then
  aws lambda create-event-source-mapping --function-name imgproc-starter-fn --event-source-arn $QUEUE_ARN \
    --batch-size 10 --function-response-types ReportBatchItemFailures >/dev/null
fi
for i in $(seq 1 30); do
  STATE=$(aws lambda list-event-source-mappings --function-name imgproc-starter-fn --event-source-arn $QUEUE_ARN --query 'EventSourceMappings[0].State' --output text)
  [ "$STATE" = Enabled ] && break; sleep 3
done
echo "   trigger state: $STATE"

echo ">> 9. End-to-end test: new upload -> S3 event -> SQS -> starter -> pipeline"
aws s3 cp s3://$SRC_BUCKET/uploads/test-photo.jpg s3://$SRC_BUCKET/uploads/e2e-test.jpg >/dev/null
echo "   uploaded uploads/e2e-test.jpg, waiting for the pipeline..."
FOUND=""
for i in $(seq 1 30); do
  sleep 3
  FOUND=$(aws dynamodb scan --table-name imgproc-image-metadata --filter-expression "originalKey = :k" \
    --expression-attribute-values '{":k":{"S":"uploads/e2e-test.jpg"}}' --query 'Items[0].imageId.S' --output text)
  [ "$FOUND" != "None" ] && break
done
echo "   DynamoDB item for e2e-test.jpg: $FOUND"
echo
echo ">> Recent executions:"
aws stepfunctions list-executions --state-machine-arn $SM_ARN --max-results 5 \
  --query 'executions[].[name,status]' --output table
echo "PHASE 4 DONE"
