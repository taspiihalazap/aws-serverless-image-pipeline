#!/bin/bash
# imgproc - build the Pillow Lambda Layer for Python 3.12 / x86_64 and publish it.
# Run in AWS CloudShell (Amazon Linux), not on Windows/macOS: the wheel must match the Lambda runtime.
set -euo pipefail
export AWS_DEFAULT_REGION=us-east-1
mkdir -p ~/pillow-layer && cd ~/pillow-layer
rm -rf python pillow-layer.zip
pip3 install pillow --target python/ --platform manylinux2014_x86_64 --only-binary=:all: --python-version 3.12
python3 -m zipfile -c pillow-layer.zip python/
aws lambda publish-layer-version --layer-name imgproc-pillow-layer \
  --description "Pillow for image processing" --zip-file fileb://pillow-layer.zip \
  --compatible-runtimes python3.12 --compatible-architectures x86_64 \
  --query LayerVersionArn --output text
