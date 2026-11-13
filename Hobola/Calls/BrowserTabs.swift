import AppKit
import ApplicationServices

/// Reads a browser's tabs through the Accessibility API: each tab's title,
/// whether the browser marks it as using the microphone, and the address of
/// the tab in front. Only the browser's own interface is read, never the
/// pages, so Chrome doesn't switch on accessibility for web content.
///
/// Needs the Accessibility permission. Without it there are no tabs, and
/// browsers never count as being on a call.
enum BrowserTabs {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows macOS's prompt to grant Accessibility, if it isn't granted yet.
    static func requestAccess() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func openSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    /// Set `HOBOLA_DEBUG_TABS=1` to log what is read.
    private static let debug = ProcessInfo.processInfo.environment["HOBOLA_DEBUG_TABS"] != nil

    /// Every tab in every window of the app with this process ID.
    ///
    /// Each attribute is a round trip to the browser, which waits up to half
    /// a second when it's busy, and a window has many. Never call this on
    /// the main thread.
    static func tabs(pid: pid_t) -> [MeetingPages.Tab] {
        assert(!Thread.isMainThread, "Browser tabs are read off the main thread")
        guard isTrusted else { return [] }
        let started = Date()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var tabs: [MeetingPages.Tab] = []
        for window in elements(app, kAXWindowsAttribute) {
            tabs += windowTabs(window)
        }
        if debug {
            print("Tabs of \(pid) in \(Int(Date().timeIntervalSince(started) * 1000)) ms: \(tabs.map { "\($0.isUsingMicrophone ? "🎙 " : "")\($0.title) <\($0.url ?? "")>" })")
        }
        return tabs
    }

    /// A window's tabs. The address bar's text goes with the selected tab;
    /// a window without a tab strip, like Safari with one tab, is one tab
    /// titled after the window.
    private static func windowTabs(_ window: AXUIElement) -> [MeetingPages.Tab] {
        var tabs: [MeetingPages.Tab] = []
        var selected: Int?
        var address: String?
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var visited = 0
        while !queue.isEmpty, visited < 3000 {
            let (element, depth) = queue.removeFirst()
            visited += 1
            let role = string(element, kAXRoleAttribute) ?? ""
            // The page itself is left alone.
            if role == "AXWebArea" { continue }
            if role == kAXTabGroupRole as String {
                for child in elements(element, kAXChildrenAttribute) + elements(element, kAXTabsAttribute) {
                    let childRole = string(child, kAXRoleAttribute) ?? ""
                    guard childRole == kAXRadioButtonRole as String || childRole == "AXTab" else { continue }
                    let title = string(child, kAXTitleAttribute) ?? ""
                    let description = [kAXDescriptionAttribute, kAXHelpAttribute, "AXRoleDescription"]
                        .compactMap { string(child, $0 as String) }
                        .joined(separator: " ")
                    if debug { print("  tab: \(title) | \(description)") }
                    guard !title.isEmpty else { continue }
                    if (number(child, kAXValueAttribute) ?? 0) != 0 { selected = tabs.count }
                    tabs.append(MeetingPages.Tab(title: title, url: nil, isUsingMicrophone: usesMicrophone(title + " " + description)))
                }
                continue
            }
            if role == kAXTextFieldRole as String, address == nil, isAddressField(element) {
                address = string(element, kAXValueAttribute)
            }
            if depth < 14 {
                queue += elements(element, kAXChildrenAttribute).map { ($0, depth + 1) }
            }
        }
        if tabs.isEmpty {
            tabs = [MeetingPages.Tab(title: string(window, kAXTitleAttribute) ?? "", url: nil)]
            selected = 0
        }
        if let selected {
            tabs[selected].isSelected = true
            if let address, !address.isEmpty { tabs[selected].url = address }
        }
        return tabs
    }

    /// Chromium names the tab "… - Microphone recording" while it records.
    private static func usesMicrophone(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("microphone recording") || lowered.contains("using your microphone")
            || lowered.contains("microphone in use")
    }

    private static func isAddressField(_ element: AXUIElement) -> Bool {
        let text = [kAXDescriptionAttribute, kAXTitleAttribute, kAXIdentifierAttribute, kAXPlaceholderValueAttribute]
            .compactMap { string(element, $0 as String) }
            .joined(separator: " ")
            .lowercased()
        return text.contains("address") || text.contains("search or enter") || text.contains("url")
            || text.contains("smart search")
    }

    private static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
            let array = value as? [AXUIElement]
        else { return [] }
        return array
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func number(_ element: AXUIElement, _ attribute: String) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return (value as? NSNumber)?.intValue
    }
}
