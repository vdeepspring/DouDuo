#!/bin/bash
# Build the local, dependency-free Go SDK for iOS and Apple Silicon simulators.
set -euo pipefail
cd "$(dirname "$0")/../Vendor/OpenDy"
out="$PWD/../../build/opendy"
mkdir -p "$out/headers"
export GOCACHE="$out/cache" GOWORK=off CGO_ENABLED=1 GOOS=ios GOARCH=arm64
cat > "$out/headers/DDOpenDy.h" <<'HEADER'
// The returned string belongs to the caller and must be released with free().
char *DDOpenDyRequest(const char *profile, const char *generation, const char *cookies,
                      const char *action, const char *id);
// What the calls since the last read answered, as JSON. Also released with free().
char *DDOpenDyTrace(void);
HEADER
cat > "$out/headers/module.modulemap" <<'MODULE'
module DDOpenDy {
    header "DDOpenDy.h"
    link "resolv"
    link framework "Security"
    link framework "CoreFoundation"
    export *
}
MODULE
args=()
for sdk in iphoneos iphonesimulator; do
    target=arm64-apple-ios27.1
    if [[ "$sdk" == iphonesimulator ]]; then target+="-simulator"; fi
    flags="-target $target -isysroot $(xcrun --sdk "$sdk" --show-sdk-path)"
    lib="$out/$sdk/libDDOpenDy.a"
    mkdir -p "$out/$sdk"
    CC="$(xcrun --sdk "$sdk" --find clang)" CGO_CFLAGS="$flags" CGO_LDFLAGS="$flags" \
        go build -trimpath -buildvcs=false -buildmode=c-archive -ldflags="-s -w" -o "$lib" ./bridge
    args+=(-library "$lib" -headers "$out/headers")
done
stage=$(mktemp -d "$out/stage.XXXXXX")
xcodebuild -create-xcframework "${args[@]}" -output "$stage/DDOpenDy.xcframework"
if [[ -d DDOpenDy.xcframework ]]; then mv DDOpenDy.xcframework "$stage/previous"; fi
mv "$stage/DDOpenDy.xcframework" .
