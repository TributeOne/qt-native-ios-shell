# Findings

Everything below was measured on an iPhone 15 Pro Max (ProMotion, 120 Hz) with iOS 27.0.1
unless stated otherwise, in October 2026, with Qt 6.11.3. Raw logs and traces are in
[`measurements/`](../measurements) (see [measurement.md](measurement.md) for the tools). Dates are
kept as recorded; "by hand" means a person checked it on the device.

## The six questions

The native-bars experiment set out to answer:

1. Does the native glass refract and tint Qt's Metal content underneath?
2. Does the glass stay in step while scrolling (`--autoscroll`), without lagging a frame?
3. Do touches arrive correctly: bars at UIKit, everything else at Qt? (The riskiest point,
   since a whole `UITabBarController` lies over Qt.)
4. Can the back button and title animation be kept in sync with the QML page stack?
5. What does it cost in frame rate, also together with `EdgeBlur`?
6. Does the black start (see below) happen more often with native bars?

## Log of findings

In the order they were found; later entries supersede earlier ones where they say so.


- The capture must include an opaque background. Capturing only the list leaves the
  blurred copy transparent where text was, and the sharp text shows through.
- On iOS with the window expanded under the status bar, two live captures without a fixed
  `textureSize` rendered a black screen. A fixed `textureSize` fixed it; a black start
  still happened once in about eight launches in the Rosetta simulator.
- Android builds, installs and draws the list with the blur, but the emulator was not
  usable: the Mac had nearly all of its 18 GB swap in use, System UI stopped responding,
  covers had not loaded yet and the counter showed 14 fps. Retest when the Mac is idle.
- Native bars build: Swift through CMake's Xcode generator worked directly
  (`enable_language(Swift)`). Xcode does not enable ARC for CMake targets, so
  `nativechrome_ios.mm` needs `-fobjc-arc` set explicitly.
- Signing: the development team ID is the OU field of the signing certificate, not the ID
  shown in its name (`Apple Development: … (XXXXXXXXXX)`). Apple may reject a bundle ID that
  is registered elsewhere; pick one under a domain you own.
- Device logs (iPhone 15 Pro Max, iOS 27.0.1), 15 s each: `--chrome=native` with
  `--mode=off`, with `--mode=mask --autoscroll` and with `--open=5`, plus `--chrome=qml
  --mode=off`, all started without a crash, QML error or `NativeChrome` warning. Window
  430×932 pt, safe area 59/34. The native bars report `insets 113 139` (top: status bar
  plus navigation bar; bottom: tab bar plus player bar), after the steps `0 58`, `0 76`,
  `0 139` during setup. No touches were made, so no `NativeChrome hit` lines yet; the
  frame rate shows only in the UI.
- Frame rate on ProMotion (iPhone 15 Pro Max): the counter stopped at 55 to 57 fps. Two
  causes, both needed: without `CADisableMinimumFrameDurationOnPhone` in the Info.plist
  iOS caps the app at 60 Hz (`ios/Info.plist.in`, Qt's template plus that key, set as
  `MACOSX_BUNDLE_INFO_PLIST`). And Qt 6.11 drives QQuickWindow updates from a
  `CADisplayLink` in `QIOSScreen` without a `preferredFrameRateRange`, which then fires at
  60 Hz although Qt itself reads the 120 Hz screen (`QSG_INFO`: `using vsync: 8.33 ms`,
  then `animation driver switched to timer mode`). `nativechrome_ios.mm` swizzles
  `-[CADisplayLink addToRunLoop:forMode:]` to ask for 80 to 120 Hz. With both: `qml: fps
  120` for native and QML bars, each with `--mode=off` and `--mode=mask` (`--autoscroll`,
  value of the second second after start). Key only: 55; swizzle only: 57.
- Checked by hand on the device: the native glass looks good over the Qt content
  (question 1), and touches arrive correctly, bars at UIKit, everything else at Qt
  (question 3).
- Frame rate (question 5): 120 fps with native bars, also with `EdgeBlur` `mask`; the
  counter does not go higher, so any cost below that is not visible. `stacked` not
  measured.
- Questions 2, 4 and 6 (2026-10-26, iPhone 15 Pro Max, iOS 27.0.1, no touches; Screen probe;
  raw data in `measurements/`). Also hand check on the device by the author, 2026-10-26:
  passed.
- Question 2, glass in step while scrolling: yes, as far as it can be measured from inside
  the app. `--chrome=native --mode=mask --autoscroll --chrome-trace=12` (`measurements/q2-scroll`):
  in 1409 display frames the rects of navigation bar, tab bar, player bar and Qt view never
  changed (0 changes; the bars do not move while scrolling, there is no `UIScrollView` for
  UIKit to follow), and over the 2 × 9000 frames of the question 4 runs neither. Qt presented
  1401 frames, 1387 of 1398 intervals exactly one vsync (8.33 ms), 1396 on the vsync grid,
  frame begin to presentation median 17.5 ms (p95 24.5). So the glass has one Qt frame per
  display frame below it and nothing of its own that could lag. Whether the render server
  refracts the Qt frame of the same display frame cannot be read from inside the app: no
  public API returns the composited display frame (`drawViewHierarchy` composites anew, so
  it agrees by construction). The glass is a backdrop the render server draws in the same
  pass from the layers below it, the Metal layer's current drawable included; that part
  rests on this and the hand check.
