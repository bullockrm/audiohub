# AudioHub: working notes for Claude Code

Open-source (MIT) macOS menu bar app: Loopback-style routing + BlackHole-style virtual devices + per-output
parametric EQ. Maintained by one person; GitHub repo (see git remote). macOS 14.2+, Command Line Tools, Swift 5 mode.

## What it is

Sources (System audio = AudioHub Output, virtual devices, apps) -> destinations (outputs, or virtual devices
for other programs to record). Apps can go straight to an output (tap inside that output's engine, no virtual
device) or into a virtual device (injector). Virtual devices are only needed when another program must see one.
- "AudioHub Output" (UID `local.audiohub.main`) always exists and is made the system default so the
  volume keys work (the driver exposes volume/mute controls; the app applies them as software gain).
- More virtual devices can be added, 2 channels at a time (max 16 devices, 64 channels each).
- Each output has its own EQ (1-16 bands + HPF/LPF), volume, balance, limiter, manual delay.
- Latency is aligned across outputs and reported on the virtual device's output stream.
- Per-app capture uses Core Audio process taps (apps are muted at their normal output). An app with no
  `AppStrip.routes` plays with System audio; each route targets a virtual device pair or an output pair.
- **Live devices** (`VirtualDevice.live`, the LIVE badge) are for production use (Logic + Dante VSC + USB interface,
  stream encoder reading a device as input). They report 0 latency like BlackHole (the driver itself never adds
  latency or safety offset; only the reported output-stream latency differs), outputs they feed skip auto-alignment,
  and their channel count / removal is locked. Recommended rig: Logic on an Audio MIDI Setup aggregate of interface
  (clock) + DVS + a live AudioHub device, Logic sends to Dante directly; AudioHub stays out of the critical path.
- `AppState.ioBufferFrames` (Setup -> IO buffer, 0 = system default) sets the buffer of AudioHub's own aggregates.

## Build and test

No Xcode: everything builds with the Command Line Tools (`xcode-select -p` = /Library/Developer/CommandLineTools).
- `Package.swift`: SwiftPM, targets `AHDSP` (C, `DSP/`, header in `DSP/include/`) and `AudioHub` (Swift, `App/`,
  `import AHDSP`). Swift 5 language mode (tools-version 5.9).
- `Makefile`: `make` (build/AudioHub.app), `make run` (debug build, launched), `make test`, `make install`
  (app to /Applications + driver via sudo only when its CDHash changed), `make uninstall`, `make package`.
  The driver bundle is built with clang++ directly (no SwiftPM). The icon is made with sips + iconutil from
  `scripts/icon/AppIcon-1024.png` (drawn by `scripts/icon/make_icon.swift`). Info.plist files are templates with
  `@VERSION@`/`@BUILD@`; `VERSION` lives in the Makefile, the build number is the date/time.
- The bundle is assembled and signed in `$(getconf DARWIN_USER_TEMP_DIR)AudioHub-build` (`make -s print-STAGED`),
  then copied to build/: iCloud/File Provider re-adds xattrs under ~/Documents within a second and codesign
  rejects them. `make install` copies from that stage.
- Signing: `scripts/find_identity.sh` picks Developer ID, else Apple Development, else ad hoc; `SIGN=` overrides.
  Ad hoc means macOS re-asks for permissions after every rebuild.
- **`@ViewState`, not `@State`.** In the macOS 27 SDK `@State` is a macro whose plugin ships only with Xcode;
  `App/UI/ViewState.swift` aliases the plain property wrapper. Other SwiftUI macros would hit the same wall.
- Claude can run `make install-app`, but `make install-driver` needs the owner's password.

Portable tests (`make test`; also run on Linux, no Apple frameworks):
- `scripts/test_dsp.sh`: DSP tests, plain + ASan/UBSan + TSan. Must report 0 failures.
- `scripts/test_driver_ring.sh`: loopback ring buffer.
- `scripts/check_driver_syntax.sh`: type-checks `Driver/Driver.cpp` against libASPL using stub headers.
The Apple-only parts of `DSP/AHDSP.c` (the `*_abl` functions) are only compiled by the real build.

