import Foundation

enum RemoteCodexMCPConfiguration {
    static func hasThreadRoute(threadID: String, databasePath: String?) -> Bool {
        guard let marker = threadRouteMarker(threadID: threadID, databasePath: databasePath) else { return false }
        return FileManager.default.fileExists(atPath: marker)
    }

    static func registerThreadRoute(threadID: String, databasePath: String?) {
        guard let marker = threadRouteMarker(threadID: threadID, databasePath: databasePath) else { return }
        let directory = URL(fileURLWithPath: marker).deletingLastPathComponent().path
        try? FileManager.default.createDirectory(
            atPath: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        FileManager.default.createFile(atPath: marker, contents: Data(), attributes: [.posixPermissions: 0o600])
    }

    static func threadConfig(serverPath: String?, databasePath: String?) -> [String: Any]? {
        guard let serverPath, !serverPath.isEmpty else { return nil }

        var server: [String: Any] = [
            "command": serverPath,
            "args": ["--stdio"],
        ]
        if let databasePath, !databasePath.isEmpty {
            server["env"] = ["REMOTE_DB_PATH": databasePath]
        }
        return ["mcp_servers": ["remote": server]]
    }

    private static func threadRouteMarker(threadID: String, databasePath: String?) -> String? {
        guard UUID(uuidString: threadID) != nil,
              let databasePath,
              !databasePath.isEmpty else { return nil }
        return URL(fileURLWithPath: databasePath)
            .deletingLastPathComponent()
            .appendingPathComponent("codex-thread-routes", isDirectory: true)
            .appendingPathComponent(threadID)
            .path
    }

    static func overrides(serverPath: String?, databasePath: String?) -> [String] {
        guard let serverPath, !serverPath.isEmpty else { return [] }

        var values = [
            "mcp_servers.remote.command=\(tomlString(serverPath))",
            "mcp_servers.remote.args=[\"--stdio\"]",
        ]
        if let databasePath, !databasePath.isEmpty {
            values.append("mcp_servers.remote.env.REMOTE_DB_PATH=\(tomlString(databasePath))")
        }
        return values.flatMap { ["-c", $0] }
    }

    private static func tomlString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }
}
