#!/usr/bin/env python3
"""Reads a --chrome-trace recording (ScreenProbe, screenprobe.h) and prints what questions 2
and 4 of docs/findings.md ask, from the device's own time stamps.

    python3 tools/chrome_trace.py <prefix> [<prefix> ...]

<prefix> is the path without "-qt.csv", "-native.csv", "-anim.csv", "-events.csv", e.g.
measurements/q4-nav-sync/run1 (files copied from the app's Documents with `xcrun devicectl
device copy from`; large CSVs in measurements/ are stored as <file>.xz and read as is). All times are ms on CACurrentMediaTime's clock from the
trace's start. Qt frames count at their presentation on the display (MTLDrawable
presentedTime); native samples at the presentation time of the UIUpdateLink update they were
read in (after UIKit's commit).

Navigation (one block per event of --nav-sync, from its time to the next event's):
  qt: first presented frame in which the top page is partly on screen (0.5 < x < width - 0.5)
      and the first one after it at rest; for a tab switch the first frame of the new tab.
  native: first sample whose visible navigation bar elements (labels, buttons, copies with
      alpha over 0.01 and partly on screen; x, width, alpha) differ from the last sample before the event, and
      the last sample that still changed. With --nav-anim=uikit UIKit swaps them in one
      frame; with --nav-anim=driven (default) they move with Qt's page.
  d = native start - qt start (positive: the native bar follows later), in ms and frames.
  track: how far the native title riding on the top page lags Qt's page, per sample: a
      title's offset from the bar's center (x + w/2 - width/2, over 0.5 pt) is the top
      page's x it shows; lag = the sample's time - the time Qt's presented frames passed
      that x (linear between frames, the crossing nearest in time, within 100 ms). Median and largest
      |lag| per event in ms (positive: the bar is late), n = samples matched.

Scrolling (always, over the whole trace): how often each bar's on-screen rect changed, the
Qt view's rect, and Qt's presentation intervals and latency (presentation - frame begin).
"""
import csv
import lzma
import os
import statistics
import sys


def open_csv(path):
    """Opens a trace CSV, or its xz-compressed copy (<path>.xz) as stored in measurements/."""
    if not os.path.exists(path) and os.path.exists(path + ".xz"):
        return lzma.open(path + ".xz", "rt", newline="")
    return open(path, newline="")

WIDTH = 430.0
PERIOD = 1000.0 / 120.0
MATCH_MS = 100.0  # track: a crossing further away in time belongs to another motion


def load(prefix):
    qt = [r for r in csv.DictReader(open_csv(prefix + "-qt.csv")) if r["presented"]]
    for r in qt:
        r["t"] = float(r["presented"])
        r["begin"] = float(r["begin"])
        r["x"] = float(r["pageX"]) if r["pageX"] else None
        r["tab"] = int(r["tab"])
    qt.sort(key=lambda r: r["t"])
    samples = {}
    for r in csv.DictReader(open_csv(prefix + "-native.csv")):
        t = float(r["target"])
        samples.setdefault(t, {})[r["name"]] = (float(r["x"]), float(r["y"]), float(r["w"]), float(r["h"]), float(r["alpha"]))
    native = sorted(samples.items())
    events = [(float(r["time"]), r["event"]) for r in csv.DictReader(open_csv(prefix + "-events.csv"))]
    anims = list(csv.DictReader(open_csv(prefix + "-anim.csv")))
    return qt, native, events, anims


def visible(v):
    # on screen: not transparent, not wholly outside the screen's width
    return v[4] > 0.01 and v[0] < WIDTH and v[0] + v[2] > 0


def nav_state(sample):
    # the navigation bar's visible elements, rounded so that sub-pixel noise does not count
    return tuple(sorted((k, round(v[0], 1), round(v[2], 1), round(v[4], 2))
                        for k, v in sample.items()
                        if not k.startswith("bar:") and k != "qtview" and visible(v)))


def track(qt, native, t0, t1):
    """Lags (ms) of the title riding on the top page behind Qt's presented page x."""
    frames = [(f["t"], f["x"]) for f in qt if t0 <= f["begin"] and f["t"] < t1 + 50 and f["x"] is not None]
    lags = []
    for t, s in native:
        if not t0 < t < t1:
            continue
        offsets = [v[0] + v[2] / 2 - WIDTH / 2 for k, v in s.items() if k.startswith("label:") and v[4] > 0.01]
        offsets = [o for o in offsets if 0.5 < o < WIDTH - 0.5]
        if not offsets:
            continue
        o = max(offsets)
        best = None
        for (ta, xa), (tb, xb) in zip(frames, frames[1:]):
            if min(xa, xb) <= o <= max(xa, xb) and xa != xb:
                tc = ta + (tb - ta) * (o - xa) / (xb - xa)
                if best is None or abs(t - tc) < abs(t - best):
                    best = tc
        if best is not None and abs(t - best) <= MATCH_MS:
            lags.append(t - best)
    return lags


