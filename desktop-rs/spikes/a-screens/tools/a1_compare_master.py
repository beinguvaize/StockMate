import sys
from PIL import Image, ImageDraw, ImageFont
repo, master_png, out_png = sys.argv[1], sys.argv[2], sys.argv[3]
rows = [l.split("\t", 1) for l in open(repo + "/data/a1_strings.tsv", encoding="utf-8").read().splitlines() if l.strip()]
srcs = [("Reference: Chrome/HarfBuzz", Image.open(repo + "/evidence/a1_reference_chrome.png").convert("L")),
        ("Slint 1.19.1 software (parley 0.12, harfrust 0.12)", Image.open(repo + "/evidence/a1_slint_sw.png").convert("L")),
        ("Slint master 608f0cc software (parley 0.14, harfrust 0.16.2)", Image.open(master_png).convert("L"))]
S, W, RH = 2, 1800, 88
lab = ImageFont.truetype(repo + "/fonts/Inter-SemiBold.ttf", 26)
band = lambda img, i: img.crop((0, (16 + i * 44) * S, W, (16 + i * 44) * S + RH))
def ink(b):
    px = b.load(); xs = [x for x in range(b.width) for y in range(0, b.height, 2) if px[x, y] < 140]
    return (min(xs), max(xs)) if xs else (0, 0)
print(f"{'script':<11}{'line':>4}  width delta vs reference: 1.19.1   master   pixels-changed(1.19.1 vs master)")
for i, (s, _) in enumerate(rows):
    m = [ink(band(img, i)) for _, img in srcs]
    rw = max(1, m[0][1] - m[0][0])
    a, b = band(srcs[1][1], i), band(srcs[2][1], i)
    diff = sum(1 for p, q in zip(a.getdata(), b.getdata()) if abs(p - q) > 40)
    print(f"{s:<11}{i:>4}  {100*((m[1][1]-m[1][0])-rw)/rw:+30.1f}% {100*((m[2][1]-m[2][0])-rw)/rw:+7.1f}%   {diff}")
idx = [i for i, (k, _) in enumerate(rows) if k == "bengali"]
out = Image.new("L", (W, 20 + len(idx) * (3 * (RH + 22) + 20)), 255)
d = ImageDraw.Draw(out); y = 10
for i in idx:
    for name, img in srcs:
        d.text((10, y), name, font=ImageFont.truetype(repo + "/fonts/Inter-SemiBold.ttf", 18), fill=90); y += 22
        out.paste(band(img, i), (0, y)); y += RH
    y += 20; d.line((0, y - 10, W, y - 10), fill=150, width=2)
out = out.crop((0, 0, W, y)); out.save(out_png)
