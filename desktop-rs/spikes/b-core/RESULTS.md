# Proof phase, group B: printing, local data, sync, sign-in

Run on macOS arm64 with Homebrew cargo 1.100.1. All builds shared `CARGO_TARGET_DIR=desktop-rs/target`. There was **no contact with any real server**: every server here is a mock on 127.0.0.1 written for this spike. The network was used only to download crates and the OFL fonts in `fonts/` (Noto Sans, Noto Sans Malayalam/Devanagari/Tamil, Inter 4.1, with their licence files).

| # | Experiment | Verdict |
|---|---|---|
| B1 | A4 GST invoice PDF with Indian scripts (Typst as a library) | **PASS WITH LIMITS** (binary size) |
| B2 | Thermal receipt bytes, Indian scripts via raster | **PASS WITH LIMITS** (no printer attached; found and worked around a bug in `escpos`) |
| B3 | SQLite, exact money, FTS, SQLCipher | **PASS WITH LIMITS** (1-paisa float differences in the web code; the default FTS tokenizer breaks Indic search) |
| B4 | Outbox replay under chaos | **PASS** |
| B5 | Sign-in pass renewal, crash-safe | **PASS** (depends on the documented "parent token" rule; see below) |

Each crate has its own `Cargo.toml`; none of them is part of a workspace. To rerun, `cd` into the crate and use the commands listed under each experiment, always with `CARGO_TARGET_DIR=desktop-rs/target`.

---

## B1: A4 GST tax invoice (PDF + PNG)

**Verdict: PASS WITH LIMITS.** Typst works well as a library. The only real cost is binary size.

- **Code:** `b1-invoice/`
  - `src/world.rs`: a ~90-line in-memory `World`. Fonts are bundled with `include_bytes!`. Nothing is read from disk at runtime.
  - `src/invoice.typ`: the template.
  - `src/main.rs`: the data, totals in paise, Indian digit grouping, amount in words, and a UPI QR as SVG.
- **Invoice content:** seller and buyer blocks with GSTIN and state code, ship-to, 10 lines with an HSN column, CGST/SGST per line, an HSN summary, round-off, grand total, amount in words, the UPI QR, and bank details. Item and party names are in Malayalam, Hindi and Tamil plus English, with ₹ and Indian grouping (`12,34,56,78,901.23` is checked against `Intl en-IN`).
- **Hard clusters covered:**
  - Malayalam: ന്റ ക്ഷ ള്ള and the chillus ൺ ൻ ർ ൽ ൾ
  - Devanagari: क्ष त्र र्क कि श्री
  - Tamil: கொ கை ஸ்ரீ
- **Shaping check (strict).** I dumped Typst's glyph ids for 31 test strings (each cluster on its own plus the real names) and shaped the same strings with **macOS CoreText** using the same Noto font files (`coretext_shape.swift`).
  - Result: **ml 16/16, hi 10/10, ta 5/5 identical glyph sequences, 0 differences.** This includes reordering (கொ, कि) and the reph (र्क).
  - Evidence: `b1_shaping_compare.txt`, `b1_typst_glyphs.json`, `b1_coretext_glyphs.json`.
- **Text extraction.** `pdftotext` (poppler 26.04) recovers **15/15 expected strings as exact NFC substrings**: every Indian-script name, the amount in words and the total. Evidence: `b1_extracted.txt`, `b1_expected_strings.txt`.
- **Numbers:**
  - Render time (release build): cold compile 11–37 ms, PDF export 2–7 ms, PNG at 150 dpi 17 ms. A warm second invoice (compile + PDF) takes **2.6–3.3 ms**.
  - Output: 1 page; PDF **128.7 KB** (fonts subset and embedded); PNG 305 KB.
  - **Binary size added:** stripped release is **39.4 MB**, against 0.34 MB for hello-world. With `opt-level="s"`, thin LTO and strip it is **35.7 MB**. About 3.5 MB of that is our bundled fonts; the rest is Typst's own data (hyphenation, ICU segmentation, syntax tables). Typst 0.15 has no cargo features to trim this.