- Question 4, back button and title in step with the page stack: the states yes, the motion
  no. `--nav-sync=3 --chrome-trace` twice (`measurements/q4-nav-sync/run1|2*`): 126 of 126
  checks matched (every tab's native items, count and top title, against its QML stack),
  after push and back, the native back button, a back swipe, a swipe given up, a swipe
  during a push, tab switches during a push, after navigation and during a swipe. Motion:
  with `--native-nav=items` (default) UIKit does not animate `pushItem`/`popItem(animated:
  true)` of the standalone bar on iOS 27: title and back button change from one display
  frame to the next (all 144 events, 0 frames of motion; no Core Animation animation on any
  layer of the window besides the tab bar glass's permanent match animations; no copies or
  portals in the bar's band). `--nav-sync-snap` shows the same on screen
  (`measurements/q4-nav-sync/snapshots`: events and log; the snapshot PNGs are not part of
  this repository; each
  snapshot blocks the main thread about 100 ms, so the 7 per event land 14 to 750 ms after
  the call): after a pop and a native back tap every snapshot shows the bar's end state,
  while in the second to fourth (about 120 to 370 ms) the edge of the popping Qt page still
  crosses the band. The same probe with `--native-nav=vc` (`vc-*`) does see
  UIKit's container transition (title slides, back button fades, a portal view, 54
  animations), so the probe is not blind to it. Timing, medians (min..max) of both runs, all
  in display time: the bar changes 29 to 30 ms after the call (26..41; push up to 175 ms when
  the song change blocks the main thread before the commit); Qt's page first moves on the
  display 55 ms after a pop or back tap (43..61) and 110 ms after a push (76..207, the push
  includes the song change: Now Playing, the audio track); so the bar leads by 2 to 4
  frames on a pop (median 21 to 25 ms) and by 1 to 12 frames on a push (median 62 to 75 ms).
  Qt's lag is its pipeline: the route's ticker starts in the frame after the call (Flutter's
  Ticker) and a frame takes about 2 vsyncs from begin to the display. Back swipe: the bar
  changes at the release decision (`gesturePopped`), 229 to 317 ms after the page started
  to follow the finger; given up: no native change, as intended. Tab switch: bar and Qt
  content within 2 frames (median −4 ms). Durations: Qt's push and pop move for 467 to
  475 ms on the display (500 ms Flutter curve, the last fractions of a point not counted),
  the native bar for 0 ms; for comparison UIKit's own transition (`vc`) moves the bar
  items about 500 ms on push and 700 ms on pop (spring with a long tail, until under 0.1 pt).
  No run ended in a mismatched state. Resolved since, see the next point.
- Native bar transition driven by Qt (2026-10-26, iPhone 15 Pro Max, iOS 27.0.1). Root
  cause of the missing animation: iOS 27's navigation bar hosts its content in SwiftUI
  (`NavigationBarContentView` > `NavigationBarTransitionContainer`,
  `PlatterContainerHostingView<NavigationBarPlatterContent>`) and animates item changes only
  as part of a `UINavigationController` transition. A probe that sampled the title's and back
  button's presentation rects for 90 display frames after each call saw one change in one
  frame for every variant: `pushItem(animated: true)` as before (in a window, animations
  enabled, no `CATransaction` with disabled actions, no inherited animation), called one turn
  later (`DispatchQueue.main.async`), inside `UIView.animate`, after `layoutIfNeeded`,
  `setItems(animated: true)`, with actions forced on, and a fresh standalone bar added straight
  to the window (no view controller, with and without a delegate), push and pop. No Core
  Animation animation appears either. There is no public switch for it, so the bar is driven
  from Qt instead (Native bars, `--nav-anim=driven`), which also is the only way to follow the
  finger: UIKit's own interactive bar transition exists only inside its container transition,
  which costs the frame rate (`vc`). `--nav-sync=3 --chrome-trace`, 2 runs
  (`measurements/q4-nav-driven/driven1|2*`, 126 of 126 checks ok); medians (min..max) of
  both, display time; d = native motion start − Qt's first moving frame, track = lag of the
  title riding on the page behind Qt's presented page x, per display frame: push d 0 (−12.5..0)
  ms, track 0 (−33..0); back button and pop by code d −8.3 (−16.7..0), track −8.3 (one frame
  early); back swipe d +4.2 (−33..+8.3), track 0 (−25..+8.3), the bar follows the finger;
  swipe given up d +4.2, track −8.3, the titles and the back button go back with the page.
  Qt moves for 467 ms, the native bar for 483 to 492 ms (it counts until its last 0.1 pt or
  alpha step; Qt's end is under 0.5 pt). The remaining frame on pops is Qt's pipeline: its
  render phase takes about 8 ms per frame during most pops (also before this change), so its
  frame reaches the display a vsync later than in a push; a fixed delay on the native side
  would put pushes and swipes a frame late instead. Outliers of 2 to 4 frames came from
  single runs with Qt latency spikes (p95 begin → presented 33 ms in `driven1`, 25 ms in
  `driven2`). Snapshots (`measurements/q4-nav-driven/snapshots`, top band montages; the repository keeps
  `montage-step0-push.png`, downscaled, and `montage-step5-swipe.png`): mid push the root title at its parallax, fading, the new
  title on the page's edge and the back button half faded in; mid swipe the same backwards
  with the page under the finger; the canceled swipe back at rest. `--nav-anim=uikit`
  (`uikit*`) still swaps in one frame (native duration 0), `--native-nav=vc` (`vc*`) still runs
  UIKit's transition. Frames (`measurements/nav-loop-driven`, `--nav-loop --frame-log`, 2
  runs): push median 118.3 and 118.6 fps (114.4 to 120.2), pop 116.5 and 114.8 (112.5 to
  119.0); `--nav-loop-swipe`: push 117.4, swipe 117.7 (112.1 to 118.5).
- Push stall on a song change (2026-10-26, same device). The `nav:` line (Frame rate
  measurement) showed what the episodes hide: `openSong` held the main thread 55 to 127 ms
  (median 66) before the push (`measurements/nav-loop-driven/before-stall.log`), the first
  moving frame 89.5 to 177 ms (median 97.6) after the tap, against 35 to 43 ms for a pop.
  Split with timers on the device: `SystemMedia.setTrack` 23 to 34 ms (stopping the old
  `AVAudioPlayer`, `prepareToPlay` about 10 ms, Now Playing), `play` 25 to 28 ms (session
  activation and play; the first one 71 ms), `NativeChrome.setNowPlaying` 2 to 6 ms (cover
  decode), and about 7 ms of covers that `NowPlaying.qml` (the warmed player window) and the
  hidden QML mini bar decoded synchronously. Now: the player, the activation and Now Playing
  run on `SystemMediaController`'s serial queue (the cover image is decoded there too), the
  player bar's cover is decoded on a global queue and applied when ready (unless a newer song
  came), and those `Image`s load `asynchronous`. After (3 runs of 8 pushes): request → push
  2.5 to 23.6 ms (median 5.5 to 5.8; the first push of a run 15 to 24 ms), first moving frame
  34.5 to 77.5 ms after the tap (medians 38 to 43); in the trace Qt's page first moves on the
  display 58 ms after the push call (median, was 109), pops 47. Lock screen: the logged
  `MPNowPlayingInfoCenter` values follow every song (`Song <n> / Artist <n>`, duration 30 s,
  artwork, rate 0 after the track change and 1 after play), and at a track's end the next
  song loads and plays (`track-end.log`). Not checked by hand after the change: remote
  commands, interruptions and unplugged headphones (their code paths changed only in where
  the player calls run).
