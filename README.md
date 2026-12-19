# DeusKVM

Use your Mac's keyboard, mouse, and trackpad to control a Windows PC. Move
through a configured screen edge to switch computers, or use a hotkey. A Windows
companion service handles reconnecting, cursor placement, edge return, and
clipboard sharing, including input control at the Windows login screen, UAC
prompts, and administrator windows.

Everything travels over your local network: the Windows companion finds the
Mac with Bonjour and connects to it, keys, pointer, scrolling and media keys
stream to the PC, and edge return, clipboard, screenshots and file paste use the
same link. Bluetooth is not used. Both computers must be on the same private
network (or the PC must list the Mac's address, for example a Tailscale name;
see the [Windows guide](windows/README.md)).

## Setup

1. Unzip **DeusKVM-mac-arm64.zip** and open **DeusKVM.app** on the Mac (Apple
   Silicon only). In **Setup → Permissions**, use each
   **Allow…** button to grant Accessibility and Input Monitoring. When macOS asks
   whether DeusKVM may find devices on your local network, allow it.
   Each button requests access or opens the relevant System Settings pane.
   If DeusKVM is missing from Accessibility or Input Monitoring, use
   **Show DeusKVM in Finder**, then add that app with **+** in System Settings.
   Reopen DeusKVM after granting Input Monitoring.
2. On Windows, extract **DeusKVM-Companion-win-x64.zip** and open the
   **DeusKVM-Companion-win-x64-*date*.exe** inside it (or a downloaded EXE
   directly). Approve the administrator prompt. The EXE installs
   or updates the service and opens its settings; no scripts or separate .NET
   installation are required.
3. Choose **Add Mac…** in the Windows companion, pick your Mac's computer name
   from the Macs found on the network (no administrator prompt while the
   service is running).
4. The PC appears in the Mac's **Setup → Devices** a few seconds later; turn on
   **Enable control** for it.
5. In **Configuration**, choose the Mac display and exit edge, leave edge switching enabled,
   and select the Windows display. **Setup → Devices** shows **Windows edge return ready**.
   Return through the opposite edge on Windows.

Once every permission is granted and a PC has **Enable control** on, DeusKVM
starts in the menu bar without opening its window; choose **Open controls…** in
the menu bar to show it. The window opens by itself at launch only while
something still needs setting up.

## Everyday use

- All allowed, enabled Macs stay connected and ready. Each Mac keeps its own
  layout and switches between local input and PC control independently. Once a
  Mac is in PC-control mode, moving, clicking, scrolling or typing from it takes
  control of Windows. Other Macs stay enabled and keep their current mode; use
  one again to take control back from the current Windows cursor position.
  Add each Mac once with **Add Mac…** and update Windows and all Macs together.
  If an earlier build automatically disabled a Mac, enable it once; saved disabled
  settings remain respected.
  See the [multi-Mac progress and test plan](docs/MULTI_MAC_CONTROL_PLAN.md).

- Edge crossings place the cursor at the corresponding position on the other
  display. Release held keys and mouse buttons before switching.
- Keyboard forwarding, audited QMK layouts, and remaining physical checks are
  documented in [keyboard coverage](docs/KEYBOARD_COVERAGE.md).
- **Switch to PC**, including the hotkey, centers the pointer on the selected
  Windows display. The default toggle is **Fn + Escape**; record your own in
  **Configuration**. The Mac hotkey remains the way back if Windows cannot return.
- **Configuration → Input settings → Share clipboard with Windows** shares plain text in both
  directions, up to **64 KiB of UTF-8** per copy. Clipboard sharing pauses while
  locked or signed out and skips recognized private clipboard markers. See
  [clipboard behavior and limits](docs/CLIPBOARD.md). Screenshot images also cross
  in both directions for pasting into apps such as Discord, using the local
  network (both apps must be updated). The current prototype also
  supports [on-demand file paste in both directions](docs/FILE_PASTE_CHECKPOINT.md)
  for one regular file up to 2 GB, using networking only. Windows → Mac uses
  Finder Cmd+V with DeusKVM progress/cancel UI. Contents transfer only when pasted.
  Remote clipboard content follows the controlling Mac. A paste shortcut can
  itself take control and uses that Mac's clipboard; it never falls back to a
  different Mac's content. Background clipboard traffic does not take control.
- Pointer motion and clicks go to Windows at the trackpad's own rate, keys as
  whole keyboard states (no six-key limit), plus media keys and scroll steps.
  Windows repeats held keys at its own keyboard delay and rate; Ctrl+Alt+Delete
  (or Cmd+Option+Delete, for a PC with Ctrl and Win swapped) works through the
  companion's service. Keys are injected untagged, so remappers such as PowerToys
  Keyboard Manager apply to them as to a real keyboard. Windows edge return requests
  come back on the same stream. Switching to the PC waits until its input
  connection is up; if the link drops while you are on the PC, the Mac takes
  input back. With **Developer Mode** on, **Setup → Diagnostics** shows the link
  and stream state.
- **Configuration → Input settings → Match Mac pointer movement** is on by
  default. DeusKVM uses the selected Mac display and the Windows monitor under
  the cursor to match physical travel as resolutions change. Turn it off for
  games or 3D apps that need relative movement. It leaves the PC mouse settings
  alone. Update both apps to use this feature.
- **Configuration → Input settings → Match Mac trackpad scrolling** is on by
  default. With both apps updated, swipes and momentum adjust to the two
  displays and Windows scaling. **Scroll speed** adjusts that distance, and
  you can invert each axis independently. Turn matching off to restore the
  previous line-based scrolling.
