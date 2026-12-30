import Foundation

enum UsageOverviewQuota {
    static func cell(_ window: RateWindow?, now: Date) -> UsageOverviewCell {
        guard let window else { return .init(value: "—") }
        return cell(remaining: window.remainingPercent, resetAt: window.resetAt, now: now)
    }

    static func cell(_ window: ClaudeCLIUsageWindow?) -> UsageOverviewCell {
        guard let window else { return .init(value: "—") }
        // Claude Code returns a clock time as text, not an unambiguous reset instant.
        // Leave it in the details rather than presenting it as a countdown.
        return cell(remaining: 100 - window.usedPercent, resetAt: nil, now: .distantPast)
    }

    static func cell(remaining: Double, resetAt: Date?, now: Date) -> UsageOverviewCell {
        if let resetAt, resetAt <= now { return .init(value: "Reset passed") }
        guard remaining.isFinite, (0...100).contains(remaining) else { return .init(value: "—") }
        return .init(value: remaining > 0 && remaining < 1 ? "<1%" : Formatting.percent(remaining),
                     reset: resetAt.map { Formatting.relativeReset($0, now: now) }, resetAt: resetAt, emphasis: remaining <= 10)
    }

    static func tightestGeminiBucket(_ buckets: [AntigravityQuotaBucket], now: Date) -> AntigravityQuotaBucket? {
        buckets.lazy.filter { $0.resetAt.map { $0 > now } ?? true }.min {
            if $0.remainingPercent != $1.remainingPercent { return $0.remainingPercent < $1.remainingPercent }
            return ($0.group, $0.window) < ($1.group, $1.window)
        }
    }

    static func geminiWindowLabel(_ window: String) -> String {
        switch window.lowercased() {
        case "5h": "5h"
        case "weekly": "weekly"
        case "monthly": "monthly"
        default: window
        }
    }

    static func claudeLabels(emails: [String]) -> [String: String] {
        let accounts = emails.map { email in
            let parts = email.split(separator: "@", maxSplits: 1).map(String.init)
            return (email: email, name: parts.first ?? email, domain: parts.count == 2 ? parts[1] : "")
        }
        let counts = Dictionary(grouping: accounts, by: \.name)
        return Dictionary(accounts.map { account in
            let label = counts[account.name]?.count == 1 || account.domain.isEmpty
                ? account.name : "\(account.name) · \(account.domain)"
            return (account.email, label)
        }, uniquingKeysWith: { first, _ in first })
    }
}
