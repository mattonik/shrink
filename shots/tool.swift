import AppKit
let args = CommandLine.arguments
if args[1] == "window" {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as! [[String: Any]]
    for w in list {
        FileHandle.standardError.write("\(w[kCGWindowOwnerName as String] ?? "") | \(w[kCGWindowName as String] ?? "") | \(w[kCGWindowBounds as String] ?? "")\n".data(using: .utf8)!)
    }
    if let w = list.first(where: { ($0[kCGWindowOwnerName as String] as? String) == "Shrink" && ($0[kCGWindowLayer as String] as? Int) == 0 }) { print(w[kCGWindowNumber as String]!) }
} else {
    let id = CGMainDisplayID()
    let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
    let modes = CGDisplayCopyAllDisplayModes(id, opts) as! [CGDisplayMode]
    for m in modes { print(m.width, m.height, m.pixelWidth, m.pixelHeight) }
    if let m = modes.filter({ $0.pixelWidth == 2 * $0.width && $0.height >= 700 }).min(by: { $0.width < $1.width }) {
        var c: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&c)
        CGConfigureDisplayWithDisplayMode(c, id, m, nil)
        print("set", m.width, m.height, CGCompleteDisplayConfiguration(c, .forSession).rawValue)
    } else { print("NO HIDPI MODE") }
}
