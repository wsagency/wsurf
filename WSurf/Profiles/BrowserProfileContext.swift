// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import Foundation
import os
import WebKit

/// Services shared by regular windows of one profile, or isolated to one private window.
@MainActor
final class BrowserProfileContext {
    private static var persistent: [UUID: BrowserProfileContext] = [:]

    static func shared(for profile: Profile, settingsOwner: Profile? = nil) -> BrowserProfileContext {
        if !profile.isPrivate, let context = persistent[profile.id] {
            return context
        }
        let context = BrowserProfileContext(profile: profile, settingsOwner: settingsOwner)
        if !profile.isPrivate {
            persistent[profile.id] = context
        }
        return context
    }

    static func existing(for profileID: UUID) -> BrowserProfileContext? {
        persistent[profileID]
    }

    static func forget(_ profileID: UUID) {
        persistent[profileID] = nil
    }

    let contextID = UUID()
    let profile: Profile
    let database: AppDatabase
    let dataStore: WKWebsiteDataStore
    let settings: BrowserSettings
    let modelSettings: LLMSettings
    let actionPolicy: AgentActionPolicy
    let sitePermissions: SitePermissions
    let pageZoom: PageZoomStore
    let contentBlocker: ContentBlocker
    let favicons: FaviconLoader
    let webViewPool: WebViewPool

    lazy var downloads = DownloadManager(
        file: profile.downloadsFile,
        persists: !profile.isPrivate && !AppDatabase.isRunningTests && AppDatabase.ownsSession,
        settings: settings
    )
    // The intervals db.open and convlog.load are for Instruments, next to "launch" (`LaunchSignpost`). The history window is read by
    // its first reader, not here, so its interval, history.reload, is in `HistoryStore.loadIfNeeded`.
    lazy var history = HistoryStore(database: database)
    lazy var tabArchive = TabArchive(database: database)
    lazy var autofillLastUsed = AutofillLastUsed(file: profile.autofillLastUsedFile, persists: !profile.isPrivate)
    /// Nil in a private window: notes about the person are never kept there.
    lazy var assistantFacts: AssistantFacts? = profile.isPrivate ? nil : AssistantFacts(database: database, settings: modelSettings)
    lazy var conversationLog = Pipeline.signposter.withIntervalSignpost("convlog.load") { ConversationLog(database: database) }
    /// Nil in a private window: nothing is watched there.
    lazy var pageWatches: PageWatchCenter? = profile.isPrivate ? nil : PageWatchCenter.live(for: self)
    /// Nil in a private window, which has no spaces.
    var spaces: SpaceStore? {
        SpaceStore.shared(for: profile)
    }
    lazy var extensions = ExtensionManager(profile: profile, dataStore: dataStore)

    private var browsers = NSHashTable<BrowserModel>.weakObjects()
    /// The tabs whose website settings a change in this window can affect.
    func tabs(sharingSitePermissionsWith browser: BrowserModel) -> [BrowserTab] {
        browser.tabs + browsers.allObjects.filter { $0 !== browser && $0.sitePermissions === browser.sitePermissions }.flatMap(\.tabs)
    }
    /// The tabs of this profile's windows.
    var allTabs: [BrowserTab] {
        browsers.allObjects.flatMap(\.tabs)
    }
    /// The tabs of this profile's windows whose page is open on Chromium (`ChromiumRuntime.mirrorSiteAnswers`).
    var chromiumTabs: [BrowserTab] {
        allTabs.filter { $0.liveView?.chromium != nil }
    }
    private(set) var privateSessionEnded = false

    init(profile: Profile, settingsOwner: Profile? = nil) {
        self.profile = profile
        database = Pipeline.signposter.withIntervalSignpost("db.open") { profile.makeDatabase() }
        dataStore = profile.makeDataStore()
        let owner = profile.isPrivate ? (settingsOwner ?? .original()) : profile
        let profileDefaults = ProfileSettingsStore.defaults(for: owner)
        let defaults = profile.isPrivate
            ? InMemoryUserDefaults(inheriting: profileDefaults)
            : profileDefaults
        modelSettings = LLMSettings(defaults: defaults)
        actionPolicy = AgentActionPolicy(storage: profile.isPrivate ? SessionAgentGrantStorage() : defaults)
        settings = BrowserSettings(sessionDefaults: defaults, application: .application)
        sitePermissions = SitePermissions(storageURL: profile.permissionsFile, persists: !profile.isPrivate)
        pageZoom = PageZoomStore(file: profile.zoomFile, persists: !profile.isPrivate)
        contentBlocker = ContentBlocker(
            defaults: defaults, settings: settings, persists: !profile.isPrivate, scope: profile.id.uuidString
        )
        favicons = FaviconLoader(cacheDirectory: FaviconLoader.cacheDirectory(for: owner))
        favicons.persistsToDisk = !profile.isPrivate
        if profile.isPrivate {
            favicons.schemeOverride = .dark
        }
        webViewPool = WebViewPool(dataStore: dataStore, settings: settings, contentBlocker: contentBlocker)
        settings.onContentBlockingChanged = { [weak contentBlocker] in contentBlocker?.refresh() }
        sitePermissions.onEngineChanged = { [weak self] origin in
            guard let self, !self.privateSessionEnded else { return }
            for browser in self.browsers.allObjects
            where browser.context === self && browser.sitePermissions === self.sitePermissions
                && browser.sessionClosedAt == nil {
                Task { @MainActor [weak browser, weak self] in
                    guard let browser, let self, !self.privateSessionEnded,
                          browser.context === self, browser.sitePermissions === self.sitePermissions,
                          browser.sessionClosedAt == nil
                    else { return }
                    await browser.applyStoredEngine(to: origin)
                }
            }
        }
        sitePermissions.onCaptureChanged = { [weak self] origins in
            guard let self else { return }
            ChromiumRuntime.shared.mirrorCapture(origins, in: self)
        }
        sitePermissions.onAssistantAccessChanged = { [weak self] in
            guard let self else { return }
            for browser in self.browsers.allObjects where browser.context === self && browser.sitePermissions === self.sitePermissions {
                for tab in browser.tabs {
                    tab.assistantAccess.onPolicyChanged?()
                }
            }
        }
    }

    /// Withdraw requests made with the previous Space choice before another view can use their answer.
    func spaceVaultChanged() {
        // Even editing a background Space can change the scope shared by unplaced tabs.
        for browser in browsers.allObjects where browser.context === self {
            browser.refreshVaultScopes()
        }
    }

    /// Browsing profiles can reference a different profile's vault, so notify all open browsers.
    static func vaultMembershipChanged() {
        for context in persistent.values {
            context.spaceVaultChanged()
        }
    }

    func register(_ browser: BrowserModel) {
        guard !privateSessionEnded, browser.context === self else { return }
        browsers.add(browser)
    }

    func unregister(_ browser: BrowserModel) {
        browsers.remove(browser)
    }

    func isRegistered(_ browser: BrowserModel) -> Bool {
        !privateSessionEnded && browser.context === self && browsers.contains(browser)
    }

    func endPrivateSession() async {
        guard profile.isPrivate, !privateSessionEnded else { return }
        privateSessionEnded = true
        downloads.forgetPrivateDownloads()
        extensions.stop()
        actionPolicy.revokeAll()
        await contentBlocker.endPrivateSession()
        favicons.forgetSessionOnlyIcons()
        pageZoom.forgetSessionLevels()
        await ChromiumRuntime.shared.releaseContext(contextID: contextID, memoryOnly: true)
        await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }
}
