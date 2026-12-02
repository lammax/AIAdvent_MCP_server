import Foundation
import GRDB
import MCP
import XCTest
import XCTVapor
@testable import Shared

private struct BridgeUsageReader: RemoteUsageReading {
    func read(agent: String) async throws -> RemoteUsageReport {
        RemoteUsageReport(text: "Codex — лимиты аккаунта\n5 часов: осталось 80%.")
    }
}

final class RemoteTests: XCTestCase {
    func testConversationCatalogScopesProjectAndSortsActivity() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let old = RemoteConversation(id: UUID().uuidString, title: "Old", project: path, updatedAt: 10, busy: false)
        let recent = RemoteConversation(id: UUID().uuidString, title: "Recent", project: path, updatedAt: 20, busy: false)
        let foreign = RemoteConversation(id: UUID().uuidString, title: "Other", project: "/other", updatedAt: 30, busy: false)
        let catalog = RemoteConversationCatalog(reader: TestConversationReader(rows: [old, foreign, recent]),
                                               repository: fixture.repository, projects: [RemoteProject(name: "Test", path: path)])
        let rows = try await catalog.list(agent: "codex", project: path)
        XCTAssertEqual(rows.map(\.id), [recent.id, old.id])
        do { _ = try await catalog.validate(agent: "codex", project: path, id: foreign.id); XCTFail("Cross-project continuation") }
        catch RemoteConversationError.missing {}
    }

    func testClearingRemoteHistoryHidesOnlyFinishedJobsAndPreservesSessions() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let now = Date()
        let completedSession = UUID().uuidString
        let completed = RemoteClaudeJob(
            id: UUID(), prompt: "Done", workingDirectory: path, status: .completed,
            response: "Result", sessionID: completedSession, createdAt: now,
            startedAt: now, completedAt: now, agent: "codex"
        )
        let failed = RemoteClaudeJob(
            id: UUID(), prompt: "Failed", workingDirectory: path, status: .failed,
            errorMessage: "Failure", createdAt: now.addingTimeInterval(1),
            completedAt: now.addingTimeInterval(1), agent: "codex"
        )
        let queued = RemoteClaudeJob(
            id: UUID(), prompt: "Queued", workingDirectory: path, status: .queued,
            createdAt: now.addingTimeInterval(2), agent: "codex"
        )
        let claude = RemoteClaudeJob(
            id: UUID(), prompt: "Claude done", workingDirectory: path, status: .completed,
            response: "Result", createdAt: now.addingTimeInterval(3),
            completedAt: now.addingTimeInterval(3), agent: "claude"
        )
        for job in [completed, failed, queued, claude] {
            try await fixture.repository.createClaudeJob(job)
        }

        let cleared = try await fixture.repository.hideFinishedClaudeJobs(agent: "codex", at: now)
        XCTAssertEqual(cleared, 2)
        let visible = try await fixture.repository.recentClaudeJobs(limit: 10)
        XCTAssertEqual(Set(visible.map(\.id)), [queued.id, claude.id])
        let retained = try await fixture.repository.claudeJob(id: completed.id)
        XCTAssertNotNil(retained)
        let sessions = try await fixture.repository.conversationSessionIDs(agent: "codex", project: path)
        XCTAssertEqual(sessions, [completedSession])
        let clearedAgain = try await fixture.repository.hideFinishedClaudeJobs(agent: "codex", at: now)
        XCTAssertEqual(clearedAgain, 0)
    }

    func testCodexCatalogExcludesUnregisteredExecAndDiagnostics() throws {
        let normal = UUID().uuidString, known = UUID().uuidString, diagnostic = UUID().uuidString
        let rows: [[String: Any]] = [
            ["id": normal, "cwd": "/project", "updatedAt": 2.0, "source": "vscode", "name": "Work"],
            ["id": known, "cwd": "/project", "updatedAt": 3.0, "source": "exec"],
            ["id": diagnostic, "cwd": "/project", "updatedAt": 5.0, "source": ["custom": "remote-diagnostic"]],
            ["id": UUID().uuidString, "cwd": "/project", "updatedAt": 6.0, "source": "exec"],
            ["id": UUID().uuidString, "cwd": "/project", "updatedAt": 7.0, "source": "subAgent"]
        ]
        let result = try RemoteCLIConversationsReader.decodeCodex(JSONSerialization.data(withJSONObject: ["data": rows]),
                                                                  knownRemoteIDs: [known, diagnostic])
        XCTAssertEqual(Set(result.map(\.id)), [normal, known])
    }

    func testCodexRemotePromptIsCompactAndKeepsOperationalContracts() {
        let id = UUID()
        let sessionID = UUID().uuidString
        let project = "/registered/project"
        let request = "тест связи"
        let job = RemoteClaudeJob(
            id: id, prompt: request, workingDirectory: project, status: .running,
            sessionID: sessionID, createdAt: Date(), agent: "codex"
        )

        let prompt = RemoteAgentRunner.codexPrompt(job: job, directory: project)

        XCTAssertTrue(prompt.contains("Remote task ID: \(id.uuidString)"))
        XCTAssertTrue(prompt.contains("project=\"\(project)\""))
        XCTAssertTrue(prompt.contains("chat=\"\(sessionID)\""))
        XCTAssertTrue(prompt.contains("REMOTE_MESSAGE_CHANNEL=web"))
        XCTAssertTrue(prompt.contains("mcp__remote__ask_user"))
        XCTAssertTrue(prompt.contains("task_id=\"\(id.uuidString)\""))
        XCTAssertTrue(prompt.contains("Web Push"))
        XCTAssertTrue(prompt.contains("Put the result in final"))
        XCTAssertTrue(prompt.contains("commit only if explicitly asked"))
        XCTAssertTrue(prompt.contains("no force-push"))
        XCTAssertTrue(prompt.hasSuffix(request))
        XCTAssertLessThan(prompt.count - request.count, 700)

        let newChat = RemoteClaudeJob(
            id: UUID(), prompt: request, workingDirectory: project, status: .running,
            createdAt: Date(), agent: "codex"
        )
        XCTAssertTrue(RemoteAgentRunner.codexPrompt(job: newChat, directory: project).contains("chat=\"new\""))
    }

    func testCodexMCPConfigurationOverridesUseDedicatedServerAndDatabase() {
        let overrides = RemoteCodexMCPConfiguration.overrides(
            serverPath: "/Users/test/Library/Application Support/EnergyBotRemote/bin/RemoteMCPServer",
            databasePath: "/Users/test/Library/Application Support/EnergyBotRemote/approval.sqlite"
        )
        XCTAssertEqual(overrides, [
            "-c", "mcp_servers.remote.command=\"/Users/test/Library/Application Support/EnergyBotRemote/bin/RemoteMCPServer\"",
            "-c", "mcp_servers.remote.args=[\"--stdio\"]",
            "-c", "mcp_servers.remote.env.REMOTE_DB_PATH=\"/Users/test/Library/Application Support/EnergyBotRemote/approval.sqlite\"",
        ])
    }

    func testRemoteServiceConfigurationUsesDedicatedBridgeTimeout() throws {
        let configuration = try RemoteServiceConfiguration.load(environment: [
            "REMOTE_DB_PATH": "/tmp/energybot-approval.sqlite",
            "REMOTE_BRIDGE_TIMEOUT_SECONDS": "1800",
        ])

        XCTAssertEqual(configuration.timeout, ApprovalService.defaultTimeout)
        XCTAssertEqual(configuration.bridgeTimeout, 1800)
    }

    func testCodexThreadConfigPersistsDedicatedServerAndDatabase() throws {
        let config = try XCTUnwrap(RemoteCodexMCPConfiguration.threadConfig(
            serverPath: "/Users/test/Library/Application Support/EnergyBotRemote/bin/RemoteMCPServer",
            databasePath: "/Users/test/Library/Application Support/EnergyBotRemote/approval.sqlite"
        ))
        let data = try JSONSerialization.data(withJSONObject: config)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try XCTUnwrap(object["mcp_servers"] as? [String: Any])
        let remote = try XCTUnwrap(servers["remote"] as? [String: Any])
        XCTAssertEqual(remote["command"] as? String,
                       "/Users/test/Library/Application Support/EnergyBotRemote/bin/RemoteMCPServer")
        XCTAssertEqual(remote["args"] as? [String], ["--stdio"])
        let env = try XCTUnwrap(remote["env"] as? [String: String])
        XCTAssertEqual(env["REMOTE_DB_PATH"],
                       "/Users/test/Library/Application Support/EnergyBotRemote/approval.sqlite")
    }

    func testCodexThreadRouteRegistryMarksOnlyConfiguredThreads() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EnergyBotRoutes-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databasePath = directory.appendingPathComponent("approval.sqlite").path
        let threadID = UUID().uuidString

        XCTAssertFalse(RemoteCodexMCPConfiguration.hasThreadRoute(
            threadID: threadID,
            databasePath: databasePath
        ))
        RemoteCodexMCPConfiguration.registerThreadRoute(
            threadID: threadID,
            databasePath: databasePath
        )
        XCTAssertTrue(RemoteCodexMCPConfiguration.hasThreadRoute(
            threadID: threadID,
            databasePath: databasePath
        ))
        XCTAssertFalse(RemoteCodexMCPConfiguration.hasThreadRoute(
            threadID: UUID().uuidString,
            databasePath: databasePath
        ))
    }

    func testLegacyResumeProcessFailureTriggersMigrationPolicy() {
        XCTAssertTrue(RemoteAgentRunner.shouldMigrateLegacyResumeError(.processFailed("403 Forbidden")))
        XCTAssertFalse(RemoteAgentRunner.shouldMigrateLegacyResumeError(.notCancellable))
    }

    func testCodexCatalogReadsHistorySizeAndExcludesRetiredConversation() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let transcript = fixture.directory.appendingPathComponent("rollout.jsonl")
        XCTAssertTrue(FileManager.default.createFile(atPath: transcript.path, contents: nil))
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.truncate(atOffset: UInt64(RemoteAgentRunner.codexRotationThresholdBytes + 1))
        try handle.close()
        let oldID = UUID().uuidString, successorID = UUID().uuidString
        let data = try JSONSerialization.data(withJSONObject: ["data": [[
            "id": oldID, "cwd": path, "updatedAt": 2.0, "source": "vscode",
            "name": "Large", "path": transcript.path,
        ]]])
        let decoded = try RemoteCLIConversationsReader.decodeCodex(data, knownRemoteIDs: [])
        XCTAssertEqual(decoded.first?.historyBytes, RemoteAgentRunner.codexRotationThresholdBytes + 1)

        let job = RemoteClaudeJob(id: UUID(), prompt: "Rotate", workingDirectory: path,
                                  status: .running, sessionID: oldID, createdAt: Date(), agent: "codex")
        try await fixture.repository.createClaudeJob(job)
        _ = try await fixture.repository.claimNextClaudeJob(startedAt: Date())
        try await fixture.repository.markCodexConversationRotated(
            jobID: job.id, project: path, retiredSessionID: oldID,
            successorSessionID: successorID, at: Date()
        )
        let catalog = RemoteConversationCatalog(
            reader: TestConversationReader(rows: decoded), repository: fixture.repository,
            projects: [RemoteProject(name: "Test", path: path)]
        )
        let visible = try await catalog.list(agent: "codex", project: path)
        XCTAssertTrue(visible.isEmpty)
    }

    func testAgentBridgeCatalogPromotesContinuationForRetiredConversation() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let bridgeRepository = try SQLiteAgentBridgeJobRepository(
            path: fixture.directory.appendingPathComponent("agent-bridge.sqlite").path
        )
        let oldID = UUID().uuidString
        let successorID = UUID().uuidString
        let job = RemoteClaudeJob(
            id: UUID(), prompt: "Rotate", workingDirectory: path, status: .running,
            sessionID: oldID, createdAt: Date(), agent: "codex"
        )
        try await bridgeRepository.createClaudeJob(job)
        _ = try await bridgeRepository.claimNextClaudeJob(startedAt: Date())
        try await bridgeRepository.markCodexConversationRotated(
            jobID: job.id, project: path, retiredSessionID: oldID,
            successorSessionID: successorID, at: Date()
        )
        let catalog = AgentBridgeConversationCatalog(
            reader: TestConversationReader(rows: []),
            repository: bridgeRepository,
            projectRegistry: RemoteProjectRegistry(projects: [RemoteProject(name: "Test", path: path)])
        )
        let visible = try await catalog.list(agent: "codex", project: path)
        XCTAssertEqual(visible.map(\.id), [successorID])
        let validated = try await catalog.validate(agent: "codex", project: path, id: successorID)
        XCTAssertEqual(validated.id, successorID)

        let retiredCatalog = AgentBridgeConversationCatalog(
            reader: TestConversationReader(rows: [
                RemoteConversation(id: oldID, title: "Large visible chat", project: path, updatedAt: 1, busy: false)
            ]),
            repository: bridgeRepository,
            projectRegistry: RemoteProjectRegistry(projects: [RemoteProject(name: "Test", path: path)])
        )
        let validatedRetired = try await retiredCatalog.validate(agent: "codex", project: path, id: oldID)
        XCTAssertEqual(validatedRetired.id, oldID)
    }

    func testClaudeUsesOpenCursorChatNamesAndKeepsUnopenedProjects() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let openPath = fixture.directory.resolvingSymlinksInPath().path
        let otherURL = fixture.directory.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherURL, withIntermediateDirectories: false)
        let otherPath = otherURL.resolvingSymlinksInPath().path
        let openID = UUID().uuidString
        let catalog = RemoteConversationCatalog(
            reader: TestConversationReader(rows: [
                .init(id: openID, title: "artesia-ios-ed", project: openPath, updatedAt: 20, busy: false, open: true),
                .init(id: UUID().uuidString, title: "Closed summary", project: otherPath, updatedAt: 30, busy: false)
            ]),
            repository: fixture.repository,
            projects: [RemoteProject(name: "Static Artesia", path: openPath), RemoteProject(name: "Other", path: otherPath)]
        )

        let choices = try await catalog.projectChoices(agent: "claude")
        XCTAssertEqual(choices, [
            RemoteProjectChoice(name: "artesia-ios-ed", path: openPath, sessionID: openID),
            RemoteProjectChoice(name: "Other", path: otherPath)
        ])

        let openOnly = try await catalog.openClaudeProjectChoices()
        XCTAssertEqual(openOnly, [
            RemoteProjectChoice(name: "artesia-ios-ed", path: openPath, sessionID: openID)
        ])
    }

    func testClaudeOwnerMetadataPrefersStoredSessionTitle() throws {
        let path = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let id = UUID().uuidString
        let merged = try RemoteCLIConversationsReader.mergeClaudeOwners(
            sessions: [.init(id: id, title: "Generated SDK summary", project: path, updatedAt: 42, busy: false)],
            activeRows: [["sessionId": id, "cwd": path, "name": "Cursor chat title", "startedAt": 1_000]],
            projects: [path]
        )
        XCTAssertEqual(merged, [.init(id: id, title: "Generated SDK summary", project: path, updatedAt: 42, busy: false, open: true)])

        let busy = try RemoteCLIConversationsReader.mergeClaudeOwners(
            sessions: merged,
            activeRows: [["sessionId": id, "cwd": path, "name": "Cursor chat title", "status": "busy"]],
            projects: [path]
        )
        XCTAssertTrue(try XCTUnwrap(busy.first).busy)
    }

    func testContinuationPinsRequestedIDAndRejectsForeignID() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let target = RemoteConversation(id: UUID().uuidString, title: "Shown before enqueue", project: path, updatedAt: 10, busy: false)
        let newer = RemoteConversation(id: UUID().uuidString, title: "Newer", project: path, updatedAt: 20, busy: false)
        let catalog = RemoteConversationCatalog(reader: TestConversationReader(rows: [target, newer]),
            repository: fixture.repository, projects: [RemoteProject(name: "Test", path: path)])
        let jobs = RemoteClaudeJobService(repository: fixture.repository, runner: StubClaudeRunner(), workingDirectory: path)
        let app = try await Application.make(.testing)
        configureApprovalHTTPRoutes(app: app, service: fixture.service,
            authorization: ApprovalHTTPAuthorization(token: fixture.token), claudeService: jobs,
            agentRepository: fixture.repository, projects: [RemoteProject(name: "Test", path: path)], conversations: catalog)
        defer { Task { try? await app.asyncShutdown() } }
        let unauth = try await app.sendRequest(.GET, "/api/remote/conversations?agent=codex&project=" + path)
        XCTAssertEqual(unauth.status, .unauthorized)
        var headers = HTTPHeaders(); headers.bearerAuthorization = .init(token: fixture.token); headers.contentType = .json
        func payload(_ id: String, conversation: String = "latest") throws -> ByteBuffer {
            byteBuffer(String(decoding: try JSONEncoder().encode(["prompt":"Continue", "project":path,
                "conversation":conversation, "sessionID":id]), as: UTF8.self))
        }
        let invalid = try await app.sendRequest(.POST, "/codex/jobs", headers: headers,
                                                body: payload(UUID().uuidString, conversation: "existing"))
        XCTAssertEqual(invalid.status, .conflict)
        let before = try await fixture.repository.recentClaudeJobs(limit: 10)
        XCTAssertTrue(before.isEmpty)
        let accepted = try await app.sendRequest(.POST, "/codex/jobs", headers: headers,
                                                 body: payload(target.id, conversation: "existing"))
        XCTAssertEqual(accepted.status, .ok)
        let response = try accepted.content.decode(RemoteClaudeJobResponse.self)
        XCTAssertEqual(response.sessionID, target.id)
    }

    func testBusyConversationDefersWithoutBlockingOtherJobsAndKeepsTargetOnRestart() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let now = Date(), target = UUID().uuidString
        let waiting = RemoteClaudeJob(id: UUID(), prompt: "Continue", workingDirectory: fixture.directory.path,
                                     status: .queued, sessionID: target, createdAt: now, agent: "codex")
        try await fixture.repository.createClaudeJob(waiting)
        _ = try await fixture.repository.claimNextClaudeJob(startedAt: now)
        try await fixture.repository.deferBusyConversation(id: waiting.id, until: now.addingTimeInterval(60))
        let next = RemoteClaudeJob(id: UUID(), prompt: "Other", workingDirectory: fixture.directory.path,
                                  status: .queued, createdAt: now.addingTimeInterval(1))
        try await fixture.repository.createClaudeJob(next)
        let runnable = try await fixture.repository.claimNextClaudeJob(startedAt: now.addingTimeInterval(2))
        XCTAssertEqual(runnable?.id, next.id)
        try await fixture.repository.completeClaudeJob(id: next.id, result: .init(response: "Done", sessionID: nil), completedAt: now)
        let path = await fixture.repository.path
        let reopened = try SQLiteApprovalRepository(path: path)
        try await reopened.requeueInterruptedClaudeJobs()
        let resumed = try await reopened.claimNextClaudeJob(startedAt: now.addingTimeInterval(61))
        XCTAssertEqual(resumed?.id, waiting.id)
        XCTAssertEqual(resumed?.sessionID, target)
    }

    func testClosedCodexChatStartsThroughExecResume() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let id = UUID().uuidString
        let script = fixture.directory.appendingPathComponent("closed-chat-resume")
        let arguments = fixture.directory.appendingPathComponent("resume-arguments")
        try """
        #!/bin/sh
        printf '%s\\n' "$@" > "\(arguments.path)"
        resumed=no
        while [ "$#" -gt 0 ]; do
          if [ "$1" = "resume" ]; then shift; [ "$1" = "\(id)" ] || exit 9; resumed=yes; fi
          if [ "$1" = "--output-last-message" ]; then shift; output="$1"; fi
          shift
        done
        [ "$resumed" = yes ] || exit 8
        printf '%s' 'Closed chat completed' > "$output"
        printf '%s\\n' '{"type":"thread.started","thread_id":"\(id)"}'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let project = RemoteProject(name: "Test", path: path)
        let job = RemoteClaudeJob(id: UUID(), prompt: "Continue", workingDirectory: path,
                                  status: .running, sessionID: id, createdAt: Date(), agent: "codex")
        let catalog = RemoteConversationCatalog(reader: TestConversationReader(rows: [
            .init(id: id, title: "Closed", project: path, updatedAt: 1, busy: false)
        ]), repository: fixture.repository, projects: [project])
        let runner = RemoteAgentRunner(
            claude: ClaudeCLIRunner(executablePath: script.path), codexPath: script.path,
            projects: [project], conversations: catalog, repository: fixture.repository
        )

        let result = try await runner.run(job: job)

        XCTAssertEqual(result, .init(response: "Closed chat completed", sessionID: id))
        let invoked = try String(contentsOf: arguments, encoding: .utf8)
        XCTAssertTrue(invoked.contains("exec\n"))
        XCTAssertTrue(invoked.contains("resume\n\(id)\n"))
        XCTAssertFalse(invoked.contains("queue\n"))
    }

    func testEnergyBotRunnerCreatesCodexVisibleThreads() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let script = fixture.directory.appendingPathComponent("visible-thread")
        let arguments = fixture.directory.appendingPathComponent("visible-thread-arguments")
        let id = UUID().uuidString
        try """
        #!/bin/sh
        printf '%s\\n' "$@" > "\(arguments.path)"
        while [ "$#" -gt 0 ]; do
          if [ "$1" = "--output-last-message" ]; then shift; output="$1"; fi
          shift
        done
        printf '%s' 'Visible thread completed' > "$output"
        printf '%s\\n' '{"type":"thread.started","thread_id":"\(id)"}'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let project = RemoteProject(name: "Test", path: path)
        let job = RemoteClaudeJob(id: UUID(), prompt: "Create visible chat", workingDirectory: path,
                                  status: .running, createdAt: Date(), agent: "codex")
        let runner = RemoteAgentRunner(
            claude: ClaudeCLIRunner(executablePath: script.path), codexPath: script.path,
            projects: [project], newThreadSource: "cli"
        )

        let result = try await runner.run(job: job)

        XCTAssertEqual(result, .init(response: "Visible thread completed", sessionID: id))
        let invoked = try String(contentsOf: arguments, encoding: .utf8)
        XCTAssertTrue(invoked.contains("--thread-source\ncli\n"), invoked)
        XCTAssertFalse(invoked.contains("--thread-source\nremote\n"))
    }

    func testResumedRunnerUsesPinnedSessionAndRejectsBusyOwner() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let id = UUID().uuidString
        let script = fixture.directory.appendingPathComponent("queue-probe")
        let queueCount = fixture.directory.appendingPathComponent("queue-count")
        let jobID = UUID()
        try """
        #!/bin/sh
        case "$1" in
          exec)
            printf '%s' 'thread already has an active writer'
            exit 1
            ;;
          queue)
            printf x >> "\(queueCount.path)"
            exit 0
            ;;
          app-server)
            count=0
            while IFS= read -r line; do
              count=$((count + 1))
              case "$count" in
                1)
                  printf '%s\\n' '{"id":1,"result":{}}'
                  ;;
                3)
                  printf '%s\\n' '{"id":2,"result":{"data":[{"id":"newer","status":"completed","itemsView":"summary","items":[]}],"nextCursor":"older"}}'
                  ;;
                4)
                  (sleep 1; printf '%s\\n' '{"id":3,"result":{"data":[{"id":"turn","status":"completed","itemsView":"summary","items":[{"id":"user","type":"userMessage","content":[{"type":"text","text":"Remote task ID: \(jobID.uuidString)"}]},{"id":"agent","type":"agentMessage","text":"Retained"}]}],"nextCursor":null}}') &
                  response_pid=$!
                  ;;
              esac
            done
            if [ -n "${response_pid:-}" ]; then kill "$response_pid" 2>/dev/null || true; fi
            exit 0
            ;;
        esac
        exit 8
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let project = RemoteProject(name: "Test", path: path)
        let job = RemoteClaudeJob(id: jobID, prompt: "Continue", workingDirectory: path,
                                 status: .running, sessionID: id, createdAt: Date(), agent: "codex")
        let result = try await RemoteCodexQueueRunner(
            codexPath: script.path, repository: fixture.repository,
            timeout: 5, pollInterval: 0.01
        ).run(job: job, directory: path, prompt: RemoteAgentRunner.codexPrompt(job: job, directory: path))
        XCTAssertEqual(result.sessionID, id)
        XCTAssertEqual(result.response, "Retained")
        XCTAssertEqual(try String(contentsOf: queueCount, encoding: .utf8), "x")

        let catalog = RemoteConversationCatalog(reader: TestConversationReader(rows: [
            .init(id: id, title: "Existing", project: path, updatedAt: 1, busy: true)
        ]), repository: fixture.repository, projects: [project])
        let runner = RemoteAgentRunner(claude: ClaudeCLIRunner(executablePath: script.path), codexPath: script.path,
                                       projects: [project], conversations: catalog, repository: fixture.repository)
        do {
            _ = try await runner.run(job: job)
            XCTFail("Busy owner must defer")
        } catch RemoteConversationError.busy {}

        let availableCatalog = RemoteConversationCatalog(reader: TestConversationReader(rows: [
            .init(id: id, title: "Existing", project: path, updatedAt: 1, busy: false)
        ]), repository: fixture.repository, projects: [project])
        let fallbackRunner = RemoteAgentRunner(
            claude: ClaudeCLIRunner(executablePath: script.path), codexPath: script.path,
            projects: [project], conversations: availableCatalog, repository: fixture.repository
        )
        let fallback = try await fallbackRunner.run(job: job)
        XCTAssertEqual(fallback, .init(response: "Retained", sessionID: id))
        XCTAssertEqual(try String(contentsOf: queueCount, encoding: .utf8), "xx")
    }

    func testQueueRunnerPersistsEnergyBotRouteBeforeEnqueueingOpenChat() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let id = UUID().uuidString
        let jobID = UUID()
        let script = fixture.directory.appendingPathComponent("route-before-queue")
        let invocationCount = fixture.directory.appendingPathComponent("app-server-count")
        let routeRequest = fixture.directory.appendingPathComponent("route-request")
        let queueCount = fixture.directory.appendingPathComponent("queue-count")
        try """
        #!/bin/sh
        case "$1" in
          queue)
            printf x >> "\(queueCount.path)"
            exit 0
            ;;
          app-server)
            count=0
            if [ -f "\(invocationCount.path)" ]; then count=$(cat "\(invocationCount.path)"); fi
            count=$((count + 1))
            printf '%s' "$count" > "\(invocationCount.path)"
            line_count=0
            while IFS= read -r line; do
              line_count=$((line_count + 1))
              if [ "$count" -eq 1 ]; then
                case "$line_count" in
                  1) printf '%s\\n' '{"id":1,"result":{}}' ;;
                  3)
                    printf '%s' "$line" > "\(routeRequest.path)"
                    printf '%s\\n' '{"id":2,"result":{}}'
                    ;;
                esac
              else
                case "$line_count" in
                  1) printf '%s\\n' '{"id":1,"result":{}}' ;;
                  3) printf '%s\\n' '{"id":2,"result":{"data":[{"id":"turn","status":"completed","items":[{"type":"userMessage","content":[{"type":"text","text":"Remote task ID: \(jobID.uuidString)"}]},{"type":"agentMessage","text":"Retained"}]}],"nextCursor":null}}' ;;
                esac
              fi
            done
            exit 0
            ;;
        esac
        exit 8
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let job = RemoteClaudeJob(id: jobID, prompt: "Continue", workingDirectory: path,
                                  status: .running, sessionID: id, createdAt: Date(), agent: "codex")

        let result = try await RemoteCodexQueueRunner(
            codexPath: script.path,
            mcpServerPath: "/Users/test/Library/Application Support/EnergyBotRemote/bin/RemoteMCPServer",
            mcpDatabasePath: "/Users/test/Library/Application Support/EnergyBotRemote/approval.sqlite",
            repository: fixture.repository,
            timeout: 5,
            pollInterval: 0.01
        ).run(job: job, directory: path, prompt: RemoteAgentRunner.codexPrompt(job: job, directory: path))

        XCTAssertEqual(result, .init(response: "Retained", sessionID: id))
        XCTAssertEqual(try String(contentsOf: queueCount, encoding: .utf8), "x")
        XCTAssertEqual(try String(contentsOf: invocationCount, encoding: .utf8), "2")
        let request = try String(contentsOf: routeRequest, encoding: .utf8)
        XCTAssertTrue(request.contains("thread") && request.contains("resume"), request)
        XCTAssertTrue(request.contains("EnergyBotRemote"), request)
        XCTAssertTrue(request.contains("REMOTE_DB_PATH"), request)
    }

    func testQueueRunnerDefersLegacyOpenChatInsteadOfQueueingToGlobalRemote() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let script = fixture.directory.appendingPathComponent("route-busy")
        let queueCount = fixture.directory.appendingPathComponent("queue-count")
        try """
        #!/bin/sh
        case "$1" in
          queue)
            printf x >> "\(queueCount.path)"
            exit 0
            ;;
          app-server)
            line_count=0
            while IFS= read -r line; do
              line_count=$((line_count + 1))
              case "$line_count" in
                1) printf '%s\\n' '{"id":1,"result":{}}' ;;
                3) printf '%s\\n' '{"id":2,"error":{"message":"thread already has an active writer"}}' ;;
              esac
            done
            exit 0
            ;;
        esac
        exit 8
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let job = RemoteClaudeJob(id: UUID(), prompt: "Continue", workingDirectory: path,
                                  status: .running, sessionID: UUID().uuidString,
                                  createdAt: Date(), agent: "codex")

        do {
            _ = try await RemoteCodexQueueRunner(
                codexPath: script.path,
                mcpServerPath: "/Users/test/Library/Application Support/EnergyBotRemote/bin/RemoteMCPServer",
                mcpDatabasePath: "/Users/test/Library/Application Support/EnergyBotRemote/approval.sqlite",
                repository: fixture.repository,
                timeout: 1,
                pollInterval: 0.01
            ).run(job: job, directory: path, prompt: "Continue")
            XCTFail("An active legacy writer must defer instead of queueing")
        } catch RemoteConversationError.busy {
            XCTAssertFalse(FileManager.default.fileExists(atPath: queueCount.path))
        }
    }

    func testCodexRunnerWaitsForTransientInterruptedTurnToComplete() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let id = UUID().uuidString
        let jobID = UUID()
        let script = fixture.directory.appendingPathComponent("queue-transient-interrupted")
        let pollCount = fixture.directory.appendingPathComponent("poll-count")
        try """
        #!/bin/sh
        case "$1" in
          queue)
            exit 0
            ;;
          app-server)
            polls=0
            if [ -f "\(pollCount.path)" ]; then polls=$(cat "\(pollCount.path)"); fi
            polls=$((polls + 1))
            printf '%s' "$polls" > "\(pollCount.path)"
            count=0
            while IFS= read -r line; do
              count=$((count + 1))
              case "$count" in
                1)
                  printf '%s\n' '{"id":1,"result":{}}'
                  ;;
                3)
                  if [ "$polls" -eq 1 ]; then
                    status=interrupted
                    agent=''
                  else
                    status=completed
                    agent=',{"type":"agentMessage","text":"Finished after polling"}'
                  fi
                  printf '%s\n' '{"id":2,"result":{"data":[{"id":"turn","status":"'"$status"'","error":null,"items":[{"type":"userMessage","content":[{"type":"text","text":"Remote task ID: \(jobID.uuidString)"}]}'"$agent"']}],"nextCursor":null}}'
                  ;;
              esac
            done
            exit 0
            ;;
        esac
        exit 8
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let job = RemoteClaudeJob(id: jobID, prompt: "Continue", workingDirectory: path,
                                  status: .running, sessionID: id, createdAt: Date(), agent: "codex")

        let result = try await RemoteCodexQueueRunner(
            codexPath: script.path, repository: fixture.repository,
            timeout: 2, pollInterval: 0.01
        ).run(job: job, directory: path, prompt: RemoteAgentRunner.codexPrompt(job: job, directory: path))

        XCTAssertEqual(result, .init(response: "Finished after polling", sessionID: id))
        XCTAssertEqual(try String(contentsOf: pollCount, encoding: .utf8), "2")
    }

    func testOversizedCodexConversationRotatesThroughSummaryAndRetiresOldChat() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let oldID = UUID().uuidString, newID = UUID().uuidString, jobID = UUID()
        let script = fixture.directory.appendingPathComponent("rotation-probe")
        let queueArguments = fixture.directory.appendingPathComponent("queue-arguments")
        let newPrompt = fixture.directory.appendingPathComponent("new-prompt")
        try """
        #!/bin/sh
        case "$1" in
          queue)
            printf '%s\\n' "$@" > "\(queueArguments.path)"
            exit 0
            ;;
          app-server)
            count=0
            while IFS= read -r line; do
              count=$((count + 1))
              case "$count" in
                1) printf '%s\\n' '{"id":1,"result":{}}' ;;
                3) printf '%s\\n' '{"id":2,"result":{"data":[{"id":"summary","status":"completed","itemsView":"summary","items":[{"type":"userMessage","content":[{"type":"text","text":"Remote task ID: \(jobID.uuidString)"}]},{"type":"agentMessage","text":"CURRENT IMPORTANT SUMMARY"}]}],"nextCursor":null}}' ;;
              esac
            done
            exit 0
            ;;
          exec)
            output=''
            prompt=''
            while [ "$#" -gt 0 ]; do
              if [ "$1" = '--output-last-message' ]; then shift; output="$1"; fi
              prompt="$1"
              shift
            done
            case "$prompt" in
              *"persisted history exceeded 25 MiB"*)
                printf '%s' 'CURRENT IMPORTANT SUMMARY' > "$output"
                printf '%s\\n' '{"type":"thread.started","thread_id":"\(oldID)"}'
                ;;
              *)
                printf '%s' "$prompt" > "\(newPrompt.path)"
                printf '%s' 'Rotated answer' > "$output"
                printf '%s\\n' '{"type":"thread.started","thread_id":"\(newID)"}'
                ;;
            esac
            exit 0
            ;;
        esac
        exit 8
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let project = RemoteProject(name: "Test", path: path)
        let job = RemoteClaudeJob(id: jobID, prompt: "Do the current task", workingDirectory: path,
                                  status: .queued, sessionID: oldID, createdAt: Date(), agent: "codex",
                                  automaticRotation: true)
        try await fixture.repository.createClaudeJob(job)
        let claimed = try await fixture.repository.claimNextClaudeJob(startedAt: Date())
        let running = try XCTUnwrap(claimed)
        let catalog = RemoteConversationCatalog(
            reader: TestConversationReader(rows: [
                .init(id: oldID, title: "Large", project: path, updatedAt: 1, busy: false,
                      historyBytes: RemoteAgentRunner.codexRotationThresholdBytes + 1)
            ]),
            repository: fixture.repository,
            projects: [project]
        )
        let runner = RemoteAgentRunner(
            claude: ClaudeCLIRunner(executablePath: script.path), codexPath: script.path,
            projects: [project], conversations: catalog, repository: fixture.repository
        )
        let result = try await runner.run(job: running)
        XCTAssertEqual(result, .init(response: "Rotated answer", sessionID: newID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueArguments.path))
        let prompt = try String(contentsOf: newPrompt, encoding: .utf8)
        XCTAssertTrue(prompt.contains("CURRENT IMPORTANT SUMMARY"))
        XCTAssertTrue(prompt.contains("Do the current task"))
        let persisted = try await fixture.repository.claudeJob(id: jobID)
        let retired = try await fixture.repository.retiredConversationSessionIDs(agent: "codex", project: path)
        XCTAssertEqual(persisted?.sessionID, newID)
        XCTAssertEqual(retired, [oldID])
    }

    func testEnergyBotRotatesHiddenContinuationWithoutWaitingForQueueOwner() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let oldID = UUID().uuidString, newID = UUID().uuidString, jobID = UUID()
        let script = fixture.directory.appendingPathComponent("hidden-continuation-probe")
        let promptLog = fixture.directory.appendingPathComponent("hidden-continuation-prompts")
        try """
        #!/bin/sh
        case "$1" in
          queue) exit 9 ;;
          exec)
            output=''
            prompt=''
            while [ "$#" -gt 0 ]; do
              if [ "$1" = '--output-last-message' ]; then shift; output="$1"; fi
              prompt="$1"
              shift
            done
            printf '%s\\n' "$prompt" >> "\(promptLog.path)"
            case "$prompt" in
              *"persisted history exceeded 25 MiB"*)
                printf '%s' 'CURRENT IMPORTANT SUMMARY' > "$output"
                printf '%s\\n' '{"type":"thread.started","thread_id":"\(oldID)"}'
                ;;
              *)
                printf '%s' 'Rotated answer' > "$output"
                printf '%s\\n' '{"type":"thread.started","thread_id":"\(newID)"}'
                ;;
            esac
            exit 0
            ;;
        esac
        exit 8
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let project = RemoteProject(name: "Test", path: path)
        let job = RemoteClaudeJob(id: jobID, prompt: "Do the current task", workingDirectory: path,
                                  status: .queued, sessionID: oldID, createdAt: Date(), agent: "codex",
                                  automaticRotation: true)
        try await fixture.repository.createClaudeJob(job)
        let claimed = try await fixture.repository.claimNextClaudeJob(startedAt: Date())
        let running = try XCTUnwrap(claimed)
        let catalog = RemoteConversationCatalog(
            reader: TestConversationReader(rows: [
                .init(id: oldID, title: "Продолжение чата", project: path, updatedAt: 1, busy: false,
                      open: false, historyBytes: RemoteAgentRunner.codexRotationThresholdBytes + 1)
            ]),
            repository: fixture.repository,
            projects: [project]
        )
        let runner = RemoteAgentRunner(
            claude: ClaudeCLIRunner(executablePath: script.path), codexPath: script.path,
            projects: [project], conversations: catalog, repository: fixture.repository,
            newThreadSource: "cli"
        )

        let result = try await runner.run(job: running)

        XCTAssertEqual(result, .init(response: "Rotated answer", sessionID: newID))
        let prompts = try String(contentsOf: promptLog, encoding: .utf8)
        XCTAssertTrue(prompts.contains("persisted history exceeded 25 MiB"))
        XCTAssertTrue(prompts.contains("Do the current task"))
        let retired = try await fixture.repository.retiredConversationSessionIDs(agent: "codex", project: path)
        XCTAssertEqual(retired, [oldID])
    }

    func testDispatchedCodexJobResumesCollectionAfterRestartWithoutReplay() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let now = Date()
        let dispatched = RemoteClaudeJob(
            id: UUID(), prompt: "Queued", workingDirectory: fixture.directory.path,
            status: .queued, sessionID: UUID().uuidString, createdAt: now, agent: "codex"
        )
        try await fixture.repository.createClaudeJob(dispatched)
        _ = try await fixture.repository.claimNextClaudeJob(startedAt: now)
        try await fixture.repository.markCodexMessageQueued(id: dispatched.id, at: now)
        try await fixture.repository.requeueInterruptedClaudeJobs()
        let resumed = try await fixture.repository.claimNextClaudeJob(startedAt: now.addingTimeInterval(1))
        XCTAssertEqual(resumed?.id, dispatched.id)
        XCTAssertNotNil(resumed?.messageQueuedAt)

        try await fixture.repository.failClaudeJob(
            id: dispatched.id, message: "test cleanup", completedAt: now.addingTimeInterval(1)
        )
        let unsafe = RemoteClaudeJob(
            id: UUID(), prompt: "Legacy exec", workingDirectory: fixture.directory.path,
            status: .queued, sessionID: UUID().uuidString, createdAt: now.addingTimeInterval(2), agent: "codex"
        )
        try await fixture.repository.createClaudeJob(unsafe)
        _ = try await fixture.repository.claimNextClaudeJob(startedAt: now.addingTimeInterval(2))
        try await fixture.repository.requeueInterruptedClaudeJobs()
        let interrupted = try await fixture.repository.claudeJob(id: unsafe.id)
        XCTAssertEqual(interrupted?.status, .failed)
    }

    func testChannelDefaultsAndExplicitCommands() {
        XCTAssertTrue(RemoteModePolicy.enabled(channel: .web, prompt: "Build"))
        XCTAssertFalse(RemoteModePolicy.enabled(channel: .desktop, prompt: "Build"))
        XCTAssertTrue(RemoteModePolicy.enabled(channel: .desktop, prompt: "Я УШЁЛ!"))
        XCTAssertFalse(RemoteModePolicy.enabled(channel: .web, prompt: "Я здесь."))
        XCTAssertTrue(RemoteModePolicy.enabled(channel: .desktop, prompt: "/remote-start"))
        XCTAssertFalse(RemoteModePolicy.enabled(channel: .web, prompt: "/remote-stop"))
        XCTAssertFalse(RemoteModePolicy.enabled(channel: .desktop, prompt: "В тексте написано Я ушёл"))
    }

    func testWebModeAndJobAreAtomicAndDoNotAffectOtherAgent() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        try await fixture.repository.setRemoteMode(agent: "claude", enabled: false)
        try await fixture.repository.setRemoteMode(agent: "codex", enabled: false)
        let job = RemoteClaudeJob(id: UUID(), prompt: "Web", workingDirectory: fixture.directory.path,
                                 status: .queued, createdAt: Date(), agent: "codex")
        try await fixture.repository.createWebJob(job, remoteEnabled: true)
        var modes = try await fixture.repository.remoteModes()
        XCTAssertEqual(modes.first { $0.agent == "codex" }?.enabled, true)
        XCTAssertEqual(modes.first { $0.agent == "claude" }?.enabled, false)
        try await fixture.repository.setRemoteMode(agent: "codex", enabled: false)
        do {
            try await fixture.repository.createWebJob(job, remoteEnabled: true)
            XCTFail("Duplicate insert must fail and roll back the mode write")
        } catch {}
        modes = try await fixture.repository.remoteModes()
        XCTAssertEqual(modes.first { $0.agent == "codex" }?.enabled, false)
        let queued = try await fixture.repository.claudeJob(id: job.id)
        XCTAssertEqual(queued?.status, .queued)
        _ = try await fixture.repository.claimNextClaudeJob(startedAt: Date())
        modes = try await fixture.repository.remoteModes()
        XCTAssertEqual(modes.first { $0.agent == "codex" }?.enabled, false,
                       "A queued worker must not override a newer desktop message")
    }

    func testClaudeWebMessageEnablesModeAndExplicitStopWins() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        try await fixture.repository.setRemoteMode(agent: "codex", enabled: false)
        try await fixture.repository.setRemoteMode(agent: "claude", enabled: false)
        let jobs = RemoteClaudeJobService(repository: fixture.repository, runner: StubClaudeRunner(),
                                         workingDirectory: fixture.directory.path)
        let app = try await Application.make(.testing)
        configureApprovalHTTPRoutes(app: app, service: fixture.service,
                                    authorization: ApprovalHTTPAuthorization(token: fixture.token),
                                    claudeService: jobs, agentRepository: fixture.repository)
        defer { Task { try? await app.asyncShutdown() } }
        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: fixture.token)
        _ = try await app.sendRequest(.GET, "/claude", headers: headers)
        _ = try await app.sendRequest(.GET, "/claude/jobs", headers: headers)
        var modes = try await fixture.repository.remoteModes()
        XCTAssertEqual(modes.first { $0.agent == "claude" }?.enabled, false)
        headers.contentType = .json
        let accepted = try await app.sendRequest(.POST, "/claude/jobs", headers: headers,
                                                body: byteBuffer(#"{"prompt":"Test"}"#))
        XCTAssertEqual(accepted.status, .ok)
        modes = try await fixture.repository.remoteModes()
        XCTAssertEqual(modes.first { $0.agent == "claude" }?.enabled, true)
        XCTAssertEqual(modes.first { $0.agent == "codex" }?.enabled, false)
        let stopped = try await app.sendRequest(.POST, "/claude/jobs", headers: headers,
                                               body: byteBuffer(#"{"prompt":"Я здесь"}"#))
        XCTAssertEqual(stopped.status, .ok)
        modes = try await fixture.repository.remoteModes()
        XCTAssertEqual(modes.first { $0.agent == "claude" }?.enabled, false)
    }

    func testBothWebRunnersMarkChildChannel() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let claudeScript = fixture.directory.appendingPathComponent("claude-probe")
        try """
        #!/bin/sh
        for argument in "$@"; do last="$argument"; done
        case "$last" in
          *"Remote mode for Claude was enabled atomically"*"User request:"*) ;;
          *) exit 12 ;;
        esac
        printf '{"result":"%s"}' "$REMOTE_MESSAGE_CHANNEL"
        """.write(to: claudeScript, atomically: true, encoding: .utf8)
        let codexScript = fixture.directory.appendingPathComponent("codex-probe")
        try """
        #!/bin/sh
        while [ "$#" -gt 0 ]; do
            if [ "$1" = "--output-last-message" ]; then shift; output="$1"; break; fi
            shift
        done
        printf '%s' "$REMOTE_MESSAGE_CHANNEL" > "$output"
        printf '{"type":"thread.started","thread_id":"00000000-0000-0000-0000-000000000001"}\\n'
        """.write(to: codexScript, atomically: true, encoding: .utf8)
        for path in [claudeScript, codexScript] {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        }
        let runner = RemoteAgentRunner(claude: ClaudeCLIRunner(executablePath: claudeScript.path),
                                       codexPath: codexScript.path,
                                       projects: [RemoteProject(name: "Test", path: fixture.directory.path)])
        for agent in ["claude", "codex"] {
            let job = RemoteClaudeJob(id: UUID(), prompt: "Probe", workingDirectory: fixture.directory.path,
                                      status: .running, createdAt: Date(), agent: agent)
            let result = try await runner.run(job: job)
            XCTAssertEqual(result.response, "web")
        }
    }

    func testUsageParsersPreserveMissingValuesAndExcludeLocalAnalytics() throws {
        let report = try RemoteCLIUsageReader.codexText(Data(#"{"rateLimits":{"primary":{"usedPercent":0,"windowDurationMins":300},"secondary":{"windowDurationMins":10080}},"rateLimitsByLimitId":{}}"#.utf8))
        XCTAssertTrue(report.contains("осталось 100%"))
        XCTAssertFalse(report.contains("7 дней"))
        XCTAssertThrowsError(try RemoteCLIUsageReader.codexText(Data(#"{"rateLimits":null}"#.utf8)))
        let claude = try RemoteCLIUsageReader.claudeText("Current session: 9% used · resets Nov 2 at 1:09pm (Europe/Moscow)\nCurrent week (all models): 27% used · resets Nov 7 at 8:59am (Europe/Moscow)\nTop skills: private local history")
        XCTAssertTrue(claude.contains("осталось 91%"))
        XCTAssertTrue(claude.contains("осталось 73%"))
        XCTAssertFalse(claude.contains("private local history"))
        XCTAssertThrowsError(try RemoteCLIUsageReader.claudeText("Not logged in"))
    }

    func testUsageExtractsFiveHourAndWeeklyRemainingPercentIndependently() throws {
        let codexData = Data(#"{"rateLimits":{"primary":{"usedPercent":20,"windowDurationMins":300},"secondary":{"usedPercent":100,"windowDurationMins":10080}},"rateLimitsByLimitId":{}}"#.utf8)
        XCTAssertEqual(RemoteCLIUsageReader.codexFiveHourRemainingPercent(codexData), 80)
        XCTAssertEqual(RemoteCLIUsageReader.codexWeeklyRemainingPercent(codexData), 0)

        let claudeText = "Current session: 9% used · resets Nov 2 at 1:09pm (Europe/Moscow)\nCurrent week (all models): 27% used · resets Nov 7 at 8:59am (Europe/Moscow)"
        XCTAssertEqual(RemoteCLIUsageReader.claudeFiveHourRemainingPercent(claudeText), 91)
        XCTAssertEqual(RemoteCLIUsageReader.claudeWeeklyRemainingPercent(claudeText), 73)
    }

    func testCodexRawHistoryExporterReadsStoredTurnsInChronologicalOrderAcrossPages() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let script = fixture.directory.appendingPathComponent("app-server-probe")
        try """
        #!/bin/sh
        case "$1" in
          app-server)
            count=0
            while IFS= read -r line; do
              count=$((count + 1))
              case "$count" in
                1)
                  printf '%s\\n' '{"id":1,"result":{}}'
                  ;;
                3)
                  printf '%s\\n' '{"id":2,"result":{"data":[{"id":"turn2","status":"completed","items":[{"type":"userMessage","content":[{"type":"text","text":"Второй вопрос"}]},{"type":"agentMessage","text":"Второй ответ"}]}],"nextCursor":"p2"}}'
                  ;;
                4)
                  printf '%s\\n' '{"id":3,"result":{"data":[{"id":"turn1","status":"completed","items":[{"type":"userMessage","content":[{"type":"text","text":"Привет"}]},{"type":"agentMessage","text":"Привет! Чем помочь?"}]}],"nextCursor":null}}'
                  ;;
              esac
            done
            exit 0
            ;;
        esac
        exit 8
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let text = try CodexRawHistoryExporter.export(executable: script.path, directory: path, threadID: UUID().uuidString)
        XCTAssertEqual(
            text,
            "User: Привет\n\nAssistant: Привет! Чем помочь?\n\nUser: Второй вопрос\n\nAssistant: Второй ответ"
        )
    }

    func testCodexAuthSwitcherBacksUpAndRestoresTheSubscriptionAuthFile() throws {
        let codexHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexAuthSwitcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: codexHome) }

        let subscriptionAuth = #"{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":"secret-refresh-token"}"#
        try subscriptionAuth.write(to: codexHome.appendingPathComponent("auth.json"), atomically: true, encoding: .utf8)

        // Fake `codex` binary: `login --with-api-key` reads the key from stdin and writes
        // $CODEX_HOME/auth.json the same way the real CLI does, so the switcher's own
        // backup/restore logic is exercised exactly as it runs against the real tool.
        let script = codexHome.appendingPathComponent("fake-codex")
        try """
        #!/bin/sh
        if [ "$1" = "login" ] && [ "$2" = "--with-api-key" ]; then
          key=$(cat)
          printf '{"auth_mode":"apikey","OPENAI_API_KEY":"%s"}' "$key" > "$CODEX_HOME/auth.json"
          exit 0
        fi
        exit 1
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        // The bridge must not kill arbitrary Codex processes.  If an operator
        // supplies an explicit executable hook, it is invoked after each auth
        // transition and inherits the bridge process environment.
        let restartMarker = codexHome.appendingPathComponent("restart-hook.log")
        let restartHook = codexHome.appendingPathComponent("restart-hook")
        let markerPath = restartMarker.path.replacingOccurrences(of: "'", with: "'\\''")
        try """
        #!/bin/sh
        printf 'restart\\n' >> '\(markerPath)'
        """.write(to: restartHook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restartHook.path)

        XCTAssertEqual(CodexAuthSwitcher.currentMode(codexHomePath: codexHome.path), .chatgpt)

        let afterSwitch = try CodexAuthSwitcher.switchToAPIKey(
            codexExecutablePath: script.path,
            codexHomePath: codexHome.path,
            apiKey: "sk-test-key",
            restartCommandPath: restartHook.path
        )
        XCTAssertEqual(afterSwitch, .apikey)
        XCTAssertEqual(CodexAuthSwitcher.currentMode(codexHomePath: codexHome.path), .apikey)
        XCTAssertEqual(try String(contentsOf: restartMarker, encoding: .utf8), "restart\n")
        let backupContents = try String(contentsOfFile: codexHome.appendingPathComponent("auth.json.chatgpt-backup").path, encoding: .utf8)
        XCTAssertTrue(backupContents.contains("secret-refresh-token"))

        // A second switch to the API key must not clobber the backed-up subscription
        // tokens with a copy of the API-key auth it's about to overwrite anyway.
        _ = try CodexAuthSwitcher.switchToAPIKey(
            codexExecutablePath: script.path,
            codexHomePath: codexHome.path,
            apiKey: "sk-test-key-2",
            restartCommandPath: restartHook.path
        )
        XCTAssertEqual(try String(contentsOf: restartMarker, encoding: .utf8), "restart\nrestart\n")
        let backupAfterSecondSwitch = try String(contentsOfFile: codexHome.appendingPathComponent("auth.json.chatgpt-backup").path, encoding: .utf8)
        XCTAssertTrue(backupAfterSecondSwitch.contains("secret-refresh-token"))

        let afterRestore = try CodexAuthSwitcher.switchToChatGPT(
            codexHomePath: codexHome.path,
            restartCommandPath: restartHook.path
        )
        XCTAssertEqual(afterRestore, .chatgpt)
        XCTAssertEqual(try String(contentsOf: restartMarker, encoding: .utf8), "restart\nrestart\nrestart\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: codexHome.appendingPathComponent("auth.json.chatgpt-backup").path))
        let restoredContents = try String(contentsOfFile: codexHome.appendingPathComponent("auth.json").path, encoding: .utf8)
        XCTAssertTrue(restoredContents.contains("secret-refresh-token"))

        // Idempotent: switching back again with no backup present is a no-op, not an error.
        let secondRestore = try CodexAuthSwitcher.switchToChatGPT(codexHomePath: codexHome.path)
        XCTAssertEqual(secondRestore, .chatgpt)
    }

    func testUsageReturnsPersistedAnswerWithoutQueueOrAgentMode() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let reader = TestUsageReader()
        let usage = RemoteUsageService(reader: reader)
        let app = try await Application.make(.testing)
        configureApprovalHTTPRoutes(app: app, service: fixture.service,
                                    authorization: ApprovalHTTPAuthorization(token: fixture.token),
                                    agentRepository: fixture.repository, usage: usage)
        defer { Task { try? await app.asyncShutdown() } }
        let unauthorized = try await app.sendRequest(.POST, "/codex/usage")
        XCTAssertEqual(unauthorized.status, .forbidden)
        let initialCalls = await reader.calls
        XCTAssertEqual(initialCalls, 0)
        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: fixture.token)
        let first = try await app.sendRequest(.POST, "/codex/usage", headers: headers)
        XCTAssertEqual(first.status, .ok)
        let second = try await app.sendRequest(.POST, "/codex/usage", headers: headers)
        XCTAssertEqual(second.status, .ok)
        let firstJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(first.body.readableBytesView)) as? [String: Any])
        let secondJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(second.body.readableBytesView)) as? [String: Any])
        XCTAssertEqual(firstJSON["id"] as? String, secondJSON["id"] as? String)
        XCTAssertEqual(firstJSON["createdAt"] as? String, secondJSON["createdAt"] as? String)
        let calls = await reader.calls
        XCTAssertEqual(calls, 1)
        let jobs = try await fixture.repository.recentClaudeJobs(limit: 10)
        XCTAssertEqual(jobs.count, 1)
        XCTAssertTrue(jobs.allSatisfy { $0.status == .completed && $0.agent == "codex" && $0.response?.contains("fixture usage") == true })
        let next = try await fixture.repository.claimNextClaudeJob(startedAt: Date())
        XCTAssertNil(next)
    }

    func testUsageInvalidationDoesNotReuseSnapshotAfterAuthChange() async throws {
        let reader = TestUsageReader()
        let usage = RemoteUsageService(reader: reader)

        _ = try await usage.report(agent: "codex")
        let callsAfterFirstReport = await reader.calls
        XCTAssertEqual(callsAfterFirstReport, 1)

        await usage.invalidate(agent: "codex")
        _ = try await usage.report(agent: "codex")
        let callsAfterInvalidation = await reader.calls
        XCTAssertEqual(callsAfterInvalidation, 2)
    }

    func testUsageSnapshotInsertIsIdempotentUnderConcurrency() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let now = Date()
        let snapshot = RemoteClaudeJob(id: UUID(), prompt: "Usage", workingDirectory: "",
                                      status: .completed, response: "snapshot", createdAt: now, agent: "codex")
        async let first = fixture.repository.saveUsageJobIfAbsent(snapshot)
        async let second = fixture.repository.saveUsageJobIfAbsent(snapshot)
        let results = try await (first, second)
        XCTAssertEqual(results.0, results.1)
        let jobs = try await fixture.repository.recentClaudeJobs(limit: 10)
        XCTAssertEqual(jobs.count, 1)
        let fresh = RemoteClaudeJob(id: UUID(), prompt: "Usage", workingDirectory: "",
                                   status: .completed, response: "new snapshot", createdAt: now, agent: "codex")
        _ = try await fixture.repository.saveUsageJobIfAbsent(fresh)
        let refreshed = try await fixture.repository.recentClaudeJobs(limit: 10)
        XCTAssertEqual(refreshed.count, 2)
    }

    func testCodexInitializeAcceptsObjectExperimentalCapabilities() throws {
        let raw = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","clientInfo":{"name":"codex","version":"test"},"capabilities":{"experimental":{"extension":{},"known":"value"},"roots":{"listChanged":true}}}}"#.utf8)
        let normalized = RemoteMCPTransport.normalizeInitialize(raw)
        let message = try XCTUnwrap(JSONSerialization.jsonObject(with: normalized) as? [String: Any])
        let params = try XCTUnwrap(message["params"] as? [String: Any])
        let decoded = try JSONDecoder().decode(Initialize.Parameters.self,
                                              from: JSONSerialization.data(withJSONObject: params))
        XCTAssertEqual(decoded.capabilities.experimental, ["known": "value"])
        XCTAssertEqual(decoded.capabilities.roots?.listChanged, true)
        let toolRequest = Data(#"{"method":"tools/call","params":{"name":"ask_user","arguments":{"question":"Original"}}}"#.utf8)
        XCTAssertEqual(RemoteMCPTransport.normalizeInitialize(toolRequest), toolRequest)
    }
    func testAgentModesAreIndependentAndSurviveRestart() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        try await fixture.repository.setRemoteMode(agent: "claude", enabled: true)
        try await fixture.repository.setRemoteMode(agent: "codex", enabled: true)
        try await fixture.repository.setRemoteMode(agent: "codex", enabled: false)
        let path = await fixture.repository.path
        let reopened = try SQLiteApprovalRepository(path: path)
        let modes = try await reopened.remoteModes()
        XCTAssertEqual(modes.first { $0.agent == "claude" }?.enabled, true)
        XCTAssertEqual(modes.first { $0.agent == "codex" }?.enabled, false)
    }

    func testSourceSurvivesAnswerAndDoesNotRouteToOtherRequest() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let source = RemoteRequestSource(agent: "codex", project: "/projects/one", chat: "chat-one")
        let first = try await fixture.service.create(
            questions: [ApprovalQuestion(id: "answer", question: "First", kind: .singleSelect, options: ["A", "B"])],
            source: source)
        let second = try await fixture.service.create(question: "Second", options: ["A", "B"])
        let answered = try await fixture.service.respond(id: first.id, response: "B")
        XCTAssertEqual(answered.source, source)
        let other = try await fixture.service.approval(id: second.id)
        XCTAssertEqual(other?.status, .pending)
        XCTAssertNil(other?.source)
    }

    func testCodexJobKeepsProjectAndDoesNotReplayAfterRestart() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let job = RemoteClaudeJob(id: UUID(), prompt: "Inspect", workingDirectory: fixture.directory.path,
                                 status: .queued, createdAt: Date(), agent: "codex")
        try await fixture.repository.createClaudeJob(job)
        let claimed = try await fixture.repository.claimNextClaudeJob(startedAt: Date())
        XCTAssertEqual(claimed?.agent, "codex")
        XCTAssertEqual(claimed?.workingDirectory, fixture.directory.path)
        try await fixture.repository.requeueInterruptedClaudeJobs()
        let interrupted = try await fixture.repository.claudeJob(id: job.id)
        XCTAssertEqual(interrupted?.status, .failed)
        let replay = try await fixture.repository.claimNextClaudeJob(startedAt: Date())
        XCTAssertNil(replay)
    }

    func testProjectAllowlistRejectsUnregisteredAndTraversalPaths() throws {
        let directory = FileManager.default.temporaryDirectory
        let projects = [RemoteProject(name: "Test", path: directory.path)]
        XCTAssertEqual(try RemoteProject.resolve(directory.path, in: projects),
                       directory.resolvingSymlinksInPath().standardizedFileURL.path)
        XCTAssertThrowsError(try RemoteProject.resolve("/", in: projects))
        XCTAssertThrowsError(try RemoteProject.resolve(directory.appendingPathComponent("..").path, in: projects))
    }

    func testProjectRegistryCreatesOnlyDirectChildrenAndPersistsImmediately() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let parent = fixture.directory.appendingPathComponent("Allowed", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let projectsFile = fixture.directory.appendingPathComponent("projects.json")
        try Data("[]\n".utf8).write(to: projectsFile)
        let registry = RemoteProjectRegistry(
            projects: [],
            creationRoots: [.init(name: "Allowed", path: parent.path)],
            projectsFile: projectsFile.path
        )

        let project = try await registry.create(name: "Fresh Project", directoryName: "fresh-project", parent: parent.path)
        XCTAssertEqual(project.path, parent.appendingPathComponent("fresh-project").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.path + "/.git"))
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C", project.path, "branch", "--show-current"]
        let gitOutput = Pipe()
        git.standardOutput = gitOutput
        git.standardError = FileHandle.nullDevice
        try git.run()
        let branch = String(decoding: gitOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus, 0)
        XCTAssertEqual(branch, "main")
        let resolved = try await registry.resolve(project.path)
        XCTAssertEqual(resolved, project.path)
        XCTAssertEqual(try RemoteProject.load(from: projectsFile.path), [project])
        let permissions = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: projectsFile.path)[.posixPermissions] as? NSNumber
        )
        XCTAssertEqual(permissions.intValue & 0o777, 0o600)

        do {
            _ = try await registry.create(name: "Escape", directoryName: "../escape", parent: parent.path)
            XCTFail("Traversal must be rejected")
        } catch RemoteProjectRegistryError.invalidName {}
        do {
            _ = try await registry.create(name: "Wrong", directoryName: "wrong", parent: fixture.directory.path)
            XCTFail("Unlisted parent must be rejected")
        } catch RemoteProjectRegistryError.invalidParent {}
        do {
            _ = try await registry.create(name: "Duplicate", directoryName: "fresh-project", parent: parent.path)
            XCTFail("Existing directory must not be reused")
        } catch RemoteProjectRegistryError.alreadyExists {}
    }

    func testProjectCreationEndpointRegistersProjectForImmediateCodexUse() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let parent = fixture.directory.appendingPathComponent("Allowed", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let projectsFile = fixture.directory.appendingPathComponent("projects.json")
        try Data("[]\n".utf8).write(to: projectsFile)
        let registry = RemoteProjectRegistry(
            projects: [], creationRoots: [.init(name: "Allowed", path: parent.path)],
            projectsFile: projectsFile.path
        )
        let codexInvocation = fixture.directory.appendingPathComponent("codex-app-invocation")
        let codexStub = fixture.directory.appendingPathComponent("codex-stub")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(codexInvocation.path)'\n".utf8).write(to: codexStub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codexStub.path)
        let jobs = RemoteClaudeJobService(
            repository: fixture.repository, runner: StubClaudeRunner(), workingDirectory: fixture.directory.path
        )
        let app = try await Application.make(.testing)
        configureApprovalHTTPRoutes(
            app: app, service: fixture.service,
            authorization: ApprovalHTTPAuthorization(token: fixture.token),
            claudeService: jobs, agentRepository: fixture.repository, projectRegistry: registry,
            codexAppPath: codexStub.path
        )
        defer { Task { try? await app.asyncShutdown() } }
        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: fixture.token)
        headers.contentType = .json

        let roots = try await app.sendRequest(.GET, "/api/remote/project-parents", headers: headers)
        XCTAssertEqual(roots.status, .ok)
        XCTAssertEqual(try roots.content.decode([RemoteProjectCreationRoot].self), [
            .init(name: "Allowed", path: parent.path)
        ])
        let created = try await app.sendRequest(
            .POST, "/api/remote/projects", headers: headers,
            body: byteBuffer(#"{"name":"Fresh","directoryName":"fresh","parent":"\#(parent.path)"}"#)
        )
        XCTAssertEqual(created.status, .ok)
        let project = try created.content.decode(RemoteProjectChoice.self)
        XCTAssertEqual(project, .init(name: "Fresh", path: parent.appendingPathComponent("fresh").path))
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: codexInvocation.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try String(contentsOf: codexInvocation, encoding: .utf8), "app\n\(project.path)\n")

        let submitted = try await app.sendRequest(
            .POST, "/codex/jobs", headers: headers,
            body: byteBuffer(#"{"prompt":"Start","project":"\#(project.path)","conversation":"new"}"#)
        )
        XCTAssertEqual(submitted.status, .ok)
        XCTAssertEqual(try submitted.content.decode(RemoteClaudeJobResponse.self).workingDirectory, project.path)

        let traversal = try await app.sendRequest(
            .POST, "/api/remote/projects", headers: headers,
            body: byteBuffer(#"{"name":"Escape","directoryName":"../escape","parent":"\#(parent.path)"}"#)
        )
        XCTAssertEqual(traversal.status, .badRequest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("escape").path))
    }

    func testRemoteBridgeUsesDedicatedBearerTokenAndSharedJobWorker() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let project = fixture.directory.resolvingSymlinksInPath().path
        let bridgeJobRepository = try SQLiteAgentBridgeJobRepository(
            path: fixture.directory.appendingPathComponent("agent-bridge-jobs.sqlite").path
        )
        let jobs = AgentBridgeJobService(
            repository: bridgeJobRepository,
            runner: StubClaudeRunner(),
            workingDirectory: project
        )
        try await jobs.start()
        let app = try await Application.make(.testing)
        defer { Task { try? await app.asyncShutdown() } }
        let bridgeToken = "bridge-token-that-is-at-least-32-characters"
        let latestConversation = RemoteConversation(
            id: UUID().uuidString,
            title: "Latest chat",
            project: project,
            updatedAt: 20,
            busy: false,
            open: true
        )
        let conversations = RemoteConversationCatalog(
            reader: TestConversationReader(rows: [latestConversation]),
            repository: bridgeJobRepository,
            projects: [RemoteProject(name: "Test", path: project)]
        )
        configureRemoteBridgeHTTPRoutes(
            app: app,
            claudeService: jobs,
            approvalService: fixture.service,
            authorization: ApprovalHTTPAuthorization(token: bridgeToken),
            projects: [RemoteProject(name: "Test", path: project)],
            projectRegistry: nil,
            conversations: conversations,
            usage: RemoteUsageService(reader: BridgeUsageReader())
        )

        let unauthorized = try await app.sendRequest(.GET, "/v1/health")
        XCTAssertEqual(unauthorized.status, .unauthorized)

        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: bridgeToken)
        headers.contentType = .json
        headers.replaceOrAdd(name: "Idempotency-Key", value: "max-message-1")
        let health = try await app.sendRequest(.GET, "/v1/health", headers: headers)
        XCTAssertEqual(health.status, .ok)
        XCTAssertEqual(try health.content.decode(RemoteBridgeHealthResponse.self).bridge, "remote-agent")

        let projectList = try await app.sendRequest(.GET, "/v1/projects?agent=codex", headers: headers)
        XCTAssertEqual(projectList.status, .ok)
        let projects = try projectList.content.decode([RemoteBridgeProjectResponse].self)
        XCTAssertEqual(projects.map(\.path), [project])

        let claudeProjectList = try await app.sendRequest(.GET, "/v1/projects?agent=claude", headers: headers)
        XCTAssertEqual(claudeProjectList.status, .ok)
        let claudeProjects = try claudeProjectList.content.decode([RemoteBridgeProjectResponse].self)
        XCTAssertEqual(claudeProjects.map(\.name), ["Latest chat"])
        XCTAssertEqual(claudeProjects.map(\.path), [project])
        XCTAssertEqual(claudeProjects.map(\.sessionID), [latestConversation.id])

        let conversationList = try await app.sendRequest(
            .GET,
            "/v1/conversations?agent=codex&project=\(project)",
            headers: headers
        )
        XCTAssertEqual(conversationList.status, .ok)
        let listedConversations = try conversationList.content.decode([RemoteBridgeConversationResponse].self)
        XCTAssertEqual(listedConversations.map(\.id), [latestConversation.id])

        let usage = try await app.sendRequest(.GET, "/v1/usage?agent=codex", headers: headers)
        XCTAssertEqual(usage.status, .ok)
        XCTAssertEqual(try usage.content.decode(RemoteBridgeUsageResponse.self).text,
                       "Codex — лимиты аккаунта\n5 часов: осталось 80%.")

        let submitted = try await app.sendRequest(
            .POST,
            "/v1/jobs",
            headers: headers,
            body: byteBuffer("{\"agent\":\"codex\",\"prompt\":\"Bridge test\",\"project\":\"\(project)\"}")
        )
        XCTAssertEqual(submitted.status, .ok)
        let accepted = try submitted.content.decode(RemoteBridgeJobResponse.self)
        XCTAssertEqual(accepted.agent, "codex")
        XCTAssertEqual(accepted.project, project)

        let approval = try await fixture.service.create(
            questions: [ApprovalQuestion(id: "answer", question: "Allow?", kind: .singleSelect, options: ["Yes", "No"])],
            source: RemoteRequestSource(agent: "codex", project: project, taskID: accepted.id)
        )
        let pendingResponse = try await app.sendRequest(.GET, "/v1/jobs/\(accepted.id)", headers: headers)
        let pending = try pendingResponse.content.decode(RemoteBridgeJobResponse.self)
        XCTAssertEqual(pending.pendingApproval?.id, approval.id)
        let approvalResponse = try await app.sendRequest(
            .POST,
            "/v1/approvals/\(approval.id.uuidString)/respond",
            headers: headers,
            body: byteBuffer(#"{"answers":[{"id":"answer","responses":["Yes"]}]}"#)
        )
        XCTAssertEqual(approvalResponse.status, .ok)
        XCTAssertNil(try approvalResponse.content.decode(RemoteBridgeJobResponse.self).pendingApproval)

        let approvalWithOptionalComment = try await fixture.service.create(
            questions: [
                ApprovalQuestion(id: "choice", question: "Allow?", kind: .singleSelect, options: ["Yes", "No"]),
                ApprovalQuestion(id: "comment", question: "Comment", kind: .text)
            ],
            source: RemoteRequestSource(agent: "codex", project: project, taskID: accepted.id)
        )
        let partialApprovalResponse = try await app.sendRequest(
            .POST,
            "/v1/approvals/\(approvalWithOptionalComment.id.uuidString)/respond",
            headers: headers,
            body: byteBuffer(#"{"answers":[{"id":"choice","responses":["Yes"]}]}"#)
        )
        XCTAssertEqual(partialApprovalResponse.status, .ok)
        XCTAssertNil(try partialApprovalResponse.content.decode(RemoteBridgeJobResponse.self).pendingApproval)

        let retried = try await app.sendRequest(
            .POST,
            "/v1/jobs",
            headers: headers,
            body: byteBuffer("{\"agent\":\"codex\",\"prompt\":\"Bridge test\",\"project\":\"\(project)\"}")
        )
        XCTAssertEqual(retried.status, .ok)
        XCTAssertEqual(try retried.content.decode(RemoteBridgeJobResponse.self).id, accepted.id)
        let persistedJobs = try await bridgeJobRepository.recentClaudeJobs(limit: 10)
        XCTAssertEqual(persistedJobs.count, 1)

        var completed: RemoteBridgeJobResponse?
        for _ in 0..<100 {
            let response = try await app.sendRequest(.GET, "/v1/jobs/\(accepted.id)", headers: headers)
            let current = try response.content.decode(RemoteBridgeJobResponse.self)
            if current.status == .completed {
                completed = current
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(completed?.response, "Done: Bridge test")
    }

    func testAuthModeEndpointsSwitchCodexBetweenSubscriptionAndAPIKey() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let project = fixture.directory.resolvingSymlinksInPath().path
        let bridgeJobRepository = try SQLiteAgentBridgeJobRepository(
            path: fixture.directory.appendingPathComponent("agent-bridge-jobs.sqlite").path
        )
        let jobs = AgentBridgeJobService(repository: bridgeJobRepository, runner: StubClaudeRunner(), workingDirectory: project)
        try await jobs.start()
        let app = try await Application.make(.testing)
        defer { Task { try? await app.asyncShutdown() } }
        let bridgeToken = "bridge-token-that-is-at-least-32-characters"
        let usageReader = TestUsageReader()
        let usage = RemoteUsageService(reader: usageReader)

        let codexHome = fixture.directory.appendingPathComponent("codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        try #"{"auth_mode":"chatgpt","tokens":"secret-refresh-token"}"#
            .write(to: codexHome.appendingPathComponent("auth.json"), atomically: true, encoding: .utf8)
        let fakeCodex = fixture.directory.appendingPathComponent("fake-codex")
        try """
        #!/bin/sh
        if [ "$1" = "login" ] && [ "$2" = "--with-api-key" ]; then
          key=$(cat)
          printf '{"auth_mode":"apikey","OPENAI_API_KEY":"%s"}' "$key" > "$CODEX_HOME/auth.json"
          exit 0
        fi
        exit 1
        """.write(to: fakeCodex, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCodex.path)
        let apiKeyFile = fixture.directory.appendingPathComponent("openai-api-key")
        try "sk-test-key".write(to: apiKeyFile, atomically: true, encoding: .utf8)

        configureRemoteBridgeHTTPRoutes(
            app: app,
            claudeService: jobs,
            approvalService: fixture.service,
            authorization: ApprovalHTTPAuthorization(token: bridgeToken),
            projects: [RemoteProject(name: "Test", path: project)],
            projectRegistry: nil,
            conversations: nil,
            usage: usage,
            codexPath: fakeCodex.path,
            codexHomePath: codexHome.path,
            openAIAPIKeyPath: apiKeyFile.path
        )

        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: bridgeToken)
        headers.contentType = .json

        let initialMode = try await app.sendRequest(.GET, "/v1/auth/mode", headers: headers)
        XCTAssertEqual(initialMode.status, .ok)
        XCTAssertEqual(try initialMode.content.decode(RemoteBridgeAuthModeResponse.self).mode, "chatgpt")
        let initialUsage = try await app.sendRequest(.GET, "/v1/usage?agent=codex", headers: headers)
        XCTAssertEqual(initialUsage.status, .ok)
        let callsAfterInitialUsage = await usageReader.calls
        XCTAssertEqual(callsAfterInitialUsage, 1)

        let switchToAPIKey = try await app.sendRequest(
            .POST, "/v1/auth/mode", headers: headers,
            body: ByteBuffer(data: try JSONEncoder().encode(RemoteBridgeAuthModeRequest(mode: "apikey")))
        )
        XCTAssertEqual(switchToAPIKey.status, .ok)
        XCTAssertEqual(try switchToAPIKey.content.decode(RemoteBridgeAuthModeResponse.self).mode, "apikey")
        let usageAfterAPIKeySwitch = try await app.sendRequest(.GET, "/v1/usage?agent=codex", headers: headers)
        XCTAssertEqual(usageAfterAPIKeySwitch.status, .ok)
        let callsAfterAPIKeySwitch = await usageReader.calls
        XCTAssertEqual(callsAfterAPIKeySwitch, 2)

        let switchedMode = try await app.sendRequest(.GET, "/v1/auth/mode", headers: headers)
        XCTAssertEqual(try switchedMode.content.decode(RemoteBridgeAuthModeResponse.self).mode, "apikey")

        let switchBack = try await app.sendRequest(
            .POST, "/v1/auth/mode", headers: headers,
            body: ByteBuffer(data: try JSONEncoder().encode(RemoteBridgeAuthModeRequest(mode: "chatgpt")))
        )
        XCTAssertEqual(switchBack.status, .ok)
        XCTAssertEqual(try switchBack.content.decode(RemoteBridgeAuthModeResponse.self).mode, "chatgpt")
        let usageAfterSubscriptionSwitch = try await app.sendRequest(.GET, "/v1/usage?agent=codex", headers: headers)
        XCTAssertEqual(usageAfterSubscriptionSwitch.status, .ok)
        let callsAfterSubscriptionSwitch = await usageReader.calls
        XCTAssertEqual(callsAfterSubscriptionSwitch, 3)
        let restoredContents = try String(contentsOf: codexHome.appendingPathComponent("auth.json"), encoding: .utf8)
        XCTAssertTrue(restoredContents.contains("secret-refresh-token"))

        let unauthorized = try await app.sendRequest(.GET, "/v1/auth/mode")
        XCTAssertEqual(unauthorized.status, .unauthorized)
    }

    func testCodexHTTPEnablesModeOnlyAfterValidAuthenticatedMessage() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let app = try await Application.make(.testing)
        defer { Task { try? await app.asyncShutdown() } }
        let jobs = RemoteClaudeJobService(repository: fixture.repository, runner: StubClaudeRunner(),
                                         workingDirectory: fixture.directory.path)
        configureApprovalHTTPRoutes(app: app, service: fixture.service,
                                    authorization: ApprovalHTTPAuthorization(token: fixture.token),
                                    claudeService: jobs, agentRepository: fixture.repository,
                                    projects: [RemoteProject(name: "Test", path: fixture.directory.path)])
        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: fixture.token)
        let unauthorized = try await app.sendRequest(.GET, "/api/remote/projects")
        XCTAssertEqual(unauthorized.status, .unauthorized)
        let codexPage = try await app.sendRequest(.GET, "/codex", headers: headers)
        XCTAssertEqual(codexPage.status, .ok)
        XCTAssertTrue(codexPage.body.string.contains(
            "fetch('/codex/usage'"
        ))
        headers.contentType = .json
        let body = byteBuffer(String(decoding: try JSONEncoder().encode(["prompt": "Test", "project": fixture.directory.path]), as: UTF8.self))
        try await fixture.repository.setRemoteMode(agent: "codex", enabled: false)
        try await fixture.repository.setRemoteMode(agent: "claude", enabled: false)
        let rejected = try await app.sendRequest(.POST, "/codex/jobs", body: body)
        XCTAssertEqual(rejected.status, .forbidden)
        let unregistered = try await app.sendRequest(.POST, "/codex/jobs", headers: headers,
            body: byteBuffer(#"{"prompt":"Test","project":"/"}"#))
        XCTAssertEqual(unregistered.status, .badRequest)
        let empty = try await app.sendRequest(.POST, "/codex/jobs", headers: headers,
            body: byteBuffer(String(decoding: try JSONEncoder().encode(["prompt": "   ", "project": fixture.directory.path]), as: UTF8.self)))
        XCTAssertEqual(empty.status, .badRequest)
        let unchanged = try await fixture.repository.remoteModes()
        XCTAssertEqual(unchanged.first { $0.agent == "codex" }?.enabled, false)
        let accepted = try await app.sendRequest(.POST, "/codex/jobs", headers: headers, body: body)
        XCTAssertEqual(accepted.status, .ok)
        let job = try accepted.content.decode(RemoteClaudeJobResponse.self)
        XCTAssertEqual(job.agent, "codex")
        XCTAssertEqual(job.workingDirectory, fixture.directory.resolvingSymlinksInPath().path)
        let modes = try await fixture.repository.remoteModes()
        XCTAssertEqual(modes.first { $0.agent == "codex" }?.enabled, true)
        XCTAssertEqual(modes.first { $0.agent == "claude" }?.enabled, false)
    }

    func testRemoteHistoryClearEndpointIsAgentScopedAndShownOnMobilePage() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let now = Date()
        for agent in ["codex", "claude"] {
            try await fixture.repository.createClaudeJob(RemoteClaudeJob(
                id: UUID(), prompt: "Finished", workingDirectory: path, status: .completed,
                response: "Done", createdAt: now, completedAt: now, agent: agent
            ))
        }
        let jobs = RemoteClaudeJobService(
            repository: fixture.repository, runner: StubClaudeRunner(), workingDirectory: path
        )
        let app = try await Application.make(.testing)
        configureApprovalHTTPRoutes(
            app: app, service: fixture.service,
            authorization: ApprovalHTTPAuthorization(token: fixture.token),
            claudeService: jobs, agentRepository: fixture.repository
        )
        defer { Task { try? await app.asyncShutdown() } }

        let unauthorized = try await app.sendRequest(.DELETE, "/codex/jobs")
        XCTAssertEqual(unauthorized.status, .forbidden)
        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: fixture.token)
        let page = try await app.sendRequest(.GET, "/codex", headers: headers)
        XCTAssertTrue(page.body.string.contains("id=\"clear-history\""))
        XCTAssertTrue(page.body.string.contains("window.setInterval(pollLatestConversation, 4000)"))
        XCTAssertTrue(page.body.string.contains("document.addEventListener('visibilitychange'"))
        XCTAssertTrue(page.body.string.contains("Переключиться на новый чат"))
        XCTAssertTrue(page.body.string.contains("Новый чат доступен"))
        XCTAssertTrue(page.body.string.contains("'existing:' + chat.id"))
        XCTAssertTrue(page.body.string.contains("/api/remote/project-parents"))
        XCTAssertTrue(page.body.string.contains("id=\"create-project\""))
        XCTAssertTrue(page.body.string.contains("id=\"create-project\" class=\"secondary composer-action\""))
        XCTAssertTrue(page.body.string.contains("<summary class=\"secondary composer-action\">Создать новый проект</summary>"))
        XCTAssertTrue(page.body.string.contains("summary.secondary.composer-action { display: flex;"))
        XCTAssertTrue(page.body.string.contains("id=\"refresh-chat\" class=\"secondary composer-action\""))

        let cleared = try await app.sendRequest(.DELETE, "/codex/jobs", headers: headers)
        XCTAssertEqual(cleared.status, .ok)
        XCTAssertEqual(try cleared.content.decode(RemoteJobHistoryClearResponse.self).cleared, 1)
        let codexJobs = try await app.sendRequest(.GET, "/codex/jobs", headers: headers)
        let claudeJobs = try await app.sendRequest(.GET, "/claude/jobs", headers: headers)
        XCTAssertTrue(try codexJobs.content.decode(RemoteClaudeJobListResponse.self).jobs.isEmpty)
        XCTAssertEqual(try claudeJobs.content.decode(RemoteClaudeJobListResponse.self).jobs.count, 1)
    }

    func testRemoteTaskCardsShowWaitingStateAndCanStopRunningWork() async throws {
        let fixture = try makeFixture(timeout: 30)
        defer { fixture.remove() }
        let runner = BlockingJobRunner()
        let jobs = RemoteClaudeJobService(
            repository: fixture.repository,
            runner: runner,
            workingDirectory: fixture.directory.path
        )
        try await jobs.start()
        let app = try await makeApplication(
            service: fixture.service,
            token: fixture.token,
            claudeService: jobs
        )
        defer { Task { try? await app.asyncShutdown() } }
        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: fixture.token)
        headers.contentType = .json

        let page = try await app.sendRequest(.GET, "/claude", headers: headers)
        XCTAssertTrue(page.body.string.contains("Остановить"))
        XCTAssertTrue(page.body.string.contains("status-waiting_for_user"))
        XCTAssertTrue(page.body.string.contains("status-interrupted"))

        let submitted = try await app.sendRequest(
            .POST, "/claude/jobs", headers: headers,
            body: byteBuffer(#"{"prompt":"Long work"}"#)
        )
        let job = try submitted.content.decode(RemoteClaudeJobResponse.self)
        for _ in 0..<100 {
            if try await jobs.job(id: job.id)?.status == .running { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let runningStatus = try await jobs.job(id: job.id)?.status
        XCTAssertEqual(runningStatus, .running)

        _ = try await fixture.service.create(
            questions: [ApprovalQuestion(id: "answer", question: "Continue?", kind: .text)],
            source: RemoteRequestSource(
                agent: "claude", project: fixture.directory.path, taskID: job.id
            )
        )
        let waitingResponse = try await app.sendRequest(.GET, "/claude/jobs", headers: headers)
        let waiting = try waitingResponse.content.decode(RemoteClaudeJobListResponse.self).jobs
            .first { $0.id == job.id }
        XCTAssertEqual(waiting?.state, "waiting_for_user")
        XCTAssertNotNil(waiting?.pendingApprovalID)

        let cancelledResponse = try await app.sendRequest(
            .POST, "/claude/jobs/\(job.id.uuidString)/cancel", headers: headers
        )
        XCTAssertEqual(cancelledResponse.status, .ok)
        XCTAssertEqual(try cancelledResponse.content.decode(RemoteClaudeJobResponse.self).status, .cancelled)
        for _ in 0..<100 {
            if await runner.wasCancelled { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let runnerWasCancelled = await runner.wasCancelled
        let cancelledStatus = try await jobs.job(id: job.id)?.status
        let remainingApprovals = try await fixture.service.pendingApprovals()
        XCTAssertTrue(runnerWasCancelled)
        XCTAssertEqual(cancelledStatus, .cancelled)
        XCTAssertTrue(remainingApprovals.isEmpty)
    }

    func testPushMigrationPreservesExistingApprovalsAndClaudeJobs() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteMigrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databasePath = directory.appendingPathComponent("approval.sqlite").path
        let approvalID = UUID()
        let jobID = UUID()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let questions = [
            ApprovalQuestion(
                id: "question-1",
                question: "Preserved?",
                kind: .singleSelect,
                options: ["Yes", "No"]
            )
        ]
        let questionsJSON = String(
            decoding: try JSONEncoder().encode(questions),
            as: UTF8.self
        )
        let legacyDatabase = try DatabaseQueue(path: databasePath)
        try await legacyDatabase.write { db in
            try db.execute(sql: "CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
            for identifier in [
                "createApprovals",
                "addApprovalKindsAndResponses",
                "addApprovalQuestions",
                "createRemoteClaudeJobs",
            ] {
                try db.execute(
                    sql: "INSERT INTO grdb_migrations (identifier) VALUES (?)",
                    arguments: [identifier]
                )
            }
            try db.execute(sql: """
                CREATE TABLE approvals (
                    id TEXT PRIMARY KEY NOT NULL,
                    question TEXT NOT NULL,
                    options_json TEXT NOT NULL,
                    status TEXT NOT NULL,
                    response TEXT,
                    created_at DOUBLE NOT NULL,
                    expires_at DOUBLE NOT NULL,
                    answered_at DOUBLE,
                    kind TEXT NOT NULL DEFAULT 'single_select',
                    responses_json TEXT,
                    questions_json TEXT
                )
                """)
            try db.execute(
                sql: """
                INSERT INTO approvals (
                    id, question, options_json, status, created_at, expires_at,
                    kind, responses_json, questions_json
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    approvalID.uuidString,
                    "Preserved?",
                    #"["Yes","No"]"#,
                    ApprovalStatus.pending.rawValue,
                    now.timeIntervalSince1970,
                    now.addingTimeInterval(300).timeIntervalSince1970,
                    ApprovalKind.singleSelect.rawValue,
                    "[]",
                    questionsJSON,
                ]
            )
            try db.execute(sql: """
                CREATE TABLE remote_claude_jobs (
                    id TEXT PRIMARY KEY NOT NULL,
                    prompt TEXT NOT NULL,
                    working_directory TEXT NOT NULL,
                    status TEXT NOT NULL,
                    response TEXT,
                    error_message TEXT,
                    session_id TEXT,
                    created_at DOUBLE NOT NULL,
                    started_at DOUBLE,
                    completed_at DOUBLE
                )
                """)
            try db.execute(
                sql: """
                INSERT INTO remote_claude_jobs (
                    id, prompt, working_directory, status, created_at
                ) VALUES (?, ?, ?, ?, ?)
                """,
                arguments: [
                    jobID.uuidString,
                    "Preserve this job",
                    directory.path,
                    RemoteClaudeJobStatus.queued.rawValue,
                    now.timeIntervalSince1970,
                ]
            )
        }

        let migratedRepository = try SQLiteApprovalRepository(path: databasePath)
        let approval = try await migratedRepository.approval(id: approvalID, now: now)
        let job = try await migratedRepository.claudeJob(id: jobID)

        XCTAssertEqual(approval?.question, "Preserved?")
        XCTAssertEqual(approval?.status, .pending)
        XCTAssertEqual(job?.prompt, "Preserve this job")
        XCTAssertEqual(job?.status, .queued)
    }

    func testCreatePersistsPendingApproval() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }

        let created = try await fixture.service.create(
            question: "Choose an architecture",
            options: ["MVVM", "TCA", "Clean Architecture"]
        )
        let loaded = try await fixture.service.approval(id: created.id)

        XCTAssertEqual(loaded?.id, created.id)
        XCTAssertEqual(loaded?.question, created.question)
        XCTAssertEqual(loaded?.kind, .singleSelect)
        XCTAssertEqual(loaded?.options, created.options)
        XCTAssertEqual(loaded?.status, .pending)
        XCTAssertEqual(loaded?.responses, [])
        XCTAssertEqual(try XCTUnwrap(loaded?.createdAt).timeIntervalSince1970, created.createdAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(loaded?.expiresAt).timeIntervalSince1970, created.expiresAt.timeIntervalSince1970, accuracy: 0.001)
    }

    func testRespondReturnsExactSelectionAndRejectsSecondResponse() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let approval = try await fixture.service.create(question: "Choose", options: ["MVVM", "TCA"])

        let answered = try await fixture.service.respond(id: approval.id, response: "TCA")
        XCTAssertEqual(answered.status, .answered)
        XCTAssertEqual(answered.response, "TCA")

        do {
            _ = try await fixture.service.respond(id: approval.id, response: "MVVM")
            XCTFail("A second response must be rejected")
        } catch {
            XCTAssertEqual(error as? ApprovalError, .alreadyAnswered(approval.id))
        }
    }

    func testInvalidResponseAndUnknownIDAreRejected() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let approval = try await fixture.service.create(question: "Choose", options: ["A", "B"])

        do {
            _ = try await fixture.service.respond(id: approval.id, response: "C")
            XCTFail("An unknown option must be rejected")
        } catch {
            XCTAssertEqual(error as? ApprovalError, .invalidResponse)
        }

        let unknownID = UUID()
        do {
            _ = try await fixture.service.respond(id: unknownID, response: "A")
            XCTFail("An unknown approval must be rejected")
        } catch {
            XCTAssertEqual(error as? ApprovalError, .notFound(unknownID))
        }
    }

    func testMultiSelectReturnsEverySelectionAndRejectsInvalidSets() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let approval = try await fixture.service.create(
            question: "Choose integrations",
            options: ["GitHub", "Linear", "Slack"],
            kind: .multiSelect
        )

        do {
            _ = try await fixture.service.respond(
                id: approval.id,
                responses: ["GitHub", "GitHub"]
            )
            XCTFail("Duplicate selections must be rejected")
        } catch {
            XCTAssertEqual(error as? ApprovalError, .invalidResponse)
        }

        let answered = try await fixture.service.respond(
            id: approval.id,
            responses: ["GitHub", "Slack"]
        )
        XCTAssertEqual(answered.kind, .multiSelect)
        XCTAssertEqual(answered.responses, ["GitHub", "Slack"])
    }

    func testTextResponseIsTrimmedAndValidated() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let approval = try await fixture.service.create(
            question: "What should Claude change?",
            options: [],
            kind: .text
        )

        do {
            _ = try await fixture.service.respond(id: approval.id, response: "   ")
            XCTFail("An empty text response must be rejected")
        } catch {
            XCTAssertEqual(error as? ApprovalError, .emptyResponse)
        }

        let answered = try await fixture.service.respond(
            id: approval.id,
            response: "  Add a compact mode  "
        )
        XCTAssertEqual(answered.kind, .text)
        XCTAssertEqual(answered.response, "Add a compact mode")
        XCTAssertEqual(answered.responses, ["Add a compact mode"])
    }

    func testMixedQuestionRequestIsAnsweredAtomically() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let approval = try await fixture.service.create(questions: [
            ApprovalQuestion(
                id: "architecture",
                question: "Choose architecture",
                kind: .singleSelect,
                options: ["MVVM", "TCA"]
            ),
            ApprovalQuestion(
                id: "integrations",
                question: "Choose integrations",
                kind: .multiSelect,
                options: ["GitHub", "Linear", "Slack"]
            ),
            ApprovalQuestion(
                id: "comment",
                question: "Additional notes",
                kind: .text
            )
        ])

        do {
            _ = try await fixture.service.respond(
                id: approval.id,
                answers: [ApprovalAnswer(id: "architecture", responses: ["TCA"])]
            )
            XCTFail("A partial batch response must be rejected")
        } catch {
            XCTAssertEqual(error as? ApprovalError, .invalidResponse)
        }

        let answered = try await fixture.service.respond(
            id: approval.id,
            answers: [
                ApprovalAnswer(id: "comment", responses: ["  Ship it  "]),
                ApprovalAnswer(id: "integrations", responses: ["GitHub", "Slack"]),
                ApprovalAnswer(id: "architecture", responses: ["TCA"])
            ]
        )

        XCTAssertEqual(answered.status, .answered)
        XCTAssertEqual(answered.questions.map(\.id), ["architecture", "integrations", "comment"])
        XCTAssertEqual(answered.questions.map(\.responses), [
            ["TCA"], ["GitHub", "Slack"], ["Ship it"]
        ])
    }

    func testTextResponseIsOptionalOnlyInAMixedRequest() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let approval = try await fixture.service.create(questions: [
            ApprovalQuestion(
                id: "choice",
                question: "Choose architecture",
                kind: .singleSelect,
                options: ["MVVM", "TCA"]
            ),
            ApprovalQuestion(
                id: "comment",
                question: "Additional notes",
                kind: .text
            )
        ])

        let answered = try await fixture.service.respond(
            id: approval.id,
            answers: [
                ApprovalAnswer(id: "choice", responses: ["TCA"]),
                ApprovalAnswer(id: "comment", responses: [])
            ]
        )

        XCTAssertEqual(answered.questions.map(\.responses), [["TCA"], []])
        XCTAssertNil(answered.questions[1].response)
    }

    func testInvalidApprovalInputIsRejectedBeforePersistence() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }

        do {
            _ = try await fixture.service.create(question: " ", options: ["A", "B"])
            XCTFail("An empty question must be rejected")
        } catch {
            XCTAssertEqual(error as? ApprovalError, .emptyQuestion)
        }

        do {
            _ = try await fixture.service.create(question: "Choose", options: ["A", "A"])
            XCTFail("Duplicate options must be rejected")
        } catch {
            XCTAssertEqual(error as? ApprovalError, .duplicateOptions)
        }

        let pending = try await fixture.service.pendingApprovals()
        XCTAssertTrue(pending.isEmpty)
    }

    func testWaitReturnsAnswer() async throws {
        let fixture = try makeFixture(pollInterval: .milliseconds(10))
        defer { fixture.remove() }
        let approval = try await fixture.service.create(question: "Choose", options: ["A", "B"])

        async let waiting = fixture.service.waitForResponse(id: approval.id)
        try await Task.sleep(for: .milliseconds(20))
        _ = try await fixture.service.respond(id: approval.id, response: "B")
        let result = try await waiting

        XCTAssertEqual(result.response, "B")
    }

    func testWaitTimesOutAndPersistsExpiredStatus() async throws {
        let fixture = try makeFixture(timeout: 0.03, pollInterval: .milliseconds(5))
        defer { fixture.remove() }
        let approval = try await fixture.service.create(question: "Choose", options: ["A", "B"])

        do {
            _ = try await fixture.service.waitForResponse(id: approval.id)
            XCTFail("Waiting should time out")
        } catch {
            XCTAssertEqual(error as? ApprovalError, .timedOut(approval.id))
        }
        let persisted = try await fixture.service.approval(id: approval.id)
        XCTAssertEqual(persisted?.status, .expired)

        do {
            _ = try await fixture.service.respond(id: approval.id, response: "A")
            XCTFail("An expired approval must not accept a response")
        } catch {
            XCTAssertEqual(error as? ApprovalError, .expired(approval.id))
        }
    }

    func testResumableApprovalSurvivesWaitAndRepositoryRestart() async throws {
        let fixture = try makeFixture(
            pollInterval: .milliseconds(5),
            resumableTimeout: 5,
            resumableWaitTimeout: 0.03
        )
        defer { fixture.remove() }
        let questions = [
            ApprovalQuestion(
                id: "choice",
                question: "Continue after restart?",
                kind: .singleSelect,
                options: ["Yes", "No"]
            ),
            ApprovalQuestion(
                id: "comment",
                question: "Comment",
                kind: .text
            ),
        ]
        let source = RemoteRequestSource(
            agent: "codex",
            project: fixture.directory.path,
            chat: "chat-one",
            taskID: UUID()
        )

        let pending = try await fixture.service.createOrResumeAndWait(
            questions: questions,
            source: source
        )
        XCTAssertEqual(pending.status, .pending)
        XCTAssertGreaterThan(pending.expiresAt.timeIntervalSinceNow, 4)

        let reopenedRepository = try SQLiteApprovalRepository(
            path: fixture.directory.appendingPathComponent("approval.sqlite").path
        )
        let reopenedService = ApprovalService(
            repository: reopenedRepository,
            resumableTimeout: 5,
            resumableWaitTimeout: 1,
            pollInterval: .milliseconds(5)
        )
        async let resumed = reopenedService.createOrResumeAndWait(
            questions: questions,
            source: source
        )
        try await Task.sleep(for: .milliseconds(20))
        _ = try await reopenedService.respond(
            id: pending.id,
            answers: [
                ApprovalAnswer(id: "choice", responses: ["Yes"]),
                ApprovalAnswer(id: "comment", responses: []),
            ]
        )
        let answered = try await resumed

        XCTAssertEqual(answered.id, pending.id)
        XCTAssertEqual(answered.status, .answered)
        XCTAssertEqual(answered.questions.map(\.responses), [["Yes"], []])
        let remainingApprovals = try await reopenedService.pendingApprovals()
        XCTAssertEqual(remainingApprovals.count, 0)
    }

    func testConcurrentResumableRetriesCreateOneApprovalAndOnePushEvent() async throws {
        let fixture = try makeFixture(
            pollInterval: .milliseconds(5),
            resumableTimeout: 5,
            resumableWaitTimeout: 0.03
        )
        defer { fixture.remove() }
        let questions = [ApprovalQuestion(
            id: "answer",
            question: "Retry safely?",
            kind: .singleSelect,
            options: ["Yes", "No"]
        )]
        let source = RemoteRequestSource(
            agent: "claude",
            project: fixture.directory.path,
            taskID: UUID()
        )
        _ = try await fixture.repository.upsertPushSubscription(
            endpoint: "https://push.example/resumable-device",
            p256dh: "device-key",
            auth: "device-auth",
            applicationServerKey: "vapid-key",
            deviceLabel: nil,
            now: Date()
        )

        async let first = fixture.service.createOrResumeAndWait(
            questions: questions,
            source: source
        )
        async let second = fixture.service.createOrResumeAndWait(
            questions: questions,
            source: source
        )
        let results = try await [first, second]

        XCTAssertEqual(results[0].id, results[1].id)
        let pendingApprovals = try await fixture.service.pendingApprovals()
        let firstDelivery = try await fixture.repository.claimNextPushDelivery(
            now: Date(),
            leaseDuration: 30
        )
        let secondDelivery = try await fixture.repository.claimNextPushDelivery(
            now: Date(),
            leaseDuration: 30
        )
        XCTAssertEqual(pendingApprovals.count, 1)
        XCTAssertNotNil(firstDelivery)
        XCTAssertNil(secondDelivery)
    }

    func testCancellingResumableWaitKeepsApprovalForRetry() async throws {
        let fixture = try makeFixture(
            pollInterval: .milliseconds(5),
            resumableTimeout: 5,
            resumableWaitTimeout: 5
        )
        defer { fixture.remove() }
        let questions = [ApprovalQuestion(
            id: "answer",
            question: "Resume after client cancellation?",
            kind: .singleSelect,
            options: ["Yes", "No"]
        )]
        let source = RemoteRequestSource(
            agent: "codex",
            project: fixture.directory.path,
            taskID: UUID()
        )
        let waiting = Task {
            try await fixture.service.createOrResumeAndWait(
                questions: questions,
                source: source
            )
        }

        var pending: [Approval] = []
        for _ in 0..<50 where pending.isEmpty {
            pending = try await fixture.service.pendingApprovals()
            if pending.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        }
        let approval = try XCTUnwrap(pending.first)
        waiting.cancel()
        do {
            _ = try await waiting.value
            XCTFail("A cancelled resumable wait must throw CancellationError")
        } catch is CancellationError {
            // The durable approval intentionally remains pending.
        }

        let persisted = try await fixture.service.approval(id: approval.id)
        XCTAssertEqual(persisted?.status, .pending)
        let retryService = ApprovalService(
            repository: fixture.repository,
            resumableTimeout: 5,
            resumableWaitTimeout: 0.03,
            pollInterval: .milliseconds(5)
        )
        let retried = try await retryService.createOrResumeAndWait(
            questions: questions,
            source: source
        )
        XCTAssertEqual(retried.id, approval.id)
        XCTAssertEqual(retried.status, .pending)
    }

    func testCancellingWaitCancelsPersistedApproval() async throws {
        let fixture = try makeFixture(timeout: 5, pollInterval: .milliseconds(10))
        defer { fixture.remove() }

        let task = Task {
            try await fixture.service.createAndWait(question: "Choose", options: ["A", "B"])
        }

        var pending: [Approval] = []
        for _ in 0..<50 where pending.isEmpty {
            pending = try await fixture.service.pendingApprovals()
            if pending.isEmpty {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let approval = try XCTUnwrap(pending.first)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("A cancelled wait must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        let persisted = try await fixture.service.approval(id: approval.id)
        XCTAssertEqual(persisted?.status, .cancelled)
    }

    func testOnlyOneConcurrentResponseWins() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let approval = try await fixture.service.create(question: "Choose", options: ["A", "B"])

        let successes = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for response in ["A", "B"] {
                group.addTask {
                    do {
                        _ = try await fixture.service.respond(id: approval.id, response: response)
                        return true
                    } catch {
                        return false
                    }
                }
            }
            var count = 0
            for await success in group where success {
                count += 1
            }
            return count
        }

        XCTAssertEqual(successes, 1)
        let persisted = try await fixture.service.approval(id: approval.id)
        XCTAssertEqual(persisted?.status, .answered)
    }

    func testMultipleApprovalsCanCompleteIndependently() async throws {
        let fixture = try makeFixture(pollInterval: .milliseconds(10))
        defer { fixture.remove() }
        let first = try await fixture.service.create(question: "First", options: ["A", "B"])
        let second = try await fixture.service.create(question: "Second", options: ["C", "D"])

        async let firstWait = fixture.service.waitForResponse(id: first.id)
        async let secondWait = fixture.service.waitForResponse(id: second.id)
        _ = try await fixture.service.respond(id: second.id, response: "D")
        _ = try await fixture.service.respond(id: first.id, response: "A")
        let results = try await [firstWait, secondWait]

        XCTAssertEqual(results.map(\.response), ["A", "D"])
    }

    func testHTTPAPIRequiresAuthorizationAndCompletesApproval() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let app = try await makeApplication(service: fixture.service, token: fixture.token)
        defer { Task { try? await app.asyncShutdown() } }
        let approval = try await fixture.service.create(question: "Choose", options: ["A", "B"])

        let unauthorized = try await app.sendRequest(.GET, "/approvals/pending")
        XCTAssertEqual(unauthorized.status, .unauthorized)

        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: fixture.token)
        let pending = try await app.sendRequest(.GET, "/approvals/pending", headers: headers)
        XCTAssertEqual(pending.status, .ok)
        let pendingBody = try pending.content.decode(ApprovalListResponse.self)
        XCTAssertEqual(pendingBody.approvals.map(\.id), [approval.id])

        let missing = try await app.sendRequest(
            .GET,
            "/approvals/\(UUID().uuidString)",
            headers: headers
        )
        XCTAssertEqual(missing.status, .notFound)

        headers.contentType = .json
        let response = try await app.sendRequest(
            .POST,
            "/approvals/\(approval.id.uuidString)/respond",
            headers: headers,
            body: byteBuffer(#"{"response":"B"}"#)
        )
        XCTAssertEqual(response.status, .ok)
        XCTAssertEqual(try response.content.decode(ApprovalResponse.self).response, "B")
    }

    func testHTTPAPIAcceptsMultipleSelections() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let app = try await makeApplication(service: fixture.service, token: fixture.token)
        defer { Task { try? await app.asyncShutdown() } }
        let approval = try await fixture.service.create(
            question: "Choose",
            options: ["A", "B", "C"],
            kind: .multiSelect
        )

        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: fixture.token)
        headers.contentType = .json
        let response = try await app.sendRequest(
            .POST,
            "/approvals/\(approval.id.uuidString)/respond",
            headers: headers,
            body: byteBuffer(#"{"responses":["A","C"]}"#)
        )

        XCTAssertEqual(response.status, .ok)
        let decoded = try response.content.decode(ApprovalResponse.self)
        XCTAssertEqual(decoded.kind, .multiSelect)
        XCTAssertEqual(decoded.responses, ["A", "C"])
    }

    func testHTTPAPIAcceptsMixedQuestionAnswers() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let app = try await makeApplication(service: fixture.service, token: fixture.token)
        defer { Task { try? await app.asyncShutdown() } }
        let approval = try await fixture.service.create(questions: [
            ApprovalQuestion(
                id: "choice",
                question: "Choose",
                kind: .singleSelect,
                options: ["A", "B"]
            ),
            ApprovalQuestion(id: "note", question: "Explain", kind: .text)
        ])

        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: fixture.token)
        headers.contentType = .json
        let response = try await app.sendRequest(
            .POST,
            "/approvals/\(approval.id.uuidString)/respond",
            headers: headers,
            body: byteBuffer(
                #"{"answers":[{"id":"choice","responses":["B"]},{"id":"note","responses":["Because"]}]}"#
            )
        )

        XCTAssertEqual(response.status, .ok)
        let decoded = try response.content.decode(ApprovalResponse.self)
        XCTAssertEqual(decoded.questions.map(\.responses), [["B"], ["Because"]])
    }

    func testApprovalPageDoesNotReplaceAnUnchangedOrDirtyForm() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let app = try await makeApplication(service: fixture.service, token: fixture.token)
        defer { Task { try? await app.asyncShutdown() } }

        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: fixture.token)
        let response = try await app.sendRequest(.GET, "/approvals", headers: headers)
        let html = try XCTUnwrap(
            response.body.getString(
                at: response.body.readerIndex,
                length: response.body.readableBytes
            )
        )

        XCTAssertEqual(response.status, .ok)
        XCTAssertTrue(html.contains("if (signature === renderedSignature) return;"))
        XCTAssertTrue(html.contains("if (formDirty && state.querySelector('form')) return;"))
        XCTAssertTrue(html.contains("form.addEventListener('focusin'"))
        XCTAssertTrue(html.contains("form.addEventListener('input'"))
        XCTAssertTrue(html.contains("input.required = textRequired"))
        XCTAssertTrue(html.contains("approval.questions.length === 1"))
        XCTAssertEqual(response.headers.first(name: "Cache-Control"), "no-store, no-cache, must-revalidate")
    }

    func testApprovalPageWrapsLongUnbrokenContentInsideCards() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let app = try await makeApplication(service: fixture.service, token: fixture.token)
        defer { Task { try? await app.asyncShutdown() } }

        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: fixture.token)
        let response = try await app.sendRequest(.GET, "/approvals", headers: headers)
        let html = try XCTUnwrap(
            response.body.getString(
                at: response.body.readerIndex,
                length: response.body.readableBytes
            )
        )

        XCTAssertEqual(response.status, .ok)
        XCTAssertTrue(html.contains(".question {"))
        XCTAssertTrue(html.contains("overflow-wrap: anywhere; word-break: break-word;"))
        XCTAssertTrue(html.contains(".option span { min-width: 0; overflow-wrap: anywhere;"))
        XCTAssertTrue(html.contains(".card { min-width: 0; max-width: 100%;"))
    }

    func testRemoteClaudeJobRunsAndPersistsResponse() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let service = RemoteClaudeJobService(
            repository: fixture.repository,
            runner: StubClaudeRunner(),
            workingDirectory: fixture.directory.path
        )
        try await service.start()

        let submitted = try await service.submit(prompt: "  Inspect the project  ")
        XCTAssertEqual(submitted.prompt, "Inspect the project")
        XCTAssertEqual(submitted.status, .queued)

        var completed: RemoteClaudeJob?
        for _ in 0..<100 {
            let current = try await service.job(id: submitted.id)
            if current?.status == .completed {
                completed = current
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(completed?.response, "Done: Inspect the project")
        XCTAssertEqual(completed?.sessionID, "stub-session")
        XCTAssertNotNil(completed?.startedAt)
        XCTAssertNotNil(completed?.completedAt)
    }

    func testRemoteClaudeHTTPPageQueuesRequest() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let claudeService = RemoteClaudeJobService(
            repository: fixture.repository,
            runner: StubClaudeRunner(),
            workingDirectory: fixture.directory.path
        )
        try await claudeService.start()
        let app = try await makeApplication(
            service: fixture.service,
            token: fixture.token,
            claudeService: claudeService
        )
        defer { Task { try? await app.asyncShutdown() } }

        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: fixture.token)
        let page = try await app.sendRequest(.GET, "/claude", headers: headers)
        XCTAssertEqual(page.status, .ok)
        XCTAssertTrue(
            page.body.getString(at: page.body.readerIndex, length: page.body.readableBytes)?
                .contains("Send to Claude") == true
        )
        XCTAssertTrue(page.body.string.contains(
            "fetch('/claude/usage'"
        ))
        XCTAssertTrue(page.body.string.contains(
            "appendJobOutput(article, job, 'job-prompt', job.prompt, 'prompt');"
        ))
        XCTAssertTrue(page.body.string.contains(".job-prompt.output-collapsed { max-height: 12em; }"))

        headers.contentType = .json
        let submitted = try await app.sendRequest(
            .POST,
            "/claude/jobs",
            headers: headers,
            body: byteBuffer(#"{"prompt":"Review Remote"}"#)
        )
        XCTAssertEqual(submitted.status, .ok)
        let submittedJob = try submitted.content.decode(RemoteClaudeJobResponse.self)
        XCTAssertEqual(submittedJob.prompt, "Review Remote")

        var completed = false
        for _ in 0..<100 {
            let response = try await app.sendRequest(.GET, "/claude/jobs", headers: headers)
            let jobs = try response.content.decode(RemoteClaudeJobListResponse.self).jobs
            if jobs.first(where: { $0.id == submittedJob.id })?.status == .completed {
                completed = true
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(completed)
    }

    func testLoginCookieSurvivesServerRestartAndRejectsTokenRotation() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let app = try await makeApplication(service: fixture.service, token: fixture.token)
        defer { Task { try? await app.asyncShutdown() } }

        let loginPage = try await app.sendRequest(.GET, "/login")
        let loginHTML = loginPage.body.string
        XCTAssertTrue(loginHTML.contains("name=\"username\""))
        XCTAssertTrue(loginHTML.contains("value=\"remote\""))
        XCTAssertTrue(loginHTML.contains("autocomplete=\"username\""))
        XCTAssertTrue(loginHTML.contains("autocomplete=\"current-password\""))

        let formHeaders: HTTPHeaders = ["Content-Type": "application/x-www-form-urlencoded"]
        let rejected = try await app.sendRequest(
            .POST,
            "/login",
            headers: formHeaders,
            body: byteBuffer("username=remote&token=wrong")
        )
        XCTAssertEqual(rejected.status, .unauthorized)

        let accepted = try await app.sendRequest(
            .POST,
            "/login",
            headers: formHeaders,
            body: byteBuffer("username=remote&token=\(fixture.token)")
        )
        XCTAssertTrue(accepted.status == .seeOther || accepted.status == .temporaryRedirect)
        let cookie = accepted.headers["Set-Cookie"].joined(separator: ";")
        XCTAssertTrue(cookie.contains("remote-auth="))
        XCTAssertTrue(cookie.lowercased().contains("httponly"))
        XCTAssertTrue(cookie.lowercased().contains("samesite=strict"))
        let cookiePair = try XCTUnwrap(cookie.split(separator: ";").first.map(String.init))

        var cookieHeaders = HTTPHeaders()
        cookieHeaders.add(name: .cookie, value: cookiePair)
        let restartedApp = try await makeApplication(
            service: fixture.service,
            token: fixture.token
        )
        let afterRestart = try await restartedApp.sendRequest(
            .GET,
            "/approvals",
            headers: cookieHeaders
        )
        XCTAssertEqual(afterRestart.status, .ok)
        try await restartedApp.asyncShutdown()

        let rotatedTokenApp = try await makeApplication(
            service: fixture.service,
            token: fixture.token + "-rotated"
        )
        let afterRotation = try await rotatedTokenApp.sendRequest(
            .GET,
            "/approvals",
            headers: cookieHeaders
        )
        XCTAssertTrue(afterRotation.status == .seeOther || afterRotation.status == .temporaryRedirect)
        try await rotatedTokenApp.asyncShutdown()
    }

    func testPushSubscriptionUpsertKeepsOneActiveDevice() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let original = try await fixture.repository.upsertPushSubscription(
            endpoint: "https://push.example/device",
            p256dh: "first-key",
            auth: "first-auth",
            applicationServerKey: "vapid-key",
            deviceLabel: "iPhone",
            now: now
        )
        let updated = try await fixture.repository.upsertPushSubscription(
            endpoint: "https://push.example/device",
            p256dh: "updated-key",
            auth: "updated-auth",
            applicationServerKey: "vapid-key",
            deviceLabel: "iPhone XR",
            now: now.addingTimeInterval(10)
        )

        let subscriptions = try await fixture.repository.activePushSubscriptions()
        XCTAssertEqual(subscriptions.count, 1)
        XCTAssertEqual(original.id, updated.id)
        XCTAssertEqual(subscriptions[0].p256dh, "updated-key")
        XCTAssertEqual(subscriptions[0].deviceLabel, "iPhone XR")
        XCTAssertEqual(original.vapidKeyFingerprint, updated.vapidKeyFingerprint)
        XCTAssertNotEqual(subscriptions[0].vapidKeyFingerprint, "vapid-key")
    }

    func testApprovalCreatesStablePushDeliveryAndLeaseRecoversAfterRestart() async throws {
        let fixture = try makeFixture(timeout: 300)
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await fixture.repository.upsertPushSubscription(
            endpoint: "https://push.example/device",
            p256dh: "device-key",
            auth: "device-auth",
            applicationServerKey: "vapid-key",
            deviceLabel: "iPhone",
            now: now
        )

        let approval = try await fixture.service.create(
            question: "Deploy?",
            options: ["Yes", "No"],
            now: now
        )
        let firstClaim = try await fixture.repository.claimNextPushDelivery(
            now: now,
            leaseDuration: 30
        )
        let first = try XCTUnwrap(firstClaim)

        XCTAssertEqual(first.notification.approvalID, approval.id)
        XCTAssertEqual(
            first.notification.tag,
            "remote-approval-\(approval.id.uuidString.lowercased())"
        )
        XCTAssertFalse(first.notification.body.contains("Deploy"))
        XCTAssertEqual(first.attemptCount, 1)

        let claimBeforeLeaseExpiry = try await fixture.repository.claimNextPushDelivery(
            now: now.addingTimeInterval(20),
            leaseDuration: 30
        )
        XCTAssertNil(claimBeforeLeaseExpiry)
        let recoveredClaim = try await fixture.repository.claimNextPushDelivery(
            now: now.addingTimeInterval(31),
            leaseDuration: 30
        )
        let recovered = try XCTUnwrap(recoveredClaim)
        XCTAssertEqual(recovered.deliveryID, first.deliveryID)
        XCTAssertEqual(recovered.notification.tag, first.notification.tag)
        XCTAssertEqual(recovered.attemptCount, 2)

        try await fixture.repository.completePushDelivery(
            id: recovered.deliveryID,
            now: now.addingTimeInterval(32)
        )
        let claimAfterCompletion = try await fixture.repository.claimNextPushDelivery(
            now: now.addingTimeInterval(60),
            leaseDuration: 30
        )
        XCTAssertNil(claimAfterCompletion)
    }

    func testInvalidPushSubscriptionIsDeactivated() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await fixture.repository.upsertPushSubscription(
            endpoint: "https://push.example/device",
            p256dh: "device-key",
            auth: "device-auth",
            applicationServerKey: nil,
            deviceLabel: nil,
            now: now
        )
        _ = try await fixture.service.create(
            question: "Continue?",
            options: ["Yes", "No"],
            now: now
        )
        let pendingClaim = try await fixture.repository.claimNextPushDelivery(
            now: now,
            leaseDuration: 30
        )
        let claim = try XCTUnwrap(pendingClaim)

        try await fixture.repository.failPushDelivery(
            id: claim.deliveryID,
            now: now,
            error: "gone",
            deactivateSubscription: true
        )

        let subscriptions = try await fixture.repository.activePushSubscriptions()
        XCTAssertTrue(subscriptions.isEmpty)
    }

    func testManuallyDisabledSubscriptionDoesNotReceiveAnOldDeliveryAfterReactivation() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_100)
        _ = try await fixture.repository.upsertPushSubscription(
            endpoint: "https://push.example/device",
            p256dh: "device-key",
            auth: "device-auth",
            applicationServerKey: "vapid-key",
            deviceLabel: "iPhone",
            now: now
        )
        _ = try await fixture.service.create(
            question: "Old request",
            options: ["Yes", "No"],
            now: now
        )
        let leasedDelivery = try await fixture.repository.claimNextPushDelivery(
            now: now,
            leaseDuration: 30
        )
        XCTAssertNotNil(leasedDelivery)

        try await fixture.repository.deactivatePushSubscription(
            endpoint: "https://push.example/device",
            now: now.addingTimeInterval(1)
        )
        _ = try await fixture.repository.upsertPushSubscription(
            endpoint: "https://push.example/device",
            p256dh: "new-device-key",
            auth: "new-device-auth",
            applicationServerKey: "vapid-key",
            deviceLabel: "iPhone",
            now: now.addingTimeInterval(2)
        )

        let oldDelivery = try await fixture.repository.claimNextPushDelivery(
            now: now.addingTimeInterval(60),
            leaseDuration: 30
        )
        XCTAssertNil(oldDelivery)
    }

    func testPushWorkerRetriesThenDeliversWithoutChangingTheNotificationTag() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_200)
        _ = try await fixture.repository.upsertPushSubscription(
            endpoint: "https://push.example/device",
            p256dh: "device-key",
            auth: "device-auth",
            applicationServerKey: "vapid-key",
            deviceLabel: "iPhone",
            now: now
        )
        _ = try await fixture.service.create(
            question: "Private question must not enter push payload",
            options: ["Yes", "No"],
            now: now
        )
        let sender = SequencePushSender(results: [.retryable("temporary"), .delivered])
        let worker = RemotePushWorker(
            repository: fixture.repository,
            sender: sender,
            configuration: .init(pollInterval: .milliseconds(10), maximumAttempts: 3)
        )

        let firstAttempt = try await worker.processNext(now: now)
        let beforeRetry = try await worker.processNext(now: now.addingTimeInterval(0.5))
        let secondAttempt = try await worker.processNext(now: now.addingTimeInterval(1))
        let afterDelivery = try await worker.processNext(now: now.addingTimeInterval(2))
        XCTAssertTrue(firstAttempt)
        XCTAssertFalse(beforeRetry)
        XCTAssertTrue(secondAttempt)
        XCTAssertFalse(afterDelivery)

        let notifications = await sender.notifications
        XCTAssertEqual(notifications.count, 2)
        XCTAssertEqual(notifications[0].tag, notifications[1].tag)
        XCTAssertFalse(notifications[0].body.contains("Private question"))
        let activeSubscriptions = try await fixture.repository.activePushSubscriptions()
        XCTAssertEqual(activeSubscriptions.count, 1)
    }

    func testPushWorkerPermanentFailureDoesNotAffectTheApproval() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_300)
        _ = try await fixture.repository.upsertPushSubscription(
            endpoint: "https://push.example/device",
            p256dh: "device-key",
            auth: "device-auth",
            applicationServerKey: "vapid-key",
            deviceLabel: nil,
            now: now
        )
        let approval = try await fixture.service.create(
            question: "Still pending?",
            options: ["Yes", "No"],
            now: now
        )
        let sender = SequencePushSender(results: [.permanentFailure("rejected")])
        let worker = RemotePushWorker(repository: fixture.repository, sender: sender)

        let processed = try await worker.processNext(now: now)
        let persistedApproval = try await fixture.service.approval(id: approval.id)
        XCTAssertTrue(processed)
        XCTAssertEqual(persistedApproval?.status, .pending)
    }

    func testNonPendingApprovalsDoNotProducePushDeliveries() async throws {
        let fixture = try makeFixture(timeout: 1)
        defer { fixture.remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_400)
        _ = try await fixture.repository.upsertPushSubscription(
            endpoint: "https://push.example/device",
            p256dh: "device-key",
            auth: "device-auth",
            applicationServerKey: "vapid-key",
            deviceLabel: nil,
            now: now
        )
        _ = try await fixture.service.create(
            question: "Already expired?",
            options: ["Yes", "No"],
            now: now
        )
        let answered = try await fixture.service.create(
            question: "Already answered?",
            options: ["Yes", "No"],
            now: now
        )
        _ = try await fixture.service.respond(
            id: answered.id,
            response: "Yes",
            now: now.addingTimeInterval(0.1)
        )
        let cancelled = try await fixture.service.create(
            question: "Already cancelled?",
            options: ["Yes", "No"],
            now: now
        )
        try await fixture.service.cancel(
            id: cancelled.id,
            now: now.addingTimeInterval(0.1)
        )

        let claim = try await fixture.repository.claimNextPushDelivery(
            now: now.addingTimeInterval(2),
            leaseDuration: 30
        )
        XCTAssertNil(claim)
    }

    func testPWAResourcesHaveExpectedContentTypesAndScope() async throws {
        XCTAssertNotNil(RemoteBundledResource.url(name: "claude-sessions", extension: "mjs"))
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let app = try await makeApplication(service: fixture.service, token: fixture.token)
        defer { Task { try? await app.asyncShutdown() } }

        let manifest = try await app.sendRequest(.GET, "/manifest.webmanifest")
        XCTAssertEqual(manifest.status, .ok)
        XCTAssertEqual(manifest.headers.first(name: .contentType), "application/manifest+json")
        XCTAssertTrue(manifest.body.string.contains("\"name\": \"Remote\""))
        XCTAssertTrue(manifest.body.string.contains("\"scope\": \"/\""))

        let worker = try await app.sendRequest(.GET, "/service-worker.js")
        XCTAssertEqual(worker.status, .ok)
        XCTAssertEqual(worker.headers.first(name: .contentType), "text/javascript; charset=utf-8")
        XCTAssertEqual(worker.headers.first(name: .cacheControl), "no-cache")
        XCTAssertTrue(worker.body.string.contains("remote-approval"))
        XCTAssertTrue(worker.body.string.contains("renotify: false"))

        let icon = try await app.sendRequest(.GET, "/assets/remote-icon.svg")
        XCTAssertEqual(icon.status, .ok)
        XCTAssertEqual(icon.headers.first(name: .contentType), "image/svg+xml")

        for path in [
            "/assets/remote-icon-192.png",
            "/assets/remote-icon-512.png",
            "/assets/apple-touch-icon.png",
        ] {
            let png = try await app.sendRequest(.GET, path)
            XCTAssertEqual(png.status, .ok)
            XCTAssertEqual(png.headers.first(name: .contentType), "image/png")
            XCTAssertGreaterThan(png.body.readableBytes, 100)
        }
    }

    func testVAPIDConfigurationIsStableAcrossSenderRestart() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteVAPIDTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configurationURL = directory.appendingPathComponent("vapid.json")
        let configuration = """
        {
          "contactInformation": "mailto:test@example.com",
          "expirationDuration": 79200,
          "primaryKey": "FniTgSrf0l+BdfeC6LiblKXBbY4LQm0S+4STNCoJI+0=",
          "validityDuration": 72000
        }
        """
        try Data(configuration.utf8).write(to: configurationURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: configurationURL.path
        )
        let app = try await Application.make(.testing)
        defer { Task { try? await app.asyncShutdown() } }

        let firstKey: String
        do {
            firstKey = try RemoteWebPushSender(
                configurationPath: configurationURL.path,
                logger: app.logger
            ).publicKey
        }
        let secondKey = try RemoteWebPushSender(
            configurationPath: configurationURL.path,
            logger: app.logger
        ).publicKey

        XCTAssertEqual(firstKey, secondKey)
        XCTAssertFalse(firstKey.isEmpty)
        XCTAssertFalse(firstKey.contains("FniTgSrf0l"))
    }

    func testHTTPSAuthorizationUsesSecureCookieAndRejectsMissingCSRF() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let app = try await Application.make(.testing)
        let authorization = ApprovalHTTPAuthorization(
            token: fixture.token,
            secureCookies: true,
            publicOrigin: URL(string: "https://remote.example")!
        )
        configureApprovalHTTPRoutes(
            app: app,
            service: fixture.service,
            authorization: authorization
        )
        defer { Task { try? await app.asyncShutdown() } }

        let formHeaders: HTTPHeaders = ["Content-Type": "application/x-www-form-urlencoded"]
        let accepted = try await app.sendRequest(
            .POST,
            "/login",
            headers: formHeaders,
            body: byteBuffer("username=remote&token=\(fixture.token)")
        )
        let setCookie = accepted.headers["Set-Cookie"].joined(separator: ";")
        XCTAssertTrue(setCookie.lowercased().contains("secure"))
        XCTAssertEqual(accepted.headers.first(name: "X-Content-Type-Options"), nil)
        let cookiePair = try XCTUnwrap(setCookie.split(separator: ";").first.map(String.init))

        let loginPage = try await app.sendRequest(.GET, "/login")
        XCTAssertEqual(loginPage.headers.first(name: "X-Content-Type-Options"), "nosniff")
        XCTAssertTrue(
            loginPage.headers.first(name: "Content-Security-Policy")?.contains("frame-ancestors 'none'") == true
        )

        let approval = try await fixture.service.create(question: "Choose", options: ["A", "B"])
        var cookieHeaders = HTTPHeaders()
        cookieHeaders.add(name: .cookie, value: cookiePair)
        cookieHeaders.contentType = .json
        let rejected = try await app.sendRequest(
            .POST,
            "/approvals/\(approval.id.uuidString)/respond",
            headers: cookieHeaders,
            body: byteBuffer(#"{"response":"A"}"#)
        )
        XCTAssertEqual(rejected.status, .forbidden)

        cookieHeaders.replaceOrAdd(name: "X-CSRF-Token", value: authorization.csrfTokenValue)
        cookieHeaders.replaceOrAdd(name: .origin, value: "https://remote.example")
        let acceptedMutation = try await app.sendRequest(
            .POST,
            "/approvals/\(approval.id.uuidString)/respond",
            headers: cookieHeaders,
            body: byteBuffer(#"{"response":"A"}"#)
        )
        XCTAssertEqual(acceptedMutation.status, .ok)
    }

    func testPushAPIRequiresAuthorizationAndUpsertsSubscription() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let app = try await Application.make(.testing)
        configureApprovalHTTPRoutes(
            app: app,
            service: fixture.service,
            authorization: ApprovalHTTPAuthorization(token: fixture.token),
            push: RemotePushHTTPContext(
                repository: fixture.repository,
                publicKey: "cccccccccccccccccccccccccccccccc"
            )
        )
        defer { Task { try? await app.asyncShutdown() } }

        let publicKey = try await app.sendRequest(.GET, "/api/push/vapid-public-key")
        XCTAssertEqual(publicKey.status, .ok)
        XCTAssertEqual(
            try publicKey.content.decode(RemotePushPublicKeyResponse.self).publicKey,
            "cccccccccccccccccccccccccccccccc"
        )
        let unauthorized = try await app.sendRequest(.GET, "/api/push/status")
        XCTAssertEqual(unauthorized.status, .unauthorized)

        var headers = HTTPHeaders()
        headers.bearerAuthorization = .init(token: fixture.token)
        headers.contentType = .json
        let subscription = """
        {
          "endpoint": "https://push.example/device",
          "keys": {
            "p256dh": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "auth": "bbbbbbbbbbbbbbbb"
          },
          "applicationServerKey": "cccccccccccccccccccccccccccccccc",
          "deviceLabel": "iPhone"
        }
        """
        let outdatedSubscription = subscription.replacingOccurrences(
            of: "cccccccccccccccccccccccccccccccc",
            with: "dddddddddddddddddddddddddddddddd"
        )
        let outdated = try await app.sendRequest(
            .POST,
            "/api/push/subscribe",
            headers: headers,
            body: byteBuffer(outdatedSubscription)
        )
        XCTAssertEqual(outdated.status, .conflict)
        let subscriptionsAfterMismatch = try await fixture.repository.activePushSubscriptions()
        XCTAssertTrue(subscriptionsAfterMismatch.isEmpty)

        let registered = try await app.sendRequest(
            .POST,
            "/api/push/subscribe",
            headers: headers,
            body: byteBuffer(subscription)
        )
        XCTAssertEqual(registered.status, .ok)
        XCTAssertEqual(
            try registered.content.decode(RemotePushStatusResponse.self).activeSubscriptions,
            1
        )

        let disabled = try await app.sendRequest(
            .DELETE,
            "/api/push/subscribe",
            headers: headers,
            body: byteBuffer(#"{"endpoint":"https://push.example/device"}"#)
        )
        XCTAssertEqual(disabled.status, .ok)
        XCTAssertEqual(
            try disabled.content.decode(RemotePushStatusResponse.self).activeSubscriptions,
            0
        )
        let disabledAgain = try await app.sendRequest(
            .DELETE,
            "/api/push/subscribe",
            headers: headers,
            body: byteBuffer(#"{"endpoint":"https://push.example/device"}"#)
        )
        XCTAssertEqual(disabledAgain.status, .ok)
        XCTAssertEqual(
            try disabledAgain.content.decode(RemotePushStatusResponse.self).activeSubscriptions,
            0
        )
    }

    private func makeFixture(
        timeout: TimeInterval = 5,
        pollInterval: Duration = .milliseconds(20),
        resumableTimeout: TimeInterval = ApprovalService.defaultResumableTimeout,
        resumableWaitTimeout: TimeInterval = ApprovalService.defaultResumableWaitTimeout
    ) throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteTests-\(UUID().uuidString)", isDirectory: true)
        let repository = try SQLiteApprovalRepository(
            path: directory.appendingPathComponent("approval.sqlite").path
        )
        return Fixture(
            service: ApprovalService(
                repository: repository,
                timeout: timeout,
                resumableTimeout: resumableTimeout,
                resumableWaitTimeout: resumableWaitTimeout,
                pollInterval: pollInterval
            ),
            repository: repository,
            directory: directory,
            token: "test-token-that-is-at-least-32-characters"
        )
    }

    func testEnergyBotDesktopModeUsesVisibleAppServerThread() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let path = fixture.directory.resolvingSymlinksInPath().path
        let script = fixture.directory.appendingPathComponent("desktop-thread")
        let id = UUID().uuidString
        try """
        #!/bin/sh
        case "$1" in
          app-server)
            count=0
            while IFS= read -r line; do
              count=$((count + 1))
              case "$count" in
                1) printf '%s\\n' '{"id":1,"result":{}}' ;;
                3) printf '%s\\n' '{"id":2,"result":{"data":[{"id":"project-id","roots":[{"path":"\(path)"}]}]}}' ;;
                4)
                  printf '%s\\n' '{"id":3,"result":{"thread":{"id":"\(id)","projectId":"project-id"}}}' ;;
                5)
                  case "$line" in
                    *Visible*) printf '%s\\n' '{"id":4,"result":{}}' ;;
                    *) printf 'unexpected request: %s\\n' "$line" >&2; exit 20 ;;
                  esac
                  ;;
                6)
                  printf '%s\\n' '{"method":"turn/completed","params":{"threadId":"\(id)","turn":{"id":"turn","status":"completed","items":[{"type":"agentMessage","text":"Visible"}]}}}'
                  printf '%s\\n' '{"id":5,"result":{"turn":{"id":"turn","status":"inProgress","items":[]}}}'
                  ;;
              esac
            done
            ;;
        esac
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let project = RemoteProject(name: "Test", path: path)
        let job = RemoteClaudeJob(id: UUID(), prompt: "Visible", workingDirectory: path,
                                  status: .running, createdAt: Date(), agent: "codex")
        let runner = RemoteAgentRunner(
            claude: ClaudeCLIRunner(executablePath: script.path), codexPath: script.path,
            projects: [project], newThreadSource: "desktop"
        )

        let result = try await runner.run(job: job)

        XCTAssertEqual(result, .init(response: "Visible", sessionID: id))
    }

    private func makeApplication(
        service: ApprovalService,
        token: String,
        claudeService: RemoteClaudeJobService? = nil
    ) async throws -> Application {
        let app = try await Application.make(.testing)
        configureApprovalHTTPRoutes(
            app: app,
            service: service,
            authorization: ApprovalHTTPAuthorization(token: token),
            claudeService: claudeService
        )
        return app
    }

    private func byteBuffer(_ string: String) -> ByteBuffer {
        var buffer = ByteBufferAllocator().buffer(capacity: string.utf8.count)
        buffer.writeString(string)
        return buffer
    }
}

