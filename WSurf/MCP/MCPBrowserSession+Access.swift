// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND MIT
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: MIT. See NOTICE.

import Foundation
import MCP
import os

/// Sharing tabs with the connection: the access request, the tab list, and navigation.
@MainActor
extension MCPBrowserSession {
    /// Reopening a closed tab can restore both its ID and URL. The sheet belongs to the original document.
    private struct AccessCandidate {
        let tab: BrowserTab
        let page: MCPAccessConsent.Page
        let epoch: UInt64
        let wasTakenBack: Bool
    }

    /// Ensures every non-private HTTP(S) tab in a window-scoped Agent Micro Window carries its pre-approved grant,
    /// skipping sites whose explicit Assistant Access policy is `.deny` or `.ask`.
    func syncAgentWindowGrants() {
        guard let scope = agentWindowScope, scope.isActive() else { return }
        syncAgentWindowGeneration()
        guard scope.isAgentOwned() else { return }
        for tab in browser.tabs where !tab.isClosed && !tab.isPrivate && tab.microTabID == nil && !takenBack.contains(tab.id) {
            guard let url = webURL(of: tab) else { continue }
            tab.assistantAccess.pageChanged(url: url)
            let policy = tab.assistantAccess.explicitPolicy
            guard policy != .deny, policy != .ask else {
                if grants[tab.id]?.source == .agentWindow {
                    grants[tab.id] = nil
                }
                continue
            }
            let origin = SitePermissions.origin(for: url)
            if grants[tab.id]?.origin != origin || grants[tab.id]?.source != .agentWindow || grants[tab.id]?.access != scope.access {
                grants[tab.id] = Grant(origin: origin, access: scope.access, source: .agentWindow)
            }
        }
    }

    func syncAgentWindowGeneration() {
        let generation = agentWindowScope?.generation()
        guard generation != lastAgentWindowGeneration else { return }
        lastAgentWindowGeneration = generation
        observations.removeAll()
        digestCache.removeAll()
    }

    func requestAccess(development: Bool, developer: Bool = false) async -> CallTool.Result {
        if let scope = agentWindowScope {
            guard scope.isActive() else { return failure("Access was not granted.", code: .accessDenied) }
            guard scope.isAgentOwned() else {
                return failure("humanControl: This Agent Micro Window is under human control. Wait for Hand Back.", code: .humanControl)
            }
            syncAgentWindowGrants()
            return tabList()
        }
        refreshPendingTabs()
        let tabs = browser.splitPanes ?? browser.activeTab.map { [$0] } ?? []
        let wanted = developer ? MCPAccessConsent.Access.developer : development ? .development : .control
        var candidates: [AccessCandidate] = []
        var covered = false
        for tab in tabs {
            guard let url = shareableURL(of: tab) else { continue }
            let wasTakenBack = takenBack.contains(tab.id)
            if !wasTakenBack, let standing = standingAccess(at: url) {
                applyAccess(standing, to: tab, at: url, source: .standing)
                if sharedTab(tab.id) === tab {
                    covered = true
                    if standing.rank >= wanted.rank {
                        continue
                    }
                }
            }
            var page = MCPAccessConsent.Page(id: tab.id, title: tab.title, url: url)
            page.developerEligible = developer && developerTierHolds(at: url)
            candidates.append(AccessCandidate(tab: tab, page: page, epoch: tab.documentCommitEpoch, wasTakenBack: wasTakenBack))
        }
        if covered && (candidates.isEmpty || accessPromptConsumed) {
            return tabList()
        }
        guard !accessPromptConsumed else {
            return accessFailure("already_requested", code: .accessDenied, canRetry: false,
                "This connection already received an access decision. Use listTabs. Only the user can reconnect to share different tabs.")
        }

        // The global sheet lane serializes requests. A cancelled or obsolete prompt must not spend the one decision.
        let answer: MCPAccessConsent.Access?
        do {
            answer = try await consent(clientName, candidates.map(\.page), development || developer)
        } catch {
            return interruptedAccess()
        }
        if !candidates.isEmpty, answer == nil {
            accessPromptConsumed = true
            return accessFailure("denied", code: .accessDenied, canRetry: false,
                "The user declined to share these pages. Do not ask again.")
        }
        guard isConnected, available(), !Task.isCancelled else { return interruptedAccess() }
        guard !candidates.isEmpty, let answer else {
            return accessFailure("no_tabs_shared", code: .pageUnavailable, canRetry: true,
                "No shareable webpage is on screen. Ask the user to show the page in this connection's WSurf window, then call requestAccess again.")
        }

        refreshPendingTabs()
        var shared = false
        for candidate in candidates {
            let tab = candidate.tab
            let page = candidate.page
            guard tab.documentCommitEpoch == candidate.epoch, shareableURL(of: tab) == page.url,
                  takenBack.contains(tab.id) == candidate.wasTakenBack else { continue }
            // Only a request that asked for more can be given more, and Developer only where the sheet offered it.
            var access = answer
            if access == .developer, !page.developerEligible {
                access = .development
            }
            if access == .development, !(development || developer) {
                access = .control
            }
            applyAccess(access, to: tab, at: page.url, source: .sheet)
            if sharedTab(tab.id) === tab {
                shared = true
            }
        }
        guard shared else {
            return accessFailure("no_tabs_shared", code: .pageUnavailable, canRetry: true,
                "The approved pages changed or became unavailable. Ask the user to show the intended page in this window, then call requestAccess again on this connection.")
        }
        accessPromptConsumed = true
        return tabList()
    }

