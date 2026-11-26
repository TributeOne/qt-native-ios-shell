// Derived from Flutter (https://github.com/flutter/flutter): a C++ port of the behavior,
// constants and formulas of Flutter 3.41.7's its scroll gestures and gesture arena (drag start, slop,
// overscroll friction, fling).
// Copyright 2014 The Flutter Authors. All rights reserved. Used under the BSD 3-Clause
// License, see THIRD_PARTY_NOTICES.md. The Qt integration and all changes are part of this
// project (MIT, see LICENSE).

#include "flutterscroller.h"

#include "frameclock.h"
#include "framelog.h"

#include <QLineF>
#include <QQuickWindow>
#include <QTouchEvent>
#include <QWheelEvent>

using namespace flutter;

FlutterScroller::FlutterScroller(QQuickItem *parent) : QQuickItem(parent)
{
    setAcceptTouchEvents(true);
    setAcceptedMouseButtons(Qt::LeftButton);
}

FlutterScroller::~FlutterScroller()
{
    stopClock();
}

void FlutterScroller::startClock()
{
    if (!FrameClock::instance()->isSubscribed(this))
        FrameClock::instance()->subscribe(this, [this](double t) { frameTick(t); });
}

void FlutterScroller::stopClock()
{
    FrameClock::instance()->unsubscribe(this);
}

void FlutterScroller::setContentIgnored(bool ignored)
{
    if (ignored == m_contentIgnored)
        return;
    m_contentIgnored = ignored;
    emit contentIgnoredChanged();
}

void FlutterScroller::setHitShift(qreal shift)
{
    if (shift == m_hitShift)
        return;
    m_hitShift = shift;
    if (m_target)
        setX(shift);
    emit hitShiftChanged();
}

void FlutterScroller::setEdgeGesture(bool enabled, qreal width, QQuickItem *reference)
{
    if (enabled == m_edgeEnabled && width == m_edgeWidth && reference == m_edgeReference)
        return;
    m_edgeEnabled = enabled;
    m_edgeWidth = width;
    m_edgeReference = reference;
    // Qt Quick skips a subtree for a touch outside an item whose event handling children
    // all lie within its bounds (QQuickItemPrivate::effectivelyClipsEventHandlingChildren).
    // An empty child that accepts touches (and ignores them) and reaches far to the left
    // keeps the ancestors open for the strip; contains() decides.
    if (enabled && reference && !m_edgeCatcher) {
        m_edgeCatcher = new QQuickItem(this);
        m_edgeCatcher->setPosition(QPointF(-1e5, 0));
        m_edgeCatcher->setSize(QSizeF(1e5, 1));
        m_edgeCatcher->setAcceptTouchEvents(true);
    }
    if (m_edgeCatcher)
        m_edgeCatcher->setVisible(enabled && reference);
    emit edgeGestureChanged();
}

// pos in this item's coordinates; the strip spans the reference's height
bool FlutterScroller::inEdgeStrip(QPointF pos) const
{
    if (!m_edgeEnabled)
        return false;
    if (!m_edgeReference)
        return pos.x() < m_edgeWidth;
    const QPointF p = mapToItem(m_edgeReference, pos);
    return p.x() < m_edgeWidth && p.y() >= 0 && p.y() < m_edgeReference->height();
}

// Qt Quick hit-tests items outside their parents' bounds unless a parent clips, so the
// strip gets its touches even where the page has not slid in yet
bool FlutterScroller::contains(const QPointF &point) const
{
    return QQuickItem::contains(point) || (m_edgeReference && inEdgeStrip(point) && point.x() < 0);
}

void FlutterScroller::cancelTouch()
{
    if (m_touch.state == Touch::None)
        return;
    pointerCancel(m_touch.lastTimestamp);
    m_touch.state = Touch::None;
    setKeepTouchGrab(false);
    setKeepMouseGrab(false);
    ungrabTouchPoints();
    ungrabMouse();
}

