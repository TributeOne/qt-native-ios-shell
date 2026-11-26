// Derived from Flutter (https://github.com/flutter/flutter): a C++ port of the behavior,
// constants and formulas of Flutter 3.41.7's CupertinoPageRoute: curves, AnimationController
// and the back swipe's release decision.
// Copyright 2014 The Flutter Authors. All rights reserved. Used under the BSD 3-Clause
// License, see THIRD_PARTY_NOTICES.md. The Qt integration and all changes are part of this
// project (MIT, see LICENSE).

#include "flutterroute.h"

#include <algorithm>
#include <cmath>
#include <vector>

// Dart does not fuse multiply-adds; a fused one could tip a bisection step of the curves
#pragma STDC FP_CONTRACT OFF

namespace flutter {

// ---------------------------------------------------------------- curves

namespace {

// curves.dart:398-400
double evaluateCubic(double a, double b, double m)
{
    return 3 * a * (1 - m) * (1 - m) * m + 3 * b * (1 - m) * m * m + m * m * m;
}

// Cubic.transform (curves.dart:92-97, 402-421)
double cubic(double a, double b, double c, double d, double t)
{
    if (t == 0.0 || t == 1.0)
        return t;
    double start = 0.0;
    double end = 1.0;
    while (true) {
        const double midpoint = (start + end) / 2;
        const double estimate = evaluateCubic(a, c, midpoint);
        if (std::abs(t - estimate) < 0.001)
            return evaluateCubic(b, d, midpoint);
        if (estimate < t)
            start = midpoint;
        else
            end = midpoint;
    }
}

// ThreePointCubic.transformInternal (curves.dart:475-500)
double threePointCubic(double a1x, double a1y, double b1x, double b1y, double mx, double my,
                       double a2x, double a2y, double b2x, double b2y, double t)
{
    const bool firstCurve = t < mx;
    const double scaleX = firstCurve ? mx : 1.0 - mx;
    const double scaleY = firstCurve ? my : 1.0 - my;
    const double scaledT = (t - (firstCurve ? 0.0 : mx)) / scaleX;
    if (firstCurve)
        return cubic(a1x / scaleX, a1y / scaleY, b1x / scaleX, b1y / scaleY, scaledT) * scaleY;
    return cubic((a2x - mx) / scaleX, (a2y - my) / scaleY, (b2x - mx) / scaleX, (b2y - my) / scaleY, scaledT)
            * scaleY + my;
}

// Curves.fastEaseInToSlowEaseOut (curves.dart:1500-1506)
double fastEaseInToSlowEaseOut(double t)
{
    if (t == 0.0 || t == 1.0)
        return t;
    return threePointCubic(0.056, 0.024, 0.108, 0.3085, 0.198, 0.541, 0.3655, 1.0, 0.5465, 0.989, t);
}

} // namespace

double transform(Curve curve, double t)
{
    if (t == 0.0 || t == 1.0)
        return t;
    switch (curve) {
    case Curve::Linear:
        return t;
    case Curve::Ease:
        return cubic(0.25, 0.1, 0.25, 1.0, t);
    case Curve::EaseInToLinear:
        return cubic(0.67, 0.03, 0.65, 0.09, t);
    case Curve::LinearToEaseOut:
        return cubic(0.35, 0.91, 0.33, 0.97, t);
    case Curve::FastEaseInToSlowEaseOut:
        return fastEaseInToSlowEaseOut(t);
    case Curve::FastEaseInToSlowEaseOutFlipped:
        return 1.0 - fastEaseInToSlowEaseOut(1.0 - t);
    }
    return t;
}

// ---------------------------------------------------------------- AnimationController

double AnimationController::Simulation::x(double timeInSeconds) const
{
    const double t = std::clamp(timeInSeconds / durationS, 0.0, 1.0);
    if (t == 0.0)
        return begin;
    if (t == 1.0)
        return end;
    return begin + (end - begin) * transform(curve, t);
}

void AnimationController::forward()
{
    m_forward = true;
    animateToInternal(1.0, std::nullopt, Curve::Linear);
}

void AnimationController::reverse()
{
    m_forward = false;
    animateToInternal(0.0, std::nullopt, Curve::Linear);
}

void AnimationController::animateTo(double target, double durationUs, Curve curve)
{
    m_forward = true;
    animateToInternal(target, durationUs, curve);
}

void AnimationController::animateBack(double target, double durationUs, Curve curve)
{
    m_forward = false;
    animateToInternal(target, durationUs, curve);
}

void AnimationController::animateToInternal(double target, std::optional<double> duration, Curve curve)
{
    double simulationUs;
    if (!duration) {
        // Duration * fraction rounds to whole microseconds
        const double remainingFraction = std::abs(target - m_value) / 1.0;
        const double directionUs = m_forward ? durationUs : reverseDurationUs;
        simulationUs = std::round(directionUs * remainingFraction);
    } else if (target == m_value) {
        simulationUs = 0; // already at the target, don't animate
    } else {
        simulationUs = *duration;
    }
    stop();
    if (simulationUs == 0) {
        if (m_value != target)
            m_value = std::clamp(target, 0.0, 1.0);
        m_status = m_forward ? AnimationStatus::Completed : AnimationStatus::Dismissed;
        checkStatusChanged();
        return;
    }
    // _startSimulation (:861-872)
    m_sim = Simulation { m_value, target, simulationUs / 1e6, curve };
    ++m_serial;
    m_value = std::clamp(m_sim->x(0.0), 0.0, 1.0);
    m_status = m_forward ? AnimationStatus::Forward : AnimationStatus::Reverse;
    checkStatusChanged();
}

void AnimationController::setValue(double value)
{
    stop();
    internalSetValue(value);
    checkStatusChanged();
}

void AnimationController::internalSetValue(double value)
{
    m_value = std::clamp(value, 0.0, 1.0);
    if (m_value == 0.0)
        m_status = AnimationStatus::Dismissed;
    else if (m_value == 1.0)
        m_status = AnimationStatus::Completed;
    else
        m_status = m_forward ? AnimationStatus::Forward : AnimationStatus::Reverse;
}

void AnimationController::stop()
{
    m_sim.reset();
}

void AnimationController::tick(double elapsedSeconds)
{
    if (!m_sim)
        return;
    const Simulation sim = *m_sim;
    m_value = std::clamp(sim.x(elapsedSeconds), 0.0, 1.0);
    if (sim.isDone(elapsedSeconds)) {
        m_status = m_forward ? AnimationStatus::Completed : AnimationStatus::Dismissed;
        stop();
    }
    checkStatusChanged();
}

void AnimationController::checkStatusChanged()
{
    if (m_status == m_lastReported)
        return;
    m_lastReported = m_status;
    if (onStatusChanged)
        onStatusChanged(m_status);
}

// ---------------------------------------------------------------- LSQ velocity tracker

namespace {

double dot(const std::vector<double> &a, const std::vector<double> &b)
{
    double result = 0.0;
    for (size_t i = 0; i < a.size(); ++i)
        result += a[i] * b[i];
    return result;
}

// LeastSquaresSolver.solve (lsq_solver.dart:106-201), coefficients only
std::optional<std::vector<double>> lsqSolve(const std::vector<double> &x, const std::vector<double> &y,
                                            const std::vector<double> &w, int degree)
{
    if (degree > int(x.size()))
        return std::nullopt; // not enough data to fit a curve
    const size_t m = x.size();
    const size_t n = size_t(degree) + 1;
    std::vector<std::vector<double>> a(n, std::vector<double>(m)), q(n, std::vector<double>(m)),
            r(n, std::vector<double>(n));
    for (size_t h = 0; h < m; ++h) {
        a[0][h] = w[h];
        for (size_t i = 1; i < n; ++i)
            a[i][h] = a[i - 1][h] * x[h];
    }
    // Gram-Schmidt
    for (size_t j = 0; j < n; ++j) {
        q[j] = a[j];
        for (size_t i = 0; i < j; ++i) {
            const double d = dot(q[j], q[i]);
            for (size_t h = 0; h < m; ++h)
                q[j][h] = q[j][h] - d * q[i][h];
        }
        const double norm = std::sqrt(dot(q[j], q[j]));
        if (norm < 1e-10) // precisionErrorTolerance
            return std::nullopt;
        const double inverseNorm = 1.0 / norm;
        for (size_t h = 0; h < m; ++h)
            q[j][h] = q[j][h] * inverseNorm;
        for (size_t i = 0; i < n; ++i)
            r[j][i] = i < j ? 0.0 : dot(q[j], a[i]);
    }
    std::vector<double> wy(m);
    for (size_t h = 0; h < m; ++h)
        wy[h] = y[h] * w[h];
    std::vector<double> c(n);
    for (int i = int(n) - 1; i >= 0; --i) {
        c[i] = dot(q[i], wy);
        for (int j = int(n) - 1; j > i; --j)
            c[i] -= r[i][j] * c[j];
        c[i] /= r[i][i];
    }
    return c;
}

} // namespace

void LsqVelocityTracker::reset()
{
    m_samples = {};
    m_index = 0;
}

void LsqVelocityTracker::addPosition(double timestampMs, double x, double y)
{
    m_index = (m_index + 1) % int(m_samples.size());
    m_samples[m_index] = Sample { timestampMs, x, y };
}

VelocityEstimate LsqVelocityTracker::estimate(double nowMs) const
{
    VelocityEstimate e;
    const std::optional<Sample> &newest = m_samples[m_index];
    if (!newest)
        return e;
    // Stopwatch.elapsedMilliseconds is whole milliseconds (velocity_tracker.dart:181-189)
    if (std::floor(nowMs - newest->t) > 40.0)
        return e;
    // Durations are whole microseconds
    const auto us = [](double ms) { return std::llround(ms * 1000.0); };
    std::vector<double> xs, ys, ws, ts;
    Sample previous = *newest;
    Sample oldest = *newest;
    int index = m_index;
    int count = 0;
    do {
        const std::optional<Sample> &sample = m_samples[index];
        if (!sample)
            break;
        const double age = double(us(newest->t) - us(sample->t)) / 1000;
        const double delta = double(std::llabs(us(sample->t) - us(previous.t))) / 1000;
        previous = *sample;
        if (age > 100 || delta > 40)
            break;
        oldest = *sample;
        xs.push_back(sample->x);
        ys.push_back(sample->y);
        ws.push_back(1.0);
        ts.push_back(-age);
        index = (index == 0 ? int(m_samples.size()) : index) - 1;
        ++count;
    } while (count < int(m_samples.size()));
    e.offsetX = newest->x - oldest.x;
    e.offsetY = newest->y - oldest.y;
    if (count >= 3) {
        const auto xFit = lsqSolve(ts, xs, ws, 2);
        const auto yFit = lsqSolve(ts, ys, ws, 2);
        if (xFit && yFit) {
            e.vx = (*xFit)[1] * 1000; // per ms -> per s
            e.vy = (*yFit)[1] * 1000;
        }
    }
    return e;
}

double horizontalFlingVelocity(const VelocityEstimate &e)
{
    if (!(std::abs(e.vx) > kMinFlingVelocity && std::abs(e.offsetX) > kTouchSlop))
        return 0.0;
    return std::clamp(e.vx, -kMaxFlingVelocity, kMaxFlingVelocity);
}

bool backGestureAnimateForward(bool isCurrent, bool isActive, double velocity, double value)
{
    if (!isCurrent)
        return isActive; // already navigated away: only whether it is still in the stack counts
    if (std::abs(velocity) >= kBackMinFlingVelocity)
        return velocity <= 0;
    return value > 0.5;
}

} // namespace flutter
