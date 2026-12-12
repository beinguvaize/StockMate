// Reference shaper: macOS CoreText, same Noto font files, prints glyph ids per word.
// usage: swift coretext_shape.swift <typst_glyphs.json> <fonts_dir> <out.json>
import Foundation
import CoreText

let args = CommandLine.arguments
let input = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args[1]))) as! [[String: Any]]
let fontsDir = args[2]
let fontFile = ["ml": "NotoSansMalayalam-Regular.ttf", "hi": "NotoSansDevanagari-Regular.ttf", "ta": "NotoSansTamil-Regular.ttf"]

func font(_ lang: String) -> CTFont {
    let data = try! Data(contentsOf: URL(fileURLWithPath: fontsDir + "/" + fontFile[lang]!)) as CFData
    let desc = (CTFontManagerCreateFontDescriptorsFromData(data) as! [CTFontDescriptor])[0]
    return CTFontCreateWithFontDescriptor(desc, 12, nil)
}

var out: [[String: Any]] = []
for e in input {
    let lang = e["lang"] as! String
    let text = e["text"] as! String
    let f = font(lang)
    var gids: [Int] = []
    var fonts = Set<String>()
    for word in text.split(separator: " ") {
        let attr = NSAttributedString(string: String(word), attributes: [kCTFontAttributeName as NSAttributedString.Key: f])
        let line = CTLineCreateWithAttributedString(attr)
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let n = CTRunGetGlyphCount(run)
            var g = [CGGlyph](repeating: 0, count: n)
            CTRunGetGlyphs(run, CFRange(location: 0, length: n), &g)
            let attrs = CTRunGetAttributes(run) as! [String: Any]
            let rf = attrs[kCTFontAttributeName as String] as! CTFont
            fonts.insert(CTFontCopyPostScriptName(rf) as String)
            gids += g.map { Int($0) }
        }
    }
    out.append(["lang": lang, "text": text, "gids": gids, "fonts": Array(fonts)])
}
let d = try! JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
try! d.write(to: URL(fileURLWithPath: args[3]))
print("wrote \(out.count)")
