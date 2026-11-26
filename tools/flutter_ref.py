#!/usr/bin/env python3
# Derived from Flutter (https://github.com/flutter/flutter), Copyright 2014 The Flutter Authors.
# All rights reserved. Used under the BSD 3-Clause License; see THIRD_PARTY_NOTICES.md.
# The rest of this project is licensed under the MIT License.
"""Reference port of Flutter's iOS scrolling and page-transition behavior (standard library only).

Flutter 3.41.7 (stable), framework commit cc0734ac716fbb8b90f3f9db8020958b1553afa7
(tag 3.41.7, 2026-04-15), Dart 3.11.5. Source: the Flutter SDK
(flutter/flutter, packages/flutter/lib/src/...).

Ported files (line numbers: see docs/flutter-reference.md):
  widgets/scroll_physics.dart        BouncingScrollPhysics, ScrollPhysics defaults
  widgets/scroll_simulation.dart     BouncingScrollSimulation
  widgets/scroll_activity.dart       ScrollDragController (start threshold, momentum), BallisticScrollActivity
  widgets/scroll_position_with_single_context.dart  applyUserOffset, goBallistic
  physics/friction_simulation.dart   FrictionSimulation (incl. Newton _finalTime)
  physics/spring_simulation.dart     SpringDescription, spring solutions, ScrollSpringSimulation
  physics/tolerance.dart             Tolerance
  gestures/constants.dart            kTouchSlop, kMinFlingVelocity, kMaxFlingVelocity
  gestures/monodrag.dart             isFlingGesture/considerFling (clamping), slop
  gestures/velocity_tracker.dart     IOSScrollViewFlingVelocityTracker, VelocityTracker (LSQ)
  gestures/lsq_solver.dart           LeastSquaresSolver
  cupertino/route.dart               CupertinoPageTransition, back gesture, shadow, barrier color
  animation/curves.dart              Cubic, ThreePointCubic, FlippedCurve, curve constants
  animation/animation_controller.dart _InterpolationSimulation, _tick
  widgets/routes.dart                barrierCurve, modal barrier

Units: logical pixels (lp), seconds internally, output time t_ms in milliseconds.
Scroll sign: pixels grows downward in the content (Flutter convention); finger delta
positive = finger moves down; velocity for fling/release is in scroll direction
(positive = pixels grows = finger moved up).

Cross-checked (2026-10-26) with `flutter test` against the real SDK classes
(BouncingScrollPhysics/-Simulation, ScrollDragController, Curves, velocity trackers,
CupertinoPageRoute push/pop and back swipe in a widget test): max. deviation <= 5e-7 lp
(rounding of the CSV output), same row count / same isDone time.

Usage: python3 tools/flutter_ref.py <cmd> [options]   (--help per command)
Output: CSV on stdout (first column t_ms), summary on stderr.
"""

import argparse
import math
import sys

# ---------------------------------------------------------------- Constants
K_TOUCH_SLOP = 18.0                 # gestures/constants.dart:65
K_MIN_FLING_VELOCITY = 50.0         # gestures/constants.dart:90  (lp/s)
K_MAX_FLING_VELOCITY = 8000.0       # gestures/constants.dart:95  (lp/s)
PRECISION_ERROR_TOLERANCE = 1e-10   # foundation/constants.dart:71

# BouncingScrollPhysics (widgets/scroll_physics.dart)
BOUNCING_MIN_FLING_VELOCITY = K_MIN_FLING_VELOCITY * 2.0   # :777 -> 100 lp/s
DRAG_START_MOTION_THRESHOLD = 3.5                           # :801
FRICTION_BASE = {"normal": 0.52, "fast": 0.26}              # :703-706
CONSTANT_DECELERATION = {"normal": 0.0, "fast": 1400.0}     # :764-767
MAX_FLING = {"normal": K_MAX_FLING_VELOCITY, "fast": K_MAX_FLING_VELOCITY * 8.0}  # :804-807

# ScrollDragController (widgets/scroll_activity.dart)
MOMENTUM_RETAIN_STATIONARY_S = 0.020       # :302
MOMENTUM_RETAIN_VELOCITY_FACTOR = 0.5      # :310
MOTION_STOPPED_S = 0.050                   # :315
BIG_THRESHOLD_BREAK_DISTANCE = 24.0        # :319

# BouncingScrollSimulation (widgets/scroll_simulation.dart)
FRICTION_DRAG = 0.135                      # :53
MAX_SPRING_TRANSFER_VELOCITY = 5000.0      # :81

# Cupertino (cupertino/route.dart)
BACK_GESTURE_WIDTH = 20.0                  # :31
BACK_MIN_FLING_VELOCITY = 1.0              # :32  screen widths/s
DROPPED_SWIPE_DURATION_S = 0.350           # :35
TRANSITION_DURATION_S = 0.500              # :155
BARRIER_ALPHA = 0x18 / 255.0               # :48  Color(0x18000000)
SHADOW_ALPHA = 0x04 / 255.0                # :925 Color(0x04000000) -> transparent
PARALLAX = -1.0 / 3.0                      # :70


