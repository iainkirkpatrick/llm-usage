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

/// Readings every Mac copied to the central session-search host.
struct ClaudeCentralUsage: Sendable {
    var usage: [String: ClaudeSwitcherUsage] = [:]
    var error: String?
}

enum ClaudeSwitcherUsageReader {
    static func stateDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["CLAUDE_ACCOUNT_HOME"]?.trimmingCharacters(in: .whitespaces), !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/claude-account", isDirectory: true)
    }

    /// This Mac's stored accounts plus any account with a central reading; the
    /// newer of the local and central readings wins. nil when neither exists.
    static func read(directory: URL = stateDirectory(), central: [String: ClaudeSwitcherUsage] = [:]) -> [ClaudeSwitcherAccount]? {
        let accounts = try? String(contentsOf: directory.appendingPathComponent("accounts"), encoding: .utf8)
        guard accounts != nil || !central.isEmpty else { return nil }
        let active = (try? String(contentsOf: directory.appendingPathComponent("active"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let usageDirectory = directory.appendingPathComponent("usage", isDirectory: true)
        let local = self.emails(fromAccountsFile: accounts ?? "")
        let emails = local + central.keys.filter { !local.contains($0) }.sorted()
        return emails.map { email in
            let data = try? Data(contentsOf: usageDirectory.appendingPathComponent("\(email).json"))
            let readings = [data.flatMap { self.parseSnapshot($0, email: email) }, central[email]].compactMap { $0 }
            return ClaudeSwitcherAccount(
                email: email,
                isActive: email == active,
                usage: readings.max { $0.capturedAt < $1.capturedAt })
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

    // MARK: Central readings

    struct CentralTarget: Equatable {
        let url: URL
        let token: String?
    }

    /// The session-search settings Pi reads from `~/.pi/agent/.env`; the app is
    /// not started with Pi's environment.
    static func centralTarget(piEnvironmentFile: String?, readToken: (String) -> String? = { path in
        (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }) -> CentralTarget? {
        guard let piEnvironmentFile else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var settings: [String: String] = [:]
        for line in piEnvironmentFile.split(whereSeparator: \.isNewline) {
            var text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("export ") { text = String(text.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard let equals = text.firstIndex(of: "="), !text.hasPrefix("#") else { continue }
            let value = text[text.index(after: equals)...].trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            settings[String(text[..<equals])] = value
                .replacingOccurrences(of: "${HOME}", with: home)
                .replacingOccurrences(of: "$HOME", with: home)
        }
        guard let base = settings["PI_SESSION_SEARCH_API_URL"].map({ $0.hasSuffix("/") ? String($0.dropLast()) : $0 }),
              !base.isEmpty, let url = URL(string: base + "/v1/claude-usage"),
              url.scheme == "http" || url.scheme == "https" else { return nil }
        let tokenFile = settings["PI_SESSION_SEARCH_API_TOKEN_FILE"].flatMap { $0.isEmpty ? nil : $0 }
            ?? home + "/.pi/agent/session-search-api.token"
        let token = settings["PI_SESSION_SEARCH_API_TOKEN"].flatMap { $0.isEmpty ? nil : $0 } ?? readToken(tokenFile)
        return CentralTarget(url: url, token: token.flatMap { $0.isEmpty ? nil : $0 })
    }

    static func parseCentralResponse(_ data: Data) -> [String: ClaudeSwitcherUsage]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let snapshots = object["snapshots"] as? [Any] else { return nil }
        var usage: [String: ClaudeSwitcherUsage] = [:]
        for snapshot in snapshots {
            guard let raw = snapshot as? [String: Any], let email = (raw["email"] as? String)?.lowercased(),
                  !email.contains("/"),
                  let data = try? JSONSerialization.data(withJSONObject: raw),
                  let parsed = self.parseSnapshot(data, email: email) else { continue }
            if let existing = usage[email], existing.capturedAt >= parsed.capturedAt { continue }
            usage[email] = parsed
        }
        return usage
    }

    /// nil when this Mac is not configured for the central host.
    static func fetchCentral() async -> Result<[String: ClaudeSwitcherUsage], Error>? {
        let envFile = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pi/agent/.env")
        guard let target = self.centralTarget(piEnvironmentFile: try? String(contentsOf: envFile, encoding: .utf8)) else {
            return nil
        }
        var request = URLRequest(url: target.url, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "accept")
        if let token = target.token { request.setValue("Bearer \(token)", forHTTPHeaderField: "authorization") }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw CentralError.status(status) }
            guard let usage = self.parseCentralResponse(data) else { throw CentralError.invalidResponse }
            return .success(usage)
        } catch {
            return .failure(error)
        }
    }

    enum CentralError: LocalizedError {
        case status(Int)
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .status(404): return "the host has not been updated for Claude usage"
            case .status(let code): return "HTTP \(code)"
            case .invalidResponse: return "unexpected response"
            }
        }
    }
}