- Crash found in these runs (`EXC_BAD_ACCESS` in `NSHashTable` from
  `nativeshell_addToRunLoop:forMode:`): UIKit's in-process animation manager adds display links
  on a queue of its own, while the frame log read the swizzle's weak table on the main thread.
  The table is now only touched under a lock (`nativechrome_ios.mm`).
- Question 6, black start more often with native bars: no. `tools/black_starts.sh
  measurements/q6-black-start 30` (default mode `mask`, the one with the edge blurs' live
  captures that caused the black start; 30 cold launches per variant, interleaved,
  `--terminate-existing`): native 0 of 30, QML 0 of 30, 95 % upper bound 9.5 % each, Fisher
  p = 1.0. In every snapshot (0.5, 1.5 and 3 s) at most 0.51 % of the pixels were black
  (the covers' dark pixels), in the whole window and in each band; first frame 150 to 164 ms
  after QML's start with native bars, 152 to 251 ms with QML bars (medians 154). Why a screen
  snapshot: a black start is what the user sees, and `drawViewHierarchy` includes Qt's Metal
  layer and the UIKit bars (the snapshots showed list, edge blur and glass bars; PNGs not included here),
  while `--shot` (`grabToImage`) renders the scene again and so could miss it. Limits: a
  black phase shorter than the first 0.5 s is not seen; 0 of 60 only bounds the rate (under
  about 5 % for both together), it does not show the device never does it (the earlier black
  start was 1 in about 8 in the Rosetta simulator). One calibration launch before the batch
  (`--chrome=qml --black-check`) logged nothing and did not quit within 40 s; it did not
  happen again in the 60 launches or any other run.
- Push and pop with native bars after these changes (`--nav-loop --frame-log`, 2 runs,
  `measurements/nav-loop`): push median 117.9 and 117.8 fps (114.9 to 121.5), pop 117.8 and
  117.7 (115.9 to 120.7), as before. `tools/compare_physics.py` and `tools/compare_route.py`
  pass unchanged.
- Scrolling and page transitions follow Flutter 3.41.7 (stable, framework
  `cc0734ac`). "Exact" means: on macOS `tools/compare_physics.py` gives at most 1.0e-6 lp
  over all 14 scenarios plus `live-fling` (fling-v difference 0, momentum velocity
  3.9e-4 lp/s of 5013.867, all 14 gesture checks OK). `tools/compare_route.py` gives at most
  1.0e-7 lp and 7.6e-6 in alpha (push, pop, five back swipes, all release decisions as in
  the reference, 26 logic checks OK). Both scripts were run 2026-10-26 and pass.
- Known limits: Qt gives touch timestamps in whole ms (`QEventPoint::timestamp()`), Flutter
  in µs, so real velocities can differ slightly from Flutter's (the tests use exact ms
  times). The scroller lies over the list and takes every event: rows only get a
  `tapped(x, y)`, so controls inside a row get no touches. One finger at a time; a second
  one is ignored. Hiding a tab during a back swipe cancels the touch, and the swipe then
  ends by position like Flutter's `dragEnd(0)` (half way or more: pop). With native bars and
  `--nav-anim=uikit` the navigation bar's title and back button change in one frame without
  animation while Qt's page moves for 500 ms (question 4 below); with `vc` UIKit's own
  animation runs, not in step with Qt's. The driven bar (default) moves its own title labels:
  a very long title is truncated at 72 pt from each edge, not laid out as UIKit would. Wheel and trackpad (macOS) scroll clamped to the range: no overscroll, no fling.
