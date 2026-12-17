import Darwin
import Foundation

enum AppLaunchEnvironment {
    /// Variables a Pi session exports to its tools and child processes.
    static func inheritedPiSessionNames(_ environment: [String: String]) -> [String] {
        guard environment["PI_CODING_AGENT"] != nil else { return [] }
        let sessionNames: Set<String> = ["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "CLAUDE_CODE_OAUTH_TOKEN"]
        return environment.keys.filter { $0.hasPrefix("PI_") || sessionNames.contains($0) }.sorted()
    }

    static func dropInheritedPiSession() {
        let names = self.inheritedPiSessionNames(ProcessInfo.processInfo.environment)
        guard !names.isEmpty else { return }
        for name in names { unsetenv(name) }
        AppLog.info("Started from a Pi session; ignoring its environment: \(names.filter { !$0.hasPrefix("PI_") }.joined(separator: ", "))")
    }
}
