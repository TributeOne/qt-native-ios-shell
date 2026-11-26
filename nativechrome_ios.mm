// iOS: native bars from ios/NativeChrome.swift (iOS 26+), bridged to the NativeChrome QObject.
// Compiled with ARC (see CMakeLists.txt). All callbacks arrive on the main thread, which
// is also Qt's GUI thread.
#include "nativechrome.h"
#include "framelog.h"

#include <QAccessible>
#include <QCoreApplication>
#include <QElapsedTimer>
#include <QHash>
#include <QJsonDocument>
#include <QQuickItem>
#include <QQuickWindow>
#include <QGuiApplication>
#include <QImage>
#include <QPointer>
#include <QTimer>
#include <QVariantList>
#include <QWindow>

#include <algorithm>
#include <cmath>
#include <memory>

#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "NativeShell-Swift.h"

// Qt 6.11 drives QQuickWindow updates from a CADisplayLink (QIOSScreen) without a
// preferredFrameRateRange, so ProMotion iPhones deliver only 60 frames a second even with
// CADisableMinimumFrameDurationOnPhone. Ask for 120 Hz on every display link as it is
// added to a run loop; +load runs before main, so before Qt creates its link.
// The links are also remembered (weakly) for framelog_ios.mm, which only reads them.
// UIKit adds some links on a queue of its own (its in-process animation manager, e.g. for
// the navigation bar on iOS 27), so the table is only touched under its lock.
static NSHashTable<CADisplayLink *> *nativeShellLinks;

NSArray<CADisplayLink *> *nativeShellDisplayLinks()
{
    @synchronized (nativeShellLinks) {
        return nativeShellLinks.allObjects ?: @[];
    }
}

@implementation CADisplayLink (NativeShellFrameRate)
+ (void)load
{
    nativeShellLinks = [NSHashTable weakObjectsHashTable];
    method_exchangeImplementations(
        class_getInstanceMethod(self, @selector(addToRunLoop:forMode:)),
        class_getInstanceMethod(self, @selector(nativeshell_addToRunLoop:forMode:)));
}
- (void)nativeshell_addToRunLoop:(NSRunLoop *)runLoop forMode:(NSRunLoopMode)mode
{
    self.preferredFrameRateRange = CAFrameRateRangeMake(80, 120, 120);
    @synchronized (nativeShellLinks) {
        [nativeShellLinks addObject:self];
    }
    [self nativeshell_addToRunLoop:runLoop forMode:mode]; // the original, after the swap
}
@end

// the controller in use, for nativeChromeTraceViews()
static __weak id g_traceController;

struct NativeChrome::Platform
{
    // NativeChromeController, typed as id so the iOS 26 availability does not leak into C++
    id controller = nil;
    bool installed = false;
    // keep the bars above the Qt view (see platformInstall)
    QMetaObject::Connection activeConnection;
    QMetaObject::Connection visibleConnection;
    // last song from QML, applied again to a new controller
    bool hasNowPlaying = false;
    QString title;
    QString artist;
    QString coverPath;
    UIImage *cover = nil;
    bool playing = false;
    // full player (see platformOpenPlayer)
    bool warmed = false;
    bool mainHidden = false;
    QPointer<QWindow> mainWindow;
    QMetaObject::Connection warmFrame;
};

