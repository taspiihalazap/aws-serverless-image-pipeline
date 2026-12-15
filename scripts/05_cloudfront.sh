#!/bin/bash
# imgproc - Phase 6: CloudFront distribution (OAC) in front of the processed bucket
set -euo pipefail
export AWS_DEFAULT_REGION=us-east-1
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
SUFFIX=${SUFFIX:-${ACCOUNT: -4}}   # bucket-name suffix (last 4 digits of the account ID by default)
BUCKET=imgproc-processed-us-east-1-${SUFFIX}
OAC_NAME=imgproc-processed-oac
COMMENT="imgproc - processed images"
WORK=~/imgproc-phase6
mkdir -p $WORK && cd $WORK

echo ">> 1. Origin Access Control"
OAC_ID=$(aws cloudfront list-origin-access-controls --query "OriginAccessControlList.Items[?Name=='$OAC_NAME'].Id | [0]" --output text)
if [ "$OAC_ID" = "None" ] || [ -z "$OAC_ID" ]; then
  OAC_ID=$(aws cloudfront create-origin-access-control --origin-access-control-config \
    "Name=$OAC_NAME,Description=imgproc processed bucket,SigningProtocol=sigv4,SigningBehavior=always,OriginAccessControlOriginType=s3" \
    --query OriginAccessControl.Id --output text)
fi
echo "   OAC: $OAC_ID"

echo ">> 2. CloudFront distribution"
DIST_ID=$(aws cloudfront list-distributions --query "DistributionList.Items[?Comment=='$COMMENT'].Id | [0]" --output text)
if [ "$DIST_ID" = "None" ] || [ -z "$DIST_ID" ]; then
  cat > dist.json <<EOF
{
  "CallerReference": "imgproc-$(date +%s)",
  "Comment": "$COMMENT",
  "Enabled": true,
  "PriceClass": "PriceClass_100",
  "HttpVersion": "http2and3",
  "IsIPV6Enabled": true,
  "Origins": {
    "Quantity": 1,
    "Items": [{
      "Id": "imgproc-processed-s3",
      "DomainName": "$BUCKET.s3.us-east-1.amazonaws.com",
      "OriginAccessControlId": "$OAC_ID",
      "S3OriginConfig": { "OriginAccessIdentity": "" }
    }]
  },
  "DefaultCacheBehavior": {
    "TargetOriginId": "imgproc-processed-s3",
    "ViewerProtocolPolicy": "redirect-to-https",
    "CachePolicyId": "658327ea-f89d-4fab-a63d-7e88639e58f6",
    "Compress": true,
    "AllowedMethods": {
      "Quantity": 2, "Items": ["GET", "HEAD"],
      "CachedMethods": { "Quantity": 2, "Items": ["GET", "HEAD"] }
    }
  }
}
EOF
  DIST_ID=$(aws cloudfront create-distribution --distribution-config file://dist.json --query Distribution.Id --output text)
fi
DOMAIN=$(aws cloudfront get-distribution --id $DIST_ID --query Distribution.DomainName --output text)
DIST_ARN=arn:aws:cloudfront::$ACCOUNT:distribution/$DIST_ID
echo "   Distribution: $DIST_ID  ->  https://$DOMAIN"

echo ">> 3. Bucket policy: only this distribution can read the processed bucket"
if aws s3api get-bucket-policy --bucket $BUCKET --query Policy --output text > existing-policy.json 2>/dev/null; then
  if ! grep -q "$DIST_ID" existing-policy.json; then
    echo "   !! $BUCKET already has a bucket policy - not overwriting it. Review existing-policy.json"; exit 1
  fi
  echo "   policy already allows this distribution"
else
  cat > bucket-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Sid": "AllowCloudFrontOACReadOnly",
    "Effect": "Allow",
    "Principal": { "Service": "cloudfront.amazonaws.com" },
    "Action": "s3:GetObject",
    "Resource": "arn:aws:s3:::$BUCKET/*",
    "Condition": { "StringEquals": { "AWS:SourceArn": "$DIST_ARN" } }
  }]
}
EOF
  aws s3api put-bucket-policy --bucket $BUCKET --policy file://bucket-policy.json
  echo "   bucket policy set"
fi

echo ">> 4. Waiting for the distribution to deploy (usually 3-10 minutes)..."
for i in $(seq 1 60); do
  STATUS=$(aws cloudfront get-distribution --id $DIST_ID --query Distribution.Status --output text)
  [ "$STATUS" = "Deployed" ] && break
  printf "   [%02d] status: %s\n" "$i" "$STATUS"; sleep 20
done
echo "   status: $STATUS"

echo ">> 5. Tests"
read THUMB FULL <<< $(aws dynamodb scan --table-name imgproc-image-metadata --filter-expression "originalKey = :k" \
  --expression-attribute-values '{":k":{"S":"uploads/e2e-test.jpg"}}' --query 'Items[0].[thumbnailKey.S,watermarkedKey.S]' --output text)
echo "   a) direct S3 URL (must be blocked):"
curl -s -o /dev/null -w "      https://$BUCKET.s3.amazonaws.com/$THUMB -> HTTP %{http_code}\n" "https://$BUCKET.s3.amazonaws.com/$THUMB"
echo "   b) through CloudFront (1st request = Miss, 2nd = Hit):"
for n in 1 2; do
  curl -s -o /dev/null -D h.txt "https://$DOMAIN/$THUMB"
  CODE=$(head -1 h.txt | tr -d '\r'); CACHE=$(grep -i '^x-cache' h.txt | tr -d '\r' || true)
  echo "      request $n: $CODE | $CACHE"
done
echo "   c) http:// is redirected to https://"
curl -s -o /dev/null -w "      http://$DOMAIN/$THUMB -> HTTP %{http_code}\n" "http://$DOMAIN/$THUMB"
echo
echo "Thumbnail:   https://$DOMAIN/$THUMB"
echo "Watermarked: https://$DOMAIN/$FULL"
echo "PHASE 6 DONE"
