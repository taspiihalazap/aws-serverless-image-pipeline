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