- Device starts 2026-10-26 (iPhone 15 Pro Max, build of 04:30, 15 s each): `--chrome=native
  --mode=off --debug`, the same with `--open=5`, `--chrome=qml --mode=off` and
  `--chrome=native --mode=off --autoscroll` ran without a crash, QML error or warning.
  Geometry and insets as above (`insets 113 139`). Touches made during the `--debug` runs
  all logged `NativeChrome hit UIView -> Qt`. The fps value is logged only with `--shot`
  (after 2.5 s): with `--autoscroll --shot=shot.png` `qml: fps 120` for native and QML bars.
  Single physics scenarios without `--physics-out` print to stdout; device CSVs through
  `compare_physics.py --csv-dir`: `fling` 0, `live-fling` 5.0e-7 lp on the real frame clock
  (351 frames, median 8.334 ms; one 82 ms gap at 700 ms and seven 16.6 ms steps up to
  984 ms, without touches). `--route-test=logic` needs `--native-stub` and so does not run
  on the device.
- Open, to check by hand on the device: scrolling feel (drag, fling, bounce at both ends,
  fling stopped by a touch), row taps and taps during a fling, the back swipe from the left
  edge (complete, cancel, fast flick) and whether the native navigation bar follows it, the
  native back button during and after a swipe, a tab switch during a swipe, and whether the
  frame gaps at the start of a fling show.
- Lock screen (2026-10-26): plain Swift system adapters (`SystemAudioSession`,
  `SystemNowPlaying`, `SystemRemoteCommands`, `SystemAudioNotifications`) behind small
  protocols, plus interruption and route mappings, ported to the Qt app with almost no
  change; no background task is needed (the audio background mode is enough while playing).
  About 150 lines of `SystemMediaController` drive them with the placeholder player. Bridge:
  about 70 lines ObjC++. One pitfall: `NativeShell-Swift.h` is read by both bridges, so a Swift
  class exported to ObjC must not name an AVFoundation protocol (`AVAudioPlayerDelegate`
  sits in a private helper class); otherwise `nativechrome_ios.mm` fails to compile.
- Device start (iPhone 15 Pro Max, `--chrome=native --open=3`, 15 s) logged
  `SystemMedia: category AVAudioSessionCategoryPlayback, mode AVAudioSessionModeDefault,
  options 0` and `SystemMedia: session active, other audio playing: false`, no error. With
  `--chrome=native --mode=off --autoscroll --shot=…` still `qml: fps 120`.
- Confirmed on the device (iOS 27.0.1, 2026-10-26), checked by hand: lock screen and
  Control Center show title, artist and cover; play, pause, next and the position slider
  work from there, and the player bar follows; playback goes on in the background and with
  the device locked, and the next song follows at the end; a call or Siri pauses and
  resumes; unplugging headphones pauses.
