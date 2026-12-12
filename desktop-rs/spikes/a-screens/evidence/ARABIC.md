# A1 Arabic: does Arabic work in Slint 1.19.1 for a shop till?

Date: 12 Dec 2026. Same stack and method as A1 (Slint 1.19.1, software renderer, headless, 2x; reference = headless Chrome/HarfBuzz drawing the same TTFs).
Fonts: Noto Sans Arabic (default Arabic fallback, `Arab` script) and Noto Naskh Arabic (selected with `font-family`). Both Regular, OFL 1.1 (the font name tables say so; licence text in `fonts/NotoArabic-OFL.txt`). The two files were copied from a local LibreOffice install, not downloaded.
Code: `src/bin/a1_arabic.rs` (`--sw`, `--typing`), `ui/all.slint` (A1Arabic, A1ArabicTable), `data/a1_arabic.tsv` (23 lines), `tools/a1_arabic_reference.py`, `tools/a1_arabic_compare.py`.

| # | Item | Verdict |
|---|---|---|
| 1 | Shaping | PASS |
| 2 | Bidi / direction / alignment | PASS (with two spec-correct traps, below) |
| 3 | Typing / cursor / Backspace | PARTIAL (works; cursor keys are logical, not visual) |
| 4 | Match to Chrome reference | PASS |
| 5 | RTL layout mirroring in Slint | NOT AVAILABLE |
| 6 | Hindi control | PASS |

## 1. Shaping: PASS
`arabic_slint_sans.png`, `arabic_slint_naskh.png`. Joined forms (بببب سسس عععع), isolated vs joined (ع غ ه / عغه), lam-alef ligatures (لا لأ لإ لآ, الله, لابتوب), harakat (مُحَمَّد بِسْمِ اللَّهِ الرَّحْمَٰنِ, الْحَلِيبُ سُكَّرٌ أُرْزٌ: fatha, damma, kasra, shadda, sukun, tanwin, dagger alef all stacked and positioned) and the product names (أرز بسمتي ١ كجم, سكر 5 كجم, حليب طازج) look right by eye in both fonts.

## 4. Match to the reference: PASS
`arabic_metrics.txt` (per line: ink extents, width delta, column-ink correlation), `arabic_compare_{sans,naskh,sans_right}.png` (Chrome above, Slint below, per line).
Across 23 lines x 3 variants (Sans left, Naskh left, Sans right-aligned) every line has the same ink extent within 0-1 px at 2x (widths within 1.1%, worst: one Naskh line, 2 px of 180), and column-profile correlation 0.998-1.000, so the same glyphs in the same order. Right-aligned lines end at the same pixel as Chrome. Slint strokes are a little thinner than Chrome on macOS (known from A1).

## 2. Bidi: PASS
- Direction is first-strong per line (like Chrome `unicode-bidi: plaintext`): Arabic-first lines run right to left, Latin-first lines left to right, an RLM prefix flips a Latin-first line to RTL. All match Chrome.
- Text boxes do not flip their default alignment: an RTL line in a plain `Text` still starts at the LEFT edge. Right alignment needs explicit `horizontal-alignment: right` (works; `arabic_slint_sans_right.png`). In the table test (`arabic_table_rtl.png`, `arabic_table_left.png`) a right-aligned name cell shows Arabic, Latin+Arabic and Hindi names flush right, qty centred, price right. Cell borders, column order and header order are NOT mirrored (nothing does that automatically, see 5).
- Digits: Western (5, 450.00) and Arabic-Indic (١٢٣ ٤٥٠٫٠٠ ٣٬٥٠٠) both render in Inter/Noto with the right glyphs; digit runs stay left-to-right inside RTL text. Arabic-Indic decimal/thousands separators render.
- Two traps that are correct per the Unicode bidi algorithm (Chrome does the same) but will surprise a till:
  1. "Basmati أرز 5kg" draws as `Basmati 5 أرزkg`: a digit after Arabic letters is treated as an Arabic number and sits inside the RTL run.
  2. In an Arabic line, a currency sign before a number lands on the wrong side: `الإجمالي: ₹1,234.50` draws `1,234.50₹`. Fix that works in Slint (tested): put U+2066 ... U+2069 (LRI/PDI) or a U+200E (LRM) before the amount, then it draws `₹1,234.50`. Receipts and tables need this on every amount in an RTL context.

