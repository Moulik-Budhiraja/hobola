// Logs every window owned by the test app or Sparkle's helpers, and every
// change of frontmost app, twice a second.
import AppKit
import CoreGraphics
let watched = ["Hobola Update Test", "Updater", "Autoupdate", "Installer"]
var seen = Set<String>()
var front = ""
func stamp() -> String { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f.string(from: Date()) }
while true {
    let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list {
        let owner = w[kCGWindowOwnerName as String] as? String ?? ""
        guard watched.contains(where: { owner.contains($0) }) else { continue }
        let id = w[kCGWindowNumber as String] as? Int ?? 0
        let pid = w[kCGWindowOwnerPID as String] as? Int ?? 0
        let key = "\(pid)-\(id)"
        if seen.insert(key).inserted {
            let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
            print("\(stamp()) window owner=\(owner) pid=\(pid) id=\(id) layer=\(w[kCGWindowLayer as String] ?? "") onscreen=\(w[kCGWindowIsOnscreen as String] as? Bool ?? false) bounds=\(b["X"] ?? ""),\(b["Y"] ?? "") \(b["Width"] ?? "")x\(b["Height"] ?? "")")
        }
    }
    let now = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
    if now != front { print("\(stamp()) frontmost=\(now)"); front = now }
    fflush(stdout)
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
}
