// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import Foundation
import os
import WebKit

extension BrowserModel {
    // MARK: - Memory pressure

    private static let warningKeepsRecent = 3

    /// `idleSince` limits the sweep to tabs that left the foreground at or before that instant.
    @discardableResult
    func discardBackgroundTabs(keepingRecent keep: Int = 0, idleSince cutoff: ContinuousClock.Instant? = nil) -> Int {
        let spared = Set([activeTabID].compactMap { $0 } + recentlyActive.prefix(keep))
        var discarded = 0
        for tab in tabs where !spared.contains(tab.id)
            && !sleepSpares(tab)
            && cutoff.map({ tab.lastForegroundAt <= $0 }) ?? true
            && tab.canDiscardWebContent
            && protectionReason(for: tab) == nil {
            discard(tab)
            discarded += 1
        }
        return discarded
    }

    /// A Favorite or pinned tab the user asked to keep loaded (Settings › General › Tabs). It is spared by every automatic
    /// unload: the idle sweep, memory pressure and Free Memory.
    func sleepSpares(_ tab: BrowserTab) -> Bool {
        let settings = context.settings
        return (settings.sleepSparesFavorites && tab.isFavorite) || (settings.sleepSparesPinned && tab.isPinnedForProfile)
    }

    /// Drops `tab`'s page. A pinned tab that has wandered from its pinned page comes back on that page the next time it
    /// is shown, without the history it made away from it.
    private func discard(_ tab: BrowserTab) {
        tab.discardWebContent()
        guard tab.isDeferred, tab.isPinnedForProfile, tab.isAwayFromPin, let base = tab.pinnedURL else { return }
        let host = base.host()
        if host?.lowercased() != URL(string: tab.urlString)?.host()?.lowercased() {
            tab.favicon = nil
        }
        tab.deferRestore(state: nil, url: base)
        tab.invalidateSessionState()
        tab.urlString = base.absoluteString
        if !tab.pinnedTitle.isEmpty {
            tab.pageTitle = tab.pinnedTitle
        }
        if let host {
            dressRow(tab, fromHost: host)
        }
        scheduleSave()
    }

    /// Unloads every background tab now, with the protections memory pressure uses, whether or not Sleep inactive tabs is on.
    @discardableResult
    func freeMemory() -> Int {
        context.webViewPool.discardIdleForMemoryPressure()
        let discarded = discardBackgroundTabs()
        Pipeline.log.notice("free memory: unloaded \(discarded, privacy: .public) background tabs")
        return discarded
    }

    /// Unloads background tabs idle for `limit`, with the protections memory pressure uses. A tab on screen when this
    /// runs restarts its clock, so a split pane that was in front all along is not idle the moment the split closes.
    @discardableResult
    func sleepIdleTabs(after limit: Duration, now: ContinuousClock.Instant = .now) -> Int {
        stampForeground(at: now)
        // A tab kept loaded (playing, downloading, held by the assistant, a favorite...) is not idle: its idle time starts when
        // that ends, so it gets the whole limit after it, not just the time to the next tick.
        // ponytail: seen per tick, so idle time starts up to one tick interval (at most 60 s) early.
        for tab in tabs where sleepSpares(tab) || protectionReason(for: tab) != nil {
            tab.lastForegroundAt = now
        }
        let discarded = discardBackgroundTabs(idleSince: now - limit)
        guard discarded > 0 else { return 0 }
        Pipeline.log.notice("idle sweep: unloaded \(discarded, privacy: .public) background tabs")
        return discarded
    }

    /// The active tab and the other panes of its split, which are all on screen.
    func stampForeground(at now: ContinuousClock.Instant) {
        stampPanes(of: activeTabID, in: splits, at: now)
    }

    /// Marks the tab `id` and the other panes of its split in `splits` as leaving, or being in, the foreground at `now`.
    func stampPanes(of id: UUID?, in splits: TabSplits, at now: ContinuousClock.Instant) {
        guard let id else { return }
        for pane in splits.split(containing: id)?.tabs ?? [id] {
            tabsByID[pane]?.lastForegroundAt = now
        }
    }

