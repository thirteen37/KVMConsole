# CLAUDE.md

Native Swift/SwiftUI client for hardware KVM-over-IP devices. It originated as a **NanoKVM** client and is now branded as **KVM Console**, with shared backend abstractions for NanoKVM, GLKVM, Apple Screen Sharing and VNC (RFB) hosts. Two app targets — macOS (`KVMConsole`) and a universal iPadOS/iOS app (`KVMConsoleiPad`, named before it ran on iPhone) — share a local Swift package `KVMCore` for networking, session, video decode, HID reports, persistence, and the cross-platform SwiftUI views. Both apps ship under bundle ID `io.lyx.KVMConsole`.

## Build / test

`project.yml` is the source of truth. After any source-tree or settings change, regenerate the Xcode project — never hand-edit `KVMConsole.xcodeproj`.

```sh
# Regenerate the Xcode project
xcodegen generate

# macOS unit tests (no code signing)
xcodebuild test \
  -project KVMConsole.xcodeproj \
  -scheme KVMConsole \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM=

# iPadOS unit tests (simulator)
xcodebuild test \
  -project KVMConsole.xcodeproj \
  -scheme KVMConsoleiPad \
  -destination 'platform=iOS Simulator,name=iPad Pro 11-inch (M5)' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM=

# Package-only tests (no Xcode project needed)
swift test --package-path KVMCore

# Local signed macOS build (skip notarization)
NOTARIZE=0 Scripts/build-developer-id.sh

# Build it and install to /Applications, replacing the copy there (quit the app first)
make install
```

Release pipeline is documented in `DeveloperRelease.md`. One published GitHub Release triggers `release.yml`, which builds the macOS app off the tag with a timestamp build number, via Developer ID signing + notarization. The iPadOS/iOS app isn't built in CI: upload it to TestFlight locally with `Scripts/build-testflight.sh` (signed with Xcode's own Apple account, or an App Store Connect API key if one is set). Marketing version and build number have a single source of truth in `project.yml` (`settings.base` → `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`), referenced by both targets' Info.plist. CI workflows live in `.github/workflows/` — `test.yml` (the macOS app tests only; run the package and iPadOS tests locally before pushing), `build-developer-id.yml`, `release.yml`.

## Toolchain

- Swift 6.0, `SWIFT_STRICT_CONCURRENCY: complete`
- macOS 15 / iPadOS 26 / iOS 26 deployment target
- iPadOS/iOS app: `TARGETED_DEVICE_FAMILY=1,2` (iPad and iPhone, no Catalyst)
- macOS app: hardened runtime, **not** sandboxed (the App Sandbox was dropped to get raw `/dev/cu.*` access for NanoKVM USB); the only entitlement is `device.camera`
- No external Swift packages — only Apple frameworks (SwiftUI, AppKit/UIKit, AVFoundation, VideoToolbox, CoreMedia, CoreVideo, Security, CryptoKit, Network)

## Layout

