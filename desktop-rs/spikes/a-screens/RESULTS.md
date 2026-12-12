# Group A (screens): Slint proof results

Date: 12 Dec 2026. Machine: macOS arm64 (Apple Silicon), Homebrew cargo 1.100.1.
Crates: **slint 1.19.1** (newest on crates.io). Under it: parley 0.12.0, fontique 0.12.0, **harfrust 0.12.0** (the shaper), femtovg 0.28.0, winit 0.30.13, accesskit 0.25.2.
Fonts are loaded from `fonts/`: Inter 4.1 (Regular and SemiBold) and Noto Sans plus Noto Sans Malayalam, Devanagari, Tamil, Telugu, Kannada, Bengali and Gujarati (hinted TTF from notofonts.github.io). All are under the OFL; the licence files are in `fonts/`.
Time spent: about 2 h 15 min in total (A1 about 1 h, A2 25 min, A3 20 min, A4 30 min).

| Exp | Verdict |
|---|---|
| A1 Indic text | **FAIL** for Bengali only. Every other script matches the reference. |
| A2 50k-row table | **PASS WITH LIMITS** |
| A3 No-GPU fallback and footprint | **PASS WITH LIMITS** |
| A4 Till ergonomics | **PASS WITH LIMITS** |

## How fonts are wired (applies to all experiments)
`src/lib.rs::install_bundled_fonts()` builds a fontique collection with **`system_fonts: false`**. It registers the bundled files, makes Inter then Noto Sans the generic `sans-serif` and `system-ui` family, and calls `append_fallbacks(Script "Mlym"/"Deva"/…, Noto font)` for each script. This needs the cargo feature `unstable-fontique-012`. Without it, `.slint` can set only one `font-family` per element, with no list of fallbacks. Indic text would then fall back to whatever font the OS has (Sangam MN on macOS, Nirmala UI on Windows), not the bundled Noto fonts. The API is marked unstable and could change in a minor release.

## A1: Indic-script text on screen: FAIL (Bengali), every other script passes
**What was rendered:** 31 lines in `data/a1_strings.tsv`. They cover product and customer names, the Malayalam chillus in both the atomic form and the old ZWJ form (ൺ ൻ ർ ൽ ൾ ൿ, ന്റ, ക്ഷ, ള്ള, സ്ത്ര, ക്ര്യ, ശ്രീ), Devanagari (क्ष त्र ज्ञ श्र र्क कि कृ द्ध ह्र श्री धर्मेंद्र), Tamil (கொ கோ கௌ கை ஸ்ரீ க்ஷ), Telugu, Kannada, Bengali, Gujarati, native digits, ₹ with Indian grouping (₹1,23,456.50 and ₹12,34,56,789.00), and mixed English/Indic lines.
**How it was compared:** the same layout was rendered three ways at 2× scale. (1) Slint's software renderer, headless, using `MinimalSoftwareWindow`. (2) Slint's default GPU renderer (FemtoVG on OpenGL), captured with `Window::take_snapshot()`. (3) A reference: headless Chrome, which shapes with HarfBuzz, drawing the same TTF files. `tools/a1_compare.py` builds one comparison PNG per script and measures the ink extent of every line. I also checked each line by eye at full resolution.

| Script | Result | Failing clusters |
|---|---|---|
| Malayalam | **match** (including ZWJ chillus, ന്റ, ക്ഷ, ള്ള, ക്ര്യ) | none |
| Devanagari | **match** (reph, i-matra reordering, श्री, conjuncts) | none |
| Tamil | **match** (கொ கோ கௌ கை reorder correctly, ஸ்ரீ) | none |
| Telugu | **match** | none |
| Kannada | **match** | none |
| Gujarati | **match** | none |
| Mixed Latin/Indic/₹ | **match** | none |
| **Bengali** | **WRONG** | Every **ra-phala** (consonant + ্ + র) is drawn with a visible hasanta and a full র: শ্রী, ত্র, ন্দ্র, স্ত্র, প্র, ক্র, গ্র, স্ক্র, ট্র্যা. Reph (র্ক), ya-phala (ব্য), ক্ষ and জ্ঞ are correct. |

