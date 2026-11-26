import UIKit

// Native bars over the Qt view, in the style of Apple Music on iOS 26: a tab bar with
// Home, Radio, Library and a separate search tab, a player bar above it
// (bottomAccessory) and a navigation bar with the round glass back button.
//
// The tab bar controller covers the whole screen, but only its bars take touches.
// Everything else returns nil from hitTest, so UIKit hands the touch to the Qt view
// below. The navigation stacks only mirror the QML page stacks: QML pushes and pops,
// and a tap on the back button is reported back (QML then runs its own pop transition;
// this side animates its bar itself). A pop from QML (pop(inTab:), e.g. when a back swipe
// in Qt completes) is not reported back.
//
// Two ways to mirror the stacks (itemBars, --native-nav=vc|items):
// - vc: per tab a UINavigationController that pushes and pops transparent content view
//   controllers. UIKit then runs its container transition (moving views, dimming,
//   shadow) over Qt's Metal layer.
// - items: per tab one transparent view controller holding a standalone UINavigationBar;
//   push and pop only change the bar's items (pushItem/popItem), so only the bar changes
//   (title, back button). iOS 27 does not animate a standalone bar's items, so by default
//   Qt drives its titles and back button frame by frame (--nav-anim=driven, see
//   BarTabViewController). A UINavigationController's own bar refuses pushNavigationItem
//   ("cannot call ... directly on a UINavigationBar managed by a controller"), hence the
//   standalone bar.
@available(iOS 26.0, *)
@objc(NativeChromeController)
public final class NativeChromeController: NSObject, UITabBarControllerDelegate, UINavigationControllerDelegate,
    UISearchResultsUpdating, UISearchControllerDelegate {
    @objc public var onTabSelected: ((Int) -> Void)?
    // the search tab's field: its text on every change ("" when search ends)
    @objc public var onSearchText: ((String) -> Void)?
    @objc public var onBack: (() -> Void)?
    @objc public var onPlayPause: (() -> Void)?
    @objc public var onNext: (() -> Void)?
    @objc public var onMiniPlayerTapped: (() -> Void)?
    @objc public var onDepthChanged: ((Int) -> Void)?
    @objc public var onInsetsChanged: ((CGFloat, CGFloat) -> Void)?
    // full player card: state 0 closed, 1 opening, 2 open, 3 closing (see PlayerCardViewController);
    // layout: the card view's size, which the Qt window inside it takes over
    @objc public var onPlayerState: ((Int) -> Void)?
    @objc public var onPlayerLayout: ((CGFloat, CGFloat) -> Void)?
    // --player-style=sheet: a page sheet instead of the zoom transition
    @objc public var playerSheet = false
    // --player-presentation=full: .fullScreen instead of .overFullScreen (zoom only)
    @objc public var playerFullScreen = false
    // --player-gate: no interactive dismissal from these rects (card coordinates; the
    // queue list and the sliders in Qt)
    @objc public var playerGate = true
    @objc public var playerNoDismissRects: [NSValue] = []
    // --player-style=cover: UIKit's .coverVertical as preferredTransition (comparison only)
    @objc public var playerCover = false
    // --player-zoom: source and alignment of the zoom (see presentPlayer, docs/architecture.md, Native bars).
    // On iOS 26+ a zoom out of a glass view (the accessory) runs as a glass morph whose
    // width dips below the bar's (to about 320 pt) before it grows; from a plain view the
    // card's rect runs straight from the source rect to the screen, as in Apple Music.
    //   custom:   no zoom: own transition out of the bar (default; CardTransition)
    //   bar-fixed: bar, plus the Qt content kept at full size during the morph (MorphFollower)
    //   bar:      source = the player bar's content view (step 1; the glass morph scales the
    //             content with it)
    //   proxy:    source = a plain, invisible stand-in exactly over the player bar (width
    //             388 -> 430 like the original, but no glass morph)
    //   top:      bar, plus an alignment rect at the card's top (no effect on the morph)
    //   wide:     source = a plain stand-in over the bar's height in full width (430 throughout)
    //   wide-top: wide plus the alignment rect
    @objc public var playerZoom = "custom"
    // --player-trace: log the card's on-screen rect every display frame during transitions
    @objc public var playerTrace = false
    // --player-snap: grab the screen half way through each custom transition (Documents)
    @objc public var playerSnap = false
    // --player-drag-test=back|close: a close request drags the custom card instead
    @objc public var playerDragTest = ""
    private var snapCount = 0
    // the main Qt window's view (QUIView), for VoiceOver's reading order (updateAccessibilityOrder)
    @objc public weak var qtView: UIView? {
        didSet { updateAccessibilityOrder() }
    }
    private weak var rootView: UIView?
    @objc public var debugHits: Bool {
        get { host.debugHits }
        set { host.debugHits = newValue }
    }

    private let itemBars: Bool
    private let tabController = UITabBarController()
    private let navs: [UINavigationController] // vc mode
    private let barTabs: [BarTabViewController] // items mode
    private let tabs: [UITab]
    private let player = PlayerBarView()
    private let host = PassthroughHostView()
    // per tab: the stack size this side knows of. pop(inTab:) sets it before popping, so the
    // delegate reports only pops that UIKit made by itself (the back button) as onBack.
    private var counts = [1, 1, 1, 1]
    private var lastInsets = (top: CGFloat(-1), bottom: CGFloat(-1))
    private var card: PlayerCardViewController?
    // from present until the card is gone: the zoom transition moves the player bar and
    // changes the presenter's safe area for its duration; QML would lay out the pages anew
    // under the card, so the insets stay as they were and are reported again afterwards
    private var playerUp = false
    // --player-zoom=proxy|wide|wide-top: an invisible plain view where the player bar is
    private let barProxy = UIView()
    private let trace = CardTrace()
    // --player-zoom=custom
    private let cardTransition = CardTransition()
    // the search tab: a UISearchController without a results controller on the tab's root
    // (UISearchTab places its field, the results are Qt's); the keyboard's top in host
    // coordinates (infinity while hidden), for the bottom inset
    private let search = UISearchController(searchResultsController: nil)
    private var keyboardTop = CGFloat.infinity
    private var lastSearchText = ""

    @objc public init(itemBars: Bool, drivenBars: Bool) {
        self.itemBars = itemBars
        let names = ["Home", "Radio", "Library", "Search"]
        let symbols = ["house.fill", "dot.radiowaves.left.and.right", "music.note.square.stack.fill"]
        var navs: [UINavigationController] = []
        var barTabs: [BarTabViewController] = []
        var roots: [UIViewController]
        let searchRoot: UIViewController // holds the search controller in its navigationItem
        if itemBars {
            barTabs = names.map { BarTabViewController(rootTitle: $0, driven: drivenBars) }
            roots = barTabs
            // UIKit takes a search controller only from a view controller in a navigation
            // controller; its bar stays hidden (the tab's standalone bar shows title and back)
            let nav = UINavigationController(rootViewController: barTabs[3])
            nav.setNavigationBarHidden(true, animated: false)
            nav.view.backgroundColor = .clear
            roots[3] = nav
            searchRoot = barTabs[3]
        } else {
            navs = names.map { name in
                let root = ClearPageController()
                root.title = name
                let nav = UINavigationController(rootViewController: root)
                nav.view.backgroundColor = .clear
                nav.interactivePopGestureRecognizer?.isEnabled = false
                return nav
            }
            roots = navs
            searchRoot = navs[3].viewControllers[0]
        }
        var tabs: [UITab] = (0..<3).map { i in
            UITab(title: names[i], image: UIImage(systemName: symbols[i]), identifier: names[i]) { _ in roots[i] }
        }
        let searchTab = UISearchTab { _ in roots[3] }
        searchTab.automaticallyActivatesSearch = true // field and keyboard come up with the tab
        tabs.append(searchTab)
        self.navs = navs
        self.barTabs = barTabs
        self.tabs = tabs
        super.init()

        tabController.tabs = tabs
        tabController.delegate = self
        tabController.tabBarMinimizeBehavior = .never
        tabController.overrideUserInterfaceStyle = .dark
        tabController.view.backgroundColor = .clear
        tabController.view.tintColor = .systemPink
        tabController.bottomAccessory = UITabAccessory(contentView: player)
        search.searchResultsUpdater = self
        search.delegate = self
        search.obscuresBackgroundDuringPresentation = false
        searchRoot.navigationItem.searchController = search
        searchRoot.definesPresentationContext = true // presents inside the host, not over Qt
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged(_:)),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
        for nav in navs {
            nav.delegate = self
            (nav.topViewController as? ClearPageController)?.onLayout = { [weak self] in self?.reportInsets() }
        }
        for (i, tab) in barTabs.enumerated() {
            tab.onLayout = { [weak self] in self?.reportInsets() }
            tab.onUserPop = { [weak self] in self?.barTabPoppedByUser(i) }
            tab.onLog = { [weak self] message in
                if self?.debugHits == true { NSLog("NativeChrome items tab %d: %@", i, message) }
            }
        }

        player.onTap = { [weak self] in self?.onMiniPlayerTapped?() }
        player.onPlayPause = { [weak self] in self?.onPlayPause?() }
        player.onNext = { [weak self] in self?.onNext?() }
        player.onLayout = { [weak self] in self?.reportInsets() }
        host.onLayout = { [weak self] in self?.reportInsets() }
        barProxy.isUserInteractionEnabled = false
        barProxy.backgroundColor = .clear
        trace.onLog = { message in NSLog("NativeChrome trace %@", message) }
        host.passthroughRoots = [tabController.view]
        host.touchViews = { [weak self] in
            guard let self else { return [] }
            return [self.tabController.tabBar, self.player, self.search.searchBar] + self.navs.map(\.navigationBar)
                + self.barTabs.map(\.bar)
        }
    }

    // MARK: Called from Qt

    @objc public func install(in root: UIViewController) {
        guard host.superview == nil else { return }
        host.frame = root.view.bounds
        host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        tabController.view.frame = host.bounds
        tabController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        root.addChild(tabController)
        host.addSubview(tabController.view)
        root.view.addSubview(host)
        tabController.didMove(toParent: root)
        rootView = root.view
        updateAccessibilityOrder()
        hookEscape(root)
    }

    @objc public func uninstall() {
        rootView?.accessibilityElements = nil
        rootView = nil
        if Self.escapeTarget === self { Self.escapeTarget = nil }
        tabController.willMove(toParent: nil)
        host.removeFromSuperview()
        tabController.view.removeFromSuperview()
        tabController.removeFromParent()
    }

    // Qt may raise its own view when the window gets active; keep the bars on top.
    @objc public func bringToFront() {
        host.superview?.bringSubviewToFront(host)
    }

    @objc public func selectTab(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        tabController.selectedTab = tabs[index]
        if index != 3 { endSearchEditing() }
        onDepthChanged?(currentDepth)
        reportInsets()
        updateAccessibilityOrder()
    }

    @objc public func push(title: String) {
        if currentIndex == 3 { endSearchEditing() } // a result opens: the keyboard goes
        if itemBars {
            let tab = barTabs[currentIndex]
            tab.push(title: title, animated: host.window != nil)
            onDepthChanged?(currentDepth)
            return
        }
        let page = ClearPageController()
        page.title = title
        page.onLayout = { [weak self] in self?.reportInsets() }
        currentNav.pushViewController(page, animated: host.window != nil)
    }

    // tab: -1 for the current one. Animated only if that stack is on screen.
    @objc(popInTab:) public func pop(inTab tab: Int) {
        let i = tabs.indices.contains(tab) ? tab : currentIndex
        if itemBars {
            if barTabs[i].popTop(animated: host.window != nil && i == currentIndex), i == currentIndex {
                onDepthChanged?(currentDepth)
            }
            return
        }
        let nav = navs[i]
        guard nav.viewControllers.count > 1, let page = nav.topViewController else { return }
        popPage(page, inTab: i)
    }

    // Pops the page Qt has popped. A back swipe in Qt can complete while UIKit still runs
    // the push animation of that very page (the swipe may start during a push); UIKit does
    // not take a pop in the middle of a transition reliably, so it waits for the
    // transition's end. Meanwhile the count already leaves the page out, so a tap on the
    // native back button that pops it is not reported as a second back. If another page
    // came on top meanwhile, the page is taken out of the stack without animation; if it
    // is gone already, nothing happens.
    private func popPage(_ page: UIViewController, inTab i: Int) {
        let nav = navs[i]
        guard let index = nav.viewControllers.firstIndex(of: page), index > 0 else { return }
        if let coordinator = nav.transitionCoordinator {
            if nav.topViewController === page { counts[i] = nav.viewControllers.count - 1 }
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                // after the transition has fully ended
                DispatchQueue.main.async { self?.popPage(page, inTab: i) }
            }
            return
        }
        if nav.topViewController === page {
            // the count after this pop, set first: willShow may run inside popViewController
            counts[i] = nav.viewControllers.count - 1
            if nav.popViewController(animated: host.window != nil && i == currentIndex) == nil {
                counts[i] = nav.viewControllers.count // UIKit refused, nothing popped
            }
        } else {
            nav.setViewControllers(nav.viewControllers.filter { $0 !== page }, animated: false)
            counts[i] = nav.viewControllers.count
            if i == currentIndex { onDepthChanged?(nav.viewControllers.count - 1) }
        }
    }

    // items mode with --nav-anim=driven: where Qt's top page and the page below it are in
    // tab `tab`, as fractions of the width, its number of routes and whether a transition
    // or back swipe runs (CupertinoNavigator::transitionChanged); see BarTabViewController
    @objc(setTransitionInTab:top:below:routes:running:)
    public func setTransition(inTab tab: Int, top: CGFloat, below: CGFloat, routes: Int, running: Bool) {
        guard itemBars, barTabs.indices.contains(tab) else { return }
        barTabs[tab].setMotion(top: top, below: below, routes: routes, running: running)
    }

    // MARK: Search

    // --search=<text>, --demo: as if typed into the search tab's field; "" as Cancel
    @objc public func testSearch(_ text: String) {
        guard !text.isEmpty else {
            search.isActive = false
            return
        }
        search.isActive = true
        search.searchBar.text = text
        updateSearchResults(for: search)
        // the keyboard, as after a tap into the field (once the field is in place; the
        // field's window is not always the key window then, and without that no keyboard)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.search.isActive else { return }
            self.host.window?.makeKey()
            self.search.searchBar.searchTextField.becomeFirstResponder()
        }
    }

    public func updateSearchResults(for searchController: UISearchController) {
        let text = searchController.searchBar.text ?? ""
        guard text != lastSearchText else { return }
        lastSearchText = text
        onSearchText?(text)
    }

    public func didPresentSearchController(_ searchController: UISearchController) {
        logSearch("present")
        DispatchQueue.main.async { [weak self] in self?.reportInsets() }
    }

    public func didDismissSearchController(_ searchController: UISearchController) {
        if lastSearchText != "" {
            lastSearchText = ""
            onSearchText?("")
        }
        logSearch("dismiss")
        // automaticallyActivatesSearch: a cancel goes back to the tab selected before
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onTabSelected?(self.currentIndex)
            self.onDepthChanged?(self.currentDepth)
            self.reportInsets()
        }
    }

    private func endSearchEditing() {
        search.searchBar.searchTextField.resignFirstResponder()
    }

    @objc private func keyboardChanged(_ note: Notification) {
        let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .null
        let frame = host.window == nil || end.isNull ? CGRect.null : host.convert(end, from: nil)
        let hidden = note.name == UIResponder.keyboardWillHideNotification || frame.isNull
            || frame.minY >= host.bounds.maxY
        keyboardTop = hidden ? .infinity : frame.minY
        // after UIKit has moved the search field along
        DispatchQueue.main.async { [weak self] in self?.reportInsets() }
    }

    // --debug: where the search field went and whether a touch beside it still reaches Qt
    private func logSearch(_ what: String) {
        guard debugHits, let window = host.window else { return }
        let bar = search.searchBar
        var chain: [String] = []
        var v: UIView? = bar.superview
        while let view = v, !(view is UIWindow), chain.count < 8 {
            chain.append(String(describing: type(of: view)))
            v = view.superview
        }
        let middle = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        let hit = window.hitTest(middle, with: nil).map { String(describing: type(of: $0)) } ?? "nil"
        NSLog("NativeChrome search %@: active %d field %@ in window %d, superviews %@; hit at middle -> %@", what,
              search.isActive ? 1 : 0, NSCoder.string(for: bar.convert(bar.bounds, to: nil)), bar.window != nil ? 1 : 0,
              chain.joined(separator: " < "), hit)
    }

    // MARK: Full player

    // Presents the card with `content` (the Qt window's view) inside, zooming out of the
    // player bar (or as a page sheet). Returns false if it cannot be presented now.
    @objc(presentPlayerWithContent:animated:)
    public func presentPlayer(content: UIView, animated: Bool) -> Bool {
        guard host.window != nil else { return false }
        let card = self.card ?? makeCard()
        guard card.presentingViewController == nil, tabController.presentedViewController == nil else { return false }
        // the size it will have, so the Qt view starts at it (UIKit sets the same frame)
        card.view.frame = tabController.view.bounds
        let custom = !playerSheet && !playerCover && playerZoom == "custom"
        card.setCustom(custom)
        card.embed(content)
        card.keepContentSize = !playerSheet && !playerCover && playerZoom == "bar-fixed"
        card.transitioningDelegate = nil
        card.modalPresentationCapturesStatusBarAppearance = false
        if custom {
            // own transition (CardTransition): the card grows out of the player bar's glass
            card.preferredTransition = nil
            card.modalPresentationStyle = .custom
            card.modalPresentationCapturesStatusBarAppearance = true
            card.transitioningDelegate = cardTransition
            cardTransition.attach(card)
        } else if playerSheet {
            card.preferredTransition = nil
            card.modalPresentationStyle = .pageSheet
            if let sheet = card.sheetPresentationController {
                sheet.detents = [.large()]
                sheet.prefersGrabberVisible = false // Qt draws the handle
            }
        } else if playerCover {
            card.modalPresentationStyle = playerFullScreen ? .fullScreen : .overFullScreen
            card.preferredTransition = .coverVertical
        } else {
            // .overFullScreen keeps the tab bar controller and the Qt main view in the
            // window behind the card (.fullScreen removes them once the card is up and puts
            // them back when a dismissal starts)
            card.modalPresentationStyle = playerFullScreen ? .fullScreen : .overFullScreen
            let options = UIViewController.Transition.ZoomOptions()
            options.interactiveDismissShouldBegin = { [weak self] context in
                self?.dismissShouldBegin(context) ?? true
            }
            let wide = usesBarProxy
            if playerZoom.hasSuffix("top") {
                // UIKit lays the source over this rect of the card: a strip at the card's
                // top, full width, with the source's aspect ratio. The card then starts as
                // the bar (same width) and its frame runs to the full screen.
                options.alignmentRectProvider = { context in
                    let card = context.zoomedViewController.view.bounds
                    let source = context.sourceView.bounds
                    guard source.width > 0 else { return nil }
                    return CGRect(x: 0, y: 0, width: card.width, height: card.width * source.height / source.width)
                }
            }
            if wide { placeBarProxy() }
            card.preferredTransition = .zoom(options: options) { [weak self] _ in
                guard let self else { return nil }
                return wide ? self.barProxy : self.player
            }
        }
        playerUp = true
        if playerTrace {
            trace.dumpTree = debugHits
            trace.begin(card: card, source: playerSourceView, label: "present")
        }
        tabController.present(card, animated: animated)
        if debugHits || playerTrace {
            NSLog("NativeChrome player: present style=%@ zoom=%@ presentation=%ld presenter=%@ bar=%@ source=%@",
                  playerSheet ? "sheet" : (playerCover ? "cover" : "zoom"), playerZoom,
                  card.modalPresentationStyle.rawValue, String(describing: type(of: card.presentingViewController ?? card)),
                  NSCoder.string(for: player.convert(player.bounds, to: nil)),
                  NSCoder.string(for: playerSourceView.convert(playerSourceView.bounds, to: nil)))
            if debugHits {
                // the player bar's superviews, to see which one draws the glass
                var v: UIView? = player
                while let view = v, !(view is UIWindow) {
                    NSLog("NativeChrome player: bar chain %@ %@", String(describing: type(of: view)),
                          NSCoder.string(for: view.convert(view.bounds, to: nil)))
                    v = view.superview
                }
            }
        }
        return true
    }

    private var usesBarProxy: Bool { playerZoom.hasPrefix("wide") || playerZoom == "proxy" }
    private var playerSourceView: UIView { usesBarProxy ? barProxy : player }

    // the stand-in source: the player bar's rect (proxy) or its height in full width (wide)
    private func placeBarProxy() {
        let root = tabController.view!
        if barProxy.superview !== root { root.addSubview(barProxy) }
        let bar = player.convert(player.bounds, to: root)
        barProxy.frame = playerZoom == "proxy" ? bar
            : CGRect(x: 0, y: bar.minY, width: root.bounds.width, height: bar.height)
    }

    @objc(dismissPlayerAnimated:)
    public func dismissPlayer(animated: Bool) {
        guard let card, card.presentingViewController != nil, !card.isBeingDismissed else { return }
        if card.custom, !playerDragTest.isEmpty, !card.isBeingPresented, !cardTransition.running {
            let back = playerDragTest == "back"
            cardTransition.testDrag(distance: back ? 150 : 420, velocity: back ? 0 : 900)
            return
        }
        if card.custom, card.isBeingPresented || cardTransition.running {
            cardTransition.pendingDismiss = true // after the open has settled
            return
        }
        if usesBarProxy { placeBarProxy() }
        if playerTrace { trace.begin(card: card, source: playerSourceView, label: "dismiss") }
        card.dismiss(animated: animated)
    }

    // the card's view, for the log (layer, scale, safe area)
    @objc public var playerCardView: UIView? { card?.viewIfLoaded }

    private func makeCard() -> PlayerCardViewController {
        let card = PlayerCardViewController()
        card.onState = { [weak self] state in
            guard let self else { return }
            self.onPlayerState?(state)
            // VoiceOver: into the card when it is open (its first element), back to the player
            // bar's song when it is gone
            if state == 2 { A11yProbe.post("screenChanged", argument: nil) }
            if state == 0 { A11yProbe.post("screenChanged", argument: self.player.songElement) }
            if state == 0 || state == 2 { self.trace.end(after: 0.15) }
            if state == 0 {
                self.playerUp = false
                DispatchQueue.main.async { [weak self] in self?.reportInsets() }
            }
        }
        card.onLayout = { [weak self] size in self?.onPlayerLayout?(size.width, size.height) }
        card.onEscape = { [weak self] in self?.performEscape() ?? false }
        cardTransition.barRect = { [weak self] in
            guard let self else { return .zero }
            return self.player.convert(self.player.bounds, to: nil)
        }
        cardTransition.barPicture = { [weak self] in self?.player.picture() }
        cardTransition.setBarContentHidden = { [weak self] hidden in self?.player.alpha = hidden ? 0 : 1 }
        cardTransition.gateRects = { [weak self] in
            guard let self, self.playerGate else { return [] }
            return self.playerNoDismissRects.map(\.cgRectValue)
        }
        cardTransition.onLog = { [weak self] message in
            if self?.debugHits == true || self?.playerTrace == true { NSLog("NativeChrome player: %@", message) }
        }
        cardTransition.onSnap = { [weak self] name in self?.snap(name) }
        cardTransition.onDragBegan = { [weak self] in
            guard let self, self.playerTrace, let card = self.card else { return }
            self.trace.begin(card: card, source: self.player, label: "drag")
        }
        card.onLog = { [weak self] message in
            if self?.debugHits == true { NSLog("NativeChrome player: %@", message) }
        }
        self.card = card
        return card
    }

    // the screen as shown (render server snapshot, includes Qt's Metal layers) into Documents
    private func snap(_ name: String) {
        guard playerSnap, let window = card?.view.window else { return }
        snapCount += 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = dir.appendingPathComponent("player-\(name)-\(snapCount).png")
        let ok = (try? image.pngData()?.write(to: url)) != nil
        NSLog("NativeChrome player: snap %@ -> %@", url.lastPathComponent, ok ? "ok" : "FAILED")
    }

    private func dismissShouldBegin(_ context: UIViewController.Transition.ZoomOptions.InteractionContext) -> Bool {
        let point = context.location
        let blocked = playerGate && playerNoDismissRects.contains { $0.cgRectValue.contains(point) }
        if debugHits {
            NSLog("NativeChrome player: dismiss at %.0f,%.0f velocity %.0f,%.0f willBegin %d -> %@", point.x, point.y,
                  context.velocity.dx, context.velocity.dy, context.willBegin ? 1 : 0, blocked ? "no (Qt area)" : "yes")
        }
        return !blocked
    }

    @objc public func setNowPlaying(title: String, artist: String, cover: UIImage?, isPlaying: Bool) {
        player.update(title: title, artist: artist, cover: cover, isPlaying: isPlaying)
    }

    // MARK: Test hooks (--nav-sync, --chrome-trace; screenprobe_ios.mm)

    // the bars whose state --chrome-trace records each display frame: the current tab's
    // navigation bar, the tab bar and the player bar
    @objc public var traceViews: [String: UIView] {
        let nav: UINavigationBar = itemBars ? barTabs[currentIndex].bar : currentNav.navigationBar
        return ["nav": nav, "tab": tabController.tabBar, "player": player]
    }

    // like a tap on the back button of the current tab: UIKit pops by itself and the
    // delegate reports it (onBack), as for a touch
    @objc public func testBackTap() {
        backTap()
    }

    private func backTap() {
        if itemBars {
            barTabs[currentIndex].backTap()
        } else if currentNav.viewControllers.count > 1 {
            currentNav.popViewController(animated: true)
        }
    }

    // per tab the titles of the navigation bar's items as UIKit holds them, root first
    @objc public func testTitles() -> [[String]] {
        if itemBars { return barTabs.map { ($0.bar.items ?? []).map { $0.title ?? "" } } }
        return navs.map { $0.viewControllers.map { $0.title ?? "" } }
    }

    // MARK: VoiceOver (docs/architecture.md, VoiceOver)

    // VoiceOver reads the window in this order: the current tab's navigation bar (back
    // button, then the title labels over it), the Qt content, the player bar, the tab bar.
    // Without it the Qt view and the bars' host are two full-screen siblings, and VoiceOver
    // reads one of them completely before the other (Qt's content before the navigation bar
    // or after the tab bar). Set on Qt's root view, the parent of both; views not listed
    // (the warm-up player window, hidden) are not read. The card, when presented, lies in its
    // own modal container above.
    private func updateAccessibilityOrder() {
        guard let rootView, host.superview === rootView else { return }
        var order: [UIView] = itemBars ? [barTabs[currentIndex].bar, barTabs[currentIndex].titlesView]
            : [currentNav.navigationBar, currentNav.topViewController?.view].compactMap { $0 }
        if let qtView { order.append(qtView) }
        order += [player, tabController.tabBar]
        rootView.accessibilityElements = order
    }

    // VoiceOver's escape (two-finger Z): closes the player card, else goes back like the back
    // button. False on a tab's first page (VoiceOver then plays its "nothing to do" sound).
    @objc public func performEscape() -> Bool {
        if let card, card.presentingViewController != nil {
            dismissPlayer(animated: true)
            return true
        }
        guard host.window != nil, currentDepth > 0 else { return false }
        backTap()
        return true
    }

    private static weak var escapeTarget: NativeChromeController?
    private static var escapeHooked = Set<ObjectIdentifier>()

    // VoiceOver sends the escape to the focused element, then up its containers and the
    // responder chain. From Qt's elements that chain is the Qt view, Qt's root view and its
    // view controller (QIOSViewController), none of which handle it; the native bars' chain
    // ends there too. So the root view controller's class gets the method.
    private func hookEscape(_ root: UIViewController) {
        Self.escapeTarget = self
        let cls: AnyClass = type(of: root)
        guard Self.escapeHooked.insert(ObjectIdentifier(cls)).inserted else { return }
        let block: @convention(block) (AnyObject) -> Bool = { _ in
            let handled = NativeChromeController.escapeTarget?.performEscape() ?? false
            if A11yProbe.logging { NSLog("a11y: escape -> %@", handled ? "handled" : "nothing to do") }
            return handled
        }
        let selector = #selector(NSObject.accessibilityPerformEscape)
        let imp = imp_implementationWithBlock(block)
        if !class_addMethod(cls, selector, imp, "B@:"), let method = class_getInstanceMethod(cls, selector) {
            method_setImplementation(method, imp)
        }
    }

    // MARK: Delegates

    public func tabBarController(_ tabBarController: UITabBarController, didSelectTab selectedTab: UITab, previousTab: UITab?) {
        guard let index = tabs.firstIndex(of: selectedTab) else { return }
        if index != 3 { endSearchEditing() }
        updateAccessibilityOrder()
        onTabSelected?(index)
        onDepthChanged?(currentDepth)
    }

    // Runs when the transition starts, so QML can animate along with it.
    public func navigationController(_ nav: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
        guard let i = navs.firstIndex(of: nav) else { return }
        let count = nav.viewControllers.count
        let popped = max(0, counts[i] - count) // pops from QML already lowered counts
        counts[i] = count
        for _ in 0..<popped { onBack?() }
        if nav === currentNav { onDepthChanged?(count - 1) }
    }

    // MARK: Helpers

    private var currentIndex: Int {
        tabController.selectedTab.flatMap { tabs.firstIndex(of: $0) } ?? 0
    }

    private var currentNav: UINavigationController { navs[currentIndex] }

    private var currentDepth: Int {
        itemBars ? barTabs[currentIndex].depth : currentNav.viewControllers.count - 1
    }

    // items mode: the back button popped the bar's top item (the tab's model is already
    // updated); report it like the delegate does in vc mode
    private func barTabPoppedByUser(_ i: Int) {
        onBack?()
        if i == currentIndex { onDepthChanged?(currentDepth) }
    }

    // Top: status bar plus navigation bar. Bottom: tab bar plus player bar plus home
    // indicator, measured from the player bar if the safe area does not include it.
    private func reportInsets() {
        let current: UIViewController? = itemBars ? barTabs[currentIndex] : currentNav.topViewController
        guard host.window != nil, !playerUp, let page = current else { return }
        let safe = page.view.safeAreaInsets
        var bottom = safe.bottom
        if player.window != nil {
            let frame = player.convert(player.bounds, to: host)
            bottom = max(bottom, host.bounds.maxY - frame.minY)
        }
        var top = safe.top
        // the search tab: its field (at the bottom above the tab bar or the keyboard, or in
        // the navigation bar) and the keyboard cover the content too
        let field = search.searchBar
        if currentIndex == 3, field.window != nil, !field.isHidden {
            let frame = field.convert(field.bounds, to: host)
            if frame.midY > host.bounds.midY { bottom = max(bottom, host.bounds.maxY - frame.minY) }
            else { top = max(top, frame.maxY) }
        }
        if keyboardTop < host.bounds.maxY { bottom = max(bottom, host.bounds.maxY - keyboardTop) }
        guard top != lastInsets.top || bottom != lastInsets.bottom else { return }
        lastInsets = (top, bottom)
        onInsetsChanged?(top, bottom)
    }
}

