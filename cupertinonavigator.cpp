// Derived from Flutter (https://github.com/flutter/flutter): a C++ port of the behavior,
// constants and formulas of Flutter 3.41.7's Navigator with CupertinoPageRoute (push/pop transition,
// parallax, barrier, edge shadow, back swipe).
// Copyright 2014 The Flutter Authors. All rights reserved. Used under the BSD 3-Clause
// License, see THIRD_PARTY_NOTICES.md. The Qt integration and all changes are part of this
// project (MIT, see LICENSE).

#include "cupertinonavigator.h"

#include "flutterscroller.h"
#include "frameclock.h"
#include "framelog.h"

#include <QQmlComponent>
#include <QQmlContext>
#include <QQmlEngine>
#include <QQmlProperty>

#include <algorithm>

using namespace flutter;

CupertinoNavigator::CupertinoNavigator(QQuickItem *parent) : QQuickItem(parent) {}

CupertinoNavigator::~CupertinoNavigator()
{
    FrameClock::instance()->unsubscribe(this);
}

void CupertinoNavigator::setInitialPage(QQmlComponent *page)
{
    if (page == m_initialPage)
        return;
    m_initialPage = page;
    emit initialPageChanged();
    if (m_completed && m_routes.empty())
        componentComplete();
}

void CupertinoNavigator::componentComplete()
{
    if (!m_completed)
        QQuickItem::componentComplete();
    m_completed = true;
    if (!m_initialPage || !m_routes.empty())
        return;
    if (Route *r = createRoute(m_initialPage, m_initialProperties)) {
        r->controller.setValue(1.0); // didAdd: an initial route does not animate
        announce();
    }
    finish();
}

// ---------------------------------------------------------------- queries

CupertinoNavigator::Route *CupertinoNavigator::find(int id) const
{
    for (const auto &r : m_routes)
        if (r->id == id && !r->removed)
            return r.get();
    return nullptr;
}

CupertinoNavigator::Route *CupertinoNavigator::topPresent() const
{
    for (auto it = m_routes.rbegin(); it != m_routes.rend(); ++it)
        if (!(*it)->removed && !(*it)->popping)
            return it->get();
    return nullptr;
}

CupertinoNavigator::Route *CupertinoNavigator::presentBelow(const Route *r) const
{
    bool below = false;
    for (auto it = m_routes.rbegin(); it != m_routes.rend(); ++it) {
        if (it->get() == r)
            below = true;
        else if (below && !(*it)->removed && !(*it)->popping)
            return it->get();
    }
    return nullptr;
}

// Route.isFirst: the first present route
bool CupertinoNavigator::isFirst(const Route *r) const
{
    for (const auto &q : m_routes)
        if (!q->removed && !q->popping)
            return q.get() == r;
    return false;
}

int CupertinoNavigator::depth() const
{
    int n = 0;
    for (const auto &r : m_routes)
        n += !r->removed && !r->popping;
    return n;
}

QQuickItem *CupertinoNavigator::currentItem() const
{
    const Route *r = topPresent();
    return r ? r->page : nullptr;
}

// value and status of a secondary animation's train; -1 is kAlwaysDismissedAnimation (also a
// finalized route: it ended dismissed)
double CupertinoNavigator::trainValue(int id) const
{
    const Route *r = find(id);
    return r ? r->controller.value() : 0.0;
}

CupertinoNavigator::Status CupertinoNavigator::trainStatus(int id) const
{
    const Route *r = find(id);
    return r ? r->controller.status() : Status::Dismissed;
}

// ---------------------------------------------------------------- routes