Software and GPU output are the same in every line, because both go through parley and harfrust. Line widths agree with the reference within 0.4% on every non-Bengali line; the Bengali lines are 4–19% wider. Slint draws visibly thinner strokes than Chrome on macOS. That is a weight difference, not a shaping error.
**Root cause, proven:** `tools/harfrust_check` shapes the same Bengali font directly with harfrust, without Slint. Version 0.12.0 gives `শ্রী → [53, 70(hasanta), 51(RA), 61]`, which is wrong. The latest harfrust, 0.16.2, gives `[246, 281, 61]`, which is correct (`evidence/a1_harfrust_bengali.txt`). So this is an upstream shaper bug that has already been fixed. Slint 1.19.1 cannot get the fix because parley 0.12 pins harfrust 0.12. It should clear up once Slint moves to a newer parley. I did not try to patch it in.
**Typing (`a1_text --typing`, `evidence/a1_typing.txt`):** synthetic key events that type ക്ഷ, ന്റെ, കൊ, श्री कि and கொ one code point at a time all insert correctly. Backspace removes **one code point**: ന്റെ becomes ന്റ, the same as Chrome and Windows. Left arrow and Delete move by **whole grapheme cluster**: the cursor jumps over ന്റെ in one step, and Delete removes கொ whole. That matches browsers.
**IME:** the docs' TextInput page says nothing about IME, preedit or complex-script input. The docs.slint.dev software-renderer page still says text is "limited to western scripts". That is stale: this test shows the software renderer shaping Indic text correctly, Bengali aside. In the code, the winit backend handles `Ime::Preedit` and `Ime::Commit` (`i-slint-backend-winit/winitwindowadapter.rs:1672`). **A real IME was not exercised.** This machine has no Indic input source enabled, adding one means changing system settings, and the session cannot reach the display: `screencapture` fails and no window gets drawn on screen. `a1_text --type-ui` opens a text field for a manual test with macOS Hindi Transliteration or Windows Malayalam/Hindi phonetic input.
Evidence: `a1_compare_{malayalam,devanagari,tamil,telugu,kannada,bengali,gujarati,mixed}.png`, `a1_slint_sw.png`, `a1_slint_gpu.png`, `a1_reference_chrome.png`, `a1_reference.html`, `a1_metrics.txt`, `a1_typing.txt`, `a1_typing_after_input.png`, `a1_harfrust_bengali.txt`.
Surprises: shaping is otherwise HarfBuzz-grade in both renderers. The font-fallback list needs an unstable API. The docs are stale about scripts in the software renderer.

## A2: 50,000-product table: PASS WITH LIMITS
All figures are from the release build, software renderer, headless, 1366×768 at scale 1, from `a2_table --bench` (`evidence/a2_bench.txt`; two runs agreed):

| Measure | Result |
|---|---|
| Time to first paint (process start → first frame, including generating 50k products) | **34–51 ms**; the first frame itself takes about 3 ms |
| Scroll frames (300 wheel ticks of 96 px) | median **0.56 ms**, p95 0.63, worst 0.77 |
| Scroll frames (300 × 12 px) | median 0.54, worst 0.61 |
| Keyboard (Down ×50, PageDown ×50) frames | median 0.64, worst 0.87; reached row 1→51→751 |
| Full-window forced repaint | median 0.48 ms, worst 0.53 |
| Sort 50k (model + frame) | name 5.6 ms; code 1.5; price 2.1; stock 1.9 |
| Filter per keystroke (scan 50k + reset + frame) | 2.8–6.7 ms, worst 6.7 ms ("basmati", "അരി", "p0123"); 5.6 ms worst when typed through real key events into the LineEdit |
| RSS | headless 40 MB; on-screen idle 169 MB with the software renderer, 113 MB with FemtoVG (see A3) |

