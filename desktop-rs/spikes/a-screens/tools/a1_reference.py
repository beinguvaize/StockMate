"""Builds evidence/a1_reference.html from data/a1_strings.tsv with the same layout and the
same bundled fonts as the Slint A1 window, then screenshots it with headless Chrome
(HarfBuzz shaping) at device scale 2 -> evidence/a1_reference_chrome.png."""
import html, os, subprocess, sys, tempfile
root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
rows = [l.split("\t", 1) for l in open(os.path.join(root, "data/a1_strings.tsv"), encoding="utf-8").read().splitlines() if l.strip()]
fonts = [("Inter", "Inter-Regular.ttf"), ("NS", "NotoSans-Regular.ttf")] + [
    ("NS" + s, f"NotoSans{s}-Regular.ttf") for s in ["Malayalam", "Devanagari", "Tamil", "Telugu", "Kannada", "Bengali", "Gujarati"]]
ff = "".join(f"@font-face{{font-family:'{n}';src:url('file://{root}/fonts/{f}');}}\n" for n, f in fonts)
stack = ",".join(f"'{n}'" for n, _ in fonts)
body = "".join(f'<div class="l" style="top:{16+i*44}px">{html.escape(t)}</div>\n' for i, (_, t) in enumerate(rows))
h = 32 + 44 * len(rows)
doc = f"""<!doctype html><meta charset="utf-8"><style>{ff}
html,body{{margin:0;background:#fff;width:900px;height:{h}px;overflow:hidden}}
.l{{position:absolute;left:16px;width:868px;height:44px;line-height:44px;font-size:22px;font-family:{stack};white-space:pre;overflow:hidden;color:#000;font-kerning:normal}}
</style>{body}"""
out_html = os.path.join(root, "evidence/a1_reference.html")
open(out_html, "w", encoding="utf-8").write(doc)
chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
prof = tempfile.mkdtemp(prefix="a1chrome")
out_png = os.path.join(root, "evidence/a1_reference_chrome.png")
subprocess.run([chrome, "--headless=new", "--disable-gpu", "--no-first-run", "--disable-background-networking",
    "--disable-component-update", "--disable-sync", "--allow-file-access-from-files", f"--user-data-dir={prof}",
    "--hide-scrollbars", "--force-device-scale-factor=2", f"--window-size=900,{h}", "--virtual-time-budget=3000",
    f"--screenshot={out_png}", "file://" + out_html], check=True, capture_output=True)
print(out_png)
