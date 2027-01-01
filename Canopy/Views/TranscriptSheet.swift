import SwiftUI

/// Scrollable view of a session's transcript.
///
/// Shows what the agent saved: clean turns, tool calls summarized, markdown
/// rendered. Without that, or when it cannot be read, the raw captured terminal
/// output. The structured path exists because agents can draw in the alternate
/// screen buffer (DECSET 1049), which has no scrollback by terminal protocol,
/// so the live viewport cannot scroll back through the conversation. See #16.
struct TranscriptSheet: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var session: TerminalSession
    let sessionInfo: SessionInfo

    @Environment(\.dismiss) private var dismiss
    @State private var messages: [TranscriptMessage] = []
    /// The conversation and the state of its files that `messages` shows.
    @State private var shown: (id: String, stamp: String)?
    @State private var loadError: String?
    /// When on, the view auto-scrolls to the latest message as new content
    /// streams in. Turn off to read older content without being yanked down.
    @State private var autoTail = true
    /// Monotonic counter bumped on every successful reparse. The scroll-tail
    /// onChange keys on this rather than `messages.count` so auto-tail fires
    /// for *any* content change — including in-place edits to the last
    /// message (same uuid, more text) that a count-only key would miss.
    @State private var dataVersion = 0

    private var agent: (any AgentAdapter)? { Agents.adapter(for: sessionInfo.agent) }
    private var agentName: String { agent?.displayName ?? sessionInfo.agent.rawValue }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: 760, height: 580)
        // Starts over when `/clear` moves the tab to another conversation.
        .task(id: sessionInfo.agentSessionId) { await follow() }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Transcript")
                    .font(.headline)
                Text(subtitleText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Toggle("Auto-tail", isOn: $autoTail)
                .toggleStyle(.switch)
                .controlSize(.small)
                .help("Keep view pinned to the latest content as it streams in. Turn off to read older history without being yanked down.")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var subtitleText: String {
        if shown != nil, loadError == nil {
            return sessionInfo.name + " · \(agentName) session"
        }
        return sessionInfo.name + " · raw terminal output"
    }

    // MARK: - Content

    private static let bottomAnchorID = "transcript-bottom"

    @ViewBuilder
    private var content: some View {
        if let loadError {
            notice(loadError)
        }
        if !messages.isEmpty {
            messageList
        } else if shown == nil || loadError != nil {
            rawFallback
        } else {
            emptyState
        }
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(messages) { message in
                        TranscriptMessageView(message: message, agentName: agentName)
                    }
                    Color.clear.frame(height: 1).id(Self.bottomAnchorID)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .onAppear {
                if autoTail { scrollToBottom(proxy) }
            }
            .onChange(of: dataVersion) { _, _ in
                guard autoTail else { return }
                scrollToBottom(proxy)
            }
            .onChange(of: autoTail) { _, isOn in
                if isOn { scrollToBottom(proxy) }
            }
        }
    }

    /// Defer the scroll one runloop tick so the LazyVStack has finished
    /// laying out the new row before we ask the proxy to scroll to the
    /// bottom anchor. Without this, scrollTo runs against the previous
    /// layout and the view appears not to auto-tail.
    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.15)) {
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
        }
    }

    private var rawFallback: some View {
        let text = session.getFullText()
        let tail = text.count
        return ScrollViewReader { proxy in
            ScrollView {
                Text(text.isEmpty ? "No output captured yet." : text)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(text.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                Color.clear.frame(height: 1).id(Self.bottomAnchorID)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .onAppear {
                if autoTail { scrollToBottom(proxy) }
            }
            .onChange(of: tail) { _, _ in
                guard autoTail else { return }
                scrollToBottom(proxy)
            }
            .onChange(of: autoTail) { _, isOn in
                if isOn { scrollToBottom(proxy) }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "text.bubble")
                .font(.system(size: 28))
                .foregroundStyle(.tertiary)
            Text("No transcript yet")
                .font(.headline)
            Text("\(agentName) saves its conversation as you go. Send a message and it will appear here.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func notice(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message + (messages.isEmpty ? " This is the terminal's output instead." : ""))
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Text(statusLabel)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer()
            Button("Copy") { copyOutput() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(copyDisabled)
                .help(copyHelp)
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var copyDisabled: Bool {
        messages.isEmpty && session.getFullText().isEmpty
    }

    private var copyHelp: String {
        messages.isEmpty
            ? "Copy raw terminal output to the clipboard"
            : "Copy formatted transcript (markdown) to the clipboard"
    }

    private func copyOutput() {
        let text = messages.isEmpty
            ? session.getFullText()
            : ClaudeTranscriptLoader.plainText(messages: messages, agentName: agentName)
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private var statusLabel: String {
        if shown != nil, loadError == nil || !messages.isEmpty {
            return "\(messages.count) messages"
        }
        return "\(session.getFullText().count.formatted()) chars"
    }

    // MARK: - Following

    private enum Reading: Sendable {
        case nothingSaved, unchanged
        case messages([TranscriptMessage], stamp: String)
        case failed(String, stamp: String)
    }

    /// While the sheet is visible, reads the conversation again when it has
    /// changed. Looks twice a second, or less often when reading takes long.
    private func follow() async {
        guard let agent, let id = sessionInfo.agentSessionId else {
            (messages, shown, loadError) = ([], nil, nil)
            return
        }
        if shown?.id != id { (messages, shown, loadError) = ([], nil, nil) }
        let environment = await appState.loadAgentEnvironment()
        let folder = sessionInfo.workingDirectory
        while !Task.isCancelled {
            let started = ContinuousClock.now
            let last = shown?.stamp
            let reading = await Task.detached { () -> Reading in
                guard let stamp = agent.transcriptStamp(id: id, folder: folder, in: environment) else { return .nothingSaved }
                guard stamp != last else { return .unchanged }
                do { return .messages(try await agent.transcript(id: id, folder: folder, in: environment), stamp: stamp) }
                catch { return .failed(error.localizedDescription, stamp: stamp) }
            }.value
            guard !Task.isCancelled else { return }
            switch reading {
            case .unchanged: break
            case .nothingSaved: (messages, shown, loadError) = ([], nil, nil)
            case .messages(let read, let stamp):
                (messages, shown, loadError) = (read, (id, stamp), nil)
                dataVersion &+= 1
            case .failed(let reason, let stamp):
                // What was read before is still true.
                (shown, loadError) = ((id, stamp), reason)
            }
            try? await Task.sleep(for: max(.milliseconds(500), (ContinuousClock.now - started) * 5))
        }
    }
}

// MARK: - Message rendering

/// Renders one TranscriptMessage with a role header and one row per block.
/// Text blocks use `AttributedString(markdown:)` so assistant responses pick
/// up inline bold/italic/code/links. Tool use/result rows are compact so
/// they don't drown the conversation.
struct TranscriptMessageView: View {
    let message: TranscriptMessage
    let agentName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: message.role == .user ? "person.circle.fill" : "sparkle")
                    .font(.system(size: 11))
                    .foregroundStyle(message.role == .user ? Color.accentColor : Color.purple)
                Text(message.role == .user ? "You" : agentName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                // Per-message, never a session-level header: the model can
                // change mid-transcript via /model, and effort is absent both
                // on older CLIs and for models with no effort concept.
                if let attribution = message.attribution {
                    Text(attribution)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
            }
            ForEach(Array(message.blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: TranscriptMessage.Block) -> some View {
        switch block {
        case .text(let s):
            Text(attributedMarkdown(s))
                .font(.system(size: 13))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .toolUse(let name, let hint):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("🔧")
                Text(name)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                if !hint.isEmpty {
                    Text(hint)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.leading, 8)
            .textSelection(.enabled)
        case .toolResult(let s):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("↳")
                    .foregroundStyle(.tertiary)
                Text(s)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .truncationMode(.tail)
            }
            .padding(.leading, 8)
            .textSelection(.enabled)
        }
    }

    /// Renders the text as inline markdown when possible (bold/italic/code
    /// spans/links). Falls back to the plain string when parsing fails (very
    /// large blocks with exotic markdown can trip AttributedString).
    private func attributedMarkdown(_ s: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if let attr = try? AttributedString(markdown: s, options: options) {
            return attr
        }
        return AttributedString(s)
    }
}
