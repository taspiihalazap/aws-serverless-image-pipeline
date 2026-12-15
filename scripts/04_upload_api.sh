#!/bin/bash
# imgproc - Phase 5: API Gateway (HTTP API) + Lambda that returns a pre-signed S3 upload URL
set -euo pipefail
export AWS_DEFAULT_REGION=us-east-1
REGION=us-east-1
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
SUFFIX=${SUFFIX:-${ACCOUNT: -4}}   # bucket-name suffix (last 4 digits of the account ID by default)
SRC_BUCKET=imgproc-source-us-east-1-${SUFFIX}
FN_NAME=imgproc-presign-fn
ROLE=imgproc-presign-lambda-role
API_NAME=imgproc-api
WORK=~/imgproc-phase5
mkdir -p $WORK/presign && cd $WORK

echo ">> 1. Presign Lambda role"
cat > trust.json <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}
EOF
cat > policy.json <<EOF
{"Version":"2012-10-17","Statement":[{"Sid":"PutIntoUploadsOnly","Effect":"Allow","Action":"s3:PutObject","Resource":"arn:aws:s3:::$SRC_BUCKET/uploads/*"}]}
EOF
if ! aws iam get-role --role-name $ROLE >/dev/null 2>&1; then
  aws iam create-role --role-name $ROLE --assume-role-policy-document file://trust.json \
    --description "imgproc presign Lambda: can only create pre-signed PUT URLs for uploads/" >/dev/null
  NEW_ROLE=1
fi
aws iam attach-role-policy --role-name $ROLE --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole
aws iam put-role-policy --role-name $ROLE --policy-name imgproc-presign-access --policy-document file://policy.json
ROLE_ARN=$(aws iam get-role --role-name $ROLE --query Role.Arn --output text)
[ "${NEW_ROLE:-0}" = 1 ] && { echo "   waiting for IAM role to propagate..."; sleep 12; }

echo ">> 2. Presign Lambda"
cat > presign/lambda_function.py <<'EOF'
import json
import os
import re
import uuid

import boto3
from botocore.config import Config

s3 = boto3.client("s3", region_name=os.environ["AWS_REGION"], config=Config(signature_version="s3v4"))
SOURCE_BUCKET = os.environ["SOURCE_BUCKET"]
URL_EXPIRES_SECONDS = int(os.environ.get("URL_EXPIRES_SECONDS", "300"))
CONTENT_TYPES = {".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png"}


def response(status, body):
    return {
        "statusCode": status,
        "headers": {"Content-Type": "application/json"},
        "body": json.dumps(body),
    }


def lambda_handler(event, context):
    params = event.get("queryStringParameters") or {}
    filename = (params.get("filename") or "").strip()
    if not filename:
        return response(400, {"error": "Missing 'filename' query parameter, e.g. ?filename=photo.jpg"})

    name, ext = os.path.splitext(filename)
    ext = ext.lower()
    if ext == ".jpeg":
        ext = ".jpg"  # S3 event notifications only match .jpg and .png
    if ext not in CONTENT_TYPES:
        return response(400, {"error": "Only .jpg, .jpeg and .png files are allowed"})

    # Keep only safe characters and add a unique prefix so uploads never overwrite each other
    safe_name = re.sub(r"[^A-Za-z0-9_-]", "-", name)[:50] or "image"
    key = f"uploads/{uuid.uuid4().hex[:12]}-{safe_name}{ext}"
    content_type = CONTENT_TYPES[ext]

    upload_url = s3.generate_presigned_url(
        "put_object",
        Params={"Bucket": SOURCE_BUCKET, "Key": key, "ContentType": content_type},
        ExpiresIn=URL_EXPIRES_SECONDS,
        HttpMethod="PUT",
    )

    return response(200, {
        "uploadUrl": upload_url,
        "key": key,
        "method": "PUT",
        "contentType": content_type,
        "expiresInSeconds": URL_EXPIRES_SECONDS,
    })
EOF
(cd presign && rm -f ../presign.zip && python3 -m zipfile -c ../presign.zip lambda_function.py)
ENV="Variables={SOURCE_BUCKET=$SRC_BUCKET,URL_EXPIRES_SECONDS=300}"
if aws lambda get-function --function-name $FN_NAME >/dev/null 2>&1; then
  aws lambda update-function-code --function-name $FN_NAME --zip-file fileb://presign.zip >/dev/null
  aws lambda wait function-updated-v2 --function-name $FN_NAME
  aws lambda update-function-configuration --function-name $FN_NAME --environment "$ENV" >/dev/null
  aws lambda wait function-updated-v2 --function-name $FN_NAME
else
  for i in 1 2 3 4 5; do
    aws lambda create-function --function-name $FN_NAME --runtime python3.12 --architectures x86_64 \
      --role $ROLE_ARN --handler lambda_function.lambda_handler --zip-file fileb://presign.zip \
      --memory-size 128 --timeout 10 --environment "$ENV" >/dev/null && break
    echo "   role not ready yet, retrying in 10s..."; sleep 10
  done
  aws lambda wait function-active-v2 --function-name $FN_NAME
