# AirPods Mic Pin

A macOS menu-bar app that keeps AirPods (and other Bluetooth headsets) in
high-quality audio by pinning the system's default **input** device to a
microphone you choose, normally the Mac's built-in mic.

## Why

When a Bluetooth headset becomes the default input, macOS switches it from the
high-quality A2DP profile (stereo, music quality) to the hands-free profile
(HFP/SCO), which carries the microphone but makes playback sound like a phone
call and uses more battery. This happens whenever you connect AirPods, because
macOS makes them the default input as well as the default output.

AirPods Mic Pin watches the default input. When it changes to anything other
than your chosen ("forced") input and the app isn't paused, it sets it straight
back. Playback stays on the AirPods in A2DP.

## Inspiration

This is a fresh Swift re-implementation of the idea behind
[AirPods Sound Quality Fixer](https://github.com/milgra/airpodssoundqualityfixer)
by milgra (Objective-C, Unlicense), which stopped working on recent macOS. No
code is copied from it. What changed and why:

| Original                                                     | Here                                                       |
| ------------------------------------------------------------ | ---------------------------------------------------------- |
| `AudioHardwareGetProperty`, `AudioDeviceGetProperty`, `AudioHardwareSetProperty` (deprecated since 10.6, unreliable now) | `AudioObjectGetPropertyData` / `AudioObjectSetPropertyData` |
| C callback + `kAudioHardwarePropertyRunLoop` set to NULL     | `AudioObjectAddPropertyListenerBlock` on the main queue    |
| `kAudioObjectPropertyElementMaster`                          | `kAudioObjectPropertyElementMain`                          |
| Persists the `AudioDeviceID` (changes across reboots and reconnects; a stale ID means it forces nothing or the wrong device) | Persists the device UID (`kAudioDevicePropertyDeviceUID`) |
| Default device = name contains "built" (current Macs say "MacBook Pro Microphone") | `kAudioDevicePropertyTransportType == BuiltIn` with input streams |
| GBLaunchAtLogin (`LSSharedFileList`, removed)                | `SMAppService.mainApp`                                     |
| Only listens to the default input                            | Also listens to the device list, so the menu stays current and a reconnecting forced device is picked up |
| No loop guard                                                | Debounce + back-off if something keeps switching it away   |

## Build

Needs Xcode (or the command-line tools with Swift 6) on macOS 14 or later. No
third-party dependencies, no Xcode project.

```sh
swift build            # debug build
swift test             # unit tests for the decision logic
scripts/bundle.sh      # release build -> build/AirPods Mic Pin.app (ad-hoc signed)
scripts/bundle.sh --install   # ...and copy it to /Applications
```

## Run

```sh
open "build/AirPods Mic Pin.app"     # or /Applications/AirPods Mic Pin.app
```

The app has no Dock icon; look for the AirPods symbol in the menu bar. The
icon becomes a pause symbol when paused and a warning triangle when the forced
device is missing (or no built-in mic exists and none is chosen).

Menu:

- **Status line**: forcing *device*, paused, forced input missing, or backing off.
- **Pause**: stop forcing (use it when you want the AirPods mic for a call).
- **Forced input**: every input device; the checked one is forced. Stored by
  UID, so it survives reboots and reconnects. Defaults to the built-in mic.
  A chosen device that is disconnected stays checked, marked "not connected";
  the app does nothing until it returns.
- **Launch at login**: registers the app with `SMAppService`. Install it in
  /Applications first. If macOS asks for approval, the menu offers a link to
  System Settings > General > Login Items.
- **About**, **Quit**.

**Macs without a built-in mic** (Mac mini, Mac Studio, Mac Pro): there is no
default, so pick a forced input (for example your USB interface) from the menu.

## Logs

Everything goes to the unified log under subsystem
`io.github.dnf.airpods-mic-pin` (categories `app` and `audio`):

```sh
log stream --info --predicate 'subsystem == "io.github.dnf.airpods-mic-pin"'
log show --last 1h --info --predicate 'subsystem == "io.github.dnf.airpods-mic-pin"'
```

You'll see the listeners registering, the input devices (name, UID, transport)
at launch and whenever the list changes, each default-input change, each
`forced default input: X -> Y`, status changes, and sleep/wake.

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
