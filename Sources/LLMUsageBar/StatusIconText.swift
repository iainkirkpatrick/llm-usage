import AppKit
import Foundation

@MainActor
enum StatusIconText {
    private static let logos = Dictionary(uniqueKeysWithValues: ["codex", "claude", "gemini", "opencode"].compactMap { name in
        Self.loadTemplateImage(named: "ProviderIcon-\(name)").map { (name, $0) }
    })

    private static let logoSize = NSSize(width: 16, height: 16)
    private static let rowFont = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .semibold)

    /// Section IDs name the reading's source; several can share one provider logo.
    static func makeImage(sectionID: String, lines: (top: String, bottom: String)) -> NSImage? {
        let provider = switch sectionID {
        case "claude-pi": "claude"
        case "antigravity": "gemini"
        default: sectionID
        }
        let image = self.makeSegment(logo: self.logos[provider], top: lines.top, bottom: lines.bottom)
        image?.isTemplate = true
        return image
    }

    static func lines(for cells: [UsageOverviewCell], now: Date) -> (top: String, bottom: String) {
        func value(_ cell: UsageOverviewCell?) -> String {
            // An elapsed or missing reading has no current percentage.
            guard let cell, cell.value.hasSuffix("%") else { return "—" }
            return cell.value
        }
        func reset(_ cell: UsageOverviewCell?) -> String? { cell?.resetAt.map { self.shortReset($0, now: now) } }
        if let cell = cells.first, cells.count == 1 {
            return ([cell.menuBarPrefix, value(cell)].compactMap { $0 }.joined(separator: " "), reset(cell) ?? "")
        }
        func line(_ prefix: String, _ cell: UsageOverviewCell?) -> String {
            [prefix, value(cell), reset(cell)].compactMap { $0 }.joined(separator: " ")
        }
        return (line("S", cells.first), line("W", cells.dropFirst().first))
    }

    private static func makeSegment(logo: NSImage?, top: String, bottom: String) -> NSImage? {
        guard let logo else { return nil }

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 1

        let textAttributes: [NSAttributedString.Key: Any] = [
            .font: self.rowFont,
            .foregroundColor: NSColor.black,
            .paragraphStyle: paragraphStyle,
        ]

        let topWidth = (top as NSString).size(withAttributes: textAttributes).width
        let bottomWidth = (bottom as NSString).size(withAttributes: textAttributes).width
        let textWidth = ceil(max(topWidth, bottomWidth))

        let stacked = "\(top)\n\(bottom)" as NSString
        let stackedSize = stacked.boundingRect(
            with: NSSize(width: max(1, textWidth), height: 100),
            options: [.usesLineFragmentOrigin],
            attributes: textAttributes
        ).size

        let height: CGFloat = 18
        let width: CGFloat = 1 + self.logoSize.width + 2 + textWidth + 1

        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()

        let logoRect = NSRect(x: 1, y: (height - self.logoSize.height) / 2, width: self.logoSize.width, height: self.logoSize.height)
        if let tinted = self.tintedLogo(logo, size: self.logoSize, color: .black) {
            tinted.draw(in: logoRect)
        }

        let textX = logoRect.maxX + 2
        let textY = floor((height - ceil(stackedSize.height)) / 2)
        stacked.draw(
            in: NSRect(x: textX, y: textY, width: textWidth, height: ceil(stackedSize.height)),
            withAttributes: textAttributes
        )

        image.unlockFocus()
        return image
    }

    private static func shortReset(_ date: Date, now: Date) -> String {
        let interval = Int(date.timeIntervalSince(now))
        if interval <= 0 { return "now" }

        let days = interval / 86_400
        let hours = (interval % 86_400) / 3_600
        let minutes = (interval % 3_600) / 60

        if days > 0 {
            return hours > 0 ? "\(days)d\(hours)h" : "\(days)d"
        }
        if hours > 0 { return "\(hours)h" }
        if minutes > 0 { return "\(minutes)m" }
        return "<1m"
    }

    private static func tintedLogo(_ image: NSImage, size: NSSize, color: NSColor) -> NSImage? {
        let base = image.copy() as? NSImage ?? image
        base.size = size

        let tinted = NSImage(size: size)
        tinted.lockFocus()

        let rect = NSRect(origin: .zero, size: size)
        color.setFill()
        rect.fill()
        base.draw(in: rect, from: .zero, operation: .destinationIn, fraction: 1)

        tinted.unlockFocus()
        return tinted
    }

    private static func loadTemplateImage(named name: String) -> NSImage? {
        let filename = "\(name).svg"
        let bundleName = "LLMUsageBar_LLMUsageBar.bundle"
        var candidates: [URL] = []

        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent(filename))
            candidates.append(resources.appendingPathComponent(bundleName).appendingPathComponent(filename))
            candidates.append(resources.appendingPathComponent(bundleName)
                .appendingPathComponent("Contents/Resources").appendingPathComponent(filename))
        }
        if let executableDirectory = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(executableDirectory.appendingPathComponent(bundleName).appendingPathComponent(filename))
        }

        // SwiftPM's generated Bundle.module accessor traps when a release artifact contains a
        // flat resource bundle without Info.plist. Search known layouts directly so a missing icon
        // degrades to the text title instead of terminating the menu-bar app.
        let sourceResource = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Resources")
            .appendingPathComponent(filename)
        candidates.append(sourceResource)

        guard let url = candidates.first(where: { FileManager.default.isReadableFile(atPath: $0.path) }),
              let data = try? Data(contentsOf: url),
              let image = NSImage(data: data)
        else { return nil }

        image.isTemplate = true
        return image
    }
}
