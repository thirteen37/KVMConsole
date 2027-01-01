# KVM Console for macOS, iPadOS and iOS

A native SwiftUI client for hardware KVM-over-IP devices and RFB/VNC hosts. It started as a client for [Sipeed NanoKVM](https://github.com/sipeed/NanoKVM), and now also supports PiKVM-shaped GLKVM devices such as the GL.iNet Comet GL-RM1, macOS Apple Screen Sharing, and generic VNC servers.

I started this after using NanoKVM to drive my spare Mac in the closet for AI-agent workflows. The goal is a KVM client that feels closer to sitting at the machine: shortcuts arrive at the remote host, pointer and scroll input behave predictably, and the video path stays low-latency.

## Features

- Manage multiple KVM devices, each with its own URL, port, device type, and credentials
- Per-device passwords stored securely in the Apple Keychain
- Native NanoKVM H.264 streaming with hardware-accelerated VideoToolbox decode
- GLKVM device profiles and control path for PiKVM-style keyboard, mouse, clipboard, and ATX power controls
- Firmware updates for NanoKVM and GL.iNet Comet: saved devices are checked in the background and badged in the Connections list when an update is available; "Check for Updates…" in a device's context menu checks on demand and installs
- Apple Screen Sharing support over RFB with macOS account/password authentication
- Apple Screen Sharing's encrypted session, and its High Performance mode: a virtual display sized to the window, streamed as HEVC over SRTP/UDP, with the Mac's sound (mutable per window). Each device picks Automatic (High Performance where the link carries it, Standard where it doesn't), High Performance, or Standard, and the viewer's toolbar shows the mode running and switches it. On iPhone the virtual display is a fixed 1600×1000 points
- Generic VNC support over RFB with standard VNC password authentication
- Lower-latency native video and input path than driving the KVM through a browser
- Full keyboard capture, including shortcuts such as Cmd-W that browsers normally intercept
- More reliable scrolling and absolute-positioning mouse input over HID WebSocket or RFB input events
- iPadOS support with better hardware keyboard, modifier-key, pointer, and scrolling behavior
- iPhone support: the viewer fills the screen
- On iPad and iPhone, a key bar above the on-screen keyboard with modifiers, Escape, Tab, and an arrow pad (flick for one arrow, hold to repeat); hiding the keyboard leaves a single button that brings it back
- On iPad and iPhone, the viewer's toolbar hides while the remote screen is showing, leaving a small button that slides it back over the picture; touching the remote screen hides it again
- Pinch-to-zoom on the remote video with a bottom-right minimap; pinching also pans (the grabbed video point follows the fingers), and the viewport follows the remote cursor toward the edges when zoomed in
- Local cursor overlay for RFB sessions when the remote server does not include a cursor in the framebuffer
- RFB frames are shown on the same video layer as H.264 and HEVC, so the GPU does the colour conversion and the CPU stays free for decoding
- macOS fullscreen viewer with triple-Escape to exit
- Connection heartbeat with automatic state surfacing in the UI
- Streams keep running in windows left alone in the background: macOS App Nap is held off while a viewer connects or streams

## Supported connection types

- NanoKVM (Lite): IP-based NanoKVM with native H.264 video and HID control
- NanoKVM USB (macOS only): Sipeed USB capture stick — UVC video plus CH9329 serial keyboard/mouse over USB
- GL.iNet Comet: GLKVM H.264 video over its media WebSocket, keyboard/mouse input, clipboard, and ATX power controls
- Apple Screen Sharing: macOS built-in Screen Sharing on port 5900 using a macOS account and password
- VNC: standard RFB/VNC password authentication for compatible VNC servers

## Requirements

- macOS 15 (Sequoia) or later for the Mac app
- iPadOS 26 or iOS 26, or later, for the iPad and iPhone app
- A supported KVM device or RFB/VNC host reachable over the network

## Install

For macOS, download `KVMConsole-<tag>.dmg` from the latest [GitHub Release](../../releases), open it, and drag `KVM Console` into the `Applications` folder.

## Build from source

The Xcode project is generated from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```sh
brew install xcodegen
xcodegen generate
open KVMConsole.xcodeproj
```

To run the unit tests from the command line without signing:

```sh
xcodebuild test \
  -project KVMConsole.xcodeproj \
  -scheme KVMConsole \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM=
```

To run the iPad and iPhone app's unit tests in Simulator (name an iPhone to run them there):

```sh
xcodebuild test \
  -project KVMConsole.xcodeproj \
  -scheme KVMConsoleiPad \
  -destination 'platform=iOS Simulator,name=iPad Pro 11-inch (M5)'
```

To produce a locally signed build (no notarization):

```sh
NOTARIZE=0 Scripts/build-developer-id.sh
```

To build it and install it to `/Applications`, replacing the copy there (quit the app first):

```sh
make install
```

To build the iPad and iPhone app and upload it to TestFlight (one build covers both):

```sh
Scripts/build-testflight.sh
```

Run it in Terminal on a Mac where Xcode is signed in to an Apple account on the app's team (Xcode → Settings → Apple Accounts). It can use an App Store Connect API key instead; see [`DeveloperRelease.md`](DeveloperRelease.md).

The app is built only on Apple frameworks (SwiftUI, AppKit/UIKit, AVFoundation, VideoToolbox, CoreMedia, CoreVideo, Security, CryptoKit, Network), with no external Swift packages. RFB/VNC support is implemented in Swift: Apple Diffie-Hellman and standard VNC authentication, Apple's encrypted record layer, Apple Adaptive/ZRLE/Raw/CopyRect decoding, and High Performance's HEVC video and sound over SRTP/UDP, decoded with VideoToolbox and AVFoundation.

## Project layout

```
KVMCore/     Shared Swift package for networking, sessions, RFB/VNC, video, input, UI, and persistence
KVMConsole/
  App/           macOS SwiftUI entry point
  UI/            macOS viewer windows
  Input/         macOS keyboard capture
  Video/         macOS video render view
  Resources/     macOS Info.plist, entitlements
KVMConsoleiPad/
  App/           iPadOS and iOS SwiftUI entry point
  UI/            iPad and iPhone viewer and modifier-key controls
  Input/         iPad and iPhone keyboard and pointer capture
  Video/         iPad and iPhone video render view
  Resources/     iPadOS and iOS Info.plist, entitlements
KVMConsoleTests/    macOS XCTest unit tests
KVMConsoleiPadTests/  iPadOS and iOS XCTest unit tests
Scripts/         Signed/notarized macOS build and local TestFlight upload
```

## Releasing

See [`DeveloperRelease.md`](DeveloperRelease.md) for the macOS release pipeline (Developer ID signing and notarization in GitHub Actions) and the local TestFlight upload of the iPad and iPhone app.

## License

KVM Console for macOS, iPadOS and iOS is released under the [MIT License](LICENSE).
