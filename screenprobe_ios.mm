// iOS part of ScreenProbe (see screenprobe.h). Compiled with ARC (see CMakeLists.txt).
#include "screenprobe.h"
#include "cupertinonavigator.h"

#include <QCoreApplication>
#include <QDebug>
#include <QDir>
#include <QFile>
#include <QHash>
#include <QPointer>
#include <QQuickItem>
#include <QStandardPaths>
#include <QTextStream>

#include <cmath>
#include <atomic>
#include <memory>
#include <vector>

#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// the bars of the native controller in use (nativechrome_ios.mm), empty without
NSDictionary<NSString *, UIView *> *nativeChromeTraceViews();

namespace {

// one frame of the main window: media times in s (NaN: not seen), the top page's x. No
// lock: the render thread writes a frame's slot before it publishes the count, the
// presented handler (any thread) only writes `presented`
struct QtFrame {
    double begin = qQNaN(), sync = qQNaN(), drawable = qQNaN();
    std::atomic<double> presented { qQNaN() };
    int tab = -1;
    double pageX = qQNaN();
};
constexpr size_t kMaxFrames = 1 << 16; // 9 min at 120 Hz

// one native element in one display frame (window coordinates, pt); times in ms: when it
// was read and when that frame is expected on the display
struct NativeRow {
    double time, target;
    QString name;
    CGRect rect;
    double alpha;
};

struct Trace {
    std::atomic<bool> on { false };
    double start = 0;
    std::unique_ptr<QtFrame[]> frames { new QtFrame[kMaxFrames] };
    std::atomic<size_t> count { 0 }; // frames begun
    std::atomic<void *> layer { nullptr }; // the main window's CAMetalLayer, only compared
    QPointer<QQuickWindow> window;
    QList<QPointer<CupertinoNavigator>> navigators;
    // main thread only
    std::vector<NativeRow> native;
    QStringList anims;
    QHash<QString, bool> animSeen;
    QStringList events;
    UIUpdateLink *link = nil;
};

Trace &trace()
{
    static Trace t;
    return t;
}

bool traceSwitch()
{
    for (NSString *a in NSProcessInfo.processInfo.arguments) {
        if ([a isEqualToString:@"--chrome-trace"] || [a hasPrefix:@"--chrome-trace="])
            return true;
    }
    return false;
}

double ms(double mediaTime) { return (mediaTime - trace().start) * 1000.0; }

QString num(double v, int decimals = 3) { return std::isnan(v) ? QString() : QString::number(v, 'f', decimals); }

QString csvText(const QString &s)
{
    QString out = s;
    out.replace(u'"', QStringLiteral("\"\""));
    return u'"' + out + u'"';
}

// presentation values where Core Animation has them, else the model's
CALayer *shown(CALayer *layer) { return layer.presentationLayer ?: layer; }

// opacity on screen: the product up the layer tree, 0 if any view on the way is hidden
double effectiveAlpha(UIView *view)
{
    double alpha = 1.0;
    for (UIView *v = view; v; v = v.superview) {
        if (v.hidden)
            return 0.0;
        alpha *= shown(v.layer).opacity;
    }
    return alpha;
}

// the presentation rect in window coordinates (the presentation tree's root)
CGRect shownRect(UIView *view)
{
    CALayer *p = shown(view.layer);
    return [p convertRect:p.bounds toLayer:nil];
}

// labels with text, button-like views (outermost only) and view copies (portals, snapshots)
void collect(UIView *view, NSMutableArray<UIView *> *out, bool inButton)
{
    for (UIView *sub in view.subviews) {
        const QString cls = QString::fromNSString(NSStringFromClass(sub.class));
        if ([sub isKindOfClass:UILabel.class]) {
            if (((UILabel *)sub).text.length)
                [out addObject:sub];
            continue;
        }
        const bool button = !inButton && (cls.contains(QLatin1String("Button")) || [sub isKindOfClass:UIControl.class]);
        // copies UIKit may animate instead of the views themselves
        const bool copy = cls.contains(QLatin1String("Portal")) || cls.contains(QLatin1String("Replicant"))
                || cls.contains(QLatin1String("Snapshot"));
        if (button || copy)
            [out addObject:sub];
        collect(sub, out, inButton || button);
    }
}

QString elementName(UIView *view)
{
    if ([view isKindOfClass:UILabel.class])
        return QStringLiteral("label:") + QString::fromNSString(((UILabel *)view).text);
    const QString cls = QString::fromNSString(NSStringFromClass(view.class));
    const bool button = cls.contains(QLatin1String("Button")) || [view isKindOfClass:UIControl.class];
    return (button ? QStringLiteral("button:") : QStringLiteral("view:")) + cls;
}

QString describe(id value)
{
    if (!value)
        return {};
    QString s = QString::fromNSString([value description]).simplified();
    return s.size() > 120 ? s.left(120) : s;
}

// the Core Animation animations on `layer` and below, each (layer, key, begin) once
void collectAnims(CALayer *layer, double now)
{
    Trace &t = trace();
    for (NSString *key in layer.animationKeys) {
        CAAnimation *a = [layer animationForKey:key];
        if (!a)
            continue;
        const QString owner = layer.delegate ? QString::fromNSString(NSStringFromClass([(id)layer.delegate class]))
                                             : QString::fromNSString(NSStringFromClass(layer.class));
        const QString sig = QStringLiteral("%1/%2/%3").arg(quintptr((__bridge void *)layer), 0, 16)
                                    .arg(QString::fromNSString(key)).arg(a.beginTime, 0, 'f', 6);
        if (t.animSeen.contains(sig))
            continue;
        t.animSeen.insert(sig, true);
        QString keyPath, from, to, timing, spring;
        if ([a isKindOfClass:CAPropertyAnimation.class])
            keyPath = QString::fromNSString(((CAPropertyAnimation *)a).keyPath);
        if ([a isKindOfClass:CABasicAnimation.class]) {
            from = describe(((CABasicAnimation *)a).fromValue);
            to = describe(((CABasicAnimation *)a).toValue);
        }
        if (CAMediaTimingFunction *f = a.timingFunction) {
            float c1[2], c2[2];
            [f getControlPointAtIndex:1 values:c1];
            [f getControlPointAtIndex:2 values:c2];
            timing = QStringLiteral("%1 %2 %3 %4").arg(c1[0]).arg(c1[1]).arg(c2[0]).arg(c2[1]);
        }
        if ([a isKindOfClass:CASpringAnimation.class]) {
            CASpringAnimation *s = (CASpringAnimation *)a;
            spring = QStringLiteral("mass=%1 stiffness=%2 damping=%3 v0=%4 settling=%5")
                             .arg(s.mass).arg(s.stiffness).arg(s.damping).arg(s.initialVelocity)
                             .arg(s.settlingDuration, 0, 'f', 4);
        }
        t.anims << QStringList { num(ms(now)), csvText(owner), csvText(QString::fromNSString(key)),
                                 QString::fromNSString(NSStringFromClass(a.class)), csvText(keyPath),
                                 a.beginTime > 0 ? num(ms(a.beginTime)) : QStringLiteral("0"),
                                 num(a.duration * 1000.0), csvText(timing), csvText(spring),
                                 [a isKindOfClass:CAPropertyAnimation.class] && ((CAPropertyAnimation *)a).additive
                                         ? QStringLiteral("1") : QStringLiteral("0"),
                                 csvText(from), csvText(to) }.join(u',');
    }
    for (CALayer *sub in layer.sublayers)
        collectAnims(sub, now);
}

} // namespace