    private func shareableURL(of tab: BrowserTab) -> URL? {
        guard browser.tabsByID[tab.id] === tab, !tab.isClosed, !tab.isPrivate, tab.microTabID == nil,
              approvals.pending[tab.id] == nil, let url = webURL(of: tab) else { return nil }
        tab.assistantAccess.pageChanged(url: url)
        return tab.assistantAccess.explicitPolicy == .deny ? nil : url
    }

    /// Compare only live grants. sharedTab handles moves between eligible developer sites before the rank check.
    private func applyAccess(_ access: MCPAccessConsent.Access, to tab: BrowserTab, at url: URL, source: Grant.Source) {
        let origin = SitePermissions.origin(for: url)
        let previous = grants[tab.id]
        if sharedTab(tab.id) === tab, let existing = grants[tab.id],
           let current = effectiveAccess(of: existing, at: url), current.rank >= access.rank {
            return
        }
        if let previous, previous.origin != origin {
            observations[tab.id] = nil
            digestCache[tab.id] = nil
            inspectionApprovedDocuments[tab.id] = nil
            rotateDiagnosticsKey(on: tab)
        }
        grants[tab.id] = Grant(origin: origin, access: access, source: source)
    }

    private func interruptedAccess() -> CallTool.Result {
        guard isConnected, available() else {
            return accessFailure("connection_unavailable", code: .connectionUnavailable, canRetry: false,
                "The original WSurf window or connection is unavailable. Check the connection before requesting access.")
        }
        return accessFailure("cancelled", code: .cancelled, canRetry: true,
            "The access prompt was interrupted. Call requestAccess again when the user is ready.")
    }

    private func accessFailure(_ status: String, code: MCPFailureCode, canRetry: Bool, _ message: String) -> CallTool.Result {
        reply(["status": .string(status), "code": code.value, "canRetry": .bool(canRetry), "message": .string(message)], isError: true)
    }

    func tabList() -> CallTool.Result {
        refreshPendingTabs()
        var unavailable = approvals.recent
        var tabs: [Value] = browser.tabs.compactMap { tab in
            guard sharedTab(tab.id) != nil else {
                if openedTabs.contains(tab.id), approvals.pending[tab.id] == nil, approvals.initial[tab.id] == nil {
                    unavailable.append((tab.id, blockedTabState(tab.id)))
                }
                return nil
            }
            return .object([
                "tabID": .string(tab.id.uuidString), "title": .string(tab.title),
                "url": .string(webURL(of: tab)?.absoluteString ?? ""),
                "active": .bool(browser.activeTabID == tab.id),
                "canControl": .bool(permits(tab, capability: .control)),
            ])
        }
        tabs += approvals.pending.values.map { .object($0.fields) }
        var fields: [String: Value] = ["tabs": .array(tabs)]
        if !unavailable.isEmpty {
            fields["unavailableTabs"] = .array(unavailable.suffix(64).map {
                .object(["tabID": .string($0.id.uuidString), "status": .string($0.state.rawValue)])
            })
        }
        let content: Value = .object(fields)
        return CallTool.Result(
            content: [.text(text: encoded(content), annotations: nil, _meta: nil)], structuredContent: Optional.some(content), isError: false)
    }

