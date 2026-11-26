#!/usr/bin/env python3
"""Compares the app's test mode (--physics-test) with tools/flutter_ref.py.

Runs the app with --physics-test=all (or reads existing CSVs with --csv-dir), calls
`python3 tools/flutter_ref.py ...` for each scenario with min/max/viewport/dpr from the CSV,
and prints the maximum position deviation (lp) per scenario. The drag part of `velocity`
(irregular event intervals that the CLI cannot generate) is recomputed with the classes
from flutter_ref.py.

Usage:
  python3 tools/compare_physics.py [--app build-macos/NativeShell.app/Contents/MacOS/NativeShell]
                                   [--dpr 3] [--csv-dir DIR] [--keep DIR] [--limit 0.01]
Exit code 0 if all scenarios are below --limit and all checks are OK.
"""

import argparse
import math
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
REF = os.path.join(HERE, "flutter_ref.py")
sys.path.insert(0, HERE)
import flutter_ref as fr  # noqa: E402  (only for the drag part of "velocity")


def read_csv(path):
    """-> (meta dict, blocks: list of row lists [(t, p)], checks)"""
    meta, blocks, checks = {}, [[]], []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            if line.startswith("# check "):
                name, _, rest = line[8:].rpartition(": ")
                if rest.startswith("FAIL") or not rest.startswith("OK"):
                    name, _, rest = line[8:].partition(": FAIL")
                    rest = "FAIL" + rest
                checks.append((name, rest.startswith("OK"), rest))
            elif line == "# ballistic":
                blocks.append([])
            elif line.startswith("#"):
                for tok in line[1:].split():
                    if "=" in tok:
                        k, v = tok.split("=", 1)
                        meta[k] = v
            else:
                t, p = line.split(",")[:2]
                blocks[-1].append((float(t), float(p)))
    return meta, blocks, checks


def ref(*args):
    """Run flutter_ref.py -> (header, rows, stderr)"""
    r = subprocess.run([sys.executable, REF] + [str(a) for a in args],
                       capture_output=True, text=True, check=True)
    lines = r.stdout.strip().splitlines()
    header = lines[0].split(",")
    rows = [line.split(",") for line in lines[1:]]
    return header, rows, r.stderr


def ref_positions(*args):
    header, rows, err = ref(*args)
    ti, pi = header.index("t_ms"), header.index("pixels")
    return [(float(r[ti]), float(r[pi])) for r in rows], err


def scroll_args(m):
    return ["--min", "0", "--max", m["max"], "--viewport", m["viewport"]]


def diff(app, refrows):
    """Max. deviation of position and time; same row count?"""
    n = min(len(app), len(refrows))
    dp = max((abs(a[1] - b[1]) for a, b in zip(app[:n], refrows[:n])), default=0.0)
    dt = max((abs(a[0] - b[0]) for a, b in zip(app[:n], refrows[:n])), default=0.0)
    return dp, dt, len(app), len(refrows)


def drag_reference(m, samples, start):
    """Drag with arbitrary event times: kTouchSlop (if a tap competes in the arena), start threshold, friction."""
    lo, hi, vp = 0.0, float(m["max"]), float(m["viewport"])
    slop = m.get("tap_member") == "1"
    pixels, acc, ctrl = start, 0.0, None
    if not slop:
        ctrl = fr.DragController(samples[0][0] / 1000.0)
    rows = [(samples[0][0], pixels)]
    for (t0, y0), (t1, y1) in zip(samples, samples[1:]):
        delta = y1 - y0
        if ctrl is None:
            acc += delta
            if abs(acc) > fr.K_TOUCH_SLOP:
                ctrl = fr.DragController(t1 / 1000.0)
        else:
            d = ctrl.update(delta, t1 / 1000.0)
            if d != 0.0:
                pixels -= fr.apply_physics_to_user_offset(pixels, lo, hi, vp, d)
        rows.append((t1, pixels))
    return rows