- **Use Windows touchpad gestures** sends two-finger scrolling to supported
  Windows apps. If an app works better with a mouse wheel, turn off just this
  switch to keep the display adjustment. DeusKVM automatically uses wheel
  events when Windows touchpad input is unavailable.
- **Disable DeusKVM** in **Configuration** or the menu bar restores local input and
  stops input capture and clipboard exchange; the PC sees the Mac as paused. Enabling reuses
  saved devices. The menu bar icon shows the connection state (searching,
  connecting, waiting for Windows, ready, Secure Input, or disabled), and the
  menu adds a short companion status such as **Edge return ready**.
- If something misbehaves, choose **Report Problem Now** in the menu bar before
  restarting either app. It saves recent details from the Mac and the PC.
- Mac launch-at-login is optional under **Setup → Startup**. On Windows, **Start automatically with
  Windows** controls the service; **Show tray icon at sign-in** controls the
  settings UI separately. Closing either settings window leaves control running.

The Windows service supports control at the login screen and across sign-in.
Its SYSTEM session agent types and moves the pointer on every screen, including
UAC prompts, the lock and login screens and administrator windows, and the
Windows edge returns to the Mac on all of them. Clipboard access remains limited
to the signed-in desktop. See the
[Windows guide](windows/README.md) for service controls and diagnostics.

## Update or remove

Quit the old Mac app and open the new **DeusKVM.app**. Keep the app in a stable
location if using launch-at-login. On Windows, open the new downloaded EXE;
it updates the installation and closes the old companion automatically.
Preferences are retained.

**Updating from a Bluetooth build:** the PC and the Mac now know each other by
network identities, so add the Mac again with **Add Mac…** and turn on
**Enable control** for the PC again. Old Bluetooth pairings are no longer used:
remove the Mac from the PC's **Settings → Bluetooth & devices** once the network
build works (the Mac has nothing to remove).

**First installation after the full rename:** use the previous Windows app's
cleanup command before installing this build. On the Mac, turn off launch at
login in the previous app, quit it, and grant Accessibility and Input
Monitoring permissions to this app. Add the Mac, Enable control, and
your layout again. This build uses new app/service identities and settings;
there is no automatic migration from earlier development builds.

To remove the Windows installation, choose **Remove DeusKVM from this PC…**.
It removes the service, startup entries, installed files and settings/logs.
Wait for the completion message, then delete the downloaded EXE/ZIP.

## Build

For macOS, install Xcode (26 or later for the current UI), `xcodegen`, and
`xcbeautify`, then run:

```sh
./build.sh
open .build/DerivedData/Build/Products/Debug/DeusKVM.app
xcodebuild test -project DeusKVM.xcodeproj -scheme DeusKVM -destination 'platform=macOS,arch=arm64'
```

`build.sh` lints with SwiftFormat and SwiftLint before building. It downloads
the exact versions pinned in `ci_scripts/lint-tools.env` (checksum-verified, into
`.build/tools/bin`), the same ones CI uses, so a Homebrew install is not used.
To upgrade either tool, change its version and checksum there.

`project.yml` contains the development signing team; use your own signing
configuration when building on another Mac. The deployment target is macOS 13.

To refresh the two ZIPs used by **Setup**, run `python3 scripts/release-pair.py --build`
on the build Mac. This runs both release scripts, checks the required HELLO
versions and records both ZIP hashes in `protocol/release-pair.json`. Commit
the two ZIPs and that file together. CI runs `python3 scripts/release-pair.py`
to catch a stale download or a change to the required versions.

The project defaults to Apple Silicon. To package a signed optimized app for
Apple Silicon (arm64) only into the visible `releases/` folder:

```sh
./scripts/publish-mac.sh
```

It signs with the team's Developer ID certificate and, when the `deuskvm`
notarytool keychain profile exists, notarizes and staples the app so other Macs
open it without the Gatekeeper prompt. Create the profile once with
`xcrun notarytool store-credentials deuskvm --apple-id <Apple ID> --team-id <team>`
and an app-specific password; without it the build is signed but not notarized.

For a direct Apple Silicon Release build:

```sh
xcodegen generate
xcodebuild -project DeusKVM.xcodeproj -scheme DeusKVM -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath .build/ReleaseDerivedData build
```

The app is in `.build/ReleaseDerivedData/Build/Products/Release/DeusKVM.app`.
Release enables the hardened runtime and omits the debugger entitlement.
Public distribution still requires Developer ID signing and notarization;
the configured Apple Development identity is for local builds.

The original keyboard app artwork is generated for both platforms with
`swift scripts/artwork/GenerateAppIcon.swift` on macOS.

The Windows companion requires the .NET 10 SDK to build. It can be cross-built
on macOS:

```sh
dotnet build windows/DeusKVM.Companion.sln -c Release
dotnet test windows/DeusKVM.Companion.Tests -c Release -f net10.0
./windows/publish.sh win-x64
```

The small Framework build targets Windows x64 and uses the OS-provided .NET
Framework 4.8 runtime. On Windows, also run tests with `-f net48`. A single EXE is
written to the visible `releases/` folder at the repository root. Intermediate build files remain in `.build/`.
The companion targets Windows 10 version 2004 or later. Native Windows
installation and desktop behavior are checked separately from the portable
policy tests. [PLAN.md](PLAN.md) records implementation scope and validation.

## License

DeusKVM is licensed under [AGPL-3.0-only](LICENSE).

## Acknowledgments

DeusKVM began as a fork of [BTRemote by jqssun](https://github.com/jqssun/darwin-bt-remote),
whose Bluetooth HID implementation inspired this project. DeusKVM has since
taken a different direction: all communication now uses the local network,
and the app no longer uses any Bluetooth functionality. Thanks to the original
author and contributors for the inspiration and open-source foundation.