    func navigate(_ raw: String, tab: BrowserTab, grant: Grant, inPlace: Bool = false) async -> CallTool.Result {
        if grant.source == .agentWindow, let scope = agentWindowScope {
            guard scope.isActive(), scope.isAgentOwned(), let url = webDestination(raw) else {
                return failure("Use a valid HTTP(S) URL.", code: .invalidInput)
            }
            let origin = SitePermissions.origin(for: url)
            let policy = browser.sitePermissions.assistantRecord(for: origin)
            guard policy != .deny, policy != .ask else {
                return failure(policy == .ask ? "This website requires asking before assistant control." : "Assistant access is off for this website.", code: .accessDenied)
            }
            rotateDiagnosticsKey(on: tab)
            observations[tab.id] = nil
            grants[tab.id] = Grant(origin: origin, access: scope.access, source: .agentWindow)
            let generation = scope.generation()
            let immediate = tab.load(url, transition: .agent) {
                scope.isActive() && scope.isAgentOwned() && scope.generation() == generation
            }
            let navigation = await tab.waitForPendingNavigation(cancelWithCaller: true) ?? immediate
            guard navigation != nil else { return failure("Navigation could not be started.") }
            return success("Navigation started. Use readPage after the page loads.")
        }
        guard let url = permittedDestination(raw, grant: grant) else {
            return failure("Use an HTTP(S) URL observed in a page link, or ask the user to open and share the page.", code: .accessDenied)
        }
        let previousURL = webURL(of: tab)
        let origin = SitePermissions.origin(for: url)
        // A default grant stays a default grant on its own website. A new website joins it only where the default applies.
        let viaDefault = (origin != grant.origin || grant.source == .appDefault) && followsWebsiteDefault(at: url)
        if origin != grant.origin, !followsDeveloperSites(grant, to: url), !viaDefault {
            guard await openConsent(clientName, url) else { return failure("Navigation was not approved.", code: .accessDenied) }
        }
        guard mayProceed(tab, capability: .control), isReachable(tab), webURL(of: tab) == previousURL else {
            return failure("Page access changed before navigation.", code: .accessDenied)
        }
        guard browser.sitePermissions.assistantRecord(for: origin) != .deny else { return failure("Assistant access is off for this website.", code: .accessDenied) }

        let nextGrant: Grant
        if followsDeveloperSites(grant, to: url) {
            nextGrant = Grant(origin: origin, access: grant.access, source: grant.source)
        } else if viaDefault {
            nextGrant = Grant(origin: origin, access: .control, source: .appDefault)
        } else {
            nextGrant = moved(grant, to: origin)
        }

        // Protect user-owned tabs shared via requestAccess: default to opening the destination in a new background tab
        // unless the caller explicitly passed inPlace: true. Tabs this connection opened itself navigate in place.
        if !inPlace, !openedTabs.contains(tab.id) {
            let engine = defaultTabEngine(for: origin)
            let opened = openInBackground(url, defaultEngine: engine)
            grants[opened.id] = nextGrant
            keepInWindow(opened)
            let message =
                "Opened \(url.absoluteString) in new background tab \(opened.id.uuidString) (engine: \(engine.rawValue)) to keep the user's tab untouched. "
                + "Use this tabID for subsequent calls, or pass inPlace: true to navigate the user's tab directly."
            let value: Value = .object([
                "tabID": .string(opened.id.uuidString),
                "openedNewTab": .bool(true),
                "url": .string(url.absoluteString),
                "engine": .string(engine.rawValue),
                "message": .string(message),
            ])
            return CallTool.Result(
                content: [.text(text: encoded(value), annotations: nil, _meta: nil)],
                structuredContent: Optional.some(value),
                isError: false)
        }

        rotateDiagnosticsKey(on: tab)
        observations[tab.id] = nil
        // A deliberate MCP navigation replaces the first load. Its grant was checked above.
        if approvals.initial.removeValue(forKey: tab.id) != nil {
            tab.removeDocumentCommitObserver(id: approvals.observerID)
        }
        grants[tab.id] = nextGrant
        let immediate = tab.load(url, transition: .agent)
        let navigation = await tab.waitForPendingNavigation() ?? immediate
        guard navigation != nil else {
            return failure("Navigation could not be started.")
        }
        return success("Navigation started. Use readPage after the page loads. Redirects to a different website require new sharing.")
    }