- Deliberate deviation from Flutter (user decision 2026-10-26): the back swipe also starts
  while a page is still being pushed, as on native iOS; waiting for Flutter's 500 ms felt
  too slow. In Flutter `popGestureEnabled` refuses it (`widgets/routes.dart:1913`). During
  the push the strip lies at the screen's left edge (the page has not arrived there yet) and
  still needs the 18 lp slop, so a tap at the edge does not stop the push. On the grab the
  push stops and the controller is set to the top page's visible value
  `fastEaseInToSlowEaseOut(v)`, so the top page stays put and then moves linearly like any
  swipe. The page below, the shadow and the barrier showed other curves of `v`
  (`linearToEaseOut`, `ease`); setting only the controller would make them jump (grab at
  100 ms: page below 4.7 lp, barrier alpha 0.05). Each of them is therefore mapped
  piecewise linearly through (0, 0), (grab value, its visible value), (1, 1): no jump in the
  grab frame, all follow the finger without drifting on their own, and they meet Flutter's
  linear values at both ends, so the end states are Flutter's. A short time-based blend was
  rejected because it moves things while the finger stands still. Release, fling threshold,
  > 0.5 rule and the 350 ms drop are Flutter's; a cancel lets the page run to the end in
  350 ms. Only during a push, not during a pop. Arena: touches are measured in window
  coordinates (the page moves during a push; Flutter's recognizers do the same). Qt Quick
  skips a subtree for a touch outside it, so the scroller keeps an empty touch-accepting
  child far to the left and widens `contains()` to the strip. Native bar: a completed swipe
  still makes exactly one `NativeChrome.pop`, but it can now come while UIKit still animates
  the push of that page; `NativeChromeController` then waits for the transition's end
  (`transitionCoordinator`) and pops that very page (or takes it out of the stack if another
  came on top); a back tap that pops it meanwhile is not reported a second time.
- Tests 2026-10-26 (macOS): `tools/compare_route.py` with four new scenarios
  `during-push-{100,250}-{complete,cancel}` (grab 100 or 250 ms after the push started, real
  `QTouchEvent`s): push frames up to the grab as Flutter's, jump in the grab frame 0.0 lp and
  alpha 0.0, controller = `fastEaseInToSlowEaseOut(v)` to 5e-11, decisions as the reference,
  release frames against `flutter_ref.py backswipe` from the release value (max 1.0e-7 lp,
  7.6e-6 alpha), native pops 1 or 0. The logic check "push running: no back swipe" is now
  "back swipe grabs the page" (29 checks). All other scenarios and
  `tools/compare_physics.py` unchanged and pass. Device (iPhone 15 Pro Max, 15 s each):
  `--chrome=native|qml --mode=off --autoscroll --shot=…`, also with `--open=5`, all
  `qml: fps 120`; `--chrome=native --mode=off --debug` without error or warning. Without
  `--autoscroll` the counter logs `fps 1`: nothing requests frames while idle. The counter
  averages one second, so a 500 ms push or a 350 ms drop alone cannot show 120.
- Frame log on the device (2026-10-26, iPhone 15 Pro Max, 15 s each, `--mode=off --autoscroll
  --frame-log`): `thermal=nominal lowPower=0`, `maximumFramesPerSecond=120`, one display link
  (Qt's) with range 80/120/120. Native and QML bars: after a start-up episode of about
  100 fps (render p95 16.5 ms), every 2 s part 119.3 to 120.1 fps, median 8.33 ms, link
  period 8.34 ms, 0 to 2 intervals over 12 ms. Autoscroll alone does not drop; the episode
  lines of a hand-made push or pop show what the counter could not.
- Native page change without UIKit's container transition (2026-10-26, iPhone 15 Pro Max,
  `--chrome=native --mode=off --frame-log --nav-loop`, 8 pushes and 8 pops per run, medians
  over the episodes): with `--native-nav=vc` (view controllers pushed and popped)
  push/pop ran at 91.2/79.7 fps (back) and 86.5/90.2 (swipe), p95 17.1 ms, render p95
  16.5 to 16.8 ms, 140 to 172 intervals over 12 ms per 8 episodes: the container transition
  over the Metal layer costs a display frame. With `--native-nav=items` (only the bar's items
  change) two runs each: 117.8/118.8 and 115.3/116.5 fps (back), 116.3/114.4 and 116.3/113.8
  (swipe), lowest episode 105.9, p95 8.7 to 12.3 ms, render p95 4.8 to 10.4 ms, 11 to 36 slow
  intervals per 8 episodes. QML bars: 120.0/120.1 and 119.8/120.0, 1 to 5 slow. `items` is the
  default since. With `--debug` the bar's item count followed the stack at every step (2 after
  each push, 1 after each pop or swipe, no correction by `setItems`).
