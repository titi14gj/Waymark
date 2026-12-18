#!/bin/bash
set -eu
cd "$(dirname "$0")"
(cd Rust/RelocDeviceBridge && IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo build --locked --release --target aarch64-apple-ios)
xcodebuild -project Reloc.xcodeproj -scheme Reloc -configuration Release -destination 'generic/platform=iOS' -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/Payload"
ditto build/Build/Products/Release-iphoneos/Reloc.app "$stage/Payload/Reloc.app"
python3 bundle-ddi.py "$stage/Payload/Reloc.app/DDI"
(cd "$stage" && /usr/bin/zip -qry Waymark.ipa Payload)
cp "$stage/Waymark.ipa" .