- **Surprises:**
  - The Typst 0.15 API has changed from older examples: you need `RootedPath` / `VirtualRoot`, `PagedDocument` lives in `typst-layout`, and `Scalar` lives in `typst::utils`.
  - Typst shapes with rustybuzz 0.20.1, the same shaper B2 uses, so one shaping test covers both.
- **Evidence:** `b1_invoice.pdf`, `b1_invoice.png`, `b1_timing.txt`, `b1_upi_payload.txt`
- **Rerun:**
  - `cargo run --release -- ../evidence`
  - `cargo run --release -- --shape ../evidence/b1_typst_glyphs.json`
  - `swift coretext_shape.swift ../evidence/b1_typst_glyphs.json ../fonts ../evidence/b1_coretext_glyphs.json`
  - `python3 compare_shaping.py ../evidence/b1_typst_glyphs.json ../evidence/b1_coretext_glyphs.json ../evidence/b1_shaping_compare.txt`
  - `cargo test --release`
- **Versions:** typst / typst-pdf / typst-render / typst-layout 0.15.1, qrcode 0.15.0. **Time:** ~40 min.

## B2: thermal receipt bytes (80 mm and 58 mm)

**Verdict: PASS WITH LIMITS.** The byte streams are generated and verified by decoding. Nothing has been printed on paper.

- **Code:** `b2-receipt/`
  - `src/receipt.rs`: the receipt, built with the `escpos` crate.
  - `src/render.rs`: rustybuzz shaping plus tiny-skia rasterising to 1-bit at 203 dpi.
  - `src/decode.rs`: my own ESC/POS decoder. It writes a human-readable dump and a paper-preview PNG, and redraws the QR and EAN-13 from their data.
  - `src/transport.rs`: how bytes reach a printer. **Marked UNTESTED.**
- **Receipt content:** shop header, items, totals, GST summary per rate, UPI QR (native `GS ( k`), EAN-13 barcode, cash-drawer kick and full cut.
- **Three modes per paper width:**
  - Hybrid: text mode for English and numbers, raster for Indian-script lines.
  - Raster: the whole body is raster.
  - NaiveText: everything in text mode, to show what goes wrong.
- **Automated checks (all pass):** for every stream the decoder finds no unknown command, the cut, the drawer kick, the right UPI QR payload and the EAN-13 `8901000042132`, and the hybrid and raster streams send zero non-ASCII text bytes. Raster shaping matches CoreText for **31/31** strings.
- **Indian script on thermal printers:**
  - Text mode cannot print them. The naive stream sends **531 UTF-8 bytes** that a PC437 printer prints as garbage.
  - The raster route works. Lines are shaped correctly, shrunk to fit on 58 mm, and sent as `GS v 0` in bands of ≤240 rows.

| Paper | Mode | Bytes | Est. print time: USB/LAN | BT 20 KB/s | serial 115200 | serial 9600 |
|---|---|---|---|---|---|---|
| 80 mm | Hybrid | 28,317 | 1.1 s | 1.4 s | 2.5 s | 29.5 s |
| 80 mm | Raster | 97,735 | 1.2 s | 4.9 s | 8.5 s | 102 s |
| 80 mm | Text only | 2,165 | 1.1 s | 1.1 s | 1.1 s | 2.3 s |
| 58 mm | Hybrid | 18,220 | 1.1 s | 1.1 s | 1.6 s | 19 s |
| 58 mm | Raster | 63,967 | 1.1 s | 3.2 s | 5.6 s | 67 s |

Print times are estimates: the larger of paper length ÷ 200 mm/s and bytes ÷ link speed. They are not measured. The **hybrid mode is the recommendation**: about 13× the bytes of text mode, but only marginally slower on USB or LAN.

- **Bug found in `escpos` 0.20.2:** `cash_drawer()` emits `ESC p m` without the required `t1 t2` bytes. A printer would swallow the next two bytes, which here were the start of the cut command. The workaround is to send `1B 70 00 19 FA` through `custom()`. Report this upstream.
- **Other surprises:**
  - `writeln` ends lines with `ESC d 1`, not LF.
  - `FileDriver` needs the file to exist already.
  - The preview simulates Font A (12×24) and does not wrap at the printer, so it is an approximation of the paper, not a copy.
