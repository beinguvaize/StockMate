// Dumps the macOS accessibility tree of a running process: swift tools/ax_dump.swift <pid>
import ApplicationServices
import Foundation
let pid = pid_t(CommandLine.arguments[1])!
print("AXIsProcessTrusted (this tool) =", AXIsProcessTrusted())
let app = AXUIElementCreateApplication(pid)
func attr(_ e: AXUIElement, _ a: String) -> AnyObject? { var v: AnyObject?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil }
var count = 0
func dump(_ e: AXUIElement, _ d: Int) {
    guard d < 14, count < 200 else { return }
    count += 1
    let role = attr(e, kAXRoleAttribute) as? String ?? "?"
    let title = (attr(e, kAXTitleAttribute) as? String) ?? (attr(e, kAXDescriptionAttribute) as? String) ?? ""
    let val = attr(e, kAXValueAttribute).map { "\($0)" } ?? ""
    print(String(repeating: "  ", count: d) + "\(role) title='\(title)' value='\(val.prefix(40))'")
    for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { dump(c, d + 1) }
}
var err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, UnsafeMutablePointer<AnyObject?>.allocate(capacity: 1))
print("windows attribute error code:", err.rawValue)
dump(app, 0)