void FlutterScroller::setTarget(QQuickItem *target)
{
    if (target == m_target)
        return;
    if (m_target)
        disconnect(m_target, nullptr, this, nullptr);
    m_target = target;
    m_content = nullptr;
    if (target) {
        const QMetaObject *mo = target->metaObject();
        const auto prop = [mo](const char *name) { return mo->property(mo->indexOfProperty(name)); };
        m_contentY = prop("contentY");
        m_originY = prop("originY");
        m_contentHeight = prop("contentHeight");
        m_topMargin = prop("topMargin");
        m_bottomMargin = prop("bottomMargin");
        m_hasMargins = m_topMargin.isValid() && m_bottomMargin.isValid();
        if (!m_contentY.isValid() || !m_originY.isValid() || !m_contentHeight.isValid())
            qWarning("FlutterScroller: target is not a Flickable");
        m_content = target->property("contentItem").value<QQuickItem *>();
        target->setProperty("interactive", false);
        // a layer over the content, not inside it
        setParentItem(target);
        setPosition(QPointF(m_hitShift, 0));
        setZ(1);
        connect(target, &QQuickItem::widthChanged, this, &FlutterScroller::syncSize);
        connect(target, &QQuickItem::heightChanged, this, &FlutterScroller::syncSize);
        syncSize();
        const QMetaObject &me = staticMetaObject;
        const QMetaMethod dims = me.method(me.indexOfSlot("onDimensionsChanged()"));
        for (const QMetaProperty &p : { m_contentHeight, m_bottomMargin })
            if (p.hasNotifySignal())
                connect(target, p.notifySignal(), this, dims);
        connect(target, &QQuickItem::heightChanged, this, &FlutterScroller::onDimensionsChanged);
        if (m_hasMargins && m_topMargin.hasNotifySignal() && m_contentY.hasNotifySignal()) {
            m_lastTopMargin = m_topMargin.read(target).toDouble();
            m_lastContentY = pixels();
            connect(target, m_contentY.notifySignal(), this, me.method(me.indexOfSlot("onContentYChanged()")));
            connect(target, m_topMargin.notifySignal(), this, me.method(me.indexOfSlot("onTopMarginChanged()")));
        }
    }
    emit targetChanged();
}

void FlutterScroller::syncSize()
{
    if (m_target)
        setSize(m_target->size());
}

// The top margin (bar insets) is part of the scrolled content in Flutter's terms (padding):
// keep the position relative to the content start, e.g. the top stays the top when the
// native bars report their insets after start.
void FlutterScroller::onContentYChanged()
{
    // a move from Flickable's own clamp to the new margin does not count
    if (m_topMargin.read(m_target).toDouble() == m_lastTopMargin)
        m_lastContentY = pixels();
}

void FlutterScroller::onTopMarginChanged()
{
    const double top = m_topMargin.read(m_target).toDouble();
    const double shift = top - m_lastTopMargin;
    m_lastTopMargin = top;
    if (shift != 0.0)
        setPixels(m_lastContentY - shift);
    m_lastContentY = pixels();
    onDimensionsChanged();
}

// IdleScrollActivity.applyNewDimensions: goBallistic(0), which springs back if out of range
void FlutterScroller::onDimensionsChanged()
{
    if (m_activity == Activity::Idle && !m_testMode && outOfRange(pixels(), minExtent(), maxExtent()))
        goBallistic(0.0);
}

// ---------------------------------------------------------------- scroll position

double FlutterScroller::pixels() const
{
    return m_target ? m_contentY.read(m_target).toDouble() : 0.0;
}

void FlutterScroller::setPixels(double pixels)
{
    if (m_target && pixels != this->pixels())
        m_contentY.write(m_target, pixels);
}

// contentY at the top and at the bottom of the content, margins included
double FlutterScroller::minExtent() const
{
    if (!m_target)
        return 0.0;
    return m_originY.read(m_target).toDouble() - (m_hasMargins ? m_topMargin.read(m_target).toDouble() : 0.0);
}

double FlutterScroller::maxExtent() const
{
    if (!m_target)
        return 0.0;
    const double end = m_originY.read(m_target).toDouble() + m_contentHeight.read(m_target).toDouble()
        + (m_hasMargins ? m_bottomMargin.read(m_target).toDouble() : 0.0) - viewport();
    return std::max(minExtent(), end); // short content: max = min, it still bounces
}

double FlutterScroller::viewport() const
{
    return m_target ? m_target->height() : 0.0;
}

double FlutterScroller::devicePixelRatio() const
{
    if (m_testMode && m_testDpr > 0)
        return m_testDpr;
    return window() ? window()->effectiveDevicePixelRatio() : 1.0;
}

// ---------------------------------------------------------------- activities

void FlutterScroller::setActivity(Activity activity, bool ignorePointer)
{
    const bool wasScrolling = scrolling();
    m_activity = activity;
    m_ignorePointer = ignorePointer;
    if (activity != Activity::Ballistic) {
        m_sim.reset();
        stopClock();
    }
    if (activity != Activity::Drag)
        m_drag.reset();
    if (wasScrolling != scrolling())
        emit scrollingChanged();
}

