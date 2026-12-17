import Foundation

/// Plan usage last seen in Pi for an account stored by the `claude-account` CLI.
/// The Pi claude-account extension records it from claude-bridge responses, so
/// it is only as fresh as `capturedAt` and costs no requests to read.
struct ClaudeSwitcherUsage: Sendable {
    let capturedAt: Date
    let fiveHour: RateWindow?
    let weekly: RateWindow?
}

struct ClaudeSwitcherAccount: Sendable {
    let email: String
    let isActive: Bool
    let usage: ClaudeSwitcherUsage?
}

enum ClaudeSwitcherUsageReader {
    static func stateDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["CLAUDE_ACCOUNT_HOME"]?.trimmingCharacters(in: .whitespaces), !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/claude-account", isDirectory: true)
    }

    /// nil when the `claude-account` CLI has never stored an account.
    static func read(directory: URL = stateDirectory()) -> [ClaudeSwitcherAccount]? {
        guard let accounts = try? String(contentsOf: directory.appendingPathComponent("accounts"), encoding: .utf8) else {
            return nil
        }
        let active = (try? String(contentsOf: directory.appendingPathComponent("active"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let usageDirectory = directory.appendingPathComponent("usage", isDirectory: true)
        return self.emails(fromAccountsFile: accounts).map { email in
            let data = try? Data(contentsOf: usageDirectory.appendingPathComponent("\(email).json"))
            return ClaudeSwitcherAccount(
                email: email,
                isActive: email == active,
                usage: data.flatMap { self.parseSnapshot($0, email: email) })
        }
    }

    /// Lines are `email<TAB>added-date`, as written by `claude-account add`.
    static func emails(fromAccountsFile contents: String) -> [String] {
        var seen = Set<String>()
        return contents.split(whereSeparator: \.isNewline).compactMap { line in
            let email = line.split(separator: "\t").first.map {
                $0.trimmingCharacters(in: .whitespaces).lowercased()
            } ?? ""
            guard !email.isEmpty, !email.contains("/"), seen.insert(email).inserted else { return nil }
            return email
        }
    }

    /// Utilization is the 0–1 fraction used and resetsAt is Unix seconds.
    static func parseSnapshot(_ data: Data, email: String) -> ClaudeSwitcherUsage? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["version"] as? Int == 1,
              (object["email"] as? String)?.lowercased() == email,
              let capturedText = object["capturedAt"] as? String,
              let capturedAt = self.parseDate(capturedText) else { return nil }

        func window(_ key: String) -> RateWindow? {
            guard let raw = object[key] as? [String: Any],
                  let utilization = (raw["utilization"] as? NSNumber)?.doubleValue,
                  utilization.isFinite else { return nil }
            let resetAt = (raw["resetsAt"] as? NSNumber)
                .map(\.doubleValue)
                .flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            return RateWindow(usedPercent: min(max(utilization * 100, 0), 100), resetAt: resetAt)
        }

        let fiveHour = window("fiveHour")
        let weekly = window("sevenDay")
        guard fiveHour != nil || weekly != nil else { return nil }
        return ClaudeSwitcherUsage(capturedAt: capturedAt, fiveHour: fiveHour, weekly: weekly)
    }

    private static func parseDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
