// Derived from Flutter (https://github.com/flutter/flutter): a C++ port of the behavior,
// constants and formulas of Flutter 3.41.7's its scroll gestures and gesture arena (drag start, slop,
// overscroll friction, fling).
// Copyright 2014 The Flutter Authors. All rights reserved. Used under the BSD 3-Clause
// License, see THIRD_PARTY_NOTICES.md. The Qt integration and all changes are part of this
// project (MIT, see LICENSE).

#pragma once

#include "flutterphysics.h"

#include <functional>
#include <QMetaProperty>
#include <QPointer>
#include <QQuickItem>
#include <QVariantList>
#include <QtQml/qqmlregistration.h>

// Scrolls a Flickable/ListView like Flutter's BouncingScrollPhysics on iOS (see
// flutterphysics.h). It sits as a transparent layer over `target` (reparented there),
// takes every touch, mouse and wheel event over it and sets the target's contentY; the
// target itself runs with interactive: false.
//
// Gestures follow Flutter's arena for a Scrollable: the vertical drag recognizer competes
// with a tap recognizer when the touch lands on a content child (`tapEnabled`) and, when
// `edgeGestureEnabled`, with a horizontal drag in the left `edgeGestureWidth` strip. Alone
// it wins at touch down; otherwise the 18 lp touch slop decides (DragStartBehavior.start:
// the slop distance is dropped). A touch down always stops a running fling (hold); while a
// fling that started in range runs, the content ignores taps like Flutter's IgnorePointer.
// When the edge drag and the vertical drag both pass the slop with the same move, the edge
// drag wins: its recognizer joined the arena first (the back gesture strip lies on top of
// the page) and so handles the move first.
//
// Flings run on the shared FrameClock (frameclock.h).
class FlutterScroller : public QQuickItem
{
    Q_OBJECT
    QML_ELEMENT
    Q_PROPERTY(QQuickItem *target READ target WRITE setTarget NOTIFY targetChanged)
    // content children are tappable: a touch on one competes with a tap; see tapped()
    Q_PROPERTY(bool tapEnabled MEMBER m_tapEnabled NOTIFY tapEnabledChanged)
    // a horizontal drag from the left edge competes with scrolling (back swipe); checked at
    // touch down like the enabledCallback of Flutter's back gesture detector. The strip lies
    // at the left edge of `edgeReference` (setEdgeGesture; else of this item) and takes
    // touches there even outside this item: while a page is still pushed in it is the
    // screen's edge (deliberate deviation from Flutter, see CupertinoNavigator). A touch in
    // the strip but outside this item has only the edge drag in its arena, which still
    // waits for the slop (a tap there does nothing).
    Q_PROPERTY(bool edgeGestureEnabled MEMBER m_edgeEnabled NOTIFY edgeGestureChanged)
    Q_PROPERTY(qreal edgeGestureWidth MEMBER m_edgeWidth NOTIFY edgeGestureChanged)
    Q_PROPERTY(bool edgeDragging READ edgeDragging NOTIFY edgeDraggingChanged)
    // the page's route ignores pointers (ModalRoute's IgnorePointer while it is popped or a
    // back gesture runs): new touches pass through to what lies below, except one in the
    // edge strip while edgeGestureEnabled, which the edge drag then wins at once (the strip
    // lies outside the IgnorePointer and is alone in the arena). Running touches go on.
    Q_PROPERTY(bool contentIgnored READ contentIgnored WRITE setContentIgnored NOTIFY contentIgnoredChanged)
    // horizontal offset of the touch layer within the target: the navigator moves the page
    // by the parallax but not its touch area (SlideTransition with transformHitTests: false)
    Q_PROPERTY(qreal hitShift READ hitShift WRITE setHitShift NOTIFY hitShiftChanged)
    Q_PROPERTY(bool scrolling READ scrolling NOTIFY scrollingChanged)

public:
    explicit FlutterScroller(QQuickItem *parent = nullptr);
    ~FlutterScroller() override;

    QQuickItem *target() const { return m_target; }
    void setTarget(QQuickItem *target);
    bool edgeDragging() const { return m_touch.state == Touch::Edge; }
    bool scrolling() const { return m_activity == Activity::Drag || m_activity == Activity::Ballistic; }
    bool contentIgnored() const { return m_contentIgnored; }
    void setContentIgnored(bool ignored);
    qreal hitShift() const { return m_hitShift; }
    void setHitShift(qreal shift);
    // reference: the item whose left edge the strip lies at (nullptr: this item)
    void setEdgeGesture(bool enabled, qreal width, QQuickItem *reference = nullptr);
    // also true in the edge strip while it is enabled (see edgeGestureEnabled)
    bool contains(const QPointF &point) const override;
    // ends the current touch as canceled (e.g. the page's tab is hidden) and drops the grab
    void cancelTouch();

    // the touch sequence after unpacking the Qt event; positions in this item's
    // coordinates, timestamps in ms (the test mode calls these directly). pointerDown
    // returns false if the touch is not taken (contentIgnored), so it may go further down.
    bool pointerDown(QPointF pos, double timestamp);
    void pointerMove(QPointF pos, double timestamp);
    void pointerUp(QPointF pos, double timestamp);
    void pointerCancel(double timestamp);
    // one animation frame; frameTime in ms on any fixed origin (sub-ms from FrameClock)
    void frameTick(double frameTime);

