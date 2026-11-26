# Measurement tools

How the numbers in [findings.md](findings.md) were taken. `D` is the device identifier
(`xcrun devicectl list devices`), `$BUNDLE_ID` the bundle ID you built with.

## Frame rate measurement

The app renders nothing while idle, so frames per second over a window mix a 500 ms push
with idle time. `FrameLog` (`framelog.cpp`) measures episodes instead: runs of frames
without a gap over 50 ms, timed at `QQuickWindow::frameSwapped` on the render thread (the
last point Qt sees of a frame, right after it was committed for presentation; FrameClock
ticks only during flings and transitions, and at the animation step). The fps pill shows
(n − 1) / duration of the last episode, or of the running one (updated every 250 ms);
episodes under 3 frames are ignored (the pill's own redraw after an episode is one frame).
Each Qt window has its own episodes (`window=main|nowplaying`, the full player's window); a
player state change ends the running episodes, so its open and close transitions are
episodes of their own (`[player] open|close|cancel`). While the player window is shown,
`anim=median/p95/max(steps)` gives the intervals between steps of Qt Quick's animation driver.
With `--frame-log` (or `--debug`) each episode ends with two lines:

```
frames: [route] push n=61 dur=500.1ms fps=119.9 median=8.33ms p95=8.40ms max=9.10ms slow(>12ms)=0 chrome=native link=8.33ms
phases: [route] push sync=0.04/0.29/0.42 render=0.70/4.74/6.30 swap=0.06/0.65/2.88 begin=0.07/0.92/1.15 polish=0.19/4.47/4.54 mainLate=1.10/2.30/3.00
```

An episode starts with its first frame, so it hides main thread work before a push. Each page
change from `openSong` or `goBack` (`FrameLog.navStart`) therefore also logs, at the main
window's first frame synced after the top page moved:

```
nav: push request->call=5.5ms call->moved=27.1ms moved->swapped=8.7ms total=41.3ms
```

`request->call`: from the request to the navigator's push or pop (the song change on a push);
`call->moved`: creating the page and the route's ticker (it starts in the frame after the
call and moves the page in the one after that); `moved->swapped`: that frame's sync, render
and swap.

Activities (joined with `+`, `other` if none): `drag` (touch drag, wheel), `fling`
(ballistic, incl. the spring back), `push`, `pop`, `backswipe` (finger on the swipe),
`settle` (the swipe's 350 ms drop), `autoscroll`. `[route]` marks episodes with push, pop,
backswipe or settle. `slow` counts intervals over 12 ms (a missed vsync at 120 Hz). `link`
(iOS): median period iOS granted the display link that fired last. Phases, each
median/p95/max in ms per frame: `sync`, `render` (before/afterRendering), `swap`
(afterRendering to frameSwapped: commit and present), `begin` (beforeFrameBegin to the next
step: beginFrame, on Metal mostly the wait for a free drawable, i.e. GPU and compositor),
`polish` (afterAnimating on the GUI thread to beforeSynchronizing), `mainLate` (iOS: how long
after the display link's vsync the main thread got to Qt's animation step, i.e. main thread
time spent elsewhere first, such as UIKit and Core Animation commits; on the iPhone 15 Pro
Max the link fires about 0.8 ms before its time stamp, so the idle baseline is -0.8). Episodes over 2 s
are logged in parts (`part=<k>`, the last `part=<k> (end)`), since a signal ends the app
without a last line. At the first frame iOS logs `FrameLog: thermal=… lowPower=…`,
`maximumFramesPerSecond`, the Info.plist key and each display link's
`preferredFrameRateRange` (read only, the swizzle in `nativechrome_ios.mm` keeps them in a
weak table), later each thermal or Low Power Mode change. The `qml: fps` line of `--shot`
keeps its old meaning: frames in the last whole second before the grab.

## Screen probe (iOS)

What the frame log cannot see: when a Qt frame reached the display, what the native bars
showed in each display frame, and whether the screen was black. `ScreenProbe`
(`screenprobe.h`, `screenprobe_ios.mm`; a no-op elsewhere):

- `--chrome-trace[=<s>]`: from 0.3 s on, Qt's frames of the main window on the render thread
  (frame begin, sync, drawable, the drawable's `presentedTime` through a swizzle of
  `-[CAMetalLayer nextDrawable]` installed only with this switch, and the x of the shown
  navigator's top page as synced into that frame) and, every display frame in a
  `UIUpdateLink` after UIKit's commit, the native side: the presentation rect and opacity
  of the navigation bar's labels, buttons and view copies (searched in the whole window, in
  the bar's band), the rects of the navigation bar, tab bar, player bar and Qt view, and each
  Core Animation animation in the window once. All times on `CACurrentMediaTime`'s clock.
  `--nav-sync` adds its steps as events and saves the trace at its end (`nav-sync-*.csv`), a
  value saves it after that many seconds (`trace-*.csv`), into the app's Documents.
  `python3 tools/chrome_trace.py <prefix>` reads them: per event the first Qt frame on the
  display in which the top page moves and its end, the first and last display frame in
  which the native bar visibly changed (alpha over 0.01, partly on screen), the difference,
  and how far the title riding on the top page lags Qt's presented page (`track`, per
  display frame); for the whole trace how often each bar moved and Qt's presentation
  intervals and latency.
- `--black-check[=<name>]`: 0.5, 1.5 and 3 s after start a snapshot of the window as shown
  (`drawViewHierarchy` without screen updates, which includes Qt's Metal layer and the UIKit
  bars; the same path as `--player-snap`), the share of black pixels (no channel above 4)
  in the whole window and in three bands (the edge blurs' height at top and bottom, Qt
  content between), a quarter-size PNG `<name>-<s>s.png` into Documents, then quit.
  `tools/black_starts.sh <dir> [N]` makes N cold launches per bar variant, interleaved;
  `python3 tools/black_starts.py <dir>` counts black starts (over 50 % black in any snapshot
  or band) with a 95 % upper bound and Fisher's exact test.

Files from the app's Documents:

```sh
xcrun devicectl device copy from --device $D --domain-type appDataContainer \
  --domain-identifier $BUNDLE_ID --source Documents/nav-sync-qt.csv --destination run-qt.csv
```
