#!/bin/sh
# 下载 mihomo 内核 Apple SDK（ProjectClash/Clash release）并校验 SHA256。
# 版本与校验和固定在此，升级内核时同步改这两行。
set -eu

CORE_TAG="v1.19.35-clash.2"
CORE_SHA256="c8d615636cef555168117185d16f7dbd0771a048d033db26555117b5a311dc61"
CORE_URL="https://github.com/ProjectClash/Clash/releases/download/${CORE_TAG}/Clash.xcframework.zip"

cd "$(dirname "$0")/.."
mkdir -p Vendor .cache
ZIP=".cache/Clash.xcframework-${CORE_TAG}.zip"

if [ ! -f "$ZIP" ]; then
  echo "下载内核 SDK ${CORE_TAG} …"
  curl -fL --retry 3 -o "$ZIP" "$CORE_URL"
fi

echo "${CORE_SHA256}  ${ZIP}" | shasum -a 256 -c -

rm -rf Vendor/Clash.xcframework
unzip -q "$ZIP" -d Vendor
test -d Vendor/Clash.xcframework
echo "内核 SDK 就绪：Vendor/Clash.xcframework（${CORE_TAG}）"
ls Vendor/Clash.xcframework
