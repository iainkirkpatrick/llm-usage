import AppKit
import SwiftUI

struct UsageOverviewSection: Identifiable {
    let id: String
    let title: String
    let columns: [String]
    var rows: [UsageOverviewRow]

    /// Soonest upcoming reset first. Rows without a known upcoming reset keep their configured order below.
    func sorted(byResetIn column: String) -> Self {
        guard let index = columns.firstIndex(of: column) else { return self }
        func reset(_ row: UsageOverviewRow) -> Date {
            row.cells.indices.contains(index) ? row.cells[index].resetAt ?? .distantFuture : .distantFuture
        }
        var section = self
        section.rows = rows.enumerated().sorted {
            (reset($0.element), $0.offset) < (reset($1.element), $1.offset)
        }.map(\.element)
        return section
    }
}

struct UsageOverviewRow: Identifiable {
    let id: String
    let title: String
    var active: Bool = false
    var cells: [UsageOverviewCell] = []
    var status: String? = nil
    var inMenuBar: Bool = false
    var detail: @MainActor () -> NSMenu
}

struct UsageOverviewCell {
    let value: String
    var reset: String? = nil
    /// Set only while the reset is still upcoming.
    var resetAt: Date? = nil
    var emphasis: Bool = false
    var caption: String? = nil
    /// Overrides the column's prefix in the menu bar when the section has no columns.
    var menuBarPrefix: String? = nil
}

@MainActor
struct UsageOverviewView: View {
    private let sections: [UsageOverviewSection]
    private let updateStatus: String
    private let isRefreshing: Bool
    private let bodyHeightLimit: CGFloat
    private let sortColumn: String
    private let sort: (String) -> Void
    private let refresh: () -> Void
    private let piMenu: (() -> NSMenu)?
    private let issuesMenu: (() -> NSMenu)?
    private let settingsMenu: () -> NSMenu

    static let width: CGFloat = 430
    private static let headerHeight: CGFloat = 55
    private static let footerHeight: CGFloat = 48
    private static let groupHeaderHeight: CGFloat = 24
    private static let rowHeight: CGFloat = 25
    private static let bodyPadding: CGFloat = 4
    private static let groupSeparatorHeight: CGFloat = 5
    private static let ruleHeight: CGFloat = 1
    private static let titleWidth: CGFloat = 158
    private static let quotaWidth: CGFloat = 230
    private static let gutter: CGFloat = 17

    init(
        sections: [UsageOverviewSection], updateStatus: String, isRefreshing: Bool,
        bodyHeightLimit: CGFloat, sortColumn: String, sort: @escaping (String) -> Void,
        refresh: @escaping () -> Void,
        piMenu: (() -> NSMenu)?, issuesMenu: (() -> NSMenu)?, settingsMenu: @escaping () -> NSMenu
    ) {
        self.sections = sections
        self.updateStatus = updateStatus
        self.isRefreshing = isRefreshing
        self.bodyHeightLimit = bodyHeightLimit
        self.sortColumn = sortColumn
        self.sort = sort
        self.refresh = refresh
        self.piMenu = piMenu
        self.issuesMenu = issuesMenu
        self.settingsMenu = settingsMenu
    }

    /// The cap applies only to the grouped account body, including its padding.
    static func height(sections: [UsageOverviewSection], bodyHeightLimit: CGFloat) -> CGFloat {
        headerHeight + footerHeight + 2 * ruleHeight
            + min(contentHeight(sections), max(0, bodyHeightLimit))
    }

    private static func contentHeight(_ sections: [UsageOverviewSection]) -> CGFloat {
        guard !sections.isEmpty else { return 0 }
        return 2 * bodyPadding + CGFloat(sections.count) * groupHeaderHeight
            + CGFloat(sections.reduce(0) { $0 + $1.rows.count }) * rowHeight
            + CGFloat(sections.count - 1) * groupSeparatorHeight
    }