private actor TestUsageReader: RemoteUsageReading {
    private(set) var calls = 0
    func read(agent: String) async throws -> RemoteUsageReport {
        calls += 1
        return RemoteUsageReport(text: "fixture usage")
    }
}

private struct TestConversationReader: RemoteConversationsReading {
    let rows: [RemoteConversation]
    func list(agent: String, projects: [String], knownRemoteIDs: Set<String>) async throws -> [RemoteConversation] { rows }
}

private struct Fixture: Sendable {
    let service: ApprovalService
    let repository: SQLiteApprovalRepository
    let directory: URL
    let token: String

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

private struct StubClaudeRunner: RemoteClaudeJobRunning {
    func run(job: RemoteClaudeJob) async throws -> RemoteClaudeJobResult {
        try await Task.sleep(for: .milliseconds(10))
        return RemoteClaudeJobResult(
            response: "Done: \(job.prompt)",
            sessionID: job.sessionID ?? "stub-session"
        )
    }
}

private actor BlockingJobRunner: RemoteClaudeJobRunning {
    private(set) var wasCancelled = false

    func run(job: RemoteClaudeJob) async throws -> RemoteClaudeJobResult {
        do {
            try await Task.sleep(for: .seconds(60))
            return RemoteClaudeJobResult(response: "Unexpected completion", sessionID: job.sessionID)
        } catch is CancellationError {
            wasCancelled = true
            throw CancellationError()
        }
    }
}

private actor SequencePushSender: RemotePushSending {
    private var results: [RemotePushSendResult]
    private(set) var notifications: [RemotePushNotification] = []

    init(results: [RemotePushSendResult]) {
        self.results = results
    }

    func send(
        _ notification: RemotePushNotification,
        to subscription: RemotePushSubscription
    ) async -> RemotePushSendResult {
        notifications.append(notification)
        guard !results.isEmpty else {
            return .permanentFailure("No test result was configured.")
        }
        return results.removeFirst()
    }
}