# ---------------------------------------------------------------- Curves
class Cubic:
    """animation/curves.dart:365-421 (bisection, error bound 0.001)."""
    ERR = 0.001  # :396

    def __init__(self, a, b, c, d):
        self.a, self.b, self.c, self.d = a, b, c, d

    @staticmethod
    def _ev(a, b, m):
        return 3 * a * (1 - m) * (1 - m) * m + 3 * b * (1 - m) * m * m + m * m * m

    def _internal(self, t):
        start, end = 0.0, 1.0
        while True:
            mid = (start + end) / 2
            est = self._ev(self.a, self.c, mid)
            if abs(t - est) < self.ERR:
                return self._ev(self.b, self.d, mid)
            if est < t:
                start = mid
            else:
                end = mid

    def transform(self, t):  # curves.dart:92-97
        if t == 0.0 or t == 1.0:
            return t
        return self._internal(t)


class ThreePointCubic:
    """animation/curves.dart:444-500."""

    def __init__(self, a1, b1, mid, a2, b2):
        self.a1, self.b1, self.mid, self.a2, self.b2 = a1, b1, mid, a2, b2

    def transform(self, t):
        if t == 0.0 or t == 1.0:
            return t
        mx, my = self.mid
        first = t < mx
        sx = mx if first else 1.0 - mx
        sy = my if first else 1.0 - my
        st = (t - (0.0 if first else mx)) / sx
        if first:
            return Cubic(self.a1[0] / sx, self.a1[1] / sy, self.b1[0] / sx, self.b1[1] / sy).transform(st) * sy
        return Cubic((self.a2[0] - mx) / sx, (self.a2[1] - my) / sy,
                     (self.b2[0] - mx) / sx, (self.b2[1] - my) / sy).transform(st) * sy + my


class Flipped:
    """animation/curves.dart:1230-1240."""

    def __init__(self, c):
        self.c = c

    def transform(self, t):
        if t == 0.0 or t == 1.0:
            return t
        return 1.0 - self.c.transform(1.0 - t)


EASE = Cubic(0.25, 0.1, 0.25, 1.0)                       # curves.dart:1513
EASE_IN_TO_LINEAR = Cubic(0.67, 0.03, 0.65, 0.09)        # curves.dart:1527
LINEAR_TO_EASE_OUT = Cubic(0.35, 0.91, 0.33, 0.97)       # curves.dart:1630
FAST_EASE_IN_TO_SLOW_EASE_OUT = ThreePointCubic(         # curves.dart:1500-1506
    (0.056, 0.024), (0.108, 0.3085), (0.198, 0.541), (0.3655, 1.0), (0.5465, 0.989))


# ---------------------------------------------------------------- Physics
class Tolerance:
    def __init__(self, distance=1e-3, time=1e-3, velocity=1e-3):  # tolerance.dart:14-20
        self.distance, self.time, self.velocity = distance, time, velocity


def tolerance_for(dpr):
    """ScrollPhysics.toleranceFor, scroll_physics.dart:439-445."""
    return Tolerance(velocity=1.0 / (0.050 * dpr), distance=1.0 / dpr)


def _newton(initial, target, f, df, iterations):  # friction_simulation.dart:15-27
    g = initial
    for _ in range(iterations):
        g = g - (f(g) - target) / df(g)
    return g


class FrictionSimulation:
    """physics/friction_simulation.dart:35-165."""

    def __init__(self, drag, position, velocity, tolerance=None, constant_deceleration=0.0):
        self.tolerance = tolerance or Tolerance()
        self._drag = drag
        self._drag_log = math.log(drag)
        self._x = position
        self._v = velocity
        sign = (velocity > 0) - (velocity < 0)
        self._cd = constant_deceleration * sign
        self._final_time = math.inf  # must be inf during Newton (lines 97-98)
        self._final_time = _newton(
            0.0, 0.0, self.dx,
            lambda t: self._v * math.pow(self._drag, t) * self._drag_log - self._cd, 10)

    def x(self, t):
        if t > self._final_time:
            return self.final_x
        return (self._x + self._v * math.pow(self._drag, t) / self._drag_log
                - self._v / self._drag_log - (self._cd / 2) * t * t)

    def dx(self, t):
        if t > self._final_time:
            return 0.0
        return self._v * math.pow(self._drag, t) - self._cd * t

    @property
    def final_x(self):
        if self._cd == 0:
            return self._x - self._v / self._drag_log
        return self.x(self._final_time)

    def time_at_x(self, x):
        if x == self._x:
            return 0.0
        fx = self.final_x
        if self._v == 0.0 or ((x < self._x or x > fx) if self._v > 0 else (x > self._x or x < fx)):
            return math.inf
        return _newton(0.0, x, self.x, self.dx, 10)

    def is_done(self, t):
        return abs(self.dx(t)) < self.tolerance.velocity


class SpringDescription:
    def __init__(self, mass, stiffness, damping):
        self.mass, self.stiffness, self.damping = mass, stiffness, damping

    @classmethod
    def with_damping_ratio(cls, mass, stiffness, ratio=1.0):  # spring_simulation.dart:40-44
        return cls(mass, stiffness, ratio * 2.0 * math.sqrt(mass * stiffness))


DEFAULT_SPRING = SpringDescription.with_damping_ratio(0.5, 100.0, 1.1)   # scroll_physics.dart:411-415
FAST_SPRING = SpringDescription.with_damping_ratio(0.3, 75.0, 1.3)       # scroll_physics.dart:813


def _epow(x):
    return math.pow(math.e, x)