// every display frame while the trace runs, after UIKit's CATransaction commit: the native
// side's state as it goes to the display at `presentation`. UIKit animates the navigation
// bar's items in process (no Core Animation animations; anim.csv stays empty on iOS 27) and
// writes each frame's values during that commit, so before it a sample would hold the
// previous frame's (see MorphFollower in ios/NativeChrome.swift)
static void sampleNative(double presentation)
{
    Trace &t = trace();
    const double now = CACurrentMediaTime();
    NSDictionary<NSString *, UIView *> *views = nativeChromeTraceViews();
    const auto add = [&](const QString &name, UIView *view) {
        t.native.push_back({ ms(now), ms(presentation), name, shownRect(view), effectiveAlpha(view) });
    };
    for (NSString *key in @[ @"nav", @"tab", @"player" ]) {
        if (UIView *bar = views[key]; bar.window)
            add(QStringLiteral("bar:") + QString::fromNSString(key), bar);
    }
    // the navigation bar's elements, searched in the whole window: UIKit may move them into
    // other views during a transition; kept if they lie in the bar's band (its bottom + 20 pt)
    UIView *nav = views[@"nav"];
    if (UIWindow *window = nav.window) {
        const CGFloat band = CGRectGetMaxY(shownRect(nav)) + 20;
        NSMutableArray<UIView *> *elements = [NSMutableArray array];
        collect(window, elements, false);
        QHash<QString, int> seen; // the same name twice in a frame (two "Home" labels): #2
        for (UIView *e in elements) {
            if (CGRectGetMinY(shownRect(e)) > band)
                continue;
            QString name = elementName(e);
            if (const int n = ++seen[name]; n > 1)
                name += QStringLiteral("#%1").arg(n);
            add(name, e);
        }
        collectAnims(window.layer, now);
    }
    if (QQuickWindow *w = t.window) {
        UIView *qt = (__bridge UIView *)reinterpret_cast<void *>(w->winId());
        add(QStringLiteral("qtview"), qt);
    }
}

