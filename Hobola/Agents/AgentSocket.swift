import CryptoKit
import Darwin
import Foundation

/// Lets the `hobola` command run `AgentTools` in the running app, where the
/// speakers and notes live, so agents on this Mac can change things as well
/// as read them. A Unix socket in Hobola's data folder, only usable by this
/// user: the command writes one JSON request and reads one JSON reply.
///
/// Request: `{"tool": "merge_speakers", "arguments": {...}}`, or `{"list": true}`
/// for the catalog. Reply: `{"text": "...", "isError": false}`.
enum AgentSocket {
    /// In the data folder, or in the temporary folder when that path is too
    /// long for a socket, as a deep test data folder's can be.
    static let url: URL = {
        let url = TranscriptStore.dataURL.appendingPathComponent("agent.sock")
        guard url.path.utf8.count >= MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { return url }
        let key = SHA256.hash(data: Data(url.path.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return URL(fileURLWithPath: "/tmp/hobola-\(getuid())-\(key).sock")
    }()
    static let maxRequest = 1 << 20

    // MARK: - In the app

    nonisolated(unsafe) private static var source: DispatchSourceRead?

    /// Starts listening, unless another copy of Hobola already is.
    @MainActor
    static func start(_ model: AppModel) {
        guard source == nil else { return }
        let path = url.path
        if (try? exchange(Data(#"{"ping":true}"#.utf8), timeout: 1)) != nil { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        unlink(path)

        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { return }
        var address = sockaddr_un()
        guard fill(&address, path) else {
            close(listener)
            return
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(listener, 8) == 0 else {
            close(listener)
            return
        }
        let queue = DispatchQueue(label: "hobola.agent-socket")
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        source.setEventHandler {
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { return }
            var noSigPipe: Int32 = 1
            setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async { serve(connection, model) }
        }
        source.setCancelHandler {
            close(listener)
            unlink(path)
        }
        source.resume()
        Self.source = source
    }

    private static func serve(_ connection: Int32, _ model: AppModel) {
        guard let request = readAll(connection, until: 0x0A),
            let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any]
        else {
            close(connection)
            return
        }
        Task { @MainActor in
            let reply: [String: Any]
            if object["ping"] != nil {
                reply = ["text": "pong", "isError": false]
            } else if object["list"] != nil {
                reply = ["tools": AgentTools.catalog]
            } else if let tool = object["tool"] as? String {
                let result = await AgentTools.call(
                    tool, arguments: object["arguments"] as? [String: Any] ?? [:], app: "hobola", model: model)
                reply = ["text": result.text, "isError": result.isError]
            } else {
                reply = ["text": "The request names no tool.", "isError": true]
            }
            let data = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data()
            DispatchQueue.global(qos: .userInitiated).async {
                writeAll(connection, data + Data([0x0A]))
                close(connection)
            }
        }
    }

    // MARK: - In the command

    struct NotRunning: Error, CustomStringConvertible {
        var description: String {
            "Hobola isn't running, so it can't make changes. Open Hobola and try again. Reading works without it: hobola search, recent, show, transcript, people."
        }
    }

    /// Sends one request to the running app and returns its reply.
    static func exchange(_ request: Data, timeout: TimeInterval = 120) throws -> Data {
        let connection = socket(AF_UNIX, SOCK_STREAM, 0)
        guard connection >= 0 else { throw NotRunning() }
        defer { close(connection) }
        var noSigPipe: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var wait = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_un()
        guard fill(&address, url.path) else { throw NotRunning() }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(connection, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw NotRunning() }
        writeAll(connection, request + Data([0x0A]))
        guard let reply = readAll(connection, until: 0x0A) else { throw NotRunning() }
        return reply
    }

    // MARK: - Plumbing

    private static func fill(_ address: inout sockaddr_un, _ path: String) -> Bool {
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        return true
    }

    /// Reads up to a delimiter or the end, whichever comes first. Nil on a
    /// read error or a request that's too big.
    private static func readAll(_ connection: Int32, until delimiter: UInt8) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(connection, &buffer, buffer.count)
            if count < 0 { return nil }
            if count == 0 { return data }
            if let end = buffer[0..<count].firstIndex(of: delimiter) {
                data.append(contentsOf: buffer[0..<end])
                return data
            }
            data.append(contentsOf: buffer[0..<count])
            if data.count > maxRequest { return nil }
        }
    }

    private static func writeAll(_ connection: Int32, _ data: Data) {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(connection, buffer.baseAddress! + offset, buffer.count - offset)
                if written <= 0 { return }
                offset += written
            }
        }
    }
}
