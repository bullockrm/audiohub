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

## Install

No signed release yet, so build it yourself (below). Then open the app, go to **Setup**, click
**Install driver…** (asks for an admin password and restarts the macOS audio service), and grant the two
permissions it asks for:

- **Microphone**: macOS treats reading a virtual device as microphone access.
- **System Audio Recording**: needed to capture individual apps.

To remove the driver: `sudo scripts/uninstall_driver.sh`.

## Build

```sh
brew install xcodegen
xcodegen generate
open AudioHub.xcodeproj   # set your Team under Signing & Capabilities, build the AudioHub scheme
```

From the command line:

```sh
xcodebuild -project AudioHub.xcodeproj -scheme AudioHub -configuration Debug build
```

`scripts/package.sh` builds a signed Release zip (arm64 + x86_64). It signs with your Developer ID or Apple
Development identity if you have one (ad hoc otherwise) and can notarize with `NOTARY_PROFILE=`. An app that
isn't notarized needs `xattr -dr com.apple.quarantine /Applications/AudioHub.app` on another Mac.

Tests that run without Xcode (also on Linux):

```sh
scripts/test_dsp.sh            # DSP, plain + sanitizers
scripts/test_driver_ring.sh    # driver ring buffer
scripts/check_driver_syntax.sh # type-checks the driver against stub headers
```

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