- Full player as a second Qt window in a native card (2026-10-26, iPhone 15 Pro Max, iOS
  27.0.1, no touches). `--open-player --frame-log --debug`: the card is presented by
  `QIOSViewController` with `.overFullScreen`; the Qt view in it is 430×932 pt, `contentScale`
  3, Metal drawable 1290×2796, safe area 59/34, no transform; `--player-shot` gives a sharp
  1290×2796 image. `--player-loop` (2 runs, 12 opens and 12 closes, main window idle and
  hidden while open): player window during the open transition 115.0 to 118.0 fps (median
  116.9), close 115.6 to 118.9 (117.4), open and idle 118.0 to 119.9, 0 to 7 intervals over
  12 ms per episode; the zoom transition takes about 965 ms to `viewDidAppear`, the close
  about 922 ms; the main window renders nothing meanwhile. Tap to the player's first frame
  (`--player-create`): `warm` (default; created and rendered once behind the main window 1 s
  after start, creation 13 to 46 ms) 26 to 32 ms after show, show 3 to 12 ms after the call; `start`
  71 ms; `open` 45 ms to create plus 52 ms. The remaining ~27 ms is the main thread busy with
  UIKit's presentation (`mainLate` up to 24 ms in the first frames).
- Animation driver with two windows: while both are exposed the animation steps run on Qt's
  timer (`anim` median 8.1 to 8.2 ms, about 5 % more steps than frames), with the main window
  hidden on vsync (8.33 ms, one step per frame). With `--player-hide-main=off` the idle card
  shows 129 steps for 124 frames. Both windows rendering during a transition
  (`--autoscroll`): both at 79 to 84 fps (render p95 17 ms in the main window); idle after it
  114 to 119 fps.
- Display links: Qt's link stays at 80/120/120 with 8.34 ms. The zoom transition adds two
  UIKit links (one at 60/60, one at 48 to 120, both set by UIKit after the swizzle); 2 s after
  the close the 60 Hz one is paused and the other gone. The page sheet adds none.
- `NativeChrome` freezes the insets from present until the card is gone: the zoom
  transition moves the player bar and changes the presenter's safe area (`insets 75 165`
  during the transition), which made the main window lay out and render under the card.
- Dismissal vs. Qt touches: not checked (needs touches). `--player-gate` (default on)
  refuses the zoom's interactive dismissal in the queue list and the sliders
  (`interactiveDismissShouldBegin` with rects from `NowPlaying.noDismissRects()`); `--debug`
  logs each decision (`NativeChrome player: dismiss at …`) and the player window's touches
  (`NowPlaying touch begin|end|cancel`). The page sheet has no such hook.
- Apple Music's full player, from a screen recording (iPhone 15 Pro Max, iOS 26/27,
  2026-10-26; 666 frames, 60 fps, 11.2 s: two opens, two drag dismissals; per-frame rects in
  pt). Open: the card's rect runs straight from the player bar's glass (21,793 388×48) to the
  screen (0,0 430×932): left edge 21·(1−p), top 793·(1−p), same p for all edges within 1 pt;
  width 388 → 402 (first frame) → 420 (p 0.77) → 430, never narrower than the bar. p(t) is a
  critically damped spring, response 0.345 s (rms 1.1 pt; the other open 0.385 s, damping
  0.97); 90 % after 217 ms, under 1 pt after about 480 ms. Corner radius about the display's
  (continuous). The background neither scales nor moves (title at x 22 throughout); it dims
  to about 57 % brightness (black ~0.43) with p. The tab bar stays in place and is covered as
  the card's bottom edge goes from 841 to 932. The content is laid out at full size; the
  artwork flies from the bar's thumbnail to its place and the bar's title row fades out at the
  card's top. Drag dismissal: the card keeps 430 pt and follows the finger, the dimming fades
  with it; only on release it morphs into the bar (width 430 → 391, top → 793), a spring with
  response 0.35 s, damping 0.87, about 300 ms. No tap dismissal in the recording.
- What iOS 27's zoom does instead (`--player-trace`, `--debug` dumps the layer tree once per
  transition): out of a glass source (the accessory) UIKit runs a glass morph in a
  `_UIMorphAnimationContainerView` (`MagicMorphView`) above everything, the card's own view
  stays untransformed and shows through it; out of a plain view the morph body is the plain
  rect interpolation. In both cases it scales the tab bar controller's content and bars to
  0.92 (395 pt wide); Qt's main view is not scaled. `alignmentRectProvider` did not change the
  rects. Measured (2 opens each, no touches) against the recording, top edge and width:
  `bar` top rms 22 pt, width dips to 316 to 325 pt at 100 ms (rms 31 to 37); `wide` width 430
  throughout, top rms 36 to 39 pt; `proxy` width 390 → 430 like the original (rms 3 pt, e.g.
  398/408/415/422/426 vs. 388/402/410/420/426 pt at 33/67/100/150/200 ms), top rms 33 to 42 pt.
  UIKit's plain zoom is a critically damped spring of response 0.29 s (moving about 390 ms),
  Apple Music's 0.345 s, so the copy leads by up to ~100 pt early on; the zoom's timing has no
  public setting. The glass morph (`bar`): response 0.41, damping 0.78, overshoot 7 pt above the
  screen. Conclusion: Apple Music matches a plain-rect zoom in geometry but not in timing,
  background (no scaling) or content (artwork flight, title row); it most likely uses its own
  transition. (The per-frame CSVs of the recording and the device traces are not part of this repository.)
