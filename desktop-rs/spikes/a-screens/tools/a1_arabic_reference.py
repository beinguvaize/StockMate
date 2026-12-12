"""Chrome/HarfBuzz reference for data/a1_arabic.tsv, same layout and same bundled fonts as the Slint A1Arabic window.
Writes evidence/arabic_reference_{sans,naskh,sans_right}.png (+ .html). unicode-bidi:plaintext = first-strong paragraph direction
(what Slint/parley does); text-align is explicit so left/right placement is comparable."""
import html, os, subprocess, tempfile
root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
rows = [l.split("\t", 1) for l in open(os.path.join(root, "data/a1_arabic.tsv"), encoding="utf-8").read().splitlines() if l.strip()]
fonts = [("Inter", "Inter-Regular.ttf"), ("NS", "NotoSans-Regular.ttf"), ("NSArabic", "NotoSansArabic-Regular.ttf"),
         ("NaskhArabic", "NotoNaskhArabic-Regular.ttf"), ("NSDeva", "NotoSansDevanagari-Regular.ttf")]
ff = "".join(f"@font-face{{font-family:'{n}';src:url('file://{root}/fonts/{f}');}}\n" for n, f in fonts)
chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
h = 32 + 44 * len(rows)
for name, stack, align in [("sans", "'Inter','NS','NSArabic','NSDeva'", "left"),
                           ("naskh", "'NaskhArabic','Inter','NS','NSDeva'", "left"),
                           ("sans_right", "'Inter','NS','NSArabic','NSDeva'", "right")]:
    body = "".join(f'<div class="l" style="top:{16+i*44}px">{html.escape(t)}</div>\n' for i, (_, t) in enumerate(rows))
    doc = f"""<!doctype html><meta charset="utf-8"><style>{ff}
html,body{{margin:0;background:#fff;width:900px;height:{h}px;overflow:hidden}}
.l{{position:absolute;left:16px;width:868px;height:44px;line-height:44px;font-size:22px;font-family:{stack};white-space:pre;overflow:hidden;color:#000;font-kerning:normal;unicode-bidi:plaintext;text-align:{align}}}
</style>{body}"""
    out_html = os.path.join(root, f"evidence/arabic_reference_{name}.html")
    open(out_html, "w", encoding="utf-8").write(doc)
    out_png = os.path.join(root, f"evidence/arabic_reference_{name}.png")
    prof = tempfile.mkdtemp(prefix="a1arab")
    subprocess.run([chrome, "--headless=new", "--disable-gpu", "--no-first-run", "--disable-background-networking",
        "--disable-component-update", "--disable-sync", "--allow-file-access-from-files", f"--user-data-dir={prof}",
        "--hide-scrollbars", "--force-device-scale-factor=2", f"--window-size=900,{h}", "--virtual-time-budget=3000",
        f"--screenshot={out_png}", "file://" + out_html], check=True, capture_output=True)
    print(out_png)
