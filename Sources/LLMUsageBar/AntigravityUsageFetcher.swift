import Darwin
import Foundation

struct AntigravitySnapshot: Sendable {
    let buckets: [AntigravityQuotaBucket]
    let updatedAt: Date
}

struct AntigravityQuotaBucket: Sendable {
    let group: String
    let window: String
    let name: String
    let remainingPercent: Double
    let resetAt: Date?
}

enum AntigravityUsageError: LocalizedError, Equatable {
    case executableNotFound, launchFailed, commandFailed, timedOut, outputTooLarge, invalidResponse

    var errorDescription: String? {
        switch self {
        case .executableNotFound: "Antigravity CLI was not found."
        case .launchFailed: "Could not start the Antigravity CLI."
        case .commandFailed: "Antigravity CLI usage check failed."
        case .timedOut: "Antigravity CLI usage check timed out."
        case .outputTooLarge: "Antigravity CLI usage response was too large."
        case .invalidResponse: "Antigravity CLI returned an invalid usage response."
        }
    }
}

struct AntigravityUsageFetcher {
    func fetch() async throws -> AntigravitySnapshot {
        try await fetch(environment: ProcessInfo.processInfo.environment,
                        home: FileManager.default.homeDirectoryForCurrentUser)
    }

    func fetch(environment: [String: String], home: URL, timeout: Duration = .seconds(20)) async throws -> AntigravitySnapshot {
        try Task.checkCancellation()
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let directories = Self.searchDirectories(environment: environment, home: home, cwd: cwd)
        guard let executable = Self.findExecutable(override: environment["LLM_BAR_AGY_PATH"],
                                                   directories: directories, cwd: cwd) else {
            throw AntigravityUsageError.executableNotFound
        }
        let childEnvironment = Self.childEnvironment(from: environment, home: home, directories: directories)
        let output = try await Self.run(executable: executable, environment: childEnvironment, timeout: timeout)
        try Task.checkCancellation()
        return try Self.parse(output, updatedAt: Date())
    }

    private static let processes = ProcessGroups()

    /// Call synchronously from applicationWillTerminate; no more checks may launch after this.
    static func stopAll() { processes.stopAll() }

    private static func childEnvironment(from environment: [String: String], home: URL,
                                         directories: [URL]) -> [String: String] {
        // Rely on the CLI's existing local login and normal configuration discovery. Do not
        // pass through credentials, shell/loader settings, or undocumented AGY_* overrides.
        let allowed: Set<String> = [
            "LANG", "LANGUAGE", "LC_ALL", "LC_CTYPE", "LC_COLLATE", "LC_MESSAGES", "LC_MONETARY",
            "LC_NUMERIC", "LC_TIME", "TMPDIR", "TMP", "TEMP",
            "XDG_CONFIG_HOME", "XDG_CONFIG_DIRS", "XDG_DATA_HOME", "XDG_DATA_DIRS",
            "XDG_CACHE_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR",
        ]
        var result = environment.filter { allowed.contains($0.key) && !$0.value.contains("\0") }
        result["HOME"] = home.path
        result["PATH"] = directories.map(\.path).joined(separator: ":")
        return result
    }

    static func searchDirectories(environment: [String: String], home: URL, cwd: URL) -> [URL] {
        let paths = (environment["PATH"] ?? "").components(separatedBy: ":") + [
            home.appendingPathComponent("bin").path,
            home.appendingPathComponent(".local/bin").path, // Google's macOS/Linux installer
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ]
        let excluded = canonical(cwd).path
        var seen = Set<String>()
        return paths.compactMap { path in
            guard isAbsolute(path) else { return nil }
            let directory = canonical(URL(fileURLWithPath: path, isDirectory: true))
            guard directory.path != excluded, directory.path != "/", !directory.path.contains(":"),
                  seen.insert(directory.path).inserted else { return nil }
            return directory
        }
    }

    static func findExecutable(override: String?, directories: [URL], cwd: URL) -> URL? {
        var candidates = directories.map { $0.appendingPathComponent("agy", isDirectory: false) }
        if let override, isAbsolute(override) {
            candidates.insert(URL(fileURLWithPath: override, isDirectory: false), at: 0)
        }
        let excluded = canonical(cwd).path
        let fm = FileManager.default
        return candidates.first { candidate in
            let resolved = canonical(candidate)
            guard canonical(candidate.deletingLastPathComponent()).path != excluded,
                  resolved.deletingLastPathComponent().path != excluded,
                  fm.isExecutableFile(atPath: resolved.path),
                  let attributes = try? fm.attributesOfItem(atPath: resolved.path) else { return false }
            return attributes[.type] as? FileAttributeType == .typeRegular
        }
    }