// The view of a page. Transparent; touches go through unless they hit a subview.
final class ClearPageController: UIViewController {
    var onLayout: (() -> Void)?

    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
        navigationItem.largeTitleDisplayMode = .never
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        onLayout?()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        onLayout?()
    }
}

// items mode: one tab's page. Transparent like ClearPageController, with a standalone
// navigation bar under the status bar whose items mirror the QML page stack. `model` is
// the stack as QML knows it; the bar's items follow it. additionalSafeAreaInsets.top holds
// the bar's height, so the safe area (and the insets reported to QML) include the bar as
// with a UINavigationController.
//
// On iOS 27 a standalone bar does not animate pushItem/popItem at all (docs/findings.md),
// so the transition is driven from Qt (`driven`, --nav-anim=driven, the default): Qt
// reports every frame where its top page and the page below it are (setMotion) and this
// class moves the titles and fades the back button to match, as UIKit's own container
// transition does on iOS 27 (measured with --native-nav=vc): the top page's title rides
// on that page, the title below on the page below (the parallax), the back button fades
// with a 4.4 pt slide when it belongs to the top page only. The titles are labels of this
// class over the bar (the items get an empty titleView, their titles stay for the tests);
// the back button is the bar's own, faded through the bar's content views. A push changes
// the bar's items at once (the new back button starts invisible); a pop from Qt, a
// completed back swipe and the back button only lower the model, and the bar keeps the
// popped item while Qt still shows its page, so it can follow it out, also during a back
// swipe that is given up. When Qt's transition ends (not running), the bar takes the model
// (settle). The back button is vetoed in shouldPop and reported as onUserPop; Qt then
// runs the pop.
//
// --nav-anim=uikit: the old behavior. A pop from Qt makes exactly one popItem if the bar
// shows that page on top; if the bar ended up elsewhere (UIKit refused a call during a
// running item animation), setItems(model) without animation corrects it. A tap on the
// back button (shouldPop outside our own calls) lowers the model at once and reports
// onUserPop; a later pop from Qt then finds nothing to pop, so no page is popped twice.
@available(iOS 26.0, *)
final class BarTabViewController: UIViewController, UINavigationBarDelegate {
    let bar = UINavigationBar()
    private(set) var model: [UINavigationItem]
    var onLayout: (() -> Void)?
    var onUserPop: (() -> Void)?
    var onLog: ((String) -> Void)?
    private let driven: Bool
    private var ownCalls = 0 // > 0 while this class calls the bar itself
    // driven: the titles over the bar (one label per item of the bar) and Qt's last report:
    // x of its top page (incl. a popping one) and of the page below it as fractions of the
    // width, its number of routes (incl. popping ones), whether a transition or swipe runs
    private let titles = UIView()
    private var labels: [ObjectIdentifier: UILabel] = [:]
    // VoiceOver: the item whose page it was last told about (screenChanged at the end of a
    // transition)
    private weak var announced: UINavigationItem?
    private var motion = (top: CGFloat(0), below: CGFloat(0), routes: 1, running: false)