    /// Opens `raw` in a new background tab behind the user's tab. Works even with no prior tab grants: a standing grant
    /// or the Website access default opens immediately without a sheet; otherwise one consent sheet asks to open and share
    /// the URL at Control without touching or sharing the user's active tab.
    func openNewTab(_ raw: String, engine: BrowserEngine? = nil) async -> CallTool.Result {
        if let scope = agentWindowScope {
            guard scope.isActive(), scope.isAgentOwned(), isConnected, available(), !Task.isCancelled,
                  let url = webDestination(raw)
            else {
                return failure("Opening a tab requires an active Agent Micro Window and a valid HTTP(S) URL.")
            }
            let origin = SitePermissions.origin(for: url)
            let policy = browser.sitePermissions.assistantRecord(for: origin)
            guard policy != .deny, policy != .ask else {
                return failure(policy == .ask ? "This website requires asking before assistant control." : "Assistant access is off for this website.", code: .accessDenied)
            }
            if engine == .chromium, SitePermissions.webKitOnlyOrigins.contains(origin) {
                return failure("This website requires WebKit and cannot open in Chromium.", code: .webKitRequired)
            }
            let resolvedEngine = engine ?? defaultTabEngine(for: origin, fallback: browser.agentCompanion?.defaultEngine ?? .chromium)
            let tab = openInBackground(url, engine: engine, defaultEngine: resolvedEngine, standby: chromiumStandby)
            grants[tab.id] = Grant(origin: origin, access: scope.access, source: .agentWindow)
            keepInWindow(tab)
            let effectiveEngine = tab.preferredEngine(for: url)
            return success("Opened tab \(tab.id.uuidString) in the Agent Micro Window. It runs in \(String(localized: effectiveEngine.label)). Use readPage after it loads.")
        }
        guard let destination = webDestination(raw) else {
            return failure("Opening a tab requires a full HTTP(S) URL.", code: .invalidInput)
        }
        let origin = SitePermissions.origin(for: destination)
        if engine == .chromium, SitePermissions.webKitOnlyOrigins.contains(origin) {
            return failure("This website requires WebKit and cannot be opened in Chromium.", code: .webKitRequired)
        }

        if let access = standingAccess(at: destination) {
            guard isConnected, available(), !Task.isCancelled else { return failure("Opening the page was not approved.", code: .accessDenied) }
            guard browser.sitePermissions.assistantRecord(for: origin) != .deny else {
                return failure("Assistant access is off for this website.", code: .accessDenied)
            }
            let resolvedEngine = engine ?? defaultTabEngine(for: origin)
            let tab = openInBackground(destination, engine: engine, defaultEngine: resolvedEngine, standby: chromiumStandby)
            grants[tab.id] = Grant(origin: origin, access: access, source: .standing)
            trackFirstDocument(tab, requested: destination)
            keepInWindow(tab)
            return openedTabResult(tab, url: destination, engine: resolvedEngine)
        }

        guard let url = permittedDestination(raw) else {
            return failure("Use an HTTP(S) URL observed in a page link, or ask the user to open and share the page.", code: .accessDenied)
        }
        guard browser.sitePermissions.assistantRecord(for: origin) != .deny else {
            return failure("Assistant access is off for this website.", code: .accessDenied)
        }
        let viaDefault = followsWebsiteDefault(at: url)
        guard viaDefault || approvals.approved.contains(origin) else {
            return await askToOpen(url, origin: origin, engine: engine)
        }
        return openControlledTab(url, engine: engine, viaDefault: viaDefault)
    }