// the drawable of each frame of the main window: when it reached the display
@implementation CAMetalLayer (NativeShellTrace)
+ (void)load
{
    if (!traceSwitch())
        return;
    method_exchangeImplementations(class_getInstanceMethod(self, @selector(nextDrawable)),
                                   class_getInstanceMethod(self, @selector(nativeshell_nextDrawable)));
}
- (id<CAMetalDrawable>)nativeshell_nextDrawable
{
    id<CAMetalDrawable> drawable = [self nativeshell_nextDrawable]; // the original, after the swap
    Trace &t = trace();
    if (!drawable || (__bridge void *)self != t.layer.load() || !t.on)
        return drawable;
    const size_t n = t.count.load();
    if (n == 0 || n > kMaxFrames)
        return drawable;
    QtFrame *f = &t.frames[n - 1];
    f->drawable = CACurrentMediaTime();
    [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
        f->presented = presented.presentedTime > 0 ? presented.presentedTime : qQNaN();
    }];
    return drawable;
}
@end

ScreenProbe::ScreenProbe(QObject *parent) : QObject(parent) {}

bool ScreenProbe::available() const { return true; }

void ScreenProbe::traceStart(QQuickWindow *window)
{
    Trace &t = trace();
    if (!traceSwitch() || t.on || !window)
        return;
    UIView *view = (__bridge UIView *)reinterpret_cast<void *>(window->winId());
    t.start = CACurrentMediaTime();
    t.window = window;
    for (CupertinoNavigator *n : window->findChildren<CupertinoNavigator *>())
        t.navigators << n;
    t.layer = (__bridge void *)view.layer;
    t.on = true;
    // render thread (threaded render loop): a frame begins (beginFrame takes the drawable),
    // then syncs; the GUI thread waits during the sync, so the items can be read there
    QObject::connect(window, &QQuickWindow::beforeFrameBegin, window, [] {
        Trace &tr = trace();
        const size_t n = tr.count.load();
        if (!tr.on || n >= kMaxFrames)
            return;
        tr.frames[n].begin = CACurrentMediaTime();
        tr.count = n + 1;
    }, Qt::DirectConnection);
    QObject::connect(window, &QQuickWindow::beforeSynchronizing, window, [] {
        Trace &tr = trace();
        const size_t n = tr.count.load();
        if (!tr.on || n == 0 || n > kMaxFrames)
            return;
        QtFrame &f = tr.frames[n - 1];
        f.sync = CACurrentMediaTime();
        for (const QPointer<CupertinoNavigator> &n : std::as_const(tr.navigators)) {
            if (n && n->isVisible()) {
                f.tab = n->property("tab").toInt();
                f.pageX = n->tracePageX();
            }
        }
    }, Qt::DirectConnection);
    t.link = [UIUpdateLink updateLinkForView:view];
    [t.link addActionToPhase:UIUpdateActionPhase.afterCATransactionCommit
                     handler:^(UIUpdateLink *, UIUpdateInfo *info) { sampleNative(info.estimatedPresentationTime); }];
    t.link.preferredFrameRateRange = CAFrameRateRangeMake(80, 120, 120);
    t.link.requiresContinuousUpdates = YES;
    t.link.enabled = YES;
    qInfo("chrome-trace: started");
}

void ScreenProbe::traceEvent(const QString &event)
{
    Trace &t = trace();
    if (!t.on)
        return;
    const double now = ms(CACurrentMediaTime());
    t.events << QStringLiteral("%1,%2").arg(num(now), csvText(event));
    qInfo().noquote() << QStringLiteral("chrome-trace: %1 ms %2").arg(now, 0, 'f', 1).arg(event);
}