    var depth: Int { model.count - 1 }
    // the title labels (driven), for VoiceOver's reading order
    var titlesView: UIView { titles }

    init(rootTitle: String, driven: Bool) {
        self.driven = driven
        model = []
        super.init(nibName: nil, bundle: nil)
        model = [makeItem(rootTitle)]
        announced = model.first
        title = rootTitle
        bar.prefersLargeTitles = false
        bar.delegate = self
        bar.setItems(model, animated: false)
        titles.isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func makeItem(_ title: String) -> UINavigationItem {
        let item = UINavigationItem(title: title)
        item.largeTitleDisplayMode = .never
        if driven { item.titleView = UIView() } // the title is drawn by `titles`
        return item
    }

    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
        view.addSubview(bar)
        view.addSubview(titles)
    }

    func push(title: String, animated: Bool) {
        let item = makeItem(title)
        model.append(item)
        if driven {
            ownCall { bar.pushItem(item, animated: false) }
            render()
            onLog?("push: bar \(bar.items?.count ?? 0) model \(model.count)")
            return
        }
        ownCall { bar.pushItem(item, animated: animated) }
        sync("push")
    }

    // Qt popped its top page. Returns false if there was none.
    func popTop(animated: Bool) -> Bool {
        guard model.count > 1 else { return false }
        let page = model.removeLast()
        if driven {
            render() // the bar keeps the page until Qt's transition ends
            onLog?("pop: bar \(bar.items?.count ?? 0) model \(model.count)")
            return true
        }
        if bar.topItem === page {
            ownCall { _ = bar.popItem(animated: animated) }
        }
        sync("pop")
        return true
    }