**Limit:** these are render times without the cost of presenting to the screen. On-screen frame timing could not be measured because the display is not available to this session: `SLINT_DEBUG_PERFORMANCE` reported 0 frames per second because no redraws were delivered. Windows needs its own on-screen measurement (see the steps under A3).
**Widget:** the built-in `StandardTableView` was enough for rendering. It uses a virtualised `ListView`, and its header click emits `sort-ascending`/`sort-descending` (I did the sorting in Rust). The model had to be custom: `ProductTable` implements `Model` lazily over a `Vec<u32>` view of indices, about 30 lines, plus about 50 lines for filtering and sorting. The built-in keyboard handling is **Up/Down only**. PageUp/PageDown and Ctrl+Home/End came from a wrapping `FocusScope` that calls `set-current-row`, about 15 lines of `.slint`. The whole app is about 236 lines of Rust (60 of them the data generator) and 58 lines of `.slint`.
Rerun: `CARGO_TARGET_DIR=…/desktop-rs/target cargo build --release --bins`, then `target/release/a2_table --bench`, or run `a2_table` for the interactive window with `SLINT_BACKEND=winit-software`.
Evidence: `a2_bench.txt`, `a2_first_paint_sw.png`, `a2_after_scroll_sw.png`, `a2_keyboard_sw.png`, `a2_sorted_sw.png`, `a2_filtered_sw.png`.
Surprise: the software renderer is very fast here. Partial repaint means a scroll redraws only the list area.

## A3: No-GPU fallback and footprint: PASS WITH LIMITS
**Choosing the renderer** (`a3_fallback`, `evidence/a3_fallback.txt`). Each of these was observed. The renderer was identified by whether `set_rendering_notifier` was refused, which only the software renderer does.
- Default build: GPU (FemtoVG).
- `SLINT_BACKEND=winit-software`: software.
- In code, `slint::BackendSelector::new().renderer_name("software".into()).select()`: software.

**Automatic fallback:** the docs say the order is Skia, then FemtoVG, then software if a renderer fails. The code (`i-slint-backend-winit/lib.rs:178-215, 941`) only falls back when the renderer **factory** fails, which happens before the window is created. On **Windows**, FemtoVG first runs a probe: it makes a throwaway WGL context and checks for OpenGL 2 (`renderer/femtovg/glprobe.rs`, "in virtual machines it often provides only OpenGL 1.1"). If that fails, it falls back to software. That is the case that matters for old Windows PCs, virtual machines and RDP sessions. On macOS and Linux there is no such early probe, so a GL failure later in `resume()` is returned as an error with no fallback. I could not simulate a GL failure here: asking for OpenGL 9.9 still succeeded on macOS. The fallback was therefore **not observed working**. Recommended belt and braces: if `run()` returns an error, relaunch with `SLINT_BACKEND=winit-software`. This must be done by relaunching, because Slint allows the platform to be set only once per process. `a3_fallback app-fallback` contains this code path.

**Footprint** (release build, stripped, thin LTO; `evidence/a3_binary_size.txt`, `a3_idle_rss.txt`):
- `a2_table` is 13.9 MB and contains both renderers and the accessibility support. Fonts are not embedded; they are about 3 MB on disk.
- `a1_text` is 11.5 MB.
- Idle memory, on-screen window at 1366×768 on a 2× Retina display, 50k rows loaded: **169 MB with software, 113 MB with FemtoVG**. These figures were taken while the display was unavailable, so treat them as indicative.
- Headless software, all 50k rows: 40 MB.