namespace {

// the Qt window whose view sits in a UIWindow, and that UIWindow's root view controller
UIViewController *rootViewController(QWindow **window = nullptr)
{
    for (QWindow *w : QGuiApplication::topLevelWindows()) {
        if (!w->handle() || w->objectName() == QLatin1String("nowplaying"))
            continue;
        UIView *view = (__bridge UIView *)reinterpret_cast<void *>(w->winId());
        if (UIViewController *root = view.window.rootViewController) {
            if (window)
                *window = w;
            return root;
        }
    }
    return nil;
}

// --native-nav=items|vc: how the native navigation bar follows the page stack (see
// ios/NativeChrome.swift): items only changes the bar's items, vc pushes view controllers
bool itemBars()
{
    const QString prefix = QStringLiteral("--native-nav=");
    QString mode = QStringLiteral("items"); // default, see docs/findings.md
    for (const QString &a : QCoreApplication::arguments()) {
        if (a.startsWith(prefix))
            mode = a.mid(prefix.size());
    }
    return mode == QLatin1String("items");
}

// --nav-anim=driven|uikit (items mode): driven (default) moves the bar's titles and back
// button with Qt's page every frame (setTransition); uikit leaves it to pushItem/popItem
// (animated: true), which iOS 27 does not animate for a standalone bar (docs/findings.md)
bool drivenBars()
{
    const QString prefix = QStringLiteral("--nav-anim=");
    QString mode = QStringLiteral("driven");
    for (const QString &a : QCoreApplication::arguments()) {
        if (a.startsWith(prefix))
            mode = a.mid(prefix.size());
    }
    return mode == QLatin1String("driven");
}

UIView *viewOf(QWindow *window)
{
    return (__bridge UIView *)reinterpret_cast<void *>(window->winId());
}

// --name=value, else `fallback`
QString argValue(const char *name, const char *fallback)
{
    const QString prefix = QStringLiteral("--%1=").arg(QLatin1String(name));
    QString value = QLatin1String(fallback);
    for (const QString &a : QCoreApplication::arguments()) {
        if (a.startsWith(prefix))
            value = a.mid(prefix.size());
    }
    return value;
}

// Full player switches (docs/architecture.md, Native bars):
// --player-create=warm (default): create the window 1 s after start and render it once
//   behind the main window, so the first open pays for nothing; start: only create it then;
//   open: create it at the first open
// --player-style=zoom (default): .zoom transition out of the player bar; sheet: page sheet;
//   cover: .coverVertical (comparison)
// --player-zoom=custom (default, own transition)|bar-fixed|bar|proxy|top|wide|wide-top: the zoom's source view and alignment
//   rect (see NativeChromeController.playerZoom and docs/architecture.md, Native bars)
// --player-trace: log the card's rect on screen every frame of its transitions
// --player-snap: grab the screen half way through each custom transition (Documents)
// --player-drag-test=back|close: closing drags the custom card down by code instead
// --player-presentation=over (default): .overFullScreen; full: .fullScreen (zoom only)
// --player-gate=on (default): no interactive dismissal from the queue list and the sliders
// --player-hide-main=on (default, zoom only): hide the main Qt window while the card covers
//   it, so only one Qt window is exposed (Qt's threaded render loop drives animations from
//   a system timer instead of vsync while two are)
bool playerSheet() { return argValue("player-style", "zoom") == QLatin1String("sheet"); }
bool playerHideMain() { return !playerSheet() && argValue("player-hide-main", "on") == QLatin1String("on"); }
bool debugLog() { return QCoreApplication::arguments().contains(QStringLiteral("--debug")); }
bool frameLogOn() { return debugLog() || QCoreApplication::arguments().contains(QStringLiteral("--frame-log")); }

// the Qt areas the dismissal must not start in (NowPlaying.qml noDismissRects)
NSArray<NSValue *> *noDismissRects(QQuickView *view)
{
    NSMutableArray<NSValue *> *out = [NSMutableArray array];
    QVariant result;
    if (!view->rootObject()
        || !QMetaObject::invokeMethod(view->rootObject(), "noDismissRects", Q_RETURN_ARG(QVariant, result)))
        return out;
    QStringList text;
    for (const QVariant &v : result.toList()) {
        const QRectF r = v.toRectF();
        [out addObject:[NSValue valueWithCGRect:r.toCGRect()]];
        text << QStringLiteral("%1,%2 %3x%4").arg(r.x()).arg(r.y()).arg(r.width()).arg(r.height());
    }
    if (debugLog())
        qInfo().noquote() << "NowPlaying no-dismiss rects:" << text.join(QStringLiteral("; "));
    return out;
}

// --debug: what UIKit made of the Qt view in the card
void logPlayerView(QQuickView *view, QWindow *main)
{
    UIView *v = viewOf(view);
    QString layerInfo;
    if ([v.layer isKindOfClass:CAMetalLayer.class]) {
        CAMetalLayer *metal = (CAMetalLayer *)v.layer;
        layerInfo = QStringLiteral("drawable=%1x%2 layerScale=%3 opaque=%4")
                            .arg(metal.drawableSize.width).arg(metal.drawableSize.height)
                            .arg(metal.contentsScale).arg(metal.opaque ? 1 : 0);
    }
    qInfo().noquote() << QStringLiteral("NowPlaying view: frame=%1,%2 %3x%4 superview=%5 inWindow=%6 contentScale=%7 %8 safe=%9/%10 transform=%11 main: visible=%12 inWindow=%13")
                                 .arg(v.frame.origin.x).arg(v.frame.origin.y).arg(v.frame.size.width).arg(v.frame.size.height)
                                 .arg(QString::fromNSString(NSStringFromClass(v.superview.class)))
                                 .arg(v.window ? 1 : 0)
                                 .arg(v.contentScaleFactor)
                                 .arg(layerInfo)
                                 .arg(v.safeAreaInsets.top).arg(v.safeAreaInsets.bottom)
                                 .arg(CGAffineTransformIsIdentity(v.transform) ? QStringLiteral("identity") : QStringLiteral("SET"))
                                 .arg(main && main->isVisible() ? 1 : 0)
                                 .arg(main && viewOf(main).window ? 1 : 0);
}

UIImage *loadCover(const QString &path)
{
    QImage image(path);
    if (image.isNull())
        return nil;
    CGImageRef cg = image.toCGImage();
    if (!cg)
        return nil;
    UIImage *ui = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return ui;
}

} // namespace