    func openControlledTab(_ url: URL, engine: BrowserEngine?, viaDefault: Bool, id: UUID = UUID()) -> CallTool.Result {
        let origin = SitePermissions.origin(for: url)
        let resolvedEngine = engine ?? defaultTabEngine(for: origin)
        let tab = openInBackground(url, engine: engine, defaultEngine: resolvedEngine, standby: chromiumStandby, id: id)
        trackFirstDocument(tab, requested: url)
        grants[tab.id] = Grant(origin: origin, access: .control, source: viaDefault ? .appDefault : .sheet)
        keepInWindow(tab)
        return openedTabResult(tab, url: url, engine: resolvedEngine)
    }

    func openedTabResult(_ tab: BrowserTab, url: URL, engine: BrowserEngine) -> CallTool.Result {
        let message =
            "Opened tab \(tab.id.uuidString) in the background. It runs in \(String(localized: engine.label)). Use readPage after it loads."
        let value: Value = .object([
            "tabID": .string(tab.id.uuidString),
            "url": .string(url.absoluteString),
            "engine": .string(engine.rawValue),
            "background": .bool(true),
            "message": .string(message),
        ])
        return CallTool.Result(
            content: [.text(text: message, annotations: nil, _meta: nil)],
            structuredContent: Optional.some(value),
            isError: false)
    }

    /// A tab this connection opens: it never takes the place of the person's tab. In a window with no tab there is nothing to
    /// replace, so it becomes the tab the window shows.
    private func openInBackground(
        _ url: URL, engine: BrowserEngine? = nil, defaultEngine: BrowserEngine? = nil, standby: MCPChromiumStandby? = nil, id: UUID = UUID()
    ) -> BrowserTab {
        let tab = browser.newTab(
            url: url, activate: browser.activeTab == nil, transition: .agent, engine: engine, defaultEngine: defaultEngine,
            chromiumStandby: standby, id: id)
        openedTabs.insert(tab.id)
        attributeAgentTab(tab)
        return tab
    }

    private func defaultTabEngine(for origin: String, fallback: BrowserEngine = .chromium) -> BrowserEngine {
        if SitePermissions.webKitOnlyOrigins.contains(origin) {
            return .webKit
        }
        return livePairedClient?.policy.defaultEngine.engine ?? fallback
    }

    // MARK: Comparing engines

    /// What a pair of comparison tabs at `url` get: a paired client's standing grant on a developer site, or, anywhere else, the
    /// development access this connection already holds on a page of the same website. Nil when neither applies, because a
    /// comparison needs development access to both tabs and the Open and Share sheet promises control only.
    private func comparisonGrant(for url: URL) -> Grant? {
        let origin = SitePermissions.origin(for: url)
        if let standing = standingAccess(at: url) {
            return Grant(origin: origin, access: standing, source: .standing)
        }
        let holders = grants.compactMap { id, grant -> BrowserTab? in
            guard grant.origin == origin, grant.source == .sheet, let tab = sharedTab(id), permits(tab, capability: .development) else { return nil }
            return tab
        }
        // The address of a page the user shared is known; any other needs to be a link the connection has seen.
        let shared = holders.contains { webURL(of: $0).map(destinationKey) == destinationKey(url) }
        guard !holders.isEmpty, shared || permittedDestination(url.absoluteString) != nil else { return nil }
        return Grant(origin: origin, access: .development)
    }

