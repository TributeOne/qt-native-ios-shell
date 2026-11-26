// Derived from Flutter (https://github.com/flutter/flutter): a C++ port of the behavior,
// constants and formulas of Flutter 3.41.7's Navigator with CupertinoPageRoute (push/pop transition,
// parallax, barrier, edge shadow, back swipe).
// Copyright 2014 The Flutter Authors. All rights reserved. Used under the BSD 3-Clause
// License, see THIRD_PARTY_NOTICES.md. The Qt integration and all changes are part of this
// project (MIT, see LICENSE).

#pragma once

#include "flutterroute.h"

#include <QColor>
#include <QPointer>
#include <QQuickItem>
#include <QVariantMap>
#include <QtQml/qqmlregistration.h>
#include <memory>
#include <optional>
#include <vector>

class FlutterScroller;
class QQmlComponent;

// A page stack that moves like Flutter 3.41.7's Navigator with CupertinoPageRoutes on iOS
// (docs/flutter-reference.md section 6; replaces StackView, whose transitions cannot follow a
// finger). Each page sits in a RouteFrame (RouteFrame.qml: modal barrier, opaque page
// background, edge shadow); this class runs one AnimationController per route on the shared
// FrameClock and writes the positions every frame:
//
// - push: the new page comes in with fastEaseInToSlowEaseOut, the page below moves to -1/3
//   of the width with linearToEaseOut, 500 ms; pop runs the controller back with the flipped
//   curve and easeInToLinear. Curve directions stay latched like CurvedAnimation's.
// - barrier Color(0x18000000) with Curves.ease over the page below, edge shadow 0x04000000
//   to transparent over 5 % of the width, outside the left edge of the moving page.
// - back swipe from the left edge strip (edgeWidth) of the top page, through the page's
//   FlutterScroller (its gesture arena): while a user gesture runs every position is linear
//   in the controller value; on release the LSQ velocity (widths per second, fling from 1.0)
//   or the position (> 0.5) decides, then 350 ms of fastEaseInToSlowEaseOut on the value.
// - the routes below a pushed route follow its animation as their secondary animation,
//   with Flutter's announcements (didChangeNext/didPopNext) and train hopping when a push
//   meets a running pop.
// - pointers like ModalRoute: a route ignores them while it is popped (status reverse) and
//   while any user gesture runs; its barrier absorbs them while the route is pushed or shown;
//   the edge strip works only on a route that is not the first and whose animation is done,
//   or (deliberate deviation, below) that is being pushed.
//
// Deliberate deviation from Flutter (user decision 2026-10-26, like native iOS): the back
// swipe also starts while a route is still being pushed (Flutter's popGestureEnabled
// refuses it until the animation completed, widgets/routes.dart:1913). The strip then lies
// at the navigator's (screen's) left edge, where the page has not arrived yet. When the
// edge drag wins, the push stops and the controller jumps to the top page's visible curve
// value (fastEaseInToSlowEaseOut(v)), so the top page stays where it is and from then on
// moves linearly as in any back swipe. The page below, the shadow and the barrier showed
// their own curves (linearToEaseOut, ease) of v; each of them is mapped from the controller
// value piecewise linearly through (0, 0), (grab value, its visible value), (1, 1), so
// nothing jumps in the grab frame, all of them follow the finger and they meet Flutter's
// linear values at both ends. Release, decision and the 350 ms drop are Flutter's.
//
// The page component may declare `property FlutterScroller scroller` (the back swipe and the
// pointer rules go through it). popped routes stay visible until their animation ends.
class CupertinoNavigator : public QQuickItem
{
    Q_OBJECT
    QML_ELEMENT
    Q_PROPERTY(QQmlComponent *initialPage READ initialPage WRITE setInitialPage NOTIFY initialPageChanged)
    Q_PROPERTY(QVariantMap initialProperties MEMBER m_initialProperties NOTIFY initialPageChanged)
    // background of every page (Flutter's pages are opaque, the QML pages are not)
    Q_PROPERTY(QColor pageColor MEMBER m_pageColor NOTIFY pageColorChanged)
    // width of the back swipe strip: max(20, left safe area) in Flutter
    Q_PROPERTY(qreal edgeWidth MEMBER m_edgeWidth NOTIFY edgeWidthChanged)
    // number of present routes (popping ones not counted) and the top one's page
    Q_PROPERTY(int depth READ depth NOTIFY depthChanged)
    Q_PROPERTY(QQuickItem *currentItem READ currentItem NOTIFY currentItemChanged)
    // Navigator.userGestureInProgress: a back swipe or its release animation runs
    Q_PROPERTY(bool userGestureInProgress READ userGestureInProgress NOTIFY userGestureInProgressChanged)
    Q_PROPERTY(int tab MEMBER m_tab NOTIFY tabChanged)
    // test hook (--route-freeze): transitions stop at this many ms after their first frame
    Q_PROPERTY(qreal freezeAt MEMBER m_freezeAt NOTIFY freezeAtChanged)

public:
    explicit CupertinoNavigator(QQuickItem *parent = nullptr);
    ~CupertinoNavigator() override;

    QQmlComponent *initialPage() const { return m_initialPage; }
    void setInitialPage(QQmlComponent *page);
    int depth() const;
    QQuickItem *currentItem() const;
    bool userGestureInProgress() const { return m_userGestures > 0; }

    // Navigator.push; immediate = like an initial route (didAdd, no animation)
    Q_INVOKABLE QQuickItem *push(QQmlComponent *page, const QVariantMap &properties = {}, bool immediate = false);
    // Navigator.pop of the top present route; false if it is the first one
    Q_INVOKABLE bool pop();
    // drops every route above the first at once
    Q_INVOKABLE void popToRoot();

