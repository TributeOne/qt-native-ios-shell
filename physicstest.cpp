// Test mode (--physics-test=<scenario|all> [--physics-out=<file or directory>]
// [--physics-dpr=<x>, default the screen's]): feeds
// touch sequences with fixed timestamps into FlutterScroller's pointer functions (the
// same ones touchEvent() calls) and samples the ballistic on a fixed frame grid through
// frameTick(). Every row reads the target's contentY back, so whatever the ListView does
// to it shows up. tools/compare_physics.py checks the CSVs against tools/flutter_ref.py.
//
// live-fling instead runs on the app's frame clock and quits by itself.
//
// CSV: comment lines "# key=value ..." (min, max, viewport, dpr and scenario values),
// then "t_ms,pixels" with pixels = contentY - minExtent (Flutter's pixels with min 0).
// "# ballistic" starts the second block of scenarios with a drag and a fling.
#include "flutterscroller.h"

#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QPointingDevice>
#include <QQuickWindow>
#include <QTextStream>
#include <QTouchEvent>

using namespace flutter;

class PhysicsTest
{
public:
    explicit PhysicsTest(FlutterScroller *s) : s(s) {}

    static QStringList scenarios()
    {
        return { "overdrag-top", "overdrag-top-noslop", "overdrag-bottom", "overdrag-qt-events",
                 "fling", "fling-bottom-edge", "fling-bottom-clamp", "fling-top-edge",
                 "release-top", "release-bottom", "velocity", "velocity-stopped", "momentum",
                 "gestures" };
    }

    bool run(const QString &name)
    {
        out.clear();
        reset();
        min = s->minExtent();
        max = s->maxExtent() - min;
        line(QStringLiteral("# scenario=%1 min=0 max=%2 viewport=%3 dpr=%4 offset=%5")
                 .arg(name).arg(num(max), num(s->viewport()), num(s->devicePixelRatio()), num(min)));
        if (name == "overdrag-top")
            return overdrag(0, 400, 5, 60, 1000.0 / 120);
        if (name == "overdrag-top-noslop")
            return overdrag(0, topFreeY(), 5, 60, 1000.0 / 120);
        if (name == "overdrag-bottom")
            return overdrag(max, 400, -5, 60, 1000.0 / 120);
        if (name == "overdrag-qt-events")
            return overdragQtEvents();
        if (name == "fling")
            return fling(1000, 3000);
        if (name == "fling-bottom-edge")
            return fling(max - 100, 3000);
        if (name == "fling-bottom-clamp")
            return fling(max - 200, 8000);
        if (name == "fling-top-edge")
            return fling(100, -8000);
        if (name == "release-top")
            return fling(-120, 0);
        if (name == "release-bottom")
            return fling(max + 120, 0);
        if (name == "velocity")
            return velocity(0);
        if (name == "velocity-stopped")
            return velocity(45);
        if (name == "momentum")
            return momentum();
        if (name == "gestures")
            return gestures();
        line("# unknown scenario");
        return false;
    }

    QString out;

private:
    FlutterScroller *s;
    double min = 0, max = 0;

    static QString num(double v) { return QString::number(v, 'g', 10); }
    void line(const QString &l) { out += l + '\n'; }
    void row(double t, double p) { line(num(t) + ',' + num(p)); }
    double rel() const { return s->pixels() - min; }

    void reset()
    {
        s->m_touch = FlutterScroller::Touch();
        s->setActivity(FlutterScroller::Activity::Idle, false);
        s->m_heldVelocity = 0;
        s->m_testTaps = 0;
        s->m_testEdgeStarts = 0;
    }
    void setRel(double p)
    {
        reset();
        s->setPixels(min + p);
    }
    // a y in the top margin where no row is (no tap in the arena)
    double topFreeY() const
    {
        const double margin = s->m_hasMargins ? s->m_topMargin.read(s->m_target).toDouble() : 0.0;
        return margin / 2;
    }
    bool tapAt(double y) const
    {
        const QPointF c = s->mapToItem(s->m_content, QPointF(200, y));
        return s->m_tapEnabled && s->m_content && s->m_content->childAt(c.x(), c.y());
    }

    // ballistic sampled every dt ms from the first frame until the scroller goes idle
    void runBallistic(double dt, bool header = true)
    {
        if (header)
            line("# ballistic");
        if (s->m_activity != FlutterScroller::Activity::Ballistic) {
            row(0, rel());
            return;
        }
        for (int n = 0; n <= 30000; ++n) {
            s->frameTick(n * dt);
            row(n * dt, rel());
            if (s->m_activity != FlutterScroller::Activity::Ballistic)
                break;
        }
    }

