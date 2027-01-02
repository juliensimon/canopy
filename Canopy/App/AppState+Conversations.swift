import Foundation

/// Following each tab's agent from one conversation to the next.
extension AppState {
    /// Finds out which conversation a tab is on now, and records it.
    ///
    /// Called when a terminal goes quiet after something that could have
    /// changed it, never on a timer.
    func refreshConversation(for sessionId: UUID) {
        guard let session = sessions.first(where: { $0.id == sessionId }),
              let agent = Agents.adapter(for: session.agent),
              let terminal = terminalSessions[sessionId] else { return }
        if agent.kind == .claude {
            refreshClaudeIdentities(for: sessionId)
            return
        }
        // In a terminal the user can quit one agent and start another. Only
        // what the program in front says about itself counts: Vibe is called
        // Python and Pi is started by a script.
        guard terminal.agentInFront == agent.reportedName,
              case .program(let group) = terminal.foreground() else { return }

        // Any program in the tab can write a report. So the agent itself has to
        // know the conversation, in this folder.
        let reported = terminal.reportedConversationId.flatMap { id in
            agent.conversationExists(id, folder: session.workingDirectory, in: knownEnvironment) == true ? id : nil
        }
        let found = reported
            ?? agent.conversationId(openFiles: openFiles(group, agent.hasServer))
            ?? conversation(of: session, agent: agent, writtenIn: terminal.lastTurn)
        guard let found, agent.isValidId(found), !isSame(found, session.agentSessionId),
              !isHeld(found, besides: sessionId) else { return }
        assignConversationId(found, to: sessionId)
    }

    /// For an agent that gives no sign: the one conversation its last turn can
    /// have been in. With two it stays where it is, and the next turn tells.
    private func conversation(
        of session: SessionInfo, agent: any AgentAdapter, writtenIn turn: ClosedRange<Date>?
    ) -> String? {
        guard let agentEnvironment, let turn else { return nil }
        let found = agent.conversationIds(
            folder: session.workingDirectory, writtenIn: turn, insteadOf: session.agentSessionId, in: agentEnvironment
        ).filter { !isHeld($0, besides: session.id) }
        return found.count == 1 ? found[0] : nil
    }

    /// The conversation to go on with in a folder. Nil if a tab is already on it:
    /// the new one then starts its own.
    func latestClaudeConversation(in folder: String) -> String? {
        ClaudeSessionFinder.findLatestSessionId(
            for: folder, claudeFolder: agentEnvironment?.folder(.claude) ?? ClaudeSessionFinder.standardClaudeFolder
        ).flatMap { isHeld($0) ? nil : $0 }
    }

    /// Whether another open tab is on this conversation. Two agents writing to
    /// one conversation damage it.
    func isHeld(_ id: String, besides sessionId: UUID? = nil) -> Bool {
        sessions.contains { $0.id != sessionId && isSame(id, $0.agentSessionId) }
    }

    /// UUIDs are written in both cases. OpenCode's ids are not UUIDs, and there
    /// the case matters.
    func isSame(_ id: String, _ other: String?) -> Bool {
        guard let other else { return false }
        return id == other || (UUID(uuidString: id).map { $0 == UUID(uuidString: other) } ?? false)
    }
}
