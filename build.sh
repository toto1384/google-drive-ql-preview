#!/bin/bash
# Builds "GDrive Preview.app" with only the Xcode Command Line Tools.
#   ./build.sh           build into build/
#   ./build.sh install   build, copy to /Applications, register the extension
set -euo pipefail
cd "$(dirname "$0")"

APP="build/GDrive Preview.app"
APPEX="$APP/Contents/PlugIns/GDriveQLPreview.appex"
SDK=$(xcrun --sdk macosx --show-sdk-path)
FLAGS=(-sdk "$SDK" -O -swift-version 5 -parse-as-library)

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APPEX/Contents/MacOS" build/obj

for ARCH in arm64 x86_64; do
  T="$ARCH-apple-macos13.0"
  swiftc "${FLAGS[@]}" -target "$T" -module-name GDriveQL \
    Shared/*.swift App/*.swift -o "build/obj/app-$ARCH"
  swiftc "${FLAGS[@]}" -target "$T" -module-name GDriveQLPreview -application-extension \
    Shared/*.swift Extension/*.swift -Xlinker -e -Xlinker _NSExtensionMain -o "build/obj/ext-$ARCH"
done
lipo -create build/obj/app-* -output "$APP/Contents/MacOS/GDriveQL"
lipo -create build/obj/ext-* -output "$APPEX/Contents/MacOS/GDriveQLPreview"

cp App/Info.plist "$APP/Contents/Info.plist"
cp Extension/Info.plist "$APPEX/Contents/Info.plist"

codesign --force --sign - --entitlements Extension/Extension.entitlements "$APPEX"
codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "install" ]]; then
  DEST="/Applications/GDrive Preview.app"
  pkill -x GDriveQL 2>/dev/null || true
  rm -rf "$DEST"
  cp -R "$APP" "$DEST"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"
  pluginkit -a "$DEST/Contents/PlugIns/GDriveQLPreview.appex"
  qlmanage -r >/dev/null 2>&1; qlmanage -r cache >/dev/null 2>&1
  open "$DEST"
  echo "Installed $DEST"
fi