    @discardableResult
    func unload(_ tab: BrowserTab) -> Bool {
        guard tabsByID[tab.id] === tab else { return false }
        guard tab.isMaterialised else { return true }
        guard !tab.isDeferred, !tab.urlString.isEmpty else { return true }

        let splitReplacement = activeTabID == tab.id
            ? activeSplit?.tabs.compactMap { tabsByID[$0] }.first { $0 !== tab }
            : nil
        guard tab.intrinsicProtectionReason == nil,
              !downloads.hasActiveDownload(for: tab.id),
              !keepsActive(tab)
        else { return false }
        if protectionReason(for: tab) == .visibleInSplit {
            removeFromSplit(tab)
        }
        guard tab.canDiscardWebContent else { return true }

        if activeTabID == tab.id {
            let replacement = splitReplacement
                ?? tabs.first { $0 !== tab && $0.isMaterialised && !$0.isDeferred }
            if let replacement {
                activeTabID = replacement.id
            } else {
                hasNoActiveTab = true
                activeTabID = nil
            }
        }
        discard(tab)
        scheduleSave()
        return !tab.isMaterialised
    }

    func unload(_ items: [SidebarItem]) {
        let selected = tabs(under: items)
        let selectedIDs = Set(selected.map(\.id))
        if let active = activeTab, selectedIDs.contains(active.id),
           active.intrinsicProtectionReason == nil,
           !downloads.hasActiveDownload(for: active.id),
           !keepsActive(active) {
            if let replacement = tabs.first(where: {
                !selectedIDs.contains($0.id) && $0.isMaterialised && !$0.isDeferred
            }) {
                activate(replacement)
            } else {
                hasNoActiveTab = true
                activeTabID = nil
            }
        }
        for tab in selected {
            _ = unload(tab)
        }
    }

    func protectionReason(for tab: BrowserTab) -> TabProtectionReason? {
        if let reason = tab.intrinsicProtectionReason {
            return reason
        }
        if downloads.hasActiveDownload(for: tab.id) {
            return .activeDownload
        }
        if keepsActive(tab) {
            return .alwaysKeepActive
        }
        if isVisibleInSplit(tab) {
            return .visibleInSplit
        }
        return nil
    }

    func siteOrigin(for tab: BrowserTab) -> String {
        guard let url = URL(string: tab.urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return "" }
        return SitePermissions.origin(for: url)
    }
    func setEngine(_ engine: BrowserEngine, for origin: String) async -> Bool {
        await updateEngine(engine, for: origin)
    }

    /// Clears any website-specific engine override for `origin` and switches open tabs back to the unconfigured default.
    func resetEngine(for origin: String) async -> Bool {
        await updateEngine(nil, for: origin)
    }

    private func updateEngine(_ engine: BrowserEngine?, for origin: String) async -> Bool {
        let permissions = sitePermissions
        let canonical = SitePermissions.origin(for: URL(string: origin))
        let targetEngine = engine ?? .webKit
        guard let scheme = URL(string: canonical)?.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return false }
        guard !SitePermissions.webKitOnlyOrigins.contains(canonical) else {
            // Only WebKit is offered there; choosing it clears a Chromium record kept from before.
            sitePermissions.clearEngine(for: canonical)
            return targetEngine == .webKit
        }
        let affected = context.tabs(sharingSitePermissionsWith: self).filter {
            siteOrigin(for: $0) == canonical && $0.engineOverride == nil && $0.signInEngine == nil && $0.isMaterialised && $0.engine != targetEngine
        }
        let protected = affected.contains {
            $0.intrinsicProtectionReason != nil || downloads.hasActiveDownload(for: $0.id)
        }
        if protected {
            guard await ConfirmAlert.destructive(
                "Switch rendering engine?",
                detail: "This reloads the website and may end active work, media, or downloads.",
                verb: "Switch Engine"
            ) else { return false }
        }
        guard sitePermissions === permissions else { return false }