`KVMCore/` — local Swift package, depended on by both app targets.
`Sources/KVMCore/`
- `Models/` — `Device`, `SavedDevicesStore`
- `Networking/` — `NanoKVMClient` (REST, JWT), `GLKVMClient` (PiKVM-style REST), `ControlSocket` / `GLKVMControlSocket`, `H264StreamSocket`, `GLKVMH264MediaSocket`, `NanoKVMPasswordEncryptor`; RFB: `RFBClient`, `RFBProtocol`, `RFBAuthentication`, `RFBAppleRecordLayer` (Apple's encrypted session), and High Performance's `RFBAppleMedia` / `RFBAppleMediaSession` / `RFBAppleSRTP` / `RFBAppleHEVCDepacketizer`
- `Session/` — `KVMSession`, `NanoKVMSession`, `GLKVMSession`, `RFBSession` (with `RFBAutomaticModeMemory` for Automatic mode), `KVMSessionFactory`, `KVMFirmwareUpdater`, `NanoKVMBitrateController`
- `NanoKVMUSB/` — UVC capture plus CH9329 serial HID for the NanoKVM USB stick (macOS only)
- `Video/` — `H264Decoder` (VideoToolbox), `H264AnnexBParser`, `RFBAppleHEVCDecoder`, `RFBAppleAdaptiveDecoder` (Apple Standard, CPU), `RFBZRLEDecoder`, `RFBFramebuffer` (RFB frames into pooled pixel buffers), `SampleBufferDisplay` (shared `AVSampleBufferDisplayLayer` config)
- `Audio/` — `RFBAppleSound` (High Performance sound)
- `Input/` — `HIDKeyboardReport`, `HIDMouseReport`, `HIDModifierBit`, `MouseMoveCoalescer`, `TripleEscapeDetector`
- `Persistence/` — `KeychainPasswordStore`, `ViewerStateStore` (each device's last toggles and macOS window frame and full screen, in `UserDefaults`)
- `UI/` — `ConnectionManagerView`, `DeviceEditorView`, `FirmwareUpdateModel` / `FirmwareUpdateView`, `ViewerViewModel` (also holds off App Nap while connecting or streaming), `ViewerZoomState` (pinch/pan state shared by both viewers), `MinimapView` (overlay shown while zoomed) — pure SwiftUI, used by both apps

`KVMConsole/` — macOS app target.
- `App/KVMConsoleApp.swift` — two-window SwiftUI entry (Connections + Viewer `WindowGroup`)
- `UI/` — `ViewerView`, `ViewerHostView`, `WindowAccessor`
- `Input/` — `KeyboardCaptureView` (NSView responder chain), `FullscreenKeyCapture` (NSEvent local monitor), `HIDKeymap` (Mac virtual keycode → HID usage)
- `Video/VideoRenderView.swift` — `NSViewRepresentable` wrapper over `SampleBufferDisplay`
- `Resources/` — `Info.plist`, `KVMConsole.entitlements`
- `Assets.xcassets/AppIcon`

`KVMConsoleiPad/` — iPadOS and iOS app target. Layout differences on iPhone branch on `DeviceIdiom.isPhone` (KVMCore).
- `App/KVMConsoleiPadApp.swift` — two scenes mirroring macOS: a `WindowGroup` Connections list plus a value-parameterized `WindowGroup("Viewer", for: Device.ID.self)`; connecting opens a separate viewer window so devices run side-by-side under Stage Manager (`UIApplicationSupportsMultipleScenes`). An iPhone has one window, so there the viewer is a full-screen cover over the list (not a push: swipe-back would take drags meant for the remote screen)
- `UI/` — `ViewerView`, `ViewerHostView`, `ModifierKeyBar` (key bar above the on-screen keyboard; tap a modifier = momentary, long-press = lock; collapses to `ShowKeyboardButton` while the keyboard is hidden, see `KeyboardBarMode`), `ArrowPad`
- `Input/` — `KeyboardCaptureView` (`UIPress`/`UIKey`), `PointerCaptureView` (`UIHover`/`UIPan`/`UITap`)
- `Video/VideoRenderView.swift` — `UIViewRepresentable` wrapper over `SampleBufferDisplay`
- `Resources/` — `Info.plist`, `KVMConsole.entitlements`
- `Assets.xcassets/AppIcon`

`KVMConsoleTests/` — XCTest for Mac-only code (`HIDKeymap`, `KeychainPasswordStore`).
`KVMConsoleiPadTests/` — XCTest for iPad-only code (UIKey-to-HID, modifier-bar state).
`KVMCore/Tests/KVMCoreTests/` — cross-platform tests (parsers, networking, HID reports, etc.).

## Conventions

- Networking, session, and socket types are `actor`s. View models are `@MainActor`.
- NanoKVM API responses follow NanoKVM's `{code, msg, data}` envelope — see `NanoKVMClient`; GLKVM uses PiKVM-shaped REST and WebSocket messages.
- Passwords are stored per-device in the Keychain via `KeychainPasswordStore`, never in the saved-devices JSON.
- macOS fullscreen exit is triple-Escape (`FullscreenKeyCapture`). iPad has no fullscreen capture mode.
- Both platforms support multiple simultaneous viewer windows. On iPad an inactive (backgrounded) viewer pauses its stream via `ScenePhasePausePolicy` (scene-phase-driven `disconnect()`/`reconnect()`) and auto-resumes only the sessions it paused; `.inactive` is ignored so true side-by-side windows keep streaming.