    // finger down at y, `count` moves of `step` lp every dt ms; rows per event
    bool overdrag(double start, double y, double step, int count, double dt)
    {
        setRel(start);
        line(QStringLiteral("# tap_member=%1 finger_y=%2").arg(int(tapAt(y))).arg(num(y)));
        s->pointerDown(QPointF(200, y), 0);
        row(0, rel());
        for (int i = 1; i <= count; ++i) {
            s->pointerMove(QPointF(200, y + i * step), i * dt);
            row(i * dt, rel());
        }
        s->pointerCancel(count * dt);
        reset();
        return true;
    }

    // overdrag-top through real QTouchEvents sent to the window (Qt's delivery, the
    // item's touchEvent()); Qt timestamps are whole ms, so 125 Hz = 8 ms
    bool overdragQtEvents()
    {
        QQuickWindow *w = s->window();
        if (!w)
            return false;
        static QPointingDevice device("physics-test touch", 4711, QInputDevice::DeviceType::TouchScreen,
                                      QPointingDevice::PointerType::Finger,
                                      QInputDevice::Capability::Position, 1, 0);
        setRel(0);
        const double y = 400;
        line(QStringLiteral("# tap_member=%1 finger_y=%2 event_hz=125").arg(int(tapAt(y))).arg(num(y)));
        const auto send = [&](QEvent::Type type, QEventPoint::State state, double fy, quint64 ts) {
            const QPointF scene = s->mapToScene(QPointF(200, fy));
            QTouchEvent ev(type, &device, Qt::NoModifier,
                           { QEventPoint(1, state, scene, w->mapToGlobal(scene)) });
            ev.setTimestamp(ts);
            QCoreApplication::sendEvent(w, &ev);
        };
        send(QEvent::TouchBegin, QEventPoint::Pressed, y, 1000);
        row(0, rel());
        for (int i = 1; i <= 60; ++i) {
            send(QEvent::TouchUpdate, QEventPoint::Updated, y + i * 5, 1000 + i * 8);
            row(i * 8, rel());
        }
        // lift after 100 ms without moving: no fling, but out of range a spring would start
        send(QEvent::TouchEnd, QEventPoint::Released, y + 300, 1000 + 60 * 8 + 100);
        line(QStringLiteral("# qt_touch_delivered=%1").arg(int(s->m_touch.state == FlutterScroller::Touch::None)));
        reset();
        return true;
    }

    // goBallistic(v) at a position, frames every 1 ms (flutter_ref.py fling --raw)
    bool fling(double start, double v)
    {
        setRel(start);
        line(QStringLiteral("# velocity=%1").arg(num(v)));
        s->goBallistic(v);
        runBallistic(1.0, false);
        reset();
        return true;
    }

    // a swipe with uneven event spacing; then lift `liftDelay` ms after the last move
    void swipe(double y0, const QList<double> &ts, const QList<double> &ys, double liftDelay, bool rows)
    {
        s->pointerDown(QPointF(200, y0 + ys[0]), ts[0]);
        if (rows)
            row(ts[0], rel());
        for (int i = 1; i < ts.size(); ++i) {
            s->pointerMove(QPointF(200, y0 + ys[i]), ts[i]);
            if (rows)
                row(ts[i], rel());
        }
        s->pointerUp(QPointF(200, y0 + ys.last()), ts.last() + liftDelay);
    }

    static QString samplesArg(const QList<double> &ts, const QList<double> &ys)
    {
        QStringList parts;
        for (int i = 0; i < ts.size(); ++i)
            parts << num(ts[i]) + ':' + num(ys[i]);
        return parts.join(',');
    }