## 3. Typing in a TextInput (synthetic key events): PARTIAL
Raw log: `arabic_typing.txt`. Images: `arabic_typing_*.png`. Cursor pixel x was found by diffing consecutive frames.
- Typing code point by code point (what a keyboard sends) works; the string is stored in logical order (`حليب طازج` = 9 code points). A whole committed string ("سكر 5 كجم" as one event, like an IME commit or paste) works.
- Text shaping while typing is correct; harakat typed as separate code points attach to their letters; lam + alef typed separately renders the ligature.
- Backspace removes ONE code point, logically: it removes the last typed letter; after مُحَمَّد it removed only the final د; Backspace after lam-alef left only ل. (Same as A1 Indic.) Delete and mid-string Backspace also work on logical positions.
- LeftArrow / RightArrow are LOGICAL, not visual. In Arabic text LeftArrow moves the cursor backwards in the string, which on screen moves it to the RIGHT (end of string = visual left edge x=24; after 3 LeftArrows the cursor is at x=58). Confirmed in the source: `TextCursorDirection::Backward/Forward` in `i-slint-core/items/text.rs` use grapheme boundaries in logical order. In the mixed line the cursor goes monotonically along the Latin run but the arrow keys always mean "previous/next character", so inside RTL runs the on-screen direction is reversed. Arrow steps are whole grapheme clusters (harakat with their letter: 14 -> 8 -> 4 -> 0 bytes).
- Home/End did not behave as visual line ends in my test: `Home` left the cursor unchanged (twice) and `End` went to the logical end (the visual LEFT end of an Arabic line). Home/End use a visual x position in the source, so this looks like a bug or a limit with RTL, not investigated further.
- The editor has no RTL cursor indicator and the field stays left-aligned. Upstream issue #7841 (open): "Add support for text editing with bi-directional text... cursor placement is wrong."
Not verified: real keyboard, a Windows Arabic keyboard layout, any IME (same limit as A1), selection by mouse/shift-arrow, copy/paste, and visual-order arrow keys as Windows/browsers do them (I did not run a browser editing test, so the comparison with browser arrow behaviour is from general knowledge).

## 5. RTL interface mirroring in Slint 1.19.1: NOT AVAILABLE
Checked 12 Dec 2026 against the project changelog (raw CHANGELOG.md on master, current to 1.19.1, 24 Nov 2026), the 1.19.1 source (no layout-direction property anywhere in i-slint-core / i-slint-compiler) and the GitHub issue tracker:
- Only RTL entry in the changelog is a text fix: "Fixed `overflow: elide` with right-to-left and mixed-direction text" (issue #14434, closed 29 Oct 2026).
- Open issue #2294, "Add support for right-to-left layouts / alignments": proposes `start`/`end` alignments, a global layout direction initialised from the language, and automatic right alignment of unaligned RTL text. Not implemented.
- Open issue #13504: `reverse` ordering for HorizontalLayout/VerticalLayout (what a manual mirror would need). Not implemented.
- Open issue #7841: bidi text editing (above).
So a mirrored UI today means doing it by hand: swapping column order and alignments per language in the `.slint` code. I did not build one.

## 6. Hindi control: PASS
Two Devanagari lines (चावल बासमती 5 किलो — श्री धर्मेंद्र क्ष त्र ज्ञ and बासमती चावल ₹450.00, कृष्णा ट्रेडर्स, द्ध ह्र र्क) are in every Arabic comparison and match Chrome (corr 0.999, width delta 0.0%, all three variants). Re-running `a1_text --sw` after the font/lib change produced a PNG pixel-identical to the committed `a1_slint_sw.png`, and `a1_text --typing` output is identical to the committed `a1_typing.txt`.

## Not verified
Real keyboard input, Windows (this ran on macOS arm64 only), any Arabic IME, thermal printing of Arabic (receipt printer code page / bitmap rendering is out of scope here), Arabic with a GPU renderer (software only this time; A1 showed both renderers agree), line wrapping of long RTL text, and mouse cursor placement in RTL text.