// ScrollPositionWithSingleContext.hold: stop where we are, remember the fling's velocity
void FlutterScroller::hold()
{
    const double velocity = m_activity == Activity::Ballistic && m_sim ? m_sim->dx(m_simLastT) : 0.0;
    setActivity(Activity::Hold, false);
    m_heldVelocity = velocity;
}

// the vertical drag recognizer won: ScrollPositionWithSingleContext.drag
void FlutterScroller::startDrag(double timestamp)
{
    const double carried = carriedMomentum(m_heldVelocity);
    m_heldVelocity = 0.0;
    m_touch.state = Touch::Dragging;
    m_touch.tap = m_touch.edge = false;
    setActivity(Activity::Drag, true); // touch drags ignore pointers (scroll_activity.dart:538)
    m_drag.emplace(timestamp, carried);
    setKeepTouchGrab(true);
    setKeepMouseGrab(true);
}

void FlutterScroller::endDrag(double timestamp)
{
    // DragGestureRecognizer._checkEnd, then ScrollDragController.end
    const VelocityEstimate estimate = m_tracker.estimate(timestamp);
    const double velocity = m_drag ? m_drag->endVelocity(-verticalFlingVelocity(estimate)) : 0.0;
    m_touch.state = Touch::None;
    setKeepTouchGrab(false);
    setKeepMouseGrab(false);
    goBallistic(velocity);
}

void FlutterScroller::goBallistic(double velocity, double startFrame)
{
    const double p = pixels(), lo = minExtent(), hi = maxExtent();
    // ScrollPosition.shouldIgnorePointer at this moment becomes the fling's flag
    const bool ignore = !outOfRange(p, lo, hi) && m_ignorePointer;
    auto sim = createBallisticSimulation(p, lo, hi, velocity, devicePixelRatio());
    if (!sim) {
        setActivity(Activity::Idle, false);
        return;
    }
    setActivity(Activity::Ballistic, ignore);
    m_sim = std::move(sim);
    // started inside a frame (another clock consumer): the Ticker takes that frame's time
    if (qIsNaN(startFrame) && !m_testMode && FrameClock::instance()->inFrame())
        startFrame = FrameClock::instance()->frameTime();
    m_simStart = startFrame;
    m_simLastT = 0.0;
    if (!m_testMode)
        startClock();
}

void FlutterScroller::fling(double velocity)
{
    if (m_touch.state == Touch::None)
        goBallistic(velocity);
}

// BallisticScrollActivity driven by AnimationController._tick: t is the time since the
// first frame; when done, goBallistic(0) starts a spring if still out of range
void FlutterScroller::frameTick(double frameTime)
{
    if (m_activity != Activity::Ballistic || !m_sim) {
        stopClock();
        return;
    }
    if (qIsNaN(m_simStart))
        m_simStart = frameTime;
    // Flutter's elapsed time is a Duration: whole microseconds
    const double elapsedUs = std::round((frameTime - m_simStart) * 1000.0);
    const double t = elapsedUs / 1e6;
    m_simLastT = t;
    FrameLog::note(FrameLog::Fling);
    setPixels(m_sim->x(t));
    if (m_frameLog)
        m_frameLog(elapsedUs / 1000.0, pixels());
    if (m_sim->isDone(t))
        goBallistic(0.0, frameTime); // started inside this frame: Ticker takes its time stamp
}

// ---------------------------------------------------------------- gesture arena

void FlutterScroller::addSample(QPointF scene, double timestamp)
{
    if (m_touch.samples.size() >= 64)
        m_touch.samples.removeFirst();
    m_touch.samples.append(QVariantMap { { "t", timestamp }, { "x", scene.x() }, { "y", scene.y() } });
}

