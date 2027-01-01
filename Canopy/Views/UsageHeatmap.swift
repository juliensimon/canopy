import SwiftUI

extension Color {
    /// The green of the usage charts, readable on a light and a dark window.
    static let usage = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.373, green: 0.831, blue: 0.541, alpha: 1)
            : NSColor(srgbRed: 0.106, green: 0.478, blue: 0.239, alpha: 1)
    })
}

/// Tokens by day, from left to right, and hour, from top to bottom.
struct UsageHeatmap: View {
    let days: [(day: Date, hours: [Int])]

    /// How strong the green is, from little to much.
    static let steps = [0.2, 0.38, 0.56, 0.78, 1.0]
    static let empty = Color.primary.opacity(0.06)
    private static let gap: CGFloat = 1.5
    private static let axis: CGFloat = 26
    private static let top: CGFloat = 16

    @State private var pointer: CGPoint?

    private var most: Int { days.flatMap(\.hours).max() ?? 0 }

    static func step(_ tokens: Int, most: Int) -> Int {
        guard tokens > 0, most > 0 else { return -1 }
        return min(steps.count - 1, tokens * steps.count / most)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            GeometryReader { geometry in
                chart(geometry.size)
                    .onContinuousHover { phase in
                        if case .active(let point) = phase { pointer = point } else { pointer = nil }
                    }
                    .overlay(alignment: .topLeading) { hint(geometry.size) }
            }
            .frame(minHeight: 170)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Tokens by day and hour")
            .accessibilityValue(busiest)
            .accessibilityChildren {
                ForEach(days.filter { $0.hours.contains { $0 > 0 } }, id: \.day) { day in
                    Text(day.day.formatted(date: .complete, time: .omitted))
                        .accessibilityValue("\(abbreviatedTokenCount(day.hours.reduce(0, +))) tokens")
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 5) {
            Text("When").font(.headline)
            Text(days.count == 7 ? "last 7 days" : "last 12 weeks").foregroundStyle(.secondary)
            Spacer()
            Group {
                Text("Less")
                ForEach(Self.steps, id: \.self) { step in
                    RoundedRectangle(cornerRadius: 2).fill(Color.usage.opacity(step)).frame(width: 11, height: 11)
                }
                Text("More")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
        }
    }

    private func cell(_ size: CGSize) -> CGSize {
        CGSize(width: (size.width - Self.axis) / CGFloat(max(1, days.count)), height: (size.height - Self.top) / 24)
    }

    /// Drawn at once: a view for each of 2,016 hours makes the window slow.
    private func chart(_ size: CGSize) -> some View {
        let cell = cell(size), most = most
        return Canvas { context, _ in
            var month = ""
            for (column, day) in days.enumerated() {
                let x = Self.axis + CGFloat(column) * cell.width
                let name = days.count == 7
                    ? day.day.formatted(.dateTime.weekday(.abbreviated).day()) : day.day.formatted(.dateTime.month(.wide))
                // Not for a month that ends right after the chart starts.
                if name != month, days.count == 7 || column == 0 || days.count - column > 6 {
                    let isCut = column == 0 && days.dropFirst(7).first.map { $0.day.formatted(.dateTime.month(.wide)) != name } == true
                    if !(isCut && days.count > 7) {
                        context.draw(label(name), at: CGPoint(x: x, y: 0), anchor: .topLeading)
                    }
                    month = name
                }
                for (hour, tokens) in day.hours.enumerated() {
                    let rect = CGRect(x: x, y: Self.top + CGFloat(hour) * cell.height,
                                      width: max(1, cell.width - Self.gap), height: max(1, cell.height - Self.gap))
                    let step = Self.step(tokens, most: most)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1.5),
                                 with: .color(step < 0 ? Self.empty : .usage.opacity(Self.steps[step])))
                }
            }
            for hour in stride(from: 0, to: 24, by: 6) {
                context.draw(label(String(format: "%02d", hour)),
                             at: CGPoint(x: Self.axis - 8, y: Self.top + CGFloat(hour) * cell.height - 2), anchor: .topTrailing)
            }
        }
    }

    private func label(_ text: String) -> Text {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private func hint(_ size: CGSize) -> some View {
        let cell = cell(size)
        if let pointer, pointer.x >= Self.axis, pointer.y >= Self.top,
           case let column = Int((pointer.x - Self.axis) / cell.width), days.indices.contains(column),
           case let hour = Int((pointer.y - Self.top) / cell.height), (0..<24).contains(hour) {
            let isRight = pointer.x > size.width / 2
            Text("\(days[column].day.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))), \(String(format: "%02d:00", hour)) · \(abbreviatedTokenCount(days[column].hours[hour])) tokens")
                .font(.callout.monospacedDigit())
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
                .fixedSize()
                .alignmentGuide(.leading) { isRight ? $0.width - pointer.x + 10 : -pointer.x - 14 }
                .alignmentGuide(.top) { $0.height - pointer.y + 6 }
                .allowsHitTesting(false)
        }
    }

    private var busiest: String {
        let hours = (0..<24).map { hour in days.reduce(0) { $0 + $1.hours[hour] } }
        guard let most = hours.max(), most > 0, let hour = hours.firstIndex(of: most) else { return "None" }
        return "Busiest from \(hour):00 to \(hour + 1):00, \(abbreviatedTokenCount(most)) tokens"
    }
}
