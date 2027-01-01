import SwiftUI
import SwiftTerm

struct TerminalSearchBar: View {
    let terminalSession: TerminalSession
    @Binding var isVisible: Bool
    var initialQuery: String = ""

    @State private var query = ""
    @State private var search = TerminalSearch()
    @FocusState private var isSearchFocused: Bool

    private var matches: [TerminalSearch.Match] { search.matches }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12))

                TextField("Search terminal...", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($isSearchFocused)
                    .foregroundColor(matches.isEmpty && !query.isEmpty ? .red : nil)
                    .onSubmit { move(by: 1) }

                if !matches.isEmpty {
                    Text("\(search.index + 1)/\(matches.count)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Button(action: { move(by: -1) }) {
                        Image(systemName: "chevron.up").font(.system(size: 10, weight: .bold))
                    }.buttonStyle(.plain)
                    Button(action: { move(by: 1) }) {
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
                    }.buttonStyle(.plain)
                }

                Button(action: { isVisible = false }) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                }.buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .windowBackgroundColor))

            if !matches.isEmpty {
                Divider()
                if !search.isInTerminal {
                    Text("From earlier output. The terminal no longer shows these lines.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color(nsColor: .windowBackgroundColor))
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(matches.enumerated()), id: \.offset) { index, match in
                                Text(match.snippet)
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(index == search.index ? Color.accentColor.opacity(0.15) : Color.clear)
                                    .contentShape(Rectangle())
                                    .id(index)
                                    .onTapGesture { search.show(index, in: terminalSession.terminalView, captured: terminalSession.getFullText()) }
                            }
                        }
                    }
                    .background(Color(nsColor: .windowBackgroundColor))
                    .frame(maxHeight: 150)
                    .onChange(of: search.index) { _, i in proxy.scrollTo(i, anchor: .center) }
                }
            }
        }
        .onAppear {
            if !initialQuery.isEmpty { query = initialQuery }
            isSearchFocused = true
        }
        .onChange(of: query) { _, query in
            search.find(query, in: terminalSession.terminalView, captured: terminalSession.getFullText())
        }
        .onDisappear { terminalSession.terminalView?.clearSearch() }
        .onKeyPress(keys: [.return]) { press in
            guard press.modifiers.contains(.shift) else { return .ignored }
            move(by: -1)
            return .handled
        }
        .onKeyPress(.upArrow)   { move(by: -1); return .handled }
        .onKeyPress(.downArrow) { move(by: 1); return .handled }
        .onKeyPress(.escape)    { isVisible = false; return .handled }
    }

    private func move(by delta: Int) {
        search.move(by: delta, in: terminalSession.terminalView, captured: terminalSession.getFullText())
    }
}