class _Critical:  # spring_simulation.dart:303-328
    type = "critical"

    def __init__(self, s, dist, vel):
        self.r = -s.damping / (2.0 * s.mass)
        self.c1 = dist
        self.c2 = vel - self.r * dist

    def x(self, t):
        return (self.c1 + self.c2 * t) * _epow(self.r * t)

    def dx(self, t):
        p = _epow(self.r * t)
        return self.r * (self.c1 + self.c2 * t) * p + self.c2 * p


class _Overdamped:  # spring_simulation.dart:330-360
    type = "overdamped"

    def __init__(self, s, dist, vel):
        cmk = s.damping * s.damping - 4 * s.mass * s.stiffness
        self.r1 = (-s.damping - math.sqrt(cmk)) / (2.0 * s.mass)
        self.r2 = (-s.damping + math.sqrt(cmk)) / (2.0 * s.mass)
        self.c2 = (vel - self.r1 * dist) / (self.r2 - self.r1)
        self.c1 = dist - self.c2

    def x(self, t):
        return self.c1 * _epow(self.r1 * t) + self.c2 * _epow(self.r2 * t)

    def dx(self, t):
        return self.c1 * self.r1 * _epow(self.r1 * t) + self.c2 * self.r2 * _epow(self.r2 * t)


class _Underdamped:  # spring_simulation.dart:362-397
    type = "underdamped"

    def __init__(self, s, dist, vel):
        self.w = math.sqrt(4.0 * s.mass * s.stiffness - s.damping * s.damping) / (2.0 * s.mass)
        self.r = -(s.damping / 2.0 / s.mass)
        self.c1 = dist
        self.c2 = (vel - self.r * dist) / self.w

    def x(self, t):
        return _epow(self.r * t) * (self.c1 * math.cos(self.w * t) + self.c2 * math.sin(self.w * t))

    def dx(self, t):
        p = _epow(self.r * t)
        c, s = math.cos(self.w * t), math.sin(self.w * t)
        return p * (self.c2 * self.w * c - self.c1 * self.w * s) + self.r * p * (self.c2 * s + self.c1 * c)


def _spring_solution(s, dist, vel):  # spring_simulation.dart:286-296
    d = s.damping * s.damping - 4 * s.mass * s.stiffness
    if d > 0.0:
        return _Overdamped(s, dist, vel)
    if d < 0.0:
        return _Underdamped(s, dist, vel)
    return _Critical(s, dist, vel)


def _near_zero(a, eps):  # physics/utils.dart
    return (a > -eps and a < eps) or a == 0.0


class ScrollSpringSimulation:
    """SpringSimulation + ScrollSpringSimulation, spring_simulation.dart:219-281."""

    def __init__(self, spring, start, end, velocity, tolerance=None):
        self.tolerance = tolerance or Tolerance()
        self._end = end
        self._sol = _spring_solution(spring, start - end, velocity)

    def is_done(self, t):
        return (_near_zero(self._sol.x(t), self.tolerance.distance)
                and _near_zero(self._sol.dx(t), self.tolerance.velocity))

    def x(self, t):
        return self._end if self.is_done(t) else self._end + self._sol.x(t)

    def dx(self, t):
        return self._sol.dx(t)


class BouncingScrollSimulation:
    """widgets/scroll_simulation.dart:18-132."""

    def __init__(self, position, velocity, leading, trailing, spring, constant_deceleration=0.0, tolerance=None):
        assert leading <= trailing
        self.tolerance = tolerance or Tolerance()
        self.leading, self.trailing, self.spring = leading, trailing, spring
        self._friction = None
        self.spring_start_velocity = None
        if position < leading:
            self._spring = self._sim(position, velocity, leading)
            self._spring_time = -math.inf
        elif position > trailing:
            self._spring = self._sim(position, velocity, trailing)
            self._spring_time = -math.inf
        else:
            self._friction = FrictionSimulation(FRICTION_DRAG, position, velocity,
                                                constant_deceleration=constant_deceleration)
            fx = self._friction.final_x
            if velocity > 0.0 and fx > trailing:
                self._spring_time = self._friction.time_at_x(trailing)
                v = min(self._friction.dx(self._spring_time), MAX_SPRING_TRANSFER_VELOCITY)
                self.spring_start_velocity = v
                self._spring = self._sim(trailing, v, trailing)
            elif velocity < 0.0 and fx < leading:
                self._spring_time = self._friction.time_at_x(leading)
                # Original: math.min(dx, 5000) -- NO limit for negative dx (line 70)
                v = min(self._friction.dx(self._spring_time), MAX_SPRING_TRANSFER_VELOCITY)
                self.spring_start_velocity = v
                self._spring = self._sim(leading, v, leading)
            else:
                self._spring_time = math.inf
                self._spring = None

    def _sim(self, x, dx, end):
        return ScrollSpringSimulation(self.spring, x, end, dx)

    def _pick(self, t):
        if t > self._spring_time:
            off = self._spring_time if math.isfinite(self._spring_time) else 0.0
            sim = self._spring
        else:
            off = 0.0
            sim = self._friction
        sim.tolerance = self.tolerance
        return sim, off

    def phase(self, t):
        return "spring" if t > self._spring_time else "friction"

    def x(self, t):
        s, o = self._pick(t)
        return s.x(t - o)

    def dx(self, t):
        s, o = self._pick(t)
        return s.dx(t - o)

    def is_done(self, t):
        s, o = self._pick(t)
        return s.is_done(t - o)


