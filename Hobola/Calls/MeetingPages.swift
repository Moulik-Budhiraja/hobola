import Foundation

/// Decides whether a browser using the microphone is on a call, from its
/// tabs. A browser takes the microphone for dictation, voice search and
/// voice notes too, so it only counts as a call when the tab using the
/// microphone, or failing that any tab, is a meeting page: Meet, Teams,
/// Zoom on the web, a Slack huddle and the like. Pure, so it can be tested
/// with made-up tabs; `BrowserTabs` reads the real ones.
enum MeetingPages {
    struct Tab: Equatable, Sendable {
        var title: String
        /// The address, when the browser shows it: only for the tab in front.
        var url: String?
        /// The browser marks the tab as using the microphone. Chromium
        /// browsers say so in the tab's accessibility description.
        var isUsingMicrophone = false
        /// The tab in front in its window.
        var isSelected = false
    }

    /// The web call service on the tab using the microphone. Chromium
    /// browsers mark that tab, and then only it counts, so a Meet left open
    /// in another tab doesn't turn dictation into a call. Safari and Firefox
    /// don't, so the tab in front of each window counts instead: that's the
    /// tab someone joining a call is on. Nil when the browser isn't on a call.
    static func meeting(in tabs: [Tab]) -> String? {
        let recording = tabs.filter(\.isUsingMicrophone)
        let selected = tabs.filter(\.isSelected)
        let candidates = !recording.isEmpty ? recording : !selected.isEmpty ? selected : tabs
        for tab in candidates {
            if let service = service(url: tab.url, title: tab.title) { return service }
        }
        return nil
    }

    /// The call service a page belongs to, from its address and title.
    static func service(url: String?, title: String) -> String? {
        if let url, let service = service(url: url) { return service }
        return service(title: title)
    }

    private static func service(url text: String) -> String? {
        let withScheme = text.contains("://") ? text : "https://" + text
        guard let components = URLComponents(string: withScheme.trimmingCharacters(in: .whitespaces)),
            let host = components.host?.lowercased()
        else { return nil }
        let path = components.path.lowercased()
        func on(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }

        if on("meet.google.com") { return "Google Meet" }
        if on("teams.microsoft.com") || on("teams.live.com") || on("teams.cloud.microsoft") { return "Microsoft Teams" }
        if (on("zoom.us") || on("zoom.com")) && (path.contains("/wc/") || path.hasPrefix("/wc")) { return "Zoom" }
        if on("app.slack.com") && path.contains("huddle") { return "Slack huddle" }
        if on("discord.com") && path.hasPrefix("/channels/") { return "Discord" }
        if on("webex.com") { return "Webex" }
        if on("meet.jit.si") || on("8x8.vc") { return "Jitsi Meet" }
        if on("whereby.com") { return "Whereby" }
        if on("facetime.apple.com") { return "FaceTime" }
        if on("app.gather.town") { return "Gather" }
        if on("around.co") { return "Around" }
        if on("riverside.fm") && path.hasPrefix("/studio") { return "Riverside" }
        if on("streamyard.com") { return "StreamYard" }
        if on("web.skype.com") { return "Skype" }
        if on("app.goto.com") || on("meet.goto.com") || on("global.gotomeeting.com") { return "GoTo Meeting" }
        if on("meet.ringcentral.com") || on("v.ringcentral.com") { return "RingCentral" }
        if on("app.chime.aws") { return "Amazon Chime" }
        if on("messenger.com") && (path.contains("groupcall") || path.contains("videochat")) { return "Messenger" }
        return nil
    }

    /// Titles alone, for tabs whose address isn't shown.
    private static func service(title: String) -> String? {
        let lowered = title.lowercased()
        // Meet's tabs are "Meet - abc-defg-hij" or "Meet – <meeting name>".
        if lowered.hasPrefix("meet - ") || lowered.hasPrefix("meet – ") || lowered.contains("google meet") {
            return "Google Meet"
        }
        if lowered.contains("| microsoft teams") || lowered.hasSuffix("microsoft teams") { return "Microsoft Teams" }
        if lowered.contains("zoom meeting") || lowered.hasPrefix("zoom workplace") { return "Zoom" }
        if lowered.contains("huddle") && lowered.contains("slack") { return "Slack huddle" }
        if lowered.contains("webex") && lowered.contains("meeting") { return "Webex" }
        if lowered.contains("jitsi meet") { return "Jitsi Meet" }
        if lowered.hasPrefix("facetime") { return "FaceTime" }
        return nil
    }
}