// MARK: VoiceOver on the Qt side (docs/architecture.md, VoiceOver)
//
// Qt's iOS plugin gives each Qt window's view (QUIView) one flat list of elements
// (QMacAccessibilityElement, one per accessible QML item, in the item tree's order; Qt 6.11,
// quiview_accessibility.mm and quiaccessibilityelement.mm). Three gaps, filled at runtime on
// Qt's classes once the native bars are installed:
// - order: a ListView adds a delegate it creates for a row above the others at the end of
//   its children, so after scrolling back the rows read out of order. Whenever Qt builds the
//   list anew, the elements of each Flickable (ListView) are sorted by their frames, top to
//   bottom, then left to right, in the place of the first of them; everything else keeps
//   Qt's order (the pills after the list, not between the rows they float over).
//   --a11y-order=qt keeps Qt's order.
// - three-finger swipes: Qt's accessibilityScroll: hands them to the item's scroll actions
//   and returns YES even without a handler, so nothing moves and VoiceOver says nothing.
//   Instead the Flickable (ListView) around the element moves by about a visible page, so
//   the row cut off at the bottom becomes the first one shown (back: the row cut off at the
//   top becomes the last), VoiceOver's cursor goes to the first row fully shown and the rows
//   are announced ("Rows 9 to 16 of 400"). Swipe up or next: further down the list.
// - the cursor on a row behind a bar or below the visible area (swiping on from the last
//   row shown reaches rows the list keeps ready below it): Qt does not scroll there, so
//   accessibilityElementDidBecomeFocused moves the list until the row is fully shown.
namespace {

QPointer<NativeChrome> g_a11yChrome; // the insets, for the visible band
IMP g_qtInitAccessibility = nullptr;
IMP g_qtClearAccessibleCache = nullptr;
char g_qtSorted; // associated with a QUIView: its list is sorted (until Qt clears it)

bool a11yLog()
{
    if (@available(iOS 26, *))
        return A11yProbe.logging;
    return false;
}

QQuickItem *itemOf(id element)
{
    SEL axid = NSSelectorFromString(@"axid");
    if (![element respondsToSelector:axid])
        return nullptr;
    const QAccessible::Id uid = ((QAccessible::Id (*)(id, SEL))objc_msgSend)(element, axid);
    QAccessibleInterface *iface = QAccessible::accessibleInterface(uid);
    return iface && iface->isValid() ? qobject_cast<QQuickItem *>(iface->object()) : nullptr;
}

QQuickItem *flickableOf(QQuickItem *item)
{
    for (QQuickItem *p = item ? item->parentItem() : nullptr; p; p = p->parentItem()) {
        if (p->inherits("QQuickFlickable"))
            return p;
    }
    return nullptr;
}

// where the list's content can be seen, in window coordinates: the list, in the main window
// also only between the bars
QRectF visibleBand(QQuickItem *list)
{
    QRectF band = list->mapRectToScene(QRectF(0, 0, list->width(), list->height()));
    QQuickWindow *w = list->window();
    if (g_a11yChrome && g_a11yChrome->enabled() && w && w->objectName() != QLatin1String("nowplaying")) {
        const qreal top = g_a11yChrome->topInset();
        const qreal bottom = g_a11yChrome->bottomInset();
        band = band.intersected(QRectF(0, top, w->width(), w->height() - top - bottom));
    }
    return band;
}

// contentY within the list's range; false if it does not move
bool scrollListTo(QQuickItem *list, qreal y)
{
    const qreal origin = list->property("originY").toReal();
    const qreal min = origin - list->property("topMargin").toReal();
    const qreal max = std::max(min, origin + list->property("contentHeight").toReal() - list->height()
                                            + list->property("bottomMargin").toReal());
    const qreal target = std::clamp(y, min, max);
    if (std::abs(target - list->property("contentY").toReal()) < 0.5)
        return false;
    list->setProperty("contentY", target);
    return true;
}

// the list's delegates fully in the band, top to bottom
QList<QQuickItem *> rowsShown(QQuickItem *list)
{
    QList<QQuickItem *> rows;
    auto *content = list->property("contentItem").value<QQuickItem *>();
    if (!content)
        return rows;
    const QRectF band = visibleBand(list).adjusted(-0.5, -0.5, 0.5, 0.5);
    for (QQuickItem *row : content->childItems()) {
        if (row->isVisible() && row->property("index").isValid()
            && band.contains(row->mapRectToScene(QRectF(0, 0, row->width(), row->height()))))
            rows << row;
    }
    std::sort(rows.begin(), rows.end(), [](QQuickItem *a, QQuickItem *b) {
        return a->mapToScene(QPointF()).y() < b->mapToScene(QPointF()).y();
    });
    return rows;
}

// the element VoiceOver has for `row` (the row's item or one inside it), from the list Qt
// gives VoiceOver
id elementFor(QQuickItem *row)
{
    if (!row->window())
        return nil;
    for (id element in viewOf(row->window()).accessibilityElements) {
        QQuickItem *item = itemOf(element);
        if (item && (item == row || row->isAncestorOf(item)))
            return element;
    }
    return nil;
}

BOOL qtAccessibilityScroll(id self, SEL, UIAccessibilityScrollDirection direction)
{
    QQuickItem *list = flickableOf(itemOf(self));
    const bool forward = direction == UIAccessibilityScrollDirectionUp || direction == UIAccessibilityScrollDirectionNext;
    const bool back = direction == UIAccessibilityScrollDirectionDown || direction == UIAccessibilityScrollDirectionPrevious;
    if (!list || !(forward || back))
        return NO; // nothing to scroll here: VoiceOver asks further up, then says so
    const QRectF band = visibleBand(list);
    qreal dy = forward ? band.height() : -band.height();
    // the row cut off at the band's edge (or the next one beyond it) starts the new page
    if (auto *content = list->property("contentItem").value<QQuickItem *>()) {
        for (QQuickItem *row : content->childItems()) {
            if (!row->isVisible() || !row->property("index").isValid())
                continue;
            const QRectF r = row->mapRectToScene(QRectF(0, 0, row->width(), row->height()));
            if (forward && r.bottom() > band.bottom() + 0.5 && r.top() - band.top() > 0)
                dy = std::min(dy, r.top() - band.top());
            else if (!forward && r.top() < band.top() - 0.5 && r.bottom() - band.bottom() < 0)
                dy = std::max(dy, r.bottom() - band.bottom());
        }
    }
    const bool moved = scrollListTo(list, list->property("contentY").toReal() + dy);
    if (a11yLog())
        NSLog(@"a11y: scroll %ld -> %s", long(direction), moved ? (forward ? "page forward" : "page back") : "at the end");
    if (!moved)
        return NO;
    QPointer<QQuickItem> guard(list);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!guard)
            return;
        const QList<QQuickItem *> rows = rowsShown(guard);
        if (rows.isEmpty())
            return;
        const QString text = QStringLiteral("Rows %1 to %2 of %3").arg(rows.first()->property("index").toInt() + 1)
                                     .arg(rows.last()->property("index").toInt() + 1).arg(guard->property("count").toInt());
        if (@available(iOS 26, *)) {
            [A11yProbe post:@"layoutChanged" argument:elementFor(rows.first())];
            [A11yProbe post:@"pageScrolled" argument:text.toNSString()];
        }
    });
    return YES;
}

