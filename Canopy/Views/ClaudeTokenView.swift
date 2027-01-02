import SwiftUI

/// Where the person gives Claude a sign-in for Canopy's sandbox. In a tab that
/// waits for it, and in the settings.
struct ClaudeTokenField: View {
    let button: String
    @EnvironmentObject var appState: AppState
    @State private var text = ""
    @State private var problem: String?
    @State private var isSaving = false
    var onSave: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SecureField("Token", text: $text, prompt: Text("sk-ant-oat…"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .accessibilityLabel("Claude's token for the sandbox")
                    .onSubmit(save)
                Button(button, action: save)
                    .disabled(isSaving || text.allSatisfy(\.isWhitespace))
            }
            if let problem {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func save() {
        guard !isSaving, !text.allSatisfy(\.isWhitespace) else { return }
        isSaving = true
        Task {
            problem = await appState.saveClaudeToken(text)
            isSaving = false
            if problem == nil {
                text = ""
                onSave()
            }
        }
    }
}

/// How to get the token.
struct ClaudeTokenSteps: View {
    static let command = "claude setup-token"

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text("1. In a terminal, run")
                Text(Self.command)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.command, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy the command")
                .accessibilityLabel("Copy the command")
            }
            Text("2. Sign in in the browser. It needs a Claude subscription.")
            Text("3. Copy the token it prints, and paste it here:")
        }
        .font(.callout)
    }
}

/// The settings' part of it.
struct ClaudeTokenSetting: View {
    @EnvironmentObject var appState: AppState
    @State private var isSaved: Bool?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Claude's sign-in for the sandbox")
                .font(.subheadline)
                .fontWeight(.medium)
            if isSaved == true {
                HStack {
                    Label("A token is saved in your Keychain.", systemImage: "checkmark.circle")
                        .font(.callout)
                    Button("Remove", action: remove)
                }
            } else {
                ClaudeTokenSteps()
                ClaudeTokenField(button: "Save Token") { check() }
            }
            Text("Needed once, because the sandbox closes the Keychain with Claude's usual sign-in. Not needed with an API key.")
                .font(.caption)
                .foregroundStyle(.tertiary)
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
        }
        .onAppear(perform: check)
    }

    private func check() {
        let store = appState.claudeToken
        Task {
            do { isSaved = try await Task.detached { try store.exists() }.value } catch { problem = error.localizedDescription }
        }
    }

    private func remove() {
        let store = appState.claudeToken
        Task {
            do {
                try await Task.detached { try store.delete() }.value
                problem = nil
            } catch { problem = error.localizedDescription }
            check()
        }
    }
}
