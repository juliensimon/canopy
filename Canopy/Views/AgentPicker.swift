import SwiftUI

/// A menu of the agents. One that is not installed is there, greyed out.
struct AgentPicker: View {
    /// Nil follows the default, where there is one to follow.
    @Binding var selection: AgentKind?
    let choices: [AgentChoice]
    /// The default that nil stands for.
    var inherited: AgentKind?

    var body: some View {
        Picker("Agent", selection: checked) {
            if let inherited {
                Text("Use default (\(inherited.displayName))").tag(AgentKind?.none)
                Divider()
            }
            ForEach(choices) { choice in
                Text(choice.label)
                    .tag(AgentKind?.some(choice.kind))
                    .selectionDisabled(!choice.canBeChosen)
            }
        }
    }

    var checked: Binding<AgentKind?> {
        Binding(get: { selection }, set: { new in
            guard new == nil || choices.contains(where: { $0.kind == new && $0.canBeChosen }) else { return }
            selection = new
        })
    }
}

/// How to get an agent. Canopy does not install any.
struct InstallHint: View {
    @EnvironmentObject private var appState: AppState
    let agent: AgentKind
    @State private var isChecking = false
    @State private var isCopied = false

    var body: some View {
        if let command = Agents.adapter(for: agent)?.installCommand {
            HStack(spacing: 8) {
                Text(command)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(command)
                Button(isCopied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                    isCopied = true
                }
                .accessibilityLabel("Copy the command that installs \(agent.displayName)")
                Button(isChecking ? "Checking…" : "Check Again") {
                    isChecking = true
                    Task {
                        await appState.loadAgentEnvironment(again: true)
                        isChecking = false
                    }
                }
                .disabled(isChecking)
            }
            .controlSize(.small)
        }
    }
}

/// The agent chosen below an open panel.
@MainActor final class PanelAgentChoice: ObservableObject {
    @Published var agent: AgentKind
    init(_ agent: AgentKind) { self.agent = agent }
}

struct PanelAgentPicker: View {
    @ObservedObject var choice: PanelAgentChoice
    let choices: [AgentChoice]

    var body: some View {
        AgentPicker(selection: Binding(get: { choice.agent }, set: { if let new = $0 { choice.agent = new } }), choices: choices)
            .fixedSize()
            .padding(12)
            .frame(maxWidth: .infinity)
    }
}