def compare(name, m, blocks, checks):
    """-> list of (part, max. deviation lp, note)"""
    dpr = m["dpr"]
    res = []

    def add(part, dp, dt=0.0, na=None, nr=None, extra=""):
        note = extra
        if na is not None and na != nr:
            note += f" rows app {na} / ref {nr}!"
        if dt > 1e-6:
            note += f" time offset {dt:.3g} ms"
        res.append((part, dp, note.strip()))

    if name.startswith("overdrag"):
        args = ["overdrag"] + scroll_args(m)
        if name == "overdrag-bottom":
            args += ["--pixels", m["max"], "--drag", "0:-300"]
        else:
            args += ["--drag", "0:300"]
        if name == "overdrag-qt-events":
            args += ["--finger-speed", "625", "--event-hz", "125"]
        if m.get("tap_member") == "1":
            args.append("--slop")
        rows, err = ref_positions(*args)
        dp, dt, na, nr = diff(blocks[0], rows)
        add("drag", dp, dt, na, nr, f"end app {blocks[0][-1][1]:.4f}" + (" (with slop)" if "--slop" in args else ""))
        if name == "overdrag-qt-events" and m.get("qt_touch_delivered") != "1":
            add("Qt delivery", math.inf, extra="touch events were not delivered")
    elif name == "live-fling":
        # real frame times of the app (FrameClock, sub-ms, as whole microseconds like Flutter's
        # Duration): the reference is evaluated at exactly these times; the app's last frame
        # must be the first one at which the simulation reports isDone
        app = blocks[0]
        sim = fr.create_ballistic(app[0][1], 0.0, float(m["max"]), float(m["velocity"]), float(dpr))
        dp = max(abs(p - sim.x(t / 1000.0)) for t, p in app)
        done = [sim.is_done(t / 1000.0) for t, _ in app]
        end_ok = done[-1] and not any(done[:-1])
        steps = [b[0] - a[0] for a, b in zip(app, app[1:])]
        note = (f"{len(app)} frames, interval {min(steps):.3f}..{max(steps):.3f} ms, "
                f"end app {app[-1][0]:.3f} ms, isDone only in the last frame: {'yes' if end_ok else 'NO'}")
        add("ballistic (frames)", dp if end_ok else math.inf, extra=note)
    elif name.startswith("fling") or name.startswith("release"):
        app = blocks[0]
        rows, err = ref_positions("fling", *scroll_args(m), "--pixels", app[0][1], "--velocity",
                                  m["velocity"], "--dpr", dpr, "--dt-ms", "1", "--raw")
        dp, dt, na, nr = diff(app, rows)
        add("ballistic", dp, dt, na, nr, f"end t={app[-1][0]:.0f} ms at {app[-1][1]:.4f}")
    elif name.startswith("velocity"):
        samples = [tuple(float(x) for x in s.split(":")) for s in m["samples"].split(",")]
        drag = blocks[0]
        exp = drag_reference(m, samples, drag[0][1])
        dp, dt, na, nr = diff(drag, exp)
        add("drag", dp, dt, na, nr)
        header, rows, _ = ref("velocity", "--samples", m["samples"])
        r = dict(zip(header, (float(x) for x in rows[0])))
        lift = float(m["lift_ms"])
        stopped = math.floor(lift - samples[-1][0]) > fr.MOMENTUM_RETAIN_STATIONARY_S * 2000  # 40 ms
        ev = 0.0 if stopped else r["scroll_fling_v_ios"]
        add("fling-v (lp/s)", abs(float(m["fling_v"]) - ev), extra=f"app {float(m['fling_v']):.4f}, ref {ev:.4f}"
            + (" (40 ms rule)" if stopped else f", iOS-v {r['ios_v']:.4f} / offset {r['ios_offset']:.1f}"))
        rows, _ = ref_positions("fling", *scroll_args(m), "--pixels", m["drag_end_pixels"], "--velocity",
                                ev, "--dpr", dpr, "--dt-ms", "1", "--raw")
        dp, dt, na, nr = diff(blocks[1], rows)
        add("ballistic", dp, dt, na, nr)
    elif name == "momentum":
        v_scroll = -float(m["ios_v"])
        rows, err = ref_positions("fling", *scroll_args(m), "--pixels", m["pixels"], "--velocity", v_scroll,
                                  "--carried", m["held"], "--dpr", dpr, "--dt-ms", "1")
        v_ref = float(err.split("v_start=")[1].split(" ")[0].rstrip(","))
        add("v after momentum (lp/s)", abs(float(m["v_end"]) - v_ref),
            extra=f"app {float(m['v_end']):.3f}, ref {v_ref:.3f} (held {float(m['held']):.1f}, "
                  f"drag from down {m['drag_at_down']}, IgnorePointer {m['ignore_pointer']})")
        dp, dt, na, nr = diff(blocks[1], rows)
        add("ballistic", dp, dt, na, nr)
    if checks:
        bad = [c for c in checks if not c[1]]
        add(f"{len(checks)} checks", 0.0 if not bad else math.inf, extra=
            "all OK" if not bad else "FAIL: " + ", ".join(c[0] for c in bad))
    return res


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--app", default=os.path.join(ROOT, "build-macos/NativeShell.app/Contents/MacOS/NativeShell"))
    p.add_argument("--dpr", default="3", help="--physics-dpr for the app (tolerances; iPhone = 3)")
    p.add_argument("--csv-dir", help="use existing CSVs instead of running the app")
    p.add_argument("--keep", help="directory for the app's CSVs (default: temporary)")
    p.add_argument("--limit", type=float, default=0.01)
    a = p.parse_args()

    d = a.csv_dir
    if not d:
        d = a.keep or tempfile.mkdtemp(prefix="physics-")
        cmd = [a.app, "--mode=off", "--physics-test=all", f"--physics-out={d}", f"--physics-dpr={a.dpr}"]
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
        if r.returncode != 0:
            sys.exit(f"App run failed ({r.returncode}):\n{r.stderr}")
        # the same fling on the app's real frame clock (screen dpr)
        cmd = [a.app, "--mode=off", "--physics-test=live-fling", f"--physics-out={os.path.join(d, 'live-fling.csv')}"]
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
        if r.returncode != 0:
            sys.exit(f"App run live-fling failed ({r.returncode}):\n{r.stderr}")

    ok = True
    print(f"{'Scenario':<22} {'Part':<24} {'max. dev.':>12}  Note")
    for fn in sorted(os.listdir(d)):
        if not fn.endswith(".csv"):
            continue
        name = fn[:-4]
        m, blocks, checks = read_csv(os.path.join(d, fn))
        for part, dp, note in compare(name, m, blocks, checks):
            unit = "" if "lp/s" in part else " lp"
            ok &= dp < a.limit
            print(f"{name:<22} {part:<24} {dp:>9.2e}{unit:<3}  {note}")
    print(f"(viewport {m['viewport']}, max {m['max']}, dpr {m['dpr']} or screen dpr for live-fling; limit {a.limit})")
    print("RESULT: " + ("all below the limit" if ok else "DEVIATION above the limit"))
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
