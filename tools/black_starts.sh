#!/bin/sh
# Question 6 (docs/findings.md): N cold launches per bar variant, interleaved (native, qml,
# then qml, native, ...), each with --black-check (Main.qml, ScreenProbe): the app snapshots the
# screen 0.5, 1.5 and 3 s after start, logs the black pixel share and quits.
#   DEVICE=<device id> [BUNDLE_ID=<bundle id>] tools/black_starts.sh <out dir> [N=30] [extra app arguments...]
# One log per launch (<out>/logs/<variant>-<k>.log); a launch whose app does not quit within
# 30 s is ended (SIGALRM) and shows no "black-check: 3" line. tools/black_starts.py counts.
set -u
OUT=$1; N=${2:-30}; shift; [ $# -gt 0 ] && shift
D=${DEVICE:?set DEVICE to the device identifier (xcrun devicectl list devices)}
APP=${BUNDLE_ID:-com.example.nativeshell}
mkdir -p "$OUT/logs"
k=1
while [ $k -le $N ]; do
  if [ $((k % 2)) -eq 1 ]; then order="native qml"; else order="qml native"; fi
  for c in $order; do
    perl -e 'alarm shift; exec @ARGV' 30 xcrun devicectl device process launch --device "$D" --console \
      --terminate-existing "$APP" --chrome=$c --black-check=$c-$k "$@" > "$OUT/logs/$c-$k.log" 2>&1
    echo "$c-$k: $(grep -c 'black-check:' "$OUT/logs/$c-$k.log") snapshots"
  done
  k=$((k + 1))
done
