# Desktop widgets (W1)

Four WidgetKit widgets for the desktop and Notification Center (macOS 14.4+).

| Widget | Sizes | Shows | Buttons |
|---|---|---|---|
| Correction | small, medium | state, profile, output | correct / bypass; medium: switch profile (up to 4) |
| Target | medium, large | expected response against the target | switch target (4 / 5); a circular arrow marks one that needs a refit |
| Tonal balance | medium, large | average spectrum of about the last 10 minutes of playback against the target | refresh |
| Listening | small, medium | today's playback time and average LUFS, difference from the last 7 days; medium: minutes per hour | — |

## What widgets can't do

- **No live RTA or meter.** macOS draws a widget as a still image and allows an app a few dozen updates a day, so a
  moving spectrum is impossible. The tonal balance is the useful still version: an average says more than one frame.
- **No sound level at the ear.** The listening widget shows LUFS of the digital output and says so. It is not a dose and
  never says "safe" ([hearing-exposure-research.md](hearing-exposure-research.md)); tasks H1–H14 would add that.

## Design

`Sources/RTWidgets` holds the shared data, the views and the buttons' intents. `Sources/RoomtoneWidgets` is the
extension (it only declares the widgets). `Sources/RTAppKit/Models/WidgetPublisher.swift` is the app's side.

The two processes share `~/Library/Application Support/Roomtone/Widget/` (`WidgetStore`):

| File | Written by | Holds |
|---|---|---|
| `snapshot.json` | app | everything the first three widgets draw, and the answer to the last request |
| `listening.json` | app | seconds and energy per clock hour, for today and the 7 days before; older hours are dropped |
| `request.json` | widget | the last button press |

An App Group would be the usual way, but on macOS 15+ it needs a signing team, which Roomtone's releases don't have.
The sandboxed extension has a file exception for exactly this folder instead (`scripts/bundle.sh`).

**Buttons.** The intent runs in the extension, writes the request and waits. The app watches the folder, confirms
receipt, acts through `AppControlActions` / `retargetProfile`, then writes the new snapshot with the answer. WidgetKit
reloads the widget when the intent returns. Without a receipt within 2 s the widget says that Roomtone isn't running
(also after a crash); clicking it opens the app. Requests older than 10 s are never carried out.

**Updates.** Changes of state, profile, target or output reload only the widgets they affect. Tonal balance and
listening reload at most every 15 minutes, and only while placed and after something played. The spectrum is only
captured while its widget is placed. The listening log is always kept, so the widget has a history when it is added.

Safe mode and runs with `RT_APP_SUPPORT_DIR` don't feed the widgets.

## Checked and not checked

Checked: unit tests of both sides through the real files; offscreen renders (`RT_PREVIEW_ONLY=widgets … --render-previews`,
files `widget-*.png`); a sandboxed ad-hoc-signed process with the same kind of file exception can read and write the
folder and nothing next to it; macOS registers the built extension.

Not checked: the widgets on a real desktop (tinted and dimmed looks, real button presses, how often macOS lets them
update) and whether a click on a widget starts the app when it isn't running.
