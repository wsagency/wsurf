// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: MIT

import Foundation
import MCP

/// New-tab Control only. An existing user tab, a higher tier, a sensitive-page question and a different
/// connection never inherit this answer. Before initial consent the ID is reserved without opening a page.
@MainActor
final class MCPNewTabApprovals {
    /// The new-tab sheet can outlive its RPC. Serialize it with other consent calls even across
    /// connections, while leaving listTabs, page reads and other new-tab reservations available.
    static let sheets = MCPCallLanes()

    struct InitialLoad {
        let url: URL
        let navigationID: UUID
        let generation: Int

        func matches(_ tab: BrowserTab) -> Bool {
            guard let navigation = tab.committedNavigation, navigation === tab.lastRequestedNavigation,
                  tab.pendingTransition == .agent else { return false }
            // An engine handoff reissues the agent navigation on a new page with another ID.
            return navigation.id == navigationID || tab.pageGeneration != generation
        }
    }

    struct Request {
        let id: UUID
        let requested: URL
        let origin: String
        let engine: BrowserEngine?
        let redirectEpoch: UInt64?

        var fields: [String: Value] {
            [
                "tabID": .string(id.uuidString), "origin": .string(origin),
                "status": "awaiting_user_approval", "code": MCPFailureCode.waitingForUser.value,
                "message": "Waiting for user approval in WSurf. Do not open another tab. Wait, then call listTabs or waitForPage with this tabID.",
            ]
        }
    }

    enum End: String {
        case closed, denied
        case originChanged = "origin_changed"
    }

    let observerID = UUID()
    var approved: Set<String> = []
    var pending: [UUID: Request] = [:]
    var prompt: Task<Void, Never>?
    var presenting: String?
    var initial: [UUID: InitialLoad] = [:]
    private(set) var recent: [(id: UUID, state: End)] = []

    func end(_ id: UUID, as state: End) {
        initial[id] = nil
        pending[id] = nil
        recent.removeAll { $0.id == id }
        recent.append((id, state))
        recent.removeFirst(max(0, recent.count - 64))
        if let presenting, !pending.values.contains(where: { $0.origin == presenting }) {
            prompt?.cancel()
        }
    }

    func forgetEnd(_ id: UUID) {
        recent.removeAll { $0.id == id }
    }

    func reset() {
        prompt?.cancel()
        pending.removeAll()
        initial.removeAll()
        approved.removeAll()
        recent.removeAll()
    }
}

@MainActor
extension MCPBrowserSession {
    /// A pending request may be joined before acquiring the global sheet lane. Never start a new sheet
    /// or visit a URL here. The exact same eligibility rules still apply to every additional URL.
    func joinPendingOpen(_ name: String, arguments: [String: Value]) throws -> CallTool.Result? {
        guard name == "newTab", agentWindowScope == nil, !approvals.pending.isEmpty,
              isConnected, available(), !Task.isCancelled,
              let raw = arguments["url"]?.stringValue, let url = webDestination(raw),
              let entry = MCPToolCatalog.entries.first(where: { $0.name == name }) else { return nil }
        try entry.validate(arguments)
        refreshPendingTabs()
        let started = ContinuousClock.now
        let result: CallTool.Result
        if let existing = approvals.pending.values.first(where: { $0.requested.absoluteString == url.absoluteString }) {
            result = reply(existing.fields)
        } else {
            let origin = SitePermissions.origin(for: url)
            guard approvals.pending.values.contains(where: { $0.origin == origin }),
                  standingAccess(at: url) == nil, !followsWebsiteDefault(at: url),
                  permittedDestination(raw) != nil, browser.sitePermissions.assistantRecord(for: origin) != .deny
            else { return nil }
            let engine = arguments["engine"]?.stringValue.flatMap(BrowserEngine.init(rawValue:))
            guard engine != .chromium || !SitePermissions.webKitOnlyOrigins.contains(origin) else { return nil }
            guard approvals.pending.count < MCPCallLanes.queueLimit + 1 else {
                return failure("Wait for the pending tab approvals before opening more tabs.", code: .busy)
            }
            let request = MCPNewTabApprovals.Request(id: UUID(), requested: url, origin: origin, engine: engine, redirectEpoch: nil)
            approvals.pending[request.id] = request
            result = reply(request.fields)
        }
        return completeCall(name, subject: logSubject(for: name, arguments: arguments), result: result, since: started)
    }