CupertinoNavigator::Route *CupertinoNavigator::createRoute(QQmlComponent *component, const QVariantMap &properties)
{
    QQmlEngine *engine = qmlEngine(this);
    if (!engine || !component)
        return nullptr;
    if (!m_frameComponent)
        m_frameComponent = new QQmlComponent(engine, "NativeShell", "RouteFrame", QQmlComponent::PreferSynchronous, this);
    auto *frame = qobject_cast<QQuickItem *>(m_frameComponent->create(qmlContext(this)));
    if (!frame) {
        qWarning("CupertinoNavigator: RouteFrame: %s", qPrintable(m_frameComponent->errorString()));
        return nullptr;
    }
    QQmlEngine::setObjectOwnership(frame, QQmlEngine::CppOwnership);
    frame->setParent(this);
    frame->setParentItem(this);
    frame->setProperty("pageColor", m_pageColor);

    QQmlContext *context = component->creationContext() ? component->creationContext() : qmlContext(this);
    // created at its final size, so e.g. a ListView lays out its header right from the start
    QVariantMap initial = properties;
    initial.insert("width", width());
    initial.insert("height", height());
    auto *page = qobject_cast<QQuickItem *>(component->createWithInitialProperties(initial, context));
    if (!page) {
        qWarning("CupertinoNavigator: page: %s", qPrintable(component->errorString()));
        delete frame;
        return nullptr;
    }
    QQmlEngine::setObjectOwnership(page, QQmlEngine::CppOwnership);
    page->setParent(frame); // goes with the frame
    auto *slot = frame->property("slot").value<QQuickItem *>();
    page->setParentItem(slot);
    QQmlProperty(page, "anchors.fill").write(QVariant::fromValue(slot));

    auto route = std::make_unique<Route>();
    Route *r = route.get();
    r->id = m_nextId++;
    r->frame = frame;
    r->page = page;
    r->scroller = qobject_cast<FlutterScroller *>(page->property("scroller").value<QObject *>());
    const int id = r->id;
    r->controller.onStatusChanged = [this, id](Status status) { onStatus(id, status); };
    if (FlutterScroller *s = r->scroller) {
        connect(s, &FlutterScroller::edgeDragStarted, this, [this, id](qreal x, qreal, qreal) { onEdgeStart(id, x); });
        connect(s, &FlutterScroller::edgeDragUpdated, this, [this, id](qreal x, qreal, qreal) { onEdgeUpdate(id, x); });
        connect(s, &FlutterScroller::edgeDragEnded, this, [this, id](qreal, qreal, qreal t) { onEdgeEnd(id, t); });
        // _handleDragCancel: dragEnd(0.0), the position decides
        connect(s, &FlutterScroller::edgeDragCanceled, this, [this, id] {
            if (Route *r = find(id); r && r->gesture) {
                dragEnd(r, 0.0);
                finish();
            }
        });
    }
    m_routes.push_back(std::move(route));
    return r;
}

QQuickItem *CupertinoNavigator::push(QQmlComponent *page, const QVariantMap &properties, bool immediate)
{
    FrameLog::navCall(this);
    Route *r = createRoute(page, properties);
    if (!r)
        return nullptr;
    if (immediate)
        r->controller.setValue(1.0); // TransitionRoute.didAdd
    else
        r->controller.forward();     // TransitionRoute.didPush
    announce();
    armTickers();
    finish();
    return r->page;
}

bool CupertinoNavigator::pop()
{
    Route *r = topPresent();
    if (!r || isFirst(r))
        return false;
    FrameLog::navCall(this);
    popRoute(r);
    armTickers();
    finish();
    return true;
}

// _RouteEntry.handlePop with TransitionRoute.didPop, then didPopNext on the route below
void CupertinoNavigator::popRoute(Route *r)
{
    r->popping = true;
    r->controller.reverse(); // 500 ms times the remaining fraction
    if (Route *p = presentBelow(r)) {
        updateSecondary(p, r->id);
        p->lastAnnouncedPoppedNext = r->id;
    }
    announce();
    // finishedWhenPopped: already dismissed (e.g. swiped all the way), no status change follows
    if (!r->removed && r->controller.status() == Status::Dismissed && !r->controller.isAnimating())
        finalize(r);
}

void CupertinoNavigator::popToRoot()
{
    const Route *first = nullptr;
    for (const auto &r : m_routes) {
        if (r->removed)
            continue;
        if (!first && !r->popping)
            first = r.get();
        else
            finalize(r.get());
    }
    finish();
}

