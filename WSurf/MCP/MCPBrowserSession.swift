// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND MIT
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: MIT. See NOTICE.

import Foundation
import MCP
import Observation
import WebKit

@MainActor
@Observable
final class MCPBrowserSession: Identifiable {
    struct Grant {
        /// Where the grant came from. A standing grant is the user's setting for a paired client, so it holds only while
        /// that setting, the developer site and the Developer profile still do. A default grant came from the Website access
        /// default instead of a sheet, so it holds only while the default still gives it, and Control is all it ever carries.
        enum Source {
            case sheet, standing, appDefault, agentWindow
        }

        let origin: String
        let access: MCPAccessConsent.Access
        var source = Source.sheet
    }

    /// A consequential action the Developer tier let through without asking on a developer site.
    struct DeveloperApprovalRecord {
        let date: Date
        /// What kind of action, host and amount it was: the app's own classification, the page's address, and the figure the
        /// label states. They are fields of their own so that a padded label cannot push them out of the record.
        let category: SensitiveAction.Category
        let host: String?
        /// The control's own label, free text from the page: cleaned for a record, and cut to its start and end when long.
        let label: String
        /// How long the label was before it was cut.
        let labelLength: Int
        let amount: String?

        var isLabelCut: Bool {
            labelLength > label.count
        }
    }

    struct ComparisonPair {
        let webKit: UUID
        let chromium: UUID
    }

    struct PageObservation {
        let id: String
        let snapshot: String
        let documentURL: String
    }

    /// What a tool needs from the connection's grant and the site's Assistant Access setting.
    nonisolated enum Scope {
        case read, control
        /// Control plus DOM inspection, diagnostics, and viewport/device emulation.
        case development
        /// Development plus what only the Developer tier may do: a paired client, a developer site, the Developer profile.
        case developer
    }