    /// Opens `raw` in WebKit and in Chromium, side by side, and shares both with the grant `comparisonGrant` names. WSurf is
    /// not brought to the front. A pair this connection opened before is loaded again when the website is the same, and closed
    /// when it is not, so a connection keeps at most one pair.
    func openComparison(_ raw: String) async -> CallTool.Result {
        guard let url = webDestination(raw) else { return failure("Use a full HTTP(S) URL.", code: .invalidInput) }
        guard !SitePermissions.webKitOnlyOrigins.contains(SitePermissions.origin(for: url)) else {
            return failure("This website requires WebKit and cannot be opened in Chromium.", code: .webKitRequired)
        }
        guard let grant = comparisonGrant(for: url) else {
            return failure(
                "Comparing engines needs development access to this website. Share a page of it with requestAccess (development set), or use a developer site.")
        }
        guard isConnected, available(), !Task.isCancelled else { return failure("Opening the pages was not approved.", code: .accessDenied) }
        guard browser.sitePermissions.assistantAccess(for: grant.origin) != .deny else { return failure("Assistant access is off for this website.", code: .accessDenied) }
        if let comparison, let webKit = comparisonTab(comparison.webKit, for: grant), let chromium = comparisonTab(comparison.chromium, for: grant) {
            for tab in [webKit, chromium] {
                observations[tab.id] = nil
                rotateDiagnosticsKey(on: tab)
                tab.load(url, transition: .agent)
            }
            return comparisonOpened(webKit, chromium, reused: true)
        }
        closeComparison()
        // Split but not shown: the person keeps their tab, and both pages are kept in the window at one size, so they load
        // (Chromium needs a window) and can be compared. Selecting the split shows them side by side.
        let webKit = openInBackground(url, engine: .webKit)
        let chromium = openInBackground(url, engine: .chromium)
        browser.split(webKit, with: chromium, axis: .sideBySide)
        grants[webKit.id] = grant
        grants[chromium.id] = grant
        keepInWindow(webKit)
        keepInWindow(chromium)
        comparison = ComparisonPair(webKit: webKit.id, chromium: chromium.id)
        return comparisonOpened(webKit, chromium, reused: false)
    }

    /// A tab of the pair this connection opened, only while it is still shared under the rules that apply now: the grant for this
    /// website still holds (a standing grant needs its paired client, developer site and profile), the connection may still use
    /// development tools on it, and no other connection holds its lease. Anything else is not reused: the pair is replaced.
    private func comparisonTab(_ tabID: UUID, for grant: Grant) -> BrowserTab? {
        guard let tab = sharedTab(tabID), grants[tabID]?.origin == grant.origin, permits(tab, capability: .development),
            browser.agentTabOrigin(for: tab)?.sessionID == id,
            tab.developmentRelation(of: id) != .other
        else { return nil }
        return tab
    }

    private func comparisonOpened(_ webKit: BrowserTab, _ chromium: BrowserTab, reused: Bool) -> CallTool.Result {
        let value: Value = .object([
            "status": "ok", "webkit": .string(webKit.id.uuidString), "chromium": .string(chromium.id.uuidString),
            "reused": .bool(reused),
            "message": "Both tabs load the page in the background, at one size. Call compareTabs with them once it has loaded.",
        ])
        return CallTool.Result(content: [.text(text: encoded(value), annotations: nil, _meta: nil)], structuredContent: Optional.some(value), isError: false)
    }

    /// Closes only the window-local tabs still attributed to this connection. It leaves nothing to reopen.
    private func closeComparison() {
        guard let comparison else { return }
        self.comparison = nil
        for id in [comparison.webKit, comparison.chromium] {
            guard let tab = browser.tabs.first(where: { $0.id == id }),
                  browser.agentTabOrigin(for: tab)?.sessionID == self.id
            else { continue }
            browser.close(tab, recordForReopening: false)
            grants[id] = nil
            observations[id] = nil
            openedTabs.remove(id)
        }
    }

    func permittedDestination(_ raw: String, grant: Grant? = nil) -> URL? {
        guard let url = webDestination(raw) else { return nil }
        if let grant, followsDeveloperSites(grant, to: url) {
            return url
        }
        guard !hasReadContent || destinations.contains(destinationKey(url)) else { return nil }
        return url
    }

    func webDestination(_ raw: String) -> URL? {
        guard let url = URL(string: raw), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
            !(url.host() ?? "").isEmpty, url.user == nil, url.password == nil
        else { return nil }
        return url
    }

    func destinationKey(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.url?.absoluteString ?? url.absoluteString
    }

