import Foundation
import Security

/// The Mac can pair with a different server after installation.
struct NotesServer {
    #if os(macOS)
        static let baseURL = ServerProfile.current.server
    #else
        static let baseURL: URL = {
            let value = ProcessInfo.processInfo.environment["HOBOLA_SERVER"]
                ?? Bundle.main.object(forInfoDictionaryKey: "HobolaServerURL") as? String
            guard let value, let url = URL(string: value), url.host != nil,
                ["http", "https"].contains(url.scheme), url.user == nil, url.password == nil,
                url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/"
            else { preconditionFailure("Set HOBOLA_SERVER_URL to the notes server origin") }
            return url
        }()
    #endif

    // The phone has always used the Mac's service names in its own keychain.
    static var keychainPrefix: String {
        let identifier = Bundle.main.bundleIdentifier ?? "local.hobola"
        #if os(iOS)
            if identifier.hasSuffix(".ios") { return String(identifier.dropLast(4)) }
        #endif
        return identifier
    }

    // Keep the original account name for HTTPS on the standard port.
    static var keychainAccount: String {
        if baseURL.scheme == "https", baseURL.port == nil, let host = baseURL.host { return host }
        return baseURL.absoluteString
    }

    let token: String

    enum Failure: LocalizedError {
        case signedOut
        case server(status: Int, message: String)

        var errorDescription: String? {
            switch self {
            case .signedOut: "Signed out of the notes server"
            case .server(_, let message): message
            }
        }
    }

    static func url(_ path: String) -> URL {
        URL(string: path, relativeTo: baseURL)!.absoluteURL
    }

    func get<Response: Decodable>(_ path: String, as type: Response.Type = Response.self) async throws -> Response {
        try await send("GET", path, body: nil as Empty?)
    }

    func send<Body: Encodable, Response: Decodable>(
        _ method: String, _ path: String, body: Body?, as type: Response.Type = Response.self
    ) async throws -> Response {
        try Self.decoder.decode(Response.self, from: try await data(method, path, body: body))
    }

    /// The response as it came, for keeping on disk.
    func data<Body: Encodable>(_ method: String, _ path: String, body: Body?, timeout: TimeInterval = 30) async throws -> Data {
        try await data(method, path, json: try body.map { try JSONEncoder().encode($0) }, timeout: timeout)
    }

