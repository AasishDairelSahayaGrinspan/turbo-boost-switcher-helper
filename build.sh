#!/bin/bash
#
# Builds Turbo Boost Switcher (with the privileged helper) and packages it.
#
#   ./build.sh            -> Release build + zip
#   ./build.sh Debug      -> Debug build
#
# Output:
#   dist/Turbo Boost Switcher Helper/Turbo Boost Switcher.app
#   dist/Turbo Boost Switcher Helper/tbswitcher_resources/
#   Turbo-Boost-Switcher-Helper.zip
#
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${1:-Release}"
APP_NAME="Turbo Boost Switcher"
HELPER_NAME="tbswitcher-helper"
BUNDLE_NAME="Turbo Boost Switcher Helper"

BUILD_DIR="$PWD/build"
DIST_DIR="$PWD/dist/$BUNDLE_NAME"
ZIP="$PWD/Turbo-Boost-Switcher-Helper.zip"

rm -rf "$BUILD_DIR" "$PWD/dist" "$ZIP"
mkdir -p "$BUILD_DIR" "$DIST_DIR"

echo "==> Compiling privileged helper"
clang -O2 -Wall -Wextra -Wno-unused-parameter \
      -arch x86_64 -arch arm64 \
      -mmacosx-version-min=10.13 \
      -framework CoreFoundation -framework IOKit \
      -o "$BUILD_DIR/$HELPER_NAME" Helper/tbswitcher-helper.c
codesign --force --sign - "$BUILD_DIR/$HELPER_NAME"

echo "==> Compiling application"
if ! xcodebuild -project "Turbo Boost Switcher.xcodeproj" \
                -target "$APP_NAME" \
                -configuration "$CONFIG" \
                SYMROOT="$BUILD_DIR" \
                CODE_SIGNING_ALLOWED=NO \
                MACOSX_DEPLOYMENT_TARGET=10.13 \
                build > "$BUILD_DIR/xcodebuild.log" 2>&1; then
    tail -40 "$BUILD_DIR/xcodebuild.log"
    echo "build failed, full log: $BUILD_DIR/xcodebuild.log" >&2
    exit 1
fi

echo "==> Packaging"
cp -R "$BUILD_DIR/$CONFIG/$APP_NAME.app" "$DIST_DIR/"
cp -R "$BUILD_DIR/$CONFIG/tbswitcher_resources" "$DIST_DIR/"

RESOURCES="$DIST_DIR/$APP_NAME.app/Contents/Resources"
install -m 0755 "$BUILD_DIR/$HELPER_NAME" "$RESOURCES/$HELPER_NAME"
install -m 0755 Helper/install-helper.sh "$RESOURCES/install-helper.sh"

# Ad-hoc signature: enough to run on this Mac. Distributing to other Macs
# still needs a Developer ID + notarization.
codesign --force --sign - "$DIST_DIR/$APP_NAME.app"

echo "==> Creating zip"
( cd "$PWD/dist" && ditto -c -k --sequesterRsrc --keepParent "$BUNDLE_NAME" "$ZIP" )

echo
echo "Built:"
echo "  $DIST_DIR/$APP_NAME.app"
echo "  $ZIP"
echo
echo "Install by replacing /Applications/Turbo Boost Switcher.app (and"
echo "/Applications/tbswitcher_resources) with the ones from dist/."