    // pop as the back button does (not as an own call, so shouldPop reports it): VoiceOver's
    // escape and the test hook
    func backTap() {
        guard model.count > 1 else { return }
        _ = bar.popItem(animated: view.window != nil && !driven)
    }

    // driven: Qt's top page and the page below moved (see the class comment)
    func setMotion(top: CGFloat, below: CGFloat, routes: Int, running: Bool) {
        motion = (top, below, routes, running)
        render()
    }

    private func ownCall(_ body: () -> Void) {
        ownCalls += 1
        body()
        ownCalls -= 1
    }

    // the bar's items against the model, by identity; corrects the bar if they differ
    private func sync(_ reason: String) {
        let items = bar.items ?? []
        let same = items.count == model.count && !zip(items, model).contains { $0 !== $1 }
        if !same {
            onLog?("\(reason): bar \(items.count) != model \(model.count), setItems")
            ownCall { bar.setItems(model, animated: false) }
        }
        onLog?("\(reason): bar \(bar.items?.count ?? 0) model \(model.count) top \(bar.topItem?.title ?? "-")")
    }

    // MARK: Driven transition

    // Places the titles and the back button for Qt's last report. The bar's items stand for
    // Qt's routes while they have the same count: the top item for the top page, the one
    // below for the page below. Otherwise (Qt pushes before NativeChrome.push in the same
    // call, --nav-loop-no-native-nav) the top title is shown at rest. Runs after every
    // report and every change of the items; only the last state of a main thread turn
    // reaches the screen.
    private func render() {
        guard driven else { return }
        if !motion.running {
            let items = bar.items ?? []
            if items.count != model.count || zip(items, model).contains(where: { $0 !== $1 }) {
                ownCall { bar.setItems(model, animated: false) } // settle
                onLog?("settle: bar \(bar.items?.count ?? 0) top \(bar.topItem?.title ?? "-")")
            }
        }
        let items = bar.items ?? []
        let moving = motion.running && items.count == motion.routes && items.count > 1
        let width = bar.bounds.width
        var shown = Set<ObjectIdentifier>()
        if let top = items.last {
            place(top, offset: moving ? motion.top * width : 0, alpha: 1)
            shown.insert(ObjectIdentifier(top))
        }
        if moving {
            // the title below fades as the top page covers its page (in UIKit the page
            // itself hides it)
            let below = items[items.count - 2]
            place(below, offset: motion.below * width, alpha: min(1, max(0, motion.top)))
            shown.insert(ObjectIdentifier(below))
        }
        let present = Set(items.map(ObjectIdentifier.init))
        for (id, label) in labels where !shown.contains(id) {
            if present.contains(id) { label.isHidden = true } else { label.removeFromSuperview(); labels[id] = nil }
        }
        // the back button belongs to the top page only if the page below is the root: it
        // fades in with the top page's progress p (smoothstep, between UIKit's push, about
        // p squared, and its pop, earlier) and slides 4.4 pt as in UIKit
        var button: CGFloat = 1
        if moving && items.count == 2 {
            let p = min(1, max(0, 1 - motion.top))
            button = p * p * (3 - 2 * p)
        }
        for v in bar.subviews where !NSStringFromClass(type(of: v)).contains("Background") {
            v.alpha = button
            v.transform = button < 1 ? CGAffineTransform(translationX: -4.4 * (1 - button), y: 0) : .identity
        }
        // VoiceOver: a new page at rest (push, pop, swipe), as UINavigationController does
        // after its transition: the cursor goes to the title (only the shown tab)
        if !motion.running, let top = items.last, top !== announced, view.window != nil {
            announced = top
            A11yProbe.post("screenChanged", argument: labels[ObjectIdentifier(top)])
        }
    }

    // one title: centered in the bar's top 44 pt like UIKit's, moved by `offset`
    private func place(_ item: UINavigationItem, offset: CGFloat, alpha: CGFloat) {
        let id = ObjectIdentifier(item)
        let label = labels[id] ?? {
            let label = UILabel()
            label.font = .systemFont(ofSize: 17, weight: .semibold)
            label.textColor = .label
            label.textAlignment = .center
            label.lineBreakMode = .byTruncatingTail
            // VoiceOver: a header as UIKit's own title; set explicitly, UIKit's defaults for a
            // label exist only while an assistive technology runs (A11yProbe.uikitDefaults)
            label.isAccessibilityElement = true
            label.accessibilityTraits = .header
            label.accessibilityLabel = item.title
            label.text = item.title
            titles.addSubview(label)
            labels[id] = label
            return label
        }()
        let width = titles.bounds.width
        let fit = label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: 44))
        let w = min(fit.width, max(0, width - 2 * 72))
        label.bounds = CGRect(x: 0, y: 0, width: w, height: fit.height)
        label.center = CGPoint(x: width / 2, y: min(44, titles.bounds.height) / 2)
        label.transform = CGAffineTransform(translationX: offset, y: 0)
        label.alpha = alpha
        label.isHidden = false
    }

    // MARK: UINavigationBarDelegate

    func navigationBar(_ navigationBar: UINavigationBar, shouldPop item: UINavigationItem) -> Bool {
        guard ownCalls == 0 else { return true }
        // the back button: report it once, unless Qt has popped that page already
        if model.count > 1, model.last === item {
            model.removeLast()
            onLog?("back button: model \(model.count)")
            onUserPop?()
        }
        // driven: the item stays until Qt's pop transition has ended (render, settle)
        return !driven
    }

    func navigationBar(_ navigationBar: UINavigationBar, didPop item: UINavigationItem) {
        guard ownCalls == 0 else { return }
        DispatchQueue.main.async { [weak self] in self?.sync("after back") }
    }

    func position(for bar: UIBarPositioning) -> UIBarPosition { .topAttached }

    // MARK: Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = view.bounds.width
        let systemTop = view.safeAreaInsets.top - additionalSafeAreaInsets.top
        let height = bar.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        bar.frame = CGRect(x: 0, y: systemTop, width: width, height: height)
        if titles.frame != bar.frame {
            titles.frame = bar.frame
            render()
        }
        if additionalSafeAreaInsets.top != height {
            additionalSafeAreaInsets.top = height
        }
        onLayout?()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        onLayout?()
    }
}

