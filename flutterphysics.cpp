// Derived from Flutter (https://github.com/flutter/flutter): a C++ port of the behavior,
// constants and formulas of Flutter 3.41.7's its iOS scroll physics (BouncingScrollPhysics, friction and spring
// simulations, velocity tracking).
// Copyright 2014 The Flutter Authors. All rights reserved. Used under the BSD 3-Clause
// License, see THIRD_PARTY_NOTICES.md. The Qt integration and all changes are part of this
// project (MIT, see LICENSE).

#include "flutterphysics.h"

#include <algorithm>

namespace flutter {

namespace {

// Dart's math.pow(math.e, x), kept as pow for the same rounding as the reference
double epow(double x) { return std::pow(M_E, x); }

// friction_simulation.dart:15-27
template<typename F, typename DF>
double newton(double initial, double target, F &&f, DF &&df, int iterations)
{
    double guess = initial;
    for (int i = 0; i < iterations; ++i)
        guess = guess - (f(guess) - target) / df(guess);
    return guess;
}

// physics/utils.dart nearZero
bool nearZero(double a, double epsilon) { return (a > -epsilon && a < epsilon) || a == 0.0; }

double sign(double v) { return v > 0 ? 1.0 : v < 0 ? -1.0 : 0.0; }

} // namespace

const SpringDescription kDefaultSpring = SpringDescription::withDampingRatio(0.5, 100.0, 1.1);

Tolerance toleranceFor(double devicePixelRatio)
{
    Tolerance t;
    t.velocity = 1.0 / (0.050 * devicePixelRatio);
    t.distance = 1.0 / devicePixelRatio;
    return t;
}

// ---------------------------------------------------------------- FrictionSimulation

FrictionSimulation::FrictionSimulation(double drag, double position, double velocity)
    : m_drag(drag), m_dragLog(std::log(drag)), m_x(position), m_v(velocity)
{
    // without constant deceleration dx has no zero, so every step adds 1/|ln drag|
    // and _finalTime ends at 4.99381 s (friction_simulation.dart:51-57)
    m_finalTime = newton(0.0, 0.0, [this](double t) { return dx(t); },
                         [this](double t) { return m_v * std::pow(m_drag, t) * m_dragLog; }, 10);
}

double FrictionSimulation::x(double t) const
{
    if (t > m_finalTime)
        return finalX();
    return m_x + m_v * std::pow(m_drag, t) / m_dragLog - m_v / m_dragLog;
}

double FrictionSimulation::dx(double t) const
{
    if (t > m_finalTime)
        return 0.0;
    return m_v * std::pow(m_drag, t);
}

double FrictionSimulation::timeAtX(double x) const
{
    if (x == m_x)
        return 0.0;
    const double fx = finalX();
    if (m_v == 0.0 || (m_v > 0 ? (x < m_x || x > fx) : (x > m_x || x < fx)))
        return kInf;
    return newton(0.0, x, [this](double t) { return this->x(t); },
                  [this](double t) { return dx(t); }, 10);
}

// ---------------------------------------------------------------- springs

SpringDescription SpringDescription::withDampingRatio(double mass, double stiffness, double ratio)
{
    return { mass, stiffness, ratio * 2.0 * std::sqrt(mass * stiffness) };
}

ScrollSpringSimulation::ScrollSpringSimulation(const SpringDescription &s, double start, double end,
                                               double velocity)
    : m_end(end)
{
    const double distance = start - end;
    const double cmk = s.damping * s.damping - 4 * s.mass * s.stiffness;
    if (cmk > 0.0) { // spring_simulation.dart:330-360
        m_kind = Kind::Overdamped;
        m_r1 = (-s.damping - std::sqrt(cmk)) / (2.0 * s.mass);
        m_r2 = (-s.damping + std::sqrt(cmk)) / (2.0 * s.mass);
        m_c2 = (velocity - m_r1 * distance) / (m_r2 - m_r1);
        m_c1 = distance - m_c2;
    } else if (cmk < 0.0) { // :362-397
        m_kind = Kind::Underdamped;
        m_w = std::sqrt(4.0 * s.mass * s.stiffness - s.damping * s.damping) / (2.0 * s.mass);
        m_r = -(s.damping / 2.0 / s.mass);
        m_c1 = distance;
        m_c2 = (velocity - m_r * distance) / m_w;
    } else { // :303-328
        m_kind = Kind::Critical;
        m_r = -s.damping / (2.0 * s.mass);
        m_c1 = distance;
        m_c2 = velocity - m_r * distance;
    }
}

double ScrollSpringSimulation::solX(double t) const
{
    switch (m_kind) {
    case Kind::Overdamped:
        return m_c1 * epow(m_r1 * t) + m_c2 * epow(m_r2 * t);
    case Kind::Underdamped:
        return epow(m_r * t) * (m_c1 * std::cos(m_w * t) + m_c2 * std::sin(m_w * t));
    case Kind::Critical:
        break;
    }
    return (m_c1 + m_c2 * t) * epow(m_r * t);
}

double ScrollSpringSimulation::solDx(double t) const
{
    switch (m_kind) {
    case Kind::Overdamped:
        return m_c1 * m_r1 * epow(m_r1 * t) + m_c2 * m_r2 * epow(m_r2 * t);
    case Kind::Underdamped: {
        const double p = epow(m_r * t), c = std::cos(m_w * t), s = std::sin(m_w * t);
        return p * (m_c2 * m_w * c - m_c1 * m_w * s) + m_r * p * (m_c2 * s + m_c1 * c);
    }
    case Kind::Critical:
        break;
    }
    const double p = epow(m_r * t);
    return m_r * (m_c1 + m_c2 * t) * p + m_c2 * p;
}

bool ScrollSpringSimulation::isDone(double t) const
{
    return nearZero(solX(t), tolerance.distance) && nearZero(solDx(t), tolerance.velocity);
}

// ---------------------------------------------------------------- BouncingScrollSimulation

BouncingScrollSimulation::BouncingScrollSimulation(double position, double velocity, double leading,
                                                   double trailing, const SpringDescription &spring,
                                                   const Tolerance &tolerance)
    : m_tolerance(tolerance)
{
    if (position < leading) {
        m_spring.emplace(spring, position, leading, velocity);
        m_springTime = -kInf;
    } else if (position > trailing) {
        m_spring.emplace(spring, position, trailing, velocity);
        m_springTime = -kInf;
    } else {
        m_friction.emplace(kFrictionDrag, position, velocity);
        const double fx = m_friction->finalX();
        if (velocity > 0.0 && fx > trailing) {
            m_springTime = m_friction->timeAtX(trailing);
            const double v = std::min(m_friction->dx(m_springTime), kMaxSpringTransferVelocity);
            m_spring.emplace(spring, trailing, trailing, v);
        } else if (velocity < 0.0 && fx < leading) {
            m_springTime = m_friction->timeAtX(leading);
            // math.min(dx, 5000): a negative dx is not limited (scroll_simulation.dart:70)
            const double v = std::min(m_friction->dx(m_springTime), kMaxSpringTransferVelocity);
            m_spring.emplace(spring, leading, leading, v);
        } else {
            m_springTime = kInf;
        }
    }
    // the ballistic's tolerance goes to both parts (scroll_simulation.dart:116)
    if (m_friction)
        m_friction->tolerance = m_tolerance;
    if (m_spring)
        m_spring->tolerance = m_tolerance;
}

template<typename F> auto BouncingScrollSimulation::pick(double t, F &&f) const
{
    if (t > m_springTime)
        return f(*m_spring, t - (std::isfinite(m_springTime) ? m_springTime : 0.0));
    return f(*m_friction, t);
}

double BouncingScrollSimulation::x(double t) const
{
    return pick(t, [](const auto &sim, double tt) { return sim.x(tt); });
}

double BouncingScrollSimulation::dx(double t) const
{
    return pick(t, [](const auto &sim, double tt) { return sim.dx(tt); });
}

bool BouncingScrollSimulation::isDone(double t) const
{
    return pick(t, [](const auto &sim, double tt) { return sim.isDone(tt); });
}

// ---------------------------------------------------------------- BouncingScrollPhysics

namespace {

double frictionFactor(double overscrollFraction) // scroll_physics.dart:701-707
{
    return std::pow(1 - overscrollFraction, 2) * kFrictionBase;
}

double applyFriction(double extentOutside, double absDelta, double gamma) // :736-748
{
    double total = 0.0;
    if (extentOutside > 0) {
        const double deltaToLimit = extentOutside / gamma;
        if (absDelta < deltaToLimit)
            return absDelta * gamma;
        total += extentOutside;
        absDelta -= deltaToLimit;
    }
    return total + absDelta;
}

} // namespace

double applyPhysicsToUserOffset(double pixels, double min, double max, double viewport, double offset)
{
    if (!outOfRange(pixels, min, max))
        return offset;
    const double pastStart = std::max(min - pixels, 0.0);
    const double pastEnd = std::max(pixels - max, 0.0);
    const double past = std::max(pastStart, pastEnd);
    const bool easing = (pastStart > 0.0 && offset < 0.0) || (pastEnd > 0.0 && offset > 0.0);
    const double friction = easing ? frictionFactor((past - std::abs(offset)) / viewport)
                                   : frictionFactor(past / viewport);
    return std::copysign(1.0, offset) * applyFriction(past, std::abs(offset), friction);
}

double carriedMomentum(double existingVelocity)
{
    if (existingVelocity == 0)
        return 0.0;
    return std::copysign(std::min(0.000816 * std::pow(std::abs(existingVelocity), 1.967), 40000.0),
                         existingVelocity);
}

std::optional<BouncingScrollSimulation> createBallisticSimulation(double pixels, double min, double max,
                                                                  double velocity, double devicePixelRatio)
{
    const Tolerance tolerance = toleranceFor(devicePixelRatio);
    if (std::abs(velocity) >= tolerance.velocity || outOfRange(pixels, min, max))
        return BouncingScrollSimulation(pixels, velocity, min, max, kDefaultSpring, tolerance);
    return std::nullopt;
}

// ---------------------------------------------------------------- ScrollDragController

ScrollDragController::ScrollDragController(double startTimestamp, double carriedVelocity)
    : m_carried(carriedVelocity),
      m_retainMomentum(carriedVelocity != 0.0),
      m_lastNonStationary(startTimestamp)
{
}

double ScrollDragController::update(double offset, double timestamp)
{
    if (offset != 0.0)
        m_lastNonStationary = timestamp;
    // _maybeLoseMomentum (:334-342)
    if (m_retainMomentum && offset == 0.0 && timestamp - m_lastNonStationary > kMomentumRetainStationaryMs)
        m_retainMomentum = false;
    // _adjustForScrollStartThreshold (:350-394)
    if (offset == 0.0) {
        if (!m_offsetSinceLastStop && timestamp - m_lastNonStationary > kMotionStoppedMs)
            m_offsetSinceLastStop = 0.0;
        return 0.0;
    }
    if (!m_offsetSinceLastStop)
        return offset;
    *m_offsetSinceLastStop += offset;
    if (std::abs(*m_offsetSinceLastStop) > kDragStartMotionThreshold) {
        m_offsetSinceLastStop.reset();
        if (std::abs(offset) > kBigThresholdBreakDistance)
            return offset; // a deliberate fling
        return std::copysign(std::min(kDragStartMotionThreshold / 3.0, std::abs(offset)), offset);
    }
    return 0.0;
}

double ScrollDragController::endVelocity(double velocity) const
{
    if (m_retainMomentum && sign(velocity) == sign(m_carried)
        && std::abs(velocity) > std::abs(m_carried) * kMomentumRetainVelocityFactor)
        velocity += m_carried; // after the clamp, so this can exceed 8000
    return velocity;
}

// ---------------------------------------------------------------- velocity tracker

void IOSVelocityTracker::reset()
{
    m_samples = {};
    m_index = 0;
    m_count = 0;
}

void IOSVelocityTracker::addPosition(double timestampMs, double x, double y)
{
    m_index = (m_index + 1) % kTrackerSamples;
    m_samples[m_index] = { timestampMs, x, y };
    m_count = std::min(m_count + 1, kTrackerSamples);
}

// _previousVelocityAt (velocity_tracker.dart:328-345): k = 0 newest pair, -1, -2 older
void IOSVelocityTracker::velocityAt(int k, double &vx, double &vy) const
{
    vx = vy = 0.0;
    // samples older than the buffer holds are null in Flutter
    if (m_count + k - 1 < 1)
        return;
    const int end = ((m_index + k) % kTrackerSamples + kTrackerSamples) % kTrackerSamples;
    const int start = ((m_index + k - 1) % kTrackerSamples + kTrackerSamples) % kTrackerSamples;
    // Flutter keeps Durations in microseconds
    const long long dtUs = std::llround((m_samples[end].t - m_samples[start].t) * 1000.0);
    if (dtUs <= 0)
        return;
    vx = (m_samples[end].x - m_samples[start].x) * 1000 / (dtUs / 1000.0);
    vy = (m_samples[end].y - m_samples[start].y) * 1000 / (dtUs / 1000.0);
}

VelocityEstimate IOSVelocityTracker::estimate(double nowMs) const
{
    VelocityEstimate e;
    if (m_count == 0)
        return e;
    // Stopwatch.elapsedMilliseconds is whole milliseconds (velocity_tracker.dart:350-358)
    if (std::floor(nowMs - m_samples[m_index].t) > kAssumePointerMoveStoppedMs)
        return e;
    double x2, y2, x1, y1, x0, y0;
    velocityAt(-2, x2, y2);
    velocityAt(-1, x1, y1);
    velocityAt(0, x0, y0);
    e.vx = x2 * 0.6 + x1 * 0.35 + x0 * 0.05;
    e.vy = y2 * 0.6 + y1 * 0.35 + y0 * 0.05;
    const Sample &newest = m_samples[m_index];
    const Sample &oldest = m_samples[(m_index - m_count + 1 + kTrackerSamples) % kTrackerSamples];
    e.offsetX = newest.x - oldest.x;
    e.offsetY = newest.y - oldest.y;
    return e;
}

double verticalFlingVelocity(const VelocityEstimate &e)
{
    if (!(std::abs(e.vy) > kBouncingMinFlingVelocity && std::abs(e.offsetY) > kMinFlingDistance))
        return 0.0;
    return std::clamp(e.vy, -kMaxFlingVelocity, kMaxFlingVelocity);
}

} // namespace flutter
