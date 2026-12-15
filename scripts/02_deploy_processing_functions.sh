#!/bin/bash
# imgproc - deploy remaining Lambda functions (resize, watermark, store-metadata)
# and test the whole chain. Run in AWS CloudShell (us-east-1).
set -euo pipefail

REGION=us-east-1
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
SUFFIX=${SUFFIX:-${ACCOUNT: -4}}   # bucket-name suffix (last 4 digits of the account ID by default)
ROLE_ARN=arn:aws:iam::${ACCOUNT}:role/imgproc-processing-lambda-role
LAYER_ARN=arn:aws:lambda:${REGION}:${ACCOUNT}:layer:imgproc-pillow-layer:1
SRC_BUCKET=imgproc-source-us-east-1-${SUFFIX}
DEST_BUCKET=imgproc-processed-us-east-1-${SUFFIX}
TABLE=imgproc-image-metadata
export AWS_DEFAULT_REGION=$REGION

WORK=~/imgproc-functions
mkdir -p $WORK/resize $WORK/watermark $WORK/store
cd $WORK

# ---------- code: resize ----------
cat > resize/lambda_function.py <<'EOF'
import io
import os
import boto3
from PIL import Image, ImageOps

s3 = boto3.client("s3")
DEST_BUCKET = os.environ["DEST_BUCKET"]
SIZES = {"thumbnails": 200, "medium": 800}


def lambda_handler(event, context):
    body = s3.get_object(Bucket=event["bucket"], Key=event["key"])["Body"].read()
    img = ImageOps.exif_transpose(Image.open(io.BytesIO(body))).convert("RGB")

    for folder, max_px in SIZES.items():
        resized = img.copy()
        resized.thumbnail((max_px, max_px))  # keeps aspect ratio

        buf = io.BytesIO()
        resized.save(buf, format="JPEG", quality=85, optimize=True)
        buf.seek(0)

        out_key = f"{folder}/{event['imageId']}.jpg"
        s3.put_object(Bucket=DEST_BUCKET, Key=out_key, Body=buf, ContentType="image/jpeg")

    event["thumbnailKey"] = f"thumbnails/{event['imageId']}.jpg"
    event["mediumKey"] = f"medium/{event['imageId']}.jpg"
    return event
EOF

# ---------- code: watermark ----------
cat > watermark/lambda_function.py <<'EOF'
import io
import os
import boto3
from PIL import Image, ImageDraw, ImageFont, ImageOps

s3 = boto3.client("s3")
DEST_BUCKET = os.environ["DEST_BUCKET"]
WATERMARK_TEXT = os.environ.get("WATERMARK_TEXT", "© imgproc")