// The full player card. Its view holds the Qt window's view (a QUIMetalView) at full size;
// the frame comes from Qt (NativeChrome sets the window geometry from onLayout), autoresizing
// only keeps it in step in between. Appearance callbacks give the state: opening (will
// appear), open (did appear), closing (will disappear: a dismissal started, also an
// interactive one), closed (did disappear). A dismissal given up goes back through
// will/did appear.
@available(iOS 26.0, *)
final class PlayerCardViewController: UIViewController {
    var onState: ((Int) -> Void)?
    var onLayout: ((CGSize) -> Void)?
    var onLog: ((String) -> Void)?
    var onEscape: (() -> Bool)?
    // --player-zoom=bar-fixed: keep the content at its size while the zoom morphs (see
    // MorphFollower)
    var keepContentSize = false {
        didSet { if !keepContentSize { follower.stop() } }
    }
    private var lastSize = CGSize.zero
    // between the card's view and the Qt view: the one the counter-scale goes on (Qt does
    // not support a transform on its own view; a scaled parent is fine). Anchored at its
    // top center, so the content stays centered and starts at the morph's top edge.
    let holder = UIView()
    // --player-zoom=custom (CardTransition): the card's shape, set every frame by the
    // transition. Holds the glass, a picture of the player bar's content and the holder; the
    // card's own view stays at the screen's size (its size is the Qt window's).
    let shell = UIView()
    let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    let barImage = UIImageView()
    // custom: the holder does not move as a view (its frame stays the card's bounds, so the
    // Qt view keeps the safe area 59/34). Its layer's sublayerTransform moves the content and
    // this mask, with the shell's rect and corners, cuts it.
    let holderMask = UIView()
    private(set) var custom = false
    private lazy var follower: MorphFollower = {
        let f = MorphFollower(card: self, holder: holder)
        f.onLog = { [weak self] message in self?.onLog?(message) }
        f.probeLog = ProcessInfo.processInfo.arguments.contains("--player-probe")
        return f
    }()

    override func loadView() {
        view = UIView()
        // until Qt's first frame is up: about the tint of the Qt content
        view.backgroundColor = UIColor(red: 0.11, green: 0.10, blue: 0.09, alpha: 1)
        view.clipsToBounds = true
        overrideUserInterfaceStyle = .dark
        holder.backgroundColor = .clear
        holder.layer.anchorPoint = CGPoint(x: 0.5, y: 0)
        view.addSubview(holder)
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    // VoiceOver's escape from the Qt content reaches this controller (Qt view, holder, card
    // view, controller): close the card
    override func accessibilityPerformEscape() -> Bool {
        let handled = onEscape?() ?? false
        if A11yProbe.logging { NSLog("a11y: escape in the player -> %@", handled ? "handled" : "nothing to do") }
        return handled
    }

    // VoiceOver reads only the card while it is up: its container (a sibling of Qt's root
    // view with the main window and the bars) is modal; the tab bar stays visible behind the
    // dimming
    private func makeModal() {
        view.accessibilityViewIsModal = true
        view.superview?.accessibilityViewIsModal = true
    }

    // custom: the holder goes into the shell, the card's view gets transparent
    func setCustom(_ on: Bool) {
        loadViewIfNeeded()
        guard on != custom else { return }
        custom = on
        if on {
            view.backgroundColor = .clear
            view.clipsToBounds = false
            shell.clipsToBounds = true
            shell.layer.cornerCurve = .continuous
            glass.frame = shell.bounds
            glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            shell.addSubview(glass)
            shell.addSubview(barImage)
            shell.frame = view.bounds
            view.addSubview(shell)
            holderMask.backgroundColor = .black
            holderMask.layer.cornerCurve = .continuous
            holder.mask = holderMask
            view.addSubview(holder)
        } else {
            view.backgroundColor = UIColor(red: 0.11, green: 0.10, blue: 0.09, alpha: 1)
            view.clipsToBounds = true
            holder.alpha = 1
            holder.mask = nil
            holder.layer.sublayerTransform = CATransform3DIdentity
            view.addSubview(holder)
            shell.removeFromSuperview()
        }
        layoutHolder()
    }

    func embed(_ content: UIView) {
        loadViewIfNeeded()
        layoutHolder()
        guard content.superview !== holder else { return }
        content.removeFromSuperview()
        content.frame = holder.bounds
        content.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        holder.addSubview(content)
    }

    // bounds and position, not frame: the frame of a transformed view is undefined
    func layoutHolder() {
        holder.bounds = CGRect(origin: .zero, size: view.bounds.size)
        holder.layer.position = CGPoint(x: view.bounds.midX, y: 0)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutHolder()
        let size = view.bounds.size
        guard size != lastSize else { return }
        lastSize = size
        onLog?("layout \(Int(size.width))x\(Int(size.height)) safe \(Int(view.safeAreaInsets.top))/\(Int(view.safeAreaInsets.bottom))")
        onLayout?(size)
    }

    // the scale the follower has set on the holder (1 outside transitions)
    var contentScale: CGFloat { holder.layer.transform.m11 }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        makeModal()
        if keepContentSize { follower.start() }
        onState?(1)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        makeModal()
        follower.stop()
        onState?(2)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if keepContentSize { follower.start() }
        onState?(3)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        follower.stop()
        onState?(0)
    }
}

// The layer (a private portal layer of the zoom's glass morph) that draws `source` during a
// zoom, or nil. iOS 26+ shows the zoomed view through such a portal (an
// InProcessAnimatablePortalLayer) inside a scaled MagicMorphTransformLayer, all within a
// _UIMorphAnimationContainerView at the window's top; the view itself stays where it is,
// untransformed. Only portals inside that container count: UIKit keeps other portals of the
// same view elsewhere (e.g. for the presenter), which are not scaled with the morph.
func zoomPortal(showing source: CALayer, in window: CALayer) -> CALayer? {
    func delegateName(_ layer: CALayer) -> String {
        layer.delegate.map { String(describing: type(of: $0)) } ?? ""
    }
    func search(_ layer: CALayer, inMorph: Bool) -> CALayer? {
        let inside = inMorph || delegateName(layer) == "_UIMorphAnimationContainerView"
        if inside, String(describing: type(of: layer)).contains("AnimatablePortalLayer"),
           (layer.value(forKey: "sourceLayer") as? CALayer) === source {
            return layer
        }
        for sub in layer.sublayers ?? [] {
            if let hit = search(sub, inMorph: inside) { return hit }
        }
        return nil
    }
    return search(window, inMorph: false)
}

// --player-zoom=bar-fixed: the zoom out of the glass player bar draws the card through a
// portal that it scales with the morphing glass body (down to about 0.74 of 430 pt). The
// follower puts the inverse scale on the card's holder view, so the portal shows the Qt
// content at its real size, cut only by the glass body. UIKit animates the morph in process:
// the layers' model values already hold the end state, only their presentation moves, and
// there are no Core Animation animations to copy. Measured per UIUpdateLink phase
// (--player-probe), UIKit writes each frame's morph values during the update's
// CATransaction commit: before it the presentation still holds the previous frame's values,
// right after it this frame's. So the follower reads the portal's scale in the phase after
// the commit and sends the holder's inverse scale at once in its own transaction (commit +
// flush), which the docs of UIUpdateActionPhase.afterCATransactionCommit name as the way
// to get a change on screen with the current update; a correction before the commit would
// always be one frame late.
@available(iOS 26.0, *)
final class MorphFollower: NSObject {
    var onLog: ((String) -> Void)?
    private weak var card: UIViewController?
    private weak var holder: UIView?
    private var link: UIUpdateLink?
    private weak var portal: CALayer?
    private var updates = 0
    private var minScale: CGFloat = 1

    init(card: UIViewController, holder: UIView) {
        self.card = card
        self.holder = holder
    }

    func start() {
        maxError = 0
        probeCount = 0
        probes = []
        updates = 0
        minScale = 1
        portal = nil
        if link == nil, let view = card?.viewIfLoaded {
            let link = UIUpdateLink(view: view)
            link.addAction(to: .afterUpdateScheduled) { [weak self] _, info in self?.probe("sched", info) }
            link.addAction(to: .afterCADisplayLinkDispatch) { [weak self] _, info in self?.probe("afterDL", info) }
            link.addAction(to: .beforeCATransactionCommit) { [weak self] _, info in self?.probe("beforeCommit", info) }
            link.addAction(to: .afterCATransactionCommit) { [weak self] _, info in
                self?.probe("afterCommit", info)
                self?.correct()
            }
            link.addAction(to: .afterUpdateComplete) { [weak self] _, info in
                self?.probe("complete", info)
                self?.check()
            }
            link.requiresContinuousUpdates = true
            link.isEnabled = true
            self.link = link
        }
    }

    func stop() {
        guard link != nil else { return }
        link?.isEnabled = false
        link = nil
        portal = nil
        apply(1)
        onLog?(String(format: "follower: %d corrections, scale min %.3f, content width error max %.2f pt", updates, minScale, maxError * 430))
    }

    // the portal's current on-screen scale (presentation), or nil without a morph
    private func scale() -> CGFloat? {
        guard let view = card?.viewIfLoaded, let window = view.window else { return nil }
        if portal?.superlayer == nil { portal = zoomPortal(showing: view.layer, in: window.layer) }
        guard let model = portal else { return nil }
        let p = model.presentation() ?? model
        let top = window.layer.presentation() ?? window.layer
        guard p.bounds.width > 0 else { return nil }
        let s = p.convert(p.bounds, to: top).width / p.bounds.width
        return s > 0.05 ? s : nil
    }

