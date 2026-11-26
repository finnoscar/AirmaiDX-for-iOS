#!/bin/bash
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MINGW="$TASK_ROOT/Engine/Madeira/toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin"
OUT="$TASK_ROOT/Resources/RuntimeProbes"
mkdir -p "$OUT"
for arch in aarch64 x86_64; do
    "$MINGW/$arch-w64-mingw32-clang" -O2 -static \
        "$TASK_ROOT/Tools/Probes/windows_probe.c" -o "$OUT/windows-probe-$arch.exe"
    "$MINGW/$arch-w64-mingw32-clang" -O2 -static \
        "$TASK_ROOT/Tools/Probes/windows_chain_probe.c" -o "$OUT/windows-chain-$arch.exe"
done
"$MINGW/x86_64-w64-mingw32-clang" -O2 -static -shared \
    "$TASK_ROOT/Tools/Probes/windows_tls_probe.c" -o "$OUT/windows-tls-x86_64.dll"
"$MINGW/x86_64-w64-mingw32-clang" -O2 -static -shared \
    "$TASK_ROOT/Tools/Probes/mono_diagnostic.c" -o "$OUT/AirmaiMonoDiagnostic.dll"
"$MINGW/x86_64-w64-mingw32-clang++" -O2 -static \
    "$TASK_ROOT/Tools/Probes/windows_graphics_probe.cpp" -ld3d11 -ldxgi -ldxguid -luser32 \
    -o "$OUT/windows-graphics-x86_64.exe"
"$MINGW/x86_64-w64-mingw32-clang" -O2 -ffreestanding -fno-builtin -nostdlib \
    "$TASK_ROOT/Tools/Probes/game_launcher.c" -lkernel32 \
    -Wl,--entry,WinMainCRTStartup -Wl,--subsystem,windows -o "$OUT/AirmaiGameLauncher.exe"
shasum -a 256 "$OUT/"*.exe > "$TASK_ROOT/build/windows-probes.sha256"