void qtAccessibilityFocused(id self, SEL)
{
    QQuickItem *item = itemOf(self);
    QQuickItem *list = flickableOf(item);
    if (!list)
        return;
    const QRectF band = visibleBand(list);
    const QRectF r = item->mapRectToScene(QRectF(0, 0, item->width(), item->height()));
    qreal dy = 0;
    if (r.top() < band.top() - 0.5 || r.height() > band.height())
        dy = r.top() - band.top();
    else if (r.bottom() > band.bottom() + 0.5)
        dy = r.bottom() - band.bottom();
    if (dy != 0 && scrollListTo(list, list->property("contentY").toReal() + dy) && a11yLog())
        NSLog(@"a11y: focus on %@ scrolls the list by %.1f", [self accessibilityLabel], dy);
}

void qtInitAccessibility(UIView *self, SEL cmd)
{
    ((void (*)(id, SEL))g_qtInitAccessibility)(self, cmd);
    if (objc_getAssociatedObject(self, &g_qtSorted))
        return;
    Ivar ivar = class_getInstanceVariable(NSClassFromString(@"QUIView"), "m_accessibleElements");
    NSMutableArray *elements = ivar ? object_getIvar(self, ivar) : nil;
    if (![elements isKindOfClass:NSMutableArray.class] || !elements.count)
        return;
    // per element: the position of the first element of its Flickable (or its own), its frame
    struct Key {
        NSUInteger group;
        CGRect frame;
    };
    NSMapTable<id, NSValue *> *keys = [NSMapTable strongToStrongObjectsMapTable];
    QHash<QQuickItem *, NSUInteger> firsts;
    NSUInteger i = 0;
    for (id element in elements) {
        NSUInteger group = i;
        if (QQuickItem *list = flickableOf(itemOf(element))) {
            auto first = firsts.constFind(list);
            group = first != firsts.constEnd() ? first.value() : firsts.insert(list, i).value();
        }
        const Key key { group, [element accessibilityFrame] };
        [keys setObject:[NSValue valueWithBytes:&key objCType:@encode(Key)] forKey:element];
        ++i;
    }
    [elements sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(id a, id b) {
        Key ka, kb;
        [[keys objectForKey:a] getValue:&ka size:sizeof(Key)];
        [[keys objectForKey:b] getValue:&kb size:sizeof(Key)];
        if (ka.group != kb.group)
            return ka.group < kb.group ? NSOrderedAscending : NSOrderedDescending;
        if (std::abs(ka.frame.origin.y - kb.frame.origin.y) > 0.5)
            return ka.frame.origin.y < kb.frame.origin.y ? NSOrderedAscending : NSOrderedDescending;
        if (std::abs(ka.frame.origin.x - kb.frame.origin.x) > 0.5)
            return ka.frame.origin.x < kb.frame.origin.x ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];
    objc_setAssociatedObject(self, &g_qtSorted, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void qtClearAccessibleCache(UIView *self, SEL cmd)
{
    ((void (*)(id, SEL))g_qtClearAccessibleCache)(self, cmd);
    objc_setAssociatedObject(self, &g_qtSorted, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void installQtAccessibilityHooks()
{
    static bool done = false;
    if (done)
        return;
    done = true;
    Class element = NSClassFromString(@"QMacAccessibilityElement");
    Class view = NSClassFromString(@"QUIView");
    if (!element || !view) {
        qWarning("NativeChrome: Qt's accessibility classes not found, VoiceOver fixes not installed");
        return;
    }
    const SEL scroll = @selector(accessibilityScroll:);
    if (Method m = class_getInstanceMethod(element, scroll))
        method_setImplementation(m, IMP(qtAccessibilityScroll));
    class_addMethod(element, @selector(accessibilityElementDidBecomeFocused), IMP(qtAccessibilityFocused), "v@:");
    if (argValue("a11y-order", "sorted") == QLatin1String("sorted")) {
        Method init = class_getInstanceMethod(view, NSSelectorFromString(@"initAccessibility"));
        Method clear = class_getInstanceMethod(view, NSSelectorFromString(@"clearAccessibleCache"));
        if (init && clear) {
            g_qtInitAccessibility = method_setImplementation(init, IMP(qtInitAccessibility));
            g_qtClearAccessibleCache = method_setImplementation(clear, IMP(qtClearAccessibleCache));
        }
    }
}

} // namespace

bool NativeChrome::available() const
{
    if (@available(iOS 26, *))
        return true;
    return false;
}

void NativeChrome::platformInit()
{
    m_platform = new Platform;
}

void NativeChrome::platformDestroy()
{
    platformUninstall();
    delete m_platform;
    m_platform = nullptr;
}

// Creates the controller on first use (also before the install, e.g. a push from --open)
// and connects its callbacks. Returns nil below iOS 26 and while disabled.
id NativeChrome::platformController()
{
    if (!m_enabled)
        return nil;
    if (m_platform->controller)
        return m_platform->controller;
    if (@available(iOS 26, *)) {
        const bool items = itemBars();
        const bool driven = items && drivenBars();
        qInfo("NativeChrome: native-nav=%s nav-anim=%s", items ? "items" : "vc", driven ? "driven" : "uikit");
        NativeChromeController *c = [[NativeChromeController alloc] initWithItemBars:items drivenBars:driven];
        QPointer<NativeChrome> self(this);
        c.onTabSelected = ^(NSInteger tab) { if (self) self->updateTab(int(tab)); };
        c.onDepthChanged = ^(NSInteger depth) { if (self) self->updateDepth(int(depth)); };
        c.onInsetsChanged = ^(CGFloat top, CGFloat bottom) { if (self) self->updateInsets(top, bottom); };
        c.onSearchText = ^(NSString *text) { if (self) self->updateSearchText(QString::fromNSString(text)); };
        c.onBack = ^{ if (self) emit self->backRequested(); };
        c.onPlayPause = ^{ if (self) emit self->playPauseRequested(); };
        c.onNext = ^{ if (self) emit self->nextRequested(); };
        c.onMiniPlayerTapped = ^{ if (self) emit self->miniPlayerTapped(); };
        c.onPlayerState = ^(NSInteger state) { if (self) self->updatePlayerState(int(state)); };
        c.onPlayerLayout = ^(CGFloat width, CGFloat height) {
            // the card's size is the Qt window's size; Qt then sets the view's frame itself
            if (self && self->m_playerView) {
                const QRect r(0, 0, qRound(width), qRound(height));
                if (self->m_playerView->geometry() != r)
                    self->m_playerView->setGeometry(r);
            }
        };
        c.playerSheet = playerSheet();
        c.playerFullScreen = argValue("player-presentation", "over") == QLatin1String("full");
        c.playerGate = argValue("player-gate", "on") == QLatin1String("on");
        c.playerCover = argValue("player-style", "zoom") == QLatin1String("cover");
        c.playerZoom = argValue("player-zoom", "custom").toNSString();
        c.playerTrace = QCoreApplication::arguments().contains(QStringLiteral("--player-trace"));
        c.playerSnap = QCoreApplication::arguments().contains(QStringLiteral("--player-snap"));
        c.playerDragTest = argValue("player-drag-test", "").toNSString();
        c.debugHits = QCoreApplication::arguments().contains(QStringLiteral("--debug"));
        // --a11y-log (also --debug): VoiceOver's focus, our notifications and actions
        if (debugLog() || QCoreApplication::arguments().contains(QStringLiteral("--a11y-log")))
            [A11yProbe startLog];
        [c selectTab:m_currentTab];
        if (m_platform->hasNowPlaying)
            [c setNowPlayingWithTitle:m_platform->title.toNSString()
                               artist:m_platform->artist.toNSString()
                                cover:m_platform->cover
                            isPlaying:m_platform->playing];
        m_platform->controller = c;
        g_traceController = c;
        return c;
    }
    return nil;
}

bool NativeChrome::platformInstall()
{
    if (@available(iOS 26, *)) {
        QWindow *window = nullptr;
        UIViewController *root = rootViewController(&window);
        if (!root)
            return false;
        NativeChromeController *c = platformController();
        if (!c)
            return false;
        [c installIn:root];
        c.qtView = viewOf(window);
        g_a11yChrome = this;
        installQtAccessibilityHooks();
        // --a11y-log: switch Qt's accessibility on now, as VoiceOver's first query does (Qt
        // then sends its accessibility events, e.g. for frame measurements with it on)
        if (@available(iOS 26, *)) {
            if (A11yProbe.logging)
                (void)viewOf(window).accessibilityElements;
        }
        [c bringToFront];
        m_platform->installed = true;
        // Qt raises its view with bringSubviewToFront when the window is shown or
        // activated (also on return from the background). Both signals arrive around
        // that call, so the bars go back on top one event later.
        const auto raise = [this] {
            if (m_platform->installed)
                [m_platform->controller bringToFront];
        };
        m_platform->activeConnection =
                QObject::connect(window, &QWindow::activeChanged, this, raise, Qt::QueuedConnection);
        m_platform->visibleConnection =
                QObject::connect(window, &QWindow::visibleChanged, this, raise, Qt::QueuedConnection);
        // the tab and the song were applied when the controller was created; the tab
        // again here, since selectTab also reports depth and insets once in a window
        [c selectTab:m_currentTab];
        return true;
    }
    return false;
}

void NativeChrome::platformUninstall()
{
    if (!m_platform || !m_platform->controller)
        return;
    QObject::disconnect(m_platform->activeConnection);
    QObject::disconnect(m_platform->visibleConnection);
    if (@available(iOS 26, *)) {
        NativeChromeController *c = m_platform->controller;
        // no more callbacks from the old controller while it goes away
        c.onTabSelected = nil;
        c.onDepthChanged = nil;
        c.onInsetsChanged = nil;
        c.onSearchText = nil;
        c.onBack = nil;
        c.onPlayPause = nil;
        c.onNext = nil;
        c.onMiniPlayerTapped = nil;
        c.onPlayerState = nil;
        c.onPlayerLayout = nil;
        [c dismissPlayerAnimated:NO];
        if (m_platform->installed)
            [c uninstall];
    }
    // the next controller starts with empty stacks; the tab stays with QML and is applied
    // again on the next install
    m_platform->controller = nil;
    m_platform->installed = false;
    updateDepth(0);
    updatePlayerState(PlayerClosed); // the card went with the controller
}

void NativeChrome::platformSelectTab(int tab)
{
    if (@available(iOS 26, *)) {
        if (NativeChromeController *c = platformController())
            [c selectTab:tab];
    }
}

void NativeChrome::platformPush(const QString &title)
{
    if (@available(iOS 26, *)) {
        if (NativeChromeController *c = platformController())
            [c pushWithTitle:title.toNSString()];
    }
}

void NativeChrome::platformPop(int tab)
{
    if (@available(iOS 26, *)) {
        if (NativeChromeController *c = platformController())
            [c popInTab:tab];
    }
}

void NativeChrome::platformSetTransition(int tab, qreal top, qreal below, int routes, bool running)
{
    if (@available(iOS 26, *)) {
        if (NativeChromeController *c = m_platform->controller)
            [c setTransitionInTab:tab top:top below:below routes:routes running:running];
    }
}

// the depths are the stub's (nativechrome_stub.cpp); titles and the back tap for --nav-sync
QVariantList NativeChrome::platformTestDepths() const { return {}; }

QVariantList NativeChrome::platformTestTitles() const
{
    QVariantList out;
    if (@available(iOS 26, *)) {
        if (NativeChromeController *c = m_platform->controller) {
            for (NSArray<NSString *> *tab in [c testTitles]) {
                QStringList titles;
                for (NSString *t in tab)
                    titles << QString::fromNSString(t);
                out << QVariant(titles);
            }
        }
    }
    return out;
}

void NativeChrome::platformTestBackTap()
{
    if (@available(iOS 26, *)) {
        if (NativeChromeController *c = m_platform->controller)
            [c testBackTap];
    }
}

void NativeChrome::platformTestSearch(const QString &text)
{
    if (@available(iOS 26, *)) {
        if (NativeChromeController *c = m_platform->controller)
            [c testSearch:text.toNSString()];
    }
}

// for --chrome-trace (screenprobe_ios.mm): the bars of the controller in use, empty without
NSDictionary<NSString *, UIView *> *nativeChromeTraceViews()
{
    if (@available(iOS 26, *)) {
        if (NativeChromeController *c = g_traceController)
            return c.traceViews;
    }
    return @{};
}

void NativeChrome::platformSetNowPlaying(const QString &title, const QString &artist,
                                         const QString &cover, bool playing)
{
    Platform *p = m_platform;
    p->hasNowPlaying = true;
    p->title = title;
    p->artist = artist;
    p->playing = playing;
    // the current state, also from a decode that ends after later calls for the same cover
    // (a song change and `playing` in one turn)
    const auto apply = [this] {
        Platform *p = m_platform;
        if (@available(iOS 26, *)) {
            if (NativeChromeController *c = p->controller)
                [c setNowPlayingWithTitle:p->title.toNSString()
                                   artist:p->artist.toNSString()
                                    cover:p->cover
                                isPlaying:p->playing];
        }
    };
    if (cover == p->coverPath) {
        apply();
        return;
    }
    // a new cover: decoded off the main thread (PNG decode and CGImage copy, 1 to 4 ms on a
    // song change, right before the song page's push), the bar changes when it is ready
    p->coverPath = cover;
    QPointer<NativeChrome> self(this);
    const QString path = cover; // a copy: a block keeps a reference parameter as a reference
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *image = loadCover(path);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self || path != self->m_platform->coverPath)
                return; // a newer cover came meanwhile
            self->m_platform->cover = image;
            apply();
        });
    });
}

