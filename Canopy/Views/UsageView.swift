import SwiftUI

/// What every agent used, counted the same way.
struct UsageView: View {
    @EnvironmentObject private var appState: AppState
    @State private var agent: AgentKind?
    @State private var period = UsagePeriod.twelveWeeks
    @State private var report: UsageReport?
    @State private var isCounting = false

    var body: some View {
        VStack(spacing: 14) {
            header
            if let report, report.updatedAt != nil {
                UsageReportView(report: report, period: period, isCounting: isCounting)
            } else {
                ProgressView("Counting the tokens of every conversation. This takes longer the first time.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // What is known already, then what has changed since.
        .task {
            await read()
            isCounting = true
            await appState.refreshUsage()
            isCounting = false
            await read()
        }
        .onChange(of: agent) { Task { await read() } }
        .onChange(of: period) { Task { await read() } }
    }

    private func read() async {
        report = await appState.usage.report(agent: agent, period: period)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Text("Usage").font(.title2.bold())
            Spacer()
            Picker("Agent", selection: $agent) {
                Text("All agents").tag(AgentKind?.none)
                Divider()
                ForEach(Agents.all, id: \.kind) { Text($0.displayName).tag(AgentKind?.some($0.kind)) }
            }
            .fixedSize()
            Picker("Period", selection: $period) {
                ForEach(UsagePeriod.allCases, id: \.self) { Text($0.name).tag($0) }
            }
            .fixedSize()
        }
    }
}

extension UsagePeriod {
    var name: String {
        switch self {
        case .twelveWeeks: "Last 12 weeks"
        case .week: "Last 7 days"
        case .all: "All time"
        }
    }
}

struct UsageReportView: View {
    let report: UsageReport
    let period: UsagePeriod
    var isCounting = false

    /// More rows than this are added together.
    private static let rows = 6

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                content.frame(minHeight: geometry.size.height, alignment: .top)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var content: some View {
        VStack(spacing: 14) {
            tiles
            HStack(alignment: .top, spacing: 12) {
                Card {
                    Text("By agent").font(.headline)
                    bars(report.byAgent.map { row in
                        (Agents.adapter(for: row.agent)?.displayName ?? row.agent.rawValue, row.count.used,
                         report.subagentTokens[row.agent].map { "Subagents: \(abbreviatedTokenCount($0))" })
                    })
                }
                Card {
                    Text("By model").font(.headline)
                    bars(models)
                    Text("Versions of the same model are added together.").font(.callout).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Card { UsageHeatmap(days: report.days(period)) }
                .frame(maxHeight: 460)
            footer
        }
    }

    /// In two rows when the window is too narrow for one.
    private var tiles: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { amounts; counts }
            VStack(spacing: 12) {
                HStack(spacing: 12) { amounts }
                HStack(spacing: 12) { counts }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var amounts: some View {
        tile("Tokens used", abbreviatedTokenCount(report.total.used),
             "\(abbreviatedTokenCount(report.total.input + report.total.cacheWrite)) in, \(abbreviatedTokenCount(report.total.output)) out")
        tile("Re-read from cache", abbreviatedTokenCount(report.total.cacheRead), "Not part of tokens used")
    }

    @ViewBuilder private var counts: some View {
        tile("Sessions", report.sessions.formatted(),
             period == .week ? "Subagents not included" : "\(report.recentSessions.formatted()) in the last 7 days")
        tile("Busiest day", report.busiestDay.map { abbreviatedTokenCount($0.tokens) } ?? "None",
             report.busiestDay?.day.formatted(date: .long, time: .omitted) ?? " ")
    }

    private func tile(_ title: String, _ value: String, _ detail: String) -> some View {
        Card(spacing: 2) {
            Text(title).foregroundStyle(.secondary)
            Text(value).font(.title.weight(.semibold).monospacedDigit())
            Text(detail).foregroundStyle(.secondary)
        }
        .font(.callout)
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private var models: [(String, Int, String?)] {
        let used = report.byModel.filter { $0.count.used > 0 }.map { ($0.model, $0.count.used, String?.none) }
        guard used.count > Self.rows else { return used }
        let rest = used.dropFirst(Self.rows - 1)
        return used.prefix(Self.rows - 1) + [("\(rest.count) others", rest.reduce(0) { $0 + $1.1 }, rest.map(\.0).joined(separator: ", "))]
    }

    @ViewBuilder private func bars(_ rows: [(name: String, tokens: Int, help: String?)]) -> some View {
        if rows.isEmpty { Text("Nothing in this period.").foregroundStyle(.secondary) }
        let most = rows.map(\.tokens).max() ?? 0
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            ForEach(rows, id: \.name) { row in
                GridRow {
                    Text(row.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 130, alignment: .leading)
                    GeometryReader { geometry in
                        UnevenRoundedRectangle(bottomTrailingRadius: 4, topTrailingRadius: 4)
                            .fill(Color.usage)
                            .frame(width: max(2, geometry.size.width * CGFloat(row.tokens) / CGFloat(max(1, most))))
                    }
                    .frame(height: 12)
                    Text(abbreviatedTokenCount(row.tokens)).monospacedDigit().gridColumnAlignment(.trailing)
                }
                .help(row.help ?? "")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(row.name)
                .accessibilityValue("\(abbreviatedTokenCount(row.tokens)) tokens" + (row.help.map { ". \($0)" } ?? ""))
            }
        }
    }

    private var footer: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if isCounting {
                ProgressView().controlSize(.mini)
                Text("Counting what is new")
            } else if let updatedAt = report.updatedAt {
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    Text("Updated \(updatedAt.formatted(.relative(presentation: .named)))")
                }
            }
            Spacer()
            Text("Not counted: " + notCounted).multilineTextAlignment(.trailing)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    private var notCounted: String {
        let agents = Agents.all.compactMap { agent in
            report.unreadable[agent.kind].map { "\(agent.displayName) (\($0))" }
        }
        return (["conversations inside Docker sandboxes, which stay there"] + agents).joined(separator: "; ") + "."
    }
}

private struct Card<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator))
    }
}