    /// Persistent state only: whether this connection still shares `id`. A task's own cancellation is not part of it, because
    /// another connection evaluates this through the owner's `isAuthorized` (lease release) from its own, possibly cancelled, task.
    func sharedTab(_ id: UUID) -> BrowserTab? {
        // A row that stands for a page in a micro window is not a page a connection can act on.
        guard isConnected, available(), approvals.pending[id] == nil,
            let grant = grants[id], let tab = browser.tabs.first(where: { $0.id == id }), tab.microTabID == nil,
            !tab.isPrivate, !tab.isClosed, let url = webURL(of: tab)
        else { return nil }
        if openedTabs.contains(id), tab.mcpAgentTabOrigin?.sessionID != self.id {
            endOpening(id, as: .closed)
            return nil
        }
        let origin = SitePermissions.origin(for: url)
        if origin != grant.origin {
            if grant.source == .agentWindow, let scope = agentWindowScope, scope.isActive(), scope.isAgentOwned() {
                grants[id] = Grant(origin: origin, access: scope.access, source: .agentWindow)
            } else {
                // A page-initiated move between developer sites keeps the grant; any other move ends it. A standing grant that
                // no longer holds is dropped: the app asks again, and gets it back only where it applies.
                guard followsDeveloperSites(grant, to: url) else {
                    dropIfConditional(id)
                    return nil
                }
                grants[id] = Grant(origin: origin, access: grant.access, source: grant.source)
            }
        }
        guard let current = grants[id], effectiveAccess(of: current, at: url) != nil else {
            dropIfConditional(id)
            return nil
        }
        tab.assistantAccess.pageChanged(url: url)
        if tab.assistantAccess.explicitPolicy == .deny {
            return nil
        }
        if current.source == .agentWindow, tab.assistantAccess.explicitPolicy == .ask {
            return nil
        }
        return tab
    }

    // MARK: Standing grants and the Developer tier

    /// This connection's paired client as the trust store holds it now: nil when unpaired, revoked, or the store cannot be
    /// read. A snapshot taken at connection time is never trusted.
    var livePairedClient: PairedClient? {
        guard trust.isAvailable else { return nil }
        return pairedClient.flatMap { trust.client(id: $0.id) }
    }

    /// Whether the Developer tier can apply at `url`: a paired client, a developer site and a window of the Developer profile.
    /// Private windows are never bound to a connection, and private browsing can never be the Developer profile.
    func developerTierHolds(at url: URL) -> Bool {
        livePairedClient != nil
            && MCPDeveloperAccess.isDeveloperSite(url, trust: trust)
            && MCPDeveloperAccess.isDeveloperProfile(browser.context, trust: trust)
    }

    /// What the paired client may do at `url` without asking: nil unless the Developer tier holds there and its standing
    /// level is above Off and not paused.
    func standingAccess(at url: URL) -> MCPAccessConsent.Access? {
        developerTierHolds(at: url) ? MCPDeveloperAccess.standingAccess(for: pairedClient, trust: trust) : nil
    }

    /// What `grant` allows at `url` now. A Developer grant that stops qualifying falls back to Development; a standing
    /// grant that stops holding (paused, lowered, the site or profile changed) is nil.
    func effectiveAccess(of grant: Grant, at url: URL) -> MCPAccessConsent.Access? {
        switch grant.source {
        case .sheet:
            guard grant.access == .developer else { return grant.access }
            return developerTierHolds(at: url) ? .developer : .development
        case .standing:
            guard let standing = standingAccess(at: url) else { return nil }
            return grant.access.rank <= standing.rank ? grant.access : standing
        case .appDefault:
            return followsWebsiteDefault(at: url) ? grant.access : nil
        case .agentWindow:
            guard let scope = agentWindowScope, scope.isActive(), scope.isAgentOwned() else { return nil }
            return agentWindowAccess(grant.access, at: url)
        }
    }