- **Getting bytes to a printer on Windows (UNTESTED; code sketched in `transport.rs`):**
  - **Spooler RAW** (recommended): winspool `OpenPrinterW` → `StartDocPrinterW(pDatatype="RAW")` → `WritePrinter` → `End*`, or the `printers` crate with RAW. This works with the vendor driver for USB, LAN and Bluetooth printers alike.
  - **TCP 9100** for LAN printers (written).
  - **Serial / USB-serial** through `escpos::driver::SerialPortDriver`. Needs 115200 baud and flow control.
  - **Direct USB:** the `usbprint` feature on Windows; libusb needs Zadig/WinUSB, which replaces the vendor driver and should be avoided.
- **Hardware needed to finish this test:**
  1. An 80 mm USB+LAN ESC/POS printer common in Indian shops (e.g. Epson TM-T82X, TVS RP3200 or RP3160 Gold).
  2. A 58 mm USB or Bluetooth printer (e.g. a TVS RP45 / Xprinter XP-58 class).
  3. A cash drawer with an RJ11 cable to the printer's DK port.
  4. A Windows 10/11 PC with the vendor driver installed.
  5. A USB-serial adapter, if serial is to be supported.
  6. Optionally, a phone UPI app to scan the printed QR, and a barcode scanner to read the EAN-13.
- **Evidence:** `b2_report.txt`, and for each of `{80mm,58mm}_{hybrid,raster,naivetext}`: `b2_*.bin`, `b2_*_dump.txt`, `b2_*_preview.png`
- **Rerun:** `cargo run --release -- ../evidence` (needs `b1_coretext_glyphs.json` from B1).
- **Versions:** escpos 0.20.2 (feature `graphics`), rustybuzz 0.20.1, tiny-skia 0.12.0, png 0.18.1, qrcode 0.15.0. **Time:** ~40 min.

## B3: local database and exact money

**Verdict: PASS WITH LIMITS.**

**How money is stored:** as **INTEGER paise** (i64), with quantities as integer milli-units and GST rates as integer basis points. A `CHECK(typeof(...)='integer')` refuses any REAL.

I chose this over `rust_decimal`-as-TEXT for four reasons:
- SQLite can `SUM`, compare and index integers exactly, whereas TEXT decimals are turned into REAL inside SQL.
- Paise are what is stored on the server and in the GST returns.
- It is the fastest option.
- It cannot silently lose precision.

Intermediate figures are exact rationals (`money::Q`, i128). They are rounded once, half away from zero (like Postgres `ROUND(numeric,2)`), at the same grain the web rounds at.

**Golden cases.** These come from the web app's **own functions**: `golden/make_golden.mjs` runs read-only copies of `src/lib/{gstEngine,taxLine,documentTotals,orderDiscount,purchaseLineTax,gstDocument,gstStates}.js` under node. There are **549 cases**:
- 49 chosen cases:
  - the 6 carts pinned in `documentTotals.test.js`
  - 12 edge carts: inclusive, 0.25%/3%/28%, decimal quantities, NONE mode, 1-crore bills, zero quantity
  - 10 order-discount splits from `orderDiscount.test.js` and extras
  - 3 bill-discount → GST carts
  - all 18 cases in `shared/fixtures/purchase_line_tax.json`
- 500 seeded random carts.

7,180 per-line GST figures were checked.

**Results with the exact engine:**
- 534/549 cases identical; **0 hard mismatches**.
- 22 figures in 15 carts differ by **exactly 1 paisa**. In every one, the true value is exactly x.xx5. JS doubles hold such a value slightly below the half, so `toFixed` rounds it down, while exact arithmetic (and Postgres) rounds it up.
- One of those cases is pinned in the web's own test: `discountAboveTotal`. 1.5 × 99.99 = 149.985, which the web shows as 149.98 and Rust as 149.99.
- Every mismatch is listed with its reason in `b3_golden_report.txt`.

**A second engine, `calculate_gst_webcompat`**, reproduces the browser exactly: f64 arithmetic in the same order, then JS `toFixed` and `Math.round` semantics applied to the exact binary value. It gives **518/518 cart totals and per-line floats bit-identical**.

**The decision for the owner:** should desktop print what the web prints (float), or what Postgres computes (exact)? I recommend exact, and adding the x.xx5 cases to the shared fixture so the web is fixed too.