        // A tab can be away from the website for which it has a temporary choice or inherited link engine.
        for tab in context.tabs(sharingSitePermissionsWith: self) where tab.pinnedEngine?.origin == canonical {
            tab.pinnedEngine = nil
        }
        for tab in context.tabs(sharingSitePermissionsWith: self) where siteOrigin(for: tab) == canonical {
            tab.inheritedEngine = nil
            tab.signInChain.endAuthorization()
        }
        if let engine {
            sitePermissions.setEngine(engine, for: canonical)
        } else {
            sitePermissions.clearEngine(for: canonical)
        }
        await applyStoredEngine(to: canonical)
        return true
    }

    /// A choice in the toolbar applies to this tab on this website. Saving a website default is a separate action.
    func setEngine(_ engine: BrowserEngine, for tab: BrowserTab) async -> Bool {
        let origin = siteOrigin(for: tab)
        guard !origin.isEmpty, let url = URL(string: tab.urlString) else { return false }
        guard !SitePermissions.webKitOnlyOrigins.contains(origin) else { return await setEngine(engine, for: origin) }
        guard self.engine(for: tab) != engine || (tab.isMaterialised && tab.engine != engine) else { return true }

        let permissions = sitePermissions
        if tab.isMaterialised, tab.engine != engine,
           tab.intrinsicProtectionReason != nil || downloads.hasActiveDownload(for: tab.id) {
            guard await ConfirmAlert.destructive(
                "Switch rendering engine?",
                detail: "This reloads the website and may end active work, media, or downloads.",
                verb: "Switch Engine"
            ) else { return false }
        }
        guard sitePermissions === permissions, !tab.isClosed, siteOrigin(for: tab) == origin else { return false }

        if tab.engineOverride != nil {
            tab.engineOverride = engine
        } else {
            tab.inheritedEngine = nil
            tab.pinnedEngine = sitePermissions.engine(for: origin) == engine ? nil : (origin, engine)
        }
        if tab.isMaterialised {
            tab.noteNavigation(to: url, startedByUser: true)
            return await tab.switchEngine(to: engine)
        }
        return true
    }

    /// The engine `tab` is set to run: its own (comparison, pinned, or agent default), else the website's.
    func engine(for tab: BrowserTab) -> BrowserEngine {
        let origin = siteOrigin(for: tab)
        if !origin.isEmpty, SitePermissions.webKitOnlyOrigins.contains(origin) {
            return .webKit
        }
        if let engineOverride = tab.engineOverride {
            return engineOverride
        }
        if let pinned = tab.pinnedEngine, pinned.origin == origin {
            return pinned.engine
        }
        if let defaultEngine = tab.defaultEngineOverride {
            return defaultEngine
        }
        if !origin.isEmpty, let stored = sitePermissions.storedEngine(for: origin) {
            return stored
        }
        return tab.inheritedEngine ?? .webKit
    }

    func applyStoredEngine(to origin: String) async {
        let engine = sitePermissions.engine(for: origin)
        // A comparison tab, an explicit tab choice, an agent default and a live sign-in chain keep their current engine.
        for tab in tabs where siteOrigin(for: tab) == origin && tab.isMaterialised && tab.engineOverride == nil
            && tab.defaultEngineOverride == nil && tab.pinnedEngine?.origin != origin && tab.signInEngine == nil {
            guard tab.page.engine != engine, tab.signInChain.authorizationEngine(for: origin, now: tab.signInClock()) == nil else { continue }
            _ = await tab.switchEngine(to: engine)
        }
    }

    func keepsActive(_ tab: BrowserTab) -> Bool {
        let origin = siteOrigin(for: tab)
        return !origin.isEmpty && sitePermissions.keepsActive(origin)
    }

    func setKeepsActive(_ keepsActive: Bool, for tab: BrowserTab) {
        let origin = siteOrigin(for: tab)
        guard !origin.isEmpty else { return }
        sitePermissions.setKeepsActive(keepsActive, for: origin)
    }

    func allowsAutomaticPicture(_ tab: BrowserTab) -> Bool {
        let origin = siteOrigin(for: tab)
        return origin.isEmpty || sitePermissions.allowsAutomaticPicture(origin)
    }

    func setAllowsAutomaticPicture(_ allows: Bool, for tab: BrowserTab) {
        let origin = siteOrigin(for: tab)
        guard !origin.isEmpty else { return }
        sitePermissions.setAllowsAutomaticPicture(allows, for: origin)
    }

    /// With Sleep inactive tabs on, a warning keeps the most recent background tabs and critical pressure takes them all. With
    /// it off, only critical pressure (the app is about to be killed) unloads tabs, and the most recent ones stay. Every
    /// protection holds either way: favorites, the tab in front, edited forms, media, devices, downloads, the assistant.
    func relieveMemoryPressure(_ level: MemoryPressureMonitor.Level) {
        context.webViewPool.discardIdleForMemoryPressure()
        let sleeps = context.settings.sleepsInactiveTabs
        guard sleeps || level == .critical else { return }
        let keep = sleeps && level == .critical ? 0 : Self.warningKeepsRecent
        let discarded = discardBackgroundTabs(keepingRecent: keep)
        guard discarded > 0 else { return }
        Pipeline.log.notice("memory pressure: discarded \(discarded, privacy: .public) background tabs")
    }

    func applyWebSettings() {
        let settings = context.settings
        for tab in tabs where tab.isMaterialised {
            settings.apply(to: tab.page)
        }
        context.webViewPool.discardIdle()
    }

    func autoplay(for tab: BrowserTab) -> AutoplayPolicy {
        let origin = siteOrigin(for: tab)
        guard !origin.isEmpty else { return context.settings.autoplay }
        return sitePermissions.autoplay(for: origin) ?? context.settings.autoplay
    }

    func setAutoplay(_ policy: AutoplayPolicy, for tab: BrowserTab) {
        let origin = siteOrigin(for: tab)
        guard !origin.isEmpty else { return }
        sitePermissions.setAutoplay(policy == context.settings.autoplay ? nil : policy, for: origin)
    }

    func popups(for tab: BrowserTab) -> PopupPolicy {
        tab.popups.effective
    }

    func setPopups(_ policy: PopupPolicy, for tab: BrowserTab) {
        let origin = siteOrigin(for: tab)
        guard !origin.isEmpty else { return }
        let fallback: PopupPolicy = context.settings.blocksPopups ? .blockAndNotify : .allow
        sitePermissions.setPopups(policy == fallback ? nil : policy, for: origin)
    }

    // MARK: - The browser's own pages

    /// Settings reads the displayed Space's vault choice. Opening it must keep the current Space selected.
    var settingsTabInCurrentSpace: BrowserTab? {
        func belongs(_ tab: BrowserTab) -> Bool {
            tab.internalPage == .settings && (tab.spaceID == currentSpaceID || tab.isPinnedForProfile)
        }
        if let activeTab, belongs(activeTab) {
            return activeTab
        }
        return tabs.first(where: belongs)
    }

    @discardableResult
    func showSettings() -> BrowserTab {
        show(.settings)
    }

    @discardableResult
    func showHistory() -> BrowserTab {
        show(.history)
    }

    @discardableResult
    func showDownloads() -> BrowserTab {
        show(.downloads)
    }

    @discardableResult
    func showReleaseNotes() -> BrowserTab {
        show(.releaseNotes)
    }

    @discardableResult
    private func show(_ page: BrowserTab.InternalPage) -> BrowserTab {
        sidebarSelection.dropMarks()

        let opened = page == .settings ? settingsTabInCurrentSpace : tabs.first { $0.internalPage == page }
        if let existing = opened {
            activeTabID = existing.id
            return existing
        }

        let tab: BrowserTab
        // A micro window never holds an internal page: the page opens as a tab, which the window hands to the main window.
        if let active = activeTab, windowKind == .standard, SystemPages.showsStartFace(active) {
            tab = active
            activeTabID = tab.id
            tab.load(page.url)
        } else {
            tab = newTab(url: page.url, after: activeTab)
        }
        tab.title = page.title
        tab.urlString = page.url.absoluteString
        scheduleSave()
        return tab
    }

    func dismissInternalPage(_ page: BrowserTab.InternalPage) {
        guard let tab = tabs.first(where: { $0.internalPage == page }) else { return }
        if tab.canGoBack {
            tab.goBack()
            return
        }
        if tabs.count > 1 {
            if activeTabID == tab.id,
               let previous = recentlyActive.first(where: { $0 != tab.id && tabsByID[$0] != nil }) {
                activeTabID = previous
            }
            close(tab)
            return
        }
        tab.load(SystemPages.start)
    }

    func contextSummary(mentionedTabIDs: [UUID] = []) -> String? {
        let split = activeSplit
        let onScreen = splitPanes ?? [activeTab].compactMap { $0 }
        var seen = Set(onScreen.map(\.id))
        let mentioned = mentionedTabIDs.compactMap { id -> BrowserTab? in
            guard let tab = tabsByID[id], seen.insert(id).inserted else { return nil }
            return tab
        }
        let pages = onScreen + mentioned
        guard !pages.isEmpty else { return nil }
        let lines = pages.enumerated().map { index, tab -> String in
            let host = URL(string: tab.urlString)?.displayHost ?? "blank"
            var marks: [String] = []
            if let place = split.flatMap({ Self.paneName(of: tab.id, in: $0) }) {
                marks.append("ON SCREEN, \(place)")
            }
            if tab.id == activeTab?.id {
                marks.append("ACTIVE")
            }
            if mentionedTabIDs.contains(tab.id) {
                marks.append("MENTIONED")
            }
            let marker = marks.isEmpty ? "" : " ← " + marks.joined(separator: ", ")
            return "\(index + 1). \(tab.title) (\(host))\(marker)"
        }
        var summary = "[Pages in context:\n" + lines.joined(separator: "\n")
        if let split {
            summary += """

                Split view: the \(split.count) pages marked ON SCREEN share the window, so the user is \
                looking at all of them at once. "these pages", "both of them" and "compare them" mean \
                exactly those, in that order - never ask which. Read one of them with readPage's page \
                argument; switchTab moves the active pane without hiding any of them.
                """
        }
        if !mentionedTabIDs.isEmpty {
            summary += """

                The user attached the tabs marked MENTIONED to this request. Read one with readPage's \
                page argument (its title or host) without switching to it; the request is about them.
                """
        }
        return summary + "]"
    }

    private nonisolated static func paneName(of tabID: UUID, in split: TabSplit) -> String? {
        guard let index = split.tabs.firstIndex(of: tabID) else { return nil }
        let place = "pane \(index + 1) of \(split.count)"
        if split.count == 2 {
            switch split.axis {
            case .sideBySide:
                return index == 0 ? "left" : "right"
            case .stacked:
                return index == 0 ? "top" : "bottom"
            case nil:
                return place
            }
        }
        switch split.lineAxis {
        case .sideBySide:
            return "\(place) from the left"
        case .stacked:
            return "\(place) from the top"
        case nil:
            return place
        }
    }

    // MARK: - Address input

    static func looksLikeLocation(_ text: String) -> Bool {
        if text.contains("://") {
            return true
        }
        return text.contains(".") && !text.contains(" ")
    }

    func handleAddressInput(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let tab = ensureActiveTab()

        if text.contains("://"), let url = URL(string: text) {
            tab.load(url, byPerson: true)
        } else if Self.looksLikeLocation(text), let url = URL(string: "https://\(text)") {
            tab.load(url, byPerson: true)
        } else {
            tab.load(SearchURLBuilder.searchURL(for: text, settings: context.settings), byPerson: true)
        }
    }
}
