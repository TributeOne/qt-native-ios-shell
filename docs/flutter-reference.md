# Flutter Reference: iOS Scrolling and Cupertino Page Transitions

> **Note.** This document summarizes behavior of the Flutter framework ([flutter/flutter](https://github.com/flutter/flutter), BSD-3-Clause, Copyright 2014 The Flutter Authors; see `THIRD_PARTY_NOTICES.md`). It is the reference that `flutterphysics.*`, `flutterscroller.*`, `flutterroute.*`, `cupertinonavigator.*` and `tools/flutter_ref.py` were ported from.

Authoritative template for the Qt port. Only default behavior on `TargetPlatform.iOS` applies, without customization.

## Version and source

- **Flutter 3.41.7, stable channel**. Tag `3.41.7`, framework commit `cc0734ac716fbb8b90f3f9db8020958b1553afa7` from 2026-04-15. Engine hash `7a53c052bc4b472cf780b199087e1368e4a9aa8c`, Dart 3.11.5.
- Source: a clean local checkout of the Flutter SDK (`git describe` = `3.41.7`). All paths below are relative to `packages/flutter/lib/src/`. Line numbers refer to this commit.
- They can be cross-checked online at `https://raw.githubusercontent.com/flutter/flutter/3.41.7/packages/flutter/lib/src/<path>`.
- The Python script `tools/flutter_ref.py` was verified with `flutter test` against the real SDK classes (see the end of this document). The maximum deviation is 5e-7 lp, which is only the rounding of the CSV output.

Units: lp = logical pixels, time in s (CSV: ms), velocity in lp/s. `pixels` follows the Flutter convention: 0 = start of content, larger = scrolled further down, negative = overscroll at the top.

---

## 1. Which physics apply on iOS

```
// widgets/scroll_configuration.dart:216, 227-228, 247
velocityTracker = IOSScrollViewFlingVelocityTracker
physics         = BouncingScrollPhysics(decelerationRate: normal, parent: RangeMaintainingScrollPhysics())
```
`fast` (desktop/macOS) is not relevant for iOS. The `fast` values are listed only for completeness.

## 2. Constants (all sourced)

| Name | Value | Source |
|---|---|---|
| kTouchSlop | 18.0 lp | gestures/constants.dart:65 |
| kMinFlingVelocity | 50.0 lp/s | gestures/constants.dart:90 |
| kMaxFlingVelocity | 8000.0 lp/s | gestures/constants.dart:95 |
| Bouncing.minFlingVelocity | kMinFlingVelocity·2 = **100 lp/s** | widgets/scroll_physics.dart:777 |
| Bouncing.maxFlingVelocity (normal) | super → kMaxFlingVelocity = **8000 lp/s** (fast: 64000) | scroll_physics.dart:804-807, 472 |
| minFlingDistance | kTouchSlop = 18 lp | scroll_physics.dart:457 |
| dragStartDistanceMotionThreshold | **3.5 lp** | scroll_physics.dart:801 |
| frictionFactor base | **0.52** normal (0.26 fast) | scroll_physics.dart:701-707 |
| carriedMomentum | sign·min(0.000816·\|v\|^1.967, 40000) | scroll_physics.dart:793-796 |
| Default spring | mass 0.5, stiffness 100, ratio 1.1 → damping 15.5563 (overdamped) | scroll_physics.dart:411-415; physics/spring_simulation.dart:40-44 |
| Spring (fast) | mass 0.3, stiffness 75, ratio 1.3 | scroll_physics.dart:813 |
| Tolerance | velocity = 1/(0.050·dpr), distance = 1/dpr (dpr 3: 6.667 lp/s, 0.333 lp) | scroll_physics.dart:439-445 |
| constantDeceleration | 0 normal (1400 fast) | scroll_physics.dart:764-767 |
| FrictionSimulation drag | **0.135** per s (UIScrollView .normal 0.998/ms) | widgets/scroll_simulation.dart:50-53 |
| maxSpringTransferVelocity | 5000 lp/s | scroll_simulation.dart:81 |
| momentumRetainStationaryDurationThreshold | 20 ms | widgets/scroll_activity.dart:302 |
| momentumRetainVelocityThresholdFactor | 0.5 | scroll_activity.dart:310 |
| motionStoppedDurationThreshold | 50 ms | scroll_activity.dart:315 |
| _bigThresholdBreakDistance | 24 lp | scroll_activity.dart:319 |
| Tracker: iOS sample buffer | 20 | gestures/velocity_tracker.dart:303 |
| Tracker: _assumePointerMoveStoppedMilliseconds | 40 ms | velocity_tracker.dart:142 |
| Tracker LSQ: window, degree, min. samples | 100 ms, 2, 3 | velocity_tracker.dart:143-145, 236-237 |
| Default simulation tolerance | 1e-3 | physics/tolerance.dart:20 |
| precisionErrorTolerance | 1e-10 | foundation/constants.dart:71 |
| kTransitionDuration (push and pop) | **500 ms** | cupertino/route.dart:155; widgets/routes.dart:148 |
| Parallax of the lower page | Offset(-1/3, 0) | route.dart:68-71 |
| Page transition barrier color | Color(0x18000000) (alpha 24/255 = 9.41 %) | route.dart:48, 161 |
| Barrier curve | Curves.ease | widgets/routes.dart:1872, 2306-2313 |
| Edge shadow | gradient from Color(0x04000000) to transparent, 5 % of page width | route.dart:921-927, 1066 |
| _kBackGestureWidth | **20 lp** (or the left safe-area padding, if larger) | route.dart:31, 795-805 |
| _kMinFlingVelocity (back gesture) | **1.0 screen widths/s** | route.dart:32 |
| _kDroppedSwipePageAnimationDuration | **350 ms** (fixed) | route.dart:35, 880, 893 |
| Curve after release | Curves.fastEaseInToSlowEaseOut | route.dart:856 |
| Curves.linearToEaseOut | Cubic(0.35, 0.91, 0.33, 0.97) | animation/curves.dart:1630 |
| Curves.easeInToLinear | Cubic(0.67, 0.03, 0.65, 0.09) | curves.dart:1527 |
| Curves.ease | Cubic(0.25, 0.1, 0.25, 1.0) | curves.dart:1513 |
| Curves.fastEaseInToSlowEaseOut | ThreePointCubic((0.056,0.024),(0.108,0.3085),(0.198,0.541),(0.3655,1.0),(0.5465,0.989)) | curves.dart:1500-1506 |
| Cubic error bound (bisection) | 0.001 | curves.dart:396 |

**Differs from older versions.** In older Flutter versions, the duration after releasing the back gesture was computed via `lerp` (`_kMaxDroppedSwipePageForwardAnimationTime` 800 ms / `_kMaxPageBackAnimationTime` 300 ms) and the curve was linearToEaseOut. In 3.41.7 both are gone: the duration is **always 350 ms**, the curve is `fastEaseInToSlowEaseOut`, and the duration does not depend on the remaining distance (route.dart:877-896). The primary push curve is now also `fastEaseInToSlowEaseOut` instead of linearToEaseOut (route.dart:533-537).

---

## 3. Dragging and overscroll friction

### 3.1 Drag start
```
// gestures/monodrag.dart:704-710, 738-744, 805-808   (DragStartBehavior.start, default in Scrollable)
// The recognizer is accepted when |distance since down| > kTouchSlop (18 lp)
//   OR the gesture arena lets it win immediately (sole participant -> start already on down!).
// When accepted via the threshold, the entire distance accumulated so far is DISCARDED (_initialPosition += delta).
```
After that, every update goes through `ScrollDragController.update` (scroll_activity.dart:397-416):
```
offset = primaryDelta                       // finger delta, positive = finger moving down
if offset != 0: lastNonStationaryTs = ts
_maybeLoseMomentum(offset, ts)              // :334-342  (offset==0 and >20 ms stationary -> momentum lost)
offset = _adjustForScrollStartThreshold(...)// :350-394
   // _offsetSinceLastStop starts at 0.0 (threshold 3.5 active)
   offset==0: if ts-lastNonStationary > 50 ms -> re-arm threshold; return 0
   else:  sum += offset
          |sum| <= 3.5 -> return 0                         // nothing moves
          threshold broken: |offset| > 24 ? offset          // "deliberate fling"
                                          : sign·min(3.5/3, |offset|)   // max. 1.1667 lp in the first step
if offset != 0: position.applyUserOffset(offset)
```
```
// widgets/scroll_position_with_single_context.dart:129-132
applyUserOffset(delta): pixels = pixels - physics.applyPhysicsToUserOffset(position, delta)
```

### 3.2 applyPhysicsToUserOffset (scroll_physics.dart:701-748)
```
frictionFactor(f) = (1 - f)^2 · 0.52                                   // :701-707
applyPhysicsToUserOffset(pos, offset):
  if !outOfRange(pos): return offset                                   // :714-716  (1:1 within range)
  pastStart = max(min - pixels, 0); pastEnd = max(pixels - max, 0)
  past      = max(pastStart, pastEnd)
  easing    = (pastStart>0 && offset<0) || (pastEnd>0 && offset>0)     // back toward content
  friction  = easing ? frictionFactor((past - |offset|)/viewportDimension)
                     : frictionFactor(past/viewportDimension)          // :724-727
  return sign(offset) · _applyFriction(past, |offset|, friction)
_applyFriction(extentOutside, absDelta, gamma):                        // :736-748
  total = 0
  if extentOutside > 0:
     deltaToLimit = extentOutside / gamma
     if absDelta < deltaToLimit: return absDelta·gamma
     total += extentOutside; absDelta -= deltaToLimit
  return total + absDelta
applyBoundaryConditions(...) = 0.0                                     // :751  (never hard-clamped)
```
Source lines:
```dart
// scroll_physics.dart:701-707
double frictionFactor(double overscrollFraction) {
  return math.pow(1 - overscrollFraction, 2) *
      switch (decelerationRate) { ScrollDecelerationRate.fast => 0.26, ScrollDecelerationRate.normal => 0.52, };
}
// scroll_physics.dart:724-727
final double friction = easing
    ? frictionFactor((overscrollPast - offset.abs()) / position.viewportDimension)
    : frictionFactor(overscrollPast / position.viewportDimension);
```
**Details**
- Friction is applied **incrementally per touch event**, using the state before the event. The result therefore depends on event rate and step size. At 120 Hz and 600 lp/s, 300 lp of finger travel yields 133.85 lp of overscroll (viewport 932, with start threshold).
- **Crossing the edge:** If `pixels` is still within range before the event, the whole delta is applied 1:1, including the part beyond the edge.
- **Small overshoot (quirk of `_applyFriction`):** If `|delta| ≥ past/gamma`, only the part up to `past` is damped; the rest is applied 1:1. While overscroll is still small, a single event therefore acts almost undamped. Example: past 0.1 and delta 5 give 4.9 lp. When dragging against the friction, this branch is practically only reached at the very beginning. When pushing back (easing), it ensures that the distance past the edge runs 1:1 again.
- When pushing back (easing), friction is computed with `past - |offset|` and is therefore smaller, i.e. the factor is closer to 0.52.
- `viewportDimension` is the viewport extent in the scroll direction.

## 4. Release: fling velocity

### 4.1 iOS velocity tracker (gestures/velocity_tracker.dart:295-397)
```
addPosition(t, pos): ring buffer of 20 samples; reset stopwatch (wall clock!)          // :308-323
velAt(k): pair (idx+k-1 -> idx+k), (Δpos)·1000/(Δt_us/1000)   (Δt=0 -> 0)              // :328-345
getVelocityEstimate():
  if stopwatch since last sample > 40 ms: v = 0                                       // :350-358
  v = 0.6·velAt(-2) + 0.35·velAt(-1) + 0.05·velAt(0)                                  // :366-369
      // 60 % weight on the OLDEST of the last three pairs, only 5 % on the newest
  offset = newest.pos - oldest_nonnull.pos   (over up to 20 samples, no time window)  // :371-395
```
Samples come from PointerDown and PointerMove, not from PointerUp (gestures/monodrag.dart:654-667). For scroll gestures the position of the up event is not used.

### 4.2 Recognizer rules (gestures/monodrag.dart:942-962)
```
isFling = |v| > minFlingVelocity (100) && |offset| > minFlingDistance (18)
if !isFling: velocity = 0
else:        velocity = clamp(v, -8000, +8000)
```
### 4.3 ScrollDragController.end (scroll_activity.dart:419-442)
```
velocity = -primaryVelocity                // sign: finger moving up -> pixels increase
if retainMomentum && sign(velocity)==sign(carried) && |velocity| > 0.5·|carried|:
     velocity += carried                    // AFTER clamping -> can clearly exceed 8000
goBallistic(velocity)
```
`carried = carriedMomentum(heldPreviousVelocity)` (scroll_position_with_single_context.dart:257, 269). This is the velocity of the running ballistic activity at the moment the finger touched down again. Examples: carried(3000) = 5639, carried(8000) = 38821 (upper bound 40000).

### 4.4 When a ballistic activity starts at all (scroll_physics.dart:754-771)
```
if |velocity| >= tolerance.velocity (6.667 at dpr 3) || outOfRange: BouncingScrollSimulation(...)
else: idle (no animation; position stays where it is)
```

## 5. BouncingScrollSimulation (widgets/scroll_simulation.dart:34-126)

```
if position < leading:  spring(position -> leading, v);  springTime = -inf    // :43-45
elif position > trailing: spring(position -> trailing, v); springTime = -inf  // :46-48
else:
  friction = FrictionSimulation(0.135, position, v)                           // :52-57
  if v > 0 && friction.finalX > trailing:
       springTime = friction.timeAtX(trailing)
       spring(trailing -> trailing, min(friction.dx(springTime), 5000))       // :59-65
  elif v < 0 && friction.finalX < leading:
       springTime = friction.timeAtX(leading)
       spring(leading -> leading, min(friction.dx(springTime), 5000))         // :66-72
  else springTime = +inf
x(t)  = t > springTime ? spring.x(t - springTime) : friction.x(t)             // :107-120
isDone(t) likewise; the ballistic tolerance is passed to both sub-simulations (:116)
```
**Detail:** `math.min(dx, 5000)` only limits positive velocities. At the top edge (v < 0) the spring velocity is **not** limited (:70). At −8000 lp/s from pixels 100, −7799.75 lp/s goes into the spring.

### 5.1 FrictionSimulation (physics/friction_simulation.dart:40-160)
```
D = 0.135, lnD = ln(0.135) = -2.00248
x(t)   = x0 + v·D^t/lnD - v/lnD                 (constantDeceleration = 0)      // :117-126
dx(t)  = v·D^t                                                               // :128-134
finalX = x0 - v/lnD   (≈ x0 + 0.49938·v)                                     // :137-142
timeAtX(x): Newton, initial value 0, 10 iterations; outside [x0, finalX] -> inf  // :147-155
isDone(t) = |dx(t)| < tolerance.velocity                                     // :157-160
```
**Details**
- The constructor determines `_finalTime` via Newton on dx = 0 (:51-57). Without constant deceleration, dx has no root. Each of the 10 iterations therefore adds 1/|lnD|, giving `_finalTime = 4.99381 s`. After that, `x()` immediately returns finalX and `dx()` returns 0. At dpr 3 this is practically never reached because isDone triggers first (8000 lp/s → isDone after approx. 3.54 s). Port and original behave identically here.
- If the fling ends within range, the position stops where it is at isDone. It does **not** jump to finalX: at v = 3000 it ends at 1494.81 instead of 1498.14, after 3051 ms.

### 5.2 Spring (physics/spring_simulation.dart)
```
withDampingRatio: damping = ratio·2·sqrt(mass·stiffness)                       // :40-44
Solution type by c²-4mk:  >0 overdamped, <0 underdamped, =0 critical           // :291-295
overdamped (default: c=15.5563, r1=-22.0371, r2=-9.0756):                       // :330-357
  d0 = start-end; c2 = (v - r1·d0)/(r2-r1); c1 = d0 - c2
  x(t) = end + c1·e^(r1 t) + c2·e^(r2 t);  dx = c1 r1 e^(r1 t) + c2 r2 e^(r2 t)
underdamped: w = sqrt(4mk-c²)/(2m), r = -c/(2m), c1 = d0, c2 = (v - r d0)/w     // :362-393
  x = e^(rt)(c1 cos wt + c2 sin wt)
critical: r = -c/(2m), c1 = d0, c2 = v - r d0, x = (c1 + c2 t) e^(rt)          // :303-324
isDone(t) = |x(t)-end| < tol.distance && |dx(t)| < tol.velocity                // :259-262
ScrollSpringSimulation.x(t) = isDone(t) ? end : ...                            // :280  (snaps exactly)
```
The default spring is overdamped, so springing back does **not** overshoot (−120 lp → 0 in 708 ms at dpr 3). A fling past the edge, in contrast, produces exactly one bulge (example: v 3000 from 4900 → max. 5068.26, done after 748 ms).

### 5.3 Animation loop
```
// widgets/scroll_activity.dart:596-643, animation/animation_controller.dart:941-955
per frame: t = frame time - time of first frame (first tick: t = 0)
           pixels = sim.x(t); if sim.isDone(t): stop -> goBallistic(0.0)
goBallistic(0): out of range -> new spring, otherwise idle
```

## 6. Page transition: CupertinoPageRoute

### 6.1 Push/pop (cupertino/route.dart:531-573, widgets/routes.dart:148, 232-242)
A single AnimationController runs linearly: push `forward()` 0→1, pop `reverse()` 1→0, 500 ms each. The lower page uses the same controller as its `secondaryAnimation`.
```
Push (forward):
  top.dx    = 1 - fastEaseInToSlowEaseOut(v)          // fraction of page width; :533-537, :62-65
  bottom.dx = -1/3 · linearToEaseOut(v)               // :538-542, :68-71
Pop (reverse):
  top.dx    = 1 - flipped(fastEaseInToSlowEaseOut)(v) // flipped(c)(t) = 1 - c(1-t); curves.dart:1230-1240
  bottom.dx = -1/3 · easeInToLinear(v)
Shadow (both directions, no reverseCurve):  s = linearToEaseOut(v)           // :543-546, :554-556
  gradient at the left edge of the top page, extending outward to the left,
  width 0.05·page width, from (0,0,0, 4/255·s) to transparent                // :921-927, :1036-1090
Barrier (above the lower page, below the top page):
  color black, alpha = 0x18/255 · ease(v)                                     // routes.dart:2306-2313, 1872
```
Source lines:
```dart
// route.dart:533-542
_primaryPositionCurve = CurvedAnimation(parent: widget.primaryRouteAnimation,
  curve: Curves.fastEaseInToSlowEaseOut, reverseCurve: Curves.fastEaseInToSlowEaseOut.flipped);
_secondaryPositionCurve = CurvedAnimation(parent: widget.secondaryRouteAnimation,
  curve: Curves.linearToEaseOut, reverseCurve: Curves.easeInToLinear);
```
**Details**
- `CurvedAnimation` remembers the curve direction from the start of a movement until an end is reached (animation/animations.dart:419-425). If an animation is reversed midway, the old curve stays active.
- `Cubic` is evaluated by bisection with an error bound of 0.001 in x (curves.dart:396-421). This produces tiny steps; e.g. the barrier alpha is identical in two consecutive ms. For exact parity with Flutter, port this bisection instead of using an exact Bézier solver.
- With a HeroController (CupertinoApp/MaterialApp), the new page is offstage in the first frame after the push (widgets/heroes.dart:942, 962). The animation becomes visible only from the second frame.
- MaterialPageRoute on iOS also uses the same transition and the same 500 ms (material/page_transitions_theme.dart:741, 809), but **without a barrier** (material/page.dart:136). The 0x18 dimming exists only for CupertinoPageRoute.
- `fullscreenDialog` is a different case: the page comes in from the bottom with linearToEaseOut and there is no barrier (route.dart:161, 654-670). Not part of this reference.

### 6.2 Back swipe (route.dart:697-912)
```
Detection: Listener on a strip at the left, width max(safe-area left, 20 lp), full height   // :795-808
           only if popGestureEnabled (not the first route, no running animation, ...)      // routes.dart:1913-1936
Recognizer: HorizontalDragGestureRecognizer with the standard VelocityTracker (LSQ!) and    // :723-727
            DragStartBehavior.start, kTouchSlop 18 (only if the arena has competitors)
Start:   navigator.didStartUserGesture()  -> linearTransition = true (no curves)            // :835, :240
Update:  controller.value -= primaryDelta / page width                                      // :756, :845-847
         => top.dx = (1 - value)·width, bottom.dx = -1/3·value·width (linear), barrier ease(value)
End:     v = clamp(LSQ-v, ±8000) / width  (widths/s; 0 if |v|<=50 or |offset|<=18)          // :764; monodrag.dart:1006-1019
dragEnd(v):                                                                                // :851-912
  if !isCurrent: forward = isActive
  elif |v| >= 1.0:  forward = (v <= 0)          // movement to the right -> close the page
  else:             forward = value > 0.5       // value = 1 - displacement/width
  forward  -> controller.animateTo(1.0, 350 ms, fastEaseInToSlowEaseOut)    (cancel, page stays)
  !forward -> navigator.pop(); animateBack(0.0, 350 ms, fastEaseInToSlowEaseOut)  (page leaves)
  linearTransition stays ON until the animation completes (:899-911)
     -> even after release, top/bottom are LINEAR in value; only value follows the curve
value(t) = v0 + (target - v0)·fastEaseInToSlowEaseOut(t/0.35)   (animation_controller.dart:654-672, 973-1000)
```
```dart
// route.dart:868-882
} else if (velocity.abs() >= _kMinFlingVelocity) {
  animateForward = velocity <= 0;
} else {
  animateForward = controller.value > 0.5;
}
if (animateForward) {
  controller.animateTo(1.0, duration: _kDroppedSwipePageAnimationDuration, curve: animationCurve);
```
**Details**
- A cancel event (`onCancel`) calls `dragEnd(0.0)`, so the decision is based on position only (:769-775).
- The threshold in px depends on the width. At a width of 430 lp it is 430 lp/s.
- The duration is fixed, even if only 2 px remain. The target is reached exactly after 350 ms.
- If `value` is already at the target, there is no animation (`animateTo` with target == value has duration 0, animation_controller.dart:669-684).
- The LSQ tracker (velocity_tracker.dart:171-246, gestures/lsq_solver.dart:106-201) fits a 2nd-degree polynomial over at most 100 ms, stopping at a gap larger than 40 ms. The velocity is the linear coefficient·1000. With fewer than 3 samples, v = 0.

---

## 7. Porting to Qt

**Required inputs**
- `viewportDimension` (height of the visible area in lp), `minScrollExtent` (usually 0), `maxScrollExtent = max(0, content height - viewport)`. Short content has `max = 0` and still bounces.
- `devicePixelRatio`, because it determines the tolerances and thus when isDone occurs and whether a ballistic activity starts at all.
- Touch samples **with event timestamps** (`QEventPoint::timestamp()` or `QTouchEvent::timestamp()`, in ms) and positions in lp. Additionally the wall-clock time since the last move, for the 40 ms rule on release.
- For page transitions: the page width and the left safe-area padding.

**Pitfalls**
1. Do **not** use Qt Flickable/ListView with their own physics: `flickDeceleration`, `maximumFlickVelocity` and `boundsBehavior` cannot reproduce this. Set `contentY` directly from the port and use `interactive: false` or a custom handler.
2. Overscroll is incremental per event. Use the raw deltas of the touch events, not deltas aggregated per frame, otherwise the curve deviates. Flutter does not resample by default (gestures/binding.dart:600, `resamplingEnabled = false`).
3. Mind the signs: a finger delta downward is positive, `pixels -= physics(delta)`, fling velocity = −finger velocity.
4. The 3.5 lp start threshold applies at every drag start and again after 50 ms of standstill. The first step after the threshold is broken is at most 1.1667 lp, unless the delta is larger than 24.
5. kTouchSlop (18 lp) swallows the initial distance only if another recognizer competes, e.g. a tap on a list item. If the scroll recognizer is alone in the arena, the drag starts already on down. This also applies to the back swipe at the edge: in the widget test, the page followed the finger without offset.
6. iOS tracker: the weights 0.6/0.35/0.05 belong to the pairs ordered from old to new. The up position does not count. If the last move is more than 40 ms ago, v = 0. Then the recognizer rules apply: |v| > 100 and |offset| > 18, then clamp to ±8000.
7. Momentum (carried) is added **after** clamping, so a quick follow-up swipe can exceed 8000 lp/s.
8. Ballistic at rest: if |v| < tol.velocity and the position is within range, no animation starts. A fling stops at |dx| < tol.velocity, i.e. about tol.velocity/|lnD| ≈ 3.33 lp before finalX (dpr 3), and does not snap. Springs, in contrast, snap exactly onto the edge.
9. At the top edge the spring velocity is not limited to 5000; at the bottom edge it is.
10. The animation time base is the time since the **first frame** (t = 0 on the first tick). Use a frame timestamp (QQuickWindow `frameSwapped`/`afterAnimating` or QElapsedTimer); do not assume fixed steps.
11. Touching a running ballistic activity stops it (hold). Its current velocity `sim.dx(t)` serves as `heldPreviousVelocity` for carriedMomentum.
12. Curves: for exact parity, port the bisection with error bound 0.001. Qt's `Easing.Bezier` yields slightly different values. ThreePointCubic consists of two scaled cubics, split at x = 0.198.
13. During a back swipe, all positions are linear in `value` both while dragging and during the settle animation. The push/pop curves do not apply there.
14. Barrier: alpha 0x18 · ease(value), above the lower page and below the top page. Also draw the shadow at the left edge of the top page (5 % of width, outside the page).

## 8. Reference script

`python3 tools/flutter_ref.py <cmd>`, CSV on stdout, summary and decision on stderr:

| Command | Purpose |
|---|---|
| `overdrag --viewport 932 --drag 0:300 [--finger-speed 600 --event-hz 120 --slop --no-threshold]` | finger travel → pixels (waypoints `a:b:c` possible, e.g. there and back) |
| `fling --pixels 0 --min 0 --max 5000 --viewport 932 --velocity 3000 [--dt-ms 1 --dpr 3 --carried V --raw]` | ballistic until isDone, column `phase` = friction/spring |
| `release --pixels -120 --min 0 --max 5000 --viewport 932` | spring back without velocity |
| `route --forward` / `route --reverse` | controller, top/bottom (fraction of width), shadow and barrier alpha |
| `backswipe --width 430 --release-x 200 --velocity 500 [--fling-offset X --raw]` | decision (stderr) and trajectory (px) |
| `velocity --samples 0:0,8:10,16:22` | iOS and LSQ tracker from (t_ms:pos) samples |
| `selftest` | sanity checks |

**Cross-check against real Flutter.** The `flutter test` run took place on 2026-10-26 in a scratch project with SDK 3.41.7. It used the real classes BouncingScrollPhysics/-Simulation, ScrollDragController and Curves, both trackers, and widget tests for CupertinoPageRoute push/pop and back swipe (fast and slow) at 430×932 lp and dpr 3. Fling (middle, bottom edge, top edge with −8000), release (top, bottom with v), overdrag, route forward/reverse and back swipe match in row count and isDone time. Values deviate by at most 5e-7 (rounding), curves by 0.0. The only exception is the first push frame in the widget test, because the new page is offstage there (see 6.1).

## 9. Not sourced or not covered

- **Whether iOS devices report their own `physicalTouchSlop`:** In the SDK's engine sources (`engine/src/flutter/shell/platform`), only Android and Fuchsia set this value. On iOS, kTouchSlop = 18 therefore applies. Not verified on a device.
- **Event rate and timestamps of real iOS touches** (60/120 Hz, coalescing) are engine runtime behavior and cannot be established from framework sources.
- **Comparison with native UIKit:** The goal was to replicate Flutter. Differences between Flutter and UIKit were not investigated.
- **Not covered:** scrollbar (CupertinoScrollbar), large-title navigation bar, hero flights, `CupertinoPageRoute` with `fullscreenDialog`, rubber-banding with nested scrollables, the predictive back API (`handleStartBackGesture`), and keyboard or trackpad scrolling.