    var body: some View {
        let naturalHeight = Self.contentHeight(sections)
        let visibleHeight = min(naturalHeight, max(0, bodyHeightLimit))
        VStack(spacing: 0) {
            header
            rule
            if visibleHeight > 0 {
                if visibleHeight < naturalHeight {
                    ScrollView(.vertical) { groups }
                        .frame(height: visibleHeight)
                } else {
                    groups.frame(height: visibleHeight)
                }
            }
            rule
            footer
        }
        .frame(width: Self.width, height: Self.height(sections: sections, bodyHeightLimit: bodyHeightLimit))
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Usage").font(.system(size: 17, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Quota remaining · times until reset")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            Text(updateStatus)
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .lineLimit(1)
                .accessibilityLabel(Text(updateStatus))
            Button(action: refresh) {
                Image(systemName: isRefreshing ? "ellipsis" : "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(OverviewButtonStyle(tinted: true))
            .keyboardShortcut("r", modifiers: .command)
            .disabled(isRefreshing)
            .accessibilityLabel(isRefreshing ? "Refreshing usage" : "Refresh usage")
        }
        .padding(.horizontal, Self.gutter)
        .frame(height: Self.headerHeight)
        .lineLimit(1)
    }

    private var groups: some View {
        VStack(spacing: 0) {
            ForEach(sections) { section in
                if section.id != sections.first?.id {
                    rule.padding(.horizontal, Self.gutter)
                        .frame(height: Self.groupSeparatorHeight)
                }
                sectionHeader(section)
                ForEach(section.rows) { row in
                    accountRow(row, columns: section.columns)
                }
            }
        }
        .padding(.vertical, Self.bodyPadding)
        .frame(width: Self.width)
    }

    private func sectionHeader(_ section: UsageOverviewSection) -> some View {
        HStack(spacing: 0) {
            Text(section.title.uppercased())
                .tracking(0.7)
                .frame(width: Self.titleWidth, alignment: .leading)
                .accessibilityLabel(Text(section.title))
                .accessibilityAddTraits(.isHeader)
            ForEach(section.columns.indices, id: \.self) { index in
                columnHeader(section.columns[index], sortable: section.rows.count > 1)
                    .frame(width: columnWidth(index, count: section.columns.count), alignment: .leading)
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, Self.gutter)
        .frame(height: Self.groupHeaderHeight)
    }

    @ViewBuilder
    private func columnHeader(_ column: String, sortable: Bool) -> some View {
        let title = Text(column.uppercased()).tracking(0.4)
        if sortable {
            let selected = column == sortColumn
            Button { sort(column) } label: {
                HStack(spacing: 3) {
                    title
                    if selected { Image(systemName: "chevron.up").font(.system(size: 7, weight: .bold)) }
                }
                .foregroundStyle(selected ? .primary : .secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Sort by soonest \(column) reset")
            .accessibilityLabel("Sort by soonest \(column) reset")
            .accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            title.accessibilityHidden(true)
        }
    }

    private func accountRow(_ row: UsageOverviewRow, columns: [String]) -> some View {
        OverviewMenuButton(menu: row.detail) {
            HStack(spacing: 0) {
                HStack(spacing: 5) {
                    Text(row.title).font(.system(size: 12, weight: .medium))
                    if row.inMenuBar {
                        Image(systemName: "menubar.rectangle")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                            .help("Shown in the menu bar")
                    }
                    if row.active {
                        Text("In Pi")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                            .fixedSize()
                    }
                }
                .frame(width: Self.titleWidth - 6, alignment: .leading)
                .padding(.trailing, 6)

                HStack(spacing: 0) {
                    if row.cells.isEmpty, let status = row.status {
                        Text(status).font(.system(size: 11)).foregroundStyle(.secondary)
                    } else {
                        let count = max(columns.count, row.cells.count)
                        ForEach(row.cells.indices, id: \.self) { index in
                            quotaCell(row.cells[index])
                                .frame(width: columns.isEmpty ? Self.quotaWidth / CGFloat(count) : columnWidth(index, count: count), alignment: .leading)
                                .clipped()
                        }
                    }
                }
                .frame(width: Self.quotaWidth, alignment: .leading)
                .clipped()

                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 8)
            }
            .lineLimit(1)
            .padding(.horizontal, 6)
            .frame(height: Self.rowHeight)
        }
        .padding(.horizontal, Self.gutter - 6)
        .accessibilityLabel(Text(rowLabel(row, columns: columns)))
        .accessibilityHint("Opens account details")
    }

    private func columnWidth(_ index: Int, count: Int) -> CGFloat {
        if count <= 3 { return index == 2 ? 70 : 80 }
        return Self.quotaWidth / CGFloat(count)
    }

    private func quotaCell(_ cell: UsageOverviewCell) -> some View {
        HStack(spacing: 3) {
            Text(cell.value)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(cell.emphasis ? Color(nsColor: .systemRed) : .primary)
                .layoutPriority(1)
            if let reset = cell.reset, !reset.isEmpty {
                Text("· \(reset)")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .layoutPriority(1)
            }
            if let caption = cell.caption, !caption.isEmpty {
                Text(caption).font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
    }

    private func rowLabel(_ row: UsageOverviewRow, columns: [String]) -> String {
        var parts = [row.title]
        if row.active { parts.append("In Pi") }
        if row.inMenuBar { parts.append("Shown in the menu bar") }
        if let status = row.status, !status.isEmpty { parts.append(status) }
        for (index, cell) in row.cells.enumerated() {
            let column = index < columns.count ? columns[index] : nil
            let reset = cell.reset.flatMap { $0.isEmpty ? nil : "resets in \($0)" }
            let value = [column, cell.caption, cell.value, reset]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            if !value.isEmpty { parts.append(value) }
        }
        return parts.joined(separator: ", ")
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if let piMenu {
                footerButton("Pi activity", icon: "waveform.path", tinted: true, menu: piMenu)
            }
            if let issuesMenu {
                footerButton("Issues", icon: "exclamationmark.circle", tinted: true, menu: issuesMenu)
            }
            Spacer(minLength: 0)
            footerButton("Settings…", menu: settingsMenu)
        }
        .padding(.horizontal, Self.gutter - 2)
        .frame(height: Self.footerHeight)
    }

    private func footerButton(
        _ title: String, icon: String? = nil, tinted: Bool = false, menu: @escaping () -> NSMenu
    ) -> some View {
        OverviewMenuButton(tinted: tinted, menu: menu) {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).foregroundStyle(.secondary) }
                Text(title)
                if tinted {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
                }
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 8)
            .frame(height: 27)
        }
        .accessibilityLabel(Text(title))
        .accessibilityHint("Opens menu")
    }

