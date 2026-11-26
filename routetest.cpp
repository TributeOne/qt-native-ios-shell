// Test mode (--route-test=<scenario|all> [--route-out=<file or directory>], best with
// --native-stub): drives the app's own functions (openSong, goBack in Main.qml), real
// QTouchEvents sent to the window (Qt's delivery, the page's FlutterScroller, its gesture
// arena) and the navigators' frameTick() on a fixed 1 ms grid, and reads back the real item
// positions: the pages' x in the navigator, the barrier's and the shadow's colour alpha.
// tools/compare_route.py checks the CSVs against tools/flutter_ref.py route/backswipe.
//
// CSV: comment lines "# key=value ..." (width, samples, decision, native call counts),
// "# check name: OK|FAIL" lines, then "t_ms,controller,top_x,bottom_x,shadow_alpha,barrier_alpha".
// A back swipe has two blocks: one row per touch move ("# drag", t = ms since touch down),
// then one row per frame after the release ("# release", t = ms since the first frame).
#include "cupertinonavigator.h"
#include "flutterscroller.h"
#include "nativechrome.h"

#include <QColor>
#include <QCoreApplication>
#include <QDir>
#include <QElapsedTimer>
#include <QFile>
#include <QPointingDevice>
#include <QQmlEngine>
#include <QQuickWindow>
#include <QTextStream>
#include <QTimer>
#include <QTouchEvent>

#include <memory>

using namespace flutter;

class RouteTest
{
public:
    explicit RouteTest(CupertinoNavigator *n) : n(n) {}

    static QStringList scenarios()
    {
        return { "push", "pop", "backswipe-complete", "backswipe-cancel", "decide-200-v500",
                 "decide-100-v0", "decide-300-v-500", "during-push-100-complete", "during-push-100-cancel",
                 "during-push-250-complete", "during-push-250-cancel", "logic" };
    }

    bool setUp()
    {
        w = n->window();
        if (!w)
            return false;
        chrome = qmlEngine(n)->singletonInstance<NativeChrome *>("NativeShell", "NativeChrome");
        navs.clear();
        for (CupertinoNavigator *nav : w->findChildren<CupertinoNavigator *>())
            navs.append(nav);
        std::sort(navs.begin(), navs.end(), [](auto *a, auto *b) { return a->m_tab < b->m_tab; });
        for (CupertinoNavigator *nav : navs) {
            nav->m_testMode = true; // frames come from here, not from the FrameClock
            nav->finish();
        }
        return chrome && navs.size() == 4;
    }

    void tearDown()
    {
        for (CupertinoNavigator *nav : navs) {
            nav->popToRoot();
            nav->m_testMode = false;
        }
    }

    bool run(const QString &name)
    {
        out.clear();
        reset();
        line(QStringLiteral("# scenario=%1 width=%2 native_stub=%3")
                 .arg(name, num(n->width())).arg(int(chrome->available())));
        if (name == "push")
            return pushPop(true);
        if (name == "pop")
            return pushPop(false);
        // slow drags (250 lp/s), position decides
        if (name == "backswipe-complete")
            return backswipe(swipe(2, 150), 8);
        if (name == "backswipe-cancel")
            return backswipe(swipe(2, 60), 8);
        // the selftest cases of flutter_ref.py at 500 lp/s
        if (name == "decide-200-v500")
            return backswipe(swipe(4, 50), 8);
        if (name == "decide-100-v0")
            return backswipe(swipe(4, 25), 50); // lifted after 50 ms: 40 ms rule, v = 0
        if (name == "decide-300-v-500") {
            QList<double> xs = swipe(4, 88);
            for (int i = 0; i < 13; ++i)
                xs << xs.last() - 4; // 104 ms to the left: the 100 ms window sees only that
            return backswipe(xs, 8);
        }
        // back swipe that grabs the page while it is pushed (deliberate deviation from
        // Flutter): the edge drag wins 100 or 250 ms after the push started
        if (name == "during-push-100-complete")
            return duringPush(100, 2, 30, 8); // 250 lp/s, the position (0.41) decides
        if (name == "during-push-100-cancel")
            return duringPush(100, 2, 3, 8);  // 0.53: cancel, the push ends in 350 ms
        if (name == "during-push-250-complete")
            return duringPush(250, 4, 12, 8); // 500 lp/s flick: pop
        if (name == "during-push-250-cancel")
            return duringPush(250, 2, 30, 8); // 0.80: cancel
        if (name == "logic")
            return logic();
        line("# unknown scenario");
        return false;
    }

