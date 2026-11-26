# Qt Native iOS Shell: technical reference

Native iOS 26 Liquid Glass chrome (UIKit, Swift) over a Qt Quick / QML app that renders all
content at 120 Hz, plus exact ports of Flutter's iOS scroll physics and `CupertinoPageRoute`
to Qt. This file is the deep reference for people and AI agents who want the details: how
it is built, what was measured, what failed, and where the limits are. The friendly
overview is [README.md](README.md).

> Status: an **experiment, not a library**. It was vibe-coded with Claude Code (Claude Opus):
> code, measurements and docs come from AI agents orchestrated by Claude Code; a human set
> the direction, made the decisions and tested by hand on a real iPhone. Nothing here was
> reviewed to production standards. See [How this was built](#how-this-was-built).

Contents: [What it shows](#what-it-shows) ·
[Architecture](#architecture) · [Key findings](#key-findings) · [Limits](#limits) ·
[Build and run](#build-and-run) · [Switches](#command-line-switches) ·
[Measurements](#measurements-and-how-they-were-verified) · [Repository map](#repository-map) ·
[License](#license-and-credits)

Deeper docs: [docs/architecture.md](docs/architecture.md) (every component in detail) ·
[docs/findings.md](docs/findings.md) (the full, dated log of findings with all numbers) ·
[docs/measurement.md](docs/measurement.md) (frame log and screen probe) ·
[docs/switches.md](docs/switches.md) · [docs/flutter-reference.md](docs/flutter-reference.md)
(the Flutter behavior the ports follow).

## What it shows

A small music-player style app (400 songs, 4 tabs, song pages, a full player) whose
**content is Qt Quick** and whose **chrome is real UIKit**:

- **Tab bar with search tab:** a `UITabBarController` with Home, Radio, Library and a
  `UISearchTab`, in iOS 26's Liquid Glass, over the Qt view.
- **Player bar:** the tab bar controller's `bottomAccessory` with cover, title, artist,
  play/pause and next.
- **Navigation bar per tab** with the round glass back button and the page title. It mirrors
  the QML page stack, and its titles and back button move **frame by frame with Qt's page
  transition**, including while a finger drags the back swipe.
- **Full player card** that grows out of the player bar (own transition modeled on Apple
  Music's, measured from a screen recording), with a **second Qt window** (`QQuickView`)
  inside the native card, drag-to-dismiss and the dimmed background.
- **Native search field** (UIKit's Liquid Glass field and keyboard) whose text filters the
  Qt list live.
- **Touches pass through** the full-screen UIKit layer to Qt everywhere except the bars.
- **VoiceOver** reads both worlds in one order: navigation bar, Qt content, player bar,
  tab bar; escape gestures, page scrolls and focus moves work across the boundary.
- **Lock screen and Control Center:** Now Playing (title, artist, cover, position), remote
  commands, interruptions, unplugged headphones, background audio.
- **Flutter feel in Qt:** `BouncingScrollPhysics` and `CupertinoPageRoute` (incl. the back
  swipe) ported to C++, matching Flutter 3.41.7 numerically (max. deviation 1.0e-6 lp for
  scrolling, 1.0e-7 lp for page transitions).
- **120 Hz** on ProMotion with Qt 6.11, which needs two fixes (see findings).
- Edge blur (`EdgeBlur.qml`, `MultiEffect`) at the top and bottom screen edge, where the
  project started.

On macOS (and on iOS before 26) the same app runs with QML stand-ins for all bars.

## Architecture

```mermaid
flowchart TB
    subgraph UIKit["UIKit / Swift (ios/*.swift)"]
        direction TB
        Card["PlayerCardViewController<br/>(custom transition, glass card)"]
        Host["PassthroughHostView<br/>(hitTest: bars → UIKit, rest → nil)"]
        Tabs["UITabBarController<br/>tabs + UISearchTab + bottomAccessory (player bar)"]
        Nav["Per tab: BarTabViewController<br/>standalone UINavigationBar, titles driven by Qt"]
        Host --> Tabs --> Nav
    end
    subgraph Qt["Qt (C++ / QML)"]
        direction TB
        Main["Main window: QQuickWindow on QUIMetalView (CAMetalLayer)<br/>Main.qml, CupertinoNavigator, FlutterScroller"]
        Player["Second window: QQuickView with NowPlaying.qml<br/>(view reparented into the card)"]
    end
    subgraph Bridge["Bridges"]
        direction LR
        Swift["Swift controllers<br/>NativeChromeController, SystemMediaController"]
        ObjC["ObjC++<br/>nativechrome_ios.mm, systemmedia_ios.mm"]
        Single["QObject singletons<br/>NativeChrome, SystemMedia, FrameLog, ScreenProbe"]
        QML["QML state<br/>(single source of truth)"]
        Swift <--> ObjC <--> Single <--> QML
    end
    Root["Qt's root view (QIOSViewController)"] --> Main
    Root --> Host
    Card -. contains .-> Player
    Tabs -. presents .-> Card
```

Layering, bottom to top, inside Qt's root view controller:

1. **Qt's Metal view** (`QUIMetalView` with a `CAMetalLayer`) renders the whole content.
2. **`PassthroughHostView`** holds the tab bar controller's view, full screen. Its `hitTest`
   keeps a touch for UIKit only if it lands on a bar (or the search field); otherwise it
   returns `nil` and UIKit hands the touch to the Qt view below.
3. **`UITabBarController`** with clear backgrounds, so the bars' glass refracts Qt's pixels.
   Each tab holds a transparent `BarTabViewController` with a standalone `UINavigationBar`
   (`--native-nav=items`, default) whose height goes into `additionalSafeAreaInsets`.
4. **Player card** (`PlayerCardViewController`, `.custom` presentation) hosts the second Qt
   window's native view in a holder view; the card's glass, mask and content offset are set
   per display frame from closed-form springs.

**State stays in QML.** The native side only mirrors it: QML calls
`NativeChrome.push/pop/setTransition/setNowPlaying`, UIKit reports user actions back as
signals (`backRequested`, tab changes, `searchText`, player state). Every frame of a page
transition, `CupertinoNavigator` reports the top and lower page positions; the native bar
moves its title labels and back button with them in the same main thread turn.
`nativechrome_stub.cpp` and `systemmedia_stub.cpp` replace the native side on macOS (and
can model it for tests with `--native-stub`).

**Flutter-style motion in Qt.** `FlutterScroller` lies over each `ListView`
(`interactive: false`), takes touch, mouse and wheel, arbitrates like Flutter's gesture arena
between scrolling, row taps and the back swipe, and sets `contentY` from the ported
`BouncingScrollPhysics`. `CupertinoNavigator` replaces `StackView` and moves pages like
`CupertinoPageRoute`. Both run on `FrameClock`, one tick per frame from Qt Quick's animation
driver with nanosecond frame times. Details: [docs/architecture.md](docs/architecture.md).

## Key findings

Measured on an iPhone 15 Pro Max (ProMotion), iOS 27.0.1, Qt 6.11.3, unless noted. Full
context and raw data references in [docs/findings.md](docs/findings.md).

**Frame rate**

- **120 Hz needs two fixes with Qt 6.11.** Without `CADisableMinimumFrameDurationOnPhone`
  in the Info.plist iOS caps the app at 60 Hz. And Qt drives rendering from a
  `CADisplayLink` without `preferredFrameRateRange`, which then fires at 60 Hz although Qt
  reads the 120 Hz screen. A swizzle of `-[CADisplayLink addToRunLoop:forMode:]` asks for
  80–120 Hz. Key only: 55 fps; swizzle only: 57; both: 120.
- **UIKit's container transition costs Qt a vsync.** Mirroring the stack with a real
  `UINavigationController` (`--native-nav=vc`): push/pop 79.7–91.2 fps, 140–172 intervals
  over 12 ms per 8 episodes. Only changing a standalone bar's items: medians 113.8–118.8 fps.
  QML bars: 119.8–120.1.
- **Two exposed Qt windows switch Qt's animation driver from vsync to a timer** (Qt's
  `isExposed` ignores whether the view is in a `UIWindow`). Hiding the main window while the
  card covers it brings back one step per frame; the player window then runs its open and
  close transitions at medians of 116.6–119.4 fps.
- **A song change stalled the push by 55–127 ms** (median 66) on the main thread: stopping
  and preparing `AVAudioPlayer`, session activation, Now Playing, synchronous cover decodes.
  Moving them to a serial queue and loading images asynchronously: request to push median
  5.5–5.8 ms, first moving frame 38–43 ms after the tap (median; was 97.6).

**Native bars over Qt**

- **The glass stays in step while scrolling.** In 1409 display frames the bars' rects never
  changed, and Qt presented one frame per vsync (1387 of 1398 intervals exactly 8.33 ms).
  Whether the render server refracts the same display frame's Qt pixels cannot be read
  from inside the app (no public API returns the composited frame); the hand check passed.
- **A standalone `UINavigationBar` never animates on iOS 27.** `pushItem`/`popItem(animated:
  true)`, `setItems(animated:)`, inside `UIView.animate`, deferred, in a fresh bar without a
  view controller: always a swap in one display frame, no Core Animation animation. iOS 27's
  bar hosts its content in SwiftUI and animates item changes only inside a
  `UINavigationController` transition. So Qt drives the bar: push start offset median 0 ms
  (title tracking lag median 0), pops one frame early (−8.3 ms), back swipe +4.2 ms, the bar
  follows the finger.
- **States stay in sync:** 126 of 126 checks (every tab's native items vs. its QML stack)
  across push, pop, native back tap, back swipe, canceled swipe, swipes during a push and tab
  switches during transitions.
- **Touches:** checked by hand, bars at UIKit, everything else at Qt.
- **No more black starts with native bars:** 0 of 30 cold launches native, 0 of 30 QML
  (95 % upper bound 9.5 % each, Fisher p = 1.0).

**Full player card**

- **Apple's zoom transition is not Apple Music's, and it is not configurable.** Out of the
  glass accessory iOS 27 runs a glass morph whose body first narrows to about 330 pt and
  scales the card content down to 0.74–0.78 (via a portal, not a relayout). Out of a plain
  view it is a critically damped spring of response 0.29 s; Apple Music (measured from a
  screen recording) uses about 0.345 s, never gets narrower than the bar and does not scale
  the background. There is no public setting for the zoom's timing.
- **Own transition instead:** against the recording, width rms 2.2–2.9 pt and top edge rms
  2.0–2.6 pt; the Qt view keeps 430×932 pt and its safe area throughout.
- **Core Animation applies a layer's `sublayerTransform` to its mask, too:** the mask must be
  given in the content's own space, or it moves twice (glass top 253 pt, content edge 505 pt).
- **Embedding a second Qt window in UIKit** works with Qt 6.11's iOS plugin if you: move its
  view after creation (Qt adds every top-level view to its root view), show it with
  `showNormal()` and set the geometry yourself (`show()` maximizes), and set
  `Qt::WindowDoesNotAcceptFocus` (otherwise it becomes the focus window and raises itself).
  A transform on the Qt view itself is not supported; one on a parent is fine.
- **The safe area breaks if the Qt view moves as a `UIView`:** a moving frame or view
  transform changed its top inset every frame (0 to 59). Moving it through the holder
  layer's `sublayerTransform` keeps 59/34.
- **The zoom changes the presenter's safe area** (`insets 75 165` mid-transition), which
  made the main window relayout under the card; the insets are frozen while the card is up.

**Accessibility, media, build**

- **VoiceOver across both worlds:** before, the whole screen was one Qt element (the window
  title); after, home has 23 elements in the order nav bar → Qt → player bar → tab bar, and
  the audit passes 18 of 18 checks (142 of 142 in a longer version that also drives
  VoiceOver's actions). Qt appends rows created above the others, so the list is sorted top
  to bottom on every rebuild.
- **Lock screen and Control Center work** with plain Swift adapters and about 70 lines of
  ObjC++ bridge; checked by hand: title, artist, cover, play/pause/next, scrubbing,
  background playback, interruptions, unplugged headphones.
- **A Swift class exported to ObjC must not name an AVFoundation protocol** when the
  generated `NativeShell-Swift.h` is also read by a file that does not import AVFoundation;
  otherwise that ObjC++ file fails to compile.
- **UIKit adds display links on its own queue** (its in-process animation manager); reading
  the swizzle's link table on the main thread crashed (`EXC_BAD_ACCESS`) until it was locked.
- **CMake's Xcode generator builds Swift directly** (`enable_language(Swift)`), but does not
  enable ARC: the `.mm` files need `-fobjc-arc`.

**Flutter ports**

- `tools/compare_physics.py`: at most 1.0e-6 lp over all 14 scenarios plus a live fling on
  the real frame clock, all 14 gesture checks OK.
- `tools/compare_route.py`: at most 1.0e-7 lp and 7.6e-6 in alpha (push, pop, back swipes,
  release decisions as in Flutter, all logic checks OK).
- One deliberate deviation: the back swipe also starts while a page is still being pushed,
  as on native iOS (Flutter refuses it); the other curves are remapped so nothing jumps.

## Limits

- **Experiment.** Many paths were measured without touches; the drag dismissal, the
  player's dismissal gate and several touch interactions are only partly hand-checked (see
  "Open" items in [docs/findings.md](docs/findings.md)).
- **Search tab:** UIKit takes the search controller only from a view controller inside a
  `UINavigationController`, whose bar is hidden here; whether the iOS 26 bottom field always
  shows then is undocumented. Results do not scroll under UIKit's scroll edge effect (no
  `UIScrollView`), and UIKit cannot dismiss the keyboard on scroll by itself. The native
  search was tested by hand on the device (field and keyboard, live filtering, opening a
  result, back, Cancel); the QML path is verified on macOS.
- **Driven bar titles** are own labels: a very long title is truncated at 72 pt from each
  edge, not laid out as UIKit would.
- **Qt touch timestamps** are whole milliseconds (Flutter: microseconds), so real fling
  velocities can differ slightly from Flutter's.
- **The scroller takes every event** over a list: rows get a `tapped(x, y)`, controls inside a
  row get no touches. One finger at a time. Wheel and trackpad scroll without overscroll or
  fling.
- **VoiceOver audit:** without an assistive technology running, UIKit's own accessibility is
  not loaded, so its back button and tab items are only checked with VoiceOver on.
- **Not measurable from inside the app:** whether the glass and Qt's frame reach the same
  composited display frame (no public API for the composited frame).
- **Simulator:** Qt 6.11 ships simulator libraries for x86_64 only (Rosetta, iOS 17.5
  runtime), so it shows the QML bars.
- **Android:** built and drew the list with the blur early on; the emulator was not usable
  on the test machine and the build has not been re-verified since the native bars.

## Build and run

Requirements: macOS with Xcode 26 (iOS 26 SDK) for the native bars, CMake ≥ 3.21, Ninja,
Python 3, Qt 6.11.3 for macOS and iOS (with `qtshadertools`). With
[aqtinstall](https://github.com/miurahr/aqtinstall):

```sh
uvx --from aqtinstall aqt install-qt mac desktop 6.11.3 clang_64 -m qtshadertools -O ~/Qt
uvx --from aqtinstall aqt install-qt mac ios 6.11.3 ios -m qtshadertools -O ~/Qt
```

The covers in `covers/` are generated (`uv run --with pillow python tools/make_covers.py
covers`, uses a macOS system font) and checked in. The test tones are generated by
`tools/make_tones.py` at configure time for iOS (standard library only).

### macOS

```sh
~/Qt/6.11.3/macos/bin/qt-cmake -S . -B build-macos -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build-macos
open build-macos/NativeShell.app
```

### iOS device (native bars, iOS 26+)

Signing needs your Apple Development team ID: the OU field of your signing certificate,
not the ID in its name. Pick a bundle ID under a domain you own. Both are cache variables
without personal defaults; if `DEVELOPMENT_TEAM` is empty, choose the team in Xcode
(Signing & Capabilities). With a free personal team the profile expires after 7 days and
only three of its apps can be installed at once.

```sh
~/Qt/6.11.3/ios/bin/qt-cmake -S . -B build-ios-device -G Xcode \
  -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DQT_HOST_PATH=$HOME/Qt/6.11.3/macos \
  -DDEVELOPMENT_TEAM=<YOUR_TEAM_ID> -DBUNDLE_ID=<com.yourdomain.nativeshell>
xcodebuild -project build-ios-device/NativeShell.xcodeproj -scheme NativeShell -configuration Release \
  -sdk iphoneos -destination generic/platform=iOS -allowProvisioningUpdates build

D=<device id>   # xcrun devicectl list devices
xcrun devicectl device install app --device $D build-ios-device/Release-iphoneos/NativeShell.app
xcrun devicectl device process launch --device $D --console --terminate-existing \
  <com.yourdomain.nativeshell> --chrome=native --mode=off --debug
```

`--console` blocks until the app ends; Ctrl-C also ends the app on the device.

### iOS simulator (QML bars only)

```sh
~/Qt/6.11.3/ios/bin/qt-cmake -S . -B build-ios -G Xcode \
  -DCMAKE_OSX_SYSROOT=iphonesimulator -DCMAKE_OSX_ARCHITECTURES=x86_64 \
  -DQT_HOST_PATH=$HOME/Qt/6.11.3/macos
xcodebuild -project build-ios/NativeShell.xcodeproj -scheme NativeShell -configuration Release \
  -sdk iphonesimulator -arch x86_64 -derivedDataPath build-ios/dd CODE_SIGNING_ALLOWED=NO build
xcrun simctl boot <simulator id>   # an iOS 17.5 runtime (x86_64 support)
xcrun simctl install booted build-ios/Release-iphonesimulator/NativeShell.app
xcrun simctl launch booted com.example.nativeshell
```

### Android (not re-verified)

The CMake project has no Android-specific parts; the native modules fall back to stubs.
It was built with JDK 21, Android SDK 36, NDK 27.2.12479018 and Qt for Android
(`aqt install-qt mac android 6.11.3 android_arm64_v8a -m qtshadertools -O ~/Qt`):

```sh
A=$HOME/Library/Android/sdk
~/Qt/6.11.3/android_arm64_v8a/bin/qt-cmake -S . -B build-android -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DANDROID_SDK_ROOT=$A -DANDROID_NDK_ROOT=$A/ndk/27.2.12479018 -DQT_HOST_PATH=$HOME/Qt/6.11.3/macos
cmake --build build-android --target apk
```

### Tests (macOS)

```sh
python3 tools/compare_physics.py   # scroll physics vs. Flutter reference
python3 tools/compare_route.py     # page transitions and back swipe vs. Flutter reference
python3 tools/flutter_ref.py selftest
```

Both compare scripts start `build-macos/NativeShell.app` with a test switch and exit with
0 when every scenario is within its limit.

## Command-line switches

The most useful ones; the full list is in [docs/switches.md](docs/switches.md).

| Switch | Effect |
|---|---|
| `--chrome=native\|qml` | Native UIKit bars (default, iOS 26+) or QML bars |
| `--mode=mask\|stacked\|off` | Edge blur style |
| `--tab=<0..3>`, `--open=<i>`, `--open-player`, `--search=<text>` | Start state |
| `--autoscroll` | Continuous scrolling |
| `--demo`, `--demo-pose=home\|swipe\|player\|search` | Looping tour for a screen recording; still poses for screenshots (no debug pills) |
| `--frame-log`, `--debug` | Frame episodes with phases; plus geometry, insets, touch routing |
| `--nav-loop[=N]`, `--nav-sync[=N]`, `--player-loop[=N]` | Automated navigation and player loops (no touches) |
| `--chrome-trace[=<s>]`, `--black-check` | Per-display-frame trace of Qt and the native bars; black start check |
| `--a11y-audit`, `--a11y-log` | VoiceOver tree audit; focus log |
| `--physics-test`, `--route-test` | Flutter comparison tests |
| `--native-nav=items\|vc`, `--nav-anim=driven\|uikit`, `--player-zoom=…` | Alternatives that were measured and rejected |

## Measurements and how they were verified

- **Frame log** (`framelog.cpp`): frames per *episode* (a run of frames without a gap over
  50 ms), timed at `QQuickWindow::frameSwapped`, with per-phase medians/p95 (sync, render,
  swap, beginFrame wait, polish, main thread lateness after vsync). An idle app renders
  nothing, so frames per second over a window would mix animation and idle time.
- **Screen probe** (`screenprobe_ios.mm`, `--chrome-trace`): Qt's frames with the drawable's
  `presentedTime`, and per display frame (a `UIUpdateLink` after UIKit's commit) the
  presentation state of every navigation bar element; `tools/chrome_trace.py` turns that
  into "who moved when" per event.
- **Screen snapshots** (`drawViewHierarchy`, which includes Qt's Metal layer and the UIKit
  bars) for black starts and mid-transition checks.
- **Flutter references:** `tools/flutter_ref.py` is a standard-library-only Python port of
  the relevant Flutter classes, cross-checked with `flutter test` against the real SDK
  classes (max. deviation ≤ 5e-7 lp). The app's test modes feed fixed-timestamp touch
  sequences through the real Qt event path and compare frame by frame.
- **Raw data** in [`measurements/`](measurements): device logs and traces for each claim
  (large trace CSVs are xz-compressed; `tools/chrome_trace.py` reads them directly, e.g.
  `python3 tools/chrome_trace.py measurements/q4-nav-driven/driven1`). Logs were trimmed of
  personal data and the app's old working name was replaced; otherwise they are as recorded.
  The snapshot PNGs were dropped except two small montages.
- A VoiceOver hand-test script: [measurements/a11y/HANDTEST.md](measurements/a11y/HANDTEST.md).

## Repository map

| Path | What |
|---|---|
| `main.cpp`, `Main.qml` | App, tabs, song lists, song page, QML bars, test drivers |
| `NowPlaying.qml` | Full player content (second Qt window on iOS, overlay elsewhere) |
| `EdgeBlur.qml` | Edge blur with `MultiEffect` |
| `nativechrome.*`, `nativechrome_ios.mm`, `ios/NativeChrome.swift` | Native bars, player card, search, frame rate fix |
| `ios/Accessibility.swift` | VoiceOver tree audit |
| `systemmedia.*`, `systemmedia_ios.mm`, `ios/SystemMedia.swift` | Lock screen, Control Center, audio session |
| `flutterphysics.*`, `flutterscroller.*` | Flutter scroll physics and gestures (port) |
| `flutterroute.*`, `cupertinonavigator.*`, `RouteFrame.qml` | Flutter page transitions and back swipe (port) |
| `frameclock.*`, `framelog*`, `screenprobe*` | Frame clock and measurement |
| `physicstest.cpp`, `routetest.cpp` | Test modes for the compare scripts |
| `tools/` | Flutter reference, compare scripts, trace analysis, asset generators |
| `measurements/` | Raw device data behind the findings |
| `docs/` | Detailed docs |

## How this was built

The project was vibe-coded with [Claude Code](https://claude.com/claude-code) (Claude Opus).
All code, measurements and documentation were produced by AI agents orchestrated by Claude
Code. A human chose the direction, made the design decisions (for example: driven bar
instead of UIKit's container transition, the back swipe during a push, the own player
transition) and tested on a real iPhone by hand. Treat it as a well-measured experiment, not
as reviewed production code.

## License and credits

- MIT, see [LICENSE](LICENSE).
- Ports of Flutter (flutter/flutter, BSD-3-Clause, Copyright 2014 The Flutter Authors) are
  marked in their file headers; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- Qt is not included. It is available under commercial and open-source licenses (LGPLv3 /
  GPL). Note that iOS apps link Qt statically, which brings specific obligations under the
  LGPL; check [Qt's licensing page](https://www.qt.io/licensing/) and get your own advice.
  This is not legal advice.
- Covers and test tones are generated by `tools/make_covers.py` and `tools/make_tones.py`.
- Apple, iOS, UIKit, Liquid Glass and Apple Music are trademarks of Apple Inc.; Flutter is a
  trademark of Google LLC; Qt is a trademark of The Qt Company. This project is not
  affiliated with any of them.