bool FlutterScroller::pointerDown(QPointF pos, double timestamp)
{
    if (!m_target || m_touch.state != Touch::None)
        return false; // one finger at a time
    const bool inStrip = inEdgeStrip(pos);
    // the route ignores pointers: only the edge strip, which then is alone in the arena
    if (m_contentIgnored && !inStrip)
        return false;
    m_touch = Touch();
    m_touch.state = Touch::Possible;
    m_touch.down = pos;
    m_touch.lastTimestamp = timestamp;
    const QPointF scene = mapToScene(pos);
    m_touch.downScene = m_touch.lastScene = scene;
    addSample(scene, timestamp);
    if (inStrip && !QQuickItem::contains(pos)) {
        // the strip outside the page (a page still sliding in): the scrollable and its
        // rows are not under the finger, so no hold and no tap; the edge drag waits for
        // the slop, so a tap at the edge does not stop the push
        m_touch.stripOnly = true;
        m_touch.edge = true;
        return true;
    }
    if (m_contentIgnored) {
        // accepted at touch down, nothing to drop; the scrollable never saw the touch, so a
        // running fling goes on
        startEdgeDrag(scene, timestamp);
        return true;
    }
    // hit test: a tappable child joins the arena unless the content ignores pointers
    if (m_tapEnabled && !m_ignorePointer && m_content) {
        const QPointF c = mapToItem(m_content, pos);
        m_touch.tap = m_content->childAt(c.x(), c.y()) != nullptr;
    }
    m_touch.edge = inStrip;
    m_tracker.reset();
    m_tracker.addPosition(timestamp, pos.x(), pos.y());
    hold(); // onDown comes before the arena decides
    // alone in the arena: accepted at once, nothing to drop
    if (!m_touch.tap && !m_touch.edge)
        startDrag(timestamp);
    return true;
}

void FlutterScroller::startEdgeDrag(QPointF scene, double timestamp)
{
    m_touch.tap = false;
    m_touch.state = Touch::Edge;
    setKeepTouchGrab(true);
    setKeepMouseGrab(true);
    emit edgeDraggingChanged();
    if (m_testMode)
        ++m_testEdgeStarts; // the physics test drives the arena only, no navigator
    else
        emit edgeDragStarted(scene.x(), scene.y(), timestamp);
}

void FlutterScroller::pointerMove(QPointF pos, double timestamp)
{
    if (m_touch.state == Touch::None || m_touch.state == Touch::Done)
        return;
    m_touch.lastTimestamp = timestamp;
    // window coordinates: the page itself moves during a back swipe or a push (Flutter's
    // recognizers measure in global coordinates too)
    const QPointF scene = mapToScene(pos);
    const QPointF delta = scene - m_touch.lastScene;
    m_touch.lastScene = scene;
    addSample(scene, timestamp);
    switch (m_touch.state) {
    case Touch::None:
    case Touch::Done:
        return;
    case Touch::Edge:
        if (!m_testMode)
            emit edgeDragUpdated(scene.x(), scene.y(), timestamp);
        return;
    case Touch::Dragging: {
        m_tracker.addPosition(timestamp, pos.x(), pos.y());
        const double offset = m_drag ? m_drag->update(delta.y(), timestamp) : 0.0;
        if (offset != 0.0) {
            FrameLog::note(FrameLog::Drag);
            const double p = pixels();
            setPixels(p - applyPhysicsToUserOffset(p, minExtent(), maxExtent(), viewport(), offset));
        }
        return;
    }
    case Touch::Possible:
        break;
    }
    m_tracker.addPosition(timestamp, pos.x(), pos.y());
    m_touch.pendingX += delta.x();
    m_touch.pendingY += delta.y();
    // the tap (deepest, so first) gives up beyond the slop, measured as a distance
    if (m_touch.tap && QLineF(m_touch.downScene, scene).length() > kTouchSlop)
        m_touch.tap = false;
    // horizontal edge drag: first in the arena, so it wins a tie with the vertical drag;
    // DragStartBehavior.start, the travel so far is dropped
    if (m_touch.edge && std::abs(m_touch.pendingX) > kTouchSlop) {
        if (!m_touch.stripOnly)
            rejectTouch();
        startEdgeDrag(scene, timestamp);
        return;
    }
    // outside the page nothing else can take it: the edge drag gives up when the vertical
    // travel passes the slop first, then the touch only runs out
    if (m_touch.stripOnly) {
        if (std::abs(m_touch.pendingY) > kTouchSlop)
            m_touch.edge = false;
        return;
    }
    // vertical drag: only the vertical travel counts; or it is the last one left
    if (std::abs(m_touch.pendingY) > kTouchSlop || (!m_touch.tap && !m_touch.edge))
        startDrag(timestamp); // DragStartBehavior.start: the travel so far is dropped
}