    var probeLog = false
    private var probes: [String] = []
    private var probeCount = 0
    private func probe(_ phase: String, _ info: UIUpdateInfo) {
        guard probeLog, probeCount < 60, let s = scale() else { return }
        probes.append(String(format: "%@=%.4f", phase, s))
        if phase == "complete" {
            probeCount += 1
            onLog?(String(format: "follower probe %d now=%.1f target=%.1f ", probeCount, CACurrentMediaTime() * 1000,
                          info.estimatedPresentationTime * 1000) + probes.joined(separator: " "))
            probes = []
        }
    }

    // end of the update: the scale UIKit committed times the counter-scale sent with it, i.e.
    // the content's width on screen over 430 pt for this frame
    private var maxError: CGFloat = 0
    private func check() {
        guard updates > 0, let s = scale(), let holder else { return }
        maxError = max(maxError, abs(s * holder.layer.transform.m11 - 1))
    }

    private func correct() {
        guard let s = scale() else { return }
        updates += 1
        minScale = min(minScale, s)
        apply(1 / s)
    }

    // an explicit transaction, committed and flushed at once: after the update's own commit
    // it goes to the render server right away instead of waiting for the next update
    private func apply(_ k: CGFloat) {
        guard let holder else { return }
        let t = abs(k - 1) < 0.0005 ? CATransform3DIdentity : CATransform3DMakeScale(k, k, 1)
        guard !CATransform3DEqualToTransform(holder.layer.transform, t) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        holder.layer.transform = t
        CATransaction.commit()
        CATransaction.flush()
    }
}

// --player-trace: every display frame during a transition, the card view's rect on screen
// (presentation layers, so what the user sees: the view's frame with all transforms, and
// the clip of every mask or masksToBounds layer above it, up to the window). One line per
// frame: t (ms since begin), view rect, visible rect (view rect cut by the clips), the
// innermost clip's corner radius, the source view's alpha.
@available(iOS 26.0, *)
final class CardTrace: NSObject {
    var onLog: ((String) -> Void)?
    private var link: CADisplayLink?
    private weak var card: UIViewController?
    private weak var source: UIView?
    private var start: CFTimeInterval = 0
    private var label = ""
    private var stopAt: CFTimeInterval = .infinity
    private var dumped = false
    var dumpTree = false

    // once per transition: the window's layer tree (presentation), to find what moves
    private func dump(_ layer: CALayer, _ top: CALayer, depth: Int) {
        guard depth < 16 else { return }
        let p = layer.presentation() ?? layer
        let r = p.convert(p.bounds, to: top)
        let name = layer.delegate.map { String(describing: type(of: $0)) } ?? String(describing: type(of: layer))
        onLog?(String(format: "%@ dump %@%@ %@ rect=%.1f,%.1f %.1fx%.1f opacity=%.2f hidden=%d mask=%@ clip=%d radius=%.1f transform=%@ anims=%@",
                      label, String(repeating: "  ", count: depth), name, String(describing: type(of: layer)),
                      r.minX, r.minY, r.width, r.height, p.opacity, p.isHidden ? 1 : 0,
                      p.mask.map { m in String(format: "%.1f,%.1f %.1fx%.1f r%.1f", m.frame.minX, m.frame.minY, m.frame.width, m.frame.height, m.cornerRadius) } ?? "-",
                      p.masksToBounds ? 1 : 0, p.cornerRadius,
                      CATransform3DIsIdentity(p.transform) ? "id" : String(format: "s%.3f,%.3f t%.1f,%.1f", p.transform.m11, p.transform.m22, p.transform.m41, p.transform.m42),
                      (layer.animationKeys() ?? []).joined(separator: ",")) + String(format: " bounds=%.1fx%.1f", p.bounds.width, p.bounds.height)
                      + portalInfo(layer))
        for sub in layer.sublayers ?? [] { dump(sub, top, depth: depth + 1) }
    }

    // CAPortalLayer (private): which layer it shows
    private func portalInfo(_ layer: CALayer) -> String {
        guard String(describing: type(of: layer)).contains("Portal") else { return "" }
        let src = layer.value(forKey: "sourceLayer") as? CALayer
        let srcName = src.map { name($0).isEmpty ? String(describing: type(of: $0)) : name($0) } ?? "nil"
        return " portal->\(srcName)"
    }

    // all layers (depth-first) whose own class name contains `part`
    private func all(_ layer: CALayer, _ part: String, into out: inout [CALayer]) {
        if String(describing: type(of: layer)).contains(part) { out.append(layer) }
        for sub in layer.sublayers ?? [] { all(sub, part, into: &out) }
    }

    private func describe(_ layer: CALayer, _ top: CALayer) -> String {
        let p = layer.presentation() ?? layer
        let r = p.convert(p.bounds, to: top)
        return String(format: "%.1f,%.1f %.1fx%.1f b%.0fx%.0f s%.3f o%.2f", r.minX, r.minY, r.width, r.height,
                      p.bounds.width, p.bounds.height, p.transform.m11, p.opacity)
    }

    func begin(card: UIViewController, source: UIView?, label: String) {
        self.card = card
        self.source = source
        self.label = label
        start = CACurrentMediaTime()
        stopAt = start + 3 // safety
        dumped = false
        if link == nil {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        onLog?("\(label) begin")
    }

    func end(after delay: CFTimeInterval) {
        stopAt = min(stopAt, CACurrentMediaTime() + delay)
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        if now > stopAt {
            link.invalidate()
            self.link = nil
            onLog?("\(label) end")
            return
        }
        guard let view = card?.viewIfLoaded, let window = view.window else { return }
        let top = window.layer.presentation() ?? window.layer
        if dumpTree, !dumped, now - start > 0.12 {
            dumped = true
            dump(window.layer, top, depth: 0)
        }
        // what the user sees as the card: the zoom's glass morph body if there is one
        // (iOS 26+ morphs out of a glass source in a _UIMorphAnimationContainerView, the
        // card's own view stays untransformed and is shown through it), else the card view
        let morph = find(window.layer, "MagicMorphView")
        let custom = (card as? PlayerCardViewController).flatMap { $0.custom ? $0.shell.layer : nil }
        let cardLayer = morph ?? custom ?? view.layer
        let p = cardLayer.presentation() ?? cardLayer
        let rect = p.convert(p.bounds, to: top)
        // the presenter's content (UIKit scales it during a zoom)
        var back = CGRect.null
        if let container = find(window.layer, "UILayoutContainerView"),
           let content = container.sublayers?.first(where: { name($0) == "UITransitionView" }) {
            let c = content.presentation() ?? content
            back = c.convert(c.bounds, to: top)
        }
        let alpha = source.map { ($0.layer.presentation() ?? $0.layer).opacity } ?? -1
        onLog?(String(format: "%@ t=%.1f card=%.1f,%.1f %.1fx%.1f radius=%.1f morph=%d back=%.1f,%.1f %.1fx%.1f srcAlpha=%.2f",
                      label, (now - start) * 1000, rect.minX, rect.minY, rect.width, rect.height, p.cornerRadius,
                      morph != nil ? 1 : 0, back.minX, back.minY, back.width, back.height, alpha))
        // the parts: morph transform layers (what is drawn scaled), the card view, the Qt view
        var parts: [CALayer] = []
        if let morph { all(morph, "MagicMorphTransformLayer", into: &parts) }
        let cardVC = card as? PlayerCardViewController
        let qt = cardVC?.holder.subviews.first ?? view.subviews.first
        // the portal's scale (presentation) and the holder's counter-scale; sampled at this
        // display link's time, which is not the moment of the follower's correction
        var content = "-"
        if let portal = zoomPortal(showing: view.layer, in: window.layer) {
            let pp = portal.presentation() ?? portal
            let sp = pp.convert(pp.bounds, to: top).width / max(1, pp.bounds.width)
            content = String(format: "scale=%.3f counter=%.3f", sp, cardVC?.contentScale ?? 1)
        }
        if let c = cardVC, c.custom {
            // glass shell, mask (its frame is in the content's space, moved by the holder's
            // sublayerTransform like the content) and content top, all in the window
            let sh = c.shell.layer.presentation() ?? c.shell.layer
            let g = sh.convert(sh.bounds, to: top)
            let hl = c.holder.layer.presentation() ?? c.holder.layer
            let st = hl.sublayerTransform
            let mk = c.holderMask.layer.presentation() ?? c.holderMask.layer
            let m = hl.convert(mk.frame.offsetBy(dx: st.m41, dy: st.m42), to: top)
            let contentTop = hl.convert(CGPoint(x: 0, y: st.m42), to: top).y
            onLog?(String(format: "%@ custom t=%.1f glass=%.2f,%.2f %.2fx%.2f r%.2f mask=%.2f,%.2f %.2fx%.2f r%.2f contentTop=%.2f",
                          label, (now - start) * 1000, g.minX, g.minY, g.width, g.height, sh.cornerRadius,
                          m.minX, m.minY, m.width, m.height, mk.cornerRadius, contentTop))
        }
        onLog?("\(label) parts t=\(String(format: "%.1f", (now - start) * 1000)) content=\(content) morphT=[\(parts.map { describe($0, top) }.joined(separator: " | "))] cardView=\(describe(view.layer, top)) qtView=\(qt.map { describe($0.layer, top) } ?? "-")")
    }

    private func name(_ layer: CALayer) -> String {
        layer.delegate.map { String(describing: type(of: $0)) } ?? ""
    }

    // depth-first: the first layer whose view's class has this name
    private func find(_ layer: CALayer, _ className: String) -> CALayer? {
        if name(layer) == className { return layer }
        for sub in layer.sublayers ?? [] {
            if let hit = find(sub, className) { return hit }
        }
        return nil
    }
}

// Holds the tab bar controller's view. A touch stays with UIKit only if it lands in one
// of the bars (or a control); everything else falls through to the Qt view below.
final class PassthroughHostView: UIView {
    var touchViews: () -> [UIView] = { [] }
    var passthroughRoots: [UIView] = []
    var onLayout: (() -> Void)?
    var debugHits = false

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event) else { return nil }
        let bars = touchViews()
        var view: UIView? = hit
        var keep = false
        while let v = view, v !== self {
            if v is UIControl || bars.contains(where: { $0 === v }) {
                keep = true
                break
            }
            view = v.superview
        }
        if debugHits {
            NSLog("NativeChrome hit %@ -> %@", String(describing: type(of: hit)), keep ? "UIKit" : "Qt")
        }
        return keep ? hit : nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

// Content of the player bar: cover, title and artist, play/pause and next. No background
// of its own; the accessory container draws the system glass behind it. Inline (next to a
// collapsed tab bar) it drops the artist and the next button.
@available(iOS 26.0, *)
final class PlayerBarView: UIView, UIGestureRecognizerDelegate {
    var onTap: (() -> Void)?
    var onPlayPause: (() -> Void)?
    var onNext: (() -> Void)?
    var onLayout: (() -> Void)?

