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