    func askToOpen(_ url: URL, origin: String, engine: BrowserEngine?) async -> CallTool.Result {
        guard approvals.pending.count < MCPCallLanes.queueLimit + 1 else {
            return failure("Wait for the pending tab approvals before opening more tabs.", code: .busy)
        }
        let request = MCPNewTabApprovals.Request(id: UUID(), requested: url, origin: origin, engine: engine, redirectEpoch: nil)
        approvals.pending[request.id] = request
        presentNextApproval()
        // Preserve the combined open-and-read reply for immediate answers. Human-paced answers can
        // arrive after the call returns, without tying up the server's global lane.
        let deadline = ContinuousClock.now + .milliseconds(250)
        while let current = approvals.pending[request.id], current.redirectEpoch == nil,
              ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard !Task.isCancelled, isConnected, available() else {
            if isConnected {
                endOpening(request.id, as: .denied)
            }
            return failure("The opening request was cancelled.", code: .cancelled)
        }
        if let pending = approvals.pending[request.id] {
            return reply(pending.fields)
        }
        guard let tab = browser.tabsByID[request.id], grants[request.id] != nil else {
            return unavailableTab(request.id)
        }
        return openedTabResult(tab, url: url, engine: tab.engine)
    }

    private func presentNextApproval() {
        guard approvals.prompt == nil, let first = approvals.pending.values.first, isConnected else { return }
        let origin = first.origin
        approvals.presenting = origin
        approvals.prompt = Task { [weak self, openConsent, clientName, id] in
            let sheets = MCPNewTabApprovals.sheets
            let admitted = await sheets.acquire([.global], session: id) == .admitted
            defer { if admitted { sheets.release([.global]) } }
            self?.refreshPendingTabs()
            let site = first.redirectEpoch == nil ? first.requested : URL(string: origin)
            let approved = if admitted, !Task.isCancelled, self?.available() == true, let site {
                await MCPAccessConsent.$newTabOrigin.withValue(origin) {
                    await openConsent(clientName, site)
                }
            } else {
                false
            }
            guard let self else { return }
            approvals.prompt = nil
            approvals.presenting = nil
            if !Task.isCancelled {
                resolveApproval(origin, approved: approved)
            }
            presentNextApproval()
        }
    }

    private func resolveApproval(_ origin: String, approved: Bool) {
        refreshPendingTabs()
        let allowed = approved && isConnected && available() && browser.sitePermissions.assistantRecord(for: origin) != .deny
        for request in approvals.pending.values where request.origin == origin {
            let tabID = request.id
            guard allowed else {
                endOpening(tabID, as: .denied)
                continue
            }
            approvals.pending[tabID] = nil
            if request.redirectEpoch != nil {
                grants[tabID] = Grant(origin: origin, access: .control)
            } else {
                guard permittedDestination(request.requested.absoluteString) != nil else {
                    approvals.end(tabID, as: .denied)
                    continue
                }
                _ = openControlledTab(request.requested, engine: request.engine, viaDefault: false, id: tabID)
            }
            approvals.approved.insert(origin)
        }
    }

    /// Only the first web document of an agent-created tab can ask for a redirected origin.
    /// Later page- or user-initiated moves still end access as before.
    func trackFirstDocument(_ tab: BrowserTab, requested: URL) {
        guard let navigation = tab.lastRequestedNavigation else { return }
        approvals.initial[tab.id] = .init(url: requested, navigationID: navigation.id, generation: tab.pageGeneration)
        tab.observeDocumentCommit(id: approvals.observerID) { [weak self, weak tab] in
            guard let self, let tab else { return }
            firstDocumentCommitted(tab)
        }
    }

    func firstDocumentCommitted(_ tab: BrowserTab) {
        guard let url = tab.liveView?.url, webDestination(url.absoluteString) != nil,
              let initial = approvals.initial.removeValue(forKey: tab.id) else { return }
        tab.removeDocumentCommitObserver(id: approvals.observerID)
        let requested = initial.url
        // WSurf renders a failed load with a separate HTML navigation at the failed address.
        // Keep the original grant and never request an additional origin for this local page.
        if tab.isShowingError, tab.committedNavigation === tab.errorDocumentNavigation,
           tab.lastRequestedNavigation?.id == initial.navigationID {
            return
        }
        guard initial.matches(tab) else {
            if tab.mcpAgentTabOrigin?.sessionID == id, grants[tab.id]?.origin == SitePermissions.origin(for: requested) {
                handBack(tab)
            }
            return
        }
        let origin = SitePermissions.origin(for: url)
        guard origin != SitePermissions.origin(for: requested), isConnected, available(),
              browser.agentTabOrigin(for: tab)?.sessionID == id, !takenBack.contains(tab.id),
              let grant = grants[tab.id], grant.origin == SitePermissions.origin(for: requested),
              !followsDeveloperSites(grant, to: url) else { return }
        observations[tab.id] = nil
        guard browser.sitePermissions.assistantRecord(for: origin) != .deny else {
            endOpening(tab.id, as: .denied)
            return
        }
        if approvals.approved.contains(origin) {
            grants[tab.id] = Grant(origin: origin, access: .control)
            return
        }
        approvals.pending[tab.id] = .init(
            id: tab.id, requested: requested, origin: origin, engine: nil, redirectEpoch: tab.documentCommitEpoch)
        presentNextApproval()
    }

