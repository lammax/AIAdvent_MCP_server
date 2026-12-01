import Foundation

enum RemoteCodexMCPConfiguration {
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
