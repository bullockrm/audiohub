# AudioHub

A macOS menu bar app for routing audio: virtual audio devices (like BlackHole), a two-column patchbay for
sending system audio, apps and virtual devices to any output (like Loopback), and a parametric EQ on every output.

- **Routing patchbay.** Sources on the left (System audio, virtual devices, apps), destinations on the right
  (speakers, headphones, interfaces, or virtual devices for other programs to record). Drag a cable, or click a
  port for a menu. Hover a cable and click × to remove it.
- **Apps straight to an output.** Per-app capture uses Core Audio process taps, so an app can play on its own
  output without a virtual device in between. The app is muted at its normal output while routed.
- **Virtual devices.** "AudioHub Output" is the system default, so the volume keys keep working on any output,
  including monitors with no volume control. Add more devices, 2 channels at a time (up to 64 channels each).
- **Per-output processing.** EQ with 1–16 bands (peak, shelves, notch) plus high/low-pass filters, preamp, volume,
  balance, limiter and delay. Settings are remembered per device.
- **Latency alignment.** Outputs are delayed to line up, and the virtual device reports the delay so video players
  can compensate.
- **Live devices.** Mark a virtual device LIVE to report zero latency (like BlackHole) for live production work,
  such as a DAW feeding a stream encoder.
- **Output priority.** A ranked list of outputs; the best connected one takes over automatically, with fallback
  when it disconnects.

Requires macOS 14.2 or later (process taps). Apple Silicon and Intel.

## Status

Built and used daily by one person. Expect rough edges; issues and pull requests are welcome.

## Install with Homebrew

```sh
brew install bullockrm/tap/audiohub
audiohub-setup
```

Homebrew builds AudioHub on your Mac (about a minute; it needs the Command Line Tools, which Homebrew already
installs). `audiohub-setup` does what Homebrew can't: it puts AudioHub in Applications, installs the audio driver
(asks for your password and restarts the macOS audio service) and opens AudioHub. Look for its icon in the menu
bar, and allow the two permissions macOS asks for:

- **Microphone**: macOS treats reading a virtual device as microphone access. AudioHub never records your mic.
- **System Audio Recording**: needed to capture individual apps.

To start it at login: System Settings → General → Login Items → **+** → AudioHub.

**Update:** `brew upgrade audiohub && audiohub-setup`. macOS asks for the permissions again after an upgrade,
because the build is signed on your Mac.

**Remove:** `audiohub-setup --uninstall && brew uninstall audiohub`. Your settings stay in
`~/Library/Application Support/AudioHub`.

## Install from source

You need only Apple's free Command Line Tools, not Xcode:

```sh
xcode-select --install        # once, if you don't have them
git clone https://github.com/bullockrm/audiohub.git
cd audiohub
make install
```

`make install` builds the app and its audio driver, puts `AudioHub.app` in `/Applications`, and installs the
driver in `/Library/Audio/Plug-Ins/HAL`. The driver step asks for your password and restarts the macOS audio
service (a second of silence). It's skipped when the installed driver is already the same build.

Open AudioHub (it lives in the menu bar) and allow the two permissions it asks for:

- **Microphone**: macOS treats reading a virtual device as microphone access. AudioHub never records your mic.
- **System Audio Recording**: needed to capture individual apps.

To update, `git pull && make install`. To remove everything, `make uninstall` (your settings stay in
`~/Library/Application Support/AudioHub`).

**Signing.** The build signs with your Developer ID or Apple Development certificate if you have one, otherwise
ad hoc. Ad hoc works, but macOS asks for the two permissions again after every rebuild. Pick an identity with
`make install SIGN="Apple Development: you@example.com (ABCDE12345)"`.

## Build

| Command | What it does |
| --- | --- |
| `make` | Builds `build/AudioHub.app` for this Mac (release) |
| `make run` | Builds a debug app and launches it |
| `make test` | DSP tests (plain + sanitizers), driver ring buffer, driver type-check |
| `make install` / `make uninstall` | Installs or removes the app and driver |
| `make package` | Universal (Apple Silicon + Intel) signed zip in `build/package/` |
| `make clean` | Removes build output |

`make package` can also notarize with `NOTARY_PROFILE=` (needs a Developer ID). An app that isn't notarized needs
`xattr -dr com.apple.quarantine /Applications/AudioHub.app` on another Mac.

The Swift app is a Swift package (`Package.swift`), so it also opens in Xcode or any editor with Swift support,
but nothing requires Xcode. The DSP tests and driver checks also run on Linux.

## How it works

| Part | What it is |
| --- | --- |
| `Driver/` | Audio Server plug-in built on [libASPL](https://github.com/gavv/libASPL). Creates and removes virtual devices at runtime; a loopback ring indexed by host time. |
| `DSP/` | Realtime C11 DSP: EQ, limiter, delay, mixer. No allocation or locks on the audio thread. |
| `App/Audio/` | Engines: private aggregate devices combining virtual-device inputs and process taps with each output. |
| `App/UI/` | SwiftUI menu bar window: Routing, Apps, Outputs, Setup. |

Settings live in `~/Library/Application Support/AudioHub/state.json`. Developer notes are in `CLAUDE.md`.

## Known issues

- If the app crashes, macOS may stay on AudioHub Output. Pick another output in Sound settings, or relaunch
  AudioHub and use **Restore my real output now**.
- Not every app honours reported latency.
- Bluetooth headphones switch to low-quality call mode when an app opens their microphone.

## Licence

MIT, see [LICENSE](LICENSE). libASPL is MIT (with parts under Apple's licences), see `ThirdParty/libASPL/`.