// MARK: Full player

bool NativeChrome::playerAvailable() const
{
    return available();
}

void NativeChrome::platformPreparePlayer()
{
    const QString create = argValue("player-create", "warm");
    if (create == QLatin1String("open"))
        return;
    QQuickView *view = ensurePlayerWindow(m_playerApp);
    if (!view || create != QLatin1String("warm") || m_platform->warmed || m_playerState != PlayerClosed)
        return;
    QWindow *main = nullptr;
    UIViewController *root = rootViewController(&main);
    if (!root)
        return;
    // warm-up: show it once below the main window's view (Qt put it on top of the root view
    // at creation; it does not accept focus, so showing it neither activates nor raises it)
    // and hide it after its first frame
    m_platform->warmed = true;
    [root.view insertSubview:viewOf(view) atIndex:0];
    view->setGeometry(QRect(QPoint(), main->size()));
    auto clock = std::make_shared<QElapsedTimer>();
    clock->start();
    m_platform->warmFrame = QObject::connect(view, &QQuickWindow::frameSwapped, this, [this, clock] {
        QObject::disconnect(m_platform->warmFrame);
        qInfo("NowPlaying: warm-up frame %.1f ms after show", clock->nsecsElapsed() / 1e6);
        if (m_playerState == PlayerClosed && m_playerView)
            m_playerView->hide();
    }, Qt::QueuedConnection);
    view->showNormal();
}

