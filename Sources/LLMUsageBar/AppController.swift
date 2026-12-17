import AppKit
import Foundation
import UserNotifications

private final class CodexResetSelection: NSObject {
    let accountID: String
    let creditID: String

    init(accountID: String, creditID: String) {
        self.accountID = accountID
        self.creditID = creditID
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var refreshTask: Task<Void, Never>?
    private var managedLoginTask: Task<Void, Never>?
    private var claudeLoginTask: Task<Void, Never>?
    private var piHandoffTask: Task<Void, Never>?
    private var piSelectedDevice: PiDevice?
    private var claudeCentral = ClaudeCentralUsage()
    private var state: AppState!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        if self.hasExistingInstance() {
            NSApp.terminate(nil)
            return
        }

        ConfigStore.writeDefaultIfMissing()
        self.state = AppState(config: ConfigStore.load())

        if let button = self.statusItem.button {
            button.title = "LLM"
            button.image = nil
            button.imagePosition = .imageLeading
        }

        self.rebuildMenu()

        Task { [weak self] in
            await self?.refreshAndUpdateMenu()
        }

        self.startRefreshLoop()
    }

    func applicationWillTerminate(_ notification: Notification) {
        self.refreshTask?.cancel()
        ClaudeAuthRefreshCLI.stopAll()
        ClaudeOwnerUsageProbe.stopAll()
        self.managedLoginTask?.cancel()
        self.claudeLoginTask?.cancel()
        self.piHandoffTask?.cancel()
    }

    private func hasExistingInstance() -> Bool {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let currentPath = Bundle.main.executableURL?.resolvingSymlinksInPath().path
            ?? ProcessInfo.processInfo.arguments.first

        for app in NSWorkspace.shared.runningApplications {
            guard app.processIdentifier != currentPID else { continue }

            if let currentPath,
               let otherPath = app.executableURL?.resolvingSymlinksInPath().path,
               otherPath == currentPath
            {
                return true
            }
        }

        return false
    }