// TransitionRoute._handleStatusChanged (dismissed and no longer active) -> finalizeRoute
void CupertinoNavigator::finalize(Route *r)
{
    if (r->removed)
        return;
    r->removed = true;
    for (const auto &q : m_routes) {
        if (q->removed)
            continue;
        if (q->hopNext == r->id)
            q->hopNext = -1;
        if (q->secondary == r->id) {
            if (q->hopNext >= 0)
                q->secondary = -1; // the hop's current train stays at its end, dismissed
            else
                setSecondary(q.get(), -1); // the route's completed future resets it
        }
    }
    // the back gesture detector goes away during a drag: didStopUserGesture
    if (r->gesture || r->stopGestureOnStatus) {
        r->gesture = r->stopGestureOnStatus = false;
        didStopUserGesture();
    }
    r->grab.reset();
    if (r->scroller)
        disconnect(r->scroller, nullptr, this, nullptr);
    r->frame->setVisible(false);
    r->frame->deleteLater(); // with the page
    r->frame = nullptr;
    r->page = nullptr;
    announce();
}

// _flushRouteAnnouncement: each route hears about the next route above it that can take
// part in a transition (popping ones cannot), unless it just heard of a pop (didPopNext)
void CupertinoNavigator::announce()
{
    for (int i = int(m_routes.size()) - 1; i >= 0; --i) {
        Route *r = m_routes[size_t(i)].get();
        if (r->removed)
            continue;
        int next = -1;
        for (size_t j = size_t(i) + 1; j < m_routes.size(); ++j) {
            if (!m_routes[j]->removed && !m_routes[j]->popping) {
                next = m_routes[j]->id;
                break;
            }
        }
        if (next == r->lastAnnouncedNext)
            continue;
        if (!(next < 0 && r->lastAnnouncedPoppedNext == r->lastAnnouncedNext))
            updateSecondary(r, next); // didChangeNext
        r->lastAnnouncedNext = next;
    }
}

// TransitionRoute._updateSecondaryAnimation
void CupertinoNavigator::updateSecondary(Route *q, int next)
{
    const Route *n = find(next);
    if (!n) {
        setSecondary(q, -1);
        return;
    }
    const double current = trainValue(q->secondary); // the current train, also while hopping
    if (current == n->controller.value() || !n->controller.isAnimating()) {
        setSecondary(q, next);
    } else {
        // TrainHoppingAnimation: follow the current train until the next one meets it
        q->hopNext = next;
        q->hopMaximize = current > n->controller.value();
    }
}

// ProxyAnimation.parent = ...: a different status reaches the CurvedAnimation
void CupertinoNavigator::setSecondary(Route *q, int id)
{
    const Status before = trainStatus(q->secondary);
    q->secondary = id;
    q->hopNext = -1;
    const Status after = trainStatus(id);
    if (after != before && !linear())
        q->secondaryLatch = latchCurveDirection(q->secondaryLatch, after);
}

// TrainHoppingAnimation._valueChangeHandler, checked once after the values changed
void CupertinoNavigator::checkHops()
{
    for (const auto &q : m_routes) {
        if (q->removed || q->hopNext < 0)
            continue;
        const Route *n = find(q->hopNext);
        if (!n) {
            q->hopNext = -1;
            continue;
        }
        const double current = trainValue(q->secondary);
        const double next = n->controller.value();
        if (q->hopMaximize ? next >= current : next <= current)
            setSecondary(q.get(), n->id);
    }
}

// status listeners of a route's controller, in Flutter's order: the route itself, the
// curves on it, train hopping, and the back gesture's one-shot listener
void CupertinoNavigator::onStatus(int id, Status status)
{
    Route *r = find(id);
    if (!r)
        return;
    if (!linear())
        r->primaryLatch = latchCurveDirection(r->primaryLatch, status);
    for (const auto &q : m_routes) {
        if (q->removed)
            continue;
        if (q->secondary == id && !linear())
            q->secondaryLatch = latchCurveDirection(q->secondaryLatch, status);
        if (q->hopNext == id && !isAnimating(status))
            setSecondary(q.get(), id); // jumpOnAnimationEnd
    }
    if (r->stopGestureOnStatus) {
        r->stopGestureOnStatus = false;
        r->grab.reset(); // at either end the mapping is the identity
        didStopUserGesture();
    }
    if (status == Status::Dismissed && r->popping)
        finalize(r);
}

