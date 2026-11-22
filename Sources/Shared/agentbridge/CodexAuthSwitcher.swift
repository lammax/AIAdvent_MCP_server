import Foundation

/// Temporarily switches the local Codex CLI's own authentication between the
/// ChatGPT subscription and an OpenAI API key, so a Codex job dispatched
/// through the bridge keeps full CLI tool use (file edits, shell commands,
/// MCP tools) instead of falling back to a plain chat completion.
///
/// `~/.codex/auth.json` is a single file shared by every Codex process on
/// this Mac, including the user's own interactive sessions — switching here
/// is machine-wide for as long as it lasts, not scoped to the bridge's own
/// jobs. `CODEX_HOME` would isolate auth per-process, but would also start a
/// fresh, empty thread history, breaking continuation of the user's actual
/// Codex conversations — the whole point of this bridge — so the
/// machine-wide side effect is accepted rather than worked around.
public enum CodexAuthMode: String, Sendable {
    case chatgpt
    case apikey
}

public enum CodexAuthSwitcherError: LocalizedError, Sendable {
    case emptyAPIKey
    case loginFailed(String)
    case authFileUnreadable
    case restartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyAPIKey:
            return "OpenAI API key is empty."
        case .loginFailed(let detail):
            return "codex login --with-api-key failed: \(detail)"
        case .authFileUnreadable:
            return "Could not read Codex auth.json."
        case .restartFailed(let detail):
            return "Configured Codex restart hook failed: \(detail)"
        }
    }
}

public enum CodexAuthSwitcher {
    public static func currentMode(codexHomePath: String) -> CodexAuthMode {
        let authFilePath = "\(codexHomePath)/auth.json"
        guard let data = FileManager.default.contents(atPath: authFilePath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawMode = json["auth_mode"] as? String,
              let mode = CodexAuthMode(rawValue: rawMode)
        else {
            return .chatgpt
        }
        return mode
    }

    /// Backs up the current `auth.json` (once — a second call while already
    /// switched to the API key must not overwrite the backed-up subscription
    /// tokens with another copy of the API-key auth), then runs
    /// `codex login --with-api-key` with the key piped over stdin.
    @discardableResult
    public static func switchToAPIKey(
        codexExecutablePath: String,
        codexHomePath: String,
        apiKey: String,
        restartCommandPath: String? = nil
    ) throws -> CodexAuthMode {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw CodexAuthSwitcherError.emptyAPIKey }

        let authFilePath = "\(codexHomePath)/auth.json"
        let backupFilePath = "\(codexHomePath)/auth.json.chatgpt-backup"
        if !FileManager.default.fileExists(atPath: backupFilePath),
           FileManager.default.fileExists(atPath: authFilePath) {
            try FileManager.default.copyItem(atPath: authFilePath, toPath: backupFilePath)
        }

        try runCodexLogin(executablePath: codexExecutablePath, codexHomePath: codexHomePath, apiKey: trimmedKey)
        try runRestartHookIfConfigured(restartCommandPath)
        return currentMode(codexHomePath: codexHomePath)
    }

    /// Restores the ChatGPT subscription's `auth.json` from the backup taken
    /// by `switchToAPIKey`, instead of running an interactive `codex login`
    /// (which would need a browser) — idempotent: a second call with no
    /// backup present (already on, or never left, the subscription) is a
    /// no-op.
    @discardableResult
    public static func switchToChatGPT(
        codexHomePath: String,
        restartCommandPath: String? = nil
    ) throws -> CodexAuthMode {
        let authFilePath = "\(codexHomePath)/auth.json"
        let backupFilePath = "\(codexHomePath)/auth.json.chatgpt-backup"
        guard FileManager.default.fileExists(atPath: backupFilePath) else {
            return currentMode(codexHomePath: codexHomePath)
        }
        if FileManager.default.fileExists(atPath: authFilePath) {
            try FileManager.default.removeItem(atPath: authFilePath)
        }
        try FileManager.default.copyItem(atPath: backupFilePath, toPath: authFilePath)
        try FileManager.default.removeItem(atPath: backupFilePath)
        try runRestartHookIfConfigured(restartCommandPath)
        return currentMode(codexHomePath: codexHomePath)
    }

    private static func runCodexLogin(executablePath: String, codexHomePath: String, apiKey: String) throws {
        let process = Process()
        let stdin = Pipe()
        let stderr = Pipe()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = ["login", "--with-api-key"]
        process.standardInput = stdin
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderr
        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = codexHomePath
        process.environment = environment

        try process.run()
        if let data = (apiKey + "\n").data(using: .utf8) {
            stdin.fileHandleForWriting.write(data)
        }
        try? stdin.fileHandleForWriting.close()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let errorData = stderr.fileHandleForReading.readDataToEndOfFile()
            let errorOutput = String(data: errorData, encoding: .utf8) ?? ""
            throw CodexAuthSwitcherError.loginFailed(errorOutput.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// The desktop Codex process may keep an app-server alive after auth.json
    /// changes. Restarting it is delegated to an explicit operator-provided
    /// executable; an unconditional kill could terminate unrelated sessions.
    private static func runRestartHookIfConfigured(_ rawPath: String?) throws {
        guard let rawPath else { return }
        let path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else {
            throw CodexAuthSwitcherError.restartFailed("hook is not an executable absolute path")
        }

        let process = Process()
        let stderr = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderr
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            throw CodexAuthSwitcherError.restartFailed(error.localizedDescription)
        }
        guard process.terminationStatus == 0 else {
            let output = String(
                data: stderr.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw CodexAuthSwitcherError.restartFailed(
                output.isEmpty ? "exit status \(process.terminationStatus)" : output
            )
        }
    }
}