**Search on 50,000 products** (25% each English, Malayalam, Hindi, Tamil names; WAL):
- Load: 0.54 s.
- FTS5 prefix search, top-20 by rank: **p50 0.35–0.36 ms, p95 0.38–1.4 ms** across all four scripts.
- Barcode exact lookup: **p50 1.6 µs**.
- Saving a 5-line bill (exact engine + bill + lines + outbox row in one transaction): **69 µs**.
- DB file: **11.9 MB**.
- For 100 queries, the FTS hit count equals a brute-force word-prefix scan.

**Finding: the default FTS5 tokenizer breaks Indic search.** `unicode61` treats vowel signs and virama (Unicode M\*) as separators, so the Malayalam prefix "മു" matched 3,444 rows instead of 1,183. This happens with `remove_diacritics` 2 and with 0. The fix is to use `tokenize="unicode61 remove_diacritics 0 categories 'L* N* Co M*'"`; with it, all four scripts pass. Evidence: `b3_fts_tokenizers.txt`.

**SQLCipher** (`--features sqlcipher`, which uses `bundled-sqlcipher-vendored-openssl`):
- It builds on this Mac in 36 s: SQLCipher 4.21.0 community on SQLite 3.54.1.
- Speed cost:
  - search p50 0.35 → 0.41 ms (+17%)
  - barcode lookup 1.6 → 5.8 µs
  - bill save 69 → 129 µs
  - load 0.54 → 0.69 s
- File size 12.6 MB, with no plaintext visible in the file.
- A wrong key or no key cannot read it (test `wrong_key_cannot_read`).
- On Windows the vendored OpenSSL build needs Perl and NASM on the build machine; this is untested.

**Other surprise:** `serde_json` without the `float_roundtrip` feature parsed 24.624000000000002 as 24.624. Any JSON money path needs that feature or must send strings.

- **Evidence:** `b3_golden_report.txt`, `b3_fts_tokenizers.txt`, `b3_sqlcipher_encrypted.txt`, `b3_sqlcipher_build_nokey.txt`
- **Rerun:**
  - `node golden/make_golden.mjs <repo> <tmp> golden/web_golden.json`
  - `cargo test --release` (add `--features sqlcipher` for the encryption tests)
  - `cargo run --release --bin b3-bench -- /tmp/x.db [key]`
  - `B3_TOKENIZER="..."` overrides the tokenizer.
- **Versions:** rusqlite 0.44.0, libsqlite3-sys 0.41.0 (SQLite 3.55.0 bundled), serde_json 1.0.157. **Time:** ~40 min.

## B4: outbox replay under a bad network

**Verdict: PASS.**

- **Code:** `b4-outbox/`. It reuses the B3 schema and `save_bill`, which writes the bill and its outbox row in one transaction. The client follows the phone's `sync_service.dart` and `sync_errors.dart`:
  - Strict FIFO by `outbox.seq`, one sender per device, and the client-made id is the idempotency key.
  - Failure classes:
    - NeverLeft: connect failed.
    - Transport: reset, EOF, timeout, 5xx/408/429. **The server may have committed.**
    - Auth: 401 / PGRST301.
    - Refused: any other 4xx. The bill is parked, shown to the owner, and the queue moves on.
  - Before each request leaves, the row is marked **`unconfirmed` in SQLite**. A crash or an ambiguous failure therefore leaves "Sent – waiting for confirmation". No label in the app says "Not saved".
- **The mock** (`src/mock.rs`) is idempotent on the id and answers a resend with `{duplicate:true}`. At the socket level it injects:
  - a drop before reading the request
  - a 503 before writing
  - a 401
  - a **write followed by a dropped connection**
  - a **write followed by a 502**
  - a delay of 50–400 ms against a 150 ms client timeout, so the write often lands after the client has given up
  - a 400 refusal for "poison" bills (1%)
- **Kills:** 5% of sender steps die at a random point: after picking a row, after marking it unconfirmed, after sending but before reading the reply, or after the reply but before the local update. The kill drops the connection and reopens the DB file, as the brief specified. Bills keep being created while the sender is failing.
- **Main run, seed 20261212**, 2 devices × 1,200 = **2,400 bills**, 35% of requests faulted:
  - 2,373 written on the server exactly once; the 27 poison bills were refused and parked.
  - 692 duplicate deliveries were absorbed.
  - In 383 ambiguous failures the server *had* written; every one was classed Transport and later confirmed.
  - 197 kills.
  - FIFO held per device; nothing lost, nothing stuck, no ambiguous failure reported as "not saved".