    // test mode: runs a scenario and writes CSV (see routetest.cpp)
    Q_INVOKABLE bool runRouteTest(const QString &scenario, const QString &outPath);
    // test hook (--nav-loop-swipe): a back swipe on the top page through real QTouchEvents
    // in real time (routetest.cpp): down at x = 5, moves every 8 ms over `distance` lp in
    // `durationMs`, then up. Asynchronous; returns at once.
    Q_INVOKABLE void testBackSwipe(qreal distance = 260, int durationMs = 250);

    // one frame on the given time (ms); the FrameClock calls this, the test mode directly
    void frameTick(double frameTime);

    // --chrome-trace (screenprobe_ios.mm): x of the top route's page (incl. a popping one) as
    // the last layout wrote it; read on the render thread while the GUI thread waits in sync
    double tracePageX() const { return m_tracePageX; }

signals:
    void initialPageChanged();
    void pageColorChanged();
    void edgeWidthChanged();
    void depthChanged();
    void currentItemChanged();
    void userGestureInProgressChanged();
    void tabChanged();
    void freezeAtChanged();
    // the back swipe decided to pop the route (navigator.pop in dragEnd); QML pops the
    // native navigation bar here. Not emitted for pop().
    void gesturePopped();
    // after each change, for the native navigation bar (NativeChrome.setTransition): x of
    // the top route's page (incl. a popping one) and of the present route's page below it,
    // as fractions of the width; the number of routes incl. popping ones; whether any
    // route animates or a user gesture runs
    void transitionChanged(qreal top, qreal below, int routes, bool running);

protected:
    void componentComplete() override;
    void geometryChange(const QRectF &newGeometry, const QRectF &oldGeometry) override;
    void itemChange(ItemChange change, const ItemChangeData &value) override;

private:
    friend class RouteTest;
    using Status = flutter::AnimationStatus;

    struct Route {
        int id = 0;
        QQuickItem *frame = nullptr;
        QQuickItem *page = nullptr;
        QPointer<FlutterScroller> scroller;
        flutter::AnimationController controller;
        double tickerStart = qQNaN();  // frame time of t = 0, NaN = the next frame
        int tickerSerial = 0;          // controller.simulationSerial() the ticker started for
        bool popping = false;          // popped, waiting for the animation (not present)
        bool removed = false;          // finalized
        // secondary animation: the route whose controller it follows (-1: dismissed), and
        // while train hopping the route it hops on to
        int secondary = -1;
        int hopNext = -1;
        bool hopMaximize = false;
        int lastAnnouncedNext = -2;        // -2: nothing announced yet
        int lastAnnouncedPoppedNext = -3;
        // CurvedAnimation directions of the primary and the secondary curves
        std::optional<Status> primaryLatch, secondaryLatch;
        // back swipe
        bool gesture = false;
        double gestureX = 0;
        bool stopGestureOnStatus = false;
        // a back swipe that grabbed the route during its push: the controller value and the
        // visible values at that moment (fractions of the page below, the shadow, and the
        // barrier's ease argument); kept until the swipe and its drop animation end
        struct Grab {
            double value, secondary, shadow, barrier;
        };
        std::optional<Grab> grab;
    };
    // what a route shows: primary/secondary position and shadow fractions, barrier argument
    struct Visible {
        double primary, secondary, shadow, barrier;
    };

    Route *find(int id) const;
    Route *topPresent() const;
    Route *presentBelow(const Route *r) const;
    bool isFirst(const Route *r) const;
    bool linear() const { return m_userGestures > 0; }
    double trainValue(int id) const;
    Status trainStatus(int id) const;

    Route *createRoute(QQmlComponent *page, const QVariantMap &properties);
    void popRoute(Route *r);
    void finalize(Route *r);
    void announce();
    void updateSecondary(Route *q, int next);
    void setSecondary(Route *q, int id);
    void checkHops();
    void onStatus(int id, Status status);
    void didStartUserGesture();
    void didStopUserGesture();
    void relatch();

    void onEdgeStart(int id, qreal x);
    void onEdgeUpdate(int id, qreal x);
    void onEdgeEnd(int id, qreal timestamp);
    void dragEnd(Route *r, double velocity);

    Visible visible(const Route *r) const;
    bool pushGrabbable(const Route *r) const;

    bool inFrame() const;
    void armTickers();
    // after every operation: drop finalized routes, write the positions, update the
    // properties and the clock subscription
    void finish();
    void layout();

    QQmlComponent *m_initialPage = nullptr;
    QVariantMap m_initialProperties;
    QQmlComponent *m_frameComponent = nullptr;
    QColor m_pageColor = Qt::black;
    qreal m_edgeWidth = flutter::kBackGestureWidth;
    int m_tab = 0;
    qreal m_freezeAt = -1;
    std::vector<std::unique_ptr<Route>> m_routes;
    int m_nextId = 1;
    int m_userGestures = 0;
    int m_lastDepth = 0;
    QQuickItem *m_lastCurrent = nullptr;
    bool m_lastGesture = false;
    bool m_completed = false;

    bool m_testMode = false;
    bool m_inTick = false;
    double m_frameTime = 0;
    double m_tracePageX = 0;
    // transitionChanged: the values last emitted (routes -1: nothing yet)
    struct Transition {
        double top = 0, below = 0;
        int routes = -1;
        bool running = false;
    };
    Transition m_transition;
};