bool NativeChrome::platformOpenPlayer()
{
    if (@available(iOS 26, *)) {
        NativeChromeController *c = m_platform->controller;
        if (!c || !m_platform->installed)
            return false;
        QQuickView *view = ensurePlayerWindow(m_playerApp);
        if (!view)
            return false;
        QWindow *main = nullptr;
        UIViewController *root = rootViewController(&main);
        if (!root)
            return false;
        m_platform->mainWindow = main;
        QObject::disconnect(m_platform->warmFrame); // a warm-up still running: keep it shown
        // the zoom card covers the screen; a sheet's size comes from its layout (onPlayerLayout)
        const CGSize size = root.view.bounds.size;
        const QRect r(0, 0, qRound(size.width), qRound(size.height));
        if (view->geometry() != r && (!playerSheet() || view->geometry().isEmpty()))
            view->setGeometry(r);
        c.playerNoDismissRects = noDismissRects(view);
        if (![c presentPlayerWithContent:viewOf(view) animated:YES]) {
            qWarning("NowPlaying: the card could not be presented");
            return false;
        }
        if (view->isVisible())
            qInfo("NowPlaying: window already shown (warm-up), at +%.1f ms", m_playerClock.nsecsElapsed() / 1e6);
        showPlayerWindow();
        return true;
    }
    return false;
}