- Device runs with `--player-zoom=proxy` (2026-10-26, iPhone 15 Pro Max, iOS 27.0.1, no
  touches): `--frame-log --player-loop`, 2 runs, 12 opens and 12 closes, player window: open
  116.9 to 120.0 fps (median 118.0), close 117.6 to 118.8 (118.8), 0 to 4 intervals over
  12 ms per episode; `viewDidAppear` after about 925 ms, the close about 850 ms. `--nav-loop`:
  push 115.1 to 121.2 (median 116.5), pop 116.6 to 120.4 (118.3), as before. The step-1 pitfalls
  still hold: the main window is hidden only once the card is fully open and shown again when
  a dismissal starts (during the zoom the background must render), and the insets stay
  frozen (the zoom still scales the bars). Not checked (needs touches): drag dismissal with
  the plain source, whether it keeps the card's width like Apple Music, and the gate.
- Content size during the glass morph (`--player-zoom=bar`, `--player-trace --debug`, iPhone 15
  Pro Max, iOS 27.0.1): the Qt window gets no resize (430×932 throughout) and the card's view
  stays untransformed. UIKit draws it through a portal (`InProcessAnimatablePortalLayer`,
  bounds 430×932) inside a `MagicMorphTransformLayer` whose scale follows the glass body: the
  content is scaled, not laid out anew, down to 0.74 to 0.78 on open (glass body 334 pt) and
  0.61 to 0.68 on close (280 pt). The morph has no Core Animation animations: the model values
  hold the end state and UIKit writes each frame's presentation values during the update's
  CATransaction commit (`--player-probe`: before the commit the previous frame's scale, right
  after it this frame's, unchanged until the update ends, 240 of 240 updates).
  `bar-fixed` therefore puts the inverse scale on a holder view between the card's view and the
  Qt view (anchored top center), set in `UIUpdateLink`'s `afterCATransactionCommit` phase from
  the portal's presentation and sent at once with an explicit commit and flush (a correction
  before the commit would always be one frame late; one from a display link too). Per update,
  committed scale times counter-scale stays within 0.21 pt of 430 (4 transitions, 107 to 108
  corrections each). Whether both reach the same display frame is not measurable from inside
  the app (a screen recording would show it). The glass body itself is unchanged (`bar`): top
  rms 27 to 28 pt against the recording, width down to 324 to 334 pt.
- Device runs with `--player-zoom=bar-fixed` (2026-10-26, no touches): `--frame-log
  --player-loop`, 2 runs, 12 opens and 12 closes, player window: open 116.0 to 117.9 fps
  (median 117.6), close 116.4 to 117.8 (117.5), 22 and 35 intervals over 12 ms in all; the
  main window renders nothing during the transitions (its content does not change).
  `--nav-loop`: push 115.0 to 120.5 (median 116.7), pop 115.2 to 119.6 (117.4).