- **Second run, seed 99:** 3 devices, 2,100 bills, 50% faults: **PASS**.
- **`cargo test`:** 5 more seeds, all pass.
- **Negative controls prove the test can fail.** `B4_BUG=no_fifo` produces "server saw bills out of FIFO order". `B4_BUG=transport_is_failure`, which mimics the old desktop treating ambiguous failures as failed, produces saved bills shown as refused and bills never delivered (`b4_negative_controls.txt`).
- **Limits:** kills are in-process (connection dropped, then reopened), not an OS `SIGKILL` or power cut. SQLite's own atomicity under power loss is assumed, not tested. The mock is not PostgREST.
- **Evidence:** `b4_chaos_run.txt`, `b4_negative_controls.txt`
- **Rerun:** `cargo run --release --bin chaos -- <seed> <devices> <bills_per_device> <fault_rate>` and `cargo test --release`. **Time:** ~30 min.

## B5: sign-in pass renewal

**Verdict: PASS**, against the documented rule.

**The rule the mock implements** (`b5-auth/src/mock.rs`). Source: Supabase docs, *User sessions → Refresh tokens*, https://supabase.com/docs/guides/auth/sessions, read 12 Dec 2026.
- A refresh token works once and returns a new pair.
- Reuse within the reuse interval (default 10 s) is allowed. The docs do not say what is returned in that case; I assumed the session's active token.
- **If the parent of the currently active token is reused, the active token is returned.** The docs give this as the case for clients that lost a response.
- Any other reuse terminates the session and revokes all of its refresh tokens.
- In the test, time is scaled: a 120 ms interval stands for 10 s, and access tokens live 40 ms.

**The client** (`src/lib.rs`):
- One renewal path behind a mutex. After taking the lock it re-reads the **store**, not memory.
- The new pair is persisted atomically (temp file + fsync + rename + directory fsync, or the Keychain) **before** it is returned or used.
- If a reply is lost, the old token is kept.

**Test** (`harness.rs`): 150 restarts per run. In 85% of them the client is killed at one of four points around a refresh: before send, after send but before reply, after reply but before save, or after save. Six threads race to refresh during each run, and the restart happens either immediately or after the reuse interval has passed.

**Results:**
- Documented rule, seeds 1 and 2, file store: **never revoked, never lost**. 3,198 and 3,171 API calls; 0 transport errors. The parent rule rescued 28 and 39 lost replies.
- **Keychain store:** the `keyring` probe worked non-interactively (set/get/delete in 21 ms). A 40-restart run with the Keychain as the store also **PASSED** (1,092 API calls).
- Race test with no kills, under the *strict* rule: 161 rotations and **zero reuse**. The single renewal path never sends a token twice (`b5_race_test.txt`).
- **Control, a server without the parent exception:** a crash **after send, before the reply** followed by a restart later than 10 s **revokes the session**. In this run, a token used 232 ms before was reused while a newer one was active.
  - That kill point cannot be made safe on the client alone. The client cannot know the server rotated, and writing anything before sending does not help, because the new token is not known until the reply arrives.
  - It is safe only because of the server's documented parent-token rule. If that rule were ever turned off, the recovery would be to ask the user to sign in again.
  - The other three kill points are safe under either rule.

**Not covered:**
- Two app instances or processes sharing one store (they would need a file lock or a single instance).
- Real GoTrue behaviour, and clock skew.

