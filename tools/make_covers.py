# Generates 24 synthetic album covers with hard edges and text,
# so blur quality issues (banding, halos, double images) are visible.
import random, sys
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

out = Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=True)
size = 256
font = ImageFont.truetype("/System/Library/Fonts/Supplemental/Arial Bold.ttf", 44)
palettes = [
    ("#ff3b30", "#ffcc00"), ("#007aff", "#5ac8fa"), ("#34c759", "#0b3d20"),
    ("#af52de", "#ff2d55"), ("#ff9500", "#1c1c1e"), ("#ffffff", "#000000"),
]
for i in range(24):
    rnd = random.Random(i)
    a, b = palettes[i % len(palettes)]
    img = Image.new("RGB", (size, size), a)
    d = ImageDraw.Draw(img)
    kind = i % 4
    if kind == 0:
        for s in range(0, size, 32):
            d.rectangle([s, 0, s + 15, size], fill=b)
    elif kind == 1:
        for r in range(size, 0, -36):
            d.ellipse([size / 2 - r / 2, size / 2 - r / 2, size / 2 + r / 2, size / 2 + r / 2],
                      fill=b if (r // 36) % 2 else a)
    elif kind == 2:
        for _ in range(14):
            x, y = rnd.randrange(size), rnd.randrange(size)
            w = rnd.randrange(20, 90)
            d.rectangle([x, y, x + w, y + w], fill=b, outline="#ffffff", width=3)
    else:
        for y in range(0, size, 24):
            d.line([0, y, size, y + 60], fill=b, width=8)
    d.text((16, size - 64), f"{i + 1:02d}", font=font, fill="#ffffff", stroke_width=3, stroke_fill="#000000")
    img.save(out / f"cover{i:02d}.png")