    // test mode: runs a scenario and writes CSV (see physicstest.cpp)
    Q_INVOKABLE bool runPhysicsTest(const QString &scenario, const QString &outPath);
    // --demo (Main.qml): a fling of `velocity` lp/s (positive scrolls down), as if a finger
    // had just let go; ignored while a finger is down
    Q_INVOKABLE void fling(double velocity);
    // samples since touch down as [{t, x, y}] (window coordinates, down and moves, not the
    // up; the last 64), for the back swipe's velocity tracker
    Q_INVOKABLE QVariantList edgeSamples() const { return m_touch.samples; }

signals:
    void targetChanged();
    void tapEnabledChanged();
    void edgeGestureChanged();
    void edgeDraggingChanged();
    void contentIgnoredChanged();
    void hitShiftChanged();
    void scrollingChanged();
    // a tap that won: x, y in the target's content coordinates (ListView.itemAt)
    void tapped(qreal x, qreal y);
    // horizontal edge drag won the arena; x, y in window (scene) coordinates, since the
    // page moves during a back swipe; timestamp in ms. Later moves come as
    // edgeDragUpdated, the end as edgeDragEnded (finger up) or edgeDragCanceled.
    void edgeDragStarted(qreal x, qreal y, qreal timestamp);
    void edgeDragUpdated(qreal x, qreal y, qreal timestamp);
    void edgeDragEnded(qreal x, qreal y, qreal timestamp);
    void edgeDragCanceled();

protected:
    void touchEvent(QTouchEvent *event) override;
    void touchUngrabEvent() override;
    void mousePressEvent(QMouseEvent *event) override;
    void mouseMoveEvent(QMouseEvent *event) override;
    void mouseReleaseEvent(QMouseEvent *event) override;
    void mouseUngrabEvent() override;
    void wheelEvent(QWheelEvent *event) override;

private slots:
    void onContentYChanged();
    void onTopMarginChanged();
    void onDimensionsChanged();

private:
    friend class PhysicsTest;
    friend class RouteTest;
    enum class Activity { Idle, Hold, Drag, Ballistic };

    // scroll position (ScrollPosition): contentY of the target and its range
    double pixels() const;
    void setPixels(double pixels);
    double minExtent() const;
    double maxExtent() const;
    double viewport() const;
    double devicePixelRatio() const;

    void setActivity(Activity activity, bool ignorePointer);
    void hold();
    void startDrag(double timestamp);
    void endDrag(double timestamp);
    // ScrollPositionWithSingleContext.goBallistic; startFrame: frame time the simulation
    // starts at when started from inside a frame, NaN for the next frame
    void goBallistic(double velocity, double startFrame = qQNaN());
    void rejectTouch();
    void startEdgeDrag(QPointF scene, double timestamp);
    void addSample(QPointF scene, double timestamp);
    void syncSize();
    bool inEdgeStrip(QPointF pos) const;

    QPointer<QQuickItem> m_target;
    QQuickItem *m_content = nullptr;
    QMetaProperty m_contentY, m_originY, m_contentHeight, m_topMargin, m_bottomMargin;
    bool m_hasMargins = false;
    double m_lastTopMargin = 0;
    double m_lastContentY = 0; // before a top margin change (Flickable clamps contentY first)
    bool m_tapEnabled = false;
    bool m_edgeEnabled = false;
    qreal m_edgeWidth = 20;
    QPointer<QQuickItem> m_edgeReference;
    QQuickItem *m_edgeCatcher = nullptr;
    bool m_contentIgnored = false;
    qreal m_hitShift = 0;

    Activity m_activity = Activity::Idle;
    bool m_ignorePointer = false;        // ScrollActivity.shouldIgnorePointer
    std::optional<flutter::BouncingScrollSimulation> m_sim;
    double m_simStart = qQNaN();         // frame time of t = 0
    double m_simLastT = 0;               // last ticked simulation time (s)
    double m_heldVelocity = 0;           // _heldPreviousVelocity
    std::optional<flutter::ScrollDragController> m_drag;
    flutter::IOSVelocityTracker m_tracker;

    struct Touch {
        enum State { None, Possible, Dragging, Edge, Done } state = None;
        int id = -1;
        QPointF down;                      // this item's coordinates (the tapped row)
        QPointF downScene, lastScene;      // window coordinates: the page may move (a push)
        double lastTimestamp = 0;
        double pendingX = 0, pendingY = 0; // movement before the arena decided
        bool tap = false, edge = false;    // competing recognizers still in the arena
        bool stripOnly = false;            // in the edge strip outside this item: edge drag only
        QVariantList samples;
    } m_touch;
    int m_mouseTouchId = -2;

    void startClock();
    void stopClock();
    bool m_testMode = false;
    double m_testDpr = 0; // test mode: --physics-dpr=<x> instead of the screen's
    std::function<void(double, double)> m_frameLog; // live-fling: (t ms, pixels) per frame
    int m_testTaps = 0;
    int m_testEdgeStarts = 0;
};
