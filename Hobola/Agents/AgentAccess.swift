import Foundation

/// Installs the `hobola` command and the skill that tells coding agents how to
/// use it. The command is a link at `~/.local/bin/hobola` to the app's
/// `Contents/Helpers/hobola`, a small Rust program built from cli/. The
/// skill goes in `~/.agents/skills/hobola`, where Codex reads it, with a link
/// to it in `~/.claude/skills` for Claude Code.
enum AgentAccess {
    static let commandName = "hobola"

    /// The command in this copy of the app. Found from the real executable,
    /// since a process started through an old link isn't in the app's bundle.
    static var commandExecutable: URL? {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let helper = executable.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Helpers/\(commandName)")
        return FileManager.default.isExecutableFile(atPath: helper.path) ? helper : nil
    }

    /// Runs the command in place of this process, for links made before it
    /// was its own program, which point at the app. Returns only if it can't.
    static func runCommand() {
        guard let helper = commandExecutable else { return }
        let arguments = [helper.path] + CommandLine.arguments.dropFirst()
        var argv = arguments.map { strdup($0) } + [nil]
        execv(helper.path, &argv)
    }

    private static let home = FileManager.default.homeDirectoryForCurrentUser
    static let commandURL = home.appendingPathComponent(".local/bin/\(commandName)")
    static let skillFolder = home.appendingPathComponent(".agents/skills/\(commandName)", isDirectory: true)
    static let claudeSkillURL = home.appendingPathComponent(".claude/skills/\(commandName)")
    private static let skillFile = "SKILL.md"

    static var isInstalled: Bool {
        isLink(commandURL) && FileManager.default.fileExists(atPath: skillFolder.appendingPathComponent(skillFile).path)
    }

    static func install() throws {
        let fm = FileManager.default
        guard let source = Bundle.main.url(forResource: "hobola-skill", withExtension: "md"),
            let executable = commandExecutable?.path
        else { throw RunState.Failure("This copy of Hobola is missing its agent skill.") }

        try fm.createDirectory(at: skillFolder, withIntermediateDirectories: true)
        try Data(contentsOf: source).write(to: skillFolder.appendingPathComponent(skillFile), options: .atomic)

        // Claude Code: a link to the same skill, or a copy if someone already made a folder there.
        if isLink(claudeSkillURL) || !exists(claudeSkillURL) {
            try? fm.removeItem(at: claudeSkillURL)
            try fm.createDirectory(at: claudeSkillURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: claudeSkillURL.path, withDestinationPath: "../../.agents/skills/\(commandName)")
        } else {
            try Data(contentsOf: source).write(to: claudeSkillURL.appendingPathComponent(skillFile), options: .atomic)
        }

        if exists(commandURL), !isLink(commandURL) {
            throw RunState.Failure("\(commandURL.path) already exists and isn't Hobola's.")
        }
        try? fm.removeItem(at: commandURL)
        try fm.createDirectory(at: commandURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: commandURL.path, withDestinationPath: executable)
        CommandIndex.start()
    }

    static func uninstall() throws {
        let fm = FileManager.default
        if isLink(commandURL) { try fm.removeItem(at: commandURL) }
        if isLink(claudeSkillURL) {
            try fm.removeItem(at: claudeSkillURL)
        } else if exists(claudeSkillURL.appendingPathComponent(skillFile)) {
            try fm.removeItem(at: claudeSkillURL.appendingPathComponent(skillFile))
        }
        if exists(skillFolder) { try fm.removeItem(at: skillFolder) }
        CommandIndex.stop()
    }

    /// Brings an earlier install up to date with this version's skill, and
    /// points the command at this copy of the app. Runs at launch.
    static func refresh() {
        if isInstalled { try? install() }
    }

    /// True for links whose target is gone too.
    private static func exists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    private static func isLink(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }
}
