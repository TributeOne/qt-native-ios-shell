# Architecture

How the pieces work, in detail. For the overview diagram see [AI-README.md](../AI-README.md#architecture).

## Scrolling (Flutter's iOS physics)

The song lists and the song page scroll like Flutter 3.41.7's `BouncingScrollPhysics` on
iOS (`docs/flutter-reference.md`). `flutterphysics.cpp` ports the formulas; `FlutterScroller`
(`flutterscroller.cpp`) lies over each `ListView` (which runs with `interactive: false`),
takes touches, mouse and wheel, decides like Flutter's gesture arena between scrolling,
row taps (`tapped`) and, later, a back swipe from the left edge (`edgeGestureEnabled`),
and sets `contentY`. Flings run on `FrameClock` (`frameclock.cpp`), shared with the page
transitions: one tick per frame from the animation driver, with the time sampled once per
frame from `QElapsedTimer` in nanoseconds (the driver's own time is whole milliseconds).
`main.cpp` turns off Qt Quick's touch compression so every touch move arrives with its own
delta.

Test: `python3 tools/compare_physics.py` runs the app with `--physics-test=all`
(synthetic touch sequences with fixed timestamps through the scroller, flings sampled
every 1 ms, plus one fling on the real frame clock) and compares each scenario with
`tools/flutter_ref.py`.

## Page transitions (Flutter's CupertinoPageRoute)

Each tab's page stack is a `CupertinoNavigator` (`cupertinonavigator.cpp`, replaces
`StackView`), which moves its pages like Flutter 3.41.7's Navigator with
`CupertinoPageRoute` (`docs/flutter-reference.md` section 6): push and pop in 500 ms with
`fastEaseInToSlowEaseOut` and the parallax of the page below, barrier and edge shadow, and
the back swipe from the left edge with its release decision and 350 ms drop animation. The
curves use Flutter's cubic bisection (`flutterroute.cpp`). `RouteFrame.qml` holds one page
with its barrier and shadow. Like Flutter, pages ignore touches while they are popped or a
back swipe runs, the barrier blocks the page below during a push, and the swipe only works
on a page that is not the first and whose transition is done. One deliberate deviation: the
swipe also works while a page is still being pushed (see Findings).

With native bars QML leads: Qt runs the swipe and the page motion. Every layout that moves
the top page or the page below reports both (`transitionChanged`, as fractions of the width,
plus the number of routes and whether a transition or swipe runs) to
`NativeChrome.setTransition`, and the native bar (`--nav-anim=driven`) moves its titles and
back button with them in the same main thread turn, also while a finger drags the page and
when a swipe is canceled. Its model pops when a swipe completes (`gesturePopped`); the bar
keeps showing the popped page until Qt's transition ends. A tap on the native back button
reports `backRequested`; QML then runs the 500 ms pop. During a swipe that tap waits for the
swipe's end (in Flutter the page's back button ignores touches then).

Test: `python3 tools/compare_route.py` runs the app with `--route-test=all --native-stub`
(push, pop, back swipes through real `QTouchEvent`s, the release decisions of the
reference's selftest, logic checks incl. the count of `NativeChrome.push/pop` calls; frames
on a fixed 1 ms grid) and compares the item positions and alphas with
`tools/flutter_ref.py route` and `backswipe`. `--native-stub` makes the macOS stub stand in
for the Swift side (it counts the calls and models the native stacks).

## Native bars (iOS 26+)