    /// Sends a body that's already JSON.
    func data(_ method: String, _ path: String, json: Data?, timeout: TimeInterval = 30) async throws -> Data {
        var request = URLRequest(url: Self.url(path))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = timeout
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = json
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw Failure.signedOut }
        guard (200..<300).contains(status) else {
            let message = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error ?? "Server error \(status)"
            throw Failure.server(status: status, message: message)
        }
        return data
    }

    /// Downloads a file, such as a phone recording, to a temporary location.
    func download(_ path: String) async throws -> URL {
        var request = URLRequest(url: Self.url(path))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 120
        let (url, response) = try await URLSession.shared.download(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw Failure.signedOut }
        guard (200..<300).contains(status) else {
            throw Failure.server(status: status, message: "Server error \(status)")
        }
        return url
    }

    struct Empty: Codable {}
    private struct ErrorBody: Decodable { let error: String }

    // MARK: The website's API

    /// Reads from the website's tRPC API, the same procedures and access
    /// rules the website uses. Inputs and results go as superjson's `json`.
    func query<Input: Encodable, Response: Decodable>(
        _ procedure: String, _ input: Input, as type: Response.Type = Response.self
    ) async throws -> Response {
        let json = String(decoding: try JSONEncoder().encode(Wrapped(json: input)), as: UTF8.self)
        var components = URLComponents(url: Self.url("/api/trpc/\(procedure)"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "input", value: json)]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        return try await trpc(request, as: Response.self)
    }

    /// Changes something through the website's tRPC API.
    @discardableResult
    func mutate<Input: Encodable, Response: Decodable>(
        _ procedure: String, _ input: Input, as type: Response.Type = Empty.self
    ) async throws -> Response {
        var request = URLRequest(url: Self.url("/api/trpc/\(procedure)"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Wrapped(json: input))
        return try await trpc(request, as: Response.self)
    }

    private struct Wrapped<Value: Encodable>: Encodable { let json: Value }

    private struct Envelope<Value: Decodable>: Decodable {
        struct Result: Decodable {
            struct Payload: Decodable { let json: Value? }
            let data: Payload
        }
        let result: Result
    }

    private struct TRPCError: Decodable {
        struct Body: Decodable {
            struct Shape: Decodable { let message: String }
            let json: Shape
        }
        let error: Body
    }

    private func trpc<Response: Decodable>(_ request: URLRequest, as type: Response.Type) async throws -> Response {
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw Failure.signedOut }
        guard (200..<300).contains(status) else {
            let message = (try? JSONDecoder().decode(TRPCError.self, from: data))?.error.json.message
            throw Failure.server(status: status, message: message ?? "Server error \(status)")
        }
        let envelope = try Self.decoder.decode(Envelope<Response>.self, from: data)
        if let value = envelope.result.data.json { return value }
        // Procedures that return nothing.
        if let empty = Empty() as? Response { return empty }
        throw Failure.server(status: status, message: "Empty response")
    }

    /// The server writes dates as ISO 8601, with or without milliseconds.
    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = withFraction.date(from: text) ?? plain.date(from: text) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Bad date \(text)"))
        }
        return decoder
    }()

    /// One formatter for every date, since a payload formats one per line
    /// and making a formatter costs far more than using one. Apple documents
    /// ISO8601DateFormatter as safe to use from several threads at once,
    /// and nothing changes its options after this.
    nonisolated(unsafe) private static let isoFormatter = ISO8601DateFormatter()

    static func iso(_ date: Date) -> String {
        isoFormatter.string(from: date)
    }
}

// MARK: - What the server sends

struct ServerUser: Codable, Hashable, Identifiable {
    let id: String
    let name: String?
    let email: String
    let image: String?

    var displayName: String { name ?? email }
}

struct ServerFolder: Codable, Hashable, Identifiable {
    let id: String
    let name: String
    let parentId: String?
    /// Only some of the space's members can see it. Older servers leave it out.
    let restricted: Bool?
    let noteCount: Int?
}

struct ServerSpace: Codable, Hashable, Identifiable {
    let id: String
    let name: String
    let role: String
    /// Notes at the top of the space, outside any folder.
    let noteCount: Int?
    let folders: [ServerFolder]

    func children(of parentId: String?) -> [ServerFolder] {
        folders.filter { $0.parentId == parentId }
    }

    /// Whether a folder is this one or inside it. A nil ancestor is the whole space.
    func isInside(_ folderId: String?, _ ancestor: String?) -> Bool {
        guard let ancestor else { return true }
        var next = folderId
        var steps = 0
        while let id = next, steps < 64 {
            if id == ancestor { return true }
            next = folders.first { $0.id == id }?.parentId
            steps += 1
        }
        return false
    }

    /// "Acme / Hobola / Design".
    func path(to folderId: String?) -> String {
        var names: [String] = []
        var next = folderId
        while let id = next, let folder = folders.first(where: { $0.id == id }), names.count < 64 {
            names.insert(folder.name, at: 0)
            next = folder.parentId
        }
        return ([name] + names).joined(separator: " / ")
    }
}

struct ServerMe: Codable {
    let user: ServerUser
    let spaces: [ServerSpace]
    let members: [ServerUser]
}

/// Who is in a space, and who has been invited but hasn't signed in yet.
struct ServerMembers: Decodable {
    struct Member: Decodable, Identifiable, Hashable {
        let id: String
        let name: String?
        let email: String
        let role: String

        var displayName: String { name ?? email }
        var isOwner: Bool { role == "owner" }
    }

    let joined: [Member]
    let invited: [String]
}

struct ServerFolderAccess: Decodable {
    let restricted: Bool
    let memberIds: [String]
}