    bool velocity(double liftDelay)
    {
        const QList<double> ts { 0, 7, 15, 24, 31, 40, 48, 57, 65 };
        const QList<double> ys { 0, -6, -15, -29, -47, -69, -94, -121, -148 };
        setRel(2000);
        line(QStringLiteral("# samples=%1 lift_ms=%2 tap_member=%3")
                 .arg(samplesArg(ts, ys)).arg(num(ts.last() + liftDelay)).arg(int(tapAt(600))));
        // keep the tracker's estimate before endDrag consumes it
        swipeUntilLift(600, ts, ys);
        const VelocityEstimate e = s->m_tracker.estimate(ts.last() + liftDelay);
        line(QStringLiteral("# ios_v=%1 ios_offset=%2 fling_v=%3")
                 .arg(num(e.vy), num(e.offsetY), num(-verticalFlingVelocity(e))));
        line(QStringLiteral("# drag_end_pixels=%1").arg(num(rel())));
        s->pointerUp(QPointF(200, 600 + ys.last()), ts.last() + liftDelay);
        runBallistic(1.0);
        reset();
        return true;
    }
    void swipeUntilLift(double y0, const QList<double> &ts, const QList<double> &ys)
    {
        s->pointerDown(QPointF(200, y0 + ys[0]), ts[0]);
        row(ts[0], rel());
        for (int i = 1; i < ts.size(); ++i) {
            s->pointerMove(QPointF(200, y0 + ys[i]), ts[i]);
            row(ts[i], rel());
        }
    }

    // fling from a swipe, touch down 150 ms later (hold), swipe again: carried momentum
    bool momentum()
    {
        setRel(1000);
        QList<double> ts, ys;
        for (int i = 0; i <= 8; ++i) {
            ts << i * 1000.0 / 120;
            ys << -20.0 * i;
        }
        swipe(600, ts, ys, 0, false);
        for (int n = 0; n * 1000.0 / 120 <= 150 && s->m_activity == FlutterScroller::Activity::Ballistic; ++n)
            s->frameTick(n * 1000.0 / 120);
        const bool ignoring = s->m_ignorePointer;
        // second swipe, its own timestamps
        QList<double> ts2, ys2;
        for (int i = 0; i <= 8; ++i) {
            ts2 << 5000 + i * 1000.0 / 120;
            ys2 << -25.0 * i;
        }
        const double heldFrom = s->m_sim ? s->m_sim->dx(s->m_simLastT) : 0.0;
        s->pointerDown(QPointF(200, 600), ts2[0]);
        const bool dragAtDown = s->m_touch.state == FlutterScroller::Touch::Dragging;
        for (int i = 1; i < ts2.size(); ++i)
            s->pointerMove(QPointF(200, 600 + ys2[i]), ts2[i]);
        const VelocityEstimate e = s->m_tracker.estimate(ts2.last());
        const double startPixels = rel();
        const double vEnd = s->m_drag->endVelocity(-verticalFlingVelocity(e));
        line(QStringLiteral("# held=%1 ios_v=%2 ios_offset=%3 v_end=%4 ignore_pointer=%5 drag_at_down=%6 pixels=%7")
                 .arg(num(heldFrom), num(e.vy), num(e.offsetY), num(vEnd))
                 .arg(int(ignoring)).arg(int(dragAtDown)).arg(num(startPixels)));
        s->pointerUp(QPointF(200, 600 + ys2.last()), ts2.last());
        runBallistic(1.0);
        reset();
        return true;
    }

    void check(const char *name, bool ok, const QString &detail = {})
    {
        line(QStringLiteral("# check %1: %2 %3").arg(name, ok ? "OK" : "FAIL", detail));
    }