    private func startRefreshLoop() {
        self.refreshTask?.cancel()
        self.refreshTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(self.state.refreshInterval * 1_000_000_000))
                await self.refreshAndUpdateMenu()
            }
        }
    }

    private func refreshAndUpdateMenu(forceClaude: Bool = false) async {
        async let central = self.state.currentConfig.claudeEnabled ? ClaudeSwitcherUsageReader.fetchCentral() : nil
        await self.state.refresh(forceClaude: forceClaude) {
            self.rebuildMenu()
        }
        switch await central {
        case .success(let usage)?:
            self.claudeCentral = ClaudeCentralUsage(usage: usage)
        case .failure(let error)?:
            // Keep the last central readings; they are still the newest known.
            self.claudeCentral.error = error.localizedDescription
            AppLog.error("Central Claude usage unavailable: \(error.localizedDescription)")
        case nil:
            self.claudeCentral = ClaudeCentralUsage()
        }
        await self.handleExpiringCodexResets()
        self.rebuildMenu()
    }

    private func handleExpiringCodexResets() async {
        let now = Date()
        let expiringCredits: [(account: CodexAccountSnapshot, credit: CodexResetCredit, expiry: Date)] = self.state.snapshot.codexAccounts.flatMap { account in
            guard let resetCredits = account.usage?.resetCredits else {
                return [] as [(account: CodexAccountSnapshot, credit: CodexResetCredit, expiry: Date)]
            }
            return resetCredits.credits.compactMap { credit in
                guard let expiry = credit.expiresAt, expiry > now else { return nil }
                return (account, credit, expiry)
            }
        }.sorted { $0.expiry < $1.expiry }

        for item in expiringCredits {
            let seconds = item.expiry.timeIntervalSince(now)
            let label = item.credit.title ?? item.credit.description ?? "Saved Codex reset"
            let accountLabel = item.account.displayLabel
            if seconds <= 24 * 60 * 60 {
                self.sendResetExpiryNotificationOnce(
                    key: "\(item.account.id):\(item.credit.id):24h",
                    title: "Codex reset expires soon",
                    body: "\(accountLabel): \(label) expires in \(Formatting.relativeReset(item.expiry))."
                )
            }
            if seconds <= 6 * 60 * 60 {
                self.sendResetExpiryNotificationOnce(
                    key: "\(item.account.id):\(item.credit.id):6h",
                    title: "Codex reset expires in \(Formatting.relativeReset(item.expiry))",
                    body: "\(accountLabel): \(label) is still available."
                )
            }
        }

        // Auto-redemption is deliberately scoped to the explicitly selected account. With multiple
        // managed homes this prevents a credit from one account being spent through another home.
        guard self.state.currentConfig.autoRedeemExpiringCodexResets,
              self.state.canRedeemCodexResets,
              await self.notificationsAuthorized(),
              let candidate = expiringCredits.first(where: {
                  $0.account.id == self.state.primaryCodexAccountKey &&
                      $0.credit.status?.lowercased() == "available" &&
                      self.state.canRedeemCodexReset(accountID: $0.account.id, creditID: $0.credit.id)
              }),
              candidate.expiry.timeIntervalSince(now) <= 60 * 60,
              self.claimAutoRedemptionAttempt(accountID: candidate.account.id, creditID: candidate.credit.id, now: now)
        else {
            return
        }

        do {
            let result = try await self.state.consumeCodexResetCredit(
                accountID: candidate.account.id,
                creditID: candidate.credit.id,
                automatic: true)
            let label = candidate.credit.title ?? candidate.credit.description ?? "Saved Codex reset"
            let body: String
            switch result.outcome {
            case "reset", "alreadyRedeemed", "already_redeemed":
                body = "\(candidate.account.displayLabel): \(label) was redeemed automatically before expiry."
            default:
                body = "\(candidate.account.displayLabel): \(label) was not redeemed automatically (\(result.outcome))."
            }
            self.sendResetExpiryNotificationOnce(
                key: "\(candidate.account.id):\(candidate.credit.id):auto",
                title: "Codex expiring reset checked",
                body: body
            )
        } catch {
            self.sendResetExpiryNotificationOnce(
                key: "\(candidate.account.id):\(candidate.credit.id):auto-error",
                title: "Could not auto-use Codex reset",
                body: error.localizedDescription
            )
        }
    }

    private func sendResetExpiryNotificationOnce(key: String, title: String, body: String) {
        guard self.claimPersistentKey(key, storageKey: "codex-reset-expiry-notifications") else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "llm-usage-reset-\(key)", content: content, trigger: nil)) { _ in }
    }

    private func notificationsAuthorized() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
    }

    private func claimAutoRedemptionAttempt(accountID: String, creditID: String, now: Date) -> Bool {
        let storageKey = "codex-reset-auto-redemption-attempt-\(accountID)"
        if let timestamp = UserDefaults.standard.object(forKey: storageKey) as? Date,
           now.timeIntervalSince(timestamp) < 24 * 60 * 60 {
            return false
        }
        UserDefaults.standard.set(now, forKey: storageKey)
        UserDefaults.standard.set(creditID, forKey: "\(storageKey)-credit-id")
        return true
    }

    private func claimPersistentKey(_ key: String, storageKey: String) -> Bool {
        var keys = Set(UserDefaults.standard.stringArray(forKey: storageKey) ?? [])
        guard keys.insert(key).inserted else { return false }
        UserDefaults.standard.set(Array(keys), forKey: storageKey)
        return true
    }

    private func rebuildMenu() {
        let menu = NSMenu()
        let snapshot = self.state.snapshot

        let titleItem = NSMenuItem(title: "LLM Usage Bar", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)

        let updateStatus = self.state.isRefreshing
            ? "Updating…"
            : "Last updated: \(Formatting.lastUpdated(snapshot.updatedAt))"
        let updatedItem = NSMenuItem(
            title: updateStatus,
            action: nil,
            keyEquivalent: ""
        )
        updatedItem.isEnabled = false
        menu.addItem(updatedItem)

        menu.addItem(.separator())
        self.addCodexSection(to: menu, snapshot: snapshot)
        if self.state.currentConfig.claudeEnabled {
            let switcherAccounts = ClaudeSwitcherUsageReader.read(central: self.claudeCentral.usage)
            // With claude-account in use, tracked profiles are optional.
            if !snapshot.claudeAccounts.isEmpty || switcherAccounts == nil {
                menu.addItem(.separator())
                self.addClaudeSection(to: menu, snapshot: snapshot)
            }
            if let switcherAccounts {
                menu.addItem(.separator())
                self.addClaudeSwitcherSection(to: menu, accounts: switcherAccounts)
            }
        }

        // OpenCode Go collection and settings remain available, but its menu section is hidden until it is needed again.
        menu.addItem(.separator())
        self.addPiSection(to: menu, snapshot: snapshot)

        if !snapshot.errors.isEmpty {
            menu.addItem(.separator())
            let errorItem = NSMenuItem(title: "⚠︎ Errors (\(snapshot.errors.count))", action: nil, keyEquivalent: "")
            let errorMenu = NSMenu(title: "Errors")
            for error in snapshot.errors {
                let item = NSMenuItem(title: self.truncated(error, limit: 90), action: nil, keyEquivalent: "")
                item.isEnabled = false
                errorMenu.addItem(item)
            }
            errorItem.submenu = errorMenu
            menu.addItem(errorItem)
        }

        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "Refresh now", action: #selector(self.refreshNow), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        self.addSettingsSection(to: menu)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit", action: #selector(self.quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        self.statusItem.menu = menu
        self.updateStatusTitle(snapshot: snapshot)
    }

    private func addCodexSection(to menu: NSMenu, snapshot: AppSnapshot) {
        let header = NSMenuItem(title: "Codex accounts", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        let recordedHandoffLabel = self.state.piHandoffAccountID.flatMap { id in
            self.state.managedCodexAccounts.first(where: { $0.id == id })?.label
        }
        menu.addItem(self.disabledItem(self.state.isPiHandoffOutOfSync
            ? "Pi handoff out of sync — recorded \(recordedHandoffLabel ?? "unknown") is not confirmed active."
            : "Pi handoff: \(self.state.piHandoffStatus)"))
        if self.state.isPiHandoffOutOfSync {
            let recover = NSMenuItem(title: "Clear stale Pi handoff…", action: #selector(self.forgetStalePiHandoff), keyEquivalent: "")
            recover.target = self
            recover.isEnabled = self.piHandoffTask == nil
            menu.addItem(recover)
        }

        var accounts = snapshot.codexAccounts
        if accounts.isEmpty {
            // Show configured managed profiles immediately while the first refresh or login is in flight.
            accounts = self.state.managedCodexAccounts.map {
                CodexAccountSnapshot(
                    id: $0.id.uuidString,
                    label: $0.label,
                    email: $0.email,
                    usage: nil,
                    error: nil)
            }
        }

        guard !accounts.isEmpty else {
            menu.addItem(self.disabledItem("No managed Codex accounts configured."))
            let add = NSMenuItem(title: "Add a managed Codex account…", action: #selector(self.addManagedCodexAccount), keyEquivalent: "")
            add.target = self
            add.isEnabled = !self.state.isCodexAccountOperationInProgress
            menu.addItem(add)
            return
        }

        for (index, account) in accounts.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            self.addCodexAccountSection(to: menu, account: account)
        }
    }

    private func addCodexAccountSection(to menu: NSMenu, account: CodexAccountSnapshot) {
        let header = NSMenuItem(title: "Managed Codex — \(account.displayLabel)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        guard let codex = account.usage else {
            if let id = UUID(uuidString: account.id),
               self.state.authenticatingCodexAccountID == id
            {
                menu.addItem(self.disabledItem("Signing in… complete the Codex OAuth flow in your browser."))
            } else if let error = account.error {
                menu.addItem(self.disabledItem("Unavailable: \(self.truncated(error, limit: 100))"))
            } else {
                menu.addItem(self.disabledItem("No data yet"))
            }
            self.addPiHandoffControls(to: menu, accountID: account.id)
            return
        }

        let session = NSMenuItem(
            title: "Session left: \(Formatting.percent(codex.session?.remainingPercent)) (resets in \(Formatting.relativeReset(codex.session?.resetAt)))",
            action: nil,
            keyEquivalent: "")
        session.isEnabled = false
        menu.addItem(session)

        let weekly = NSMenuItem(
            title: "Weekly left: \(Formatting.percent(codex.weekly?.remainingPercent)) (resets in \(Formatting.relativeReset(codex.weekly?.resetAt)))",
            action: nil,
            keyEquivalent: "")
        weekly.isEnabled = false
        menu.addItem(weekly)

        let pendingCreditID = self.state.pendingCodexResetCreditID(for: account.id)
        if let pendingCreditID {
            let retry = NSMenuItem(title: "Retry pending saved reset…", action: #selector(self.useSavedReset), keyEquivalent: "")
            retry.target = self
            retry.representedObject = CodexResetSelection(accountID: account.id, creditID: pendingCreditID)
            retry.isEnabled = self.state.canRedeemCodexReset(accountID: account.id, creditID: pendingCreditID)
            menu.addItem(retry)
            if !retry.isEnabled, let reason = self.state.codexResetDisabledReason(for: account.id) {
                menu.addItem(self.disabledItem(reason))
            }
        }

        if let resetCredits = codex.resetCredits {
            let title = resetCredits.availableCount == 1
                ? "Saved resets: 1 available"
                : "Saved resets: \(resetCredits.availableCount) available"
            let resetItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let resetMenu = NSMenu(title: "Saved resets")

            if pendingCreditID != nil {
                resetMenu.addItem(self.disabledItem("Resolve the pending request before choosing another reset."))
            } else if resetCredits.availableCount == 0 {
                resetMenu.addItem(self.disabledItem("No saved resets"))
            } else if resetCredits.credits.isEmpty {
                resetMenu.addItem(self.disabledItem("Details unavailable; redemption is disabled to avoid spending an unspecified reset."))
            } else if self.state.canRedeemCodexResets(for: account.id) {
                for credit in resetCredits.credits {
                    let label = credit.title ?? credit.description ?? "Saved usage-limit reset"
                    let expiry = Formatting.dateTime(credit.expiresAt)
                    if self.state.canRedeemCodexReset(accountID: account.id, creditID: credit.id) {
                        let useReset = NSMenuItem(title: "Use: \(label) — expires \(expiry)…", action: #selector(self.useSavedReset), keyEquivalent: "")
                        useReset.target = self
                        useReset.representedObject = CodexResetSelection(accountID: account.id, creditID: credit.id)
                        resetMenu.addItem(useReset)
                    } else {
                        resetMenu.addItem(self.disabledItem("Pending reset: retry the same saved reset first"))
                    }
                }
            } else {
                resetMenu.addItem(.separator())
                resetMenu.addItem(self.disabledItem(self.state.codexResetDisabledReason(for: account.id)
                    ?? "Saved resets are temporarily unavailable."))
            }

            resetItem.submenu = resetMenu
            menu.addItem(resetItem)
        }

        self.addPiHandoffControls(to: menu, accountID: account.id)
    }

    private func addPiHandoffControls(to menu: NSMenu, accountID: String) {
        guard let id = UUID(uuidString: accountID),
              self.state.managedCodexAccounts.contains(where: { $0.id == id })
        else { return }

        if self.state.isPiHandoffOutOfSync && self.state.piHandoffAccountID == id {
            menu.addItem(self.disabledItem("Recorded handoff: \(self.state.managedCodexAccounts.first(where: { $0.id == id })?.label ?? "unknown") (not confirmed active)"))
            return
        }
        if self.state.piHandoffAccountID == id {
            menu.addItem(self.disabledItem("✓ Active in Pi"))
            let release = NSMenuItem(
                title: "Stop using this account in Pi…",
                action: #selector(self.releaseManagedCodexAccountFromPi(_:)),
                keyEquivalent: "")
            release.target = self
            release.representedObject = id
            release.isEnabled = !self.state.isCodexAccountOperationInProgress && !self.state.isPiHandoffOutOfSync
            menu.addItem(release)
        } else {
            let isAlreadyActive = self.state.activePiCodexAccountID == id
            if isAlreadyActive {
                menu.addItem(self.disabledItem("✓ Active in Pi"))
            }
            let useInPi = NSMenuItem(
                title: isAlreadyActive ? "Manage this active Pi account…" : "Use this account in Pi…",
                action: #selector(self.useManagedCodexAccountInPi(_:)),
                keyEquivalent: "")
            useInPi.target = self
            useInPi.representedObject = id
            useInPi.isEnabled = !self.state.isCodexAccountOperationInProgress && !self.state.isPiHandoffOutOfSync
            menu.addItem(useInPi)
        }
    }

    private func addClaudeSection(to menu: NSMenu, snapshot: AppSnapshot) {
        menu.addItem(self.disabledItem("Claude accounts"))
        let accounts = snapshot.claudeAccounts
        guard !accounts.isEmpty else {
            menu.addItem(self.disabledItem("No Claude accounts tracked. Add one in Settings."))
            return
        }
        for account in accounts {
            menu.addItem(.separator())
            let profile = self.state.claudeAccounts.first(where: { $0.id == account.id })
            let email = account.codeUsage?.identity.email ?? account.quota?.email ?? profile?.codeEmail ?? profile?.email
            menu.addItem(self.disabledItem(email.map { "\(account.label) — \($0)" } ?? account.label))
            if account.codeUsage == nil, self.state.currentConfig.claudeUsageSource == .claudeCode {
                let source = account.quotaSource == .defaultClaudeCode ? "default login" : "configured profile"
                menu.addItem(self.disabledItem("Source: Claude Code — \(source)"))
            }
            if let codeUsage = account.codeUsage {
                let source = account.quotaSource == .defaultClaudeCode ? "default login" : "configured profile"
                menu.addItem(self.disabledItem("Source: Claude Code — \(source)"))
                func usageLine(_ title: String, _ window: ClaudeCLIUsageWindow?) -> NSMenuItem? {
                    guard let window else { return nil }
                    let remaining = Formatting.percent(100 - window.usedPercent)
                    let reset = window.resetDescription.map { " (\($0))" } ?? ""
                    return self.disabledItem("\(title) remaining: \(remaining)\(reset)")
                }
                if let item = usageLine("5h", codeUsage.usage.fiveHour) { menu.addItem(item) }
                if let item = usageLine("Weekly", codeUsage.usage.weekly) { menu.addItem(item) }
                for model in codeUsage.usage.modelWindows {
                    if let item = usageLine("\(model.title) weekly", model.window) { menu.addItem(item) }
                }
                if let error = account.quotaError {
                    menu.addItem(self.disabledItem("Last known reading — not refreshed"))
                    menu.addItem(self.disabledItem("Refresh error: \(self.truncated(error, limit: 100))"))
                }
                menu.addItem(self.disabledItem("Last checked: \(Formatting.lastUpdated(codeUsage.capturedAt))"))
                menu.addItem(self.disabledItem("Claude Code may return cached readings."))
            } else if let quota = account.quota {
                menu.addItem(self.disabledItem("Source: OAuth API — \(account.quotaSource.title)"))
                if let fiveHour = quota.fiveHour {
                    menu.addItem(self.disabledItem("5h remaining: \(Formatting.percent(fiveHour.remainingPercent)) (resets in \(Formatting.relativeReset(fiveHour.resetAt)))"))
                }
                if let weekly = quota.weekly {
                    menu.addItem(self.disabledItem("Weekly remaining: \(Formatting.percent(weekly.remainingPercent)) (resets in \(Formatting.relativeReset(weekly.resetAt)))"))
                }
                for model in quota.modelWindows {
                    menu.addItem(self.disabledItem("\(model.title) weekly: \(Formatting.percent(model.window.remainingPercent)) remaining (resets in \(Formatting.relativeReset(model.window.resetAt)))"))
                }
                if let extra = quota.extraUsage, let spend = extra.usedUSD {
                    let cap = extra.limitUSD.map(Formatting.currency) ?? "limit unavailable"
                    menu.addItem(self.disabledItem("Extra usage: \(Formatting.currency(spend)) / \(cap)"))
                }
            } else if let error = account.quotaError {
                menu.addItem(self.disabledItem("Quota unavailable: \(self.truncated(error, limit: 100))"))
            } else {
                menu.addItem(self.disabledItem("Quota unavailable"))
            }
            if let error = account.quotaError, account.quota != nil {
                menu.addItem(self.disabledItem("Quota unavailable: \(self.truncated(error, limit: 100))"))
            }
            if let localError = account.localError {
                menu.addItem(self.disabledItem("Local usage unavailable: \(self.truncated(localError, limit: 100))"))
            }
            if let local = account.localUsage, local.fileCount == 0 {
                menu.addItem(self.disabledItem("No local sessions yet."))
            } else if let local = account.localUsage {
                let now = Date()
                for (title, interval) in [("Today", Calendar.current.startOfDay(for: now)), ("7d", now.addingTimeInterval(-7 * 24 * 60 * 60)), ("30d", now.addingTimeInterval(-30 * 24 * 60 * 60))] {
                    let summary = ClaudeTokenSummary.aggregate(rows: local.rows, since: interval, now: now)
                    let item = NSMenuItem(title: "Local tokens — \(title): \(Formatting.compactNumber(summary.totalTokens))", action: nil, keyEquivalent: "")
                    let details = NSMenu(title: title)
                    details.addItem(self.disabledItem("Input: \(Formatting.compactNumber(summary.inputTokens))"))
                    details.addItem(self.disabledItem("Output: \(Formatting.compactNumber(summary.outputTokens))"))
                    details.addItem(self.disabledItem("Cache read: \(Formatting.compactNumber(summary.cacheReadTokens))"))
                    details.addItem(self.disabledItem("Cache write: \(Formatting.compactNumber(summary.cacheWriteTokens))"))
                    item.submenu = details
                    menu.addItem(item)
                }
                if local.unreadableFileCount > 0 {
                    menu.addItem(self.disabledItem("Partial logs: \(local.unreadableFileCount) unreadable file(s)."))
                }
                menu.addItem(self.disabledItem("Profile history only; may include prior logins."))
            }
        }
    }

    private func addOpenCodeSection(to menu: NSMenu, snapshot: AppSnapshot) {
        let header = NSMenuItem(title: "OpenCode Go", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        guard let openCode = snapshot.openCode else {
            menu.addItem(self.disabledItem("No data"))
            return
        }

        let workspace = NSMenuItem(title: "Workspace: \(openCode.workspaceID)", action: nil, keyEquivalent: "")
        workspace.isEnabled = false
        menu.addItem(workspace)

        if let limits = openCode.limits {
            let fiveHour = NSMenuItem(
                title: "5h left: \(Formatting.percent(limits.fiveHour?.remainingPercent)) (resets in \(Formatting.relativeReset(limits.fiveHour?.resetAt)))",
                action: nil,
                keyEquivalent: ""
            )
            fiveHour.isEnabled = false
            menu.addItem(fiveHour)

            let weekly = NSMenuItem(
                title: "Weekly left: \(Formatting.percent(limits.weekly?.remainingPercent)) (resets in \(Formatting.relativeReset(limits.weekly?.resetAt)))",
                action: nil,
                keyEquivalent: ""
            )
            weekly.isEnabled = false
            menu.addItem(weekly)

            let monthly = NSMenuItem(
                title: "Monthly left: \(Formatting.percent(limits.monthly?.remainingPercent)) (resets in \(Formatting.relativeReset(limits.monthly?.resetAt)))",
                action: nil,
                keyEquivalent: ""
            )
            monthly.isEnabled = false
            menu.addItem(monthly)
        } else {
            menu.addItem(self.disabledItem("Billing summary unavailable from current OpenCode API"))
        }

        menu.addItem(self.disabledItem("Usage rows fetched: \(Formatting.compactNumber(openCode.rows.count))"))

        let latestUsage = openCode.rows.first?.timeCreated
        if let latestUsage {
            menu.addItem(self.disabledItem("Latest usage: \(Formatting.lastUpdated(latestUsage))"))
        }

        let lastFiveHours = OpenCodeModelSummary.aggregate(rows: openCode.rows, window: 5 * 60 * 60)
        let lastSevenDays = OpenCodeModelSummary.aggregate(rows: openCode.rows, window: 7 * 24 * 60 * 60)

        menu.addItem(.separator())
        let fiveHeader = NSMenuItem(title: "Usage history (last 5h)", action: nil, keyEquivalent: "")
        fiveHeader.isEnabled = false
        menu.addItem(fiveHeader)

        for item in lastFiveHours {
            let row = NSMenuItem(
                title: "• \(item.model): \(item.requestCount) req • \(Formatting.currency(item.totalCostUSD))",
                action: nil,
                keyEquivalent: ""
            )
            row.isEnabled = false
            menu.addItem(row)
        }

        menu.addItem(.separator())
        let weekHeader = NSMenuItem(title: "Usage history (last 7d)", action: nil, keyEquivalent: "")
        weekHeader.isEnabled = false
        menu.addItem(weekHeader)

        for item in lastSevenDays {
            let row = NSMenuItem(
                title: "• \(item.model): \(item.requestCount) req • \(Formatting.currency(item.totalCostUSD))",
                action: nil,
                keyEquivalent: ""
            )
            row.isEnabled = false
            menu.addItem(row)
        }
    }

    private func addPiSection(to menu: NSMenu, snapshot: AppSnapshot) {
        let header = NSMenuItem(title: "Pi", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        guard let pi = snapshot.pi else {
            menu.addItem(self.disabledItem("No data"))
            return
        }

        if let selected = self.piSelectedDevice, !pi.deviceOptions.contains(selected) {
            self.piSelectedDevice = nil
        }
        let hasNamedDevice = pi.deviceOptions.contains { device in
            if case .named = device { return true }
            return false
        }
        let localDeviceID = (self.state.currentConfig.piLocalDeviceID ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        func deviceTitle(_ device: PiDevice) -> String {
            if case let .named(id) = device,
               !localDeviceID.isEmpty,
               id.trimmingCharacters(in: .whitespacesAndNewlines) == localDeviceID {
                return "\(device.title) (This Mac)"
            }
            return device.title
        }
        if hasNamedDevice {
            let selectedTitle = self.piSelectedDevice.map(deviceTitle) ?? "All Macs"
            let deviceItem = NSMenuItem(title: "Device: \(selectedTitle)", action: nil, keyEquivalent: "")
            let deviceMenu = NSMenu(title: "Pi device")
            let allDevices = NSMenuItem(title: "All Macs", action: #selector(self.selectPiDevice(_:)), keyEquivalent: "")
            allDevices.target = self
            allDevices.representedObject = "all"
            allDevices.state = self.piSelectedDevice == nil ? .on : .off
            deviceMenu.addItem(allDevices)
            for device in pi.deviceOptions {
                let item = NSMenuItem(title: deviceTitle(device), action: #selector(self.selectPiDevice(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = device
                item.state = self.piSelectedDevice == device ? .on : .off
                deviceMenu.addItem(item)
            }
            deviceItem.submenu = deviceMenu
            menu.addItem(deviceItem)
        }

        let usage = pi.usage(for: self.piSelectedDevice)
        let rows = usage.rows
        let now = Date()
        let calendar = Calendar.current
        let today = PiUsageAggregation.summary(rows: rows, window: .today, now: now, calendar: calendar)
        let lastSevenDays = PiUsageAggregation.summary(rows: rows, window: .lastSevenDays, now: now, calendar: calendar)
        let lastThirtyDays = PiUsageAggregation.summary(rows: rows, window: .lastThirtyDays, now: now, calendar: calendar)
        let lastNinetyDays = PiUsageAggregation.summary(rows: rows, window: .lastNinetyDays, now: now, calendar: calendar)

        menu.addItem(self.disabledItem("All-time: \(Formatting.compactNumber(usage.sessionCount)) files • \(Formatting.compactNumber(PiUsageAggregation.requestCount(rows: rows))) requests"))
        menu.addItem(self.disabledItem("Local: \(Formatting.abbreviatedPath(pi.sessionsDirectory))"))
        if pi.archiveDirectoryCount > 0 {
            menu.addItem(self.disabledItem("Archive directories configured: \(pi.archiveDirectoryCount)"))
        }
        if !pi.sourceWarnings.isEmpty {
            menu.addItem(self.disabledItem("Pi totals may be incomplete (see Errors)"))
        }
        let chartDatasets = PiUsageAggregation.chartDatasets(
            rows: rows,
            now: now,
            calendar: calendar)
        let summaryChartItem = NSMenuItem(title: "Pi usage summaries and token chart", action: nil, keyEquivalent: "")
        // The embedded segmented control handles its own click, so this menu
        // item must remain enabled while the menu is tracking.
        summaryChartItem.isEnabled = true
        summaryChartItem.view = PiUsageSummaryChartView(
            summaries: [
                PiUsageSummaryChartView.Summary(
                    title: PiUsageWindow.today.title,
                    detail: self.piSummaryText(today)),
                PiUsageSummaryChartView.Summary(
                    title: PiUsageWindow.lastSevenDays.title,
                    detail: self.piSummaryText(lastSevenDays)),
                PiUsageSummaryChartView.Summary(
                    title: PiUsageWindow.lastThirtyDays.title,
                    detail: self.piSummaryText(lastThirtyDays)),
                PiUsageSummaryChartView.Summary(
                    title: PiUsageWindow.lastNinetyDays.title,
                    detail: self.piSummaryText(lastNinetyDays)),
            ],
            datasets: chartDatasets,
            initialRange: .ninetyDays)
        menu.addItem(summaryChartItem)

        menu.addItem(.separator())

        let topModels = PiUsageAggregation.groupByModel(
            rows: rows,
            window: .lastSevenDays,
            now: now,
            calendar: calendar)
        menu.addItem(self.groupSubmenuItem(
            title: "Top models by tokens (7d)",
            groups: topModels,
            transformLabel: { $0 }
        ))

        let topProviders = PiUsageAggregation.groupByProvider(
            rows: rows,
            window: .lastThirtyDays,
            now: now,
            calendar: calendar)
        menu.addItem(self.groupSubmenuItem(
            title: "Top providers by tokens (30d)",
            groups: topProviders,
            transformLabel: { $0 }
        ))

        let topProjects = PiUsageAggregation.groupByProject(
            rows: rows,
            window: .lastThirtyDays,
            now: now,
            calendar: calendar)
        menu.addItem(self.groupSubmenuItem(
            title: "Top projects by tokens (30d)",
            groups: topProjects,
            transformLabel: { Formatting.abbreviatedPath($0) }
        ))

        let dataQuality = NSMenuItem(title: "Data quality", action: nil, keyEquivalent: "")
        let dataQualityMenu = NSMenu(title: "Data quality")
        dataQualityMenu.addItem(self.disabledItem("Zero-cost rows: \(Formatting.compactNumber(usage.zeroCostRowCount))"))
        dataQualityMenu.addItem(self.disabledItem("Forked sessions: \(Formatting.compactNumber(usage.forkedSessionCount))"))
        dataQualityMenu.addItem(self.disabledItem("Fork dedupe: \(self.state.currentConfig.piDeduplicateForkHistory ? "on" : "off")"))
        dataQuality.submenu = dataQualityMenu
        menu.addItem(dataQuality)
    }

    private func addSettingsSection(to menu: NSMenu) {
        let config = self.state.currentConfig

        let settingsItem = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        let settingsMenu = NSMenu(title: "Settings")

        let codexToggle = NSMenuItem(title: "Enable Codex", action: #selector(self.toggleCodexEnabled), keyEquivalent: "")
        codexToggle.target = self
        codexToggle.state = config.codexEnabled ? .on : .off
        settingsMenu.addItem(codexToggle)

        let autoRedeemResetsToggle = NSMenuItem(title: "Auto-use Codex resets in final hour", action: #selector(self.toggleAutoRedeemExpiringCodexResets), keyEquivalent: "")
        autoRedeemResetsToggle.target = self
        autoRedeemResetsToggle.state = config.autoRedeemExpiringCodexResets ? .on : .off
        autoRedeemResetsToggle.isEnabled = config.codexEnabled
        settingsMenu.addItem(autoRedeemResetsToggle)

        let managedAccountsItem = NSMenuItem(title: "Managed Codex accounts", action: nil, keyEquivalent: "")
        let managedAccountsMenu = NSMenu(title: "Managed Codex accounts")
        let addManagedAccount = NSMenuItem(title: "Add Codex account…", action: #selector(self.addManagedCodexAccount), keyEquivalent: "")
        addManagedAccount.target = self
        addManagedAccount.isEnabled = !self.state.isCodexAccountOperationInProgress
        managedAccountsMenu.addItem(addManagedAccount)

        if self.state.isAuthenticatingCodexAccount {
            let cancelLogin = NSMenuItem(title: "Cancel Codex sign-in", action: #selector(self.cancelManagedCodexLogin), keyEquivalent: "")
            cancelLogin.target = self
            managedAccountsMenu.addItem(cancelLogin)
        }

        managedAccountsMenu.addItem(.separator())
        for profile in self.state.managedCodexAccounts {
            let accountItem = NSMenuItem(title: profile.email.map { "\(profile.label) — \($0)" } ?? profile.label, action: nil, keyEquivalent: "")
            let accountMenu = NSMenu(title: profile.label)

            let select = NSMenuItem(title: "Use for menu-bar glyph", action: #selector(self.selectCodexPrimaryAccount(_:)), keyEquivalent: "")
            select.target = self
            select.representedObject = profile.id
            select.state = self.state.primaryCodexAccountKey == profile.id.uuidString ? .on : .off
            select.isEnabled = !self.state.isCodexAccountOperationInProgress
            accountMenu.addItem(select)

            let piIsActive = self.state.activePiCodexAccountID == profile.id
            if piIsActive && self.state.piHandoffAccountID == profile.id {
                let release = NSMenuItem(title: "Stop using this account in Pi…", action: #selector(self.releaseManagedCodexAccountFromPi(_:)), keyEquivalent: "")
                release.target = self
                release.representedObject = profile.id
                release.isEnabled = !self.state.isCodexAccountOperationInProgress && !self.state.isPiHandoffOutOfSync
                accountMenu.addItem(release)
            } else {
                let useInPi = NSMenuItem(title: piIsActive ? "Manage this active Pi account…" : "Use this account in Pi…", action: #selector(self.useManagedCodexAccountInPi(_:)), keyEquivalent: "")
                useInPi.target = self
                useInPi.representedObject = profile.id
                useInPi.isEnabled = !self.state.isCodexAccountOperationInProgress && !self.state.isPiHandoffOutOfSync
                accountMenu.addItem(useInPi)
            }

            let reauthenticate = NSMenuItem(title: "Sign in again…", action: #selector(self.reauthenticateManagedCodexAccount(_:)), keyEquivalent: "")
            reauthenticate.target = self
            reauthenticate.representedObject = profile.id
            reauthenticate.isEnabled = !self.state.isCodexAccountOperationInProgress && !piIsActive && !self.state.isPiHandoffOutOfSync
            accountMenu.addItem(reauthenticate)

            let remove = NSMenuItem(title: "Remove account…", action: #selector(self.removeManagedCodexAccount(_:)), keyEquivalent: "")
            remove.target = self
            remove.representedObject = profile.id
            remove.isEnabled = !self.state.isCodexAccountOperationInProgress && !piIsActive && !self.state.isPiHandoffOutOfSync
            accountMenu.addItem(remove)

            accountItem.submenu = accountMenu
            managedAccountsMenu.addItem(accountItem)
        }
        managedAccountsItem.submenu = managedAccountsMenu
        settingsMenu.addItem(managedAccountsItem)

        // OpenCode Go settings remain implemented but are intentionally hidden until needed again.
        let claudeToggle = NSMenuItem(title: "Enable Claude", action: #selector(self.toggleClaudeEnabled), keyEquivalent: "")
        claudeToggle.target = self
        claudeToggle.state = config.claudeEnabled ? .on : .off
        settingsMenu.addItem(claudeToggle)

        let claudeAccountsItem = NSMenuItem(title: "Claude accounts", action: nil, keyEquivalent: "")
        let claudeAccountsMenu = NSMenu(title: "Claude accounts")
        for (title, action) in [("Add Claude account…", #selector(self.addClaudeAccount)), ("Track default Claude Code login…", #selector(self.trackDefaultClaudeAccount)), ("Track existing Claude profile…", #selector(self.trackExistingClaudeAccount))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = config.claudeEnabled && self.claudeLoginTask == nil && !self.state.isCodexAccountOperationInProgress
            claudeAccountsMenu.addItem(item)
        }
        let usageSourceItem = NSMenuItem(title: "Usage source", action: nil, keyEquivalent: "")
        let usageSourceMenu = NSMenu(title: "Usage source")
        for (title, source) in [("Claude Code (recommended)", ClaudeUsageSource.claudeCode), ("OAuth API", ClaudeUsageSource.oauth)] {
            let item = NSMenuItem(title: title, action: #selector(self.setClaudeUsageSource(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = source.rawValue
            item.state = config.claudeUsageSource == source ? .on : .off
            usageSourceMenu.addItem(item)
        }
        usageSourceItem.submenu = usageSourceMenu
        claudeAccountsMenu.addItem(usageSourceItem)
        let autoRefreshTitle = config.claudeUsageSource == .claudeCode
            ? "Automatically refresh Claude Code usage…"
            : "Automatically refresh expired Claude logins…"
        let autoRefresh = NSMenuItem(title: autoRefreshTitle, action: #selector(self.toggleClaudeAutoRefresh), keyEquivalent: "")
        autoRefresh.target = self
        autoRefresh.state = config.claudeAutoRefreshEnabled ? .on : .off
        autoRefresh.isEnabled = !self.state.isCodexAccountOperationInProgress && self.claudeLoginTask == nil
        claudeAccountsMenu.addItem(autoRefresh)
        if self.claudeLoginTask != nil {
            let cancel = NSMenuItem(title: "Cancel sign-in", action: #selector(self.cancelClaudeLogin), keyEquivalent: "")
            cancel.target = self
            claudeAccountsMenu.addItem(cancel)
        }
        claudeAccountsMenu.addItem(.separator())
        for profile in self.state.claudeAccounts {
            let accountItem = NSMenuItem(title: profile.email.map { "\(profile.label) — \($0)" } ?? profile.label, action: nil, keyEquivalent: "")
            let accountMenu = NSMenu(title: profile.label)
            let signIn = NSMenuItem(title: "Sign in…", action: #selector(self.authenticateClaudeAccount(_:)), keyEquivalent: "")
            signIn.target = self
            signIn.representedObject = profile.id
            signIn.isEnabled = !self.state.isCodexAccountOperationInProgress && self.claudeLoginTask == nil
            accountMenu.addItem(signIn)
            let usesDefault = self.state.snapshot.claudeAccounts.first(where: { $0.id == profile.id })?.quotaSource == .defaultClaudeCode
            if usesDefault {
                accountMenu.addItem(self.disabledItem("Quota uses the default Claude Code login"))
            }
            let usesClaudeCode = config.claudeUsageSource == .claudeCode
            let refreshTitle = usesClaudeCode
                ? (usesDefault ? "Refresh default Claude Code usage…" : "Refresh Claude Code usage…")
                : (usesDefault ? "Refresh / allow default login Keychain access…" : "Refresh / allow Keychain access…")
            let refresh = NSMenuItem(title: refreshTitle, action: #selector(self.refreshClaudeAccount(_:)), keyEquivalent: "")
            refresh.target = self
            refresh.representedObject = profile.id
            refresh.isEnabled = !self.state.isCodexAccountOperationInProgress && self.claudeLoginTask == nil
            accountMenu.addItem(refresh)
            let command = NSMenuItem(title: "Copy Claude Code launch command", action: #selector(self.copyClaudeLaunchCommand(_:)), keyEquivalent: "")
            command.target = self
            command.representedObject = profile.id
            accountMenu.addItem(command)
            let setupCommand = NSMenuItem(title: usesDefault ? "Copy default login refresh setup command" : "Copy refresh setup command", action: #selector(self.copyClaudeRefreshSetupCommand(_:)), keyEquivalent: "")
            setupCommand.target = self
            setupCommand.representedObject = profile.id
            accountMenu.addItem(setupCommand)
            let remove = NSMenuItem(title: "Remove from tracking…", action: #selector(self.removeClaudeAccount(_:)), keyEquivalent: "")
            remove.target = self
            remove.representedObject = profile.id
            remove.isEnabled = !self.state.isCodexAccountOperationInProgress && self.claudeLoginTask == nil
            accountMenu.addItem(remove)
            accountItem.submenu = accountMenu
            claudeAccountsMenu.addItem(accountItem)
        }
        claudeAccountsItem.submenu = claudeAccountsMenu
        claudeAccountsItem.isEnabled = config.claudeEnabled
        settingsMenu.addItem(claudeAccountsItem)

        let piToggle = NSMenuItem(title: "Enable Pi", action: #selector(self.togglePiEnabled), keyEquivalent: "")
        piToggle.target = self
        piToggle.state = config.piEnabled ? .on : .off
        settingsMenu.addItem(piToggle)

        let launchAtLoginItem = NSMenuItem(title: "Start at login", action: #selector(self.toggleLaunchAtLogin), keyEquivalent: "")
        launchAtLoginItem.target = self
        launchAtLoginItem.state = LaunchAtLoginManager.isEnabled() ? .on : .off
        settingsMenu.addItem(launchAtLoginItem)

        let refreshItem = NSMenuItem(title: "Refresh interval", action: nil, keyEquivalent: "")
        let refreshMenu = NSMenu(title: "Refresh interval")
        for seconds in [60, 300, 600, 1800] {
            let item = NSMenuItem(title: self.refreshLabel(seconds), action: #selector(self.setRefreshInterval(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = seconds
            item.state = config.refreshIntervalSeconds == seconds ? .on : .off
            refreshMenu.addItem(item)
        }
        refreshItem.submenu = refreshMenu
        settingsMenu.addItem(refreshItem)

        settingsMenu.addItem(.separator())

        let piDedupeToggle = NSMenuItem(title: "Deduplicate Pi fork history", action: #selector(self.togglePiDeduplicateForkHistory), keyEquivalent: "")
        piDedupeToggle.target = self
        piDedupeToggle.state = config.piDeduplicateForkHistory ? .on : .off
        settingsMenu.addItem(piDedupeToggle)

        let setPiSessionsDir = NSMenuItem(title: "Set Pi sessions directory…", action: #selector(self.setPiSessionsDirectory), keyEquivalent: "")
        setPiSessionsDir.target = self
        settingsMenu.addItem(setPiSessionsDir)

        let clearPiSessionsDir = NSMenuItem(title: "Clear Pi sessions directory", action: #selector(self.clearPiSessionsDirectory), keyEquivalent: "")
        clearPiSessionsDir.target = self
        clearPiSessionsDir.isEnabled = (config.piSessionsDirectory?.isEmpty == false)
        settingsMenu.addItem(clearPiSessionsDir)

        settingsMenu.addItem(.separator())

        let revealConfig = NSMenuItem(title: "Reveal config in Finder", action: #selector(self.revealConfigFile), keyEquivalent: "")
        revealConfig.target = self
        settingsMenu.addItem(revealConfig)

        if ConfigStore.isEnvironmentOverrideActive {
            settingsMenu.addItem(.separator())
            let notice = NSMenuItem(title: "Env overrides are active", action: nil, keyEquivalent: "")
            notice.isEnabled = false
            settingsMenu.addItem(notice)
        }

        settingsItem.submenu = settingsMenu
        menu.addItem(settingsItem)
    }

    private func refreshLabel(_ seconds: Int) -> String {
        switch seconds {
        case 60: "Every 1 minute"
        case 300: "Every 5 minutes"
        case 600: "Every 10 minutes"
        case 1800: "Every 30 minutes"
        default: "Every \(seconds)s"
        }
    }

    private func applyConfigMutation(_ mutate: (inout AppConfig) -> Void, refresh: Bool = true) {
        var config = self.state.currentConfig
        mutate(&config)
        _ = self.state.persistConfig(config)
        self.startRefreshLoop()
        self.rebuildMenu()

        if refresh {
            Task { [weak self] in
                await self?.refreshAndUpdateMenu()
            }
        }
    }

    private func showAlert(title: String, message: String, style: NSAlert.Style = .informational) {
        NSRunningApplication.current.activate()
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = style
        alert.addButton(withTitle: "OK")
        _ = alert.runModal()
    }

    private func promptForValue(
        title: String,
        message: String,
        defaultValue: String,
        placeholder: String
    ) -> String? {
        NSRunningApplication.current.activate()
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        input.isEditable = true
        input.isSelectable = true
        input.stringValue = defaultValue
        input.placeholderString = placeholder
        alert.accessoryView = input

        let alertWindow = alert.window
        alertWindow.initialFirstResponder = input
        alertWindow.makeFirstResponder(input)

        let result = alert.runModal()
        guard result == .alertFirstButtonReturn else { return nil }
        return input.stringValue
    }

    private func truncated(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let prefix = text.prefix(max(0, limit - 1))
        return "\(prefix)…"
    }

    private func addClaudeSwitcherSection(to menu: NSMenu, accounts: [ClaudeSwitcherAccount]) {
        menu.addItem(self.disabledItem("Claude accounts in Pi"))
        guard !accounts.isEmpty else {
            menu.addItem(self.disabledItem("No accounts. Add one with: claude-account add <email>"))
            return
        }
        let now = Date()
        for account in accounts {
            menu.addItem(.separator())
            menu.addItem(self.disabledItem(account.isActive ? "\(account.email) — active" : account.email))
            guard let usage = account.usage else {
                menu.addItem(self.disabledItem("No usage seen yet. Use this account in Pi to record it."))
                continue
            }
            for (title, window) in [("5h", usage.fiveHour), ("Weekly", usage.weekly)] {
                guard let window else { continue }
                if let resetAt = window.resetAt, resetAt <= now {
                    menu.addItem(self.disabledItem("\(title): reset since last seen"))
                } else {
                    menu.addItem(self.disabledItem("\(title) remaining: \(Formatting.percent(window.remainingPercent)) (resets in \(Formatting.relativeReset(window.resetAt)))"))
                }
            }
            menu.addItem(self.disabledItem("Last seen in Pi: \(Formatting.lastSeen(usage.capturedAt, now: now))"))
        }
        if let error = self.claudeCentral.error {
            menu.addItem(.separator())
            menu.addItem(self.disabledItem("Other Macs' readings unavailable: \(self.truncated(error, limit: 80))"))
        }
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func piSummaryText(_ summary: PiSummary) -> String {
        "\(Formatting.currency(summary.totalCostUSD)) • \(Formatting.compactNumber(summary.requestCount)) req • \(Formatting.tokens(summary.totalTokens))"
    }

    private func groupSubmenuItem(
        title: String,
        groups: [PiGroupSummary],
        transformLabel: (String) -> String
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)

        if groups.isEmpty {
            submenu.addItem(self.disabledItem("No usage"))
        } else {
            for group in groups {
                let label = self.truncated(transformLabel(group.label), limit: 64)
                submenu.addItem(self.disabledItem(
                    "• \(label): \(Formatting.currency(group.totalCostUSD)) • \(Formatting.compactNumber(group.requestCount)) req • \(Formatting.tokens(group.totalTokens))"
                ))
            }
        }

        item.submenu = submenu
        return item
    }

    private func updateStatusTitle(snapshot: AppSnapshot) {
        let codexSession = snapshot.codex?.session.map { Int($0.remainingPercent.rounded()) }
        let codexSessionResetAt = snapshot.codex?.session?.resetAt
        let codexWeekly = snapshot.codex?.weekly.map { Int($0.remainingPercent.rounded()) }
        let codexWeeklyResetAt = snapshot.codex?.weekly?.resetAt

        let goSession = snapshot.openCode?.limits?.fiveHour.map { Int($0.remainingPercent.rounded()) }
        let goSessionResetAt = snapshot.openCode?.limits?.fiveHour?.resetAt
        let goWeekly = snapshot.openCode?.limits?.weekly.map { Int($0.remainingPercent.rounded()) }
        let goWeeklyResetAt = snapshot.openCode?.limits?.weekly?.resetAt

        guard let button = self.statusItem.button else { return }

        if let image = StatusIconText.makeStackedImage(
            codexSession: codexSession,
            codexSessionResetAt: codexSessionResetAt,
            codexWeekly: codexWeekly,
            codexWeeklyResetAt: codexWeeklyResetAt,
            openCodeSession: goSession,
            openCodeSessionResetAt: goSessionResetAt,
            openCodeWeekly: goWeekly,
            openCodeWeeklyResetAt: goWeeklyResetAt
        ) {
            button.image = image
            button.imagePosition = .imageOnly
            button.title = ""
        } else {
            button.image = nil
            button.title = "LLM"
        }
    }

    @objc private func refreshNow() {
        Task { [weak self] in
            await self?.refreshAndUpdateMenu(forceClaude: true)
        }
    }

    @objc private func useSavedReset(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? CodexResetSelection,
              let account = self.state.snapshot.codexAccounts.first(where: { $0.id == selection.accountID }),
              let usage = account.usage
        else { return }
        let isRetry = self.state.pendingCodexResetCreditID(for: account.id) == selection.creditID
        let selectedCredit = usage.resetCredits?.credits.first(where: { $0.id == selection.creditID })
        guard self.state.canRedeemCodexReset(accountID: account.id, creditID: selection.creditID),
              isRetry || ((usage.resetCredits?.availableCount ?? 0) > 0 && selectedCredit?.status?.lowercased() == "available")
        else {
            self.showAlert(title: "Saved reset is no longer available", message: "Refresh the selected Codex account and choose a current reset.", style: .warning)
            return
        }

        let label = selectedCredit?.title ?? selectedCredit?.description ?? "the selected saved reset"
        let expiry = " It expires \(Formatting.dateTime(selectedCredit?.expiresAt))."

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = isRetry ? "Retry pending Codex reset?" : "Use saved Codex reset?"
        alert.informativeText = isRetry
            ? "This retries the original request with the same account, saved reset, and idempotency key. If it already succeeded, no additional reset will be spent.\n\nAccount: \(account.displayLabel)"
            : "This will spend one saved reset on the selected Codex account. This cannot be undone.\n\nAccount: \(account.displayLabel)\nSelected: \(label).\(expiry)"
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: isRetry ? "Retry request" : "Use reset")
        NSRunningApplication.current.activate()
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.state.consumeCodexResetCredit(
                    accountID: selection.accountID,
                    creditID: selection.creditID)
                self.rebuildMenu()
                self.showResetOutcome(result)
            } catch {
                self.rebuildMenu()
                self.showAlert(title: "Could not use saved reset", message: error.localizedDescription, style: .warning)
            }
        }
    }

    private func showResetOutcome(_ result: CodexResetRedemptionResult) {
        let refreshNote = result.refreshError.map { "\n\nThe reset result is confirmed, but usage could not be refreshed: \($0). Use Refresh now before choosing another reset." } ?? ""

        switch result.outcome {
        case "reset", "alreadyRedeemed", "already_redeemed":
            let message = result.refreshError == nil
                ? "Codex usage was refreshed and the display has been updated."
                : "Codex reset was applied.\(refreshNote)"
            self.showAlert(title: "Saved reset used", message: message)
        case "nothingToReset", "nothing_to_reset":
            self.showAlert(title: "No usage window needed resetting", message: "Your saved reset was not used.\(refreshNote)", style: .warning)
        case "noCredit", "no_credit":
            self.showAlert(title: "No saved reset available", message: "The available reset credits changed before redemption.\(refreshNote)", style: .warning)
        default:
            self.showAlert(title: "Saved reset was not applied", message: "Codex returned: \(result.outcome).\(refreshNote)", style: .warning)
        }
    }

    @objc private func addManagedCodexAccount() {
        let defaultLabel = "Codex account \(self.state.managedCodexAccounts.count + 1)"
        guard let label = self.promptForValue(
            title: "Add managed Codex account",
            message: "Choose a label. Credentials will be stored only in this app's isolated CODEX_HOME.",
            defaultValue: defaultLabel,
            placeholder: "Personal, work, …")
        else { return }

        do {
            let profile = try self.state.createManagedCodexAccount(label: label)
            self.showAlert(
                title: "Sign in to \(profile.label)",
                message: "Codex's OAuth login will open in your browser. If it only prints a safe OpenAI sign-in URL, LLM Usage Bar will open that URL for you. Complete it there, then return to LLM Usage Bar.")
            self.startManagedCodexLogin(accountID: profile.id, isNewAccount: true)
        } catch {
            self.showAlert(title: "Could not add Codex account", message: error.localizedDescription, style: .warning)
        }
    }

    @objc private func cancelManagedCodexLogin() {
        self.managedLoginTask?.cancel()
    }

    @objc private func selectCodexPrimaryAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        self.state.selectPrimaryCodexAccount(id)
        self.rebuildMenu()
        // The selected account is part of the data source, not just menu presentation. Refresh it
        // immediately so the glyph and reset controls cannot continue showing another account.
        Task { [weak self] in
            await self?.refreshAndUpdateMenu()
        }
    }

    @objc private func useManagedCodexAccountInPi(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let profile = self.state.managedCodexAccounts.first(where: { $0.id == id })
        else { return }

        let isAlreadyActive = self.state.activePiCodexAccountID == id && self.state.piHandoffAccountID == nil
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = isAlreadyActive
            ? "Manage the active \(profile.label) Pi account?"
            : "Use \(profile.label) in Pi?"
        alert.informativeText = isAlreadyActive
            ? "Pi is already authenticated as this account. LLM Usage Bar will keep Pi's current credential and remove the duplicate credential from its isolated managed CODEX_HOME, so only Pi owns the live refresh token. Switching away later will save Pi's latest tokens back to this profile."
            : "This moves the selected account's live OAuth credential into ~/.pi/agent/auth.json under openai-codex. Its isolated managed CODEX_HOME will no longer contain a second active copy; other managed accounts stay isolated.\n\nExit running Pi sessions before switching. Resume or restart them after the switch so they reload the new account. If Pi refreshes the token later, switching away will save the latest tokens back to this account before another account is activated."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: isAlreadyActive ? "Manage account" : "Use in Pi")
        NSRunningApplication.current.activate()
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        self.startPiCodexHandoff(accountID: id, activate: true)
    }

    @objc private func releaseManagedCodexAccountFromPi(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let profile = self.state.managedCodexAccounts.first(where: { $0.id == id })
        else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Stop using \(profile.label) in Pi?"
        alert.informativeText = "LLM Usage Bar will save Pi's latest OAuth tokens into this account's isolated CODEX_HOME and remove openai-codex from ~/.pi/agent/auth.json. Exit running Pi sessions first; resume them only after they have reloaded their credentials."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Stop using in Pi")
        NSRunningApplication.current.activate()
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        self.startPiCodexHandoff(accountID: id, activate: false)
    }

    private func startPiCodexHandoff(accountID: UUID, activate: Bool) {
        guard self.piHandoffTask == nil else {
            self.showAlert(title: "Pi account switch already in progress", message: "Wait for the current credential handoff to finish.", style: .warning)
            return
        }
        self.rebuildMenu()
        self.piHandoffTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.piHandoffTask = nil
                self.rebuildMenu()
            }
            do {
                let warning: String?
                if activate {
                    warning = try await self.state.useManagedCodexAccountInPi(id: accountID)
                } else {
                    warning = try await self.state.releaseManagedCodexAccountFromPi(id: accountID)
                }
                self.rebuildMenu()
                let message = warning.map { "\n\n\($0)" } ?? ""
                self.showAlert(
                    title: activate ? "Codex account is active in Pi" : "Pi Codex handoff released",
                    message: "Exit and resume running Pi sessions so they reload credentials. Usage will refresh now.\(message)")
                await self.refreshAndUpdateMenu()
            } catch {
                self.rebuildMenu()
                self.showAlert(
                    title: activate ? "Could not use account in Pi" : "Could not release Pi handoff",
                    message: error.localizedDescription,
                    style: .warning)
            }
        }
    }

    @objc private func reauthenticateManagedCodexAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let profile = self.state.managedCodexAccounts.first(where: { $0.id == id })
        else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Sign in to \(profile.label) again?"
        alert.informativeText = "This will update the credentials in this account's isolated CODEX_HOME. Other managed accounts will not be changed."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Sign in again")
        NSRunningApplication.current.activate()
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        self.startManagedCodexLogin(accountID: id, isNewAccount: false)
    }

    @objc private func removeManagedCodexAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let profile = self.state.managedCodexAccounts.first(where: { $0.id == id })
        else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Remove \(profile.label)?"
        alert.informativeText = "This permanently deletes this managed Codex account's isolated CODEX_HOME and its credentials. This cannot be undone."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove account")
        NSRunningApplication.current.activate()
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        do {
            try self.state.removeManagedCodexAccount(id: id)
            self.rebuildMenu()
            Task { [weak self] in await self?.refreshAndUpdateMenu() }
        } catch {
            self.showAlert(title: "Could not remove Codex account", message: error.localizedDescription, style: .warning)
        }
    }

    private func startManagedCodexLogin(accountID: UUID, isNewAccount: Bool) {
        guard self.managedLoginTask == nil else {
            self.showAlert(title: "Codex sign-in already in progress", message: "Wait for the current sign-in to finish.", style: .warning)
            return
        }
        self.rebuildMenu()
        self.managedLoginTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.state.authenticateManagedCodexAccount(id: accountID)
                if self.state.managedCodexAccounts.contains(where: { $0.id == accountID }) {
                    self.showAlert(
                        title: isNewAccount ? "Codex account added" : "Codex account updated",
                        message: "Usage will appear after the account refresh completes.")
                }
                await self.refreshAndUpdateMenu()
            } catch {
                let cancelled: Bool = if let managedError = error as? ManagedCodexAccountError,
                                         case let .loginFailed(result) = managedError,
                                         result.outcome == .cancelled
                {
                    true
                } else {
                    false
                }
                if !cancelled {
                    self.showAlert(title: "Codex sign-in failed", message: error.localizedDescription, style: .warning)
                }
                self.rebuildMenu()
            }
            self.managedLoginTask = nil
            self.rebuildMenu()
        }
    }

    @objc private func selectPiDevice(_ sender: NSMenuItem) {
        if let device = sender.representedObject as? PiDevice {
            self.piSelectedDevice = device
        } else {
            self.piSelectedDevice = nil
        }
        self.rebuildMenu()
    }

    @objc private func toggleClaudeEnabled() {
        self.applyConfigMutation { $0.claudeEnabled.toggle() }
    }

    @objc private func setClaudeUsageSource(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let source = ClaudeUsageSource(rawValue: rawValue) else { return }
        if source == .claudeCode, self.state.currentConfig.claudeUsageSource != .claudeCode,
           self.state.currentConfig.claudeAutoRefreshEnabled {
            let alert = NSAlert()
            alert.messageText = "Use Claude Code for automatic usage checks?"
            alert.informativeText = "LLM Usage will run Claude Code’s local /usage command for the matching login/profile. Claude Code manages its credentials and may show macOS Keychain prompts. Reported identity is email/organisation, not independently verified account UUIDs, and readings may be cached. No chat prompt is sent and no login or workspace-trust prompts are answered automatically."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Use Claude Code")
            NSRunningApplication.current.activate()
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        self.applyConfigMutation { $0.claudeUsageSource = source }
    }

    @objc private func toggleClaudeAutoRefresh() {
        if !self.state.currentConfig.claudeAutoRefreshEnabled {
            let alert = NSAlert()
            if self.state.currentConfig.claudeUsageSource == .claudeCode {
                alert.messageText = "Allow automatic Claude Code usage refresh?"
                alert.informativeText = "LLM Usage will run the owner CLI’s local /usage command for tracked profiles. This may trigger macOS Keychain access. It will not send a chat prompt, accept workspace-trust prompts, or sign you in. Claude Code may return cached readings; the source is the selected Claude Code login/profile."
            } else {
                alert.messageText = "Allow Claude Code to refresh expired logins in the background?"
                alert.informativeText = "For each expired tracked profile, LLM Usage will briefly run Claude Code’s local /status command in an isolated directory. Claude Code owns all token refreshes; LLM Usage never copies or rotates refresh tokens. This may show macOS Keychain prompts. It will not send a chat prompt, accept workspace-trust prompts, or sign you in automatically. If setup is required, use the profile’s Copy refresh setup command and complete it once in your terminal."
            }
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Allow background refresh")
            NSRunningApplication.current.activate()
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        self.applyConfigMutation { $0.claudeAutoRefreshEnabled.toggle() }
    }

    @objc private func addClaudeAccount() {
        guard let label = self.promptForValue(title: "Add Claude account", message: "Create an isolated app-owned Claude profile, then sign in.", defaultValue: "Claude account \(self.state.claudeAccounts.count + 1)", placeholder: "Personal, work, …") else { return }
        do {
            let profile = try self.state.createClaudeAccount(label: label)
            self.startClaudeLogin(accountID: profile.id)
        } catch { self.showAlert(title: "Could not add Claude account", message: error.localizedDescription, style: .warning) }
    }

    @objc private func trackDefaultClaudeAccount() {
        guard let label = self.promptForValue(title: "Track default Claude Code login", message: "Track the existing default Claude Code login without replacing it. Credentials are not copied.", defaultValue: "Claude account", placeholder: "Personal, work, …") else { return }
        do {
            let profile = try self.state.addClaudeAccount(label: label, configDirectory: nil)
            self.rebuildMenu()
            Task { await self.state.refreshClaudeAccount(id: profile.id, allowKeychainPrompt: true); self.rebuildMenu() }
        }
        catch { self.showAlert(title: "Could not track Claude account", message: error.localizedDescription, style: .warning) }
    }

    @objc private func trackExistingClaudeAccount() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose an existing Claude profile directory"
        guard panel.runModal() == .OK, let url = panel.url,
              let label = self.promptForValue(title: "Track existing Claude profile", message: "Credentials remain in this existing profile.", defaultValue: url.lastPathComponent, placeholder: "Work") else { return }
        do {
            let profile = try self.state.addClaudeAccount(label: label, configDirectory: url.path)
            self.rebuildMenu()
            Task { await self.state.refreshClaudeAccount(id: profile.id, allowKeychainPrompt: true); self.rebuildMenu() }
        }
        catch { self.showAlert(title: "Could not track Claude profile", message: error.localizedDescription, style: .warning) }
    }

    @objc private func authenticateClaudeAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let profile = self.state.claudeAccounts.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Sign in to \(profile.label)?"
        alert.informativeText = profile.configDirectory == nil
            ? "This will replace the existing default Claude Code login. The default profile is shared outside this app."
            : "This sign-in is scoped to the selected Claude profile."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Sign in")
        NSRunningApplication.current.activate(); NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        self.startClaudeLogin(accountID: id)
    }

    private func startClaudeLogin(accountID: UUID) {
        guard self.claudeLoginTask == nil else { return }
        self.claudeLoginTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.state.authenticateClaudeAccount(id: accountID) }
            catch is CancellationError { /* Explicit cancellation is not a sign-in failure. */ }
            catch { self.showAlert(title: "Claude sign-in failed", message: "The profile remains tracked so you can retry. \(error.localizedDescription)", style: .warning) }
            self.claudeLoginTask = nil
            self.rebuildMenu()
        }
        self.rebuildMenu()
    }

    @objc private func cancelClaudeLogin() { self.claudeLoginTask?.cancel() }

    @objc private func copyClaudeLaunchCommand(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let profile = self.state.claudeAccounts.first(where: { $0.id == id }) else { return }
        let command: String
        if profile.configDirectory != nil {
            let path = profile.directoryURL.path.replacingOccurrences(of: "'", with: "'\\''")
            command = "CLAUDE_CONFIG_DIR='\(path)' claude"
        } else {
            command = "env -u CLAUDE_CONFIG_DIR claude"
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
    }

    @objc private func copyClaudeRefreshSetupCommand(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let profile = self.state.claudeQuotaSetupProfile(id: id) else { return }
        do {
            let directory = try ClaudeAuthRefreshCLI.prepareWorkspace(profile: profile)
            guard let executable = ClaudeCLI.resolveExecutable(environment: ProcessInfo.processInfo.environment) else {
                throw ClaudeBackendError.cliMissing
            }
            func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            let profileEnvironment = profile.configDirectory == nil ? "" : " CLAUDE_CONFIG_DIR=" + quote(profile.directoryURL.path)
            // A clean environment prevents the terminal's provider/token overrides
            // from silently setting up the wrong login. Include no secret values.
            let runtimePath = (ProcessInfo.processInfo.environment["PATH"] ?? "")
                .components(separatedBy: ":").filter { $0.hasPrefix("/") && !$0.contains(where: { $0.isNewline || $0 == "\0" }) }
                .joined(separator: ":") + ":/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
            let codeSource = self.state.currentConfig.claudeUsageSource == .claudeCode
            let traffic = codeSource
                ? " DISABLE_AUTOUPDATER=1 DISABLE_TELEMETRY=1 DISABLE_ERROR_REPORTING=1 CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL=1"
                : " CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"
            let command = "cd " + quote(directory.path)
                + " && env -i HOME=" + quote(FileManager.default.homeDirectoryForCurrentUser.path)
                + " PATH=" + quote(runtimePath) + " TERM=xterm-256color" + traffic
                + profileEnvironment + " " + quote(executable.path)
                + " --tools '' --allowed-tools '' --strict-mcp-config --settings '{\"disableAllHooks\":true,\"remoteControlAtStartup\":false}' --no-chrome"
                + (codeSource ? " --safe-mode /usage" : " /status")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        } catch {
            self.showAlert(title: "Could not prepare Claude refresh setup", message: error.localizedDescription, style: .warning)
        }
    }

    @objc private func refreshClaudeAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        Task { [weak self] in
            guard let self else { return }
            // This flag also marks an explicit user refresh. In Claude Code mode
            // it forces the owner probe; it never enables an app Keychain reader.
            await self.state.refreshClaudeAccount(id: id, allowKeychainPrompt: true)
            self.rebuildMenu()
        }
    }

    @objc private func removeClaudeAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let profile = self.state.claudeAccounts.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Remove \(profile.label) from tracking?"
        alert.informativeText = "Only tracking metadata will be removed. The Claude profile directory, logs, and credentials are retained."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Remove")
        NSRunningApplication.current.activate(); NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do { try self.state.removeClaudeAccount(id: id); self.rebuildMenu() }
        catch { self.showAlert(title: "Could not remove Claude account", message: error.localizedDescription, style: .warning) }
    }

    @objc private func forgetStalePiHandoff() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Clear stale Pi handoff?"
        alert.informativeText = "Only the recorded account association will be cleared; Pi credentials will not be touched. The old account may need to sign in again."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Clear association")
        NSRunningApplication.current.activate(); NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        Task { [weak self] in
            guard let self else { return }
            do { try await self.state.forgetStalePiHandoff(); self.rebuildMenu() }
            catch { self.showAlert(title: "Could not clear stale Pi handoff", message: error.localizedDescription, style: .warning) }
        }
    }

    @objc private func toggleCodexEnabled() {
        self.applyConfigMutation { $0.codexEnabled.toggle() }
    }

    @objc private func toggleAutoRedeemExpiringCodexResets() {
        let enabled = self.state.currentConfig.autoRedeemExpiringCodexResets
        guard !enabled else {
            self.applyConfigMutation { $0.autoRedeemExpiringCodexResets = false }
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Auto-use expiring Codex resets?"
        alert.informativeText = "When a known saved reset reaches its final hour, LLM Usage Bar will redeem that specific credit automatically. It will notify you at 24 hours, 6 hours, and after redemption. This spends a reset credit and cannot be undone."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Enable auto-use")
        NSRunningApplication.current.activate()
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        Task { [weak self] in
            guard let self else { return }
            let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true
            guard granted else {
                self.showAlert(title: "Notifications are required", message: "Auto-use remains off because LLM Usage Bar needs to notify you before and after an expiring reset is redeemed.", style: .warning)
                return
            }
            self.applyConfigMutation { $0.autoRedeemExpiringCodexResets = true }
        }
    }

    @objc private func toggleOpenCodeEnabled() {
        self.applyConfigMutation { $0.openCodeEnabled.toggle() }
    }

    @objc private func togglePiEnabled() {
        self.applyConfigMutation { $0.piEnabled.toggle() }
    }

    @objc private func togglePiDeduplicateForkHistory() {
        self.applyConfigMutation { $0.piDeduplicateForkHistory.toggle() }
    }

    @objc private func toggleLaunchAtLogin() {
        let target = !LaunchAtLoginManager.isEnabled()
        do {
            try LaunchAtLoginManager.setEnabled(target)
            self.rebuildMenu()
            if target {
                self.showAlert(title: "Start at login enabled", message: "LLM Usage Bar will launch automatically when you sign in.")
            } else {
                self.showAlert(title: "Start at login disabled", message: "LLM Usage Bar will no longer launch automatically.")
            }
        } catch {
            self.showAlert(title: "Could not update login item", message: error.localizedDescription, style: .warning)
        }
    }

    @objc private func setRefreshInterval(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? Int else { return }
        self.applyConfigMutation({ $0.refreshIntervalSeconds = max(30, seconds) }, refresh: false)
    }

    @objc private func setPiSessionsDirectory() {
        let current = self.state.currentConfig.piSessionsDirectory ?? ""
        guard let value = self.promptForValue(
            title: "Pi Sessions Directory",
            message: "Set a custom pi sessions directory, or leave empty to use ~/.pi/agent/sessions.",
            defaultValue: current,
            placeholder: "~/.pi/agent/sessions"
        ) else { return }

        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        self.applyConfigMutation {
            $0.piSessionsDirectory = normalized.isEmpty ? nil : normalized
        }
    }

    @objc private func clearPiSessionsDirectory() {
        self.applyConfigMutation {
            $0.piSessionsDirectory = nil
        }
    }

    @objc private func importOpenCodeCookieFromBrowser() {
        do {
            let session = try OpenCodeCookieAutoImporter.importSession()
            self.applyConfigMutation {
                $0.openCodeCookieHeader = session.cookieHeader
            }
            self.showAlert(
                title: "OpenCode cookie imported",
                message: "Imported from \(session.sourceLabel)."
            )
        } catch {
            self.showAlert(
                title: "Could not import OpenCode cookie",
                message: error.localizedDescription,
                style: .warning
            )
        }
    }

    @objc private func setOpenCodeCookie() {
        let current = self.state.currentConfig.openCodeCookieHeader ?? ""
        guard let value = self.promptForValue(
            title: "OpenCode Cookie",
            message: "Paste your Cookie header value (example: auth=...)",
            defaultValue: current,
            placeholder: "auth=..."
        ) else { return }

        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        self.applyConfigMutation {
            $0.openCodeCookieHeader = normalized.isEmpty ? nil : normalized
        }
    }

    @objc private func clearOpenCodeCookie() {
        self.applyConfigMutation {
            $0.openCodeCookieHeader = nil
        }
    }

    @objc private func setOpenCodeWorkspace() {
        let current = self.state.currentConfig.openCodeWorkspaceID ?? ""
        guard let value = self.promptForValue(
            title: "OpenCode Workspace ID",
            message: "Set wrk_... to pin a workspace, or leave empty for auto-detect.",
            defaultValue: current,
            placeholder: "wrk_..."
        ) else { return }

        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        self.applyConfigMutation {
            $0.openCodeWorkspaceID = normalized.isEmpty ? nil : normalized
        }
    }

    @objc private func clearOpenCodeWorkspace() {
        self.applyConfigMutation {
            $0.openCodeWorkspaceID = nil
        }
    }

    @objc private func revealConfigFile() {
        ConfigStore.writeDefaultIfMissing()
        NSWorkspace.shared.activateFileViewerSelecting([ConfigStore.fileURL])
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