def out_of_range(p, lo, hi):
    return p < lo or p > hi


def friction_factor(fraction, rate="normal"):
    """scroll_physics.dart:701-707."""
    return math.pow(1 - fraction, 2) * FRICTION_BASE[rate]


def _apply_friction(extent_outside, abs_delta, gamma):  # scroll_physics.dart:736-748
    total = 0.0
    if extent_outside > 0:
        delta_to_limit = extent_outside / gamma
        if abs_delta < delta_to_limit:
            return abs_delta * gamma
        total += extent_outside
        abs_delta -= delta_to_limit
    return total + abs_delta


def apply_physics_to_user_offset(pixels, lo, hi, viewport, offset, rate="normal"):
    """scroll_physics.dart:709-734. offset = finger delta (positive = finger moves down)."""
    assert offset != 0.0
    if not out_of_range(pixels, lo, hi):
        return offset
    past_start = max(lo - pixels, 0.0)
    past_end = max(pixels - hi, 0.0)
    past = max(past_start, past_end)
    easing = (past_start > 0.0 and offset < 0.0) or (past_end > 0.0 and offset > 0.0)
    fr = friction_factor((past - abs(offset)) / viewport, rate) if easing else friction_factor(past / viewport, rate)
    direction = math.copysign(1.0, offset)
    if easing and rate == "fast":
        return direction * abs(offset)
    return direction * _apply_friction(past, abs(offset), fr)


def carried_momentum(existing_velocity):
    """scroll_physics.dart:793-796."""
    if existing_velocity == 0:
        return 0.0
    return math.copysign(min(0.000816 * math.pow(abs(existing_velocity), 1.967), 40000.0), existing_velocity)


def create_ballistic(pixels, lo, hi, velocity, dpr=3.0, rate="normal"):
    """BouncingScrollPhysics.createBallisticSimulation, scroll_physics.dart:754-771."""
    tol = tolerance_for(dpr)
    if abs(velocity) >= tol.velocity or out_of_range(pixels, lo, hi):
        return BouncingScrollSimulation(
            pixels, velocity, lo, hi, FAST_SPRING if rate == "fast" else DEFAULT_SPRING,
            constant_deceleration=CONSTANT_DECELERATION[rate], tolerance=tol)
    return None


def gesture_fling_velocity(finger_velocity_px_s, finger_offset_px, rate="normal"):
    """Recognizer level (monodrag.dart:942-962) + sign flip (scroll_activity.dart:424).

    finger_velocity: VelocityEstimate.pixelsPerSecond.dy (positive = finger moves down).
    finger_offset:   VelocityEstimate.offset.dy (distance over the tracker's samples).
    Returns: scroll velocity for goBallistic (positive = pixels grows).
    """
    if not (abs(finger_velocity_px_s) > BOUNCING_MIN_FLING_VELOCITY and abs(finger_offset_px) > K_TOUCH_SLOP):
        return 0.0
    mx = MAX_FLING[rate]
    return -max(-mx, min(mx, finger_velocity_px_s))


def run_ballistic(pixels, lo, hi, velocity, dt, dpr=3.0, rate="normal", t_limit=30.0):
    """Emulates BallisticScrollActivity + AnimationController._tick (animation_controller.dart:941-955).

    Returns a list of (t, pixels, velocity, phase). After isDone -> goBallistic(0.0)
    (scroll_activity.dart:637-643), as long as a new simulation is created.
    """
    rows = []
    t_global = 0.0
    sim = create_ballistic(pixels, lo, hi, velocity, dpr, rate)
    if sim is None:
        rows.append((0.0, pixels, 0.0, "idle"))
        return rows, None
    info = sim
    while sim is not None and t_global <= t_limit:
        n = 0
        while True:
            t = n * dt
            p = sim.x(t)
            done = sim.is_done(t)
            rows.append((t_global + t, p, sim.dx(t) if not done else 0.0, sim.phase(t)))
            if done:
                break
            n += 1
            if t_global + t > t_limit:
                break
        t_global += n * dt
        pixels = p
        sim = create_ballistic(pixels, lo, hi, 0.0, dpr, rate)
        if sim is not None:
            rows.pop()  # the same frame is emitted by the new simulation at t=0
    return rows, info


# ---------------------------------------------------------------- Drag controller
class DragController:
    """ScrollDragController.update (scroll_activity.dart:334-416), without axis reversal."""

    def __init__(self, start_ts, threshold=DRAG_START_MOTION_THRESHOLD, carried_velocity=None):
        self.threshold = threshold
        self.carried = carried_velocity
        self.retain = carried_velocity is not None and carried_velocity != 0.0
        self.last_non_stationary = start_ts
        self.since_stop = None if threshold is None else 0.0

    def _maybe_lose_momentum(self, offset, ts):
        if self.retain and offset == 0.0 and (ts is None or ts - self.last_non_stationary > MOMENTUM_RETAIN_STATIONARY_S):
            self.retain = False

    def _adjust(self, offset, ts):
        if ts is None:
            return offset
        if offset == 0.0:
            if self.threshold is not None and self.since_stop is None and ts - self.last_non_stationary > MOTION_STOPPED_S:
                self.since_stop = 0.0
            return 0.0
        if self.since_stop is None:
            return offset
        self.since_stop += offset
        if abs(self.since_stop) > self.threshold:
            self.since_stop = None
            if abs(offset) > BIG_THRESHOLD_BREAK_DISTANCE:
                return offset
            return math.copysign(min(self.threshold / 3.0, abs(offset)), offset)
        return 0.0

    def update(self, offset, ts):
        if offset != 0.0:
            self.last_non_stationary = ts
        self._maybe_lose_momentum(offset, ts)
        return self._adjust(offset, ts)

    def end_velocity(self, scroll_velocity):
        """scroll_activity.dart:430-441 (velocity already in scroll direction)."""
        v = scroll_velocity
        if self.retain:
            same = (v > 0) - (v < 0) == (self.carried > 0) - (self.carried < 0)
            if same and abs(v) > abs(self.carried) * MOMENTUM_RETAIN_VELOCITY_FACTOR:
                v += self.carried
        return v


