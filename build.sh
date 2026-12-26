#!/usr/bin/env bash
set -euo pipefail

if ! command -v xcodegen >/dev/null 2>&1; then
  brew install xcodegen
fi

xcodegen generate

xcodebuild \
  -project HopAm.xcodeproj \
  -scheme HopAm \
  -configuration Release \
  -sdk iphoneos \
  -archivePath build/HopAm.xcarchive \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  archive

mkdir -p build/ipa/Payload
cp -R build/HopAm.xcarchive/Products/Applications/HopAm.app build/ipa/Payload/
(cd build/ipa && zip -qry ../../HopAm.ipa Payload)
