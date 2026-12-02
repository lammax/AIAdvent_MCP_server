import Foundation

/// Runs EnergyBot's new Codex chats through the Desktop-compatible app-server API.
///
/// `codex exec` can create a valid transcript, but it is classified as an exec
/// session and is not registered by the Codex Desktop sidebar. The app-server
/// handshake with the Desktop client identity creates the same kind of visible
/// chat while keeping the work fully non-interactive for the bridge.
struct CodexAppServerRunner: Sendable {
    let executable: String
    let mcpServerPath: String?
    let mcpDatabasePath: String?

    func run(
        job: RemoteClaudeJob,
        directory: String,
        prompt: String,
        retiredSessionID: String?,
        repository: (any RemoteClaudeJobRepository)?
    ) async throws -> RemoteClaudeJobResult {
        let cancellation = RemoteProcessCancellation()
        let work = Task.detached {
            let process = Process()
            let inputPipe = Pipe()
            let outputPipe = Pipe()
            let errorPipe = Pipe()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["app-server"]
                + Self.gitPermissionOverrides(directory: directory).flatMap { ["-c", $0] }
                + ["-c", "approval_policy=\"never\"", "-c", "mcp_servers.remote.required=true"]
                + RemoteCodexMCPConfiguration.overrides(
                    serverPath: mcpServerPath,
                    databasePath: mcpDatabasePath
                )
                + ["--listen", "stdio://"]
            process.currentDirectoryURL = URL(fileURLWithPath: directory)
            process.standardInput = inputPipe
            process.standardOutput = outputPipe
            process.standardError = errorPipe
            var environment = ProcessInfo.processInfo.environment
            environment["REMOTE_MESSAGE_CHANNEL"] = "web"
            process.environment = environment
            try process.run()
            let processID = process.processIdentifier
            await cancellation.register(processID: processID)
            defer { Task { @concurrent in await cancellation.unregister(processID: processID) } }
            defer {
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    process.waitUntilExit()
                }
            }

            var buffered = Data()
            try Self.send([
                "id": 1,
                "method": "initialize",
                "params": [
                    "clientInfo": [
                        "name": "Codex Desktop",
                        "title": "Codex",
                        "version": "0.171.0",
                    ],
                    "capabilities": [
                        "experimentalApi": true,
                    ],
                ],
            ], to: inputPipe.fileHandleForWriting)
            let initialized = try Self.response(
                id: 1,
                from: outputPipe.fileHandleForReading,
                buffered: &buffered,
                process: process,
                error: errorPipe.fileHandleForReading
            )
            try Self.requireSuccess(initialized)
            try Self.send(["method": "initialized", "params": [:]], to: inputPipe.fileHandleForWriting)

            var projectID: String?
            try Self.send([
                "id": 2,
                "method": "project/list",
                "params": [:],
            ], to: inputPipe.fileHandleForWriting)
            let projects = try Self.response(
                id: 2,
                from: outputPipe.fileHandleForReading,
                buffered: &buffered,
                process: process,
                error: errorPipe.fileHandleForReading
            )
            if projects["error"] == nil {
                projectID = Self.projectID(for: directory, in: projects)
            }

            // projectId is an experimental app-server field. Passing it is
            // what makes a bridge-created chat appear under the matching
            // Codex Desktop project instead of only in global history.
            var threadParams = [
                "cwd": directory,
                "ephemeral": false,
                "threadSource": "user",
            ] as [String: Any]
            if let projectID {
                threadParams["projectId"] = projectID
            }
            if let threadConfig = RemoteCodexMCPConfiguration.threadConfig(
                serverPath: mcpServerPath,
                databasePath: mcpDatabasePath
            ) {
                // Persist the EnergyBot-specific MCP route on the thread itself. The
                // process-level -c overrides above cover this turn; this config keeps
                // later Desktop continuations on EnergyBot Remote instead of falling
                // back to Codex's global (old Remote) configuration.
                threadParams["config"] = threadConfig
            }
            try Self.send([
                "id": 3,
                "method": "thread/start",
                "params": threadParams,
            ], to: inputPipe.fileHandleForWriting)
            let started = try Self.response(
                id: 3,
                from: outputPipe.fileHandleForReading,
                buffered: &buffered,
                process: process,
                error: errorPipe.fileHandleForReading
            )
            try Self.requireSuccess(started)
            guard let thread = (started["result"] as? [String: Any])?["thread"] as? [String: Any],
                  let sessionID = thread["id"] as? String,
                  UUID(uuidString: sessionID) != nil else {
                throw Self.failure("thread/start did not return a valid thread")
            }
            RemoteCodexMCPConfiguration.registerThreadRoute(
                threadID: sessionID,
                databasePath: mcpDatabasePath
            )
            if let retiredSessionID {
                guard let repository else { throw Self.failure("rotation repository is unavailable") }
                try await repository.markCodexConversationRotated(
                    jobID: job.id,
                    project: directory,
                    retiredSessionID: retiredSessionID,
                    successorSessionID: sessionID,
                    at: Date()
                )
            }

            // A durable projectId is necessary but not sufficient for Codex Desktop to
            // materialize an app-server-created thread in its local sidebar catalog. The
            // Desktop client also observes the explicit name update, so publish it before
            // the first turn. This keeps rotated chats visible without a manual rename.
            try Self.send([
                "id": 4,
                "method": "thread/name/set",
                "params": [
                    "threadId": sessionID,
                    "name": Self.threadName(for: job),
                ],
            ], to: inputPipe.fileHandleForWriting)
            let named = try Self.response(
                id: 4,
                from: outputPipe.fileHandleForReading,
                buffered: &buffered,
                process: process,
                error: errorPipe.fileHandleForReading
            )
            try Self.requireSuccess(named)

            try Self.send([
                "id": 5,
                "method": "turn/start",
                "params": [
                    "threadId": sessionID,
                    "input": [["type": "text", "text": prompt]],
                ],
            ], to: inputPipe.fileHandleForWriting)
            let turn = try Self.completedTurn(
                threadID: sessionID,
                from: outputPipe.fileHandleForReading,
                buffered: &buffered,
                process: process,
                error: errorPipe.fileHandleForReading
            )
            guard let items = turn["items"] as? [[String: Any]],
                  let response = items.reversed().compactMap(Self.agentMessage).first,
                  !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw RemoteClaudeJobError.processFailed("Codex completed the turn without a response.")
            }
            try? inputPipe.fileHandleForWriting.close()
            return RemoteClaudeJobResult(response: String(response.prefix(200_000)), sessionID: sessionID)
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
            Task { @concurrent in await cancellation.cancel() }
        }
    }

    private static func threadName(for job: RemoteClaudeJob) -> String {
        let firstLine = job.prompt
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init) ?? "Новый чат"
        let normalized = firstLine
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return String((normalized.isEmpty ? "Новый чат" : normalized).prefix(120))
    }

    private static func gitPermissionOverrides(directory: String) -> [String] {
        var hosts = Set<String>()
        for flags in [["--all"], ["--push", "--all"]] {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.arguments = ["-C", directory, "remote", "get-url"] + flags + ["origin"]
            let output = Pipe()
            git.standardOutput = output
            git.standardError = FileHandle.nullDevice
            guard (try? git.run()) != nil else { continue }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            git.waitUntilExit()
            guard git.terminationStatus == 0 else { continue }
            for remote in (String(data: data, encoding: .utf8) ?? "").split(separator: "\n") {
                if let host = RemoteCodexPermissions.httpsGitHost(String(remote)) { hosts.insert(host) }
            }
        }
        return RemoteCodexPermissions.overrides(gitHosts: hosts)
    }

    private static func projectID(for directory: String, in response: [String: Any]) -> String? {
        guard let result = response["result"] as? [String: Any],
              let projects = result["data"] as? [[String: Any]] else { return nil }
        let target = URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardizedFileURL.path
        for project in projects {
            guard let id = project["id"] as? String,
                  let roots = project["roots"] as? [[String: Any]] else { continue }
            if roots.contains(where: { root in
                guard let path = root["path"] as? String else { return false }
                return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path == target
            }) {
                return id
            }
        }
        return nil
    }

    private static func send(_ message: [String: Any], to input: FileHandle) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(10)
        try input.write(contentsOf: data)
    }

    private static func requireSuccess(_ message: [String: Any]) throws {
        if let error = message["error"] as? [String: Any] {
            let text = error["message"] as? String ?? "Codex app-server request failed."
            throw RemoteClaudeJobError.processFailed(text)
        }
    }

    private static func failure(_ stage: String) -> RemoteClaudeJobError {
        RemoteClaudeJobError.processFailed("Codex app-server failed: \(stage).")
    }

    private static func processFailure(
        _ stage: String,
        process: Process,
        error: FileHandle
    ) -> RemoteClaudeJobError {
        process.waitUntilExit()
        let detail = String(data: error.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        let suffix = detail.map { " stderr: \(String($0.prefix(500)))" } ?? ""
        return RemoteClaudeJobError.processFailed(
            "Codex app-server failed: \(stage) (exit \(process.terminationStatus)).\(suffix)"
        )
    }

    private static func response(
        id: Int,
        from output: FileHandle,
        buffered: inout Data,
        process: Process,
        error: FileHandle
    ) throws -> [String: Any] {
        while true {
            while let newline = buffered.firstIndex(of: 10) {
                let line = Data(buffered[..<newline])
                buffered.removeSubrange(...newline)
                guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    continue
                }
                let responseID = (message["id"] as? Int) ?? (message["id"] as? NSNumber)?.intValue
                if responseID == id { return message }
            }
            guard buffered.count < 10_000_000 else { throw failure("initialize or thread/start response exceeded the limit") }
            let chunk = output.availableData
            guard !chunk.isEmpty else {
                throw processFailure("process exited before initialize or thread/start completed", process: process, error: error)
            }
            buffered.append(chunk)
        }
    }

    private static func completedTurn(
        threadID: String,
        from output: FileHandle,
        buffered: inout Data,
        process: Process,
        error: FileHandle
    ) throws -> [String: Any] {
        while true {
            while let newline = buffered.firstIndex(of: 10) {
                let line = Data(buffered[..<newline])
                buffered.removeSubrange(...newline)
                guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    continue
                }
                if let responseID = (message["id"] as? Int) ?? (message["id"] as? NSNumber)?.intValue,
                   responseID == 3 {
                    try requireSuccess(message)
                    continue
                }
                guard message["method"] as? String == "turn/completed",
                      let params = message["params"] as? [String: Any],
                      params["threadId"] as? String == threadID,
                      let turn = params["turn"] as? [String: Any] else { continue }
                if let error = turn["error"] as? [String: Any],
                   let text = error["message"] as? String {
                    throw RemoteClaudeJobError.processFailed(text)
                }
                return turn
            }
            guard buffered.count < 10_000_000 else { throw failure("turn response exceeded the limit") }
            let chunk = output.availableData
            guard !chunk.isEmpty else {
                throw processFailure("process exited before turn completion", process: process, error: error)
            }
            buffered.append(chunk)
        }
    }

    private static func agentMessage(_ item: [String: Any]) -> String? {
        guard item["type"] as? String == "agentMessage",
              let text = item["text"] as? String else { return nil }
        return text
    }
}
