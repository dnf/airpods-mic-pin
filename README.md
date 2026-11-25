# AirPods Mic Pin

A macOS menu-bar app that keeps the system's default audio devices where you
want them. You give it a priority list for input and one for output; it keeps
each default on the first device in its list that's connected, and gives every
device back the last volume you set on it.

## Why

When a Bluetooth headset becomes the default input, macOS switches it from the
high-quality A2DP profile (stereo, music quality) to the hands-free profile
(HFP/SCO), which carries the microphone but makes playback sound like a phone
call and uses more battery. This happens whenever you connect AirPods, because
macOS makes them the default input as well as the default output.

AirPods Mic Pin watches the default input. When it changes to anything other
than the first available device in your input list and the app isn't paused,
it sets it straight back. Playback stays on the AirPods in A2DP.

The output list solves the opposite problem: when a headset or hearing aids
disconnect, macOS may move output to a device you can't hear (an audio
interface with nothing plugged in, say). With a list, it falls through to the
next device you chose instead.

## Build

Needs Xcode (or the command-line tools with Swift 6) on macOS 14 or later. No
third-party dependencies, no Xcode project.

```sh
swift build            # debug build
swift test             # unit tests for the decision logic
scripts/bundle.sh      # release build -> build/AirPods Mic Pin.app (ad-hoc signed)
scripts/bundle.sh --install   # ...and copy it to /Applications
swift scripts/make-icon.swift # regenerate Resources/AppIcon.icns (committed; only needed after editing the drawing)
```

## Run

```sh
open "build/AirPods Mic Pin.app"     # or /Applications/AirPods Mic Pin.app
```

The app has no Dock icon; look for the AirPods symbol in the menu bar. The
icon becomes a pause symbol when paused and a warning triangle when the forced
device is missing (or no built-in mic exists and none is chosen).

Menu:

- **Status lines**: the device each default is pinned to, or paused, nothing
  connected, not managed, or backing off.
- **Pause**: stop forcing both (use it when you want the AirPods mic for a call).
- **Input priority** / **Output priority**: an ordered list per direction. The
  first device in the list that is connected becomes the default; if it
  disconnects the app falls through to the next, and moves back up when a
  higher one returns. The device in use is checked; each entry has a submenu
  to Move Up, Move Down or Remove, and **Add input/output device** appends any
  connected device. Entries are stored by UID, so they survive reboots and
  reconnects, and a disconnected entry stays in the list marked "not
  connected".
  - An empty input list means "the built-in mic", the original behaviour.
  - An empty output list means output is not managed: macOS chooses.
  - Example: output = hearing aids, then display speakers, so when the hearing
    aids disconnect macOS can't leave the output on an audio interface with
    nothing plugged in.
- **Volume memory** (always on, even when paused): the app remembers the
  last volume you set on each device, separately for input and output, and
  puts it back whenever that device becomes the default again, whether the app
  switched to it, macOS did on connect, or you did. Only devices with a
  software volume take part (an audio interface with hardware knobs, or a
  display, usually has none). Changes in the first 2 seconds after a switch
  are ignored, so a device's start-up level doesn't overwrite your setting.
  The status line shows the current volume.
- **Launch at login**: registers the app with `SMAppService`. Install it in
  /Applications first. If macOS asks for approval, the menu offers a link to
  System Settings > General > Login Items.
- **About**, **Quit**.

**Macs without a built-in mic** (Mac mini, Mac Studio, Mac Pro): there is no
default, so add an input (for example your USB interface) to the input list.

## Logs

Everything goes to the unified log under subsystem
`io.github.dnf.airpods-mic-pin` (categories `app` and `audio`):

```sh
log stream --info --predicate 'subsystem == "io.github.dnf.airpods-mic-pin"'
log show --last 1h --info --predicate 'subsystem == "io.github.dnf.airpods-mic-pin"'
```

You'll see the listeners registering, the input and output devices (name, UID, transport)
at launch and whenever the list changes, each default input/output change, each
`forced default input: X -> Y` (or `output`), remembered and restored volumes, status changes, and sleep/wake.

## Known limitations

- **While not paused, nothing can use the AirPods mic through the default
  input.** Pause the app before a call on the AirPods, or pick the AirPods
  mic explicitly in the call app (see the next point).
- The app only changes the *system default* input. An app that selected the
  AirPods mic explicitly (or opened it before the switch) keeps using it, and
  the AirPods stay in HFP for as long as it does. The log notes when the
  headset was in use by some process at the moment of forcing.
- If something else keeps switching the input back (another utility, a call
  app), the app stops after 5 corrections in 10 seconds and backs off for 30
  seconds, rather than fighting forever.
- After wake, the app waits 2 seconds for Bluetooth to settle, then rechecks.

## Layout

- `Sources/MicPinCore`: pure decision logic (which device to force, whether to
  force now, the loop guard). No CoreAudio or AppKit; covered by `swift test`.
- `Sources/AirPodsMicPin`: the CoreAudio wrapper and the AppKit menu-bar app.
- `Resources/Info.plist`: bundle metadata (`LSUIElement` = menu-bar only).
- `scripts/bundle.sh`: assembles and ad-hoc signs the .app.

## License

MIT, see [LICENSE](LICENSE).