    QString out;

private:
    using Route = CupertinoNavigator::Route;
    CupertinoNavigator *n;
    QQuickWindow *w = nullptr;
    NativeChrome *chrome = nullptr;
    QList<CupertinoNavigator *> navs;
    double now = 0;           // frame clock of the test, ms
    double touchBase = 100000;
    int pushes0 = 0, pops0 = 0;

    static QString num(double v) { return QString::number(v, 'g', 10); }
    void line(const QString &l) { out += l + '\n'; }
    void check(const QString &name, bool ok, const QString &detail = {})
    {
        line(QStringLiteral("# check %1: %2 %3").arg(name, ok ? "OK" : "FAIL", detail));
    }

    QObject *root() const { return w; }
    void call(const char *fn, const QVariant &a = {}, const QVariant &b = {})
    {
        if (b.isValid())
            QMetaObject::invokeMethod(root(), fn, Q_ARG(QVariant, a), Q_ARG(QVariant, b));
        else
            QMetaObject::invokeMethod(root(), fn, Q_ARG(QVariant, a));
    }
    void openSong(int i, bool immediate) { call("openSong", i, immediate); }
    void goBack(bool fromNative) { call("goBack", fromNative); }
    void setTab(int tab) { root()->setProperty("currentTab", tab); }

    int pushes() const { return chrome->testState().value("pushes").toInt() - pushes0; }
    int pops() const { return chrome->testState().value("pops").toInt() - pops0; }
    int stubDepth(int tab) const
    {
        const QVariantList d = chrome->testState().value("depths").toList();
        return tab < d.size() ? d[tab].toInt() : -1;
    }
    QString nativeInfo() const
    {
        return QStringLiteral("(pushes %1, pops %2, stub depths %3/%4, Qt depths %5/%6, routes %7, gestures %8)")
                .arg(pushes()).arg(pops()).arg(stubDepth(0)).arg(stubDepth(1))
                .arg(navs[0]->depth()).arg(navs[1]->depth()).arg(navs[0]->m_routes.size())
                .arg(navs[0]->m_userGestures);
    }

    // every navigator, one frame per ms
    void advance(double ms)
    {
        for (int k = 0; k < int(ms); ++k) {
            for (CupertinoNavigator *nav : navs)
                nav->frameTick(now);
            now += 1;
        }
    }

    // every stack back to its first page, the stub's too (like switchChrome in Main.qml)
    void reset()
    {
        setTab(n->m_tab);
        for (CupertinoNavigator *nav : navs)
            nav->popToRoot();
        if (chrome->enabled()) {
            chrome->setEnabled(false);
            chrome->setEnabled(true);
        }
        advance(1);
        baseline();
    }
    void baseline()
    {
        pushes0 = chrome->testState().value("pushes").toInt();
        pops0 = chrome->testState().value("pops").toInt();
    }

    // ---------------------------------------------------------------- reading items

