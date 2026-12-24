#!/usr/bin/env python3
"""Make copies of the bundled Inter / Inter Tight fonts with same-width digits built in.

Slint 1.19 has no font-feature setting, so the web's `font-variant-numeric:
tabular-nums` (src/index.css) cannot be asked for at draw time. This script does what
`pyftfeatfreeze -f tnum` does: it points every character the font's `tnum` feature
changes straight at the tabular glyph in the character map, so the digits are the same
width without any feature being turned on. The outlines are not touched.

The copies get their own family name ("Inter Tnum", "Inter Tight Tnum") so the till
chooses them only for money and quantity figures; everything else keeps the original
fonts. Inter is under the SIL Open Font License 1.1 (OFL-Inter.txt), which allows
modified copies under the same licence; Inter declares no Reserved Font Name, so the
new name is for telling the families apart, not a licence requirement.

Needs fontTools (pip install fonttools). Run from this folder:
    python3 freeze_tnum.py
"""
from fontTools.ttLib import TTFont

# source file -> (output file, original family, new family)
JOBS = [
    ("Inter-Regular.ttf", "InterTnum-Regular.ttf", "Inter", "Inter Tnum"),
    ("Inter-Medium.ttf", "InterTnum-Medium.ttf", "Inter", "Inter Tnum"),
    ("InterTight-Medium.ttf", "InterTightTnum-Medium.ttf", "Inter Tight", "Inter Tight Tnum"),
    ("InterTight-SemiBold.ttf", "InterTightTnum-SemiBold.ttf", "Inter Tight", "Inter Tight Tnum"),
]


def tnum_map(font):
    """glyph -> tabular glyph, from the single-substitution lookups of `tnum`."""
    gsub = font["GSUB"].table
    out = {}
    for rec in gsub.FeatureList.FeatureRecord:
        if rec.FeatureTag != "tnum":
            continue
        for li in rec.Feature.LookupListIndex:
            lookup = gsub.LookupList.Lookup[li]
            for st in lookup.SubTable:
                if lookup.LookupType == 7:  # extension
                    st = st.ExtSubTable
                if getattr(st, "mapping", None):
                    out.update(st.mapping)
    return out


def freeze(src, dst, old_family, new_family):
    font = TTFont(src)
    sub = tnum_map(font)
    if not sub:
        raise SystemExit(f"{src}: no tnum feature")
    changed = 0
    for table in font["cmap"].tables:
        for cp, glyph in list(table.cmap.items()):
            if glyph in sub:
                table.cmap[cp] = sub[glyph]
                changed += 1
    old_ps = old_family.replace(" ", "")
    new_ps = new_family.replace(" ", "")
    for rec in font["name"].names:
        if rec.nameID in (1, 4, 16, 21):
            rec.string = str(rec).replace(old_family, new_family, 1)
        elif rec.nameID in (3, 6):
            rec.string = str(rec).replace(old_ps, new_ps, 1)
    font.save(dst)
    print(f"{dst}: {changed} character-map entries now tabular, family '{new_family}'")


if __name__ == "__main__":
    for job in JOBS:
        freeze(*job)
