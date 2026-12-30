# Compares two capture folders pixel by pixel: python3 -I compare.py BEFORE_DIR AFTER_DIR
# Prints, for each PNG in both, the share of differing pixels, the box around them, and the largest difference in any
# colour channel (0–255). Identical = 0 pixels. A largest difference of 1 is rounding in iOS's own blurred glass.
import sys, os
from PIL import Image, ImageChops
before, after = sys.argv[1], sys.argv[2]
names = sorted(n for n in os.listdir(before) if n.endswith(".png") and os.path.exists(os.path.join(after, n)))
worst = 0
for n in names:
    a = Image.open(os.path.join(before, n)).convert("RGB")
    b = Image.open(os.path.join(after, n)).convert("RGB")
    if a.size != b.size:
        print(f"{n}: different sizes {a.size} vs {b.size}"); worst = max(worst, 1); continue
    d = ImageChops.difference(a, b)
    box = d.getbbox()
    count = sum(1 for p in d.getdata() if p != (0, 0, 0)) if box else 0
    peak = max(max(px) for px in d.getdata()) if box else 0
    share = count / (a.size[0] * a.size[1])
    worst = max(worst, share)
    print(f"{n}: {'identical' if not box else f'{count} px differ ({share:.4%}) in {box}, largest channel difference {peak}'}")
print(f"{len(names)} pairs compared; largest difference {worst:.4%}")
