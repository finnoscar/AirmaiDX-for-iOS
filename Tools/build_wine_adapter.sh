#!/bin/bash
# Build only Madeira's in-process Wine/Metal adapter, without its storefront UI.
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR="$TASK_ROOT/Engine/Madeira/app/Madeira"
OUT="$TASK_ROOT/build/wine-adapter"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
mkdir -p "$OUT"
SOURCES=(WineServerBridge.m WineProcessBridge.m wine_stubs.c PrefixExtractor.c
         IOSDisplayShim.m Winios/Winios.m Winios/WiniosGL.m
         Winios/MetalBackgroundGate.m Winios/BackgroundCPUCap.c
         Winios/WiniosGamepad.c Winios/WiniosCursor.c DonorPool.m)
OBJECTS=()
for relative in "${SOURCES[@]}"; do
    object="$OUT/${relative//\//_}.o"
    extra=(-fno-objc-arc)
    [[ "$relative" != *.m ]] || extra=(-fobjc-arc)
    echo "Compiling $relative"
    xcrun --sdk iphoneos clang -arch arm64 -isysroot "$SDK" \
        -miphoneos-version-min=26.0 -O2 -fblocks "${extra[@]}" \
        -I"$VENDOR" -c "$VENDOR/$relative" -o "$object"
    OBJECTS+=("$object")
done
xcrun --sdk iphoneos libtool -static -o "$OUT/libAirmaiWineAdapter.a" "${OBJECTS[@]}"
echo "Built $OUT/libAirmaiWineAdapter.a"
