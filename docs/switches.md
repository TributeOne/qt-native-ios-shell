# Command-line switches

All switches are optional. On macOS pass them to the binary
(`build-macos/NativeShell.app/Contents/MacOS/NativeShell --mode=off`), on an iOS device after
the bundle ID in `xcrun devicectl device process launch` (see [AI-README.md](../AI-README.md#build-and-run)).
Defaults are marked with *.

## Appearance and start state

| Switch | Effect |
|---|---|
| `--mode=mask*\|stacked\|off` | Edge blur at the top and bottom screen edge. `mask`: one full-strength blur, opaque for the outer half, then faded out (like CSS `backdrop-filter` plus a gradient mask). `stacked`: four blurs of rising strength, each reaching one band further (a progressive blur). `off`: none. Also the left pill. |
| `--only=top\|bottom` | Edge blur at one edge only. |
| `--chrome=native*\|qml` | Native UIKit bars (iOS 26+) or the QML bars. Native falls back to QML where it is unavailable (macOS, older iOS). Also the "Native/QML" pill. |
| `--tab=<0..3>` | Start tab: Home, Radio, Library, Search. |
| `--open=<song index>` | Open a song's detail page at start. |
| `--scroll=<px>` | Initial scroll position. |
| `--autoscroll` | Scroll continuously (frame rate tests). |
| `--search=<text>` | Select the search tab and type the text after 1.5 s (test hook). |
| `--open-player` | Open the full player 2 s after start. |
| `--demo` | For screen recordings: no pills or fps labels, and a scripted tour in a loop (about 27 s): Home flung down and back up into the bounce, a song page and back by a swipe, another and back by the back button, the full player, a search typed letter by letter and canceled. Plays the test tones. |
| `--demo-pose=home\|swipe\|player\|search` | For screenshots: like `--demo`, but one still pose: Home scrolled under the bars, a song page stopped 45 % into its pop (`--route-freeze-pop`), the full player, the search tab with keyboard and results. |

## Native bars (iOS)

| Switch | Effect |
|---|---|
| `--native-nav=items*\|vc` | How the native navigation bar follows the QML page stack. `items`: one standalone `UINavigationBar` per tab, only its items are pushed and popped. `vc`: a `UINavigationController` per tab that pushes transparent view controllers (UIKit's container transition; costs Qt a vsync, see findings). |
| `--nav-anim=driven*\|uikit` | With `items`: who moves the bar's titles and back button. `driven`: Qt, every frame, in step with the page. `uikit`: `pushItem`/`popItem(animated:)`, which iOS 27 does not animate. |
| `--a11y-order=sorted*\|qt` | Sort Qt's accessibility elements top to bottom, or keep Qt's order. |

## Full player (iOS)

| Switch | Effect |
|---|---|
| `--player-style=zoom*\|sheet\|cover` | Presentation: zoom out of the player bar, page sheet, or `.coverVertical` (comparison only). |
| `--player-zoom=custom*\|bar-fixed\|bar\|proxy\|top\|wide\|wide-top` | The card's transition. `custom`: own transition (glass card grown out of the player bar, Apple Music geometry). The others use UIKit's zoom with different source views; see [architecture.md](architecture.md#native-bars-ios-26). |
| `--player-create=warm*\|start\|open` | When the player's Qt window is created: 1 s after start and rendered once, at start, or on open. |
| `--player-presentation=over*\|full` | `.overFullScreen` or `.fullScreen` (zoom only). |
| `--player-gate=on*\|off` | Refuse the interactive dismissal over the queue list and the sliders. |
| `--player-hide-main=on*\|off` | Hide the main Qt window while the card covers it (keeps Qt's animation driver on vsync). |

## Logging and diagnostics

| Switch | Effect |
|---|---|
| `--frame-log` | Frame intervals per episode (`frames:`, `phases:`, `nav:` lines); see [measurement.md](measurement.md). |
| `--debug` | `--frame-log` plus window geometry, insets and, with native bars, each touch as `NativeChrome hit <class> -> UIKit\|Qt`. |
| `--shot=<png>` | Grab the window after 2.5 s and quit. Qt content only, no UIKit bars. |
| `--chrome-trace[=<s>]` | Per display frame: Qt's presented frames and the native bars' presentation state; saved into the app's Documents (with `--nav-sync` at its end, else after `<s>` seconds). Read with `tools/chrome_trace.py`. |
| `--black-check[=<name>]` | Snapshot the screen at 0.5, 1.5 and 3 s, log the black pixel share, save quarter-size PNGs, quit. See `tools/black_starts.sh`. |
| `--a11y-audit` | Walk the accessibility tree as VoiceOver does, check order and labels, quit. |
| `--a11y-log` | Log VoiceOver focus, escapes, scrolls and posted notifications. |
| `--player-trace` | Log the player card's rect every frame of its transitions. |
| `--player-probe` | Log the morph's scale in each `UIUpdateLink` phase of the first 60 updates. |
| `--player-snap` | (`custom`) Grab the screen half way through each transition into Documents. |
| `--player-shot=<file>` | Grab the native player window 1.5 s after it opened, into Documents. |

## Automated tests and loops (no touches needed)

| Switch | Effect |
|---|---|
| `--physics-test=<scenario\|all>` | Scroll physics test with synthetic touches; `--physics-out=<csv or dir>`, `--physics-dpr=<x>`. Used by `tools/compare_physics.py`. |
| `--route-test=<scenario\|all>` | Page transition test with real `QTouchEvent`s; `--route-out=<csv or dir>`. Used by `tools/compare_route.py`. |
| `--native-stub` | Let the macOS stub model the native side (counts `NativeChrome` calls, models the native stacks). Needed by `--route-test=logic`. |
| `--route-freeze=<ms>` | With `--open`: stop the push at that time (`--route-freeze-pop`: its pop). For `--shot`. |
| `--nav-loop[=N]` | After 2 s, N times (8) open a song page and go back, one step every 1.2 s; logs `nav-loop: done`. Variants: `--nav-loop-swipe` (back by a real swipe), `--nav-loop-no-native-nav` (without `NativeChrome.push/pop`), `--nav-loop-same-song`. |
| `--nav-sync[=N]` | After 2 s, N times (2) a 21-step script (push/back, native back tap, back swipe, swipe given up, swipe during a push, tab switches during a push and a swipe); before each step compares every tab's QML stack with its native bar (`nav-sync: check <k> ok` or `MISMATCH`), then quits. `--nav-sync-snap` adds screen snapshots after the first push, pop, back tap, swipe and canceled swipe. |
| `--player-loop[=N]` | After 2.5 s, N times (6) open and close the full player by code, one step every 2 s; logs `player-loop: done`. |
| `--player-drag-test=back\|close` | (`custom`) A close request drags the card down by code instead. |