    private var rule: some View {
        Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: Self.ruleHeight)
            .accessibilityHidden(true)
    }
}

@MainActor
private struct OverviewMenuButton<Label: View>: View {
    private let tinted: Bool
    private let menu: () -> NSMenu
    private let label: Label
    @State private var anchor = OverviewMenuAnchor.Reference()

    init(tinted: Bool = false, menu: @escaping () -> NSMenu, @ViewBuilder label: () -> Label) {
        self.tinted = tinted
        self.menu = menu
        self.label = label()
    }

    var body: some View {
        Button {
            guard let view = anchor.view, view.window != nil else { return }
            let menu = menu()
            // LLM Usage Bar already sets enablement from account and operation state.
            // AppKit's automatic selector validation would re-enable blocked actions.
            Self.preserveEnablement(menu)
            let bottom = view.isFlipped ? view.bounds.maxY : view.bounds.minY
            menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.minX, y: bottom), in: view)
        } label: {
            label.background {
                OverviewMenuAnchor(reference: anchor)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(OverviewButtonStyle(tinted: tinted))
    }

    private static func preserveEnablement(_ menu: NSMenu) {
        menu.autoenablesItems = false
        for item in menu.items {
            if let submenu = item.submenu { preserveEnablement(submenu) }
        }
    }
}

private struct OverviewMenuAnchor: NSViewRepresentable {
    @MainActor final class Reference {
        weak var view: NSView?
    }

    let reference: Reference

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        reference.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        reference.view = nsView
    }
}

private struct OverviewButtonStyle: ButtonStyle {
    var tinted = false

    func makeBody(configuration: Configuration) -> some View {
        Surface(label: configuration.label, pressed: configuration.isPressed, tinted: tinted)
    }

    private struct Surface<Label: View>: View {
        let label: Label
        let pressed: Bool
        let tinted: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false

        var body: some View {
            label
                .background {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: .labelColor).opacity(
                            enabled && pressed ? 0.15 : enabled && hovered ? 0.10 : tinted ? 0.06 : 0
                        ))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
                .opacity(enabled ? 1 : 0.5)
                .onHover { hovered = $0 }
        }
    }
}