    private static func isAbsolute(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.contains("\0")
    }

    private static func canonical(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    private static func run(executable: URL, environment: [String: String], timeout: Duration) async throws -> Data {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        try Task.checkCancellation()
        guard clock.now < deadline else { throw AntigravityUsageError.timedOut }
        let (pid, fd) = try launch(executable: executable, environment: environment)
        defer {
            processes.finish(pid)
            close(fd)
        }

        let outputLimit = 1_048_576
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var atEOF = false
        while true {
            try Task.checkCancellation()
            guard clock.now < deadline else { throw AntigravityUsageError.timedOut }
            if try processes.hasExitedSuccessfully(pid), atEOF { return output }
            if !atEOF {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    guard count <= outputLimit - output.count else { throw AntigravityUsageError.outputTooLarge }
                    output.append(contentsOf: buffer.prefix(count))
                    continue
                }
                if count == 0 { atEOF = true }
                else if errno == EINTR { continue }
                else if errno != EAGAIN && errno != EWOULDBLOCK { throw AntigravityUsageError.commandFailed }
            }
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(10))))
        }
    }

    private static func launch(executable: URL, environment: [String: String]) throws -> (pid_t, Int32) {
        var fds = [Int32](repeating: -1, count: 2)
        guard pipe(&fds) == 0 else { throw AntigravityUsageError.launchFailed }
        defer { for fd in fds where fd >= 0 { close(fd) } }
        for index in fds.indices {
            // Keep the pipe away from the stdio slots even if the app started with one closed.
            if fds[index] <= STDERR_FILENO {
                let fd = fcntl(fds[index], F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
                guard fd != -1 else { throw AntigravityUsageError.launchFailed }
                close(fds[index])
                fds[index] = fd
            } else {
                guard fcntl(fds[index], F_SETFD, FD_CLOEXEC) != -1 else {
                    throw AntigravityUsageError.launchFailed
                }
            }
        }
        guard fcntl(fds[0], F_SETFL, O_NONBLOCK) != -1 else { throw AntigravityUsageError.launchFailed }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw AntigravityUsageError.launchFailed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw AntigravityUsageError.launchFailed }
        defer { posix_spawnattr_destroy(&attributes) }
        // setsid creates a session and process group whose IDs both equal the child PID.
        let flags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
              changeDirectoryAtSpawn(&actions) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO) == 0 else {
            throw AntigravityUsageError.launchFailed
        }

        var argv: [UnsafeMutablePointer<CChar>?] = [executable.path, "usage", "--json"].map { value -> UnsafeMutablePointer<CChar>? in
            strdup(value)
        }
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { entry -> UnsafeMutablePointer<CChar>? in
            strdup("\(entry.key)=\(entry.value)")
        }
        defer { for value in argv + envp { free(value) } }
        guard !argv.contains(nil), !envp.contains(nil) else { throw AntigravityUsageError.launchFailed }
        argv.append(nil)
        envp.append(nil)
        let pid = try processes.start { pid in
            posix_spawn(&pid, executable.path, &actions, &attributes, &argv, &envp)
        }
        let reader = fds[0]
        fds[0] = -1 // Transfer the reader; close the parent's writer before returning.
        return (pid, reader)
    }

    private static func changeDirectoryAtSpawn(_ actions: inout posix_spawn_file_actions_t?) -> Int32 {
        #if compiler(>=6.2)
        if #available(macOS 26, *) { return posix_spawn_file_actions_addchdir(&actions, "/") }
        #endif
        return posix_spawn_file_actions_addchdir_np(&actions, "/")
    }

    private final class ProcessGroups: @unchecked Sendable {
        private let lock = NSLock()
        private var active = Set<pid_t>()
        private var stopping = false

        func start(_ spawn: (inout pid_t) -> Int32) throws -> pid_t {
            try lock.withLock {
                guard !stopping else { throw CancellationError() }
                try Task.checkCancellation()
                var pid: pid_t = 0
                guard spawn(&pid) == 0 else { throw AntigravityUsageError.launchFailed }
                active.insert(pid)
                return pid
            }
        }

        func hasExitedSuccessfully(_ pid: pid_t) throws -> Bool {
            try lock.withLock {
                guard !stopping else { throw CancellationError() }
                var info = siginfo_t()
                // Peek without reaping: a descendant can still hold stdout after the leader
                // exits. Keep the leader PID reserved until the group's last signal is sent.
                while waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) != 0 {
                    if errno == EINTR { continue }
                    if errno == ECHILD { active.remove(pid) } // No longer own the PID.
                    throw AntigravityUsageError.commandFailed
                }
                guard info.si_pid != 0 else { return false }
                guard info.si_code == CLD_EXITED, info.si_status == 0 else {
                    throw AntigravityUsageError.commandFailed
                }
                return true
            }
        }

        func finish(_ pid: pid_t) {
            let owned = lock.withLock {
                guard active.remove(pid) != nil else { return false }
                if !stopping { _ = kill(-pid, SIGKILL) }
                return true
            }
            // No code can signal this PID after removal. Reap without delaying async callers.
            guard owned else { return }
            let result = waitpid(pid, nil, WNOHANG)
            guard result == 0 || (result == -1 && errno == EINTR) else { return }
            DispatchQueue.global().async {
                while waitpid(pid, nil, 0) == -1 && errno == EINTR {}
            }
        }

        func stopAll() {
            lock.withLock {
                guard !stopping else { return }
                stopping = true
                for pid in active { _ = kill(-pid, SIGKILL) }
            }
        }
    }

    static func parse(_ output: Data, updatedAt: Date) throws -> AntigravitySnapshot {
        guard let response = try? JSONDecoder().decode(Response.self, from: output),
              response.status == "SUCCESS", response.command.name == "usage" else {
            throw AntigravityUsageError.invalidResponse
        }
        var buckets: [AntigravityQuotaBucket] = []
        for group in response.command.data.groups {
            guard let name = group.name, isGeminiGroup(name) else { continue }
            for bucket in group.buckets ?? [] {
                guard let window = bucket.window, let fraction = bucket.fraction,
                      fraction.isFinite, (0...1).contains(fraction),
                      !isThirdPartyBucket(bucket.id) else { continue }
                let reset = bucket.reset.flatMap(resetDate)
                buckets.append(.init(group: name, window: window, name: bucket.name ?? window,
                                     remainingPercent: fraction * 100, resetAt: reset))
            }
        }
        return .init(buckets: buckets, updatedAt: updatedAt)
    }

    private static func resetDate(_ value: String) -> Date? {
        // Foundation accepts trailing text and normalizes impossible dates on some OS versions.
        guard let match = value.wholeMatch(of: #/([0-9]{4})-([0-9]{2})-([0-9]{2})T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.[0-9]{1,9})?(?:Z|[+-](?:[01][0-9]|2[0-3]):?[0-5][0-9])/#),
              let year = Int(match.1), year > 0 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let date = DateComponents(year: year, month: Int(match.2), day: Int(match.3))
        guard date.isValidDate(in: calendar) else { return nil }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: match.4 != nil).parse(value)
    }

    private static func isGeminiGroup(_ name: String) -> Bool {
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }
        return words.contains("gemini") && !words.contains { word in
            word == "3p" || word == "claude" || word.hasPrefix("gpt")
        } && !zip(words, words.dropFirst()).contains { $0 == "third" && $1 == "party" }
    }

    private static func isThirdPartyBucket(_ id: String?) -> Bool {
        id?.lowercased().split { !$0.isLetter && !$0.isNumber }.first == "3p"
    }

    private struct Response: Decodable {
        struct Command: Decodable {
            struct Usage: Decodable { let groups: [Group] }
            let name: String
            let data: Usage
        }
        let status: String
        let command: Command
    }

    // A valid command envelope can contain malformed or count-only rows. Do not let
    // them hide valid sibling buckets, and do not turn counts into percentages.
    private struct Group: Decodable {
        enum CodingKeys: String, CodingKey { case name, buckets }
        let name: String?
        let buckets: [Bucket]?

        init(from decoder: Decoder) {
            let fields = try? decoder.container(keyedBy: CodingKeys.self)
            name = fields?.text(.name)
            buckets = try? fields?.decode([Bucket].self, forKey: .buckets)
        }
    }

    private struct Bucket: Decodable {
        enum CodingKeys: String, CodingKey {
            case id, name, window
            case fraction = "remaining_fraction"
            case reset = "reset_time"
        }
        let id: String?
        let name: String?
        let window: String?
        let fraction: Double?
        let reset: String?

        init(from decoder: Decoder) {
            let fields = try? decoder.container(keyedBy: CodingKeys.self)
            id = fields?.text(.id)
            name = fields?.text(.name)
            window = fields?.text(.window)
            fraction = try? fields?.decode(Double.self, forKey: .fraction)
            reset = fields?.text(.reset)
        }
    }
}

private extension KeyedDecodingContainer {
    func text(_ key: Key) -> String? {
        guard let value = try? decode(String.self, forKey: key) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
