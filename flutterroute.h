// Derived from Flutter (https://github.com/flutter/flutter): a C++ port of the behavior,
// constants and formulas of Flutter 3.41.7's CupertinoPageRoute: curves, AnimationController
// and the back swipe's release decision.
// Copyright 2014 The Flutter Authors. All rights reserved. Used under the BSD 3-Clause
// License, see THIRD_PARTY_NOTICES.md. The Qt integration and all changes are part of this
// project (MIT, see LICENSE).

#pragma once

#include "flutterphysics.h"

#include <array>
#include <functional>
#include <optional>

// Port of Flutter 3.41.7's Cupertino page transition pieces (docs/flutter-reference.md section 6,
// tools/flutter_ref.py): the curves with Flutter's cubic bisection, AnimationController
// with its interpolation simulation, the least-squares velocity tracker of the back swipe's
// HorizontalDragGestureRecognizer and the back swipe's release decision. No Qt in here;
// CupertinoNavigator (cupertinonavigator.cpp) builds the page stack on top of it.
// Units: controller values 0..1, durations in microseconds like Dart's Duration, times in
// seconds for simulations and milliseconds for touch timestamps.
namespace flutter {

// animation/curves.dart: Cubic (bisection, error bound 0.001, :365-421), ThreePointCubic
// (:444-500), FlippedCurve (:1230-1240) and the constants (:1500-1630)
enum class Curve {
    Linear,
    Ease,                            // Cubic(0.25, 0.1, 0.25, 1.0)
    EaseInToLinear,                  // Cubic(0.67, 0.03, 0.65, 0.09)
    LinearToEaseOut,                 // Cubic(0.35, 0.91, 0.33, 0.97)
    FastEaseInToSlowEaseOut,         // ThreePointCubic, midpoint (0.198, 0.541)
    FastEaseInToSlowEaseOutFlipped,  // its .flipped
};
// Curve.transform: 0 and 1 map to themselves
double transform(Curve curve, double t);

// cupertino/route.dart and widgets/routes.dart
constexpr double kTransitionDurationUs = 500000;    // CupertinoRouteTransitionMixin.kTransitionDuration, route.dart:155
constexpr double kDroppedSwipeDurationUs = 350000;  // _kDroppedSwipePageAnimationDuration, route.dart:35
constexpr double kBackGestureWidth = 20.0;          // _kBackGestureWidth, route.dart:31
constexpr double kBackMinFlingVelocity = 1.0;       // _kMinFlingVelocity (widths per second), route.dart:32
constexpr double kBarrierAlpha = 0x18 / 255.0;      // _kCupertinoPageTransitionBarrierColor, route.dart:48
constexpr double kShadowAlpha = 0x04 / 255.0;       // _CupertinoEdgeShadowDecoration, route.dart:925
constexpr double kShadowWidthFraction = 0.05;       // _CupertinoEdgeShadowPainter, route.dart:1066
constexpr double kParallax = -1.0 / 3.0;            // _kMiddleLeftTween, route.dart:68-71

enum class AnimationStatus { Dismissed, Forward, Reverse, Completed };
inline bool isAnimating(AnimationStatus s) { return s == AnimationStatus::Forward || s == AnimationStatus::Reverse; }

// AnimationController with lowerBound 0 and upperBound 1 (animation/animation_controller.dart),
// driven by tick(elapsed since the ticker's first frame). One status listener.
class AnimationController
{
public:
    double value() const { return m_value; }
    AnimationStatus status() const { return m_status; }
    bool isAnimating() const { return m_sim.has_value(); }
    // bumped on every _startSimulation, i.e. every time the ticker (re)starts
    int simulationSerial() const { return m_serial; }

    void forward();                                            // :470-485
    void reverse();                                            // :505-522
    void animateTo(double target, double durationUs, Curve curve);   // :586-601
    void animateBack(double target, double durationUs, Curve curve); // :620-638
    void setValue(double value);                               // :372-377 (stops)
    void stop();
    void tick(double elapsedSeconds);                          // _tick, :941-955

    double durationUs = kTransitionDurationUs;
    double reverseDurationUs = kTransitionDurationUs;
    std::function<void(AnimationStatus)> onStatusChanged;

private:
    // _InterpolationSimulation (:973-1000)
    struct Simulation {
        double begin, end, durationS;
        Curve curve;
        double x(double t) const;
        bool isDone(double t) const { return t > durationS; }
    };
    void animateToInternal(double target, std::optional<double> durationUs, Curve curve); // :640-684
    void internalSetValue(double value);                       // :410-422
    void checkStatusChanged();

    double m_value = 0.0;
    AnimationStatus m_status = AnimationStatus::Dismissed;
    AnimationStatus m_lastReported = AnimationStatus::Dismissed;
    bool m_forward = true; // _direction
    std::optional<Simulation> m_sim;
    int m_serial = 0;
};

// CurvedAnimation's _curveDirection (animation/animations.dart:419-425): the direction is
// kept from the start of a run until the parent reaches either end
inline std::optional<AnimationStatus> latchCurveDirection(std::optional<AnimationStatus> latch, AnimationStatus status)
{
    if (!isAnimating(status))
        return std::nullopt;
    return latch ? latch : std::optional<AnimationStatus>(status);
}

// VelocityTracker (gestures/velocity_tracker.dart:138-246) with LeastSquaresSolver
// (gestures/lsq_solver.dart:106-201): quadratic fit over at most 100 ms, stops at a gap
// over 40 ms, needs 3 samples. Used by the back swipe (HorizontalDragGestureRecognizer).
class LsqVelocityTracker
{
public:
    void reset();
    void addPosition(double timestampMs, double x, double y);
    // nowMs stands in for the stopwatch since the last sample (the 40 ms rule)
    VelocityEstimate estimate(double nowMs) const;

private:
    struct Sample { double t, x, y; };
    std::array<std::optional<Sample>, 20> m_samples {};
    int m_index = 0;
};

// HorizontalDragGestureRecognizer.isFlingGesture/considerFling (monodrag.dart:1006-1019):
// |vx| > 50 and |offset.dx| > 18, then clamped to +-8000; else 0
double horizontalFlingVelocity(const VelocityEstimate &estimate);

// _CupertinoBackGestureController.dragEnd (route.dart:851-882): true = animate forward,
// the page stays; false = pop. velocity in widths per second, positive = to the right.
bool backGestureAnimateForward(bool isCurrent, bool isActive, double velocity, double value);

} // namespace flutter
