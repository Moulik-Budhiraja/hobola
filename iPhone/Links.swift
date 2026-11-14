import SwiftUI

/// A link the app opens itself: a note, as the website's `/notes/<id>` or
/// `hobola://shared-note/<id>`, or `hobola://record`. Anything else is nil,
/// which includes `hobola://auth`: that one only ever arrives inside the
/// sign-in sheet, which reads it itself, and a token from anywhere else is
/// never taken.
enum AppLink: Equatable {
    case note(String)
    case record

    init?(_ url: URL) {
        let url = url.absoluteURL
        let parts = url.pathComponents.filter { $0 != "/" }
        switch url.scheme?.lowercased() {
        case "hobola":
            switch url.host {
            case "shared-note":
                guard parts.count == 1 else { return nil }
                self = .note(parts[0])
            case "record":
                self = .record
            default:
                return nil
            }
        case "http", "https":
            let server = NotesServer.baseURL
            guard url.host == server.host, url.port == server.port, parts.count == 2, parts[0] == "notes" else { return nil }
            self = .note(parts[1])
        default:
            return nil
        }
    }
}

/// The pages open on top of Home. In the environment, so a page can open
/// another from something that isn't a `NavigationLink`, such as a link in a
/// note's text.
@MainActor
@Observable
final class Navigation {
    var path: [Route] = []

    func open(_ route: Route) {
        if path.last != route { path.append(route) }
    }
}
