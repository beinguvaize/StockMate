"""Per-line comparison Chrome/HarfBuzz vs Slint 1.19.1 software for the Arabic strings.
Prints ink extents (2x px), width delta %, and the Pearson correlation of the per-column ink profile (1.0 = same glyphs in the
same order/positions; a bidi/shaping difference drops it sharply). Writes evidence/arabic_compare_<variant>.png (ref on top of Slint per line)."""
import os, sys
from PIL import Image, ImageDraw, ImageFont
import math
root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ev = lambda f: os.path.join(root, "evidence", f)
rows = [l.split("\t", 1) for l in open(os.path.join(root, "data/a1_arabic.tsv"), encoding="utf-8").read().splitlines() if l.strip()]
S, W, RH = 2, 1800, 88
lab = ImageFont.truetype(os.path.join(root, "fonts/Inter-SemiBold.ttf"), 22)
def band(img, i): return img.crop((0, (16 + i * 44) * S, W, (16 + i * 44) * S + RH))
def prof(b):
    r = b.resize((b.width, 1), Image.BOX); return [(255 - v) * b.height for v in r.getdata()]
def ink(p):
    xs = [i for i, v in enumerate(p) if v > 255 * 3]; return (min(xs), max(xs)) if xs else (0, 0)
def conv5(p):
    return [sum(p[max(0, i - 2):i + 3]) / 5 for i in range(len(p))]
def pearson(a, b):
    n = len(a); ma, mb = sum(a) / n, sum(b) / n
    num = sum((x - ma) * (y - mb) for x, y in zip(a, b))
    den = math.sqrt(sum((x - ma) ** 2 for x in a) * sum((y - mb) ** 2 for y in b))
    return num / den if den else 0.0
for variant in ["sans", "naskh", "sans_right"]:
    ref = Image.open(ev(f"arabic_reference_{variant}.png")).convert("L")
    sl = Image.open(ev(f"arabic_slint_{variant}.png")).convert("L")
    out = Image.new("L", (W, len(rows) * (2 * RH + 14) + 10), 255); d = ImageDraw.Draw(out)
    print(f"\n== {variant} ==  (script  ref L-R | slint L-R | widthD%  corr  (corr after best +-6px shift))")
    for i, (k, t) in enumerate(rows):
        rb, sb = band(ref, i), band(sl, i)
        pr, ps = prof(rb), prof(sb)
        (a0, a1), (b0, b1) = ink(pr), ink(ps)
        wd = 100 * ((b1 - b0) - (a1 - a0)) / max(1, a1 - a0)
        # blur profiles slightly (Slint draws thinner strokes) then correlate
        qr, qs = conv5(pr), conv5(ps)
        corr = pearson(qr, qs)
        best = max(pearson(qr[6 + s:len(qr) - 6 + s], qs[6:len(qs) - 6]) for s in range(-6, 7))
        print(f"{k:<14}{i:>3}  {a0:>5}-{a1:<5} | {b0:>5}-{b1:<5} | {wd:+6.1f}%  {corr:6.3f}  {best:6.3f}")
        y = 10 + i * (2 * RH + 14)
        out.paste(rb, (0, y)); out.paste(sb, (0, y + RH + 2)); d.line((0, y + 2 * RH + 8, W, y + 2 * RH + 8), fill=190)
    out.save(ev(f"arabic_compare_{variant}.png"))