    /// The live trust and tier checks shared with the host bridge's read-only snapshot during Take Over.
    func agentWindowAccess(_ access: MCPAccessConsent.Access, at url: URL) -> MCPAccessConsent.Access? {
        guard let client = livePairedClient, !client.paused else { return nil }
        switch access {
        case .developer:
            guard client.standing == .developer else { return nil }
            return developerTierHolds(at: url) ? .developer : .development
        case .development:
            guard client.standing == .development || client.standing == .developer else { return nil }
            return .development
        case .control, .readOnly:
            return access
        }
    }

    // MARK: The Website access default

    /// Whether this paired app opens `url` under the owner's Website access default. Read from the trust store and the
    /// window's profile now, never from a snapshot: turning it off, pausing the app, or lowering the default ends it.
    func followsWebsiteDefault(at url: URL) -> Bool {
        MCPDefaultAccess.opens(url, client: livePairedClient, in: browser, trust: trust)
    }

    /// A page reached under the default asks before the app controls it when it shows a password or payment field, as it
    /// does for the assistant. Allowing it is the user's answer for this website and connection: the grant then stands like
    /// one from the Open and Share sheet. Nil means the call may go on.
    func sensitivePageRefusal(_ tab: BrowserTab, view: BrowserPage, url: URL) async -> CallTool.Result? {
        guard let grant = grants[tab.id], grant.source == .appDefault, await sensitivePageProbe(view) else { return nil }
        let stillHolds = { [self] in
            isConnected && available() && !Task.isCancelled && webURL(of: tab) == url && grants[tab.id]?.source == .appDefault
        }
        guard stillHolds() else { return failure("Page access changed. Read the page again.", code: .accessDenied) }
        guard await sensitiveConsent(clientName, url), stillHolds() else { return failure("Using this page was not approved.", code: .accessDenied) }
        grants[tab.id] = Grant(origin: grant.origin, access: grant.access)
        return nil
    }

    /// Developer-class grants (standing, or Developer from the sheet) move between developer sites without a sheet and
    /// without the observed-link rule. Anything else, including a move to a site off the list, ends or re-asks.
    func followsDeveloperSites(_ grant: Grant, to url: URL) -> Bool {
        (grant.source == .standing || grant.access == .developer) && developerTierHolds(at: url)
    }

    /// A grant carried to a site the user approved in the Open and Share sheet. That sheet promises control only, so a
    /// standing grant does not bring its Development level along.
    private func moved(_ grant: Grant, to origin: String) -> Grant {
        let access = grant.source == .standing && grant.access.rank > MCPAccessConsent.Access.control.rank ? .control : grant.access
        return Grant(origin: origin, access: access)
    }

    /// Drops a grant that depends on a setting (standing, or from the default), never one the user gave in a sheet.
    private func dropIfConditional(_ id: UUID) {
        guard let source = grants[id]?.source, source != .sheet else { return }
        grants[id] = nil
        observations[id] = nil
    }

    /// Drops standing and default grants that no longer hold and releases the leases they carried. Runs when the trust store
    /// changes.
    func refreshStanding() {
        for (id, grant) in grants where grant.source != .sheet {
            let holds = browser.tabs.first { $0.id == id }.flatMap(webURL(of:)).map { effectiveAccess(of: grant, at: $0) != nil }
            if holds != true {
                grants[id] = nil
                observations[id] = nil
            }
        }
        releaseUnauthorizedDevelopment()
    }

    /// The Developer tier's answer to a consequential-action confirmation: let it through on a developer site while this
    /// connection holds Developer on the tab, and note it. Everywhere else the confirmation stays. Signing in or giving
    /// another website access to the account always asks: the tier covers purchases, transfers, deletions, and posting.
    func developerApproval(for tab: BrowserTab) -> AgentActionConsent.DeveloperApproval {
        .init { [weak self, weak tab] label, category, host in
            guard category != .accountAccess, let self, let tab, self.permits(tab, capability: .developer) else { return false }
            self.developerApprovals.append(self.approvalRecord(label: label, category: category, host: host))
            self.developerApprovals.removeFirst(max(0, self.developerApprovals.count - 100))
            Pipeline.log.notice("mcp: developer access let a \(category.rawValue, privacy: .public) action through without asking")
            return true
        }
    }
}