# ---------------------------------------------------------------- Velocity tracker
def ios_velocity_estimate(samples):
    """IOSScrollViewFlingVelocityTracker.getVelocityEstimate, velocity_tracker.dart:295-397.

    samples: list of (t_s, pos) in order; only the last 20 count.
    The caller must apply the 40 ms stopwatch rule (line 350) (wall clock since the last sample).
    Returns (velocity_px_s, offset_px).
    """
    buf = samples[-20:]

    def vel_at(k):  # k = 0 newest pair, -1, -2 older ones
        e = len(buf) - 1 + k
        s = e - 1
        if s < 0 or e < 0:
            return 0.0
        dt_us = round((buf[e][0] - buf[s][0]) * 1e6)
        return (buf[e][1] - buf[s][1]) * 1000 / (dt_us / 1000) if dt_us > 0 else 0.0

    v = vel_at(-2) * 0.6 + vel_at(-1) * 0.35 + vel_at(0) * 0.05
    return v, buf[-1][1] - buf[0][1]


def lsq_velocity_estimate(samples):
    """VelocityTracker.getVelocityEstimate (velocity_tracker.dart:171-246) + LeastSquaresSolver (lsq_solver.dart:106-201)."""
    if not samples:
        return None
    buf = samples[-20:]
    newest = buf[-1]
    prev = newest
    xs, ws, ts = [], [], []
    oldest = newest
    for smp in reversed(buf):
        age = round((newest[0] - smp[0]) * 1e6) / 1000.0
        delta = abs(round((smp[0] - prev[0]) * 1e6)) / 1000.0
        prev = smp
        if age > 100 or delta > 40:
            break
        oldest = smp
        xs.append(smp[1])
        ws.append(1.0)
        ts.append(-age)
    if len(xs) >= 3:
        coef = _lsq_solve(ts, xs, ws, 2)
        if coef is not None:
            return coef[1] * 1000.0, newest[1] - oldest[1]
    return 0.0, newest[1] - oldest[1]


def _lsq_solve(x, y, w, degree):
    if degree > len(x):
        return None
    m, n = len(x), degree + 1
    a = [[0.0] * m for _ in range(n)]
    for h in range(m):
        a[0][h] = w[h]
        for i in range(1, n):
            a[i][h] = a[i - 1][h] * x[h]
    q = [[0.0] * m for _ in range(n)]
    r = [[0.0] * n for _ in range(n)]
    dot = lambda u, v: sum(u[k] * v[k] for k in range(m))
    for j in range(n):
        q[j] = a[j][:]
        for i in range(j):
            d = dot(q[j], q[i])
            q[j] = [q[j][h] - d * q[i][h] for h in range(m)]
        norm = math.sqrt(dot(q[j], q[j]))
        if norm < PRECISION_ERROR_TOLERANCE:
            return None
        q[j] = [v / norm for v in q[j]]
        for i in range(n):
            r[j][i] = 0.0 if i < j else dot(q[j], a[i])
    wy = [y[h] * w[h] for h in range(m)]
    c = [0.0] * n
    for i in range(n - 1, -1, -1):
        c[i] = dot(q[i], wy)
        for j in range(n - 1, i, -1):
            c[i] -= r[i][j] * c[j]
        c[i] /= r[i][i]
    return c


# ---------------------------------------------------------------- Output
def out(rows, header):
    w = sys.stdout.write
    w(",".join(header) + "\n")
    for row in rows:
        w(",".join(_fmt(v) for v in row) + "\n")


def _fmt(v):
    if isinstance(v, str):
        return v
    return format(v + 0.0, ".10g")


def info(msg):
    sys.stderr.write(msg + "\n")