    Route *top() const { return n->m_routes.empty() ? nullptr : n->m_routes.back().get(); }
    Route *first() const { return n->m_routes.empty() ? nullptr : n->m_routes.front().get(); }
    double x(const Route *r) const
    {
        return r->page->mapToScene(QPointF()).x() - n->mapToScene(QPointF()).x();
    }
    static double alphaOf(const QQuickItem *frame, const char *name)
    {
        const QObject *o = frame->findChild<QObject *>(name);
        return o ? o->property("color").value<QColor>().alphaF() : qQNaN();
    }
    void row(double t, const Route *topRoute, const Route *bottom)
    {
        line(QStringLiteral("%1,%2,%3,%4,%5,%6")
                 .arg(num(t), num(topRoute->controller.value()), num(x(topRoute)), num(x(bottom)),
                      num(alphaOf(topRoute->frame, "shadowStop")), num(alphaOf(topRoute->frame, "barrier"))));
    }

    // ---------------------------------------------------------------- touches

    void touch(QEvent::Type type, QEventPoint::State state, QPointF scene)
    {
        static QPointingDevice device("route-test touch", 4712, QInputDevice::DeviceType::TouchScreen,
                                      QPointingDevice::PointerType::Finger,
                                      QInputDevice::Capability::Position, 1, 0);
        QTouchEvent ev(type, &device, Qt::NoModifier, { QEventPoint(1, state, scene, w->mapToGlobal(scene)) });
        ev.setTimestamp(quint64(touchBase + now));
        QCoreApplication::sendEvent(w, &ev);
    }
    void press(QPointF p) { touch(QEvent::TouchBegin, QEventPoint::Pressed, p); }
    void move(QPointF p) { touch(QEvent::TouchUpdate, QEventPoint::Updated, p); }
    void release(QPointF p) { touch(QEvent::TouchEnd, QEventPoint::Released, p); }
    // a drag from the current finger position by dx, steps of `step` lp every 8 ms
    void drag(QPointF &p, double dx, double step)
    {
        const int n = int(std::round(std::abs(dx) / step));
        for (int i = 0; i < n; ++i) {
            advance(8);
            p.rx() += dx > 0 ? step : -step;
            move(p);
        }
    }
    void tap(QPointF p)
    {
        press(p);
        advance(5);
        release(p);
    }

    // x positions of a swipe from x = 5: the slop (5 or 10 moves) and then `moves` more
    static QList<double> swipe(double step, int moves)
    {
        QList<double> xs { 5 };
        const int slop = int(std::floor(kTouchSlop / step)) + 1;
        for (int i = 0; i < slop + moves; ++i)
            xs << xs.last() + step;
        return xs;
    }

    // ---------------------------------------------------------------- scenarios

    bool pushPop(bool push)
    {
        if (!push) {
            openSong(5, true);
            baseline();
        } else {
            openSong(5, false);
        }
        Route *t = top();
        Route *b = first();
        const int id = t->id;
        if (!push)
            goBack(false);
        line(QStringLiteral("# direction=%1").arg(push ? "forward" : "reverse"));
        line("t_ms,controller,top_x,bottom_x,shadow_alpha,barrier_alpha");
        int done = -1;
        for (int k = 0; k <= 2000; ++k) {
            for (CupertinoNavigator *nav : navs)
                nav->frameTick(now + k);
            if (!n->find(id)) { // finalized after the pop
                done = k;
                break;
            }
            row(k, t, b);
            if (t->controller.status() == AnimationStatus::Completed) {
                done = k;
                break;
            }
        }
        now += done + 1;
        line(QStringLiteral("# done_ms=%1").arg(done));
        if (push) {
            check("push: one native push, no pop", pushes() == 1 && pops() == 0, nativeInfo());
            check("push: covered page offstage", !b->frame->isVisible());
        } else {
            check("pop: one native pop", pushes() == 0 && pops() == 1 && stubDepth(0) == 0, nativeInfo());
            check("pop: page removed", n->m_routes.size() == 1 && n->depth() == 1);
        }
        return done > 0;
    }

