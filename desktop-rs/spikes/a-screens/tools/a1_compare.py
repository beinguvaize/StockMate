"""Side-by-side comparison per script: HarfBuzz reference (headless Chrome) | Slint software | Slint FemtoVG.
Writes evidence/a1_compare_<script>.png and prints ink-extent metrics per line."""
import os
from PIL import Image, ImageDraw, ImageFont
root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ev = lambda f: os.path.join(root, "evidence", f)
rows = [l.split("\t", 1) for l in open(os.path.join(root, "data/a1_strings.tsv"), encoding="utf-8").read().splitlines() if l.strip()]
srcs = [("Reference: Chrome/HarfBuzz", Image.open(ev("a1_reference_chrome.png")).convert("L")),
        ("Slint 1.19.1 software", Image.open(ev("a1_slint_sw.png")).convert("L")),
        ("Slint 1.19.1 FemtoVG (GPU)", Image.open(ev("a1_slint_gpu.png")).convert("L"))]
S, W, RH = 2, 1800, 88
lab = ImageFont.truetype(os.path.join(root, "fonts/Inter-SemiBold.ttf"), 26)
def band(img, i): return img.crop((0, (16 + i * 44) * S, W, (16 + i * 44) * S + RH))
def ink(b):
    px = b.load(); xs = [x for x in range(b.width) for y in range(0, b.height, 2) if px[x, y] < 140]
    return (min(xs), max(xs), len(xs)) if xs else (0, 0, 0)
scripts = []
for s, _ in rows:
    if s not in scripts: scripts.append(s)
print(f"{'script':<11}{'line':>4}  {'ref L-R':>11} {'sw L-R':>11} {'gpu L-R':>11}  widthΔsw% widthΔgpu%")
for s in scripts:
    idx = [i for i, (k, _) in enumerate(rows) if k == s]
    out = Image.new("L", (W * 3 + 40, 50 + len(idx) * (RH + 10)), 255)
    d = ImageDraw.Draw(out)
    for c, (name, img) in enumerate(srcs):
        d.text((c * (W + 20) + 10, 10), name, font=lab, fill=0)
    for r, i in enumerate(idx):
        m = []
        for c, (_, img) in enumerate(srcs):
            b = band(img, i); out.paste(b, (c * (W + 20), 50 + r * (RH + 10))); m.append(ink(b))
        y = 50 + r * (RH + 10) + RH + 4
        d.line((0, y, out.width, y), fill=200)
        rw = max(1, m[0][1] - m[0][0])
        print(f"{s:<11}{i:>4}  {m[0][0]:>5}-{m[0][1]:<5} {m[1][0]:>5}-{m[1][1]:<5} {m[2][0]:>5}-{m[2][1]:<5}  {100*((m[1][1]-m[1][0])-rw)/rw:+8.1f} {100*((m[2][1]-m[2][0])-rw)/rw:+9.1f}")
    for c in (1, 2):
        x = c * (W + 20) - 10; d.line((x, 0, x, out.height), fill=120, width=2)
    out.save(ev(f"a1_compare_{s}.png"))