# ---------------------------------------------------------------- Commands
def cmd_overdrag(a):
    pts = [float(p) for p in a.drag.split(":")]
    if len(pts) < 2:
        sys.exit("--drag needs at least start:end")
    step = a.finger_speed / a.event_hz
    dt = 1.0 / a.event_hz
    # generate finger positions as events
    fingers = [pts[0]]
    for p0, p1 in zip(pts, pts[1:]):
        n = max(1, int(math.ceil(abs(p1 - p0) / step)))
        for k in range(1, n + 1):
            fingers.append(p0 + (p1 - p0) * k / n)
    pixels = a.pixels if a.pixels is not None else a.min
    rows = [(0.0, fingers[0], pixels, -pixels if pixels < a.min else max(0.0, pixels - a.max))]
    ctrl = DragController(0.0, None if a.no_threshold else DRAG_START_MOTION_THRESHOLD)
    slop_left = K_TOUCH_SLOP if a.slop else None
    acc = 0.0
    samples = [(0.0, fingers[0])]
    for i in range(1, len(fingers)):
        ts = i * dt
        delta = fingers[i] - fingers[i - 1]
        samples.append((ts, fingers[i]))
        if slop_left is not None:
            acc += delta
            if abs(acc) > slop_left:      # monodrag.dart:704-710 + 805-808 (DragStartBehavior.start)
                slop_left = None          # the event that crosses the threshold is swallowed entirely
                ctrl = DragController(ts, ctrl.threshold)
            delta = 0.0
        else:
            delta = ctrl.update(delta, ts)
        if delta != 0.0:
            pixels = pixels - apply_physics_to_user_offset(pixels, a.min, a.max, a.viewport, delta, a.rate)
        over = (a.min - pixels) if pixels < a.min else max(0.0, pixels - a.max)
        rows.append((ts * 1000.0, fingers[i], pixels, over))
    out(rows, ["t_ms", "finger_px", "pixels", "overscroll_px"])
    v, off = ios_velocity_estimate(samples)
    info(f"# End: pixels={pixels:.4f}, finger distance={fingers[-1]-fingers[0]:.1f} lp, "
         f"iOS tracker v={v:.1f} lp/s (finger), fling v (scroll)={gesture_fling_velocity(v, off, a.rate):.1f} lp/s")


def _ballistic_cmd(a, velocity):
    v = velocity
    if not a.raw:
        mx = MAX_FLING[a.rate]
        if abs(v) <= BOUNCING_MIN_FLING_VELOCITY:
            v = 0.0
        v = max(-mx, min(mx, v))
        if a.carried:
            held = a.carried
            cv = carried_momentum(held)
            ctrl = DragController(0.0, carried_velocity=cv)
            v = ctrl.end_velocity(v)
    rows, sim = run_ballistic(a.pixels, a.min, a.max, v, a.dt_ms / 1000.0, a.dpr, a.rate)
    out([(r[0] * 1000.0, r[1], r[2], r[3]) for r in rows], ["t_ms", "pixels", "velocity", "phase"])
    tol = tolerance_for(a.dpr)
    msg = f"# v_start={v:.3f} lp/s, tol.v={tol.velocity:.4f} lp/s, tol.d={tol.distance:.4f} lp"
    if sim is None:
        msg += ", no simulation (idle)"
    else:
        if sim._friction is not None:
            msg += f", friction.finalX={sim._friction.final_x:.3f}"
        if math.isfinite(sim._spring_time):
            msg += f", springTime={sim._spring_time*1000:.3f} ms, v_transfer={sim.spring_start_velocity:.3f}"
        msg += f", end t={rows[-1][0]*1000:.3f} ms at pixels={rows[-1][1]:.4f}"
    info(msg)


def cmd_fling(a):
    _ballistic_cmd(a, a.velocity)


def cmd_release(a):
    _ballistic_cmd(a, a.velocity)


def _route_rows(forward, dt):
    """Push: controller.forward() 0->1, pop: reverse() 1->0, each 500 ms linear (routes.dart:148, 232-242)."""
    rows = []
    n_end = int(math.ceil(TRANSITION_DURATION_S / dt - 1e-9))
    for n in range(n_end + 1):
        t = min(n * dt, TRANSITION_DURATION_S)
        f = t / TRANSITION_DURATION_S
        v = f if forward else 1.0 - f
        if forward:   # CurvedAnimation direction stays latched until the end (animations.dart:419-425)
            prim = FAST_EASE_IN_TO_SLOW_EASE_OUT.transform(v)
            sec = LINEAR_TO_EASE_OUT.transform(v)
        else:
            prim = Flipped(FAST_EASE_IN_TO_SLOW_EASE_OUT).transform(v)
            sec = EASE_IN_TO_LINEAR.transform(v)
        shadow = LINEAR_TO_EASE_OUT.transform(v)   # no reverseCurve (route.dart:543-546)
        barrier = EASE.transform(v)                # routes.dart:1872, 2306-2312
        rows.append((t * 1000.0, v, 1.0 - prim, PARALLAX * sec, shadow * SHADOW_ALPHA, barrier * BARRIER_ALPHA))
    return rows


ROUTE_HEADER = ["t_ms", "controller", "top_dx_frac", "bottom_dx_frac", "shadow_alpha", "barrier_alpha"]


def cmd_route(a):
    rows = _route_rows(not a.reverse, a.dt_ms / 1000.0)
    out(rows, ROUTE_HEADER)
    info("# top_dx_frac: top (new) page, fraction of the width (1 = fully off to the right). "
         "bottom_dx_frac: bottom page (0..-1/3). shadow_alpha: alpha of the edge shadow (black, gradient 5% of the width). "
         "barrier_alpha: dimming over the bottom page (black).")