    // a back swipe through real touch events: rows per move, release, rows per frame
    bool backswipe(const QList<double> &xs, double liftAfter)
    {
        openSong(5, true);
        advance(1);
        baseline();
        Route *t = top();
        Route *b = first();
        const int id = t->id;
        const double y = 400;
        QStringList samples;
        const double t0 = now;
        line("# drag");
        line("t_ms,controller,top_x,bottom_x,shadow_alpha,barrier_alpha");
        press(QPointF(xs[0], y));
        samples << QStringLiteral("0:%1").arg(num(xs[0]));
        const bool startedAtDown = n->userGestureInProgress();
        for (int i = 1; i < xs.size(); ++i) {
            advance(8);
            move(QPointF(xs[i], y));
            samples << QStringLiteral("%1:%2").arg(num(now - t0), num(xs[i]));
            row(now - t0, t, b);
        }
        const bool gesture = n->userGestureInProgress();
        const double releaseX = x(t);
        const double lastMove = now - t0;
        advance(liftAfter);
        release(QPointF(xs.last(), y));
        const bool popped = !n->find(id) || t->popping;
        line(QStringLiteral("# samples=%1 lift_ms=%2 release_x=%3 decision=%4")
                 .arg(samples.join(','), num(now - t0), num(releaseX), popped ? "complete" : "cancel"));
        line(QStringLiteral("# native_pops=%1 last_move_ms=%2").arg(pops()).arg(num(lastMove)));
        check("swipe: edge drag won, not at touch down", gesture && !startedAtDown);
        check(popped ? "complete: exactly one native pop at the decision" : "cancel: no native pop",
              pops() == (popped ? 1 : 0) && pushes() == 0, nativeInfo());
        line("# release");
        line("t_ms,controller,top_x,bottom_x,shadow_alpha,barrier_alpha");
        int done = -1;
        for (int k = 0; k <= 2000; ++k) {
            for (CupertinoNavigator *nav : navs)
                nav->frameTick(now + k);
            if (!n->find(id)) {
                done = k;
                break;
            }
            row(k, t, b);
            if (!t->controller.isAnimating()) {
                done = k;
                break;
            }
        }
        now += done + 1;
        line(QStringLiteral("# done_ms=%1").arg(done));
        check("after the release: gesture over, depth right", !n->userGestureInProgress()
                  && n->depth() == (popped ? 1 : 2) && int(n->m_routes.size()) == n->depth()
                  && stubDepth(0) == (popped ? 0 : 1), nativeInfo());
        return done > 0;
    }