def moving(x):
    return x is not None and 0.5 < x < WIDTH - 0.5


def navigation(qt, native, events):
    rows = []
    actions = [(t, e) for t, e in events if not e.startswith("snap:")]
    for i, (t0, name) in enumerate(actions):
        t1 = actions[i + 1][0] if i + 1 < len(actions) else float("inf")
        kind = name.split()[0]
        # Qt
        frames = [f for f in qt if t0 <= f["begin"] and f["t"] < t1 + 50]
        qs = qe = None
        if kind.startswith("tab"):
            new = int(kind[3:])
            hit = [f for f in frames if f["tab"] == new]
            qs = qe = hit[0]["t"] if hit else None
        else:
            for k, f in enumerate(frames):
                if moving(f["x"]):
                    qs = f["t"]
                    rest = [g for g in frames[k:] if not moving(g["x"])]
                    qe = rest[0]["t"] if rest else None
                    break
        # native
        before = [s for t, s in native if t <= t0]
        after = [(t, s) for t, s in native if t0 < t < t1]
        ns = ne = None
        if before and after:
            last = nav_state(before[-1])
            for t, s in after:
                state = nav_state(s)
                if state != last:
                    ns = ns if ns is not None else t
                    ne = t
                last = state
        rows.append((t0, name, qs, qe, ns, ne, track(qt, native, t0, t1)))
    return rows


def fmt(v, digits=1):
    return "-" if v is None else f"{v:.{digits}f}"


def report_navigation(prefix, qt, native, events, anims):
    rows = navigation(qt, native, events)
    print(f"== {prefix}: navigation ({len(rows)} events, {len(anims)} Core Animation animations seen)")
    print(f"{'event':<22} {'call':>9} {'qt start':>9} {'qt dur':>7} {'nat start':>9} {'nat dur':>7} {'d ms':>7} {'d frames':>8} {'track ms (n)':>18}")
    by_kind = {}
    for t0, name, qs, qe, ns, ne, lags in rows:
        d = None if qs is None or ns is None else ns - qs
        qdur = None if qs is None or qe is None else qe - qs
        ndur = None if ns is None or ne is None else ne - ns
        lag = statistics.median(lags) if lags else None
        worst = max(lags, key=abs) if lags else None
        tr = f"{fmt(lag)}/{fmt(worst)} ({len(lags)})" if lags else "-"
        print(f"{name:<22} {t0:9.1f} {fmt(qs):>9} {fmt(qdur):>7} {fmt(ns):>9} {fmt(ndur):>7} {fmt(d):>7} {fmt(None if d is None else d / PERIOD):>8} {tr:>18}")
        kind = name.split()[0]
        kind = "tab" if kind.startswith("tab") else kind
        by_kind.setdefault(kind, []).append((qs and qs - t0, ns and ns - t0, d, qdur, ndur, lag, worst))
    print("per kind (median, min..max): call->qt, call->native, d (native - qt), qt duration, native duration,")
    print("  track lag median and largest per event [ms]")
    for kind, vals in by_kind.items():
        cols = []
        for j in range(7):
            xs = [v[j] for v in vals if v[j] is not None]
            cols.append(f"{statistics.median(xs):7.1f} ({min(xs):.1f}..{max(xs):.1f})" if xs else "      -")
        print(f"  {kind:<7} n={len(vals):<3} " + "  ".join(cols))
    return rows


def report_scroll(prefix, qt, native):
    print(f"== {prefix}: bars and Qt frames")
    for name in ("bar:nav", "bar:tab", "bar:player", "qtview"):
        rects = [s[name][:4] for _, s in native if name in s]
        if not rects:
            continue
        changes = sum(1 for a, b in zip(rects, rects[1:]) if max(abs(x - y) for x, y in zip(a, b)) > 0.01)
        xs = sorted({r for r in rects})
        print(f"  {name:<10} samples={len(rects)} rect changes={changes} distinct={len(xs)} first={rects[0]}")
    ts = [f["t"] for f in qt]
    gaps = [b - a for a, b in zip(ts, ts[1:]) if b - a < 50]
    lat = [f["t"] - f["begin"] for f in qt]
    if gaps:
        on_grid = sum(1 for g in gaps if abs(g / PERIOD - round(g / PERIOD)) < 0.1)
        print(f"  qt presented frames={len(ts)} interval median={statistics.median(gaps):.2f} ms "
              f"one-vsync={sum(1 for g in gaps if abs(g - PERIOD) < 1)}/{len(gaps)} on vsync grid={on_grid}/{len(gaps)} "
              f"latency begin->presented median={statistics.median(lat):.1f} p95={sorted(lat)[int(0.95 * (len(lat) - 1))]:.1f} ms")


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 1
    for prefix in sys.argv[1:]:
        qt, native, events, anims = load(prefix)
        if [e for _, e in events if not e.startswith("snap:")]:
            report_navigation(prefix, qt, native, events, anims)
        report_scroll(prefix, qt, native)
    return 0


if __name__ == "__main__":
    sys.exit(main())
