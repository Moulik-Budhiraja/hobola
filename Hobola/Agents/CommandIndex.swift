import CoreServices
import Foundation

/// Keeps the `hobola` command's index current. The command reads its answers
/// from an index next to the data, `hobola-index.sqlite`, and first brings in
/// whatever changed since it last ran. When Hobola writes, this runs
/// `hobola index` once in the background, so agents' commands find nothing
/// left to bring in and answer in a few milliseconds.
enum CommandIndex {
    static let fileName = "hobola-index.sqlite"

    private static let queue = DispatchQueue(label: "hobola.command-index", qos: .utility)
    // Only touched on `queue`.
    nonisolated(unsafe) private static var stream: FSEventStreamRef?
    nonisolated(unsafe) private static var running = false
    nonisolated(unsafe) private static var again = false

    /// Watches the data folder and updates the index now and after each change.
    static func start() {
        queue.async {
            guard stream == nil, AgentAccess.commandExecutable != nil else { return }
            var context = FSEventStreamContext()
            let callback: FSEventStreamCallback = { _, _, count, paths, _, _ in
                let paths = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
                if paths.prefix(count).contains(where: { !CommandIndex.isIgnored($0) }) { CommandIndex.update() }
            }
            let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
            guard
                let created = FSEventStreamCreate(
                    nil, callback, &context, [TranscriptStore.dataURL.path] as CFArray,
                    FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags)
            else { return }
            FSEventStreamSetDispatchQueue(created, queue)
            FSEventStreamStart(created)
            stream = created
            update()
        }
    }

    /// Stops watching and deletes the index, for when the command is removed.
    static func stop() {
        queue.async {
            if let stream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
            stream = nil
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: TranscriptStore.dataURL.appendingPathComponent(fileName + suffix))
            }
        }
    }

    /// The index itself, and what Hobola writes that the command doesn't read.
    private static func isIgnored(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name.hasPrefix(fileName) || name == "agent.sock" || name.hasSuffix(".m4a") || path.contains("/Runs/")
            || path.contains("/Cache/")
    }

    /// Runs `hobola index`, or runs it again once the run going now ends.
    private static func update() {
        guard !running else {
            again = true
            return
        }
        guard let command = AgentAccess.commandExecutable else { return }
        let process = Process()
        process.executableURL = command
        process.arguments = ["index"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .utility
        process.terminationHandler = { _ in
            queue.async {
                running = false
                if again {
                    again = false
                    update()
                }
            }
        }
        do {
            try process.run()
            running = true
        } catch {
            running = false
        }
    }
}