    // a back swipe that grabs a page during its push: frames of the push (1 ms grid) with
    // the touch down and the slop moves in between, the accepting move at grabMs, then a
    // drag of `moves` steps every 8 ms and the release. CSV blocks: "# push" (t = ms since
    // the push), "# grab" (the state right after the accepting move), "# drag", "# release".
    bool duringPush(int grabMs, double step, int moves, double liftAfter)
    {
        baseline();
        openSong(5, false);
        Route *t = top();
        Route *b = first();
        const int id = t->id;
        const double y = 400;
        const QList<double> xs = swipe(step, moves);
        const int slopMoves = int(std::floor(kTouchSlop / step)) + 1;
        const int downMs = grabMs - 8 * slopMoves;
        QStringList samples;
        double t0 = 0;
        QString lastPushRow;
        double last[4] = {}, grabbed[4] = {};
        const auto state = [&](double *v) {
            v[0] = x(t);
            v[1] = x(b);
            v[2] = alphaOf(t->frame, "shadowStop");
            v[3] = alphaOf(t->frame, "barrier");
        };
        line("# push");
        line("t_ms,controller,top_x,bottom_x,shadow_alpha,barrier_alpha");
        double pushValue = 0;
        bool accepted = false;
        for (int k = 0; k <= grabMs; ++k) {
            for (CupertinoNavigator *nav : navs)
                nav->frameTick(now);
            row(k, t, b);
            state(last);
            pushValue = t->controller.value();
            if (k == downMs) {
                t0 = now;
                press(QPointF(xs[0], y));
                samples << QStringLiteral("0:%1").arg(num(xs[0]));
            } else if (k > downMs && (k - downMs) % 8 == 0) {
                const int i = (k - downMs) / 8;
                move(QPointF(xs[i], y));
                samples << QStringLiteral("%1:%2").arg(num(now - t0), num(xs[i]));
                accepted = n->userGestureInProgress();
                if (accepted != (k == grabMs))
                    break;
            }
            now += 1;
        }
        // the grab frame: what the next frame shows (nothing ticks for the grabbed route)
        line("# grab");
        line("t_ms,controller,top_x,bottom_x,shadow_alpha,barrier_alpha");
        row(grabMs, t, b);
        state(grabbed);
        double jumpLp = 0, jumpAlpha = 0;
        for (int i = 0; i < 4; ++i)
            (i < 2 ? jumpLp : jumpAlpha) = std::max(i < 2 ? jumpLp : jumpAlpha, std::abs(grabbed[i] - last[i]));
        const auto g = t->grab.value_or(Route::Grab { qQNaN(), qQNaN(), qQNaN(), qQNaN() });
        line(QStringLiteral("# push_value=%1 grab_value=%2 grab_secondary=%3 grab_shadow=%4 grab_barrier=%5 jump_lp=%6 jump_alpha=%7")
                 .arg(num(pushValue), num(g.value), num(g.secondary), num(g.shadow), num(g.barrier),
                      num(jumpLp), num(jumpAlpha)));
        check("during push: edge drag wins at the accepting move, the push stops",
              accepted && !t->controller.isAnimating() && t->grab.has_value());
        check("grab frame: no jump (slop dropped, so no finger travel counts)", jumpLp < 1e-9 && jumpAlpha < 1e-12,
              QStringLiteral("%1 lp, alpha %2").arg(num(jumpLp), num(jumpAlpha)));
        line("# drag");
        line("t_ms,controller,top_x,bottom_x,shadow_alpha,barrier_alpha");
        for (int i = slopMoves + 1; i < xs.size(); ++i) {
            advance(i == slopMoves + 1 ? 7 : 8); // the push loop already went 1 ms on
            move(QPointF(xs[i], y));
            samples << QStringLiteral("%1:%2").arg(num(now - t0), num(xs[i]));
            row(now - t0, t, b);
        }
        const double releaseX = x(t);
        const double releaseValue = t->controller.value();
        const double lastMove = now - t0;
        advance(liftAfter);
        release(QPointF(xs.last(), y));
        const bool popped = !n->find(id) || t->popping;
        line(QStringLiteral("# samples=%1 lift_ms=%2 release_x=%3 release_value=%4 decision=%5")
                 .arg(samples.join(','), num(now - t0), num(releaseX), num(releaseValue), popped ? "complete" : "cancel"));
        line(QStringLiteral("# native_pops=%1 last_move_ms=%2").arg(pops()).arg(num(lastMove)));
        check(popped ? "complete: exactly one native pop at the decision" : "cancel: no native pop",
              pops() == (popped ? 1 : 0) && pushes() == 1, nativeInfo());
        line("# release");
        line("t_ms,controller,top_x,bottom_x,shadow_alpha,barrier_alpha");
        int done = -1;
        for (int k = 0; k <= 2000; ++k) {
            for (CupertinoNavigator *nav : navs)
                nav->frameTick(now + k);
            if (!n->find(id)) {
                done = k;
                break;
            }
            row(k, t, b);
            if (!t->controller.isAnimating()) {
                done = k;
                break;
            }
        }
        now += done + 1;
        line(QStringLiteral("# done_ms=%1").arg(done));
        check("after the release: gesture over, depth right, grab dropped", !n->userGestureInProgress()
                  && n->depth() == (popped ? 1 : 2) && int(n->m_routes.size()) == n->depth()
                  && stubDepth(0) == (popped ? 0 : 1) && (popped || (!t->grab && t->controller.value() == 1.0
                  && t->controller.status() == AnimationStatus::Completed)), nativeInfo());
        return done > 0;
    }

