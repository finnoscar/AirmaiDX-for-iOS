#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
if [[ -d "$root/build/pairing-toolchain/cargo/bin" ]]; then
    export CARGO_HOME="$root/build/pairing-toolchain/cargo"
    export RUSTUP_HOME="$root/build/pairing-toolchain/rustup"
    export PATH="$CARGO_HOME/bin:$PATH"
fi
export IPHONEOS_DEPLOYMENT_TARGET=17.4
export CARGO_TARGET_DIR="$root/build/pairing-rust"
export CARGO_BUILD_JOBS=2
cd "$root/Sources/PairingNative"
cargo build --release --locked --target aarch64-apple-ios
mkdir -p "$root/build/local-pairing"
cp "$CARGO_TARGET_DIR/aarch64-apple-ios/release/libairmai_rppairing.a" "$root/build/local-pairing/"
python3 notices.py "$root/Resources/Licenses/LICENSES-device-pairing-crates.txt"
