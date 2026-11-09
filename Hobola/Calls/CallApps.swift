import Foundation

/// An app that is on a call whenever it uses the microphone. Browsers count
/// too, because a browser only takes the microphone for Meet, Teams, Zoom on
/// the web and the like.
struct CallApp: Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// A call app such as Zoom.
        case app
        /// A browser, which could be on any web call.
        case browser
        /// macOS itself: FaceTime and phone calls run in system daemons.
        case system
    }

    /// Stable key, such as `zoom`.
    let id: String
    let name: String
    let kind: Kind
    /// The app's bundle ID and those of processes that carry its audio. A
    /// process matches one exactly, or as a prefix followed by a dot, so
    /// `com.google.Chrome.helper` belongs to `com.google.Chrome`.
    let bundleIDs: [String]

    /// What the call is called in notes: `Zoom`, or `Google Meet` for a browser
    /// on a page that looks like a Meet.
    func label(windowTitles: [String] = []) -> String {
        guard kind == .browser, let service = Self.webService(in: windowTitles) else { return name }
        return service
    }

    func matches(_ bundleID: String) -> Bool {
        bundleIDs.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
    }

    /// The call app a process belongs to. `appBundleID` is the app responsible
    /// for the process, such as Safari for its shared WebKit audio process,
    /// and wins over the process's own bundle ID.
    static func matching(bundleID: String, appBundleID: String? = nil, extra: [String] = extraBundleIDs()) -> CallApp? {
        let catalog = all(extra: extra)
        for candidate in [appBundleID, bundleID].compactMap({ $0 }) where !candidate.isEmpty {
            if let app = catalog.first(where: { $0.matches(candidate) }) { return app }
        }
        return nil
    }

    static func all(extra: [String] = extraBundleIDs()) -> [CallApp] {
        catalog + extra.map { CallApp(id: "custom:\($0)", name: $0, kind: .app, bundleIDs: [$0]) }
    }

    /// Bundle IDs added in defaults as more call apps:
    /// `defaults write dev.moulik.hobola extraCallAppBundleIDs -array com.example.app`.
    static let extraBundleIDsKey = "extraCallAppBundleIDs"

    static func extraBundleIDs() -> [String] {
        UserDefaults.standard.stringArray(forKey: extraBundleIDsKey) ?? []
    }

    static let catalog: [CallApp] = [
        // FaceTime's audio runs in avconferenced, not in FaceTime.app.
        CallApp(id: "facetime", name: "FaceTime", kind: .system, bundleIDs: ["com.apple.FaceTime", "com.apple.avconferenced"]),
        // Phone calls relayed from an iPhone, and the Phone app on macOS 26.
        CallApp(
            id: "phone", name: "Phone", kind: .system,
            bundleIDs: ["com.apple.TelephonyUtilities", "com.apple.mobilephone", "com.apple.CallHistoryPluginHelper"]),
        CallApp(id: "zoom", name: "Zoom", kind: .app, bundleIDs: ["us.zoom.xos", "us.zoom.CptHost", "us.zoom.ZoomClips"]),
        CallApp(id: "teams", name: "Microsoft Teams", kind: .app, bundleIDs: ["com.microsoft.teams2", "com.microsoft.teams"]),
        CallApp(id: "slack", name: "Slack", kind: .app, bundleIDs: ["com.tinyspeck.slackmacgap"]),
        CallApp(id: "discord", name: "Discord", kind: .app, bundleIDs: ["com.hnc.Discord", "com.hnc.DiscordPTB", "com.hnc.DiscordCanary"]),
        CallApp(id: "whatsapp", name: "WhatsApp", kind: .app, bundleIDs: ["net.whatsapp.WhatsApp", "desktop.WhatsApp"]),
        CallApp(id: "webex", name: "Webex", kind: .app, bundleIDs: ["Cisco-Systems.Spark", "com.cisco.webexmeetingsapp", "com.webex.meetingmanager"]),
        CallApp(id: "skype", name: "Skype", kind: .app, bundleIDs: ["com.skype.skype", "com.microsoft.SkypeForBusiness"]),
        CallApp(id: "signal", name: "Signal", kind: .app, bundleIDs: ["org.whispersystems.signal-desktop"]),
        CallApp(id: "telegram", name: "Telegram", kind: .app, bundleIDs: ["ru.keepcoder.Telegram", "org.telegram.desktop"]),
        CallApp(id: "messenger", name: "Messenger", kind: .app, bundleIDs: ["com.facebook.archon"]),
        CallApp(id: "gotomeeting", name: "GoTo Meeting", kind: .app, bundleIDs: ["com.logmein.GoToMeeting", "com.logmein.goto"]),
        CallApp(id: "chime", name: "Amazon Chime", kind: .app, bundleIDs: ["com.amazon.Amazon-Chime"]),
        CallApp(id: "tuple", name: "Tuple", kind: .app, bundleIDs: ["app.tuple.app"]),
        CallApp(id: "around", name: "Around", kind: .app, bundleIDs: ["co.teamport.around"]),
        CallApp(id: "bluejeans", name: "BlueJeans", kind: .app, bundleIDs: ["com.bluejeansnet.Blue"]),
        CallApp(id: "ringcentral", name: "RingCentral", kind: .app, bundleIDs: ["com.ringcentral.glip", "com.ringcentral.RingCentral"]),
        CallApp(id: "chrome", name: "Chrome", kind: .browser, bundleIDs: ["com.google.Chrome"]),
        CallApp(id: "safari", name: "Safari", kind: .browser, bundleIDs: ["com.apple.Safari", "com.apple.SafariTechnologyPreview"]),
        CallApp(id: "firefox", name: "Firefox", kind: .browser, bundleIDs: ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly"]),
        CallApp(id: "edge", name: "Edge", kind: .browser, bundleIDs: ["com.microsoft.edgemac"]),
        CallApp(id: "arc", name: "Arc", kind: .browser, bundleIDs: ["company.thebrowser.Browser"]),
        CallApp(id: "dia", name: "Dia", kind: .browser, bundleIDs: ["company.thebrowser.dia"]),
        CallApp(id: "brave", name: "Brave", kind: .browser, bundleIDs: ["com.brave.Browser"]),
        CallApp(id: "vivaldi", name: "Vivaldi", kind: .browser, bundleIDs: ["com.vivaldi.Vivaldi"]),
        CallApp(id: "opera", name: "Opera", kind: .browser, bundleIDs: ["com.operasoftware.Opera"]),
        CallApp(id: "helium", name: "Helium", kind: .browser, bundleIDs: ["net.imput.helium"]),
        CallApp(id: "zen", name: "Zen", kind: .browser, bundleIDs: ["app.zen-browser.zen"]),
        CallApp(id: "chromium", name: "Chromium", kind: .browser, bundleIDs: ["org.chromium.Chromium"]),
    ]

    /// The web call a browser window is on, from its title. Titles are only
    /// readable with screen recording access, so this is a nicety.
    static func webService(in titles: [String]) -> String? {
        let services: [(name: String, hints: [String])] = [
            ("Google Meet", ["meet.google.com", "google meet", "meet - "]),
            ("Zoom", ["zoom meeting", "zoom.us", "zoom workplace"]),
            ("Microsoft Teams", ["microsoft teams", "teams.microsoft.com", "teams.live.com"]),
            ("Slack huddle", ["huddle"]),
            ("Discord", ["discord"]),
            ("WhatsApp", ["whatsapp"]),
            ("Webex", ["webex"]),
            ("Jitsi Meet", ["jitsi"]),
            ("Whereby", ["whereby"]),
        ]
        let lowered = titles.map { $0.lowercased() }
        for service in services where lowered.contains(where: { title in service.hints.contains { title.contains($0) } }) {
            return service.name
        }
        return nil
    }
}