UI check without clicking the menu bar (debug builds only): `make CONFIG=debug`, then
`build/AudioHub.app/Contents/MacOS/AudioHub -snapshot /path/out.png [-snapshotTall YES]` renders the menu window
(or the whole Routing tab, 1600 pt tall) offscreen to a PNG after ~3 s (`DebugSnapshot` in `AudioHubApp.swift`).
Hover and clicks can't be exercised this way.

Package for another Mac: `make package` / `scripts/package.sh` -> `build/package/AudioHub-<version>-<build>.zip`
(universal, hardened runtime; `NOTARY_PROFILE=` notarizes with a Developer ID). Without notarization the other Mac
needs `xattr -dr com.apple.quarantine /Applications/AudioHub.app`, then Setup -> Install driver and the permissions.

Releases and Homebrew: public repos `bullockrm/audiohub` (this) and `bullockrm/homebrew-tap` (`Formula/audiohub.rb`,
checked out at `$(brew --repository)/Library/Taps/bullockrm/homebrew-tap`). The formula runs
`make app SIGN=- VERSION=... SWIFTFLAGS=--disable-sandbox`, installs AudioHub.app into the keg, the driver scripts
into libexec and `scripts/homebrew/audiohub-setup` into bin (`@OPT_PREFIX@` replaced). Homebrew's sandbox can't write
/Applications or /Library, so the user runs `audiohub-setup` (symlink into /Applications, driver via sudo when its
CDHash differs, open) after install and each upgrade; `--uninstall` undoes it. To release: bump `VERSION` in the Makefile, commit, tag
`vX.Y.Z`, push the tag, `gh release create`, then update `url`/`version`/`sha256` in the formula. The formula uses the
codeload.github.com URL because github.com/.../archive returned an HTML page to downloads from this Mac.

Install the driver by hand: Setup tab -> Install driver (admin prompt, restarts coreaudiod), or
`sudo scripts/install_driver.sh <path to AudioHubLoopback.driver>`.
Logs: `log show --last 5m --predicate 'process == "coreaudiod"'`. Hangs: Activity Monitor -> Sample Process.

## Layout

- `Driver/Driver.cpp`: Audio Server plug-in on vendored libASPL (`ThirdParty/libASPL`). Dynamic devices
  (DeviceManager diffs a config), `LoopbackRing.hpp` (ring indexed by HAL timestamp, multi-reader).
  Config comes in through the plug-in custom property `'ahcf'` and `/Library/Application Support/AudioHub/devices.plist`.
  Bundle ID `local.audiohub.loopback`, installed as `/Library/Audio/Plug-Ins/HAL/AudioHubLoopback.driver`.
- `DSP/AHDSP.c` + `DSP/include/AHDSP.h`: pure C11 realtime DSP. `AHOutput` (feeds -> preamp -> EQ -> volume/balance ->
  limiter -> delay -> sink) and `AHMixer` (tapped sources -> channel pairs). Lock-free triple-buffer
  parameter handoff; coefficient glide; no allocation or locks on the audio thread.
- `App/Model/Models.swift`: `AppState` (persisted JSON at `~/Library/Application Support/AudioHub/state.json`,
  schema 2), `VirtualDevice`, `Link` (device pair -> output + output pair), `AppStrip` (`routes: [AppRoute]`; old
  `destination` is read and converted), `OutputSettings`, EQ types.
- `App/Audio/AudioRouter.swift`: main-actor brain. State -> engines reconcile (`reconfigureNow`), driver sync,
  default-output takeover, output priority/auto-switch, volume watching, latency alignment.
- `App/Audio/Engines.swift`: `OutputEngine` (aggregate of virtual-device inputs + app taps + output device, one DSP
  "bus" per output pair; feeds index `config.feeds` then `config.taps`), `InjectorEngine` (taps -> aggregate -> mixer
  -> virtual device), `ProcessTap` (shared tap creation).
