# AirmaiDX for iOS

<img src="docs/assets/airmaidx-ios-icon.png" alt="AirmaiDX app icon" width="120" height="120">

AirmaiDX is a launcher for compatible local rhythm-game installations on iPhone and iPad. Import a folder you already have, choose how it appears on your screen, and play using touch controls. The app keeps an editable copy of each imported installation so you can switch versions and save settings separately.

[Releases](https://github.com/finnoscar/AirmaiDX-for-iOS/releases) · [Installation](#install) · [Troubleshooting](#troubleshooting)

## What you can do

- **Manage a local library.** Choose an extracted game folder in Files. AirmaiDX checks the folder and creates an in-app copy. Switch between imported copies, keep separate settings, and remove copies from the library when you need space.
- **Set up your display.** Adjust the output display, fullscreen behavior, aspect ratio, render resolution, and frame rate. The app adapts its layout to iPhone, iPad, and iPhone Duo. Lower the render settings if a session stutters or runs short on memory.
- **Play with touch.** Use the on-screen playfield and touch test. Adjust the contact radius and outer ring separately. Touch assistance covers the sensor areas under each contact and fills gaps when a quick slide crosses several areas between samples.
- **Browse and edit charts.** Search the local chart library, filter the results, preview supported charts with timing sounds, and import or edit compatible chart data. Configuration files can be edited in a form or as text. Changes apply to the selected copy.
- **Read cards and scan codes.** Use the Airmai Card companion for supported cards, or the device camera when the imported installation offers QR sign-in.
- **See where startup stops.** Follow startup stages and export a diagnostic report from Help & Diagnostics. The interface is available in English, Simplified Chinese, and Japanese.

## Install

### Requirements

| Item | What you need |
| --- | --- |
| Device | An iPhone or iPad running iOS or iPadOS 26.0 or later. Performance depends on the device and the imported installation. |
| App signing | The Personal IPA from [Releases](https://github.com/finnoscar/AirmaiDX-for-iOS/releases), re-signed with a development profile that permits debugging. Keep the embedded JIT helper when re-signing. |
| Runtime setup | Airmai Card with Data Transfer enabled and a device pairing. Pairing directly on the device requires iOS or iPadOS 27 or later. |
| Local files | A compatible installation that you are authorized to use, extracted to a folder in Files. Leave space for both the extracted files and the managed copy. |

### First launch

1. **Sign and install the IPA.** Use a development signing tool on Mac or Windows. Enable Developer Mode if your device asks. Follow [Apple’s Developer Mode instructions](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device).
2. **Enable Data Transfer.** Install [Airmai Card](https://testflight.apple.com/join/9TUNCCcU) on the same device and turn on **Data Transfer** on its Home tab. Allow the VPN configuration when prompted. Return to **Game Library → Data Transfer and Device Pairing** in AirmaiDX.
3. **Pair the device.** On iOS or iPadOS 27 or later, tap **Start Pairing on This Device** and follow the confirmation prompts. On iOS or iPadOS 26, use **Import Device Pairing File** with a pairing file created for that device.
4. **Import your folder.** In **Game Library**, tap **Choose HDD Folder** and select the outer folder containing the complete installation. Keep the app open while it copies and checks the files.
5. **Launch.** Select the imported copy, then tap **Launch HDD**. Follow any setup prompts. Keep Data Transfer on during startup and allow the first initialization to finish.

The IPA needs development re-signing before installation. Free Apple Account provisioning expires after seven days, and the complete free-signing-to-gameplay flow is still unverified for this build. Renew an existing installation with the same signing team and app identifier to retain its data. [Apple’s membership comparison](https://developer.apple.com/support/compare-memberships/)

## Airmai Card for iPhone

[Open Airmai Card on TestFlight](https://testflight.apple.com/join/9TUNCCcU). Available builds may vary.

- **On iPhone:** with compatible builds of both apps, tap the card button in the running game. Airmai Card handles the scan and returns the result to AirmaiDX.
- **On iPad:** open **iPhone Card Reader** in AirmaiDX and choose **Pair iPhone**. Connect both devices to the same Wi-Fi network, select the iPad in Airmai Card, and enter the pairing code. Read the card from the iPhone while the game is waiting for it.

Card support depends on the companion build, card type, and the selected installation. Account confirmation is handled by the service configured for that installation.

## Compatibility

Compatibility varies with the installation, device, OS, signing profile, and online service. If the game fails before the first frame, record the last startup stage before trying another configuration. For touch play, start with a conservative render resolution and raise it after confirming a stable session.

Touchscreen play is supported. Direct USB arcade-controller input, controller lighting, and controller-integrated card readers are currently unavailable in the iOS and iPadOS app. Chart previews cover timing and supported note data. Playback of bundled game audio and cover art is limited.

AirmaiDX includes the compatibility environment. Game files, songs, accounts, service credentials, and online services are supplied separately by the user or their provider. Use only files and accounts you are authorized to use.

## Troubleshooting

Open **More → Help & Diagnostics → Export Diagnostic Logs** on iPhone, or use the sidebar on iPad. Export the JSON immediately after a failure. When reporting an issue, include the device, OS version, AirmaiDX build, installation version, and the last step you saw. Keep pairing files, account details, and service credentials out of public reports.

## Development and license

See the [build guide](docs/BUILDING.md) and [runtime source references](docs/RUNTIME-SOURCES.md) for the source used by Build 37, including the upstream revisions and local changes.

AirmaiDX for iOS is an independent project released under [GPL-3.0-or-later](LICENSE). Bundled components retain their own licenses. See the [third-party notices](LICENSE-NOTICE.md).
