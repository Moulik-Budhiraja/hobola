import Foundation

/// Runs `codex exec` as a locked-down agent in one working folder.
///
/// It ignores the user's Codex config and rules, keeps no session files, can
/// write only inside the working folder (not /tmp), has no network for the
/// commands it runs, and has Codex's extra features switched off. The prompt
/// goes in on stdin and the agent's final message is saved as `report.txt`.
actor CodexRunner {
    struct Result {
        let exitCode: Int32?
        let timedOut: Bool
        let report: String

        var summary: String {
            if timedOut { return "The agent timed out." }
            if let exitCode, exitCode != 0 { return "Codex exited with code \(exitCode). See codex.log." }
            return ""
        }
    }

    /// Model and reasoning effort, overridable with the `codexModel` and
    /// `codexReasoningEffort` user defaults.
    var model: String { UserDefaults.standard.string(forKey: "codexModel") ?? "gpt-6.1-sol" }
    var reasoningEffort: String { UserDefaults.standard.string(forKey: "codexReasoningEffort") ?? "high" }

    static let disabledFeatures = [
        "apps", "browser_use", "browser_use_external", "browser_use_full_cdp_access", "chronicle",
        "computer_use", "goals", "hooks", "image_generation", "memories", "multi_agent", "plugins",
        "remote_plugin", "plugin_sharing", "realtime_conversation", "skill_search",
        "skill_mcp_dependency_install", "tool_suggest", "view_image", "worktrees", "workspace_dependencies",
    ]

    private var environment: (codex: String, path: String)?

    /// `effort` overrides the reasoning effort for runs that need less thought,
    /// and `model` the model. With `outputSchema`, a JSON Schema file, the
    /// final message is JSON of that shape.
    func run(
        prompt: String, in folder: URL, timeout: TimeInterval, effort: String? = nil, model: String? = nil,
        outputSchema: URL? = nil
    ) async -> Result {
        guard let environment = await resolveEnvironment() else {
            return Result(exitCode: nil, timedOut: false, report: "Couldn't find the codex command. Install Codex and log in.")
        }

        var arguments = [
            "exec",
            "--ephemeral", "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check",
            "--sandbox", "workspace-write",
            "-c", "sandbox_workspace_write.exclude_slash_tmp=true",
            "-c", "sandbox_workspace_write.exclude_tmpdir_env_var=true",
            "-c", "model_reasoning_effort=\"\(effort ?? reasoningEffort)\"",
            "-m", model ?? self.model,
            "-C", folder.path,
            "--color", "never",
            "-o", folder.appendingPathComponent("report.txt").path,
        ]
        if let outputSchema { arguments += ["--output-schema", outputSchema.path] }
        for feature in Self.disabledFeatures { arguments += ["--disable", feature] }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: environment.codex)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = environment.path
        env.removeValue(forKey: "HOBOLA_DATA_DIR")
        process.environment = env

        let input = Pipe()
        process.standardInput = input
        let logURL = folder.appendingPathComponent("codex.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try? FileHandle(forWritingTo: logURL)
        process.standardOutput = log
        process.standardError = log

        do {
            try process.run()
        } catch {
            return Result(exitCode: nil, timedOut: false, report: "Couldn't start codex: \(error)")
        }
        input.fileHandleForWriting.write(Data(prompt.utf8))
        try? input.fileHandleForWriting.close()

        let timedOut = await wait(for: process, timeout: timeout)
        try? log?.close()
        let report = (try? String(contentsOf: folder.appendingPathComponent("report.txt"), encoding: .utf8)) ?? ""
        return Result(exitCode: timedOut ? nil : process.terminationStatus, timedOut: timedOut, report: report)
    }

    /// Waits for the process, terminating it after `timeout`. Returns whether it timed out.
    private func wait(for process: Process, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning {
            if Date() > deadline {
                process.terminate()
                try? await Task.sleep(for: .seconds(5))
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                return true
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    /// Where `codex` is and the PATH it needs, from the user's login shell. Apps
    /// started from Finder don't get the shell's PATH, and Codex installed through
    /// npm or bun needs it to find its runtime. `HOBOLA_CODEX` overrides the path.
    private func resolveEnvironment() async -> (codex: String, path: String)? {
        if let environment { return environment }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-i", "-c", "printf 'HOBOLA_CODEX=%s\\nHOBOLA_PATH=%s\\n' \"$(command -v codex)\" \"$PATH\""]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        _ = await wait(for: process, timeout: 15)
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)

        var codex = ProcessInfo.processInfo.environment["HOBOLA_CODEX"]
        var path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        for line in text.split(separator: "\n") {
            if line.hasPrefix("HOBOLA_CODEX="), codex == nil {
                let value = String(line.dropFirst("HOBOLA_CODEX=".count))
                if !value.isEmpty { codex = value }
            } else if line.hasPrefix("HOBOLA_PATH=") {
                path = String(line.dropFirst("HOBOLA_PATH=".count))
            }
        }
        guard let codex, FileManager.default.isExecutableFile(atPath: codex) else { return nil }
        environment = (codex, path)
        return environment
    }
}