    let id: UUID
    var clientName = String(localized: "External Connection")
    /// The user-paired client behind this connection, set by the server once its hello is verified. An unpaired
    /// connection is nil and keeps asking for consent.
    var pairedClient: PairedClient?
    private(set) var isConnected = true
    private(set) var lastTool = ""
    private(set) var completedCalls = 0
    var grants: [UUID: Grant] = [:] {
        didSet { markControlledTabs(previous: oldValue) }
    }
    @ObservationIgnored let browser: BrowserModel
    @ObservationIgnored weak var chromiumStandby: MCPChromiumStandby?
    /// The keychain-backed source of standing grants, developer sites and the Developer profile.
    @ObservationIgnored let trust: MCPTrustStore
    @ObservationIgnored let available: () -> Bool
    @ObservationIgnored let consent: (String, [MCPAccessConsent.Page], Bool) async throws -> MCPAccessConsent.Access?
    @ObservationIgnored let openConsent: (String, URL) async -> Bool
    /// Asks before a page that shows a password or payment field is used under a default grant.
    @ObservationIgnored let sensitiveConsent: (String, URL) async -> Bool
    /// Asks before filling a saved WSurf Vault login or handing control to the user for manual sign-in.
    @ObservationIgnored let loginConsent: (String, URL, [MCPAccessConsent.LoginAccount], Bool, String?) async -> MCPAccessConsent.LoginChoice
    /// Injectable Vault lookup/fill bridge for `vaultHint` and `requestUserLogin`.
    @ObservationIgnored var vaultProvider: MCPVaultProvider
    /// Whether the page shows a password or payment field. A page that does not answer counts as yes.
    @ObservationIgnored var sensitivePageProbe: @MainActor (BrowserPage) async -> Bool = { await PageSensitiveProbe.hasSensitiveField(in: $0) }
    @ObservationIgnored private let actionPolicy = AgentActionPolicy(storage: MCPActionGrantStorage())
    /// The window this connection is bound to; consent sheets attach to it and off-screen shared tabs are kept in it.
    @ObservationIgnored let consentWindow: ExtensionWindowAdapter?
    @ObservationIgnored var observations: [UUID: PageObservation] = [:]
    @ObservationIgnored var feedback = MCPActionFeedbackState()
    /// Per tab, the digest after this connection's last action, with what it was taken under. The next action reuses it as its
    /// `before` while the page reports no change (`PageDriver.digestBefore`).
    @ObservationIgnored var digestCache: [UUID: DigestCacheEntry] = [:]
    /// Cleanup index only: the tab owns the lease, this lets disconnect find the tabs this connection holds.
    @ObservationIgnored var developmentTabs: [UUID: (tab: BrowserTab, owner: DevelopmentOwner)] = [:]
    @ObservationIgnored var destinations: Set<String> = []
    /// The WebKit and Chromium tabs `openComparison` opened, so that the next comparison reuses or replaces them.
    @ObservationIgnored var comparison: ComparisonPair?
    @ObservationIgnored var hasReadContent = false
    /// Only a usable share or an explicit refusal consumes this connection's access prompt.
    @ObservationIgnored var accessPromptConsumed = false
    /// The tabs this connection opened itself with `newTab`. It closes those without asking.
    @ObservationIgnored var openedTabs: Set<UUID> = []
    @ObservationIgnored let approvals = MCPNewTabApprovals()
    /// Tabs the person took over from this connection. A standing grant does not share them again.
    @ObservationIgnored var takenBack: Set<UUID> = []
    /// The tab the Playwright MCP aliases act on, once `browser_tabs` chose or opened one (see `callPlaywright`).
    @ObservationIgnored var playwrightTab: UUID?
    /// The person chose "Don't ask again" when asked to close a tab on this connection.
    @ObservationIgnored var closingWasConfirmed = false
    /// The latest consequential actions let through without asking (see `Grant.Source`), newest last, bounded.
    @ObservationIgnored var developerApprovals: [DeveloperApprovalRecord] = []
    /// The lanes (`MCPCallLanes.lanes`) the calls of this connection hold now: one call per tab, and one sheet or focus call, at a
    /// time; `listTabs` holds none. `BrowserMCPServer` queues calls on the same lanes before they get here, so this only refuses a
    /// caller that bypasses it (an Agent Micro Window preview, a test).
    @ObservationIgnored private var busy: Set<MCPCallLanes.Lane> = []
    /// Every call this connection ran, for Agent Activity. Never holds arguments or results.
    @ObservationIgnored let activity = ExternalActivityLog()
    /// The test secrets this connection typed. Every result it gets passes through here (see `finished`); memory only, and
    /// wiped when the connection ends.
    @ObservationIgnored private let connectionSecrets = MCPSecretScrubber()
    var secrets: MCPSecretScrubber {
        agentWindowScope?.secrets ?? connectionSecrets
    }
    /// The fields of each tab's current document that this connection typed a secret into, so a screenshot covers them too.
    @ObservationIgnored var secretFields: [UUID: SecretFields] = [:]
    /// When non-nil, this session is bound exclusively to an Agent Micro Window via a host-bridge `windowToken`.
    @ObservationIgnored var agentWindowScope: MCPAgentWindowScope?
    @ObservationIgnored var lastAgentWindowGeneration: Int?
    /// Documents where the user explicitly approved sensitive script inspection (`tabID -> runtimeDocumentID`). Never set automatically.
    @ObservationIgnored var inspectionApprovedDocuments: [UUID: String] = [:]

    var lastActionTitle: String? {
        lastTool.isEmpty ? nil : Self.actionTitle(forTool: lastTool)
    }

    /// The assistant's own name for a tool it shares with MCP, else the catalog entry's title.
    static func actionTitle(forTool name: String) -> String? {
        if let descriptor = AgentToolCatalog.all.first(where: { $0.id == name }) {
            return String(localized: descriptor.title)
        }
        return MCPToolCatalog.entries.first { $0.name == name }?.title.map { String(localized: $0) }
    }

    init(
        browser: BrowserModel,
        id: UUID = UUID(),
        trust: MCPTrustStore = .shared,
        available: @escaping () -> Bool,
        consent: @escaping (String, [MCPAccessConsent.Page], Bool) async throws -> MCPAccessConsent.Access? = { client, pages, development in
            try await MCPAccessConsent.share(client: client, pages: pages, development: development, in: nil)
        },
        openConsent: @escaping (String, URL) async -> Bool = { client, url in
            await MCPAccessConsent.open(client: client, url: url, in: nil)
        },
        sensitiveConsent: @escaping (String, URL) async -> Bool = { client, url in
            await MCPAccessConsent.useSensitivePage(client: client, url: url, in: nil)
        },
        loginConsent: @escaping (String, URL, [MCPAccessConsent.LoginAccount], Bool, String?) async -> MCPAccessConsent.LoginChoice = { client, url, accounts, manual, reason in
            await MCPAccessConsent.requestLogin(
                client: client, url: url, accounts: accounts, allowsManualTakeOver: manual, reason: reason, in: nil)
        },
        vaultProvider: MCPVaultProvider? = nil
    ) {
        self.browser = browser
        self.id = id
        self.trust = trust
        self.available = available
        self.consent = consent
        self.openConsent = openConsent
        self.sensitiveConsent = sensitiveConsent
        self.loginConsent = loginConsent
        self.vaultProvider = vaultProvider ?? .live(browser: browser)
        consentWindow = browser.context.extensions.adapter(for: browser)
    }
    func isBound(to browser: BrowserModel) -> Bool {
        self.browser === browser
    }