QString ScreenProbe::traceSave(const QString &prefix)
{
    Trace &t = trace();
    if (!t.on)
        return {};
    t.link.enabled = NO;
    t.link = nil;
    t.on = false;
    const size_t frameCount = t.count.load();
    const QtFrame *frames = t.frames.get();
    const QString dir = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation);
    QDir().mkpath(dir);
    const auto write = [&](const QString &suffix, const QString &header, const QStringList &rows) {
        QFile f(dir + u'/' + prefix + suffix);
        if (!f.open(QIODevice::WriteOnly | QIODevice::Truncate))
            return;
        QTextStream out(&f);
        out << header << '\n';
        for (const QString &r : rows)
            out << r << '\n';
    };
    QStringList rows;
    int presented = 0;
    for (size_t i = 0; i < frameCount; ++i) {
        const QtFrame &f = frames[i];
        const double shownAt = f.presented.load();
        presented += std::isnan(shownAt) ? 0 : 1;
        rows << QStringList { QString::number(i), num(ms(f.begin)), num(ms(f.sync)), num(ms(f.drawable)),
                              num(ms(shownAt)), QString::number(f.tab), num(f.pageX) }.join(u',');
    }
    write(QStringLiteral("-qt.csv"), QStringLiteral("frame,begin,sync,drawable,presented,tab,pageX"), rows);
    rows.clear();
    for (const NativeRow &r : t.native) {
        rows << QStringList { num(r.time), num(r.target), csvText(r.name), num(r.rect.origin.x, 2),
                              num(r.rect.origin.y, 2), num(r.rect.size.width, 2), num(r.rect.size.height, 2),
                              num(r.alpha, 4) }.join(u',');
    }
    write(QStringLiteral("-native.csv"), QStringLiteral("time,target,name,x,y,w,h,alpha"), rows);
    write(QStringLiteral("-anim.csv"),
          QStringLiteral("seen,owner,key,class,keyPath,begin,duration,timing,spring,additive,from,to"), t.anims);
    write(QStringLiteral("-events.csv"), QStringLiteral("time,event"), t.events);
    qInfo("chrome-trace: saved %s-*.csv: %d Qt frames (%d presented), %d native rows, %d animations, %d events",
          qPrintable(prefix), int(frameCount), presented, int(t.native.size()), int(t.anims.size()),
          int(t.events.size()));
    return dir;
}

QVariantMap ScreenProbe::snapshot(QQuickWindow *window, const QString &file, qreal topBand, qreal bottomBand,
                                  qreal scale)
{
    if (!window)
        return { { "ok", false } };
    UIView *view = (__bridge UIView *)reinterpret_cast<void *>(window->winId());
    UIWindow *w = view.window;
    if (!w)
        return { { "ok", false } };
    // one pixel per point is enough to count
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithBounds:w.bounds format:format];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *) {
        [w drawViewHierarchyInRect:w.bounds afterScreenUpdates:NO];
    }];
    CGImageRef cg = image.CGImage;
    const size_t width = CGImageGetWidth(cg), height = CGImageGetHeight(cg);
    std::vector<uint8_t> px(width * height * 4);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px.data(), width, height, 8, width * 4, space,
                                             kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), cg);
    CGContextRelease(ctx);
    CGColorSpaceRelease(space);
    // bands in pixels (scale 1: points), from the top
    const size_t top = std::min(height, size_t(std::max<qreal>(0, topBand)));
    const size_t bottom = height - std::min(height - top, size_t(std::max<qreal>(0, bottomBand)));
    size_t black[3] = {}, count[3] = {}, allBlack = 0;
    double luma = 0;
    for (size_t y = 0; y < height; ++y) {
        const int band = y < top ? 0 : y < bottom ? 1 : 2;
        for (size_t x = 0; x < width; ++x) {
            const uint8_t *p = &px[(y * width + x) * 4];
            const bool isBlack = p[0] <= 4 && p[1] <= 4 && p[2] <= 4;
            black[band] += isBlack;
            allBlack += isBlack;
            ++count[band];
            luma += 0.2126 * p[0] + 0.7152 * p[1] + 0.0722 * p[2];
        }
    }
    const auto frac = [](size_t n, size_t of) { return of ? double(n) / double(of) : 0.0; };
    QVariantMap result {
        { "ok", true },
        { "black", frac(allBlack, width * height) },
        { "blackTop", frac(black[0], count[0]) },
        { "blackMiddle", frac(black[1], count[1]) },
        { "blackBottom", frac(black[2], count[2]) },
        { "mean", luma / double(width * height) },
    };
    if (!file.isEmpty()) {
        // up to 1: scaled from the counted image; above: the window drawn again at that scale
        const qreal down = std::min<qreal>(1, scale);
        const CGSize size = CGSizeMake(w.bounds.size.width * down, w.bounds.size.height * down);
        UIGraphicsImageRendererFormat *pngFormat = [UIGraphicsImageRendererFormat preferredFormat];
        pngFormat.scale = std::max<qreal>(1, scale);
        UIGraphicsImageRenderer *out = [[UIGraphicsImageRenderer alloc] initWithSize:size format:pngFormat];
        NSData *png = [out PNGDataWithActions:^(UIGraphicsImageRendererContext *) {
            if (scale > 1)
                [w drawViewHierarchyInRect:w.bounds afterScreenUpdates:NO];
            else
                [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
        }];
        const QString dir = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation);
        QDir().mkpath(dir);
        result.insert("saved", bool([png writeToFile:(dir + u'/' + file).toNSString() atomically:YES]));
    }
    return result;
}