void CupertinoNavigator::didStartUserGesture()
{
    if (++m_userGestures == 1)
        relatch();
}

void CupertinoNavigator::didStopUserGesture()
{
    if (m_userGestures > 0 && --m_userGestures == 0)
        relatch();
}

// linearTransition flipped: CupertinoPageTransition drops or builds its CurvedAnimations;
// a new one takes the direction of a running parent
void CupertinoNavigator::relatch()
{
    for (const auto &r : m_routes) {
        r->primaryLatch = linear() ? std::nullopt : latchCurveDirection(std::nullopt, r->controller.status());
        r->secondaryLatch = linear() ? std::nullopt : latchCurveDirection(std::nullopt, trainStatus(r->secondary));
    }
}

// ---------------------------------------------------------------- back gesture

// _handleDragStart -> _CupertinoBackGestureController: navigator.didStartUserGesture()
void CupertinoNavigator::onEdgeStart(int id, qreal x)
{
    Route *r = find(id);
    if (!r || r->gesture)
        return;
    if (r->controller.isAnimating()) {
        // grabbed during the push (deliberate deviation, see the header): stop it at the top
        // page's visible position and remember what the others show (before the user
        // gesture drops the curves)
        const Visible top = visible(r);
        const Route *below = presentBelow(r);
        const double secondary = below ? visible(below).secondary : 0.0;
        r->controller.setValue(top.primary);
        r->grab = Route::Grab { r->controller.value(), secondary, top.shadow, top.barrier };
    }
    r->gesture = true;
    r->gestureX = x;
    didStartUserGesture();
    finish();
}

// dragUpdate: controller.value -= primaryDelta / width (clamped by the controller)
void CupertinoNavigator::onEdgeUpdate(int id, qreal x)
{
    Route *r = find(id);
    if (!r || !r->gesture || width() <= 0)
        return;
    const double delta = (x - r->gestureX) / width();
    r->gestureX = x;
    FrameLog::note(FrameLog::BackSwipe);
    r->controller.setValue(r->controller.value() - delta);
    checkHops();
    finish();
}

// _handleDragEnd: the recognizer's LSQ velocity in widths per second
void CupertinoNavigator::onEdgeEnd(int id, qreal timestamp)
{
    Route *r = find(id);
    if (!r || !r->gesture)
        return;
    LsqVelocityTracker tracker;
    if (r->scroller) {
        for (const QVariant &v : r->scroller->edgeSamples()) {
            const QVariantMap s = v.toMap();
            tracker.addPosition(s.value("t").toDouble(), s.value("x").toDouble(), s.value("y").toDouble());
        }
    }
    const double velocity = width() > 0 ? horizontalFlingVelocity(tracker.estimate(timestamp)) / width() : 0.0;
    dragEnd(r, velocity);
    finish();
}

// _CupertinoBackGestureController.dragEnd (route.dart:851-912)
void CupertinoNavigator::dragEnd(Route *r, double velocity)
{
    r->gesture = false;
    const bool isCurrent = r == topPresent();
    const bool forward = backGestureAnimateForward(isCurrent, !r->popping, velocity, r->controller.value());
    if (forward) {
        r->controller.animateTo(1.0, kDroppedSwipeDurationUs, Curve::FastEaseInToSlowEaseOut);
    } else {
        if (isCurrent) {
            popRoute(r); // navigator.pop()
            emit gesturePopped();
        }
        // the pop may have finished inline if already at the target
        if (!r->removed && r->controller.isAnimating())
            r->controller.animateBack(0.0, kDroppedSwipeDurationUs, Curve::FastEaseInToSlowEaseOut);
    }
    // userGestureInProgress stays on until the animation's next status change
    if (!r->removed && r->controller.isAnimating()) {
        r->stopGestureOnStatus = true;
    } else {
        r->grab.reset();
        didStopUserGesture();
    }
    armTickers();
}

// ---------------------------------------------------------------- frames

bool CupertinoNavigator::inFrame() const
{
    return m_inTick || (!m_testMode && FrameClock::instance()->inFrame());
}