    func revoke() {
        isConnected = false
        approvals.reset()
        pairedClient = nil
        for tab in browser.tabs {
            tab.dialogs.handBack(connection: id)
            tab.removeDocumentCommitObserver(id: id)
            tab.removeDocumentCommitObserver(id: approvals.observerID)
        }
        for (tab, owner) in Array(developmentTabs.values) {
            tab.releaseDevelopment(owner, reason: .disconnect)
        }
        developmentTabs = [:]
        grants = [:]
        observations = [:]
        destinations = []
        comparison = nil
        actionPolicy.revokeAll()
        connectionSecrets.wipe()
        secretFields = [:]
        inspectionApprovedDocuments = [:]
        digestCache = [:]
    }

    func call(name: String, arguments: [String: Value]) async throws -> CallTool.Result {
        if let alias = MCPToolCatalog.playwrightEntries.first(where: { $0.name == name }) {
            return try await callPlaywright(alias, arguments: arguments)
        }
        guard let entry = MCPToolCatalog.entries.first(where: { $0.name == name }) else {
            throw MCPError.invalidParams("Unknown tool.")
        }
        try entry.validate(arguments)
        guard isConnected, available(), !Task.isCancelled else {
            return failure("Connection is unavailable. Reconnect after leaving private browsing or after the assistant finishes.", code: .connectionUnavailable)
        }
        if let scope = agentWindowScope {
            guard scope.isActive() else {
                revoke()
                return failure("Agent Micro Window session is closed or revoked.", code: .connectionUnavailable)
            }
            guard scope.isAgentOwned() else {
                return failure("humanControl: This Agent Micro Window is under human control. Wait for Hand Back.", code: .humanControl)
            }
            syncAgentWindowGrants()
        }
        if let joined = try joinPendingOpen(name, arguments: arguments) {
            return joined
        }
        let lanes = Set(MCPCallLanes.lanes(tool: name, arguments: arguments, playwrightTab: nil))
        guard busy.isDisjoint(with: lanes) else {
            return failure(lanes.contains(.global) && busy.contains(.global)
                ? "Another operation that can show a sheet is running. Wait for its result."
                : "Another operation is running on this tab. Wait for its result.", code: .busy)
        }
        let needsSheet = name != "newTab" && MCPCallLanes.globalTools.contains(name)
        let sheets = MCPNewTabApprovals.sheets
        if needsSheet {
            guard !sheets.isBusy(.global), await sheets.acquire([.global], session: id) == .admitted else {
                return failure("Another operation that can show a sheet is running. Wait for its result.", code: .busy)
            }
        }
        busy.formUnion(lanes)
        lastTool = name
        let workToken = agentWindowScope?.onBeginWorking()
        defer {
            if let workToken {
                agentWindowScope?.onEndWorking(workToken)
            }
            if needsSheet {
                sheets.release([.global])
            }
            busy.subtract(lanes)
        }
        let started = ContinuousClock.now
        let subject = logSubject(for: name, arguments: arguments)
        let result = await withAgentWindowCapturePolicy {
            await AgentActionConsent.$scopedPolicy.withValue(actionPolicy) {
                await AgentActionConsent.$externalClientName.withValue(clientName) {
                    await AgentActionConsent.$scopedWindow.withValue(consentWindow) {
                        await execute(entry, arguments: arguments)
                    }
                }
            }
        }
        return completeCall(name, subject: subject, result: result, since: started)
    }