    private let coverView = UIImageView()
    private let titleLabel = UILabel()
    private let artistLabel = UILabel()
    private let playButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    // VoiceOver: the song as one button that opens the full player (cover and texts), then
    // play/pause and next (their symbols alone give no fitting labels)
    private(set) lazy var songElement: SongElement = {
        let e = SongElement(accessibilityContainer: self)
        e.accessibilityTraits = .button
        e.accessibilityHint = "Opens the player"
        e.onActivate = { [weak self] in self?.onTap?() }
        return e
    }()
    private var textStack: UIView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        coverView.contentMode = .scaleAspectFill
        coverView.layer.cornerRadius = 8
        coverView.layer.cornerCurve = .continuous
        coverView.clipsToBounds = true
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .label
        artistLabel.font = .systemFont(ofSize: 14)
        artistLabel.textColor = .secondaryLabel

        let symbols = UIImage.SymbolConfiguration(pointSize: 20, weight: .bold)
        for button in [playButton, nextButton] {
            button.tintColor = .label
            button.setPreferredSymbolConfiguration(symbols, forImageIn: .normal)
        }
        playButton.setImage(UIImage(systemName: "play.fill"), for: .normal)
        nextButton.setImage(UIImage(systemName: "forward.fill"), for: .normal)
        playButton.addAction(UIAction { [weak self] _ in self?.onPlayPause?() }, for: .primaryActionTriggered)
        nextButton.addAction(UIAction { [weak self] _ in self?.onNext?() }, for: .primaryActionTriggered)

        let text = UIStackView(arrangedSubviews: [titleLabel, artistLabel])
        textStack = text
        for button in [playButton, nextButton] {
            button.isAccessibilityElement = true // explicit, see BarTabViewController.place
            button.accessibilityTraits = .button
        }
        nextButton.accessibilityLabel = "Next"
        playButton.accessibilityLabel = "Play"
        text.axis = .vertical
        text.spacing = 0
        let row = UIStackView(arrangedSubviews: [coverView, text, playButton, nextButton])
        row.alignment = .center
        row.spacing = 12
        row.setCustomSpacing(4, after: playButton)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            coverView.widthAnchor.constraint(equalToConstant: 34),
            coverView.heightAnchor.constraint(equalToConstant: 34),
            playButton.widthAnchor.constraint(equalToConstant: 40),
            nextButton.widthAnchor.constraint(equalToConstant: 40),
        ])
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.delegate = self
        addGestureRecognizer(tap)
        registerForTraitChanges([UITraitTabAccessoryEnvironment.self]) { (self: Self, _) in
            self.applyEnvironment()
        }
        applyEnvironment()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // the bar's content as an image, also while it is hidden (alpha 0)
    func picture() -> UIImage? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let was = alpha
        alpha = 1
        defer { alpha = was }
        layoutIfNeeded()
        return UIGraphicsImageRenderer(bounds: bounds).image { context in layer.render(in: context.cgContext) }
    }

    func update(title: String, artist: String, cover: UIImage?, isPlaying: Bool) {
        titleLabel.text = title
        artistLabel.text = artist
        coverView.image = cover
        playButton.setImage(UIImage(systemName: isPlaying ? "pause.fill" : "play.fill"), for: .normal)
        playButton.accessibilityLabel = isPlaying ? "Pause" : "Play"
        songElement.accessibilityLabel = artist.isEmpty ? title : "\(title), \(artist)"
    }

    override var accessibilityElements: [Any]? {
        get {
            if let textStack {
                songElement.accessibilityFrameInContainerSpace = convert(coverView.bounds, from: coverView)
                    .union(convert(textStack.bounds, from: textStack))
            }
            return [songElement, playButton] + (nextButton.isHidden ? [] : [nextButton])
        }
        set {}
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }

    // a tap on a button is the button's, not a tap on the whole bar
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var view = touch.view
        while let v = view, v !== self {
            if v is UIControl { return false }
            view = v.superview
        }
        return true
    }

    private func applyEnvironment() {
        let inline = traitCollection.tabAccessoryEnvironment == .inline
        artistLabel.isHidden = inline
        nextButton.isHidden = inline
    }

    @objc private func tapped() { onTap?() }
}

// The player bar's song for VoiceOver: a double tap opens the full player
final class SongElement: UIAccessibilityElement {
    var onActivate: (() -> Void)?

    override func accessibilityActivate() -> Bool {
        onActivate?()
        return onActivate != nil
    }
}

// A damped spring from `from` to `to`, closed form (no integration error), time in seconds.
// response: period of the undamped oscillation; damping: ratio (1 = critical), as in SwiftUI.
struct CardSpring {
    let from: CGFloat
    let to: CGFloat
    let velocity: CGFloat // at start, units per second
    let response: CGFloat
    let damping: CGFloat
    let start: CFTimeInterval

    func at(_ time: CFTimeInterval) -> (value: CGFloat, velocity: CGFloat) {
        let t = CGFloat(max(0, time - start))
        let w = 2 * .pi / response
        let z = damping
        let x0 = from - to
        if z < 1 {
            let wd = w * (1 - z * z).squareRoot()
            let b = (velocity + z * w * x0) / wd
            let e = exp(-z * w * t)
            let c = cos(wd * t), s = sin(wd * t)
            let x = e * (x0 * c + b * s)
            let v = e * (-z * w * (x0 * c + b * s) + wd * (b * c - x0 * s))
            return (to + x, v)
        }
        let b = velocity + w * x0
        let e = exp(-w * t)
        return (to + e * (x0 + b * t), e * (b - w * (x0 + b * t)))
    }
}