def backswipe_decision(width, release_x, finger_velocity, raw=False, drag_distance=None):
    """_CupertinoBackGestureController.dragEnd, route.dart:851-912.

    release_x: offset of the top page in lp at release -> controller.value = 1 - x/width.
    finger_velocity: horizontal finger velocity in lp/s (positive = to the right).
    """
    value = min(1.0, max(0.0, 1.0 - release_x / width))
    v = finger_velocity
    if not raw:  # HorizontalDragGestureRecognizer: isFlingGesture + clamping (monodrag.dart:1007-1019)
        dist = release_x if drag_distance is None else drag_distance
        if not (abs(v) > K_MIN_FLING_VELOCITY and abs(dist) > K_TOUCH_SLOP):
            v = 0.0
        v = max(-K_MAX_FLING_VELOCITY, min(K_MAX_FLING_VELOCITY, v))
    vel = v / width  # route.dart:764 widths per second
    if abs(vel) >= BACK_MIN_FLING_VELOCITY:
        forward = vel <= 0
        reason = f"|v|={abs(vel):.3f} widths/s >= 1.0 -> by direction"
    else:
        forward = value > 0.5
        reason = f"|v|={abs(vel):.3f} widths/s < 1.0 -> by position (value {value:.3f} > 0.5?)"
    return value, vel, forward, reason


def cmd_backswipe(a):
    value, vel, forward, reason = backswipe_decision(a.width, a.release_x, a.velocity, a.raw, a.fling_offset)
    target = 1.0 if forward else 0.0
    dt = a.dt_ms / 1000.0
    rows = []
    if value == target:
        rows.append((0.0, value, (1 - value) * a.width, PARALLAX * value * a.width,
                     SHADOW_ALPHA * value, BARRIER_ALPHA * EASE.transform(value)))
    else:
        n_end = int(math.ceil(DROPPED_SWIPE_DURATION_S / dt - 1e-9))
        for n in range(n_end + 1):
            t = min(n * dt, DROPPED_SWIPE_DURATION_S)
            f = t / DROPPED_SWIPE_DURATION_S
            c = value if f == 0.0 else target if f == 1.0 else value + (target - value) * FAST_EASE_IN_TO_SLOW_EASE_OUT.transform(f)
            # linearTransition stays active during the settle animation (route.dart:899-911):
            rows.append((t * 1000.0, c, (1 - c) * a.width, PARALLAX * c * a.width,
                         SHADOW_ALPHA * c, BARRIER_ALPHA * EASE.transform(c)))
    out(rows, ["t_ms", "controller", "top_dx_px", "bottom_dx_px", "shadow_alpha", "barrier_alpha"])
    info(f"# Decision: {'cancel (page stays)' if forward else 'complete (pop)'}; {reason}; "
         f"fixed duration {DROPPED_SWIPE_DURATION_S*1000:.0f} ms, curve fastEaseInToSlowEaseOut")


def cmd_velocity(a):
    samples = []
    for tok in a.samples.split(","):
        t, p = tok.split(":")
        samples.append((float(t) / 1000.0, float(p)))
    vi, oi = ios_velocity_estimate(samples)
    vl, ol = lsq_velocity_estimate(samples)
    out([(samples[-1][0] * 1000.0, vi, oi, gesture_fling_velocity(vi, oi), vl, ol)],
        ["t_ms", "ios_v", "ios_offset", "scroll_fling_v_ios", "lsq_v", "lsq_offset"])


