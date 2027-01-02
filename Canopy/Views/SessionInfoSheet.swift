import SwiftUI

/// Sheet showing detailed info about a session.
struct SessionInfoSheet: View {
    let session: SessionInfo
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) var dismiss
    @State private var usage: (count: TokenCount, models: [String])?
    @State private var usageFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Session Info")
                .font(.title2)
                .fontWeight(.bold)

            VStack(alignment: .leading, spacing: 10) {
                infoRow("Name", session.name)
                copiableRow("Working Directory", session.workingDirectory)
                infoRow("Created", session.createdAt.formatted(date: .abbreviated, time: .shortened))
                infoRow("Agent", session.agentName)
                infoRow("Type", session.isWorktreeSession ? "Worktree" : "Plain")
                // How this session is actually isolated. Both of these are
                // per-session overridable and were invisible once the session
                // was running, so a tab could be less sandboxed than the user
                // believed with no way to check.
                infoRow("Sandbox", appState.currentSandbox(for: session).displayName)
                if let folders = appState.terminalSessions[session.id]?.runningAdditions {
                    if !folders.writable.isEmpty { copiableRow("May also change", folders.writable.joined(separator: "\n")) }
                    if folders.allowsPush { infoRow("May push", "With your SSH agent and GitHub sign-in") }
                    if !folders.hidden.isEmpty { copiableRow("Can't read", folders.hidden.joined(separator: "\n")) }
                }
                infoRow("\(session.agentName) flags", flagsDescription)

                if let branch = session.branchName {
                    copiableRow("Branch", branch)
                }
                if let wtPath = session.worktreePath {
                    copiableRow("Worktree Path", wtPath)
                }
                if let id = session.agentSessionId {
                    copiableRow("\(session.agentName) conversation", id)
                }
                if let usage {
                    Divider()
                    // As in the Usage view, for the whole conversation.
                    infoRow("Tokens used", "\((usage.count.input + usage.count.cacheWrite).formatted()) in, \(usage.count.output.formatted()) out")
                    infoRow("Re-read from cache", usage.count.cacheRead.formatted())
                    if !usage.models.isEmpty {
                        infoRow("Model\(usage.models.count > 1 ? "s" : "")", usage.models.joined(separator: ", "))
                    }
                } else if usageFailed {
                    Divider()
                    infoRow("Tokens used", "Could not be read")
                }
            }

            Spacer()

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500)
        .frame(minHeight: 260)
        .textSelection(.enabled)
        .task {
            guard let id = session.agentSessionId else { return }
            let environment = await appState.loadAgentEnvironment()
            usage = await Task.detached {
                try? UsageService.conversation(kind: session.agent, id: id, folder: session.workingDirectory, in: environment)
            }.value
            usageFailed = usage == nil
        }
    }

    /// Blank flags are a real, deliberate state (a session may set "" to mean
    /// "no flags"), and an empty row reads as a rendering bug.
    private var flagsDescription: String {
        let flags = appState.effectiveFlags(for: session)
            .trimmingCharacters(in: .whitespaces)
        return flags.isEmpty ? "None" : flags
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private func copiableRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(value)
                    .font(.system(size: 12, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Button(action: {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                }) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Copy to clipboard")
            }
        }
    }
}
