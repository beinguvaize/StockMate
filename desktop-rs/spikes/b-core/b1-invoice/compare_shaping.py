"""Compare Typst (rustybuzz) glyph ids with CoreText glyph ids for the same strings and fonts.
usage: python3 compare_shaping.py typst.json coretext.json report.txt"""
import json, sys

FAM = {"ml": "Noto Sans Malayalam", "hi": "Noto Sans Devanagari", "ta": "Noto Sans Tamil"}
ty = json.load(open(sys.argv[1]))
ct = json.load(open(sys.argv[2]))
lines, bad = [], 0
per = {}
for a, b in zip(ty, ct):
    assert a["text"] == b["text"]
    lang = a["lang"]
    # Typst: glyphs from the script font only (spaces may come from Inter); drop the space glyph (gid 3 in Noto).
    tg = [g for r in a["runs"] if r["font"] == FAM[lang] for g, ch in zip(r["gids"], [None] * len(r["gids"]))]
    tg = [g for r in a["runs"] if r["font"] == FAM[lang] for g in r["gids"]]
    other = [r for r in a["runs"] if r["font"] != FAM[lang] and r["text"].strip()]
    tg = [g for g in tg if g != 3]
    cg = [g for g in b["gids"] if g != 3]
    ok = tg == cg and not other and all("Noto" in f for f in b["fonts"])
    per.setdefault(lang, [0, 0])
    per[lang][0] += ok
    per[lang][1] += 1
    if not ok:
        bad += 1
    lines.append(f"{'MATCH' if ok else 'DIFF '} [{lang}] {a['text']}\n    typst    {tg}\n    coretext {cg} fonts={b['fonts']}" + (f"\n    non-script runs: {other}" if other else ""))
summary = "per script: " + ", ".join(f"{k}: {v[0]}/{v[1]}" for k, v in per.items()) + f"; total diffs: {bad}"
open(sys.argv[3], "w").write(summary + "\n\n" + "\n".join(lines) + "\n")
print(summary)
