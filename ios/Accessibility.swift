import UIKit

// VoiceOver audit and log (--a11y-audit, --a11y-log; docs/architecture.md, VoiceOver).
//
// An app cannot switch VoiceOver on, so the audit walks the accessibility tree of the key
// window itself, the way VoiceOver reads it, and calls the same methods VoiceOver calls:
// - a view that is hidden, nearly transparent (alpha < 0.01) or has
//   accessibilityElementsHidden is skipped with everything in it;
// - an object with isAccessibilityElement is one element (nothing below it is read);
// - otherwise its children: accessibilityElements if set, else accessibilityElementCount and
//   accessibilityElement(at:), else its subviews; of the subviews only the topmost one with
//   accessibilityViewIsModal if there is one, the others sorted by their frames on screen
//   (top to bottom, then left to right; equal frames keep the subview order). Explicit lists
//   keep their order.
// Qt's view (QUIView) builds its elements lazily in accessibilityElements and the count
// methods (and switches Qt's accessibility on at the first call), so the walk takes the
// same path as VoiceOver. What it cannot see: UIKit's accessibility bundle (loaded only
// when an assistive technology runs) adds labels and traits to UIKit's own controls, e.g.
// a label for an image-only button; VoiceOver's own sorting is private (the model above
// follows Apple's documentation).
@available(iOS 26.0, *)
@objc(A11yProbe)
public final class A11yProbe: NSObject {
    // --a11y-log (also --debug): log VoiceOver's focus, notifications and actions
    @objc public static var logging = false
    private static var observers: [NSObjectProtocol] = []

    // MARK: Notifications

    // Posts a notification, logged with --a11y-log (kind and the argument's label). Qt's own
    // posts (layout changes on every show and hide of an accessible item) do not go through
    // here.
    @objc public static func post(_ kind: String, argument: Any?) {
        let notification: UIAccessibility.Notification
        switch kind {
        case "screenChanged": notification = .screenChanged
        case "layoutChanged": notification = .layoutChanged
        case "pageScrolled": notification = .pageScrolled
        case "announcement": notification = .announcement
        default: return
        }
        UIAccessibility.post(notification: notification, argument: argument)
        let label = (argument as? String) ?? (argument as? NSObject).map { $0.accessibilityLabel ?? "" } ?? ""
        if logging { NSLog("a11y: post %@ -> %@", kind, label) }
    }

    // MARK: Log (--a11y-log)

    // Whether UIKit's own accessibility is loaded: a label with text is an element. Without an
    // assistive technology running it is not (measured on iOS 27: UILabel and UIButton report
    // isAccessibilityElement false and no label; loading UIKit.axbundle by hand installs
    // nothing), so UIKit's own controls (the back button, the tab bar's items) are then
    // missing from the tree and the audit checks them by hit test only.
    @objc public static var uikitDefaults: Bool {
        let label = UILabel()
        label.text = "x"
        return label.isAccessibilityElement
    }