**Windows:** I cannot run Windows here. The docs list only Windows 10 (x86-64) and Windows 11 (x86-64, aarch64) as tested; no minimum version is stated and Windows 7/8 are not mentioned. The Windows page says nothing about software rendering. The software renderer needs no GPU. FemtoVG needs OpenGL 2.0, and there is the probe described above. The `accesskit_windows 0.35.3` crate is in the dependency graph for Windows targets.
**To repeat A1–A3 on Windows 10 or a `windows-latest` runner** (no workflow was created):
```
# prerequisites: Rust stable (rustup, MSVC toolchain), Python 3 + pip install pillow, Google Chrome
git clone … && git checkout spike/rust-desktop-proof
cd desktop-rs\spikes\a-screens
set CARGO_TARGET_DIR=%CD%\..\..\target
cargo build --release --bins
..\..\target\release\a1_text.exe --sw
..\..\target\release\a1_text.exe --gpu            :: needs an interactive desktop; on CI runners use --sw only
..\..\target\release\a1_text.exe --typing
:: tools\a1_reference.py hard-codes the macOS Chrome path; on Windows change `chrome` to
:: C:\Program Files\Google\Chrome\Application\chrome.exe and use file:///C:/... URLs
python tools\a1_reference.py && python tools\a1_compare.py
..\..\target\release\a2_table.exe --bench
set SLINT_BACKEND=winit-software& ..\..\target\release\a2_table.exe --idle 5
set SLINT_BACKEND=winit-femtovg& ..\..\target\release\a2_table.exe --idle 5
set SLINT_BACKEND=& ..\..\target\release\a3_fallback.exe default
:: on a VM without a GPU (or a runner), "default" should print renderer=software via the OpenGL-2 probe
..\..\target\release\a4_till.exe --selftest
dir ..\..\target\release\*.exe
```
Note: `rss_kib()` shells out to `ps`, which Windows does not have. Read memory in Task Manager or with `Get-Process a2_table | select WS`.
Surprises: the automatic fallback is stronger on Windows than on macOS, which suits us. Software rendering costs more RAM than GPU rendering on macOS.

## A4: Till ergonomics: PASS WITH LIMITS
`a4_till --selftest` drives both windows headlessly with key events (`evidence/a4_selftest.txt`): **18 of 23 checks pass.** The 5 failures are the deliberate "idiomatic way does not work" probes listed below.
- **Worked out of the box:**
  - `KeyBinding { keys: @keys(F2) }` (new in 1.19) fires F2/F3/F6/F8/F10 while the search LineEdit keeps focus.
  - Enter in the search box adds an item.
  - The second window (`CustomerDisplay`) shares the same `VecModel` and updates live; totals mirror.
  - `focus()` and `select-all()` give "search always regains focus" in one line per action.
  - The required `AboutSlint` badge is included.
- **Needed workarounds:**
  1. **Alt+1..4 through `KeyBinding` FAILS.** The focused LineEdit accepts "1" before the binding sees it, so the digit is typed into the search box. **Fix:** catch Alt+digit in `capture-key-pressed` on an outer `FocusScope`; it runs before the child. With that fix, all 4 pass.
  2. On **macOS**, Option+1 delivers the text "¡", so Alt+digit shortcuts cannot match there (the Windows code path has a `text_without_modifiers` fix-up). Windows was not verified. A Mac build would need Cmd+digit instead.
  3. There is **no built-in modal dialog for this.** A `PopupWindow` was not used; I built an overlay with a swallowing `TouchArea`. Focus trapping (Tab and Shift+Tab stay inside, Esc closes, F-keys swallowed, focus returns to search) **only worked after the overlay was moved inside the capturing `FocusScope`**. `capture-key-pressed` sees only keys on the path from the root to the focused element. With that change, all dialog checks pass.
- **Accessibility:** the `accessibility` feature is on by default (AccessKit, `accesskit_macos` 0.27 / `accesskit_windows` 0.35) and elements expose `accessible-role` and related properties. **I could not verify a live AX tree on macOS:** my AX dump tool (`tools/ax_dump.swift`) was refused with kAXErrorAPIDisabled because this session is not an accessibility-trusted process. The docs index has no accessibility page and says nothing about VoiceOver or Narrator support. A manual check with VoiceOver or Narrator against `a4_till` is still owed.
- **Licence** (`slint-1.19.1/LICENSES/LicenseRef-Slint-Royalty-free-2.0.md`, shipped in the crate): the grant covers "distribute the Software as part of a Desktop, Mobile, or Web Application". The condition is to show the `AboutSlint` widget in an About screen, or the Slint badge on the public download page. **Caveat for the owner:** the same file says the licence "does not permit the use of the Software within Embedded Systems". A normal Windows PC running our till is a desktop app. A locked-down dedicated POS terminal or kiosk could be argued as embedded, so this needs a legal read before any kiosk SKU. The other options are GPLv3 or Slint's paid commercial licence.