- `App/UI/`: SwiftUI. `RootView` (tabs Routing/Apps/Outputs/Setup), `RoutingView` (one two-column patchbay: ports,
  cables, port menus; virtual devices listed below it), `DevicesView` (`DeviceCard`), `AppsView` (list, pin/hide, gain; routing is read-only here),
  `OutputsView` + `EQEditor` (EQ graph/table), `SetupView`.

## Gotchas learned the hard way

- **Stale driver.** The installed driver is not updated by building the app. If devices look wrong,
  check `strings /Library/Audio/Plug-Ins/HAL/AudioHubLoopback.driver/Contents/MacOS/AudioHubLoopback | grep -c local.audiohub.main`
  (must be > 0), clean build, reinstall. Only `Driver/`, `libASPL` or driver Info.plist changes need a reinstall.
- **Never remove/resize a virtual device while engines run on it.** `syncDriver()` stops those engines first and
  pushes the change off the main thread; teardown happens on `audioTeardownQueue`. Changing channel count
  recreates the device, so apps like Logic must restart/re-select it.
- **Do not use `confirmationDialog`/sheets owned by a view that disappears** (it stuck on screen inside the
  MenuBarExtra window). Confirm inline instead.
- Aggregate buffer order follows the sub-device list: virtual devices first, output last; taps come after all
  sub-device inputs (including the output device's own inputs). `Aggregate.waitForLayout` verifies the prefix.
- Changing what feeds an output (links or app routes) rebuilds that output's aggregate: a short dropout there only.
- Reading a virtual device's input needs the Microphone permission; tapping apps needs System Audio Recording.
  The app is not sandboxed (hardened runtime, `audio-input` entitlement).
- Fallback output when the current one disconnects: priority list, then previous output, then built-in, then
  real devices; virtual transport (BlackHole) last.
- A device that reconnects (AirPods especially) keeps its UID but gets a new object ID, and the old aggregate goes
  silent. `OutputEngine.isCurrent` compares device object IDs and aggregate liveness, so reconcile rebuilds it.
- Bluetooth call mode changes the output sample rate; `syncRateWatches` restarts that output's engine.
- coreaudiod may block the driver from reading the config file; the app also pushes config live.
- Core Audio start/stop log lines such as `_StartIO ... error 35` at launch are a harmless start race
  (the router retries up to 3 times).
- libASPL is MIT and vendored; do not edit it.

## Status

Working on the owner's Mac: devices, routing, EQ, volume keys, latency alignment, output priority with
auto-switch, per-link output pair (several pairs of one output).

## Next work (agreed with the owner)

1. **Loopback-style routing view.** DONE (Oct 2026), then reworked into ONE two-column patchbay (owner's request:
   simplest model, least latency): sources left, destinations right, app -> output direct. Outputs listed in the order they were connected (automatic main output first).
   Remove routes by hovering a cable and clicking its ×, or the × on an app/output node. Not yet exercised by hand: drag
   to connect, hover-remove, port click menus (NSMenu via `PopupMenu`). Possible follow-ups: per-cable gain (`Link.gainDB`), per-pair
   device meters. Original brief: One screen per virtual device: Sources (running/pinned apps and
   hardware inputs) on the left, the device's channel pairs in the middle, outputs with their pairs on the
   right, cables between them (drag to connect, or click a port for a menu), meters and gain on each node.
   Keep "AudioHub Output -> main output" a one-click setting. The old three-place routing (Apps tab
   destination picker, Devices chips, Outputs "System audio plays on") should collapse into this.
2. **Hardware inputs as sources.** Generalise a source to `app(id)` or `input(deviceUID, channels)`. New engine
   path: aggregate with the input device (drift-compensated) -> mixer -> virtual device pair. Mono input fans out
   to both sides. Warn about feedback (mic -> speakers) and give each input source a quick mute.
3. Possibly mono channel granularity (currently stereo pairs only).
4. Per-source monitoring and meters.

Keep the audio thread allocation-free; keep DSP changes covered by `scripts/test_dsp.sh`.
