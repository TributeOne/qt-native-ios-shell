# Qt Native iOS Shell: real iOS 26 Liquid Glass over a Qt Quick app

**A Qt Quick / QML app on iOS wearing genuinely native UIKit chrome (tab bar, search tab,
navigation bar, player bar, full-player card) in iOS 26 Liquid Glass, while Qt renders
every pixel of content underneath at 120 Hz. Plus Flutter's iOS scroll physics and page
transitions, ported to Qt and verified against Flutter.**

<!-- Media to supply (iPhone, iOS 26+, native bars; PNG ~1290 px wide is fine):
     docs/media/home-glass.png   Home tab scrolled so covers sit under the glass tab bar, player bar and nav bar
     docs/media/swipe-back.png   Song page mid back swipe: Qt page half moved, native title/back button in between
     docs/media/full-player.png  Full player card open (second Qt window inside the native card)
     docs/media/search.png       Search tab: native Liquid Glass search field + keyboard, filtered Qt results
     docs/media/demo.gif         10-20 s recording: scroll + bounce, open song, back swipe, open/close player
                                 (the app's --demo plays such a tour in a loop; --demo-pose=<name> took the PNGs) -->
<p align="center">
  <img src="docs/media/home-glass.png" width="200" alt="Home: Liquid Glass tab bar, player bar and navigation bar over scrolled Qt content">
  <img src="docs/media/swipe-back.png" width="200" alt="Song page mid back swipe, native title and back button moving with the Qt page">
  <img src="docs/media/full-player.png" width="200" alt="Full player card with a second Qt window inside">
  <img src="docs/media/search.png" width="200" alt="Native search field and keyboard filtering the Qt list">
</p>

<p align="center"><img src="docs/media/demo.gif" width="300" alt="Screen recording: scrolling, push, back swipe, full player"></p>

## How this started

While evaluating frameworks for a music-player style app, we kept running into the same
wall: everything that looks "native" on iOS 26 is either a re-drawing of Liquid Glass or a
costly embed of real UIKit views. We wanted the **real thing** for the chrome, and a fast,
cross-platform GPU renderer for the content. Qt Quick seemed like a good candidate for the
second part, so we tried putting the two on top of each other.

It started as a tiny blur test (an edge blur over a song list in QML). Then came native
Liquid Glass bars over the Qt view. Then a navigation bar that had to follow Qt's page
transitions. Then Flutter's scroll physics, because the scrolling should feel right too.
Then a full player card with a second Qt window inside, VoiceOver, the lock screen...
and every step got measured on a real iPhone.

## The challenge

Two UI worlds in one screen, and they must behave like one app:

- **Touches:** a full-screen UIKit layer sits on top of Qt, yet only the bars may take touches.
- **120 Hz:** Qt has to keep up with ProMotion while UIKit animates glass above it.
- **Animation sync:** the native back button and title must move with Qt's page, frame by
  frame, also while your finger drags a back swipe.
- **Accessibility:** VoiceOver must read native bars and Qt content in one sensible order.

## Highlights

- **120 fps** on an iPhone 15 Pro Max with native bars, after two fixes Qt 6.11 needs
  (without them: 55–57 fps).
- **126 of 126** sync checks between every tab's QML page stack and its native navigation
  bar, across pushes, pops, back swipes and tab switches mid-transition.
- **Flutter-exact motion:** scroll physics within **1.0e-6 lp** and page transitions within
  **1.0e-7 lp** of Flutter 3.41.7, checked by script.
- Lessons you can skip learning yourself, for example: a standalone `UINavigationBar` never
  animates on iOS 27, UIKit's navigation container transition costs Qt a vsync, and
  Apple's zoom transition cannot be tuned to look like Apple Music's.

## Is this a library?

No. It is an **experiment** with a lot of measurements, not a reusable framework. But if you
are thinking about native chrome over Qt (or over any custom renderer), it should save you
from a few dead ends. All the details, numbers and pitfalls are in
**[AI-README.md](AI-README.md)**.

## How it compares (our assessment)

- **Flutter** draws its Cupertino widgets itself, as faithful re-creations. Real UIKit
  views such as Liquid Glass bars are only available through platform views, which Flutter's
  own docs describe as having a performance cost. Flutter's motion is excellent, which is
  why we ported its physics.
- **React Native** uses real native components, so native chrome comes naturally. It brings
  a JavaScript runtime and its interop layer, and the content is native views rather than
  something RN renders on the GPU itself.
- **Qt** (this repo) renders the content itself, like Flutter (GPU, C++, cross-platform),
  and here additionally wears real native chrome. The price is the bridging work you see in
  this repo: two layout systems, two accessibility trees, and timing glue between them.

These are trade-offs, not verdicts; we only measured the Qt side.

## Quickstart

macOS (QML stand-ins for the bars), with Qt 6.11.3 in `~/Qt`:

```sh
~/Qt/6.11.3/macos/bin/qt-cmake -S . -B build-macos -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build-macos
open build-macos/NativeShell.app
```

iPhone with iOS 26+ (the real Liquid Glass bars), Xcode 26:

```sh
~/Qt/6.11.3/ios/bin/qt-cmake -S . -B build-ios-device -G Xcode \
  -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DQT_HOST_PATH=$HOME/Qt/6.11.3/macos \
  -DDEVELOPMENT_TEAM=<YOUR_TEAM_ID> -DBUNDLE_ID=<com.yourdomain.nativeshell>
open build-ios-device/NativeShell.xcodeproj   # or build with xcodebuild, see AI-README
```

Simulator, Android, tests and all command-line switches: [AI-README.md](AI-README.md#build-and-run).

## How this was built

This project was vibe-coded with [Claude Code](https://claude.com/claude-code) (Claude Opus).
The code, the measurements and the docs were written by AI agents orchestrated by Claude
Code. I set the direction, made the calls when there was a choice, and tested everything
that needed a finger on a real iPhone. It was a fun way to explore a question this deep in
a short time, and it also means: this is an experiment, not code reviewed to production
standards.

## License

MIT, see [LICENSE](LICENSE). The Flutter ports are BSD-3-Clause, see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Qt is not included and has its own license
terms (note the LGPL obligations of statically linked iOS apps:
[qt.io/licensing](https://www.qt.io/licensing/)).