    func completeCall(_ name: String, subject: LogSubject, result: CallTool.Result, since started: ContinuousClock.Instant) -> CallTool.Result {
        completedCalls += 1
        let scrubbed = finished(result)
        logCall(name, subject: subject, result: scrubbed, since: started)
        return scrubbed
    }

    private func withAgentWindowCapturePolicy(_ body: () async -> CallTool.Result) async -> CallTool.Result {
        guard let scope = agentWindowScope else { return await body() }
        return await PageDriver.$allowsAgentWindowCapture.withValue({ scope.isActive() && scope.secrets.isEmpty }, operation: body)
    }

    private func executeTabFree(_ name: String, arguments: [String: Value]) async -> CallTool.Result? {
        switch name {
        case "requestAccess":
            await requestAccess(
                development: arguments["development"]?.boolValue ?? false,
                developer: arguments["developer"]?.boolValue ?? false)
        case "listTabs":
            tabList()
        case "newTab":
            await waitingAndReading(
                await openNewTab(
                    arguments["url"]?.stringValue ?? "",
                    engine: arguments["engine"]?.stringValue.flatMap(BrowserEngine.init(rawValue:))),
                arguments: arguments)
        case "openComparison":
            await openComparison(arguments["url"]?.stringValue ?? "")
        case "compareTabs":
            await compareTabs(arguments)
        default:
            nil
        }
    }

    private func executeTabManagement(_ name: String, arguments: [String: Value], tab: BrowserTab) async -> CallTool.Result? {
        switch name {
        case "switchTab":
            return switchTab(tab)
        case "closeTab":
            return await closeTab(tab)
        default:
            return nil
        }
    }

    func execute(_ entry: MCPToolCatalog.Entry, arguments: [String: Value]) async -> CallTool.Result {
        releaseUnauthorizedDevelopment()
        let name = entry.name
        if let direct = await executeTabFree(name, arguments: arguments) {
            return direct
        }
        guard let id = arguments["tabID"]?.stringValue.flatMap(UUID.init(uuidString:)) else {
            return failure("This tab is not shared with this connection.", code: .invalidInput)
        }
        var arguments = arguments
        if name == "waitForPage", let outcome = await waitForApproval(id, arguments: &arguments) {
            return outcome
        }
        guard let tab = sharedTab(id), let grant = grants[id] else {
            refreshPendingTabs()
            return unavailableTab(id)
        }
        guard let capability = entry.scope else { return failure("This tool does not act on a tab.", code: .invalidInput) }
        guard mayProceed(tab, capability: capability) else {
            return failure(
                capability == .developer ? Self.developerRefusal : "This action is blocked by the connection’s access or the website’s Assistant Access setting.",
                code: .accessDenied)
        }
        if let managed = await executeTabManagement(name, arguments: arguments, tab: tab) {
            return managed
        }
        keepInWindow(tab)
        if capability == .control, !isReachable(tab) {
            return failure(Self.unreachableRefusal, code: .unsupported)
        }
        if name == "handleDialog" { return await handleDialog(arguments, tab: tab) }
        if let open = dialogRefusal(for: tab) {
            return open
        }
        if name == "setTabEngine" {
            guard let engine = arguments["engine"]?.stringValue.flatMap(BrowserEngine.init(rawValue:)) else {
                return failure("engine must be webkit or chromium.", code: .invalidInput)
            }
            let inPlace = arguments["inPlace"]?.boolValue ?? false
            return await setTabEngine(engine, tab: tab, inPlace: inPlace)
        }
        if name == "requestUserLogin" {
            return await requestUserLogin(arguments, tab: tab)
        }
        if name == "runSteps" {
            return await runSteps(arguments, tab: tab)
        }
        // Dialogs the page opens while this call runs come to this connection, and a dialog ends the wait for the call.
        let dialogClaim = controlDialogs(of: tab, capability: capability)
        defer {
            if Self.navigationTools.contains(name) {
                dialogClaim?.endAfterNavigation()
            } else {
                dialogClaim?.end()
            }
        }
        if name == "navigate" {
            let url = arguments["url"]?.stringValue ?? ""
            let inPlace = arguments["inPlace"]?.boolValue ?? false
            // waitAndRead waits for a document other than this one.
            let previous = tab.isMaterialised ? tab.page.mainDocumentID : nil
            let started = await interrupting(tab) { await self.navigate(url, tab: tab, grant: grant, inPlace: inPlace) } ?? interruptedResult(tab)
            return await waitingAndReading(started, arguments: arguments, previousDocument: previous)
        }
        if name == "goBack", let refusal = goBackRefusal(tab, grant: grant) { return refusal }
        if name == "goBack" { rotateDiagnosticsKey(on: tab) }
        if Self.developmentCalls.contains(name) {
            return await interrupting(tab) { await self.developmentCall(name: name, arguments: arguments, tab: tab) } ?? interruptedResult(tab)
        }
        if Self.scriptingCalls.contains(name) {
            return await interrupting(tab) { await self.scriptingCall(name: name, arguments: arguments, tab: tab) } ?? interruptedResult(tab)
        }
        return await AgentActionConsent.$developerApproval.withValue(developerApproval(for: tab)) {
            await usePage(entry, arguments: arguments, tab: tab, capability: capability)
        }
    }

