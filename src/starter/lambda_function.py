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