    func endOpening(_ tabID: UUID, as state: MCPNewTabApprovals.End) {
        approvals.end(tabID, as: state)
        grants[tabID] = nil
        observations[tabID] = nil
        openedTabs.remove(tabID)
    }

    func refreshPendingTabs() {
        // Reopen Closed Tab restores the UUID but never the original connection's provenance.
        for tabID in openedTabs.union(grants.keys) {
            guard let tab = browser.tabsByID[tabID], !tab.isClosed,
                  !openedTabs.contains(tabID) || tab.mcpAgentTabOrigin?.sessionID == id else {
                endOpening(tabID, as: .closed)
                continue
            }
        }
        for request in approvals.pending.values {
            if browser.sitePermissions.assistantRecord(for: request.origin) == .deny {
                endOpening(request.id, as: .denied)
                continue
            }
            guard let epoch = request.redirectEpoch else { continue }
            guard let tab = browser.tabsByID[request.id], !tab.isClosed else {
                endOpening(request.id, as: .closed)
                continue
            }
            guard browser.agentTabOrigin(for: tab)?.sessionID == id, grants[request.id] != nil,
                  !takenBack.contains(request.id), tab.documentCommitEpoch == epoch,
                  let url = webURL(of: tab), SitePermissions.origin(for: url) == request.origin else {
                endOpening(request.id, as: .denied)
                continue
            }
        }
    }

    /// Waiting for an owner answer uses the caller's page timeout. A waiter never cancels another
    /// request's sheet, and a timed-out request retains the same ID.
    func waitForApproval(_ tabID: UUID, arguments: inout [String: Value]) async -> CallTool.Result? {
        guard approvals.pending[tabID] != nil || approvals.initial[tabID] != nil else { return nil }
        let seconds = min(15, max(1, arguments["timeout"]?.intValue ?? 5))
        let deadline = ContinuousClock.now + .seconds(seconds)
        while approvals.pending[tabID] != nil || approvals.initial[tabID] != nil {
            guard isConnected, available(), !Task.isCancelled else {
                return failure("Waiting for the page was cancelled.", code: .cancelled)
            }
            refreshPendingTabs()
            if let tab = browser.tabsByID[tabID], tab.liveView?.mainDocumentID != nil, tab.liveView?.isLoading == false {
                firstDocumentCommitted(tab)
            }
            if approvals.pending[tabID] == nil && approvals.initial[tabID] == nil {
                break
            }
            guard ContinuousClock.now < deadline else {
                if let pending = approvals.pending[tabID] {
                    return reply(pending.fields)
                }
                return failure("Timed out waiting for the page to load.", code: .timeout)
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let remaining = (deadline - .now).components
        arguments["timeout"] = .int(max(1, Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0)))
        return nil
    }

    /// Report a later move without disclosing the new URL or suggesting that the owner refused.
    func blockedTabState(_ tabID: UUID) -> MCPNewTabApprovals.End {
        guard openedTabs.contains(tabID), approvals.initial[tabID] == nil,
              let grant = grants[tabID], grant.source == .sheet,
              let tab = browser.tabsByID[tabID], !tab.isPrivate, tab.microTabID == nil,
              let url = webURL(of: tab), grant.origin != SitePermissions.origin(for: url),
              browser.sitePermissions.assistantRecord(for: SitePermissions.origin(for: url)) != .deny else { return .denied }
        return .originChanged
    }

    func unavailableTab(_ tabID: UUID) -> CallTool.Result {
        if let pending = approvals.pending[tabID] {
            return reply(pending.fields)
        }
        let state = approvals.recent.first { $0.id == tabID }?.state
            ?? (openedTabs.contains(tabID) || grants[tabID] != nil ? blockedTabState(tabID) : nil)
        let message: String
        let code: MCPFailureCode
        switch state {
        case .closed:
            message = "This tab was closed."
            code = .tabNotFound
        case .originChanged:
            message = accessPromptConsumed
                ? "This tab left the approved website. Stop and ask the user how to continue."
                : "This tab left the approved website. If the user agrees, have them show it in this window and call requestAccess on this connection."
            code = .accessDenied
        case .denied:
            message = "This tab is not shared with this connection. Access was denied or withdrawn. Do not retry without the user's permission."
            code = .accessDenied
        case nil:
            message = "This tab is not shared with this connection."
            code = .tabNotFound
        }
        let fields: Value = .object([
            "status": .string(state?.rawValue ?? "never_shared"), "tabID": .string(tabID.uuidString),
            "message": .string(message), "code": code.value,
        ])
        return CallTool.Result(content: [.text(text: message, annotations: nil, _meta: nil)], structuredContent: Optional.some(fields), isError: true)
    }
}