    void settle()
    {
        advance(700);
    }

    bool logic()
    {
        CupertinoNavigator *a = navs[0];
        CupertinoNavigator *b = navs[1];
        const double y = 400;
        QPointF p;
        const auto routes = [](CupertinoNavigator *nav) { return int(nav->m_routes.size()); };
        const auto rootScroller = [&] { return a->m_routes.front()->scroller.data(); };
        bool ok = true;
        const auto c = [&](const QString &name, bool cond, const QString &detail = {}) {
            ok &= cond;
            check(name, cond, detail);
        };
        c("native stub active (--native-stub)", chrome->available() && chrome->enabled());

        // push: one native push. While it runs the edge strip is ON: deliberate deviation from
        // Flutter (popGestureEnabled waits for the completed push; user decision 2026-10-26).
        // A flick at 500 lp/s from the screen edge grabs the page and pops it.
        openSong(3, false);
        c("push: native push 1", pushes() == 1 && a->depth() == 2 && stubDepth(0) == 1, nativeInfo());
        advance(100);
        p = QPointF(5, y);
        press(p);
        drag(p, 40, 4);
        c("push running: back swipe grabs the page (deliberate deviation from Flutter)",
          a->userGestureInProgress() && !top()->controller.isAnimating() && top()->grab.has_value(),
          num(top()->controller.value()));
        release(p);
        c("push running: grabbed and flicked: one native pop", pops() == 1 && a->depth() == 1 && stubDepth(0) == 0,
          nativeInfo());
        settle();
        c("push running: grabbed page removed, gesture over", routes(a) == 1 && !a->userGestureInProgress());
        // a tap at the screen edge during the push does not grab (the slop), the push goes on
        baseline();
        openSong(3, false);
        advance(100);
        const double valueBefore = top()->controller.value();
        tap(QPointF(5, y));
        advance(1);
        c("push running: tap at the edge does not stop the push", !a->userGestureInProgress()
              && top()->controller.isAnimating() && top()->controller.value() > valueBefore,
          num(top()->controller.value()));
        // the barrier takes a tap on the uncovered part of the page below
        tap(QPointF(20, y));
        c("push running: barrier absorbs taps on the page below", pushes() == 1 && a->depth() == 2, nativeInfo());
        settle();
        c("push done: edge strip on, page below offstage",
          top()->controller.status() == AnimationStatus::Completed && top()->scroller->m_edgeEnabled
              && !a->m_routes.front()->frame->isVisible());

        // swipe and cancel: nothing native
        p = QPointF(5, y);
        press(p);
        drag(p, 80, 2);
        c("swipe: user gesture, pages linear", a->userGestureInProgress() && top()->scroller->m_contentIgnored
              && rootScroller()->m_contentIgnored);
        advance(8);
        release(p);
        c("swipe cancel: no native pop", pops() == 0 && a->depth() == 2, nativeInfo());
        settle();
        c("swipe cancel: back in place", top()->controller.value() == 1.0 && !a->userGestureInProgress());

        // swipe and complete: exactly one native pop, at the decision
        p = QPointF(5, y);
        press(p);
        drag(p, 300, 4);
        advance(60); // still: v = 0, the position decides
        release(p);
        c("swipe complete: one native pop at once", pops() == 1 && a->depth() == 1 && stubDepth(0) == 0, nativeInfo());
        // pages ignore touches while the drop animation runs (user gesture)
        advance(100);
        press(QPointF(200, y));
        const bool rootTook = rootScroller()->m_touch.state != FlutterScroller::Touch::None;
        advance(40);
        release(QPointF(200, y));
        c("drop animation: pages ignore touches", !rootTook && pushes() == 1, nativeInfo());
        settle();
        c("swipe complete: page removed, gesture over", routes(a) == 1 && !a->userGestureInProgress());

        // native back button: the stub pops itself and reports backRequested; no pop call
        openSong(4, true);
        chrome->testBackTap();
        c("native back: Qt pops, no native pop call", pops() == 1 && a->depth() == 1 && stubDepth(0) == 0
              && top()->popping, nativeInfo());
        settle();
        c("native back: page removed", routes(a) == 1);

        // double tap on the native back button
        openSong(1, true);
        openSong(2, true);
        chrome->testBackTap();
        chrome->testBackTap();
        c("native double back: two Qt pops", a->depth() == 1 && stubDepth(0) == 0 && pops() == 1, nativeInfo());
        settle();
        c("native double back: pages removed", routes(a) == 1);

        // double tap on the QML back button during the pop
        openSong(1, true);
        openSong(2, true);
        goBack(false);
        advance(30);
        goBack(false);
        c("QML double back: two pops, two native pops", a->depth() == 1 && stubDepth(0) == 0 && pops() == 3,
          nativeInfo());
        settle();
        c("QML double back: pages removed", routes(a) == 1);

        // during a pop the revealed page takes touches: a tap opens a song (push during pop)
        openSong(6, true);
        const int pushesBefore = pushes();
        goBack(false);
        advance(100);
        tap(QPointF(200, y));
        c("pop running: tap on the revealed list pushes", pushes() == pushesBefore + 1 && a->depth() == 2
              && stubDepth(0) == 1
              && routes(a) == 3, nativeInfo());
        settle();
        c("push during pop: popped page gone, page below follows the new one",
          routes(a) == 2 && a->m_routes.front()->secondary == top()->id
              && top()->controller.status() == AnimationStatus::Completed);
        goBack(false);
        settle();

        // tab switch while a push runs: it ends in the hidden tab
        openSong(9, false);
        advance(100);
        setTab(1);
        settle();
        c("tab switch during push", a->depth() == 2 && top()->controller.status() == AnimationStatus::Completed
              && b->depth() == 1 && stubDepth(0) == 1 && stubDepth(1) == 0, nativeInfo());
        setTab(0);

        // tab switch during a swipe: canceled, the position (0.3) decides: pop in tab 0
        p = QPointF(5, y);
        press(p);
        drag(p, 300, 4);
        const int popsBefore = pops();
        setTab(1);
        c("tab switch during swipe: pops tab 0 natively", pops() == popsBefore + 1 && a->depth() == 1
              && stubDepth(0) == 0 && stubDepth(1) == 0, nativeInfo());
        release(p);
        settle();
        c("tab switch during swipe: settled", routes(a) == 1 && !a->userGestureInProgress());
        setTab(0);

        // native back while swiping (its bar has popped itself): Qt waits for the swipe's end
        // (in Flutter the page's back button ignores touches during a swipe). Swipe canceled:
        // then the pending pop runs; no native pop call from Qt.
        openSong(4, true);
        const int popsMid = pops();
        p = QPointF(5, y);
        press(p);
        drag(p, 100, 2);
        chrome->testBackTap();
        const bool waited = !top()->popping && a->depth() == 2 && stubDepth(0) == 0;
        drag(p, 20, 2);
        advance(8);
        release(p);
        const bool canceled = !top()->popping;
        advance(360); // the cancel animation ends, the pending pop starts
        const bool poppedAfter = a->depth() == 1;
        settle();
        c(QStringLiteral("native back during swipe, swipe canceled: pop afterwards (waited %1, canceled %2, popped %3)")
                  .arg(waited).arg(canceled).arg(poppedAfter),
          waited && canceled && poppedAfter && pops() == popsMid && routes(a) == 1 && stubDepth(0) == 0
              && !a->userGestureInProgress(), nativeInfo());

        // the same with a swipe that completes: its pop is the pending one, no native pop call
        openSong(4, true);
        p = QPointF(5, y);
        press(p);
        drag(p, 300, 4);
        chrome->testBackTap();
        advance(60);
        release(p);
        settle();
        c("native back during swipe, swipe completes: one pop in all", pops() == popsMid && routes(a) == 1
              && a->depth() == 1 && stubDepth(0) == 0 && !a->userGestureInProgress(), nativeInfo());

        // swipe right after the push completed (501 ms)
        openSong(2, false);
        advance(505);
        p = QPointF(5, y);
        press(p);
        drag(p, 300, 4);
        advance(60);
        release(p);
        settle();
        c("swipe right after push", routes(a) == 1 && stubDepth(0) == 0 && pops() == popsMid + 1, nativeInfo());

        // a second swipe on the page below while the first one's drop animation runs: that
        // page is not the first, its strip lies outside the IgnorePointer and is alone
        openSong(1, true);
        openSong(2, true);
        p = QPointF(5, y);
        press(p);
        drag(p, 300, 4);
        advance(60);
        release(p);
        advance(50);
        p = QPointF(5, y);
        press(p);
        const bool secondAtDown = a->m_userGestures == 2;
        drag(p, 300, 4);
        advance(60);
        release(p);
        settle();
        c("second swipe during the drop animation", secondAtDown && routes(a) == 1 && a->depth() == 1
              && stubDepth(0) == 0 && pops() == popsMid + 3 && !a->userGestureInProgress(), nativeInfo());

        line(QStringLiteral("# logic=%1").arg(ok ? "OK" : "FAIL"));
        return true;
    }
};

