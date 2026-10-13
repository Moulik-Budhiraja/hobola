import AuthenticationServices
import Foundation
import Observation
import SwiftUI

/// Signing this iPhone in to the notes server. The token lives in the
/// keychain, readable after the first unlock so uploads can run while locked.
@MainActor
@Observable
final class Account {
    private(set) var isSignedIn = ServerToken.load() != nil
    private(set) var isSigningIn = false
    private(set) var signInError: String?

    var server: NotesServer? {
        ServerToken.load().map(NotesServer.init(token:))
    }

    /// Opens /connect in a browser sheet. After Google sign-in the server
    /// hands a token back through hobola://auth.
    func signIn(with session: WebAuthenticationSession) async {
        let state = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var components = URLComponents(url: NotesServer.url("/connect"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "name", value: "iPhone"),
            URLQueryItem(name: "kind", value: "phone"),
        ]
        isSigningIn = true
        signInError = nil
        defer { isSigningIn = false }
        do {
            let callback = try await session.authenticate(
                using: components.url!, callback: .customScheme("hobola"), preferredBrowserSession: .shared,
                additionalHeaderFields: [:])
            let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard callback.host == "auth",
                items.first(where: { $0.name == "state" })?.value == state,
                let token = items.first(where: { $0.name == "token" })?.value
            else {
                signInError = "Sign in didn't finish"
                return
            }
            ServerToken.save(token)
            isSignedIn = true
        } catch ASWebAuthenticationSessionError.canceledLogin {
            return
        } catch {
            signInError = error.localizedDescription
        }
    }

    func signOut() {
        let server = server
        signedOut()
        Task {
            _ = try? await server?.send("POST", "/api/mac/signout", body: NotesServer.Empty(), as: NotesServer.Empty.self)
        }
    }

    /// The server stopped accepting the token, or the person signed out.
    func signedOut() {
        ServerToken.delete()
        isSignedIn = false
    }
}

/// Inputs for the website's tRPC procedures. Swift leaves out nil values,
/// but the procedures need an explicit null for "My notes" or "top of the space".
enum JSON: Encodable, Hashable {
    case string(String)
    case bool(Bool)
    case null
    case array([JSON])
    case object([String: JSON])

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

extension Optional where Wrapped == String {
    var json: JSON { map(JSON.string) ?? .null }
}