    bool gestures()
    {
        using A = FlutterScroller::Activity;
        using T = FlutterScroller::Touch;
        const double dt = 1000.0 / 120;
        const bool edgeBefore = s->m_edgeEnabled;
        const bool tapBefore = s->m_tapEnabled;
        s->m_tapEnabled = true; // arena checks with tappable rows, also on the detail page

        // tap on a row
        setRel(1000);
        s->pointerDown(QPointF(200, 400), 0);
        s->pointerUp(QPointF(200, 400), 80);
        check("tap", s->m_testTaps == 1 && rel() == 1000 && s->m_activity == A::Idle);

        // 10 lp is within the slop: still a tap, nothing scrolls
        setRel(1000);
        s->pointerDown(QPointF(200, 400), 0);
        for (int i = 1; i <= 2; ++i)
            s->pointerMove(QPointF(200, 400 - 5 * i), i * dt);
        s->pointerUp(QPointF(200, 390), 3 * dt);
        check("move 10 lp is a tap", s->m_testTaps == 1 && rel() == 1000);

        // 19 lp vertically: the drag wins, the travel is dropped, no tap
        setRel(1000);
        s->pointerDown(QPointF(200, 400), 0);
        s->pointerMove(QPointF(200, 381), dt);
        const bool dragging = s->m_touch.state == T::Dragging && rel() == 1000;
        s->pointerMove(QPointF(200, 371), 2 * dt);
        s->pointerUp(QPointF(200, 371), 2 * dt + 50);
        check("move 19 lp starts the drag", dragging && s->m_testTaps == 0 && rel() > 1000,
              QStringLiteral("pixels %1").arg(num(rel())));

        // diagonal 15/12 (distance 19.2): the tap gives up, the drag is left and wins
        setRel(1000);
        s->pointerDown(QPointF(200, 400), 0);
        s->pointerMove(QPointF(215, 388), dt);
        check("diagonal 15/12 starts the drag", s->m_touch.state == T::Dragging && s->m_testTaps == 0);
        s->pointerCancel(dt);

        // a touch during a fling stops it and opens nothing; the drag starts at once
        // (1200 lp/s from 100 stays in range, also on the short detail page)
        setRel(100);
        swipe(600, { 0, dt, 2 * dt, 3 * dt, 4 * dt, 5 * dt, 6 * dt }, { 0, -10, -20, -30, -40, -50, -60 }, 0, false);
        const bool flinging = s->m_activity == A::Ballistic && s->m_ignorePointer;
        for (int n = 0; n <= 12; ++n)
            s->frameTick(n * dt);
        s->pointerDown(QPointF(200, 400), 1000);
        const double stoppedAt = rel();
        const bool atDown = s->m_touch.state == T::Dragging;
        s->pointerUp(QPointF(200, 400), 1030);
        check("touch during fling: stops, no tap", flinging && atDown && s->m_testTaps == 0
                  && s->m_activity == A::Idle && rel() == stoppedAt);

        // released out of range the spring does not ignore pointers: a tap goes through
        setRel(-120);
        s->goBallistic(0);
        for (int n = 0; n <= 6; ++n)
            s->frameTick(n * dt);
        s->pointerDown(QPointF(200, 400), 2000);
        const bool held = s->m_activity == A::Hold;
        s->pointerUp(QPointF(200, 400), 2040);
        check("tap during spring back", held && s->m_testTaps == 1 && s->m_activity == A::Ballistic);

        // no tappable content (detail page): the drag starts at touch down
        s->m_tapEnabled = false;
        setRel(1000);
        s->pointerDown(QPointF(200, 400), 0);
        check("no tap target: drag at down", s->m_touch.state == T::Dragging);
        s->pointerCancel(0);
        s->m_tapEnabled = true;

        // edge gesture: horizontal 19 lp from the left strip wins, nothing scrolls
        s->m_edgeEnabled = true;
        setRel(1000);
        s->pointerDown(QPointF(10, 400), 0);
        s->pointerMove(QPointF(20, 401), dt);
        s->pointerMove(QPointF(29, 402), 2 * dt);
        const bool edge = s->m_touch.state == T::Edge && s->m_testEdgeStarts == 1;
        s->pointerMove(QPointF(80, 440), 3 * dt);
        s->pointerUp(QPointF(80, 440), 4 * dt);
        check("edge: horizontal wins", edge && rel() == 1000 && s->m_testTaps == 0
                  && s->m_activity == A::Idle);

        // edge strip, vertical 19 lp first: scrolling wins
        setRel(1000);
        s->pointerDown(QPointF(10, 400), 0);
        s->pointerMove(QPointF(12, 381), dt);
        check("edge: vertical wins", s->m_touch.state == T::Dragging && s->m_testEdgeStarts == 0);
        s->pointerCancel(dt);

        // edge strip, diagonal 15/12: the tap leaves, but the edge drag keeps the arena open
        setRel(1000);
        s->pointerDown(QPointF(10, 400), 0);
        s->pointerMove(QPointF(25, 388), dt);
        check("edge: diagonal stays undecided", s->m_touch.state == T::Possible && !s->m_touch.tap);
        s->pointerCancel(dt);

        // outside the strip the edge drag is not in the arena
        setRel(1000);
        s->pointerDown(QPointF(100, 400), 0);
        s->pointerMove(QPointF(125, 400), dt);
        check("edge: outside the strip", s->m_touch.state == T::Dragging && s->m_testEdgeStarts == 0);
        s->pointerCancel(dt);

        // both pass the slop with one move (19/19): the edge drag joined first and wins
        setRel(1000);
        s->pointerDown(QPointF(10, 400), 0);
        s->pointerMove(QPointF(29, 381), dt);
        check("edge: tie goes to the edge drag", s->m_touch.state == T::Edge && s->m_testEdgeStarts == 1
                  && rel() == 1000);
        s->pointerCancel(dt);

        // the route ignores pointers: outside the strip the touch is not taken (and a fling
        // goes on); in the strip the edge drag is alone and wins at touch down
        s->m_testEdgeStarts = 0;
        setRel(100);
        s->goBallistic(1200);
        s->m_contentIgnored = true;
        const bool passed = !s->pointerDown(QPointF(100, 400), 0) && s->m_touch.state == T::None
                && s->m_activity == A::Ballistic;
        const bool atDownEdge = s->pointerDown(QPointF(10, 400), 0) && s->m_touch.state == T::Edge
                && s->m_testEdgeStarts == 1 && s->m_activity == A::Ballistic;
        s->pointerCancel(0);
        s->m_contentIgnored = false;
        check("ignored route: only the edge strip", passed && atDownEdge);
        s->m_edgeEnabled = edgeBefore;
        s->m_tapEnabled = tapBefore;

        // bar insets change (topMargin): the position relative to the content start stays,
        // also when the margin shrinks and Flickable clamps contentY first (breaks the binding)
        if (s->m_hasMargins) {
            const double top = s->m_topMargin.read(s->m_target).toDouble();
            bool same = true;
            for (const double start : { 0.0, 500.0 }) {
                setRel(start);
                for (const double t : { top + 100, top, top - 50, top }) {
                    s->m_topMargin.write(s->m_target, t);
                    same &= std::abs(s->pixels() - s->minExtent() - start) < 1e-9;
                }
            }
            check("top margin change keeps the position", same);
        }

        reset();
        setRel(0);
        return true;
    }
public:
    // live-fling: a fling of 3000 lp/s from 1000 on the real frame clock (FrameClock,
    // sub-ms), logged per frame; writes the CSV and quits when the fling has ended
    static bool liveFling(FlutterScroller *s, double min, const QString &outPath)
    {
        auto *out = new QString(QStringLiteral("# scenario=live-fling min=0 max=%1 viewport=%2 dpr=%3 offset=%4\n"
                                               "# velocity=3000\n")
                                    .arg(s->maxExtent() - min).arg(s->height())
                                    .arg(s->window() ? s->window()->effectiveDevicePixelRatio() : 1.0).arg(min));
        s->setPixels(min + 1000);
        s->m_frameLog = [out, min](double t, double p) {
            *out += QString::number(t, 'g', 10) + ',' + QString::number(p - min, 'g', 10) + '\n';
        };
        s->goBallistic(3000);
        QObject::connect(s, &FlutterScroller::scrollingChanged, s, [s, out, outPath] {
            s->m_frameLog = {};
            QFile f(outPath);
            const bool ok = !outPath.isEmpty() && f.open(QIODevice::WriteOnly | QIODevice::Truncate);
            if (ok)
                f.write(out->toUtf8());
            else
                QTextStream(stdout) << *out;
            delete out;
            QCoreApplication::exit(0);
        }, Qt::SingleShotConnection);
        return true;
    }
};

