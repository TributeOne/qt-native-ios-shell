#!/usr/bin/env python3
"""Counts black starts in the launch logs of tools/black_starts.sh (question 6 of
docs/findings.md).

    python3 tools/black_starts.py <out dir>

A launch is a black start if any of its snapshots (0.5, 1.5, 3 s) has more than half of its
pixels black (no channel above 4 of 255) in the whole window or in one of the three bands
(top and bottom: the edge blurs' height; middle: Qt content only). A normal start has about
0.3 % (dark pixels of the covers). A launch without all three snapshots counts as "no
result" (the app did not quit in 30 s, or the launch failed); its log is listed.
Per variant: black starts / valid launches, the exact one-sided 95 % upper bound of the rate
(Clopper-Pearson), and Fisher's exact test (two-sided) between the variants.
"""
import glob
import math
import os
import re
import statistics
import sys

LINE = re.compile(r"black-check: (\S+) chrome (\S+) mode (\S+) ok (\S+) black (\S+) top (\S+) middle (\S+) "
                  r"bottom (\S+) mean (\S+) firstFrame (\S+) ms")


def upper95(k, n):
    # smallest p with P(X <= k | n, p) <= 0.05, by bisection
    lo, hi = k / n, 1.0
    for _ in range(60):
        mid = (lo + hi) / 2
        cdf = sum(math.comb(n, i) * mid ** i * (1 - mid) ** (n - i) for i in range(k + 1))
        lo, hi = (mid, hi) if cdf > 0.05 else (lo, mid)
    return hi


def fisher(a, b, c, d):
    # two-sided Fisher exact test for [[a, b], [c, d]]
    n1, n2, k = a + b, c + d, a + c
    def p(x):
        return math.comb(n1, x) * math.comb(n2, k - x) / math.comb(n1 + n2, k)
    p0 = p(a)
    return min(1.0, sum(p(x) for x in range(max(0, k - n2), min(k, n1) + 1) if p(x) <= p0 * (1 + 1e-9)))


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        return 1
    out = sys.argv[1]
    stats = {}
    for path in sorted(glob.glob(os.path.join(out, "logs", "*.log"))):
        name = os.path.basename(path)[:-4]
        variant = name.rsplit("-", 1)[0]
        snaps = [LINE.search(l) for l in open(path, errors="replace")]
        snaps = [m for m in snaps if m]
        s = stats.setdefault(variant, {"valid": 0, "black": [], "none": [], "first": [], "max": []})
        if len(snaps) < 3:
            s["none"].append(name)
            continue
        s["valid"] += 1
        worst = max(max(float(m.group(i)) for i in (5, 6, 7, 8)) for m in snaps)
        s["max"].append(worst)
        s["first"].append(float(snaps[0].group(10)))
        if worst > 50.0:
            s["black"].append(name)
    for variant, s in sorted(stats.items()):
        n, k = s["valid"], len(s["black"])
        print(f"{variant}: {k} black starts in {n} launches (95 % upper bound {upper95(k, n) * 100:.1f} %), "
              f"no result: {len(s['none'])} {s['none']}")
        if s["max"]:
            print(f"  worst black share per launch (%): median {statistics.median(s['max']):.2f}, max {max(s['max']):.2f}; "
                  f"first frame after QML start: median {statistics.median(s['first']):.0f} ms, "
                  f"range {min(s['first']):.0f}..{max(s['first']):.0f} ms")
        if s["black"]:
            print(f"  black: {s['black']}")
    if len(stats) == 2:
        (_, a), (_, b) = sorted(stats.items())
        ka, kb = len(a["black"]), len(b["black"])
        print(f"Fisher exact (two-sided): p = {fisher(ka, a['valid'] - ka, kb, b['valid'] - kb):.3f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
