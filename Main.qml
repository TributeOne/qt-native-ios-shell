import QtQuick
import QtQuick.Controls.Basic
import NativeShell

Window {
    id: win
    // the route test uses the reference's 430 lp (iPhone 15 Pro Max)
    width: argValue("route-test") !== "" ? 430 : 420
    height: 860
    visible: true
    color: "#0b0b0f"
    // not on iOS: Qt's VoiceOver bridge reads a window title as an element over the whole
    // screen, after everything else (docs/architecture.md, VoiceOver)
    title: Qt.platform.os === "ios" ? "" : "Native Shell"
    // draw under the title bar (macOS) and the status bar and home indicator (iOS)
    flags: Qt.platform.os === "ios"
        ? Qt.Window | Qt.ExpandedClientAreaHint
        : Qt.Window | Qt.ExpandedClientAreaHint | Qt.NoTitleBarBackgroundHint

    readonly property var safe: contentItem.SafeArea.margins
    readonly property var modes: ["mask", "stacked", "off"]
    readonly property var modeNames: ({ mask: "Mask", stacked: "Stacked", off: "Off" })
    property int modeIndex: 0
    property int frames: 0
    property int fps: 0
    property bool autoScroll: false

    // bars: "native" (Swift, iOS 26+) or "qml"; native falls back to qml where it is missing
    property string chrome: argValue("chrome") || "native"
    readonly property bool nativeBars: chrome === "native" && NativeChrome.available
    readonly property real topInset: nativeBars ? NativeChrome.topInset : safe.top + 52
    readonly property real bottomInset: nativeBars ? NativeChrome.bottomInset : bottomBars.height + bottomBars.anchors.bottomMargin
    // full player: a native card with a second Qt window (iOS 26 with native bars), else
    // NowPlaying.qml as an overlay in this window
    readonly property bool nativePlayer: nativeBars && NativeChrome.playerAvailable
    property bool overlayOpen: false
    readonly property bool playerShown: nativePlayer ? NativeChrome.playerOpen : overlayOpen

    // app state: tab (0 Home, 1 Radio, 2 Library, 3 Search), one page stack per tab, song
    readonly property var tabNames: ["Home", "Radio", "Library", "Search"]
    property int currentTab: 0
    readonly property var stacks: [homeStack, radioStack, libraryStack, searchStack]
    readonly property CupertinoNavigator stack: stacks[currentTab]
    readonly property int songCount: 400
    property int song: 0
    property bool playing: false

    function songTitle(i) { return "Song " + (i + 1) }
    function songArtist(i) { return "Artist " + (i % 37 + 1) }
    function songAlbum(i) { return "Album " + (i % 24 + 1) }

    // search tab: the text of the native field (NativeChrome.searchText) or, with QML bars,
    // of the field on the search page; the songs whose title, artist or album contain it
    property string qmlSearchText: ""
    readonly property string searchText: (nativeBars ? NativeChrome.searchText : qmlSearchText).trim().toLowerCase()
    readonly property var searchResults: {
        const out = []
        if (searchText === "") return out
        for (let i = 0; i < songCount; i++) {
            if ((songTitle(i) + "\n" + songArtist(i) + "\n" + songAlbum(i)).toLowerCase().includes(searchText))
                out.push(i)
        }
        return out
    }
    onSearchResultsChanged: if (args.includes("--debug")) console.log("search", JSON.stringify(searchText), searchResults.length, "results")
    function coverName(i) { return "covers/cover%1.png".arg(String(i % 24).padStart(2, "0")) }

    // as if typed into the search field (--search, --demo); "" ends the search (Cancel)
    function typeSearch(text) {
        if (nativeBars) NativeChrome.testSearch(text)
        else qmlSearchText = text
    }
    // immediate: without the transition (--open, like an initial route)
    function openSong(i, immediate) {
        if (immediate !== true) FrameLog.navStart("push") // --frame-log: time to the first moving frame
        song = i
        playing = true
        stack.push(detailPage, { song: i }, immediate === true)
        if (nativeBars) NativeChrome.push(songTitle(i))
    }
    // player bar tap: the full player (keeps `playing`)
    function openPlayer() {
        if (nativePlayer) NativeChrome.openPlayer(win)
        else overlayOpen = true
    }
    function closePlayer() {
        if (nativePlayer) NativeChrome.closePlayer()
        else overlayOpen = false
    }
    // the back buttons: Flutter's pop transition. The native bar has popped itself already
    // (fromNative). In Flutter the back button lies in the page, which ignores touches during
    // a back swipe; a native tap then waits for the swipe's end (see gestureEnded).
    property var pendingBacks: [0, 0, 0, 0]
    function goBack(fromNative) {
        if (stack.userGestureInProgress) {
            if (fromNative) pendingBacks[currentTab]++
            return
        }
        FrameLog.navStart(fromNative ? "pop (native back)" : "pop")
        if (!stack.pop()) return
        if (!fromNative && nativeBars) NativeChrome.pop(currentTab)
    }
    // a back swipe popped the page: the native bar follows now, animated; unless its back
    // button was tapped during the swipe, then it has popped already
    function gesturePopped(tab) {
        if (pendingBacks[tab] > 0) pendingBacks[tab]--
        else if (nativeBars) NativeChrome.pop(tab)
    }
    // every frame of a page change or back swipe: the native navigation bar moves its titles
    // and back button with the pages (--nav-anim=driven)
    function transitionChanged(tab, top, below, routes, running) {
        if (nativeBars) NativeChrome.setTransition(tab, top, below, routes, running)
    }
    // the swipe and its animation are over: native back taps from meanwhile pop now
    function gestureEnded(tab) {
        const s = stacks[tab]
        while (pendingBacks[tab] > 0 && !s.userGestureInProgress) {
            pendingBacks[tab]--
            s.pop()
        }
    }
    function updateNowPlaying() {
        if (nativeBars)
            NativeChrome.setNowPlaying(songTitle(song), songArtist(song), ":/qt/qml/NativeShell/" + coverName(song), playing)
    }
    // real playback and the lock screen (SystemMedia, iOS only): song i plays tone i % 3
    function loadTrack() {
        SystemMedia.setTrack(songTitle(song), songArtist(song), ":/qt/qml/NativeShell/" + coverName(song), song % 3)
        if (playing) SystemMedia.play()
    }
    function switchChrome() {
        closePlayer()
        // the native stacks start empty, so start the QML stacks from the root as well
        for (const s of stacks) s.popToRoot()
        chrome = chrome === "native" ? "qml" : "native"
    }

    onCurrentTabChanged: NativeChrome.currentTab = currentTab
    onSongChanged: { updateNowPlaying(); loadTrack() }
    onPlayingChanged: { updateNowPlaying(); if (playing) SystemMedia.play(); else SystemMedia.pause() }
    onNativeBarsChanged: NativeChrome.enabled = nativeBars

    Connections {
        target: NativeChrome
        function onTabSelected(tab) { win.currentTab = tab }
        function onBackRequested() { win.goBack(true) }
        function onPlayPauseRequested() { win.playing = !win.playing }
        function onNextRequested() { win.song = (win.song + 1) % win.songCount }
        function onMiniPlayerTapped() { win.openPlayer() }
        function onEnabledChanged() { if (NativeChrome.enabled) win.updateNowPlaying() }
    }
    Connections {
        target: SystemMedia
        function onPlayRequested() { win.playing = true }
        function onPauseRequested() { win.playing = false }
        function onNextRequested() { win.song = (win.song + 1) % win.songCount }
        function onEnded() { win.song = (win.song + 1) % win.songCount }
    }

    // test hooks: --mode=mask|stacked|off  --scroll=<px>  --shot=<png path>  --autoscroll
    //             --chrome=native|qml  --tab=<0..3>  --open=<song index>
    //             --search=<text> (after 1.5 s, as if typed into the search field)
    //             --native-nav=items|vc --nav-anim=driven|uikit (nativechrome_ios.mm,
    //             ios/NativeChrome.swift)
    //             --physics-test=<scenario|all> [--physics-out=<csv or directory>]
    //             --route-test=<scenario|all> [--route-out=<csv or directory>] [--native-stub]
    //             --route-freeze=<ms> [--route-freeze-pop] (with --open: stop the push, or a
    //             pop of that page, at this many ms of the transition)
    //             --frame-log (frame intervals per episode, framelog.h; also with --debug)
    //             --nav-loop[=N] (navLoop below) [--nav-loop-swipe] [--nav-loop-no-native-nav]
    //             [--nav-loop-same-song]  --nav-sync[=N] (navSync below)
    //             --a11y-audit (a11yAudit below) --a11y-log (ios/Accessibility.swift)
    //             --chrome-trace[=<s>] --black-check[=<name>] (ScreenProbe, screenprobe.h)
    //             --open-player (open the full player after 2 s), --player-loop[=N] (open and
    //             close it N times), --player-shot=<file> (grab the native player window)
    //             --player-create=warm|start|open --player-style=zoom|sheet|cover
    //             --player-zoom=custom|bar-fixed|bar|proxy|top|wide|wide-top --player-trace
    //             --player-presentation=over|full --player-gate=on|off --player-hide-main=on|off
    //             (nativechrome_ios.mm)
    //             --demo, --demo-pose=home|swipe|player|search (demoTour below)
    readonly property var args: Qt.application.arguments
    readonly property var argValue: (name) => {
        const hit = args.find((a) => a.startsWith("--" + name + "="))
        return hit ? hit.split("=")[1] : ""
    }

    Component.onCompleted: {
        const mode = argValue("mode")
        if (mode) modeIndex = Math.max(0, modes.indexOf(mode))
        if (args.includes("--autoscroll")) autoScroll = true
        NativeChrome.enabled = nativeBars
        FrameLog.window = win
        updateNowPlaying()
        loadTrack()
        const tab = argValue("tab")
        if (tab) currentTab = Number(tab)
        const open = argValue("open")
        const freeze = argValue("route-freeze")
        if (open && freeze !== "") {
            const popping = args.includes("--route-freeze-pop")
            stack.freezeAt = Number(freeze)
            openSong(Number(open), popping)
            if (popping) goBack(false)
        } else if (open) {
            openSong(Number(open), true)
        }
    }

    Timer {
        interval: 1500
        running: win.argValue("search") !== "" || win.demoPose === "search"
        onTriggered: {
            win.currentTab = 3
            win.typeSearch(win.argValue("search") || demoTour.query)
        }
    }

    Timer {
        interval: 2500
        running: win.argValue("shot") !== ""
        onTriggered: win.contentItem.grabToImage((result) => {
            result.saveToFile(win.argValue("shot"))
            console.log("fps", win.fps)
            Qt.quit()
        })
    }

    // scroll physics test on the current page's scroller (physicstest.cpp), then quit
    Timer {
        interval: 600
        running: win.argValue("physics-test") !== ""
        onTriggered: {
            const page = win.stack.currentItem
            const name = win.argValue("physics-test")
            const ok = page && page.scroller ? page.scroller.runPhysicsTest(name, win.argValue("physics-out")) : false
            if (!ok || name !== "live-fling") Qt.exit(ok ? 0 : 1) // live-fling quits when done
        }
    }

    // page transition test on the current tab's navigator (routetest.cpp), then quit
    Timer {
        interval: 600
        running: win.argValue("route-test") !== ""
        onTriggered: Qt.exit(win.stack.runRouteTest(win.argValue("route-test"), win.argValue("route-out")) ? 0 : 1)
    }

    // --nav-loop[=N] (default 8): after 2 s, N times open a song's page and go back, one
    // step every 1.2 s, so each transition is its own frame log episode. Open as a row tap
    // (openSong, incl. NativeChrome.push), back as the back button (goBack, incl.
    // NativeChrome.pop), or with --nav-loop-swipe as a back swipe through real QTouchEvents
    // (CupertinoNavigator.testBackSwipe; the native bar pops at the decision). Test switches:
    // --nav-loop-no-native-nav: the same steps without NativeChrome.push/pop (the native bars
    // stay, their navigation bar does not move); --nav-loop-same-song: song 3 every time (no
    // song change, so no Now Playing or track update). Logs "nav-loop: done" and keeps running.
    Timer {
        id: navLoop
        readonly property bool on: win.args.some((a) => a === "--nav-loop" || a.startsWith("--nav-loop="))
        readonly property int count: Number(win.argValue("nav-loop")) || 8
        readonly property bool swipe: win.args.includes("--nav-loop-swipe")
        readonly property bool noNativeNav: win.args.includes("--nav-loop-no-native-nav")
        readonly property bool sameSong: win.args.includes("--nav-loop-same-song")
        property int step: 0
        interval: step === 0 ? 2000 : 1200
        running: on && step < 2 * count + 1
        repeat: true
        onTriggered: {
            if (step === 2 * count) {
                console.log("nav-loop: done", count, "x", swipe ? "swipe" : "back", "depth", win.stack.depth,
                            noNativeNav ? "no-native-nav" : "", sameSong ? "same-song" : "")
                step++
                return
            }
            const i = sameSong ? 3 : 3 + Math.floor(step / 2)
            if (step % 2 === 0) {
                console.log("nav-loop: push", Math.floor(step / 2) + 1, "depth", win.stack.depth, "native", NativeChrome.depth)
                if (noNativeNav) {
                    win.song = i
                    win.playing = true
                    win.stack.push(detailPage, { song: i })
                } else {
                    win.openSong(i)
                }
            } else {
                console.log("nav-loop:", swipe ? "swipe" : "pop", Math.floor(step / 2) + 1, "depth", win.stack.depth, "native", NativeChrome.depth)
                if (swipe) {
                    // gesturePopped then pops the native bar; without native navigation it
                    // takes this pending back instead (as after a native back tap)
                    if (noNativeNav && win.nativeBars) win.pendingBacks[win.currentTab]++
                    win.stack.testBackSwipe(260, 250)
                } else if (noNativeNav) {
                    win.stack.pop()
                } else {
                    win.goBack(false)
                }
            }
            step++
        }
    }

    // --nav-sync[=N] (default 2): after 2 s, N times a script of page and tab changes that
    // covers what question 4 asks (docs/findings.md), one step every 1.2 s: push and back
    // (goBack), push and the native back button (NativeChrome.testBackTap: UIKit pops and
    // reports it), push and a back swipe, push and a swipe given up (60 lp), a swipe 100 ms
    // into a push, a tab switch 150 ms into a push, a tab switch after navigation, a tab
    // switch 120 ms into a swipe. Before each step and at the end it compares every tab's QML
    // stack with the items of its native navigation bar (count and top title) and logs
    // "nav-sync: check <k> ok" or "... MISMATCH ..."; ends with "nav-sync: done" and quits
    // (with --chrome-trace after saving the trace as "nav-sync-*.csv"). --nav-sync-snap: in
    // the first round, screen snapshots (ScreenProbe, 2 px per pt) 0 to 400 ms after the
    // first push, back and native back tap, 150 and 400 ms after its back swipe and swipe
    // given up, "navsnap-<step>-<ms>.png" in Documents.
    Timer {
        id: navSync
        readonly property bool on: win.args.some((a) => a === "--nav-sync" || a.startsWith("--nav-sync="))
        readonly property int count: Number(win.argValue("nav-sync")) || 2
        // one step per entry: actions, each "<name>[@<ms after the step>]"
        readonly property var script: [
            ["push"], ["back"],
            ["push"], ["tap"],
            ["push"], ["swipe"],
            ["push"], ["cancel"], ["back"],
            ["push", "swipe@100"],
            ["push", "tab1@150"], ["push"], ["tab0"], ["back"], ["tab1"], ["tap"],
            ["push"], ["swipe", "tab2@120"], ["tab1"], ["back"], ["tab0"],
        ]
        property int step: 0
        property int song: 3
        property int checks: 0
        property int mismatches: 0
        interval: step === 0 ? 2000 : 1200
        running: on && step <= count * script.length
        repeat: true
        readonly property bool snap: win.args.includes("--nav-sync-snap")
        readonly property var snapTimes: [0, 30, 60, 100, 150, 250, 400]
        function act(name) {
            const s = win.stack
            if (name.startsWith("snap:")) {
                ScreenProbe.traceEvent(name)
                ScreenProbe.snapshot(win, "navsnap-" + name.slice(5) + ".png", 0, 0, 2)
                return
            }
            ScreenProbe.traceEvent(name + " tab" + win.currentTab + " depth" + s.depth)
            if (snap && [0, 1, 3, 5, 7].includes(step) && ["push", "back", "tap", "swipe", "cancel"].includes(name)) {
                // a swipe moves on timers that the snapshots hold up: one snapshot during it
                for (const ms of (name === "swipe" || name === "cancel" ? [150, 400] : snapTimes))
                    navSyncLater.createObject(win, { interval: Math.max(1, ms), action: "snap:" + step + "-" + ms })
            }
            if (name === "push") win.openSong(song++ % win.songCount)
            else if (name === "back") win.goBack(false)
            else if (name === "tap") NativeChrome.testBackTap()
            else if (name === "swipe") s.testBackSwipe(260, 250)
            else if (name === "cancel") s.testBackSwipe(60, 250)
            else if (name.startsWith("tab")) win.currentTab = Number(name.slice(3))
        }
        function check() {
            const titles = NativeChrome.testState().titles || []
            const wrong = []
            for (let t = 0; t < 4; t++) {
                const s = win.stacks[t]
                const top = s.depth > 1 && s.currentItem ? win.songTitle(s.currentItem.song) : win.tabNames[t]
                const bar = titles[t] || []
                if (win.nativeBars && titles.length && (bar.length !== s.depth || bar[bar.length - 1] !== top))
                    wrong.push("tab " + t + ": qml " + s.depth + " " + top + ", native " + bar.length + " " + bar.join("/"))
            }
            if (win.nativeBars && NativeChrome.depth !== win.stack.depth - 1)
                wrong.push("NativeChrome.depth " + NativeChrome.depth + " != " + (win.stack.depth - 1))
            checks++
            if (wrong.length) mismatches++
            console.log("nav-sync: check", checks, wrong.length ? "MISMATCH " + wrong.join("; ") : "ok",
                        "tab", win.currentTab, "depth", win.stack.depth)
        }
        onTriggered: {
            if (step > 0) check()
            if (step === count * script.length) {
                console.log("nav-sync: done", count, "x", script.length, "steps,", checks, "checks,", mismatches, "mismatches")
                ScreenProbe.traceSave("nav-sync")
                Qt.quit()
                step++
                return
            }
            for (const a of script[step % script.length]) {
                const [name, delay] = a.split("@")
                if (!delay) act(name)
                else navSyncLater.createObject(win, { interval: Number(delay), action: name })
            }
            step++
        }
    }
    Component {
        id: navSyncLater
        Timer {
            property string action
            running: true
            onTriggered: { navSync.act(action); destroy() }
        }
    }

    // --a11y-audit (iOS 26+ with native bars; docs/architecture.md, VoiceOver): after 2.5 s the home list,
    // then a song's page (openSong(3)), each 1.3 s apart: logs the tree as VoiceOver reads it
    // ("a11y-audit: <state> #<i> ...", NativeChrome.accessibilityTree) and checks it
    // ("a11y-audit: check PASS|FAIL|SKIP <name> <detail>"): Qt content and native bars both
    // present, in the order navigation bar, Qt, player bar, tab bar; one labelled button per
    // row; hidden things (QML bars, the page below, other tabs) absent. Without an assistive
    // technology UIKit's own controls (back button, tab bar items) are not in the tree
    // (A11yProbe.uikitDefaults); their checks are then skipped, with VoiceOver on they run.
    // Ends with "a11y-audit: done ..." and quits.
    Timer {
        id: a11yAudit
        readonly property bool on: win.args.includes("--a11y-audit")
        property int step: 0
        property int passed: 0
        property int failed: 0
        property int skipped: 0
        property var info: ({}) // uikitDefaults, voiceOver
        interval: step === 0 ? 2500 : 1300
        running: on && step < 3
        repeat: true
        onTriggered: {
            if (step === 0) {
                info = NativeChrome.accessibilityInfo()
                console.log("a11y-audit: info", JSON.stringify(info))
                audit("home", "Home")
                win.openSong(3)
            } else if (step === 1) {
                audit("detail", "Song 4")
            } else {
                console.log("a11y-audit: done", passed + failed, "checks,", passed, "passed,", failed, "failed,", skipped, "skipped",
                            "(uikitDefaults", info.uikitDefaults, "voiceOver", info.voiceOver + ")")
                Qt.quit()
            }
            step++
        }

        function check(name, ok, detail) {
            if (ok) passed++
            else failed++
            console.log("a11y-audit: check", ok ? "PASS" : "FAIL", name, detail === undefined ? "" : detail)
        }
        function skip(name) {
            skipped++
            console.log("a11y-audit: check SKIP", name, "(UIKit's elements need VoiceOver)")
        }
        function has(e, trait) { return e.traits.includes(trait) }
        function rowLabel(i) { return win.songTitle(i) + ", " + win.songArtist(i) + ", Album " + (i % 24 + 1) }
        function audit(state, title) {
            const t = NativeChrome.accessibilityTree()
            const count = (g) => t.filter((e) => e.group === g).length
            console.log("a11y-audit:", state, "elements", t.length, "nav", count("nav"), "qt", count("qt"), "player", count("player"),
                        "tab", count("tab"), "other", count("other"))
            t.forEach((e, i) => console.log("a11y-audit:", state, "#" + i, e.owner, e.group, JSON.stringify(e.label),
                                            "traits=" + e.traits.join("+"), "frame=" + [e.x, e.y, e.w, e.h].map((n) => n.toFixed(1)).join(",")))
            const qt = t.filter((e) => e.group === "qt")
            // both worlds, in order
            check(state + ": Qt content in the tree", qt.length > 1, qt.length + " Qt elements")
            check(state + ": native bars in the tree", count("nav") > 0 && count("player") > 0)
            const rank = { nav: 0, qt: 1, player: 2, tab: 3 }
            const groups = t.map((e) => e.group)
            let ordered = groups.every((g) => g in rank)
            for (let i = 1; ordered && i < groups.length; i++) ordered = rank[groups[i - 1]] <= rank[groups[i]]
            check(state + ": order nav -> Qt -> player bar -> tab bar", ordered, groups.filter((g, i) => i === 0 || g !== groups[i - 1]).join(","))
            check(state + ": no element for the Qt window itself", !qt.some((e) => e.label === "Native Shell"))
            // labels where they are obviously needed
            check(state + ": title '" + title + "' is a header", t.some((e) => e.group === "nav" && e.label === title && has(e, "header")))
            const bar = t.filter((e) => e.group === "player")
            check(state + ": player bar song, " + (win.playing ? "Pause" : "Play") + ", Next buttons",
                  bar.some((e) => e.label.startsWith(win.songTitle(win.song) + ",") && has(e, "button"))
                  && bar.some((e) => e.label === (win.playing ? "Pause" : "Play") && has(e, "button"))
                  && bar.some((e) => e.label === "Next" && has(e, "button")))
            const back = t.filter((e) => e.group === "nav" && has(e, "button"))
            if (!info.uikitDefaults) skip(state + ": back button")
            else check(state + ": " + (win.stack.depth > 1 ? "back button" : "no back button"), back.length === (win.stack.depth > 1 ? 1 : 0),
                       back.map((e) => JSON.stringify(e.label)).join(","))
            if (!info.uikitDefaults) skip(state + ": tab bar items")
            else check(state + ": tab bar items", ["Home", "Radio", "Library", "Search"].every((n) => t.some((e) => e.group === "tab" && e.label.startsWith(n))))
            // hidden things stay out
            const stray = qt.filter((e) => ["Back", "Home", "Radio", "Library", "Play", "Pause", "Next"].includes(e.label) || /^Song \d+, Artist \d+$/.test(e.label))
            check(state + ": hidden QML bars not in the tree", stray.length === 0, stray.map((e) => e.label).join(","))
            const rows = qt.filter((e) => e.label.includes(", Album "))
            if (state === "home") {
                check(state + ": rows are labelled buttons", rows.length > 0 && rows.every((e) => has(e, "button")) && rows[0].label === rowLabel(0),
                      rows.length + " rows, first " + (rows.length ? JSON.stringify(rows[0].label) : "-"))
                check(state + ": other tabs' rows not in the tree", !rows.some((e) => e.label === rowLabel(151))) // Radio's second row
            } else {
                check(state + ": Qt heading, tracks", qt.some((e) => e.label === "Song 4" && has(e, "header")) && qt.some((e) => e.label === "Track 1"))
                check(state + ": page below not in the tree", rows.length === 0, rows.slice(0, 3).map((e) => e.label).join("; "))
            }
        }
    }

    // --chrome-trace[=<s>] (ScreenProbe, iOS): records Qt's frames with their presentation
    // time and the native bars every display frame from 0.3 s on; with a value, saves the
    // trace as "trace-*.csv" after that many seconds and quits (--nav-sync saves its own)
    Timer {
        interval: 300
        running: win.args.some((a) => a === "--chrome-trace" || a.startsWith("--chrome-trace="))
        onTriggered: ScreenProbe.traceStart(win)
    }
    Timer {
        interval: Number(win.argValue("chrome-trace")) * 1000
        running: interval > 0
        onTriggered: { ScreenProbe.traceSave("trace"); Qt.quit() }
    }

    // --black-check[=<name>] (ScreenProbe, iOS): 0.5, 1.5 and 3 s after start the window as
    // shown (UIKit bars and Qt's Metal layer), black pixels counted in the whole window and in
    // three bands (the edge blurs' heights at top and bottom, Qt content between); logs
    // "black-check: <s> ..." with a quarter-size PNG "<name>-<s>s.png" in Documents per
    // snapshot, then quits. For counting black starts over many launches (docs/findings.md).
    readonly property real startTime: Date.now()
    property real firstFrame: -1 // ms after startTime
    Timer {
        id: blackCheck
        readonly property bool on: win.args.some((a) => a === "--black-check" || a.startsWith("--black-check="))
        readonly property var times: [0.5, 1.5, 3]
        property int step: 0
        property int ticks: 0
        interval: 500
        repeat: true
        running: on && step < times.length
        onTriggered: {
            ticks++
            const t = times[step]
            if (ticks * 0.5 < t) return
            const name = (win.argValue("black-check") || "black") + "-" + t + "s.png"
            const r = ScreenProbe.snapshot(win, name, win.topInset + 40, win.bottomInset + 40)
            console.log("black-check:", t, "chrome", win.nativeBars ? "native" : "qml", "mode", win.modes[win.modeIndex],
                        "ok", r.ok, "black", (r.black * 100).toFixed(2), "top", (r.blackTop * 100).toFixed(2),
                        "middle", (r.blackMiddle * 100).toFixed(2), "bottom", (r.blackBottom * 100).toFixed(2),
                        "mean", (r.mean || 0).toFixed(1), "firstFrame", firstFrame, "ms", "file", name)
            step++
            if (step === times.length) Qt.quit()
        }
    }

    // full player: create the native one ahead of time (--player-create), test switches
    Timer {
        interval: 1000
        running: win.nativePlayer
        onTriggered: NativeChrome.preparePlayer(win)
    }
    Timer {
        interval: 2000
        running: win.args.includes("--open-player") || win.demoPose === "player"
        onTriggered: win.openPlayer()
    }
    // --player-shot=<file>: 1.5 s after the player opened, grab its window (native only; the
    // overlay is in --shot)
    Timer {
        interval: 1500
        running: win.argValue("player-shot") !== "" && win.nativePlayer && NativeChrome.playerState === "open"
        onTriggered: NativeChrome.grabPlayer(win.argValue("player-shot"))
    }
    // --player-loop[=N] (default 6): after 2.5 s, N times open the full player and close it,
    // one step every 2 s, as the player bar tap and the handle tap would (no dismissal drag).
    // Logs "player-loop: done" and keeps running.
    Timer {
        id: playerLoop
        readonly property bool on: win.args.some((a) => a === "--player-loop" || a.startsWith("--player-loop="))
        readonly property int count: Number(win.argValue("player-loop")) || 6
        property int step: 0
        interval: step === 0 ? 2500 : 2000
        running: on && step < 2 * count + 1
        repeat: true
        onTriggered: {
            if (step === 2 * count) {
                console.log("player-loop: done", count, "native", win.nativePlayer)
            } else if (step % 2 === 0) {
                console.log("player-loop: open", Math.floor(step / 2) + 1, "state", win.nativePlayer ? NativeChrome.playerState : win.overlayOpen)
                win.openPlayer()
            } else {
                console.log("player-loop: close", Math.floor(step / 2) + 1, "state", win.nativePlayer ? NativeChrome.playerState : win.overlayOpen)
                win.closePlayer()
            }
            step++
        }
    }

    // --demo: no pills or fps labels, and a tour in a loop for a screen recording (about
    // 27 s): Home flung down a few screens and back up into the bounce, a song page and
    // back by a swipe (as --nav-loop-swipe), another one and back by the back button, the
    // full player, then a search typed letter by letter and canceled. One step per entry,
    // "<action>@<ms until the next step>". --demo-pose=<name> instead holds one pose for
    // screenshots: home (scrolled under the bars), swipe (a pop stopped half way, as
    // --route-freeze-pop), player (the full player, as --open-player), search (as --search)
    readonly property string demoPose: argValue("demo-pose")
    readonly property bool demo: args.includes("--demo") || demoPose !== ""
    Timer {
        interval: 1500 // after the native bars' insets have settled
        running: win.demoPose === "swipe"
        onTriggered: {
            win.stack.freezeAt = 85 // ms: the page 45 % across
            win.openSong(6, true)
            win.goBack(false)
        }
    }
    Timer {
        id: demoTour
        readonly property string query: "album 7"
        readonly property var script: [
            "home@1500", "fling:5000@2800", "fling:-6500@2600", "push:6@2400", "swipe@1600",
            "push:13@2400", "back@1600", "player@3200", "close@1800", "search@700"]
            .concat(Array.from(query, (c, i) => "type:" + (i + 1) + "@" + (i === 0 ? 900 : i + 1 < query.length ? 220 : 2400)))
            .concat(["cancel@1500"])
        property int step: 0
        interval: 1000
        running: win.args.includes("--demo")
        repeat: true
        onTriggered: {
            const [action, ms] = script[step].split("@")
            const [name, value] = action.split(":")
            if (name === "home") win.currentTab = 0
            else if (name === "fling") win.stack.currentItem.scroller.fling(Number(value))
            else if (name === "push") win.openSong(Number(value))
            else if (name === "swipe") win.stack.testBackSwipe(win.width * 0.55, 500)
            else if (name === "back") win.goBack(false)
            else if (name === "player") win.openPlayer()
            else if (name === "close") win.closePlayer()
            else if (name === "search") win.currentTab = 3
            else if (name === "type") win.typeSearch(query.slice(0, Number(value)))
            else if (name === "cancel") { win.typeSearch(""); win.currentTab = 0 }
            interval = Number(ms)
            step = (step + 1) % script.length
        }
    }

    // frame intervals per episode (framelog.h): the pill and the --frame-log lines
    Binding { target: FrameLog; property: "chrome"; value: win.nativeBars ? "native" : "qml" }
    Binding { target: FrameLog; property: "playerWindow"; value: NativeChrome.playerWindow }
    Binding { target: FrameLog; property: "autoscroll"; value: win.autoScroll }

    // frames per whole second, idle included: only for the --shot line
    onFrameSwapped: {
        frames++
        if (firstFrame < 0) firstFrame = Date.now() - startTime
    }
    onWidthChanged: if (args.includes("--debug")) console.log("geom", x, y, width, height, "safe", safe.top, safe.bottom, "visibility", visibility)
    onHeightChanged: if (args.includes("--debug")) console.log("geom", x, y, width, height, "safe", safe.top, safe.bottom, "visibility", visibility)
    onTopInsetChanged: if (args.includes("--debug")) console.log("insets", topInset, bottomInset)
    onBottomInsetChanged: if (args.includes("--debug")) console.log("insets", topInset, bottomInset)
    Timer {
        interval: 1000
        running: true
        repeat: true
        onTriggered: { win.fps = win.frames; win.frames = 0 }
    }

    // One song in a list (song lists, search results)
    component SongRow: Item {
        id: row
        property int song
        width: ListView.view.width
        height: 76
        // VoiceOver: the row is one button; texts without Accessible are not read, nor
        // is the cover
        Accessible.role: Accessible.Button
        Accessible.name: win.songTitle(row.song) + ", " + win.songArtist(row.song) + ", " + win.songAlbum(row.song)
        Accessible.onPressAction: win.openSong(row.song)

        Image {
            id: cover
            x: 16
            anchors.verticalCenter: parent.verticalCenter
            width: 60
            height: 60
            source: win.coverName(row.song)
            sourceSize: Qt.size(120, 120)
        }
        Column {
            anchors.left: cover.right
            anchors.leftMargin: 14
            anchors.verticalCenter: parent.verticalCenter
            spacing: 3
            Text { text: win.songTitle(row.song); color: "white"; font.pixelSize: 17; font.weight: Font.DemiBold }
            Text { text: win.songArtist(row.song) + "  ·  " + win.songAlbum(row.song); color: "#a0a0aa"; font.pixelSize: 14 }
        }
    }

    // A song list. `order` comes from the navigator: 0 Home in order, 1 Radio shuffled,
    // 2 Library reversed. Scrolling and row taps go through FlutterScroller (Flutter's
    // iOS physics), so the ListView itself is not interactive.
    Component {
        id: songListPage
        ListView {
            id: list
            property int order: 0
            readonly property FlutterScroller scroller: FlutterScroller {
                target: list
                tapEnabled: true
                onTapped: (x, y) => {
                    const row = list.itemAt(x, y)
                    if (row) win.openSong(row.song)
                }
            }
            interactive: false
            // no current item: a ListView keeps it alive however far it scrolled away, and
            // VoiceOver would read it (a row far above the screen)
            currentIndex: -1
            topMargin: win.topInset + 8
            bottomMargin: win.bottomInset + 8
            model: win.songCount
            delegate: SongRow {
                required property int index
                song: list.order === 0 ? index
                    : list.order === 1 ? (index * 151) % win.songCount
                    : win.songCount - 1 - index
            }

            Component.onCompleted: {
                const scroll = win.argValue("scroll") || (win.demoPose === "home" ? "1130" : "")
                if (scroll && order === 0) contentY = Number(scroll) - topMargin
            }

            NumberAnimation on contentY {
                running: win.autoScroll && list.order === 0
                from: -list.topMargin
                to: win.songCount * 76 - list.height
                duration: 120000
                loops: Animation.Infinite
            }
        }
    }

    // Song page: big cover, then a track list, so the bars have content under them. The
    // back swipe from the left edge goes through its scroller's gesture arena.
    Component {
        id: detailPage
        ListView {
            id: detail
            property int song
            // nothing to tap here: alone, the drag starts at touch down, without the slop;
            // in the back swipe strip it competes with the edge drag
            readonly property FlutterScroller scroller: FlutterScroller { target: detail }
            interactive: false
            currentIndex: -1 // see the song list
            topMargin: win.topInset + 8
            bottomMargin: win.bottomInset + 8
            model: 24
            header: Column {
                width: detail.width
                spacing: 6
                bottomPadding: 20
                Image {
                    anchors.horizontalCenter: parent.horizontalCenter
                    width: Math.min(parent.width - 64, 340)
                    height: width
                    source: win.coverName(detail.song)
                    sourceSize: Qt.size(680, 680)
                }
                Item { width: 1; height: 10 }
                Text {
                    anchors.horizontalCenter: parent.horizontalCenter
                    text: win.songTitle(detail.song); color: "white"; font.pixelSize: 24; font.weight: Font.Bold
                    Accessible.role: Accessible.Heading
                    Accessible.name: text
                }
                Text { anchors.horizontalCenter: parent.horizontalCenter; text: win.songArtist(detail.song); color: "#ff5a78"; font.pixelSize: 18; Accessible.name: text }
            }
            delegate: Item {
                required property int index
                width: ListView.view.width
                height: 52
                Accessible.role: Accessible.StaticText
                Accessible.name: "Track " + (index + 1)
                Text { x: 24; anchors.verticalCenter: parent.verticalCenter; text: parent.index + 1; color: "#a0a0aa"; font.pixelSize: 16 }
                Text { x: 60; anchors.verticalCenter: parent.verticalCenter; text: "Track " + (parent.index + 1); color: "white"; font.pixelSize: 17 }
                Rectangle { x: 60; anchors.bottom: parent.bottom; width: parent.width - 60; height: 1; color: "#22ffffff" }
            }
        }
    }

    // Search tab: the results for win.searchText. With native bars the field is UIKit's
    // (UISearchTab, at the bottom above the keyboard; its height is in bottomInset), else a
    // QML field at the top of the page.
    Component {
        id: searchPage
        Item {
            id: searchRoot
            ListView {
                id: results
                readonly property FlutterScroller scroller: FlutterScroller {
                    target: results
                    tapEnabled: true
                    onTapped: (x, y) => {
                        const row = results.itemAt(x, y)
                        if (row) win.openSong(row.song)
                    }
                }
                anchors.fill: parent
                interactive: false
                currentIndex: -1 // see the song list
                topMargin: win.topInset + 8 + (field.visible ? field.height + 8 : 0)
                bottomMargin: win.bottomInset + 8
                model: win.searchResults
                delegate: SongRow {
                    required property int modelData
                    song: modelData
                }
                onModelChanged: contentY = -topMargin // new results start at the top
            }
            Text {
                visible: results.count === 0
                anchors.centerIn: parent
                text: win.searchText === "" ? "Search" : "No Results"
                color: "#a0a0aa"
                font.pixelSize: 22
                Accessible.name: text
            }
            TextField {
                id: field
                visible: !win.nativeBars
                x: 16
                y: win.topInset + 8
                width: parent.width - 32
                placeholderText: "Songs, Artists, Albums"
                text: win.qmlSearchText
                onTextEdited: win.qmlSearchText = text
                color: "white"
                placeholderTextColor: "#a0a0aa"
                font.pixelSize: 17
                background: Rectangle { radius: 18; color: "#2c2c32" }
                Accessible.name: "Search"
                Connections {
                    target: win
                    function onCurrentTabChanged() { field.focus = false } // the keyboard goes
                }
            }
        }
    }

    // Everything the edge blurs sample from: background plus pages. The
    // background must be inside, otherwise the blurred copy is transparent
    // where text was and the sharp text shows through.
    Item {
        id: content
        anchors.fill: parent

        Rectangle {
            anchors.fill: parent
            color: win.color
        }

        // one page stack per tab, with Flutter's Cupertino page transitions and back swipe
        CupertinoNavigator {
            id: homeStack
            tab: 0
            anchors.fill: parent
            visible: win.currentTab === tab
            pageColor: win.color
            edgeWidth: Math.max(20, win.safe.left)
            initialPage: songListPage
            initialProperties: ({ order: 0 })
            onGesturePopped: win.gesturePopped(tab)
            onUserGestureInProgressChanged: if (!userGestureInProgress) win.gestureEnded(tab)
            onTransitionChanged: (top, below, routes, running) => win.transitionChanged(tab, top, below, routes, running)
        }
        CupertinoNavigator {
            id: radioStack
            tab: 1
            anchors.fill: parent
            visible: win.currentTab === tab
            pageColor: win.color
            edgeWidth: Math.max(20, win.safe.left)
            initialPage: songListPage
            initialProperties: ({ order: 1 })
            onGesturePopped: win.gesturePopped(tab)
            onUserGestureInProgressChanged: if (!userGestureInProgress) win.gestureEnded(tab)
            onTransitionChanged: (top, below, routes, running) => win.transitionChanged(tab, top, below, routes, running)
        }
        CupertinoNavigator {
            id: libraryStack
            tab: 2
            anchors.fill: parent
            visible: win.currentTab === tab
            pageColor: win.color
            edgeWidth: Math.max(20, win.safe.left)
            initialPage: songListPage
            initialProperties: ({ order: 2 })
            onGesturePopped: win.gesturePopped(tab)
            onUserGestureInProgressChanged: if (!userGestureInProgress) win.gestureEnded(tab)
            onTransitionChanged: (top, below, routes, running) => win.transitionChanged(tab, top, below, routes, running)
        }
        CupertinoNavigator {
            id: searchStack
            tab: 3
            anchors.fill: parent
            visible: win.currentTab === tab
            pageColor: win.color
            edgeWidth: Math.max(20, win.safe.left)
            initialPage: searchPage
            onGesturePopped: win.gesturePopped(tab)
            onUserGestureInProgressChanged: if (!userGestureInProgress) win.gestureEnded(tab)
            onTransitionChanged: (top, below, routes, running) => win.transitionChanged(tab, top, below, routes, running)
        }
    }

    EdgeBlur {
        source: content
        atTop: true
        mode: win.argValue("only") === "bottom" ? "off" : win.modes[win.modeIndex]
        anchors { top: parent.top; left: parent.left; right: parent.right }
        height: win.topInset + 40
    }

    EdgeBlur {
        source: content
        atTop: false
        mode: win.argValue("only") === "top" ? "off" : win.modes[win.modeIndex]
        anchors { bottom: parent.bottom; left: parent.left; right: parent.right }
        height: win.bottomInset + 40
    }

    component Pill: Rectangle {
        property alias label: text.text
        signal tapped()
        height: 36
        width: text.implicitWidth + 28
        radius: 18
        color: "#d01c1c22"
        border.color: "#40ffffff"
        Text { id: text; anchors.centerIn: parent; color: "white"; font.pixelSize: 14; font.weight: Font.DemiBold }
        TapHandler { onTapped: parent.tapped() }
        Accessible.role: Accessible.Button
        Accessible.name: label
        Accessible.onPressAction: tapped()
    }

    Row {
        visible: !win.demo
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom
        anchors.bottomMargin: win.bottomInset + 12
        spacing: 8
        Pill {
            label: "Blur: " + win.modeNames[win.modes[win.modeIndex]]
            onTapped: win.modeIndex = (win.modeIndex + 1) % win.modes.length
        }
        Pill {
            label: win.autoScroll ? "Stop" : "Scroll"
            onTapped: win.autoScroll = !win.autoScroll
        }
        Pill {
            visible: NativeChrome.available
            label: win.nativeBars ? "Native" : "QML"
            onTapped: win.switchChrome()
        }
        // fps of the last or running episode of frames, not of the second (framelog.h)
        Pill { label: FrameLog.fps + " fps"; Accessible.role: Accessible.StaticText }
    }

    // QML bars: the counterpart to the native ones, and the fallback without iOS 26.
    component Bar: Rectangle {
        color: "#d8222228"
        border.color: "#30ffffff"
    }

    Item {
        id: topBar
        visible: !win.nativeBars
        anchors { top: parent.top; left: parent.left; right: parent.right; topMargin: win.safe.top }
        height: 52

        Bar {
            visible: win.stack.depth > 1
            enabled: !win.stack.userGestureInProgress
            x: 16
            anchors.verticalCenter: parent.verticalCenter
            width: 44
            height: 44
            radius: 22
            Text { anchors.centerIn: parent; anchors.horizontalCenterOffset: -2; text: "‹"; color: "white"; font.pixelSize: 30 }
            TapHandler { onTapped: win.goBack(false) }
            Accessible.role: Accessible.Button
            Accessible.name: "Back"
            Accessible.onPressAction: win.goBack(false)
        }
        Text {
            anchors.centerIn: parent
            text: win.stack.depth > 1 && win.stack.currentItem ? win.songTitle(win.stack.currentItem.song) : win.tabNames[win.currentTab]
            color: "white"
            font.pixelSize: 17
            font.weight: Font.DemiBold
            Accessible.role: Accessible.Heading
            Accessible.name: text
        }
    }

    Column {
        id: bottomBars
        visible: !win.nativeBars
        anchors { bottom: parent.bottom; left: parent.left; right: parent.right; bottomMargin: Math.max(win.safe.bottom - 8, 12); leftMargin: 16; rightMargin: 16 }
        spacing: 8

        Bar {
            width: parent.width
            height: 56
            radius: 28
            TapHandler { onTapped: win.openPlayer() }
            Accessible.role: Accessible.Button
            Accessible.name: win.songTitle(win.song) + ", " + win.songArtist(win.song)
            Accessible.onPressAction: win.openPlayer()
            Image {
                id: miniCover
                x: 10
                anchors.verticalCenter: parent.verticalCenter
                width: 38
                height: 38
                source: win.coverName(win.song)
                sourceSize: Qt.size(76, 76)
                asynchronous: true // a song change must not decode on the main thread (push stall)
            }
            Column {
                anchors { left: miniCover.right; leftMargin: 12; verticalCenter: parent.verticalCenter }
                Text { text: win.songTitle(win.song); color: "white"; font.pixelSize: 15; font.weight: Font.DemiBold }
                Text { text: win.songArtist(win.song); color: "#c0c0c8"; font.pixelSize: 14 }
            }
            Row {
                anchors { right: parent.right; rightMargin: 14; verticalCenter: parent.verticalCenter }
                spacing: 4
                Text {
                    width: 40; height: 40; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter
                    text: win.playing ? "❚❚" : "▶"; color: "white"; font.pixelSize: 20
                    TapHandler { onTapped: win.playing = !win.playing }
                    Accessible.role: Accessible.Button
                    Accessible.name: win.playing ? "Pause" : "Play"
                    Accessible.onPressAction: win.playing = !win.playing
                }
                Text {
                    width: 40; height: 40; horizontalAlignment: Text.AlignHCenter; verticalAlignment: Text.AlignVCenter
                    text: "▶▶"; color: "white"; font.pixelSize: 16
                    TapHandler { onTapped: win.song = (win.song + 1) % win.songCount }
                    Accessible.role: Accessible.Button
                    Accessible.name: "Next"
                    Accessible.onPressAction: win.song = (win.song + 1) % win.songCount
                }
            }
        }

        Row {
            width: parent.width
            spacing: 10
            Bar {
                width: parent.width - 10 - 62
                height: 62
                radius: 31
                Row {
                    anchors.fill: parent
                    anchors.margins: 4
                    Repeater {
                        model: 3
                        Rectangle {
                            required property int index
                            width: parent.width / 3
                            height: parent.height
                            radius: height / 2
                            color: win.currentTab === index ? "#30ffffff" : "transparent"
                            Text {
                                anchors.centerIn: parent
                                text: win.tabNames[parent.index]
                                color: win.currentTab === parent.index ? "#ff5a78" : "white"
                                font.pixelSize: 13
                                font.weight: Font.DemiBold
                            }
                            TapHandler { onTapped: win.currentTab = parent.index }
                            Accessible.role: Accessible.PageTab
                            Accessible.name: win.tabNames[index]
                            Accessible.selected: win.currentTab === index
                            Accessible.onPressAction: win.currentTab = index
                        }
                    }
                }
            }
            Bar {
                width: 62
                height: 62
                radius: 31
                Text { anchors.centerIn: parent; text: "⌕"; color: win.currentTab === 3 ? "#ff5a78" : "white"; font.pixelSize: 26 }
                TapHandler { onTapped: win.currentTab = 3 }
                Accessible.role: Accessible.PageTab
                Accessible.name: "Search"
                Accessible.selected: win.currentTab === 3
                Accessible.onPressAction: win.currentTab = 3
            }
        }
    }

    // full player without native bars: NowPlaying as an overlay that slides up; drag the top
    // part down or tap the handle to close
    Item {
        id: playerOverlay
        property real dragY: 0
        property bool transitioning: false // marks the frame log when the slide ends
        width: win.width
        height: win.height
        y: win.overlayOpen ? dragY : height
        visible: !win.nativePlayer && y < height
        Behavior on y {
            enabled: !overlayDrag.active
            NumberAnimation {
                id: slide
                duration: 420
                easing.type: Easing.OutCubic
                onRunningChanged: {
                    if (running || !playerOverlay.transitioning) return
                    playerOverlay.transitioning = false
                    FrameLog.markPlayerState(win.overlayOpen ? "open" : "closed")
                }
            }
        }
        MouseArea { anchors.fill: parent } // nothing reaches the pages below
        Loader {
            anchors.fill: parent
            active: !win.nativePlayer && (win.overlayOpen || playerOverlay.visible)
            sourceComponent: NowPlaying { app: win }
        }
        // the top part takes the drag down (the list and sliders below keep theirs)
        Item {
            width: parent.width
            height: win.safe.top + 120
            DragHandler {
                id: overlayDrag
                target: null
                xAxis.enabled: false
                onTranslationChanged: playerOverlay.dragY = Math.max(0, translation.y)
                onActiveChanged: {
                    if (active) {
                        FrameLog.markPlayerState("closing")
                        return
                    }
                    playerOverlay.transitioning = true
                    if (playerOverlay.dragY > 120) {
                        win.overlayOpen = false
                    } else {
                        FrameLog.markPlayerState("opening")
                        playerOverlay.dragY = 0
                    }
                }
            }
        }
    }
    onOverlayOpenChanged: {
        if (overlayOpen) playerOverlay.dragY = 0
        if (nativePlayer) return
        playerOverlay.transitioning = true
        FrameLog.markPlayerState(overlayOpen ? "opening" : "closing")
    }
}