bool FlutterScroller::runPhysicsTest(const QString &scenario, const QString &outPath)
{
    if (!m_target)
        return false;
    if (scenario == "live-fling") {
        m_touch = Touch();
        setActivity(Activity::Idle, false);
        return PhysicsTest::liveFling(this, minExtent(), outPath);
    }
    m_testMode = true;
    stopClock();
    m_testDpr = 0;
    for (const QString &arg : QCoreApplication::arguments())
        if (arg.startsWith("--physics-dpr="))
            m_testDpr = arg.section('=', 1).toDouble();
    const double startPixels = pixels();
    PhysicsTest test(this);
    const QStringList names = scenario == "all" ? PhysicsTest::scenarios() : QStringList { scenario };
    bool ok = true;
    for (const QString &name : names) {
        ok &= test.run(name);
        QString path = outPath;
        if (scenario == "all") {
            QDir().mkpath(outPath.isEmpty() ? "." : outPath);
            path = QDir(outPath.isEmpty() ? "." : outPath).filePath(name + ".csv");
        }
        if (path.isEmpty()) {
            QTextStream(stdout) << test.out;
            continue;
        }
        QFile f(path);
        if (!f.open(QIODevice::WriteOnly | QIODevice::Truncate)) {
            qWarning("physics test: cannot write %s", qPrintable(path));
            ok = false;
            continue;
        }
        f.write(test.out.toUtf8());
    }
    setPixels(startPixels);
    m_testMode = false;
    return ok;
}