    /// Whether this connection's grant and the site's policy allow `capability` now. Persistent: never depends on the calling task.
    func permits(_ tab: BrowserTab, capability: Scope) -> Bool {
        guard sharedTab(tab.id) === tab, let grant = grants[tab.id], let url = webURL(of: tab),
            let access = effectiveAccess(of: grant, at: url)
        else { return false }
        // The default never limits a connection: it only answers for the in-app assistant. Only the website's own choice does.
        let writable = tab.assistantAccess.explicitPolicy != .readOnly
        switch capability {
        case .read:
            return true
        case .control:
            return access.rank >= MCPAccessConsent.Access.control.rank && writable
        case .development:
            return access.rank >= MCPAccessConsent.Access.development.rank && writable
        case .developer:
            return access == .developer && writable
        }
    }

    /// `permits` for the request this task is running: also false once the request itself was cancelled, so a cancelled
    /// request neither continues nor returns contents. Use at request entry and after each await of that request, never to
    /// decide the fate of a lease.
    func mayProceed(_ tab: BrowserTab, capability: Scope) -> Bool {
        !Task.isCancelled && permits(tab, capability: capability)
    }

    func webURL(of tab: BrowserTab) -> URL? {
        guard !tab.isShowingSystemPage else { return nil }
        // A freshly created or engine-switched tab (especially Chromium before its first commit) can hold its destination
        // in `urlString` while `page.url` is still nil. Once `page.url` is populated, it is authoritative.
        let url = (tab.isMaterialised ? tab.page.url : nil) ?? URL(string: tab.urlString)
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    /// Whether the person sees `tab`: it is the active tab or a pane of the active split.
    func onScreen(_ tab: BrowserTab) -> Bool {
        browser.activeTabID == tab.id || browser.splitPanes?.contains(where: { $0 === tab }) == true
    }

    /// Whether a call may drive `tab` without changing what the person sees: it is on screen, or its page is kept in a window
    /// out of sight (`keepInWindow`). A page in no window would not load in Chromium and would be throttled in WebKit.
    func isReachable(_ tab: BrowserTab) -> Bool {
        onScreen(tab) || tab.liveView?.window != nil
    }

    nonisolated static let unreachableRefusal =
        "This shared tab is in the background and WSurf could not keep it in its window. Use switchTab to show it."

    func encoded(_ value: Value) -> String {
        (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// The image share of a reply. Its base64 form is 200,000 bytes, which leaves about 60 KB of the transport line for
    /// the text block, the structured copy of it and the JSON-RPC envelope.
    nonisolated static let screenshotBytes = 150_000

    /// Size of the reply line as `MCP.Server` writes it: sorted keys, unescaped slashes, plus 256 bytes for the JSON-RPC
    /// envelope. The relay issues every backend request with the SDK's `ID.random` (a 36-byte UUID string), which the
    /// envelope (`jsonrpc`, `id`, `result`) fits in with room to spare. A client that connects to the socket directly and
    /// picks a very long request id can push its own reply over the line limit; only that client loses the reply.
    nonisolated static func replyBytes(_ result: CallTool.Result) -> Int {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let body = try? encoder.encode(result) else { return .max }
        return body.count + 256
    }

    func success(_ text: String) -> CallTool.Result {
        CallTool.Result(content: [.text(text: text, annotations: nil, _meta: nil)], isError: false)
    }

    func failure(_ text: String, code: MCPFailureCode = .actionFailed) -> CallTool.Result {
        code.result(text)
    }
}