def cmd_selftest(_a):
    ok = True

    def check(name, cond, detail=""):
        nonlocal ok
        ok &= bool(cond)
        info(f"{'OK  ' if cond else 'FAIL'} {name} {detail}")

    # Spring
    s = DEFAULT_SPRING
    check("Default spring is overdamped", s.damping ** 2 - 4 * s.mass * s.stiffness > 0, f"c={s.damping:.4f}")
    # Fling inside the range: settles within the range
    rows, _ = run_ballistic(0, 0, 50000, 3000, 0.001)
    fr = FrictionSimulation(FRICTION_DRAG, 0, 3000)
    check("Fling 3000 ends (isDone)", rows[-1][3] == "friction" and rows[-1][0] < 10, f"t={rows[-1][0]:.3f}s")
    check("Fling distance ~ v/ln(1/0.135)", abs(fr.final_x - 3000 / -math.log(0.135)) < 1e-9, f"{fr.final_x:.2f}")
    # Fling past the edge -> spring -> ends exactly at max
    rows, sim = run_ballistic(4900, 0, 5000, 3000, 0.001)
    check("Fling past the edge ends exactly at max", rows[-1][1] == 5000.0, f"x={rows[-1][1]}")
    check("Transition to spring", math.isfinite(sim._spring_time) and any(r[3] == "spring" for r in rows))
    check("Overshoot > 0", max(r[1] for r in rows) > 5000.0, f"max={max(r[1] for r in rows):.2f}")
    # Release from overscroll
    rows, _ = run_ballistic(-120, 0, 5000, 0, 0.001)
    check("Release ends exactly at min", rows[-1][1] == 0.0, f"t={rows[-1][0]*1000:.0f} ms")
    check("Release without overshoot (overdamped)", all(r[1] <= 0.0 for r in rows))
    # No ballistic at rest
    check("No ballistic at v=0 within the range", create_ballistic(100, 0, 5000, 0.0) is None)
    # Overdrag friction
    g = 0.52 * (1 - 100 / 932) ** 2
    check("Friction 0.52*(1-100/932)^2 at 100 lp overscroll", abs(apply_physics_to_user_offset(-100, 0, 5000, 932, 1.0) - g) < 1e-12)
    check("Pitfall: first event past the edge is almost 1:1", apply_physics_to_user_offset(-0.1, 0, 5000, 932, 5.0) > 4.7)
    check("No friction within the range", apply_physics_to_user_offset(10, 0, 5000, 932, 5.0) == 5.0)
    # Curves
    check("fastEaseInToSlowEaseOut(0.198) ~ 0.541", abs(FAST_EASE_IN_TO_SLOW_EASE_OUT.transform(0.198) - 0.541) < 2e-3)
    rr = _route_rows(True, 0.001)
    check("Route forward ends at 0/-1/3", rr[-1][2] == 0.0 and abs(rr[-1][3] + 1 / 3) < 1e-12)
    rr = _route_rows(False, 0.001)
    check("Route reverse ends at 1/0", rr[-1][2] == 1.0 and rr[-1][3] == 0.0)
    # Back swipe
    check("Back swipe 200/430 v=500 -> complete", backswipe_decision(430, 200, 500)[2] is False)
    check("Back swipe 100/430 v=0 -> cancel", backswipe_decision(430, 100, 0)[2] is True)
    check("Back swipe 300/430 v=-500 -> cancel", backswipe_decision(430, 300, -500)[2] is True)
    # Tracker
    smp = [(i * 0.008, i * 10.0) for i in range(10)]
    check("iOS tracker, constant motion 1250 lp/s", abs(ios_velocity_estimate(smp)[0] - 1250) < 1e-6)
    check("LSQ tracker, constant motion 1250 lp/s", abs(lsq_velocity_estimate(smp)[0] - 1250) < 1e-6)
    check("Fling v is clamped", gesture_fling_velocity(-20000, -100) == 8000.0)
    info("SELFTEST " + ("PASSED" if ok else "FAILED"))
    sys.exit(0 if ok else 1)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)

    def common_scroll(sp):
        sp.add_argument("--min", type=float, default=0.0, help="minScrollExtent (lp)")
        sp.add_argument("--max", type=float, default=5000.0, help="maxScrollExtent = content height - viewport (lp)")
        sp.add_argument("--viewport", type=float, default=932.0, help="viewportDimension (lp)")
        sp.add_argument("--rate", choices=["normal", "fast"], default="normal", help="ScrollDecelerationRate (iOS=normal)")

    sp = sub.add_parser("overdrag", help="Drag the finger past the edge: finger distance -> pixels")
    common_scroll(sp)
    sp.add_argument("--pixels", type=float, default=None, help="Start position (default = --min)")
    sp.add_argument("--drag", default="0:300", help="Finger positions a:b[:c...] in lp, positive = down")
    sp.add_argument("--finger-speed", type=float, default=600.0, help="lp/s")
    sp.add_argument("--event-hz", type=float, default=120.0, help="Touch event rate")
    sp.add_argument("--slop", action="store_true", help="Swallow kTouchSlop 18 lp first (only if the gesture arena has competitors)")
    sp.add_argument("--no-threshold", action="store_true", help="Disable dragStartDistanceMotionThreshold 3.5")
    sp.set_defaults(fn=cmd_overdrag)

    for name, fn, vdef in (("fling", cmd_fling, 3000.0), ("release", cmd_release, 0.0)):
        sp = sub.add_parser(name, help="BouncingScrollSimulation until isDone")
        common_scroll(sp)
        sp.add_argument("--pixels", type=float, default=0.0 if name == "fling" else -120.0)
        sp.add_argument("--velocity", type=float, default=vdef, help="Scroll velocity lp/s (positive = pixels grows)")
        sp.add_argument("--dt-ms", type=float, default=1.0, help="Sampling interval ms")
        sp.add_argument("--dpr", type=float, default=3.0, help="devicePixelRatio (affects tolerances!)")
        sp.add_argument("--carried", type=float, default=0.0, help="Velocity of the running ballistic when tapped (momentum)")
        sp.add_argument("--raw", action="store_true", help="Without the recognizer's min/max fling rules")
        sp.set_defaults(fn=fn)

    sp = sub.add_parser("route", help="CupertinoPageTransition Push/Pop")
    g = sp.add_mutually_exclusive_group()
    g.add_argument("--forward", action="store_true", default=True)
    g.add_argument("--reverse", action="store_true")
    sp.add_argument("--dt-ms", type=float, default=1.0)
    sp.set_defaults(fn=cmd_route)

    sp = sub.add_parser("backswipe", help="Release the back gesture: decision + animation")
    sp.add_argument("--width", type=float, default=430.0)
    sp.add_argument("--release-x", type=float, default=200.0, help="Offset of the top page at release (lp)")
    sp.add_argument("--velocity", type=float, default=500.0, help="Finger lp/s, positive = to the right")
    sp.add_argument("--dt-ms", type=float, default=1.0)
    sp.add_argument("--raw", action="store_true", help="Without the isFlingGesture rule (|v|>50, distance>18)")
    sp.add_argument("--fling-offset", type=float, default=None,
                    help="VelocityEstimate.offset.dx (finger distance in the LSQ window <=100 ms); default = --release-x")
    sp.set_defaults(fn=cmd_backswipe)

    sp = sub.add_parser("velocity", help="Fling velocity from touch samples (iOS tracker and LSQ)")
    sp.add_argument("--samples", required=True, help="t_ms:pos,t_ms:pos,...")
    sp.set_defaults(fn=cmd_velocity)

    sp = sub.add_parser("selftest", help="Sanity tests")
    sp.set_defaults(fn=cmd_selftest)

    a = p.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
