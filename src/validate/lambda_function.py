import io
import uuid
import boto3
from PIL import Image

s3 = boto3.client("s3")
ALLOWED_FORMATS = {"JPEG", "PNG"}
MAX_SIZE_BYTES = 10 * 1024 * 1024  # 10 MB


class ValidationError(Exception):
    pass


def lambda_handler(event, context):
    bucket = event["bucket"]
    key = event["key"]

    # 1) Check file size without downloading it
    head = s3.head_object(Bucket=bucket, Key=key)
    size = head["ContentLength"]
    if size > MAX_SIZE_BYTES:
        raise ValidationError(f"File too large: {size} bytes")

    # 2) Make sure it is a real, non-corrupted image
    body = s3.get_object(Bucket=bucket, Key=key)["Body"].read()
    try:
        with Image.open(io.BytesIO(body)) as img:
            img.verify()
        with Image.open(io.BytesIO(body)) as img:
            fmt = img.format
            width, height = img.size
    except Exception as e:
        raise ValidationError(f"Not a valid image: {e}")

    if fmt not in ALLOWED_FORMATS:
        raise ValidationError(f"Unsupported format: {fmt}")

    return {
        "bucket": bucket,
        "key": key,
        "imageId": str(uuid.uuid4()),
        "format": fmt,
        "width": width,
        "height": height,
        "sizeBytes": size,
    }
