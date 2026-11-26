// Derived from Flutter (https://github.com/flutter/flutter): a C++ port of the behavior,
// constants and formulas of Flutter 3.41.7's its iOS scroll physics (BouncingScrollPhysics, friction and spring
// simulations, velocity tracking).
// Copyright 2014 The Flutter Authors. All rights reserved. Used under the BSD 3-Clause
// License, see THIRD_PARTY_NOTICES.md. The Qt integration and all changes are part of this
// project (MIT, see LICENSE).

#pragma once

#include <array>
#include <cmath>
#include <limits>
#include <optional>

// Port of Flutter 3.41.7's iOS scroll physics (BouncingScrollPhysics, decelerationRate
// normal), following docs/flutter-reference.md and tools/flutter_ref.py line by line. No Qt in
// here: FlutterScroller feeds it touch deltas and frame times and writes the result back.
// Units: logical pixels, seconds for simulations, milliseconds for event timestamps.
// `pixels` grows towards the end of the content (Qt's contentY); a finger delta is
// positive when the finger moves down.
namespace flutter {

constexpr double kInf = std::numeric_limits<double>::infinity();

constexpr double kTouchSlop = 18.0;                 // gestures/constants.dart:65
constexpr double kMinFlingVelocity = 50.0;          // gestures/constants.dart:90
constexpr double kMaxFlingVelocity = 8000.0;        // gestures/constants.dart:95
constexpr double kBouncingMinFlingVelocity = kMinFlingVelocity * 2.0; // scroll_physics.dart:777
constexpr double kMinFlingDistance = kTouchSlop;    // scroll_physics.dart:457
constexpr double kDragStartMotionThreshold = 3.5;   // scroll_physics.dart:801
constexpr double kFrictionBase = 0.52;              // scroll_physics.dart:703-706 (normal)
constexpr double kFrictionDrag = 0.135;             // scroll_simulation.dart:53
constexpr double kMaxSpringTransferVelocity = 5000.0; // scroll_simulation.dart:81

// ScrollDragController (scroll_activity.dart:302-319), in ms
constexpr double kMomentumRetainStationaryMs = 20.0;
constexpr double kMomentumRetainVelocityFactor = 0.5;
constexpr double kMotionStoppedMs = 50.0;
constexpr double kBigThresholdBreakDistance = 24.0;

// IOSScrollViewFlingVelocityTracker (velocity_tracker.dart:142, 303)
constexpr int kTrackerSamples = 20;
constexpr double kAssumePointerMoveStoppedMs = 40.0;

// physics/tolerance.dart; ScrollPhysics.toleranceFor (scroll_physics.dart:439-445)
struct Tolerance {
    double distance = 1e-3;
    double time = 1e-3;
    double velocity = 1e-3;
};
Tolerance toleranceFor(double devicePixelRatio);

// physics/friction_simulation.dart:35-165 (constantDeceleration 0 on iOS)
class FrictionSimulation
{
public:
    FrictionSimulation(double drag, double position, double velocity);
    double x(double t) const;
    double dx(double t) const;
    double finalX() const { return m_x - m_v / m_dragLog; }
    double timeAtX(double x) const;
    bool isDone(double t) const { return std::abs(dx(t)) < tolerance.velocity; }
    Tolerance tolerance;

private:
    double m_drag;
    double m_dragLog;
    double m_x;
    double m_v;
    double m_finalTime = kInf; // must be inf while the constructor runs Newton on dx
};

// physics/spring_simulation.dart:40-44
struct SpringDescription {
    double mass;
    double stiffness;
    double damping;
    static SpringDescription withDampingRatio(double mass, double stiffness, double ratio);
};

// SpringSimulation + ScrollSpringSimulation (spring_simulation.dart:219-397)
class ScrollSpringSimulation
{
public:
    ScrollSpringSimulation(const SpringDescription &spring, double start, double end, double velocity);
    double x(double t) const { return isDone(t) ? m_end : m_end + solX(t); }
    double dx(double t) const { return solDx(t); }
    bool isDone(double t) const;
    Tolerance tolerance;

private:
    double solX(double t) const;
    double solDx(double t) const;
    enum class Kind { Critical, Overdamped, Underdamped } m_kind;
    double m_end;
    double m_r = 0, m_r1 = 0, m_r2 = 0, m_w = 0, m_c1 = 0, m_c2 = 0;
};

// widgets/scroll_simulation.dart:18-132
class BouncingScrollSimulation
{
public:
    BouncingScrollSimulation(double position, double velocity, double leading, double trailing,
                             const SpringDescription &spring, const Tolerance &tolerance);
    double x(double t) const;
    double dx(double t) const;
    bool isDone(double t) const;
    bool inSpring(double t) const { return t > m_springTime; }
    double springTime() const { return m_springTime; }

private:
    // picks the friction or the spring part for time t and the time offset to use
    template<typename F> auto pick(double t, F &&f) const;
    Tolerance m_tolerance;
    std::optional<FrictionSimulation> m_friction;
    std::optional<ScrollSpringSimulation> m_spring;
    double m_springTime = kInf;
};

extern const SpringDescription kDefaultSpring; // scroll_physics.dart:411-415: 0.5, 100, ratio 1.1

inline bool outOfRange(double pixels, double min, double max) { return pixels < min || pixels > max; }

// BouncingScrollPhysics.applyPhysicsToUserOffset (scroll_physics.dart:701-748)
double applyPhysicsToUserOffset(double pixels, double min, double max, double viewport, double offset);
// BouncingScrollPhysics.carriedMomentum (scroll_physics.dart:793-796)
double carriedMomentum(double existingVelocity);
// BouncingScrollPhysics.createBallisticSimulation (scroll_physics.dart:754-771);
// empty when Flutter would go idle
std::optional<BouncingScrollSimulation> createBallisticSimulation(double pixels, double min, double max,
                                                                  double velocity, double devicePixelRatio);

// ScrollDragController.update/end (scroll_activity.dart:334-442): start threshold and
// carried momentum. Timestamps in ms.
class ScrollDragController
{
public:
    ScrollDragController(double startTimestamp, double carriedVelocity);
    // finger delta of one move event -> offset to hand to applyPhysicsToUserOffset (0 = none)
    double update(double offset, double timestamp);
    // fling velocity in scroll direction (pixels grow) -> velocity for goBallistic
    double endVelocity(double velocity) const;

private:
    double m_carried;
    bool m_retainMomentum;
    double m_lastNonStationary;
    std::optional<double> m_offsetSinceLastStop = 0.0; // empty = threshold already broken
};

// IOSScrollViewFlingVelocityTracker (velocity_tracker.dart:295-397), both axes
struct VelocityEstimate {
    double vx = 0, vy = 0;           // lp/s, finger direction
    double offsetX = 0, offsetY = 0; // newest minus oldest sample
};

class IOSVelocityTracker
{
public:
    void reset();
    void addPosition(double timestampMs, double x, double y);
    // nowMs stands in for Flutter's stopwatch since the last sample (the 40 ms rule)
    VelocityEstimate estimate(double nowMs) const;
    bool empty() const { return m_count == 0; }
    double lastTimestamp() const { return m_samples[m_index].t; }

private:
    struct Sample { double t, x, y; };
    void velocityAt(int k, double &vx, double &vy) const;
    std::array<Sample, kTrackerSamples> m_samples {};
    int m_index = 0;
    int m_count = 0;
};

// VerticalDragGestureRecognizer.isFlingGesture/considerFling (monodrag.dart:942-962) with
// the Bouncing limits: primary (vertical) finger velocity, 0 if not a fling, else clamped
double verticalFlingVelocity(const VelocityEstimate &estimate);

} // namespace flutter