bool CupertinoNavigator::runRouteTest(const QString &scenario, const QString &outPath)
{
    RouteTest test(this);
    if (!test.setUp())
        return false;
    const QStringList names = scenario == "all" ? RouteTest::scenarios() : QStringList { scenario };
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
            qWarning("route test: cannot write %s", qPrintable(path));
            ok = false;
            continue;
        }
        f.write(test.out.toUtf8());
    }
    test.tearDown();
    return ok;
}

// --nav-loop-swipe (Main.qml): a back swipe in real time, the frames come from the real
// render loop and FrameClock (no test mode), so the frame log sees it like a finger's
void CupertinoNavigator::testBackSwipe(qreal distance, int durationMs)
{
    QQuickWindow *w = window();
    if (!w)
        return;
    static QPointingDevice device("nav-loop touch", 4713, QInputDevice::DeviceType::TouchScreen,
                                  QPointingDevice::PointerType::Finger,
                                  QInputDevice::Capability::Position, 1, 0);
    static QElapsedTimer clock;
    if (!clock.isValid())
        clock.start();
    const QPointer<QQuickWindow> win(w);
    const auto send = [win](QEvent::Type type, QEventPoint::State state, QPointF scene) {
        if (!win)
            return;
        QTouchEvent ev(type, &device, Qt::NoModifier, { QEventPoint(1, state, scene, win->mapToGlobal(scene)) });
        ev.setTimestamp(quint64(100000 + clock.elapsed())); // not 0: Qt takes 0 as unset
        QCoreApplication::sendEvent(win, &ev);
    };
    const qreal y = height() / 2;
    const int steps = std::max(1, durationMs / 8);
    const qreal startX = 5;
    send(QEvent::TouchBegin, QEventPoint::Pressed, QPointF(startX, y));
    auto *timer = new QTimer(this);
    timer->setTimerType(Qt::PreciseTimer);
    timer->setInterval(8);
    auto step = std::make_shared<int>(0);
    QObject::connect(timer, &QTimer::timeout, this, [=] {
        const int k = ++*step;
        const QPointF p(startX + distance * std::min(k, steps) / steps, y);
        if (k <= steps) {
            send(QEvent::TouchUpdate, QEventPoint::Updated, p);
        } else {
            send(QEvent::TouchEnd, QEventPoint::Released, p);
            timer->stop();
            timer->deleteLater();
        }
    });
    timer->start();
}