// Ticker.start for every controller that started a simulation: inside a frame the start
// time is that frame's, else the next frame's (its first tick is t = 0)
void CupertinoNavigator::armTickers()
{
    const bool in = inFrame();
    const double now = m_inTick ? m_frameTime : FrameClock::instance()->frameTime();
    for (const auto &r : m_routes) {
        if (r->removed || !r->controller.isAnimating() || r->tickerSerial == r->controller.simulationSerial())
            continue;
        r->tickerSerial = r->controller.simulationSerial();
        r->tickerStart = in ? now : qQNaN();
    }
}

void CupertinoNavigator::frameTick(double frameTime)
{
    m_inTick = true;
    m_frameTime = frameTime;
    for (size_t i = 0; i < m_routes.size(); ++i) {
        Route *r = m_routes[i].get();
        // a ticker started during this frame ticks from the next one on
        if (r->removed || !r->controller.isAnimating() || r->tickerSerial != r->controller.simulationSerial())
            continue;
        if (qIsNaN(r->tickerStart))
            r->tickerStart = frameTime;
        // for the frame log: the drop after a back swipe, else push or pop
        FrameLog::note(linear() ? FrameLog::Settle
                       : r->controller.status() == Status::Reverse ? FrameLog::Pop : FrameLog::Push);
        double elapsed = frameTime - r->tickerStart;
        if (m_freezeAt >= 0)
            elapsed = std::min(elapsed, double(m_freezeAt));
        // AnimationController._tick gets a Duration: whole microseconds
        r->controller.tick(std::round(elapsed * 1000.0) / 1e6);
    }
    checkHops();
    armTickers();
    m_inTick = false;
    finish();
}

void CupertinoNavigator::finish()
{
    m_routes.erase(std::remove_if(m_routes.begin(), m_routes.end(),
                                  [](const std::unique_ptr<Route> &r) { return r->removed; }),
                   m_routes.end());
    layout();
    bool animating = false;
    for (const auto &r : m_routes)
        animating |= r->controller.isAnimating();
    if (!m_testMode) {
        if (animating)
            FrameClock::instance()->subscribe(this, [this](double t) { frameTick(t); });
        else
            FrameClock::instance()->unsubscribe(this);
    }
    // the top route (incl. a popping one) and the present route below it
    Transition transition;
    transition.routes = int(m_routes.size());
    transition.running = animating || m_userGestures > 0;
    if (!m_routes.empty() && width() > 0) {
        const Route *top = m_routes.back().get();
        transition.top = top->frame->property("pageX").toDouble() / width();
        if (const Route *below = presentBelow(top))
            transition.below = below->frame->property("pageX").toDouble() / width();
    }
    const bool transitionDiffers = transition.top != m_transition.top || transition.below != m_transition.below
            || transition.routes != m_transition.routes || transition.running != m_transition.running;
    m_transition = transition;
    const int d = depth();
    QQuickItem *current = currentItem();
    const bool gesture = userGestureInProgress();
    const bool depthDiffers = d != m_lastDepth;
    const bool currentDiffers = current != m_lastCurrent;
    const bool gestureDiffers = gesture != m_lastGesture;
    m_lastDepth = d;
    m_lastCurrent = current;
    m_lastGesture = gesture;
    if (depthDiffers)
        emit depthChanged();
    if (currentDiffers)
        emit currentItemChanged();
    if (transitionDiffers)
        emit transitionChanged(transition.top, transition.below, transition.routes, transition.running);
    if (gestureDiffers)
        emit userGestureInProgressChanged();
}

namespace {

// a grabbed push (see the header): piecewise linear through (0, 0), (value, shown), (1, 1)
double grabMap(double c, double value, double shown)
{
    if (c == value)
        return shown;
    if (c < value)
        return shown * c / value;
    return shown + (1.0 - shown) * (c - value) / (1.0 - value);
}

} // namespace