// --player-zoom=custom: the full player's own transition (.custom presentation). The card is
// a glass shape (UIGlassEffect) that grows out of the player bar's rect to the screen, as in
// Apple Music (docs/findings.md: recording): left, right and top edge run linearly with one
// progress p (0 = the bar, 1 = the screen), so the width only grows; the bottom edge runs
// ahead (it reaches the screen's bottom edge plus the corner radius at p 0.3), so no bottom
// edge shows; the corners go from the bar's capsule to the display's radius. The Qt content
// keeps its size (430×932), anchored at the shape's top center, cut by it, and fades in over
// the glass (p 0.15 to 0.6) while a picture of the bar's content fades out at the top. Behind
// it a black dimming view goes to 0.43 (the recording's 57 % brightness); nothing is scaled.
// p follows a closed-form spring evaluated at each display frame's target time: open
// critically damped, response 0.345 s; close response 0.35 s, damping 0.87 (both from the
// recording). Closing by dragging: a pan on the card (gated by the Qt areas like the zoom's
// dismissal) starts UIKit's interactive dismissal, the card follows the finger in full width
// and the dimming fades; on release, velocity and position decide: close (the card runs from
// where it is into the bar) or back (spring to the top). The pan cancels Qt's touch when it
// begins (cancelsTouchesInView).
// A .custom presentation keeps the appearance callbacks (PlayerCardViewController's states),
// the status bar (modalPresentationCapturesStatusBarAppearance) and the presenter's views; an
// overlay without a presentation would need all of that again.
@available(iOS 26.0, *)
final class CardTransition: NSObject, UIViewControllerTransitioningDelegate, UIViewControllerAnimatedTransitioning,
    UIViewControllerInteractiveTransitioning, UIGestureRecognizerDelegate {
    var barRect: () -> CGRect = { .zero } // the player bar, window coordinates
    var barPicture: () -> UIImage? = { nil }
    var setBarContentHidden: (Bool) -> Void = { _ in }
    var gateRects: () -> [CGRect] = { [] } // no drag dismissal from these (card coordinates)
    var onLog: ((String) -> Void)?
    var onDragBegan: (() -> Void)?
    // --player-snap: called once per transition when the card is half way (open, close) or
    // dragged 250 pt, to grab the screen
    var onSnap: ((String) -> Void)?
    private var snapped = Set<String>()
    private var dragging = false
    private var testLink: CADisplayLink?
    private var testStart: CFTimeInterval = 0
    private var testDistance: CGFloat = 0
    private var testVelocity: CGFloat = 0
    var pendingDismiss = false
    private(set) var running = false

    // springs (docs/findings.md)
    static let openResponse: CGFloat = 0.345
    static let openDamping: CGFloat = 1
    static let closeResponse: CGFloat = 0.35
    static let closeDamping: CGFloat = 0.87
    static let dimming: CGFloat = 0.43
    static let bottomLead: CGFloat = 0.3 // p at which the bottom edge is at the screen's edge plus radius

    private weak var card: PlayerCardViewController?
    private let dim = UIView()
    private var context: UIViewControllerContextTransitioning?
    private var presenting = false
    private var interactive = false
    private var link: CADisplayLink?
    private var p: CGFloat = 0
    private var offset: CGFloat = 0 // the drag, pt down
    private var dragClose: CGFloat? // a drag that closes: offset = this * p
    private var pSpring: CardSpring?
    private var offsetSpring: CardSpring?
    private var settled: (() -> Void)?
    private var pendingRelease: CGFloat? // a drag released before UIKit started the transition
    private var displayRadius: CGFloat = 55
    private var bar = CGRect.zero // card coordinates, taken at each transition's start
    private lazy var pan: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.delegate = self
        pan.cancelsTouchesInView = true // Qt gets a touch cancel when the drag begins
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        return pan
    }()

    func attach(_ card: PlayerCardViewController) {
        self.card = card
        if pan.view !== card.view {
            pan.view?.removeGestureRecognizer(pan)
            card.view.addGestureRecognizer(pan)
        }
        dim.backgroundColor = .black
        dim.isUserInteractionEnabled = false
    }

    // MARK: UIViewControllerTransitioningDelegate

    func animationController(forPresented presented: UIViewController, presenting: UIViewController,
                             source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        self.presenting = true
        return self
    }

    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        presenting = false
        return self
    }

    func interactionControllerForDismissal(using animator: UIViewControllerAnimatedTransitioning) -> UIViewControllerInteractiveTransitioning? {
        interactive ? self : nil
    }

    // MARK: UIViewControllerAnimatedTransitioning

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval { 0.5 }

    func animateTransition(using transitionContext: UIViewControllerContextTransitioning) {
        context = transitionContext
        running = true
        if presenting {
            guard let card, let view = transitionContext.view(forKey: .to) else {
                transitionContext.completeTransition(false)
                running = false
                return
            }
            let container = transitionContext.containerView
            dim.frame = container.bounds
            dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            dim.alpha = 0
            container.addSubview(dim)
            view.frame = transitionContext.finalFrame(for: card)
            container.addSubview(view)
            container.accessibilityViewIsModal = true // VoiceOver: only the card (makeModal)
            measureDisplayRadius(in: container)
            begin(card)
            p = 0
            offset = 0
            dragClose = nil
            layout()
            onLog?(String(format: "custom: open, bar %@, display radius %.1f", NSCoder.string(for: bar), displayRadius))
            run(p: CardSpring(from: 0, to: 1, velocity: 0, response: Self.openResponse, damping: Self.openDamping,
                              start: CACurrentMediaTime())) { [weak self] in
                guard let self else { return }
                self.card?.glass.isHidden = true // behind opaque Qt content now
                self.finish(true)
                if self.pendingDismiss {
                    self.pendingDismiss = false
                    DispatchQueue.main.async { [weak self] in self?.card?.dismiss(animated: true) }
                }
            }
        } else {
            guard let card else { transitionContext.completeTransition(false); running = false; return }
            begin(card)
            onLog?("custom: close")
            close(velocity: 0)
        }
    }

    // MARK: UIViewControllerInteractiveTransitioning (the drag)

    func startInteractiveTransition(_ transitionContext: UIViewControllerContextTransitioning) {
        context = transitionContext
        running = true
        guard let card else { transitionContext.completeTransition(false); running = false; return }
        begin(card)
        layout()
        if let v = pendingRelease {
            pendingRelease = nil
            release(velocity: v)
        }
    }

    var wantsInteractiveStart: Bool { true }

    // MARK: Pan

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan, let card, context == nil, !running,
              card.presentingViewController != nil, !card.isBeingPresented, !card.isBeingDismissed else { return false }
        let v = pan.velocity(in: card.view)
        guard v.y > 0, v.y > abs(v.x) else { return false }
        let point = pan.location(in: card.view)
        let blocked = gateRects().contains { $0.contains(point) }
        onLog?(String(format: "custom: drag at %.0f,%.0f velocity %.0f,%.0f -> %@", point.x, point.y, v.x, v.y,
                      blocked ? "no (Qt area)" : "yes"))
        return !blocked
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        guard let card else { return }
        switch pan.state {
        case .began:
            beginDrag(card)
        case .changed:
            offset = max(0, pan.translation(in: card.view).y)
            if context != nil {
                layout()
                context?.updateInteractiveTransition(min(1, offset / max(1, card.view.bounds.height)))
            }
        case .ended, .cancelled, .failed:
            offset = max(0, pan.translation(in: card.view).y)
            let v = pan.state == .ended ? pan.velocity(in: card.view).y : 0
            if context != nil { release(velocity: v) } else { pendingRelease = v }
        default:
            break
        }
    }

    private func beginDrag(_ card: PlayerCardViewController) {
        interactive = true
        dragging = true
        pendingRelease = nil
        offset = 0
        onDragBegan?()
        card.dismiss(animated: true) // UIKit then calls startInteractiveTransition
        interactive = false
    }

    // --player-drag-test: the pan's path without a finger: the card is dragged down to
    // `distance` in 0.4 s (linear), then released with `velocity`
    func testDrag(distance: CGFloat, velocity: CGFloat) {
        guard let card, context == nil, !running, card.presentingViewController != nil,
              !card.isBeingPresented, !card.isBeingDismissed else { return }
        onLog?(String(format: "custom: test drag to %.0f, release at %.0f pt/s", distance, velocity))
        testDistance = distance
        testVelocity = velocity
        testStart = CACurrentMediaTime()
        beginDrag(card)
        let link = CADisplayLink(target: self, selector: #selector(testTick(_:)))
        link.add(to: .main, forMode: .common)
        testLink = link
    }

    @objc private func testTick(_ link: CADisplayLink) {
        let f = min(1, CGFloat(link.targetTimestamp - testStart) / 0.4)
        offset = testDistance * f
        if context != nil { layout() }
        guard f >= 1 else { return }
        link.invalidate()
        testLink = nil
        if context != nil { release(velocity: testVelocity) } else { pendingRelease = testVelocity }
    }

    // after a drag: close if flung down or dragged far enough, else back up
    private func release(velocity v: CGFloat) {
        dragging = false
        guard let context, let card else { return }
        let height = card.view.bounds.height
        let closes = v > 600 || (offset > height * 0.2 && v > -300)
        onLog?(String(format: "custom: release at %.0f velocity %.0f -> %@", offset, v, closes ? "close" : "back"))
        if closes {
            context.finishInteractiveTransition()
            close(velocity: v)
        } else {
            context.cancelInteractiveTransition()
            run(offset: CardSpring(from: offset, to: 0, velocity: v, response: Self.openResponse, damping: Self.openDamping,
                                   start: CACurrentMediaTime())) { [weak self] in
                self?.card?.glass.isHidden = true
                self?.finish(false)
            }
        }
    }

    // from wherever the card is (p 1, possibly dragged down) into the bar
    private func close(velocity v: CGFloat) {
        let start = offset
        dragClose = start
        // top = bar.minY (1 - p) + start p, so dtop/dp = start - bar.minY
        let slope = start - bar.minY
        let pv = slope < -40 ? v / slope : 0
        run(p: CardSpring(from: p, to: 0, velocity: pv, response: Self.closeResponse, damping: Self.closeDamping,
                          start: CACurrentMediaTime())) { [weak self] in
            guard let self else { return }
            self.dim.removeFromSuperview()
            self.setBarContentHidden(false)
            self.card?.barImage.image = nil
            self.dragClose = nil
            self.offset = 0
            self.finish(true)
        }
    }

    // MARK: Driving

    private func begin(_ card: PlayerCardViewController) {
        snapped = []
        bar = card.view.convert(barRect(), from: nil)
        card.barImage.image = barPicture()
        setBarContentHidden(true)
        card.glass.isHidden = false
    }

    private func finish(_ completed: Bool) {
        stopLink()
        let context = self.context
        self.context = nil
        running = false
        context?.completeTransition(completed && !(context?.transitionWasCancelled ?? false))
    }

    private func run(p spring: CardSpring, then done: @escaping () -> Void) {
        pSpring = spring
        settled = done
        startLink()
    }

    private func run(offset spring: CardSpring, then done: @escaping () -> Void) {
        offsetSpring = spring
        settled = done
        startLink()
    }

    private func startLink() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let t = link.targetTimestamp
        var moving = false
        if let s = pSpring {
            let (x, v) = s.at(t)
            if abs(x - s.to) * 800 < 0.2, abs(v) * 800 < 4 {
                p = s.to
                pSpring = nil
            } else {
                p = x
                moving = true
            }
        }
        if let s = offsetSpring {
            let (x, v) = s.at(t)
            if abs(x - s.to) < 0.2, abs(v) < 4 {
                offset = s.to
                offsetSpring = nil
            } else {
                offset = x
                moving = true
            }
        }
        if let start = dragClose { offset = start * max(0, p) }
        layout()
        if !moving {
            let done = settled
            settled = nil
            stopLink()
            done?()
        }
    }

    private func layout() {
        guard let card else { return }
        let size = card.view.bounds.size
        let q = min(max(p, 0), 1)
        let left = bar.minX * (1 - q)
        let right = bar.maxX + (size.width - bar.maxX) * q
        let top = bar.minY * (1 - q) + offset
        let lead = min(1, q / Self.bottomLead)
        let ease = lead * lead * (3 - 2 * lead)
        let bottom = bar.maxY + (size.height + displayRadius - bar.maxY) * ease + offset
        let shell = card.shell
        let rect = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        let radius = bar.height / 2 * (1 - q) + displayRadius * q
        shell.frame = rect
        shell.layer.cornerRadius = radius
        // the content: top center of the shape. Moved by the holder layer's sublayerTransform
        // only: no UIView geometry changes, so the Qt view's safe area stays 59/34 (a moving
        // frame or a view transform changed its top inset every frame). Core Animation applies
        // the sublayerTransform to the mask too (measured: a mask set to the shape's rect in
        // the holder's space ended up at twice the top, 505 instead of 253 pt), so the mask
        // gets the shape's rect in the content's own space: rect minus the translation. Glass,
        // mask and translation come from the same numbers in the same transaction.
        let dx = rect.midX - size.width / 2
        card.holder.layer.sublayerTransform = CATransform3DMakeTranslation(dx, top, 0)
        card.holderMask.frame = rect.offsetBy(dx: -dx, dy: -top)
        card.holderMask.layer.cornerRadius = radius
        card.holder.alpha = min(1, max(0, (q - 0.15) / 0.45))
        card.barImage.frame = CGRect(x: (shell.bounds.width - bar.width) / 2, y: 0, width: bar.width, height: bar.height)
        card.barImage.alpha = 1 - min(1, q / 0.35)
        dim.alpha = Self.dimming * q * max(0, 1 - offset / max(1, bar.minY))
        if let onSnap {
            let name = dragging ? (offset >= 250 ? "drag" : nil)
                : (presenting ? (q >= 0.5 ? "open" : nil) : (q <= 0.5 ? "close" : nil))
            if let name, !snapped.contains(name) {
                snapped.insert(name)
                onSnap(name)
            }
        }
    }

    // the display's corner radius: what a full-screen view concentric with the window gets
    private func measureDisplayRadius(in container: UIView) {
        guard let window = container.window else { return }
        let probe = UIView(frame: window.bounds)
        probe.isUserInteractionEnabled = false
        window.addSubview(probe)
        probe.cornerConfiguration = .corners(radius: .containerConcentric())
        probe.layoutIfNeeded()
        let r = probe.effectiveRadius(corner: .topLeft)
        probe.removeFromSuperview()
        if r > 10 { displayRadius = r }
    }
}