void FlutterScroller::pointerUp(QPointF pos, double timestamp)
{
    switch (m_touch.state) {
    case Touch::None:
    case Touch::Done:
        return;
    case Touch::Dragging:
        endDrag(timestamp); // the up position is not a sample (monodrag.dart:654-667)
        return;
    case Touch::Edge: {
        const QPointF scene = mapToScene(pos);
        m_touch.state = Touch::None;
        setKeepTouchGrab(false);
        setKeepMouseGrab(false);
        emit edgeDraggingChanged();
        if (!m_testMode)
            emit edgeDragEnded(scene.x(), scene.y(), timestamp);
        return;
    }
    case Touch::Possible:
        break;
    }
    // the scroll drag gives up (hold canceled); a tap still in the arena wins
    const bool tap = m_touch.tap;
    rejectTouch();
    m_touch.state = Touch::None;
    if (tap && m_content) {
        const QPointF c = mapToItem(m_content, m_touch.down);
        if (m_testMode)
            ++m_testTaps;
        else
            emit tapped(c.x(), c.y());
    }
}

void FlutterScroller::pointerCancel(double timestamp)
{
    switch (m_touch.state) {
    case Touch::None:
    case Touch::Done:
        return;
    case Touch::Dragging:
        endDrag(timestamp); // a canceled drag ends like a lifted one in Flutter
        return;
    case Touch::Edge:
        m_touch.state = Touch::None;
        setKeepTouchGrab(false);
        setKeepMouseGrab(false);
        emit edgeDraggingChanged();
        if (!m_testMode)
            emit edgeDragCanceled();
        return;
    case Touch::Possible:
        rejectTouch();
        m_touch.state = Touch::None;
        return;
    }
}

// the scroll recognizer leaves the arena: cancel the hold (scrollable.dart _handleDragCancel)
void FlutterScroller::rejectTouch()
{
    if (m_activity == Activity::Hold)
        goBallistic(0.0);
}

// ---------------------------------------------------------------- Qt events

void FlutterScroller::touchEvent(QTouchEvent *event)
{
    if (event->type() == QEvent::TouchCancel) {
        pointerCancel(m_touch.lastTimestamp);
        event->accept();
        return;
    }
    bool taken = m_touch.state != Touch::None;
    for (const QEventPoint &point : event->points()) {
        // from the global position: the same as position() when Qt delivers, and also
        // right for the test's synthetic events, whose position() Qt cannot set
        const QPointF pos = mapFromGlobal(point.globalPosition());
        if (m_touch.state == Touch::None) {
            if (point.state() == QEventPoint::Pressed && pointerDown(pos, point.timestamp())) {
                m_touch.id = point.id();
                taken = true;
            }
            continue;
        }
        if (point.id() != m_touch.id)
            continue;
        if (point.state() == QEventPoint::Updated)
            pointerMove(pos, point.timestamp());
        else if (point.state() == QEventPoint::Released)
            pointerUp(pos, point.timestamp());
    }
    // a touch the content ignores goes on to the items below (barrier, lower page)
    event->setAccepted(taken);
}

void FlutterScroller::touchUngrabEvent()
{
    pointerCancel(m_touch.lastTimestamp);
}

// the mouse drags like a finger (handy on macOS); trackpads send wheel events
void FlutterScroller::mousePressEvent(QMouseEvent *event)
{
    if (m_touch.state != Touch::None || !pointerDown(event->position(), event->timestamp())) {
        event->ignore();
        return;
    }
    m_touch.id = m_mouseTouchId;
    event->accept();
}

void FlutterScroller::mouseMoveEvent(QMouseEvent *event)
{
    if (m_touch.id == m_mouseTouchId)
        pointerMove(event->position(), event->timestamp());
}

void FlutterScroller::mouseReleaseEvent(QMouseEvent *event)
{
    if (m_touch.id == m_mouseTouchId)
        pointerUp(event->position(), event->timestamp());
}

void FlutterScroller::mouseUngrabEvent()
{
    if (m_touch.id == m_mouseTouchId)
        pointerCancel(m_touch.lastTimestamp);
}

// wheel and trackpad: plain scrolling inside the range, no Flutter physics
void FlutterScroller::wheelEvent(QWheelEvent *event)
{
    if (m_touch.state != Touch::None || !m_target || m_contentIgnored) {
        event->ignore();
        return;
    }
    const double delta = !event->pixelDelta().isNull() ? event->pixelDelta().y()
                                                       : event->angleDelta().y() / 120.0 * 60.0;
    setActivity(Activity::Idle, false);
    FrameLog::note(FrameLog::Drag);
    setPixels(std::clamp(pixels() - delta, minExtent(), maxExtent()));
    event->accept();
}