fi
FN_ARN=$(aws lambda get-function --function-name $FN_NAME --query Configuration.FunctionArn --output text)
echo "   $FN_ARN"

echo ">> 3. HTTP API: GET /upload-url"
API_ID=$(aws apigatewayv2 get-apis --query "Items[?Name=='$API_NAME'].ApiId | [0]" --output text)
if [ "$API_ID" = "None" ]; then
  API_ID=$(aws apigatewayv2 create-api --name $API_NAME --protocol-type HTTP \
    --description "imgproc - returns pre-signed S3 upload URLs" \
    --cors-configuration '{"AllowOrigins":["*"],"AllowMethods":["GET","OPTIONS"],"AllowHeaders":["content-type"],"MaxAge":300}' \
    --query ApiId --output text)
fi
INTEG_ID=$(aws apigatewayv2 get-integrations --api-id $API_ID --query "Items[?IntegrationUri=='$FN_ARN'].IntegrationId | [0]" --output text)
if [ "$INTEG_ID" = "None" ]; then
  INTEG_ID=$(aws apigatewayv2 create-integration --api-id $API_ID --integration-type AWS_PROXY \
    --integration-uri $FN_ARN --payload-format-version 2.0 --query IntegrationId --output text)
fi
ROUTE_ID=$(aws apigatewayv2 get-routes --api-id $API_ID --query "Items[?RouteKey=='GET /upload-url'].RouteId | [0]" --output text)
if [ "$ROUTE_ID" = "None" ]; then
  aws apigatewayv2 create-route --api-id $API_ID --route-key "GET /upload-url" --target integrations/$INTEG_ID >/dev/null
fi
if ! aws apigatewayv2 get-stage --api-id $API_ID --stage-name '$default' >/dev/null 2>&1; then
  aws apigatewayv2 create-stage --api-id $API_ID --stage-name '$default' --auto-deploy \
    --default-route-settings ThrottlingBurstLimit=20,ThrottlingRateLimit=10 >/dev/null
fi
aws lambda add-permission --function-name $FN_NAME --statement-id apigateway-upload-url \
  --action lambda:InvokeFunction --principal apigateway.amazonaws.com \
  --source-arn "arn:aws:execute-api:$REGION:$ACCOUNT:$API_ID/*/GET/upload-url" >/dev/null 2>&1 || true
API_URL="https://$API_ID.execute-api.$REGION.amazonaws.com"
echo "   API endpoint: $API_URL/upload-url"

echo ">> 4. S3 CORS on the source bucket (so a web page can PUT with the pre-signed URL)"
cat > cors.json <<'EOF'
{"CORSRules":[{"AllowedOrigins":["*"],"AllowedMethods":["PUT"],"AllowedHeaders":["*"],"ExposeHeaders":["ETag"],"MaxAgeSeconds":3000}]}
EOF
aws s3api put-bucket-cors --bucket $SRC_BUCKET --cors-configuration file://cors.json
echo "   CORS set"

echo ">> 5. Tests"
sleep 3
echo "   a) invalid file type:"
curl -s -w "   -> HTTP %{http_code}\n" "$API_URL/upload-url?filename=notes.pdf"; echo
echo "   b) request an upload URL for 'My Holiday Photo.JPG':"
curl -s "$API_URL/upload-url?filename=My%20Holiday%20Photo.JPG" > presign-response.json
python3 -c "import json;d=json.load(open('presign-response.json'));print('      key:',d['key']);print('      contentType:',d['contentType']);print('      url:',d['uploadUrl'][:90]+'...')"
KEY=$(python3 -c "import json;print(json.load(open('presign-response.json'))['key'])")
URL=$(python3 -c "import json;print(json.load(open('presign-response.json'))['uploadUrl'])")
CT=$(python3 -c "import json;print(json.load(open('presign-response.json'))['contentType'])")
echo "   c) upload with the pre-signed URL (no AWS credentials used):"
aws s3 cp s3://$SRC_BUCKET/uploads/test-photo.jpg /tmp/imgproc-local.jpg >/dev/null
curl -s -o /dev/null -w "      PUT -> HTTP %{http_code}\n" -X PUT -H "Content-Type: $CT" --upload-file /tmp/imgproc-local.jpg "$URL"
echo "   d) waiting for the pipeline to process $KEY ..."
FOUND=None
for i in $(seq 1 30); do
  sleep 3
  FOUND=$(aws dynamodb scan --table-name imgproc-image-metadata --filter-expression "originalKey = :k" \
    --expression-attribute-values "{\":k\":{\"S\":\"$KEY\"}}" --query 'Items[0].status.S' --output text)
  [ "$FOUND" != "None" ] && break
done
echo "      DynamoDB status for $KEY: $FOUND"
echo
echo "API endpoint: $API_URL/upload-url?filename=<name>.jpg"
echo "PHASE 5 DONE"