// CupertinoPageTransition (route.dart:531-573): position fractions and the shadow, and the
// argument of the barrier's Curves.ease
CupertinoNavigator::Visible CupertinoNavigator::visible(const Route *r) const
{
    const double pv = r->controller.value();
    const double sv = trainValue(r->secondary);
    Visible v { pv, sv, pv, pv }; // linear during a user gesture
    if (!linear()) {
        const bool primaryReverse = r->primaryLatch.value_or(r->controller.status()) == Status::Reverse;
        v.primary = flutter::transform(primaryReverse ? Curve::FastEaseInToSlowEaseOutFlipped : Curve::FastEaseInToSlowEaseOut, pv);
        const bool secondaryReverse = r->secondaryLatch.value_or(trainStatus(r->secondary)) == Status::Reverse;
        v.secondary = flutter::transform(secondaryReverse ? Curve::EaseInToLinear : Curve::LinearToEaseOut, sv);
        v.shadow = flutter::transform(Curve::LinearToEaseOut, pv); // no reverse curve
        return v;
    }
    if (r->grab) {
        v.shadow = grabMap(pv, r->grab->value, r->grab->shadow);
        v.barrier = grabMap(pv, r->grab->value, r->grab->barrier);
    }
    if (const Route *above = find(r->secondary); above && above->grab)
        v.secondary = grabMap(sv, above->grab->value, above->grab->secondary);
    return v;
}

// deliberate deviation: the back swipe may grab a route while its push runs, as long as the
// page below follows it directly (no train hopping), so the grab can keep every value
bool CupertinoNavigator::pushGrabbable(const Route *r) const
{
    if (linear() || r->popping || r->controller.status() != Status::Forward || !r->controller.isAnimating())
        return false;
    const Route *below = presentBelow(r);
    return below && below->secondary == r->id && below->hopNext < 0;
}

// the modal barrier (routes.dart:2281-2313), _ModalScope's IgnorePointer
// (routes.dart:1157-1225) and the overlay's opaque entries
void CupertinoNavigator::layout()
{
    const double w = width();
    const bool lin = linear();
    bool covered = false; // below a route whose animation completed: offstage
    for (int i = int(m_routes.size()) - 1; i >= 0; --i) {
        Route *r = m_routes[size_t(i)].get();
        if (r->removed)
            continue;
        const Status ps = r->controller.status();
        const Visible v = visible(r);
        // Offset tweens, FractionalTranslation by the page width
        const double primaryX = (1.0 - v.primary) * w;
        const double secondaryX = kParallax * v.secondary * w;
        r->frame->setVisible(!covered);
        r->frame->setProperty("pageX", primaryX + secondaryX);
        if (i == int(m_routes.size()) - 1) {
            m_tracePageX = primaryX + secondaryX;
            FrameLog::navLayout(this, m_tracePageX);
        }
        r->frame->setProperty("shadowAlpha", kShadowAlpha * v.shadow);
        // the first route's barrier lies under its own opaque page
        r->frame->setProperty("barrierAlpha", i == 0 ? 0.0 : kBarrierAlpha * flutter::transform(Curve::Ease, v.barrier));
        r->frame->setProperty("barrierAbsorbs", ps == Status::Forward || ps == Status::Completed);
        if (FlutterScroller *s = r->scroller) {
            s->setContentIgnored(ps == Status::Reverse || lin);
            s->setHitShift(-secondaryX); // transformHitTests: false for the parallax
            // popGestureEnabled, plus a running push (deliberate deviation); the strip at the
            // navigator's left edge, which is the page's once it has arrived
            s->setEdgeGesture(!isFirst(r) && (ps == Status::Completed || pushGrabbable(r)), m_edgeWidth, this);
        }
        if (ps == Status::Completed)
            covered = true;
    }
}

void CupertinoNavigator::geometryChange(const QRectF &newGeometry, const QRectF &oldGeometry)
{
    QQuickItem::geometryChange(newGeometry, oldGeometry);
    if (newGeometry.width() != oldGeometry.width())
        layout();
}

// a hidden tab: its touches end as canceled (a back swipe then decides by position)
void CupertinoNavigator::itemChange(ItemChange change, const ItemChangeData &value)
{
    QQuickItem::itemChange(change, value);
    if (change == ItemVisibleHasChanged && !value.boolValue) {
        QList<QPointer<FlutterScroller>> scrollers;
        for (const auto &r : m_routes)
            scrollers.append(r->scroller);
        for (const QPointer<FlutterScroller> &s : scrollers)
            if (s)
                s->cancelTouch();
    }
}