    @objc public static func startLog() {
        guard observers.isEmpty else { return }
        logging = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIAccessibility.elementFocusedNotification, object: nil, queue: .main) { note in
            guard let element = note.userInfo?[UIAccessibility.focusedElementUserInfoKey] as? NSObject else { return }
            NSLog("a11y focus: %@", line(describe(element)))
        })
        observers.append(center.addObserver(forName: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil, queue: .main) { _ in
            NSLog("a11y: VoiceOver %@", UIAccessibility.isVoiceOverRunning ? "on" : "off")
        })
        NSLog("a11y: log on, VoiceOver %@", UIAccessibility.isVoiceOverRunning ? "on" : "off")
    }

    // MARK: Tree

    // the elements in VoiceOver's order, see the header
    @objc public static func treeJSON() -> String {
        json(tree().map(describe))
    }

    static func tree() -> [NSObject] {
        guard let window = keyWindow() else { return [] }
        var out: [NSObject] = []
        collect(window, into: &out, depth: 0)
        return out
    }

    static func keyWindow() -> UIWindow? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }

    private static func collect(_ object: NSObject, into out: inout [NSObject], depth: Int) {
        guard depth < 64 else { return }
        if let view = object as? UIView, view.isHidden || view.alpha < 0.01 { return }
        if object.accessibilityElementsHidden { return }
        if object.isAccessibilityElement {
            out.append(object)
            return
        }
        for child in children(of: object) { collect(child, into: &out, depth: depth + 1) }
    }

    private static func children(of object: NSObject) -> [NSObject] {
        if let elements = object.accessibilityElements, !elements.isEmpty {
            return elements.compactMap { $0 as? NSObject }
        }
        let count = object.accessibilityElementCount()
        if count != NSNotFound, count > 0 {
            return (0..<count).compactMap { object.accessibilityElement(at: $0) as? NSObject }
        }
        guard let view = object as? UIView else { return [] }
        var subviews = view.subviews.filter { !$0.isHidden && $0.alpha >= 0.01 }
        if let modal = subviews.last(where: \.accessibilityViewIsModal) { subviews = [modal] }
        let frames = subviews.map { $0.convert($0.bounds, to: nil) }
        return subviews.indices.sorted { a, b in
            let fa = frames[a], fb = frames[b]
            if abs(fa.minY - fb.minY) > 0.5 { return fa.minY < fb.minY }
            if abs(fa.minX - fb.minX) > 0.5 { return fa.minX < fb.minX }
            return a < b
        }.map { subviews[$0] }
    }

    // MARK: Elements

    static func isQt(_ object: NSObject) -> Bool {
        NSStringFromClass(type(of: object)).contains("QMacAccessibilityElement")
    }

    // the view an element lives in: the view itself, or its accessibility container's
    static func view(of object: NSObject) -> UIView? {
        var current: Any? = object
        for _ in 0..<16 {
            if let view = current as? UIView { return view }
            current = (current as? UIAccessibilityElement)?.accessibilityContainer
        }
        return nil
    }

    // where an element belongs on screen: nav (a tab's navigation bar), qt (the main Qt
    // window), player (the player bar), tab (the tab bar), qtPlayer (the Qt window in the
    // player card), card (UIKit in the card), other
    static func group(of object: NSObject) -> String {
        var view = view(of: object)
        while let v = view {
            if v is PlayerBarView { return "player" }
            if v is UITabBar { return "tab" }
            if v is UINavigationBar || v.next is BarTabViewController || v.next is ClearPageController { return "nav" }
            if v.next is PlayerCardViewController { return isQt(object) ? "qtPlayer" : "card" }
            view = v.superview
        }
        return isQt(object) ? "qt" : "other"
    }

    static func traitNames(_ t: UIAccessibilityTraits) -> [String] {
        let names: [(UIAccessibilityTraits, String)] = [
            (.button, "button"), (.link, "link"), (.header, "header"), (.searchField, "searchField"),
            (.image, "image"), (.selected, "selected"), (.playsSound, "playsSound"), (.keyboardKey, "key"),
            (.staticText, "staticText"), (.summaryElement, "summary"), (.notEnabled, "notEnabled"),
            (.updatesFrequently, "updatesFrequently"), (.startsMediaSession, "startsMedia"),
            (.adjustable, "adjustable"), (.allowsDirectInteraction, "direct"), (.causesPageTurn, "pageTurn"),
            (.tabBar, "tabBar"), (.toggleButton, "toggle"),
        ]
        return names.filter { t.contains($0.0) }.map(\.1)
    }

    // accessibilityFrame, or for a UIKit object without one (UIKit computes the default only
    // while an assistive technology runs, A11yProbe.uikitDefaults) what that default is: the
    // view's bounds or the element's frame in its container, on screen
    static func frame(of object: NSObject) -> (CGRect, Bool) {
        let f = object.accessibilityFrame
        guard f.isEmpty, !isQt(object) else { return (f, false) }
        if let view = object as? UIView, view.window != nil { return (view.convert(view.bounds, to: nil), true) }
        if let e = object as? UIAccessibilityElement, let container = e.accessibilityContainer as? UIView, container.window != nil {
            return (container.convert(e.accessibilityFrameInContainerSpace, to: nil), true)
        }
        return (f, false)
    }

    // the default activation point is the frame's center
    static func activationPoint(of object: NSObject) -> CGPoint {
        let (f, derived) = frame(of: object)
        return derived ? CGPoint(x: f.midX, y: f.midY) : object.accessibilityActivationPoint
    }

    static func describe(_ object: NSObject) -> [String: Any] {
        let (f, derived) = frame(of: object)
        let p = activationPoint(of: object)
        return [
            "label": object.accessibilityLabel ?? "",
            "value": object.accessibilityValue ?? "",
            "hint": object.accessibilityHint ?? "",
            "traits": traitNames(object.accessibilityTraits),
            "x": Double(f.minX), "y": Double(f.minY), "w": Double(f.width), "h": Double(f.height),
            "px": Double(p.x), "py": Double(p.y),
            "owner": isQt(object) ? "Qt" : "UIKit",
            "group": group(of: object),
            "class": NSStringFromClass(type(of: object)),
            "frameFromView": derived,
        ]
    }

    static func line(_ d: [String: Any]) -> String {
        String(format: "%@ %@ \"%@\" value=\"%@\" traits=%@ frame=%.1f,%.1f %.1fx%.1f class=%@",
               d["owner"] as? String ?? "", d["group"] as? String ?? "", d["label"] as? String ?? "",
               d["value"] as? String ?? "", (d["traits"] as? [String] ?? []).joined(separator: "+"),
               d["x"] as? Double ?? 0, d["y"] as? Double ?? 0, d["w"] as? Double ?? 0, d["h"] as? Double ?? 0,
               d["class"] as? String ?? "")
    }

    // uikitDefaults (see there) and whether VoiceOver runs
    @objc public static func infoJSON() -> String {
        json(["uikitDefaults": uikitDefaults, "voiceOver": UIAccessibility.isVoiceOverRunning])
    }

    static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value), let s = String(data: data, encoding: .utf8) else { return "null" }
        return s
    }
}