Experiment: Apple Music style Liquid Glass bars in Swift over the Qt content (questions in
[findings.md](findings.md)). `ios/NativeChrome.swift` puts a `UITabBarController` (tabs, search
tab, a navigation bar per tab, player bar as `bottomAccessory`) over the Qt view; its
content views pass touches through to Qt. The navigation bar follows the QML page stack in one
of two ways (`--native-nav`): `items` (default) gives each tab one transparent view controller
with a standalone `UINavigationBar` and only pushes and pops its items, so only the title and
the back button change; `vc` gives each tab a `UINavigationController` that pushes and pops
transparent content view controllers, i.e. runs UIKit's container transition. The bar of a
`UINavigationController` cannot take `pushNavigationItem` directly (UIKit raises), hence the
standalone bar; its height goes into `additionalSafeAreaInsets`, so the insets stay `113 139`.
iOS 27 does not animate a standalone bar's `pushItem`/`popItem` (see Findings), so with
`items` Qt drives the bar (`--nav-anim=driven`, default; `BarTabViewController`): every frame
of a push, pop or back swipe the top page's title rides on Qt's top page (x = the page's x)
and the title below on the page below (the −1/3 parallax), fading out as the top page covers
it, and when the back button belongs to the top page only it fades with smoothstep of the
top page's progress and slides 4.4 pt, as UIKit's own container transition does on iOS 27
(measured with `vc`). The titles are labels over the bar (17 pt semibold, centered in its top
44 pt like UIKit's; the items keep their titles but show an empty `titleView`), the back
button is the bar's own, faded through the bar's content views. A push changes the items at
once (the new back button starts transparent); a pop, a completed swipe and the back button
only lower the model, the bar keeps the item until Qt reports the transition's end, then
takes the model (so a canceled swipe needs no undo); the back button is vetoed in
`shouldPop` and reported. `--nav-anim=uikit` keeps the old behavior (`pushItem`/`popItem`
animated, the change lands in one frame). `nativechrome_ios.mm` bridges it to the QML
singleton `NativeChrome`; state stays in QML. Elsewhere `nativechrome_stub.cpp` reports
`available = false` and the QML bars in `Main.qml` take over.

Full player (feasibility step 1): a tap on the player bar presents a native card
(`PlayerCardViewController`) with `preferredTransition = .zoom` out of the player bar and
`.overFullScreen`; UIKit's zoom transition brings the interactive dismissal (drag down,
also from the left edge). Its content is a second Qt window: a `QQuickView` with
`NowPlaying.qml` in the main window's QML engine (`app` = the main Window, so song and
`playing` are shared), whose native view (`winId()`, a `QUIMetalView`) sits in the card's view.
The card's appearance callbacks give `NativeChrome.playerState` (`closed`, `opening`, `open`,
`closing`). Zoom rather than a page sheet because Apple Music on iOS 26 grows the card out of
the player bar and shrinks it back into it; `--player-style=sheet` shows the sheet,
`--player-style=cover` UIKit's `.coverVertical` (full width from the screen's bottom edge, no
interactive dismissal) for comparison. The card's transition (`--player-zoom`, see Findings): `custom` (default) is no zoom but
an own transition (`CardTransition` in `NativeChrome.swift`, `.custom` presentation): a
glass card (`UIGlassEffect`) grows out of the player bar's rect to the screen with the
recording's geometry and springs, its width only grows, its bottom edge runs below the
screen's edge (plus the display radius, 55 pt, read with `UICornerRadius.containerConcentric`)
so no bottom edge shows, the background is only dimmed (black 0.43), the tab bar stays, the
bar's content fades out at the card's top and the Qt content (fixed 430×932, cut by the card)
fades in. Closing by the handle or by dragging the card down (own pan, gated like the zoom's
dismissal; the card follows the finger in full width, the dimming fades; on release velocity
over 600 pt/s or more than 20 % of the height closes, else it springs back). The other values
use UIKit's zoom: `bar-fixed` zooms out of the player bar itself, which iOS 26+ runs as a glass morph
(the glass body first narrows to about 330 pt, then widens), and keeps the Qt content at its
full 430 pt meanwhile, so the morphing glass only cuts it (`MorphFollower` in
`NativeChrome.swift`); `bar` is the plain zoom out of the bar, whose morph also scales the
content (down to 0.74); `proxy` is a plain, invisible view exactly over the player bar, so the
card's rect runs straight from the bar to the screen as in Apple Music, but without the glass
morph (rejected by hand: the card no longer comes out of the glass); `wide` is a plain view
over the bar's height in full width; `top`/`wide-top` add an `alignmentRectProvider` (a
full-width strip at the card's top), which changed nothing measurable. Without native bars (macOS, `--chrome=qml`) `NowPlaying` is an overlay in the
main window that slides up (drag its top part down or tap the handle to close).
What Qt's iOS plugin (6.11) needs for the embedded window, from its sources (`qioswindow.mm`,
`quiview.mm`): it adds every top-level window's view to its root view at creation, so the view
is moved into the card afterwards; `show()` maximizes on iOS (`ShowIsMaximized`) and sets the
frame to the screen, so it is shown with `showNormal()` and the geometry comes from the card's
layout (`setGeometry`, since Qt sets the view's frame itself); `Qt::WindowDoesNotAcceptFocus`
plus `_q_showWithoutActivating`, otherwise showing or touching it makes it the focus window
(`QIOSViewController` takes the status bar style from that) and raises it; size, device pixel
ratio (from the view's `contentScaleFactor`, set when it moves into a window) and safe area
(the view's `safeAreaInsets`) follow UIKit without further work; a transform on the view
itself is not supported (a scaled parent is fine). Qt's threaded render loop drives
animations from a system timer instead of vsync as soon as two windows are exposed (Qt's
`isExposed` ignores whether the view is in a UIWindow), so the main window is hidden while
the card covers it (`--player-hide-main`). One `CADisplayLink` (Qt's, per screen) serves both
windows.

Search (demo): the search tab is a `UISearchTab` with `automaticallyActivatesSearch`, so
selecting it brings up UIKit's Liquid Glass search field and the keyboard; a cancel goes back
to the tab selected before (UIKit's behavior). The field belongs to a `UISearchController`
without a results controller in the `navigationItem` of the tab's root; UIKit takes it only
from a view controller inside a `UINavigationController`, so with `--native-nav=items` the
search tab's `BarTabViewController` sits in one whose own bar is hidden (the standalone bar
still shows title and back button). Every change of the text goes to `NativeChrome.searchText`;
`Main.qml` filters the 400 songs by title, artist and album (case-insensitive substring) and
shows them as `SongRow`s (same rows and VoiceOver labels as the song lists), a tap opens the
song page in the search tab's stack (the keyboard goes; push, back button and back swipe as
in the other tabs). The insets include the field (below the middle of the screen: bottom,
else top) and the keyboard (`keyboardWillChangeFrame`), the host passes touches through
everywhere except the field and its buttons, and a tab switch or a push ends editing. With QML
bars (`--chrome=qml`, macOS) the search page has a `TextField` at the top instead.
`--search=<text>` selects the tab and types the text after 1.5 s (test hook; `--debug` logs
the result count and, on iOS, where UIKit put the field and what a touch in the middle hits).

## VoiceOver (iOS 26+, native bars)

Qt's iOS plugin gives each Qt window's view (`QUIView`) one flat list of elements, one per
QML item with an `Accessible` property (plain `Text` is not read), built lazily at the first
query, which also switches Qt's accessibility on. The native bars and that view are two
full-screen siblings under Qt's root view. What makes both readable together:

- QML: each song row is one button (`Song 4, Artist 4, Album 4`, press opens the page), the
  song page has a heading and its tracks, the pills are buttons, the player content has
  `Close`, `Previous`, `Play`/`Pause`, `Next`, `Position`, `Volume`; no window title on iOS
  (Qt reads it as an element over the whole screen); `currentIndex: -1` on the lists (a
  ListView keeps its current row alive however far away, and it would be read).
- Native (`ios/NativeChrome.swift`): `accessibilityElements` on Qt's root view fixes the order
  navigation bar (back button, title) → Qt content → player bar → tab bar; the driven title
  labels are headers; the player bar is song (opens the player), `Play`/`Pause`, `Next`;
  VoiceOver's escape (two-finger Z) goes back or closes the player (on Qt's root view
  controller and the card's); `screenChanged` to the title when a page change has ended, into
  the card when it is open and back to the player bar when it is gone; the card's container
  is modal.
- Qt side (`nativechrome_ios.mm`, at runtime on Qt's classes): the elements of each list are
  sorted top to bottom whenever Qt rebuilds its list (Qt appends rows created above the
  others; `--a11y-order=qt` keeps Qt's order); a three-finger swipe moves the list by a page
  (the row cut off at the edge starts the next one) and announces `Rows 9 to 16 of 400`; the
  cursor on a row behind a bar or below the visible area scrolls it into view.

`--a11y-audit` walks the key window's tree as VoiceOver does (`ios/Accessibility.swift`:
hidden, transparent and `accessibilityElementsHidden` views skipped, `accessibilityViewIsModal`
honored, explicit lists in their order, other subviews by frame; Qt's list through its own
`accessibilityElements`, i.e. VoiceOver's path), logs each element (owner Qt or UIKit, group,
label, traits, frame) for the home list and a song's page, checks the points above and quits
(`a11y-audit: done …`). `--a11y-log` (also `--debug`) logs VoiceOver's focus
(`a11y focus: …`, from `UIAccessibility.elementFocusedNotification`), escapes, scrolls and the
notifications posted, and switches Qt's accessibility on at start. Limit: without an
assistive technology running UIKit's own accessibility is not loaded (a `UILabel` with text
then reports no element and no label, loading `UIKit.axbundle` by hand installs nothing), so
UIKit's back button and tab bar items are not in the tree; the audit then skips those checks
and runs them when started with VoiceOver on. Own native elements set their properties
explicitly, and their frames are taken from the views.

## Lock screen and Control Center (iOS)

Test whether native media controls port to a Qt app with little bridge code.
`ios/SystemMedia.swift` holds the audio session (category `.playback`, activated before each
play), Now Playing (title, artist, cover, duration, position, rate), the remote commands
(play, pause, play-pause, next, previous, stop, position slider), interruptions and unplugged
headphones. Its system adapters are plain Swift classes behind small protocols (seams), with
no Qt in them. `SystemMediaController` at its end drives them and plays bundled test tones
with `AVAudioPlayer` (a stand-in for a real audio engine); the player, the session's
activation and Now Playing run on a serial queue of its own, in call order, since they block
for tens of ms (see Findings, push stall). With `--debug` or `--frame-log` it logs what
`MPNowPlayingInfoCenter` holds after each change (`SystemMedia: now playing: …`).
`systemmedia_ios.mm`
bridges it to the QML singleton `SystemMedia` (`setTrack`, `play`, `pause`; signals
`playRequested`, `pauseRequested`, `nextRequested`, `ended`); `systemmedia_stub.cpp` is the
no-op for macOS and Android. It stays apart from `NativeChrome`: another topic, needed with
QML bars as well, and none of the bars' install and test-stub logic applies. State stays
with QML: system commands come in as requests and set `playing`/`song`, which
drive `SystemMedia` (`Main.qml`, `loadTrack`); song i plays `audio/tone<i % 3>.wav`
(generated by `tools/make_tones.py` at configure time, 3 × 30 s, bundle files, since
`AVAudioPlayer` cannot read Qt resources). `UIBackgroundModes` `audio` in `ios/Info.plist.in` keeps it playing in
the background.

```sh
xcrun devicectl device process launch --device $D --console --terminate-existing \
  $BUNDLE_ID --chrome=native --open=3   # plays song 4, then lock the device
```
