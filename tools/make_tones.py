# Generates three quiet 30 s test tracks (soft chords with a slow swell) as 16-bit mono
# WAV, for the placeholder player in ios/SystemMedia.swift. Standard library only.
# Usage: python3 tools/make_tones.py audio
import math, struct, sys, wave
from pathlib import Path

out = Path(sys.argv[1] if len(sys.argv) > 1 else "audio")
out.mkdir(parents=True, exist_ok=True)
rate, seconds, level = 44100, 30, 0.12
# root, third and fifth in Hz: A major, F major, C major
chords = [(220.00, 277.18, 329.63), (174.61, 220.00, 261.63), (261.63, 329.63, 392.00)]
for i, chord in enumerate(chords):
    frames = bytearray()
    n = rate * seconds
    for k in range(n):
        t = k / rate
        fade = min(1.0, t / 1.5, (seconds - t) / 1.5)            # 1.5 s in and out
        swell = 0.75 + 0.25 * math.sin(2 * math.pi * 0.2 * t)     # one swell every 5 s
        s = sum(math.sin(2 * math.pi * f * t) / (j + 1) for j, f in enumerate(chord))
        frames += struct.pack("<h", int(32767 * level * fade * swell * s / 1.84))
    with wave.open(str(out / f"tone{i}.wav"), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(bytes(frames))
    print(out / f"tone{i}.wav")