def lambda_handler(event, context):
    body = s3.get_object(Bucket=event["bucket"], Key=event["key"])["Body"].read()
    img = ImageOps.exif_transpose(Image.open(io.BytesIO(body))).convert("RGBA")

    # Font size scales with the image width
    font_size = max(16, img.width // 25)
    font = ImageFont.load_default(size=font_size)

    # Draw semi-transparent text on a separate layer, bottom-right corner
    overlay = Image.new("RGBA", img.size, (0, 0, 0, 0))
    draw = ImageDraw.Draw(overlay)
    left, top, right, bottom = draw.textbbox((0, 0), WATERMARK_TEXT, font=font)
    x = img.width - (right - left) - font_size
    y = img.height - (bottom - top) - font_size
    draw.text((x, y), WATERMARK_TEXT, font=font, fill=(255, 255, 255, 160))

    result = Image.alpha_composite(img, overlay).convert("RGB")

    buf = io.BytesIO()
    result.save(buf, format="JPEG", quality=90)
    buf.seek(0)

    out_key = f"full/{event['imageId']}.jpg"
    s3.put_object(Bucket=DEST_BUCKET, Key=out_key, Body=buf, ContentType="image/jpeg")

    event["watermarkedKey"] = out_key
    return event
EOF

# ---------- code: store-metadata ----------
cat > store/lambda_function.py <<'EOF'
import os
from datetime import datetime, timezone
import boto3

table = boto3.resource("dynamodb").Table(os.environ["TABLE_NAME"])


def lambda_handler(event, context):
    item = {
        "imageId": event["imageId"],
        "sourceBucket": event["bucket"],
        "originalKey": event["key"],
        "format": event["format"],
        "width": event["width"],
        "height": event["height"],
        "sizeBytes": event["sizeBytes"],
        "thumbnailKey": event["thumbnailKey"],
        "mediumKey": event["mediumKey"],
        "watermarkedKey": event["watermarkedKey"],
        "status": "COMPLETED",
        "processedAt": datetime.now(timezone.utc).isoformat(),
    }
    table.put_item(Item=item)
    return item
EOF

# ---------- deploy helper ----------
# usage: deploy <function-name> <code-dir> <env-vars> [layer-arn]
deploy() {
  local name=$1 dir=$2 envvars=$3 layer=${4:-}
  local layer_args=()
  [ -n "$layer" ] && layer_args=(--layers "$layer")

  (cd "$dir" && rm -f ../$name.zip && python3 -m zipfile -c ../$name.zip lambda_function.py)

  if aws lambda get-function --function-name "$name" >/dev/null 2>&1; then
    echo ">> Updating $name"
    aws lambda update-function-code --function-name "$name" --zip-file fileb://$name.zip >/dev/null
    aws lambda wait function-updated-v2 --function-name "$name"
    aws lambda update-function-configuration --function-name "$name" \
      --role "$ROLE_ARN" --runtime python3.12 --handler lambda_function.lambda_handler \
      --memory-size 512 --timeout 30 "${layer_args[@]}" --environment "$envvars" >/dev/null
    aws lambda wait function-updated-v2 --function-name "$name"
  else
    echo ">> Creating $name"
    aws lambda create-function --function-name "$name" \
      --runtime python3.12 --architectures x86_64 --role "$ROLE_ARN" \
      --handler lambda_function.lambda_handler --zip-file fileb://$name.zip \
      --memory-size 512 --timeout 30 "${layer_args[@]}" --environment "$envvars" >/dev/null
    aws lambda wait function-active-v2 --function-name "$name"
  fi
  echo "   $name is ready"
}

deploy imgproc-resize-fn         resize    "Variables={DEST_BUCKET=$DEST_BUCKET}" "$LAYER_ARN"
deploy imgproc-watermark-fn      watermark "Variables={DEST_BUCKET=$DEST_BUCKET}" "$LAYER_ARN"
deploy imgproc-store-metadata-fn store     "Variables={TABLE_NAME=$TABLE}"

# ---------- test the whole chain ----------
invoke() {
  local name=$1 payload=$2 out=$3
  local meta
  meta=$(aws lambda invoke --function-name "$name" --payload "$payload" "$out")
  if echo "$meta" | grep -q FunctionError; then
    echo "ERROR: $name FAILED:"; cat "$out"; echo; exit 1
  fi
  echo "   $name OK"
}

echo ">> Testing the chain with uploads/test-photo.jpg"
echo "{\"bucket\":\"$SRC_BUCKET\",\"key\":\"uploads/test-photo.jpg\"}" > in.json
invoke imgproc-validate-fn       fileb://in.json 1-validate.json
invoke imgproc-resize-fn         fileb://1-validate.json 2-resize.json
invoke imgproc-watermark-fn      fileb://2-resize.json 3-watermark.json
invoke imgproc-store-metadata-fn fileb://3-watermark.json 4-store.json

echo
echo ">> Final item written to DynamoDB:"
python3 -m json.tool 4-store.json
echo
echo ">> Files in $DEST_BUCKET:"
aws s3 ls s3://$DEST_BUCKET --recursive
echo
echo "DONE - all 4 functions work."