void NativeChrome::platformClosePlayer()
{
    if (@available(iOS 26, *)) {
        if (NativeChromeController *c = m_platform->controller)
            [c dismissPlayerAnimated:YES];
    }
}

void NativeChrome::platformPlayerStateChanged(int previous, int state)
{
    Q_UNUSED(previous);
    Platform *p = m_platform;
    QWindow *main = p->mainWindow;
    if (state == PlayerShown) {
        // the card covers the main window: hide it, so only the player window is exposed
        if (playerHideMain() && main && main->isVisible()) {
            main->setVisible(false);
            p->mainHidden = true;
        }
        if (debugLog() && m_playerView)
            logPlayerView(m_playerView, main);
        if (frameLogOn())
            frameLogLogLinks(QStringLiteral("player open"));
    } else if (p->mainHidden && main) {
        // a dismissal starts (or the card reappears): the main window must show behind it
        main->setVisible(true);
        p->mainHidden = false;
    }
    if (state == PlayerClosed && frameLogOn()) {
        frameLogLogLinks(QStringLiteral("player closed"));
        // which of UIKit's links keep running while idle
        QTimer::singleShot(2000, this, [this] {
            if (m_playerState == PlayerClosed)
                frameLogLogLinks(QStringLiteral("2 s after the player closed"));
        });
    }
}

// MARK: VoiceOver audit (ios/Accessibility.swift)

namespace {
QVariant fromJson(NSString *json)
{
    return QJsonDocument::fromJson(QString::fromNSString(json).toUtf8()).toVariant();
}
} // namespace

QVariantList NativeChrome::accessibilityTree() const
{
    if (@available(iOS 26, *))
        return fromJson([A11yProbe treeJSON]).toList();
    return {};
}

QVariantMap NativeChrome::accessibilityInfo() const
{
    if (@available(iOS 26, *))
        return fromJson([A11yProbe infoJSON]).toMap();
    return {};
}
