import AppKit
import CryptoKit

/// One immutable choice for the whole process. Sync jobs, the recording store
/// and the agent command must never change destinations underneath each other.
struct ServerProfile {
    static let current: ServerProfile = {
        let env = ProcessInfo.processInfo.environment
        let root: URL
        if let directory = env["HOBOLA_DATA_DIR"] {
            root = URL(fileURLWithPath: directory, isDirectory: true)
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let id = Bundle.main.bundleIdentifier ?? "local.hobola"
            root = support.appendingPathComponent(id == "dev.moulik.hobola" ? "Hobola" : id, isDirectory: true)
        }
        let configured = Bundle.main.object(forInfoDictionaryKey: "HobolaServerURL") as? String ?? ""
        guard let origin = origin(configured) else { preconditionFailure("Invalid HobolaServerURL") }
        return ServerProfile(
            root: root, original: origin, override: env["HOBOLA_SERVER"], fixture: env["HOBOLA_DATA_DIR"] != nil)
    }()

    let root: URL
    let original: URL
    let server: URL
    let isOverridden: Bool
    private let suffix: String
    var dataURL: URL { suffix.isEmpty ? root : root.appendingPathComponent("Servers/\(suffix)", isDirectory: true) }
    func key(_ name: String) -> String { suffix.isEmpty ? name : "\(name).\(suffix)" }

    init(root: URL, original: URL, override: String? = nil, fixture: Bool = false) {
        self.root = root
        self.original = original
        isOverridden = override != nil
        if let override {
            // Only an explicit test directory can pair fixture data with an arbitrary server.
            guard let url = Self.origin(override) else { preconditionFailure("Invalid HOBOLA_SERVER") }
            server = url
            suffix = fixture || url == original ? "" : Self.digest(url)
        } else if let value = try? String(contentsOf: root.appendingPathComponent("server.txt"), encoding: .utf8),
            let url = Self.origin(value), url != original
        {
            server = url
            suffix = Self.digest(url)
        } else {
            server = original
            suffix = ""
        }
    }

    // cli/src/main.rs uses the same canonical origin and digest.
    private static func digest(_ origin: URL) -> String {
        SHA256.hash(data: Data(origin.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func origin(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = text.contains("://") ? text : "https://" + text
        guard !address.contains("%"), !address.contains("\\"), !address.contains(where: \.isWhitespace),
            var parts = URLComponents(string: address, encodingInvalidCharacters: false),
            let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(), !host.isEmpty,
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
            parts.path.isEmpty || parts.path == "/", !address.dropLast(parts.path.count).hasSuffix(":"),
            (1...65535).contains(parts.port ?? 443),
            scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host))
        else { return nil }
        parts.scheme = scheme
        parts.host = host
        parts.path = ""
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        return parts.url
    }

    func save(_ url: URL) throws {
        let file = root.appendingPathComponent("server.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if url == original {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        } else {
            try Data(url.absoluteString.utf8).write(to: file, options: .atomic)
        }
    }

    /// Existing libraries can always be reopened offline. Probe new servers
    /// without cookies or a token before leaving the current library.
    func canOpen(_ url: URL) async -> Bool {
        if url == original || FileManager.default.fileExists(atPath: root.appendingPathComponent("Servers/\(Self.digest(url))").path) {
            return true
        }
        struct Health: Decodable { let ok: Bool }
        let endpoint = url.appendingPathComponent("api/health")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        guard let (data, response) = try? await session.data(for: URLRequest(url: endpoint, timeoutInterval: 8)),
            response.url == endpoint, (response as? HTTPURLResponse)?.statusCode == 200
        else { return false }
        return (try? JSONDecoder().decode(Health.self, from: data))?.ok == true
    }

    @MainActor
    func reopen(on url: URL) throws {
        // Wait until the old instance has released the microphone and workers.
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        #if DEBUG
            // Keep test runs in their fixture directory and off screen.
            let launch = [Bundle.main.executablePath!]
            helper.environment = ProcessInfo.processInfo.environment.filter {
                !["HOBOLA_SERVER_TOKEN", "HOBOLA_BEACON_KEY"].contains($0.key)
            }
        #else
            let launch = ["/usr/bin/open", "-n", Bundle.main.bundlePath, "--args"]
        #endif
        helper.arguments = [
            "-c", #"while kill -0 "$1" 2>/dev/null; do /bin/sleep 0.1; done; shift; exec "$@""#,
            "reopen", String(getpid()),
        ] + launch + ["--server-settings"]
        try save(url)
        do {
            try helper.run()
        } catch {
            try save(server)
            throw error
        }
        NSApp.terminate(nil)
    }
}