**Windows Credential Manager (docs only, untested):**
- `keyring` stores a generic credential.
- The blob limit is 2,560 bytes (`CRED_MAX_CREDENTIAL_BLOB_SIZE`). A Supabase access JWT plus refresh token fits, but with little room to spare, so store only the refresh token and expiry there and keep the access token in memory.
- There is no per-app access list: any process running as the same Windows user can read it. (macOS Keychain items are tied to the app's code signature, so an unsigned rebuild may prompt.)
- Choose local persistence, not enterprise persistence, to avoid roaming the token.

- **Evidence:** `b5_auth_run.txt`, `b5_race_test.txt`
- **Rerun:** `cargo run --release --bin b5-auth -- 150` and `cargo test --release`
- **Versions:** keyring 4.2.0 (apple-native-keyring-store 1.0.3), rand 0.9.5. **Time:** ~30 min.

---

## What remains untestable here

- **Real printing:**
  - Text-mode vs raster speed on real firmware, and how firmware handles the band size.
  - Print darkness and legibility of 24-dot Malayalam glyphs on thermal paper.
  - Cutter and drawer timing; whether the QR scans from paper.
  - The Windows spooler RAW path, Bluetooth and serial. All need the hardware listed in B2.
- **Real server:**
  - PostgREST and gateway error shapes, and `process_sale`'s real duplicate answer.
  - GoTrue's exact answer to reuse within the interval, and its parent-token behaviour.
  - Real latency.
- **Real crashes:** an OS kill or power loss during a SQLite commit or a Keychain write.
- **Windows builds:** SQLCipher with vendored OpenSSL, `keyring` on Credential Manager, font rendering differences.

## Recommendation per tool

| Tool | Decision |
|---|---|
| **Typst (library)** | **Keep.** Correct shaping, extractable text, ms-level renders. Accept about 36 MB on the binary, or run it as a lazily loaded helper if size matters. |
| **escpos 0.20.2** | **Keep for the plain commands** (text, QR, barcode, cut). **Replace** its cash-drawer call (bug) and image path: do our own `GS v 0` from our own 1-bit renderer. Low risk; a small in-house encoder could replace the crate entirely. |
| **rustybuzz + tiny-skia** | **Keep.** Gives correct Indic shaping for raster receipts (the same shaper Typst uses). |
| **rusqlite (bundled) + FTS5** | **Keep**, using the `categories 'L* N* Co M*'` tokenizer. |
| **SQLCipher** | **Keep as an option.** The cost is modest. Decide where the key lives (OS keystore) before turning it on. |
| **Integer paise + exact engine** | **Keep.** Owner decision needed on the 1-paisa x.xx5 cases: exact (matches Postgres) or web-compat (matches the browser). Both are implemented. |
| **Outbox design** (unconfirmed-before-send, idempotent ids, one sender) | **Keep**; it proved itself. |
| **keyring 4.2** | **Keep.** It worked non-interactively on macOS. Store only the refresh token on Windows because of the blob limit. |
| **serde_json** | **Keep, with `float_roundtrip`** enabled anywhere money passes through JSON. |

---

## Windows run + follow-ups (12 Dec 2026)

First Windows run: GitHub Actions run 49026691875 (`windows-latest`, Windows Server 2025). B1–B5 ran.

### B3: Indic product search (FTS5)
- The tokenizer fix is now in the schema itself: `tokenize = "unicode61 remove_diacritics 0 categories 'L* N* Co M*'"`. It is no longer a runtime string replace of the old default. `B3_TOKENIZER` still overrides it.
- **Mid-word search added:** a second FTS5 index, `products_tri`, uses the `trigram` tokenizer over the same rows and is kept in step by the same triggers. `db::search()` works in three steps:
  1. Word-prefix search: every typed word must start a word in the name.
  2. If that finds nothing, "anywhere in the name" through the trigram index.
  3. For 1–2 code points, which are too short for trigrams, a `LIKE` scan.
  The query is always quoted, so cashier input such as `"`, `*`, `(`, `NEAR(` or `%` cannot break it.
- **New tests, `tests/fts_indic.rs`: 6 tests, all pass.** They use 16 products: Malayalam, Hindi, Tamil and English names.
  - Prefix tests:
    - Malayalam മു / മ / മഞ്ഞ / വെളി / കുത്ത
    - Hindi दा / मूं / मूंग दा / पाउ / मि
    - Tamil மி / தூ / எண்ண / பொன்
    - English basm
  - Mid-word tests:
    - Malayalam പ്പൊടി / പൊടി
    - Hindi मती / र्च
    - Tamil ன்னி / மல்லி / ண்ணெ
  - The 2-code-point `LIKE` fallback: ൾപ, ल्, ளக.
  - Hostile input.
  - A brute-force cross-check of every word prefix of every product word.
  - A negative control: the old tokenizer over-matches മു and மி.
- Forcing the old tokenizer (`B3_TOKENIZER="unicode61 remove_diacritics 2"`) makes 4 of the 6 tests fail, so they can catch the fault.
- **Cost of the trigram index** (50k products, Mac): load 0.54 s → 1.40 s, DB file 11.9 MB → 16.8 MB. Prefix search p50 is unchanged at 0.35–0.36 ms.
- Not handled: the same Malayalam chillu typed as the atomic form vs the old ZWJ form is two different strings. Names and queries would need NFC plus chillu normalisation before indexing if shops mix keyboards.

### B2: escpos drawer kick
- escpos **0.20.2 is still the newest** on crates.io, and upstream `main` (commit `46a82c3`, 25 Nov 2026) still has `ESC_CASH_DRAWER_2 = [ESC, b'p', 0]`. There is no fix to take.
- Our bytes are now a named constant, `receipt::DRAWER_KICK_PIN2 = 1B 70 00 19 FA`: pin 2, 50 ms on, 500 ms off. The comment cites Epson's ESC/POS reference for `ESC p` (https://download4.epson.biz/sec_pubs/pos/reference_en/escpos/esc_lp.html). That page refuses automated fetches (HTTP 403), so the spec was not re-read in this session.
- 3 unit tests (`cargo test` in `b2-receipt`, all pass):
  - The exact 5 bytes are pinned.
  - In a real stream, our kick is followed directly by the cut (`1D 56`).
  - The crate's `cash_drawer()` still emits `1B 70 00` with the cut swallowed as t1 t2. This test fails if a future escpos fixes it, which is the signal to drop the workaround.
- Receipt `.bin` outputs are byte-identical to before. The workflow now runs `cargo test` for b2.

### B3: the 15 one-paisa carts (owner decision, no rule picked)
"Exact" is what Postgres `ROUND(numeric, 2)` and the desktop exact engine give. "Web" is what the browser shows today, because the double sits just below the half. In every row the true value ends in exactly 5 at the third decimal place. **No grand total differs.** Where `roundOff` differs, the rupee-rounded total is the same.

| # | Cart | Figure(s) | True value (₹) | Exact / Postgres (₹) | Web today (₹) |
|---|---|---|---|---|---|
| 1 | doc:discountAboveTotal (pinned in the web's own test) | subtotal, taxable, line0.taxable | 149.985 | 149.99 | 149.98 |
| 2 | random:50 | cgst, sgst | 9.225 | 9.23 | 9.22 |
| 3 | random:78 | line3.taxable | 99.375 | 99.38 | 99.37 |
| 4 | random:128 | line3.taxable | 8,189.625 | 8,189.63 | 8,189.62 |
|   |  | line3.igst | 982.755 | 982.76 | 982.75 |
| 5 | random:248 | discount | 2,020.395 | 2,020.40 | 2,020.39 |
| 6 | random:278 | discount | 2,499.975 | 2,499.98 | 2,499.97 |
| 7 | random:298 | line3.taxable | 5,289.125 | 5,289.13 | 5,289.12 |
| 8 | random:312 | line2.cgst, line2.sgst | 525.675 | 525.68 | 525.67 |
| 9 | random:336 | line1.taxable | 318.585 | 318.59 | 318.58 |
| 10 | random:361 | line0.taxable | 20,147.925 | 20,147.93 | 20,147.92 |
| 11 | random:368 | roundOff | 0.115 | 0.12 | 0.11 |
| 12 | random:394 | discount | 582.165 | 582.17 | 582.16 |
|   |  | roundOff | −0.315 | −0.32 | −0.31 |
| 13 | random:408 | roundOff | 0.015 | 0.02 | 0.01 |
| 14 | random:448 | line0.cgst, line0.sgst | 1,188.375 | 1,188.38 | 1,188.37 |
| 15 | random:478 | taxable | 9,962.935 | 9,962.94 | 9,962.93 |

22 figures in 15 carts; the source is `evidence/b3_golden_report.txt`. Both engines are implemented (`calculate_gst` exact, `calculate_gst_webcompat` browser-identical). The owner picks which one the desktop prints.
