#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
package="${1:?pass a local MelonLoader 0.6.x Mono HDD package for compile-time references}"
sdk="${AIRMAI_DOTNET_SDK:-$root/../airmaidx-lab/runtimes/dotnet-sdk}"
csc="$(find "$sdk/sdk" -path '*/Roslyn/bincore/csc.dll' | sort | tail -1)"
loader="$package/MelonLoader/net35"
managed="$package/Sinmai_Data/Managed"
out="$root/Resources/RuntimeProbes"
mingw="$root/Engine/Madeira/toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin"
"$sdk/dotnet" "$csc" -nologo -target:library -nostdlib+ -optimize+ "-out:$out/AirmaiMobileInput.dll" \
    "-r:$managed/mscorlib.dll" "-r:$managed/System.dll" "-r:$loader/MelonLoader.dll" "-r:$loader/0Harmony.dll" \
    "$root/Tools/MobileGuest/input.cs" "$root/Tools/MobileGuest/card_prompt.cs" "$root/Tools/MobileGuest/network_status.cs" \
    "$root/Tools/MobileGuest/qr_camera.cs" "$root/Tools/MobileGuest/cabinet_led.cs"
if [[ "${2:-}" == "--input-only" ]]; then exit 0; fi
"$mingw/x86_64-w64-mingw32-clang" -O2 -Wall -Wextra -shared -static -o "$out/AirmaiMobileReader.dll" "$root/Tools/MobileGuest/reader.c"
