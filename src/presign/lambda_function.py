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
