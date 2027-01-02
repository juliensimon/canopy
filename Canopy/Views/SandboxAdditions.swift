import AppKit
import SwiftUI

/// The sandbox of all agents but Claude. There is only Canopy's for them.
struct OtherAgentsSandboxPicker: View {
    @Binding var choice: SandboxChoice
    /// What is explained already, right above.
    let claudes: SandboxChoice

    var body: some View {
        Picker("Other agents", selection: $choice) {
            SandboxBackendUI.choicesForOthers(saved: choice)
        }
        if choice != claudes {
            Text(SandboxBackendUI.descriptionForOthers(choice))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// What the person adds to Canopy's sandbox.
struct SandboxAdditionsEditor: View {
    @EnvironmentObject var appState: AppState
    @Binding var folders: SandboxAdditions
    /// In a project, which adds to what is set for all of them.
    var inherited = SandboxAdditions()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SandboxFolderList(
                title: "Agents may also change", paths: $folders.writable, inherited: inherited.writable,
                note: "Files in these folders, but not the git repositories there: an agent can't commit or add a hook. In a folder with more than 100,000 files, it can't move or delete folders either.",
                message: "Choose folders that agents in Canopy's sandbox may change", choosesFiles: false,
                problem: { SandboxRules.problem(withWritable: $0, configDir: appState.configDir, in: appState.knownEnvironment) })
            SandboxFolderList(
                title: "Agents can't read", paths: $folders.hidden, inherited: inherited.hidden,
                note: "In addition to SSH keys, cloud sign-ins, browser data and the Keychain, which are always hidden.",
                message: "Choose files and folders to hide from agents in Canopy's sandbox", choosesFiles: true,
                problem: { SandboxRules.problem(withHidden: $0, in: appState.knownEnvironment) })
        }
        .task { await appState.loadAgentEnvironment() }
    }
}

private struct SandboxFolderList: View {
    let title: String
    @Binding var paths: [String]
    let inherited: [String]
    let note: String
    let message: String
    let choosesFiles: Bool
    let problem: (String) -> String?
    @State private var refusal: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.subheadline)
                Spacer()
                Button("Add…", action: choose)
                    .controlSize(.small)
                    .accessibilityLabel("Add to “\(title)”")
            }
            ForEach(inherited, id: \.self) { path in
                row(path) { Text("from Settings").font(.caption).foregroundStyle(.tertiary) }
            }
            ForEach(paths, id: \.self) { path in
                row(path) {
                    Button { paths.removeAll { $0 == path } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Remove")
                        .accessibilityLabel("Remove \(path)")
                }
            }
            if let refusal {
                Text(refusal)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(note)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ path: String, @ViewBuilder end: () -> some View) -> some View {
        HStack(spacing: 6) {
            Text((path as NSString).abbreviatingWithTildeInPath)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(path)
            Spacer(minLength: 4)
            end()
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = choosesFiles
        panel.showsHiddenFiles = choosesFiles
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = message
        guard panel.runModal() == .OK else { return }
        (paths, refusal) = SandboxAdditions.adding(panel.urls.map(\.path), to: paths, problem: problem)
    }
}

extension SandboxAdditions {
    /// Each as the place it leads to. Those with a problem stay out, and the
    /// first of those problems is told.
    static func adding(_ new: [String], to paths: [String], problem: (String) -> String?) -> ([String], String?) {
        var paths = paths, refusal: String?
        for path in new.map(SandboxBackend.realResolvedPath) where !paths.contains(path) {
            if let found = problem(path) { refusal = refusal ?? found } else { paths.append(path) }
        }
        return (paths, refusal)
    }
}