Evidence: `a4_selftest.txt`, `a4_till.png`, `a4_dialog_open.png`, `a4_customer_display.png`. Rerun: `target/debug/a4_till --selftest`, or `a4_till` for the live two-window app.

## Recommendation
**Keep Slint, conditionally.** It shaped six of seven Indic scripts exactly like HarfBuzz in both renderers. The software renderer is fast enough for a 50k-row table, with sub-millisecond frames and filtering under 7 ms per keystroke. Windows has a real OpenGL-2 probe that falls back to software, and the till keyboard model works with `capture-key-pressed`.

Two things block a "yes" today:
1. **Bengali ra-phala is wrong** in Slint 1.19.1. This is upstream harfrust 0.12, fixed in 0.16. We should not ship to Bengali shops until a Slint release on a newer parley passes `a1_compare_bengali`.
2. **Unverified on Windows and with real screen output:** on-screen frame time, IME, Narrator, and Alt+digit on a real keyboard.

**What would change my mind:**
- Slint not moving to a fixed shaper within about one release.
- Windows tests showing the software fallback not triggering on a GPU-less VM, or frame times on-screen far above the headless numbers.
- Narrator seeing nothing.
- A legal reading that a dedicated till counts as an "Embedded System" under the royalty-free licence, while the commercial licence is unaffordable.

## Windows run + follow-ups (12 Dec 2026)

First Windows run: GitHub Actions run 49026691875, `windows-latest` (Windows Server 2025, no GPU). Every step ran.

**1. Indic text on Windows: same as Mac, pixel for pixel.** The Windows `a1_slint_sw.png` is byte-identical to the Mac one (same SHA-1, `e10844fb…`). Bundled fonts plus `system_fonts: false` plus the software renderer make output independent of the OS.

| Script | Windows vs Mac |
|---|---|
| Malayalam | same (correct) |
| Devanagari | same (correct) |
| Tamil | same (correct) |
| Telugu | same (correct) |
| Kannada | same (correct) |
| Gujarati | same (correct) |
| Mixed / ₹ | same (correct) |
| Bengali | same, so **the same ra-phala fault** (visible hasanta + full র) |

The workflow does not regenerate the Chrome reference on Windows, so the `a1_compare_*.png` files in the artifact are the Mac ones. The GPU renderer was not run on Windows (no GPU on the runner).

**2. Bengali ra-phala: fixed on Slint master, not in any release yet.**
- Bisect with the same font, harfrust alone: 0.12.0 and 0.13.3 are **wrong**; 0.14.0, 0.15.0, 0.16.0, 0.16.1 and 0.16.2 are **correct** (`শ্রী → [246, 281, 61]`). The fix landed in harfrust 0.14.0.
- Chain (crates.io, 12 Dec 2026): parley_engine 0.12 → harfrust ^0.12 (bad); parley_engine 0.13 → harfrust ^0.15 (good); parley_engine 0.14 → harfrust ^0.16.1 (good). **Slint 1.19.1 is still the newest release** and uses parley 0.12.
- A cargo `[patch]` on 1.19.1 cannot do it: harfrust 0.12 → 0.14 is a semver-breaking jump with a different API (`ShaperData`/`UnicodeBuffer` became `ShaperFont`/`Buffer`), and harfrust's `read-fonts` must match `skrifa`'s inside parley_engine. It would mean forking parley_engine 0.12. Not attempted.
- **Slint master** (commit `608f0cc`, 12 Dec 2026, version 1.20.0 unreleased) uses parley 0.14 → harfrust 0.16.2. Built a scratch copy of this spike against it. Three edits were needed: the git dependency, the feature name `unstable-fontique-012` → `unstable-fontique-013`, and `slint::fontique_012` → `slint::fontique_013` in `src/lib.rs`. No `.slint` changes.
- **Result:** all three faulty Bengali lines now match the Chrome/HarfBuzz reference width (+4.3 / +14.4 / +19.4 % → +0.0 %). The other 28 lines are pixel-identical to 1.19.1 (0 changed pixels). Evidence: `evidence/a1_bengali_slint_master.png` (reference / 1.19.1 / master for each Bengali line), `evidence/a1_slint_master_metrics.txt`; script `tools/a1_compare_master.py`. Checked on macOS only; the master build was not run on Windows.
- **What fixes it for us:** the first Slint release built on parley ≥ 0.13 (expected 1.20). Re-run `a1_compare` on that release before turning Bengali on.