- Own transition `--player-zoom=custom` (2026-10-26, iPhone 15 Pro Max, iOS 27.0.1, no
  touches). Why a `.custom` presentation and not an overlay: the appearance callbacks (player
  states, hiding the main window), the status bar
  (`modalPresentationCapturesStatusBarAppearance`), UIKit's interactive dismissal (cancel
  goes back through will/did appear) and the presenter's views all stay as with the zoom.
  The shape is computed every frame from closed-form springs at the display link's
  `targetTimestamp` (open: critically damped, response 0.345 s; close: 0.35 s, damping 0.87),
  since top, bottom lead, corners, fades and the drag do not fit one Core Animation animation.
  Safe area: the Qt view must not move as a UIView (a moving frame or a view transform changed
  its top inset every frame, 0 to 59); the holder view keeps its frame, its layer's
  `sublayerTransform` moves the content and a mask view (in the holder's space) cuts it, so Qt
  keeps 430×932 and 59/34 throughout. Measured against the recording (2 opens, `--player-trace`):
  width 389 to 390 → 430, never shrinking (smallest step +0.00 pt), rms 2.2 to 2.9 pt; top edge
  rms 2.0 to 2.6 pt (max 6 to 21 pt) at a sampling offset of 10 to 18 ms (the trace samples at
  its own display link's time, the shape is set for the frame's target time; without the shift
  rms 22 to 37 pt); background not scaled (430 pt); open settles in about 395 ms of movement,
  close (from the open card) 292 ms; Qt view 430×932 in all 313 samples. Frames, 2 runs of
  `--frame-log --player-loop` (12 opens, 12 closes): player window open 116.4 to 120.3 fps
  (median 119.0), close 113.2 to 118.2 (116.6), 9 and 19 intervals over 12 ms in all; the main
  window renders 3 frames when it is shown again at the start of a close, otherwise nothing.
  `--nav-loop`: push median 116.9, pop 118.3. No `UIGlassContainerEffect` link between the bar
  and the card: it only merges glass views inside one effect view, and the accessory's glass
  belongs to UIKit; the card's glass starts exactly on the bar's rect instead (bar content
  hidden meanwhile). Not checked (needs touches): the drag (follow, release, spring back),
  the gate, Qt's touch cancel and touches on the main window after a close.
- Fix 2026-10-26: with `custom` the Qt content's edge ran ahead of the glass on closing and
  lagged on opening (user's screenshot: glass top 253 pt, content edge 505 pt, with its own
  corners). Cause: Core Animation applies the holder layer's `sublayerTransform` to its mask
  too, so a mask set to the shape's rect in the holder's space was moved by the translation a
  second time (mask top = 2 × glass top; 253 → 505). The mask now gets the shape's rect in the
  content's own space (rect minus the translation), set in the same step as the glass.
  Checked on the device: `--player-trace` (glass, mask and content top per frame, presentation
  layers) for opens, closes by code (`--player-loop`) and drags without a finger
  (`--player-drag-test=close`: 420 pt in 0.4 s, released at 900 pt/s; `back`: 150 pt, released
  at rest, springs back): 106 to 243 frames per kind, mask against glass 0.00 pt in top, left,
  width, bottom and radius, content top against glass top 0.00 pt. Screen grabs
  (`--player-snap`, `drawHierarchy`, glass and Qt's Metal layer included) at half way: one edge
  only, from the dark background straight into the content at 396.0 pt on opening (glass top
  793 × 0.5 = 396.5), no glass band above it, the same at x 150, 215 and 366 pt for open,
  close and drag. Frames (2 runs, 12 opens and 12 closes): player window open median 119.4 fps
  (116.4 to 119.8), close 116.6 (114.8 to 119.9); `--nav-loop` push median 116.7, pop 116.5.
- VoiceOver (2026-10-26, iPhone 15 Pro Max, iOS 27.0.1, VoiceOver off; `measurements/a11y`).
  Before (`before.log`, an earlier, longer version of the audit with action tests): the whole
  tree was one Qt element, `Native Shell`, 430×932 (the window title; no QML item had an
  `Accessible` property, so no row, page, pill or player control was readable) and no native
  element; 70 of 142 checks failed. Native and Qt content were never swallowed by the bars'
  host: Qt's view stayed in the tree; hidden QML bars, covered pages and other tabs were absent
  (Qt marks invisible items). After (`after.log`): home 23 elements (title header; 15 rows,
  the pills; player bar song, Play, Next), song page 24 (title `Song 4`, Qt heading, artist,
  tracks; no row of the page below), order nav → Qt → player bar → tab bar, 18 of 18 checks,
  4 skipped (UIKit's back button and tab items, see VoiceOver). The longer version also
  checked by calling VoiceOver's methods: row activation opens the page, escape from a Qt
  element reaches `QIOSViewController` and goes back, escape in the player reaches
  `PlayerCardViewController` and closes it, the card is the only content while open, page
  scrolls of 8 rows with the announcement, a row below the bars scrolls into view (142 of
  142). `after-order-qt.log`: with Qt's own order rows read `Song 11 … 23, 10, 9, 8 …` after
  scrolling back. Not changed: `--nav-sync` 42 of 42, `--nav-loop --frame-log` push median
  118.2/116.5 fps, pop 115.4/114.5 (with `--a11y-log`, Qt's accessibility on: 119.1/114.5),
  `tools/compare_route.py` and `tools/compare_physics.py` pass. To check by hand with VoiceOver:
  `measurements/a11y/HANDTEST.md`.
- Search tab (2026-10-26, see Native bars, Search): the QML path works on macOS (`--chrome=qml
  --search=album 7`: 17 results, the field above them), `tools/compare_route.py` passes.
  Tested by hand on the device (2026-10-26): the field and the keyboard come up with the tab,
  the Qt list filters live, a result opens its page, back and Cancel work. So the iOS 26 field
  at the bottom also shows although UIKit takes the search controller only from a
  `UINavigationController` whose bar is hidden here (items mode); that remains undocumented.
  By code (`--search`, `--demo`, 2026-10-27) the field became first responder but no keyboard
  came: the field's window was not the key window; `testSearch` makes it key first. `--debug`
  logs `NativeChrome search present: … hit at middle -> …`; on the device the hit is
  `QUIMetalView`, so the presented search controller does not swallow Qt's touches. Results do
  not scroll under UIKit's scroll edge effect (no `UIScrollView`), and UIKit cannot dismiss
  the keyboard on scroll by itself.