/// A share link to a note.
struct ServerLink: Decodable, Identifiable, Hashable {
    let id: String
    let access: String
    let transcript: Bool
    let revokedAt: Date?
    /// How many notes it shows: more than one for a call's link.
    var notes: Int? = nil
}

struct PublishedRef: Codable {
    let id: String
    let sourceKey: String
    let spaceId: String?
    let folderId: String?
}

struct ServerClaim: Codable {
    let sourceKey: String
    let handle: String
    let memberId: String?
}

/// A note in a space, as lists show it.
struct SharedNoteSummary: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let spaceId: String?
    let folderId: String?
    let ownerId: String
    let ownerName: String?
    let startedAt: Date
    let durationSeconds: Int
    let people: [String]
    /// "Not sorted yet": speech the Mac hasn't put in a topic, which can't
    /// be moved or shared. Missing from servers before 0.1.19.
    var unsorted: Bool? = nil
    /// The same people with the hue their speaker number gives them, nil for the owner.
    /// Missing from servers before 0.1.10.
    let faces: [Face]?

    struct Face: Codable, Hashable {
        let name: String
        let slot: Int?
        /// The account's full name when linked, otherwise the owner's label,
        /// and that label, for finding the person among the phone's
        /// contacts. Missing from servers before 0.1.18.
        var fullName: String? = nil
        var label: String? = nil
    }
}

/// A note someone published, read from the server.
struct SharedNote: Codable, Hashable {
    struct Line: Codable, Hashable {
        let speaker: String?
        let start: Date
        let text: String
        let aside: Bool
    }

    struct Conversation: Codable, Hashable {
        let start: Date
        let end: Date
        let lines: [Line]
    }

    struct Person: Codable, Hashable {
        let handle: String
        let name: String
        let label: String
        let isOwner: Bool
        let memberId: String?
        /// "owner" or "claim" when linked: whether the owner linked them or they said "That's me".
        var linkedBy: String? = nil
        /// The account's full name, where `name` is a first name. Missing
        /// from servers before 0.1.12.
        var fullName: String? = nil
    }

    let id: String
    let title: String
    let body: String
    let ownerId: String
    let ownerName: String
    let spaceId: String?
    let spaceName: String?
    let folderId: String?
    let startedAt: Date
    let durationSeconds: Int
    let transcript: [Conversation]
    let people: [Person]
    /// The Mac and topic it came from, as `<install>:<topic>`.
    var sourceKey: String? = nil
    /// "Not sorted yet": speech the Mac hasn't put in a topic. Later speech
    /// keeps replacing it, so it can't be moved or shared. Missing from
    /// servers before 0.1.19.
    var unsorted: Bool? = nil
    /// Changes whenever the note, where it is, or its people change. Set on
    /// the copies the Mac keeps.
    var version: String? = nil

    func person(_ handle: String?) -> Person? {
        people.first { $0.handle == handle }
    }
}

// MARK: - Keychain

/// The device's server token, in the keychain.
enum ServerToken {
    private static let service = NotesServer.keychainPrefix + ".notes-server"
    private static let account = NotesServer.keychainAccount

    #if DEBUG && os(macOS)
        // A debug build never touches the keychain. It is signed ad hoc, so
        // the real items don't trust it and macOS asks for the login
        // password on every read. `HOBOLA_SERVER_TOKEN` gives a token for a
        // test server, and one saved while running lasts until the app quits.
        nonisolated(unsafe) private static var held = ProcessInfo.processInfo.environment["HOBOLA_SERVER_TOKEN"]
        private static let lock = NSLock()

        static func load() -> String? { lock.withLock { held } }
        static func save(_ token: String) { lock.withLock { held = token } }
        static func delete() { lock.withLock { held = nil } }
    #else
    static func load() -> String? {
        #if DEBUG
            // Test runs on the iPhone against a local server.
            if let token = ProcessInfo.processInfo.environment["HOBOLA_SERVER_TOKEN"] { return token }
        #endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ token: String) {
        delete()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
    #endif
}
