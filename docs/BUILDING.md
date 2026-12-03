# Build AirmaiDX for iOS

Open `AirmaiDXPersonal.xcodeproj` for the LocalDevVPN variant. Set your own
development team and identifiers to install a signed build on a device.

## Core tests and translations

With Xcode and Python 3.11 or later installed:

```sh
swift test --jobs 2
python3 Tools/verify_localization.py
```

These checks do not require device signing or a game installation. The
checked-in chart preview and companion bridge sources are self-contained.
The optional `--sync-workspace-sources` flag updates those files from the
maintainer's multi-project workspace.

## Device build

1. Run `python3 Tools/prepare_runtime_sources.py`. It checks out the pinned
   runtime dependencies and applies the local source patches.
2. Set up the iOS toolchains and build FEX, the Wine Unix-side libraries,
   DXMT, FFmpeg and the TLS libraries. See [Madeira's build guide at the
   pinned revision](https://github.com/willfaust/Madeira/blob/5fda6a0e9543e5de1df010aff35748ab913fd0d9/docs/BUILDING.md).
   The Xcode project references these native library paths.
3. Install Rust 1.96 or later and build the pairing library and Wine adapter:

   ```sh
   rustup target add aarch64-apple-ios
   bash Tools/build_device_pairing.sh
   bash Tools/build_wine_adapter.sh
   ```

4. To use the exact resources from Build 26, download the IPA from Releases.
   The staging command verifies its SHA-256 and extracts only the generated
   runtime resources. Rebuild changed runtime resources using the pinned
   runtime's build guide and the scripts in [Tools](../Tools). Building the
   managed adapter requires compatible local reference assemblies.

   ```sh
   python3 Tools/stage_release_resources.py /path/to/AirmaiDX-0.1.0-build26-LocalDevVPN-SelfSign.ipa
   python3 Tools/generate_xcode_project.py --wine-runtime --personal-team --use-release-resources
   ```

5. Build an unsigned Release app for inspection and export:

   ```sh
   xcodebuild -project AirmaiDXPersonal.xcodeproj -scheme 'AirmaiDX iOS Runtime' \
     -configuration Release -destination generic/platform=iOS -jobs 2 \
     -derivedDataPath build/DeviceRelease COMPILER_INDEX_STORE_ENABLE=NO \
     CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
   ```

Build 26 was compiled with the iPhoneOS 27.1 SDK and a deployment target of
iOS/iPadOS 26. See the [runtime source references](RUNTIME-SOURCES.md) for
pinned revisions and downstream patches.
