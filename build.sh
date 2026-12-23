#!/bin/bash
# Builds with swiftc directly so the minimum macOS version is set explicitly per architecture.
set -e
cd "$(dirname "$0")"
APP=ScreenLink.app
SRC="Sources/ScreenLink/main.swift Sources/ScreenLink/Wire.swift Sources/ScreenLink/Sender.swift Sources/ScreenLink/Receiver.swift Sources/ScreenLink/Icon.swift Sources/ScreenLink/Support.swift Sources/ScreenLink/Discovery.swift Sources/ScreenLink/NetCompat.swift"
HDR=Sources/ScreenLink/Bridging.h
rm -rf build $APP; mkdir -p build $APP/Contents/MacOS $APP/Contents/Frameworks/x86_64

build() {  # $1 = target triple, $2 = output, $3 = runtime rpath
  swiftc -O -swift-version 5 -target "$1" -import-objc-header $HDR $SRC \
    -framework CoreMedia -framework CoreVideo \
    -Xlinker -rpath -Xlinker "$3" -o "$2"
}
# macOS 10.10–10.14 have no Swift runtime in the OS, so the x86_64 slice loads the embedded copy.
# macOS 10.14.5+ and all arm64 systems use the runtime that ships with the OS.
build x86_64-apple-macos10.10 build/x86_64 @executable_path/../Frameworks/x86_64
build arm64-apple-macos11.0    build/arm64  @executable_path/../Frameworks/arm64

lipo -create build/x86_64 build/arm64 -o $APP/Contents/MacOS/ScreenLink

# Embed the x86_64 Swift runtime (its dylibs deploy back to macOS 10.9).
SWIFT_LIB="$(dirname "$(xcrun --find swiftc)")/../lib/swift-5.0/macosx"
cp "$SWIFT_LIB"/libswift*.dylib $APP/Contents/Frameworks/x86_64/

# Newer SDKs bind CoreMedia's C symbols to libswiftCoreMedia, which re-exports CoreMedia
# only in macOS 10.14.4+. The bundled Swift 5.0 copy does not, so on 10.10 the C symbols
# would be missing. Point the binary straight at the CoreMedia framework instead.
install_name_tool -change @rpath/libswiftCoreMedia.dylib \
  /System/Library/Frameworks/CoreMedia.framework/Versions/A/CoreMedia \
  $APP/Contents/MacOS/ScreenLink

cp Info.plist $APP/Contents/
for f in $APP/Contents/Frameworks/x86_64/*.dylib; do codesign --force --sign - "$f"; done
# A fixed designated requirement keeps the Screen Recording permission across rebuilds.
# Without it the requirement is tied to the binary hash, so each build looks like a new app
# and macOS blocks capture.
printf 'designated => identifier "com.example.screenlink"\n' > build/requirements.txt
codesign --force --sign - --requirements build/requirements.txt $APP
lipo -info $APP/Contents/MacOS/ScreenLink
for A in arm64 x86_64; do
  echo "$A:"
  otool -arch $A -l $APP/Contents/MacOS/ScreenLink | grep -A4 LC_BUILD_VERSION | grep minos || \
  otool -arch $A -l $APP/Contents/MacOS/ScreenLink | grep -A3 LC_VERSION_MIN_MACOSX | grep version
done
echo "If macOS blocks the app: xattr -cr $APP"
echo "Built $APP"