**4. Alt+1..4 till shortcuts: keycode-based, plain path passes.** `a4_till --selftest` on Mac: **29 passed, 2 failed** (`evidence/a4_selftest.txt`). Both failures are kept on purpose as probes, and the reason is printed on the line.
- The plain path that ships: the `capture-key-pressed` handler is now **on by default**, so Alt+digit is caught before the search box types it. The 4 checks that failed before now pass.
- Real keyboards: `route_key()` in `a4_till.rs` decides on the **physical key** (`KeyCode::Digit1..4` and `Numpad1..4`) with Alt held. On a real window it runs in a winit filter (`on_winit_window_event`, cargo feature `unstable-winit-030`) before Slint sees the key, fires the action and swallows press and release. So Option+1 on a Mac (text "¡", or other symbols on other layouts) and Alt+1 on Windows both mean "pay cash". Ctrl+Alt+digit is not treated as a shortcut, because on Windows that is AltGr, which some Indian layouts use to type characters.
- New checks that pass: Option+1..4 as physical keys with the macOS texts ¡ ™ £ ¢, Numpad3 + Alt, Ctrl+Alt+2 not routed (types the character), and 3 without Alt types "3".
- Kept failing, with reasons: (a) `KeyBinding` alone with the capture handler off. In Slint 1.19.1 the focused LineEdit accepts "1" first. (b) "¡" pushed straight into Slint with no winit filter. Slint's `KeyEvent` carries only text, no key code.
- **Not verified:** headless tests drive `route_key()` and Slint, not winit's real key delivery. The winit filter compiles and is wired in, but a real Alt+1 / Option+1 press on a physical keyboard is still owed on both OSes. It is also unconfirmed whether macOS delivers Option+digit as an IME commit rather than a key event while a text field has focus.

**5. Memory on Windows.** `rss_kib()` now reads the working set with `GetProcessMemoryInfo` (`windows-sys` 0.61, Windows only). `mem_line()` prints `rss_kib`, `peak_working_set_kib` and `private_kib` on Windows, and `rss_kib=… (ps)` elsewhere. `a2_table --bench`, `a2_table --idle` and `a3_fallback` print it. The workflow gained an "A2 idle memory" step (software renderer, 5 s). Mac figures are unchanged (a2 bench 40,080 KiB; a3 software 94,720 KiB). Windows figures: see the rerun below.

Windows first-run numbers for the record (software renderer, no GPU, same 50k-row bench). First paint 74.9 ms. Scroll frame median 2.74 ms (worst 3.90). Keyboard frames median 3.03 ms. Sort ≤ 21.2 ms. Filter per keystroke worst 25.4 ms. Full 1366×768 repaint median 2.40 ms. These are about 4–5× the Mac numbers but well inside one 60 Hz frame for scrolling. `a3_fallback default` on the GPU-less runner picked **software** by itself.

**Windows rerun (run 49035090019, commit 6d63c6b): every step succeeded.** Memory from `GetProcessMemoryInfo`, KiB:

| Measurement | Working set | Peak working set | Private |
|---|---|---|---|
| a2 bench, headless, 50k rows | 39,384 | 43,188 | 28,916 |
| a2 idle, on-screen window, software renderer, 50k rows, after 5 s | 50,600 | 50,600 | 28,400 |
| a3 default (picked software by itself) | 23,264 | 23,772 | 6,308 |
| a3 forced software | 21,956 | 22,472 | 6,260 |

So an on-screen 50k-row window is about 50 MB on the runner, against 169 MB on a 2× Retina Mac. The runner renders at scale 1 with no GPU, so this is not a like-for-like comparison. A4 self-test on Windows: 29 passed, 2 failed (the same two probes). B3: 6/6 new FTS tests pass. B2: 3/3 drawer tests pass.
