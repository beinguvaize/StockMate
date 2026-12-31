// Stage 0 proof: A4 tax invoice, English + Malayalam (+ one Hindi line).
// Sample shop and figures only.
#set page(paper: "a4", margin: (x: 16mm, y: 14mm))
#set text(font: ("Inter", "Noto Sans Malayalam", "Noto Sans Devanagari"), size: 10pt, lang: "en")

#let ml(body) = text(font: "Noto Sans Malayalam", lang: "ml", body)

#grid(columns: (1fr, auto), gutter: 8pt,
  [
    #text(size: 18pt, weight: "bold")[Sample Store] \
    #ml[സാമ്പിൾ സ്റ്റോർ] \
    12 Market Road, Thrissur, Kerala 680001 \
    GSTIN 32ABCDE1234F1Z5 · State: Kerala (32)
  ],
  align(right)[
    #text(size: 14pt, weight: "bold")[TAX INVOICE] \
    #ml[നികുതി ഇൻവോയ്സ്] \
    No. C1/26-27/194 \
    Date 17-12-2026
  ],
)

#line(length: 100%, stroke: 0.6pt)

*Bill to:* #ml[ശ്രീലക്ഷ്മി സ്റ്റോഴ്സ്] (Sreelakshmi Stores), Kunnamkulam · GSTIN 32XYZAB9876C1Z2

#v(4pt)
#table(
  columns: (auto, 1fr, auto, auto, auto, auto, auto),
  align: (center, left, right, right, right, right, right),
  stroke: 0.4pt + luma(160),
  inset: 5pt,
  table.header([*\#*], [*Item / #ml[ഇനം]*], [*HSN*], [*Qty*], [*Rate*], [*GST*], [*Amount*]),
  [1], [Rice · #ml[അരി]], [1006], [5 kg], [52.00], [0%], [260.00],
  [2], [Sugar · #ml[പഞ്ചസാര]], [1701], [2 kg], [44.00], [5%], [88.00],
  [3], [Coconut oil · #ml[വെളിച്ചെണ്ണ]], [1513], [1 L], [210.00], [5%], [210.00],
  [4], [Salt · #ml[ഉപ്പ്]], [2501], [1 pkt], [22.00], [0%], [22.00],
  [5], [Jaggery · #ml[ശർക്കര]], [1701], [1 kg], [70.00], [5%], [70.00],
  [6], [Turmeric powder · #ml[മഞ്ഞൾപ്പൊടി]], [0910], [2], [35.00], [5%], [70.00],
  [7], [Coffee powder · #ml[കാപ്പിപ്പൊടി]], [0901], [1], [150.00], [5%], [150.00],
  [8], [Glass tumbler · #ml[ഗ്ലാസ് ടംബ്ലർ]], [7013], [6], [25.00], [18%], [150.00],
)

#align(right, table(
  columns: (auto, 6em),
  align: (left, right),
  stroke: none,
  inset: 3pt,
  [Taxable value], [1,020.00],
  [CGST 2.5% on 588.00], [14.70],
  [SGST 2.5% on 588.00], [14.70],
  [CGST 9% on 150.00], [13.50],
  [SGST 9% on 150.00], [13.50],
  [Round off], [−0.40],
  table.hline(stroke: 0.6pt),
  [*Total / #ml[ആകെ]*], [*₹ 1,076.00*],
))

Amount in words: Rupees One Thousand Seventy-Six only.

#v(6pt)
#ml[നന്ദി, വീണ്ടും വരിക.] · #text(font: "Noto Sans Devanagari", lang: "hi")[धन्यवाद, फिर पधारें।] · Thank you, visit again.

#v(10pt)
#line(length: 100%, stroke: 0.3pt + luma(170))
#text(size: 9pt)[*Shaping check* (each must show as one joined cluster, not separate letters with a visible virama):]
#v(2pt)
#table(
  columns: (auto, auto, 1fr),
  stroke: 0.3pt + luma(190),
  inset: 4pt,
  [*Cluster*], [*Example*], [*What to look for*],
  ml[ക്ഷ], ml[ലക്ഷ്മി], [kṣa ligature],
  ml[സ്ത്ര], ml[സ്ത്രീ], [three-consonant stack with r-sign],
  ml[ന്റ], ml[എന്റെ], [nṯa (modern ന്റ)],
  ml[ഞ്ച], ml[പഞ്ചസാര], [ñca conjunct],
  ml[ച്ചെ / ണ്ണ], ml[വെളിച്ചെണ്ണ], [doubled consonants + vowel sign e on the left],
  ml[ർ ൾ ൻ ൽ ൺ], ml[ശർക്കര · മഞ്ഞൾ · അവൻ · കാൽ · കൺ], [chillu letters],
  ml[പ്ര / ക്ര], ml[പ്രിയ · ക്രമം], [r-sign before the consonant],
  ml[ഗ്ല], ml[ഗ്ലാസ്], [la-conjunct],
  ml[്], ml[ഉപ്പ്], [word-final chandrakkala (visible, correct)],
)
