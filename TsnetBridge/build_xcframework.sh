#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="$PROJECT_ROOT/Frameworks"
BUILD_TMP="$SCRIPT_DIR/.build-ios"

export PATH="/opt/homebrew/bin:$PATH"

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
CLANG="$(xcrun --sdk iphoneos --find clang)"

rm -rf "$BUILD_TMP"
mkdir -p "$BUILD_TMP/headers" "$OUT_DIR"

cd "$SCRIPT_DIR"

echo "==> Building libtsnetbridge.a for iOS arm64..."
CGO_ENABLED=1 \
GOOS=ios \
GOARCH=arm64 \
CC="$CLANG -arch arm64 -isysroot $SDK_PATH -miphoneos-version-min=18.0 -fembed-bitcode=off" \
CGO_CFLAGS="-arch arm64 -isysroot $SDK_PATH -miphoneos-version-min=18.0" \
CGO_LDFLAGS="-arch arm64 -isysroot $SDK_PATH -miphoneos-version-min=18.0" \
go build -v -trimpath -ldflags="-s -w" -buildmode=c-archive -o "$BUILD_TMP/libtsnetbridge.a" .

cp "$BUILD_TMP/libtsnetbridge.h" "$BUILD_TMP/headers/libtsnetbridge.h"

cat > "$BUILD_TMP/headers/module.modulemap" << 'EOF'
module TsnetBridge {
    header "libtsnetbridge.h"
    export *
}
EOF

rm -rf "$OUT_DIR/TsnetBridge.xcframework"
xcodebuild -create-xcframework \
    -library "$BUILD_TMP/libtsnetbridge.a" \
    -headers "$BUILD_TMP/headers" \
    -output "$OUT_DIR/TsnetBridge.xcframework"

echo "==> Done: $OUT_DIR/TsnetBridge.xcframework"
ls -lh "$OUT_DIR/TsnetBridge.xcframework/ios-arm64/libtsnetbridge.a"
