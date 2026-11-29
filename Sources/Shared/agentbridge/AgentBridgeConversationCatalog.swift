import Foundation

public struct RetiredConversationSuccessor: Sendable, Equatable {
    public let sessionID: String
    public let retiredAt: Double

    public init(sessionID: String, retiredAt: Double) {
        self.sessionID = sessionID
        self.retiredAt = retiredAt
    }
}

public protocol AgentBridgeConversationRepository: Sendable {
    func conversationSessionIDs(agent: String, project: String) async throws -> [String]
    func retiredConversationSessionIDs(agent: String, project: String) async throws -> Set<String>
    func retiredConversationSuccessors(agent: String, project: String) async throws -> [RetiredConversationSuccessor]
}

public protocol AgentBridgeConversationCatalogReading: Sendable {
    func list(agent: String, project: String) async throws -> [RemoteConversation]
    func listIncludingRetired(agent: String, project: String) async throws -> [RemoteConversation]
    func validate(agent: String, project: String, id: String) async throws -> RemoteConversation
    func openClaudeProjectChoices() async throws -> [RemoteProjectChoice]
}

public extension AgentBridgeConversationCatalogReading {
    func listIncludingRetired(agent: String, project: String) async throws -> [RemoteConversation] {
        try await list(agent: agent, project: project)
    }
}

extension RemoteConversationCatalog: AgentBridgeConversationCatalogReading {}

/// EnergyBot's bridge-specific conversation catalog. The original Remote catalog
/// intentionally hides retired conversations; the bridge additionally exposes the
/// recorded successor when Codex no longer returns that continuation from thread/list.
public actor AgentBridgeConversationCatalog: AgentBridgeConversationCatalogReading {
    private let reader: any RemoteConversationsReading
    private let repository: any AgentBridgeConversationRepository
    private let projectRegistry: RemoteProjectRegistry

    public init(
        reader: any RemoteConversationsReading,
        repository: any AgentBridgeConversationRepository,
        projectRegistry: RemoteProjectRegistry
    ) {
        self.reader = reader
        self.repository = repository
        self.projectRegistry = projectRegistry
    }

    public func list(agent: String, project: String) async throws -> [RemoteConversation] {
        try await list(agent: agent, project: project, includeRetired: false)
    }

    public func listIncludingRetired(agent: String, project: String) async throws -> [RemoteConversation] {
        try await list(agent: agent, project: project, includeRetired: true)
    }

    private func list(agent: String, project: String, includeRetired: Bool) async throws -> [RemoteConversation] {
        guard ["codex", "claude"].contains(agent) else {
            throw RemoteConversationError.unavailable
        }
        let projects = await projectRegistry.projects()
        let canonical = try await projectRegistry.resolve(project)
        let registered = projects.first {
            URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardizedFileURL.path == canonical
        }
        let paths = Set(([canonical] + (registered?.chatPaths ?? [])).filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path })
        let known = try await repository.conversationSessionIDs(agent: agent, project: canonical)
        let retired = try await repository.retiredConversationSessionIDs(agent: agent, project: canonical)
        let successors = try await repository.retiredConversationSuccessors(agent: agent, project: canonical)
            .filter { UUID(uuidString: $0.sessionID) != nil && !retired.contains($0.sessionID) }
            .map {
                RemoteConversation(
                    id: $0.sessionID,
                    title: "Продолжение чата",
                    project: canonical,
                    updatedAt: $0.retiredAt,
                    busy: false,
                    open: false,
                    // A successor created by the old bridge was classified as
                    // `remote`, so Codex Desktop does not list it. Force one
                    // migration run after the fix; the new successor is then
                    // created through the Desktop app-server and becomes visible.
                    historyBytes: RemoteAgentRunner.codexRotationThresholdBytes + 1
                )
            }
        var result = try await reader.list(agent: agent, projects: paths.sorted(), knownRemoteIDs: Set(known)).filter {
            UUID(uuidString: $0.id) != nil && paths.contains($0.project) && (includeRetired || !retired.contains($0.id))
        }
        let existingIDs = Set(result.map(\.id))
        result.append(contentsOf: successors.filter { !existingIDs.contains($0.id) })
        return result.sorted {
            $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt
        }
    }

    public func validate(agent: String, project: String, id: String) async throws -> RemoteConversation {
        if let target = try await list(agent: agent, project: project).first(where: { $0.id == id }) {
            return target
        }

        // A project binding may intentionally keep using the visible Desktop chat
        // after the bridge has recorded it as retired. The public list hides retired
        // chats so they are not selected as a new default, but rejecting an explicit
        // persisted binding makes every next MAX request fail with HTTP 409. Re-read
        // only that retired ID and keep the normal project/path checks in place.
        let projects = await projectRegistry.projects()
        let canonical = try await projectRegistry.resolve(project)
        let retired = try await repository.retiredConversationSessionIDs(agent: agent, project: canonical)
        guard retired.contains(id) else { throw RemoteConversationError.missing }
        let registered = projects.first {
            URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardizedFileURL.path == canonical
        }
        let paths = Set(([canonical] + (registered?.chatPaths ?? [])).filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path })
        let known = try await repository.conversationSessionIDs(agent: agent, project: canonical)
        guard let target = try await reader.list(agent: agent, projects: paths.sorted(), knownRemoteIDs: Set(known))
            .first(where: { $0.id == id && paths.contains($0.project) }) else {
            throw RemoteConversationError.missing
        }
        return target
    }

    public func openClaudeProjectChoices() async throws -> [RemoteProjectChoice] {
        let projects = await projectRegistry.projects()
        var pathOwners: [String: RemoteProject] = [:]
        var lookupPaths = Set<String>()
        var knownIDs = Set<String>()
        for project in projects {
            let canonical = URL(fileURLWithPath: project.path).resolvingSymlinksInPath().standardizedFileURL.path
            pathOwners[canonical] = pathOwners[canonical] ?? project
            lookupPaths.insert(canonical)
            for alias in project.chatPaths ?? [] where alias.hasPrefix("/") {
                let resolved = URL(fileURLWithPath: alias).resolvingSymlinksInPath().standardizedFileURL.path
                pathOwners[resolved] = pathOwners[resolved] ?? project
                lookupPaths.insert(resolved)
            }
            knownIDs.formUnion(try await repository.conversationSessionIDs(agent: "claude", project: canonical))
        }

        let rows = try await reader.list(agent: "claude", projects: lookupPaths.sorted(), knownRemoteIDs: knownIDs)
        var representedPaths = Set<String>()
        var choices: [RemoteProjectChoice] = []
        for row in rows.filter({ $0.open == true }).sorted(by: {
            $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt
        }) {
            guard UUID(uuidString: row.id) != nil, let owner = pathOwners[row.project] else { continue }
            let executionPath = URL(fileURLWithPath: owner.path).resolvingSymlinksInPath().standardizedFileURL.path
            representedPaths.insert(executionPath)
            choices.append(RemoteProjectChoice(name: row.title, path: executionPath, sessionID: row.id))
        }
        return choices
    }
}
