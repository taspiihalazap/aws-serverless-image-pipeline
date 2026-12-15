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
