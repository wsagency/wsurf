// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import Foundation
import Observation
import os
import SwiftUI
import WSurfVault

nonisolated enum WebPermission: String, Codable, CaseIterable, Sendable {
    case location
    case camera
    case microphone
    case notifications

    var label: LocalizedStringResource {
        switch self {
        case .location:
            "Location"
        case .camera:
            "Camera"
        case .microphone:
            "Microphone"
        case .notifications:
            "Notifications"
        }
    }

    var sentenceName: LocalizedStringResource {
        switch self {
        case .location:
            "location"
        case .camera:
            "camera"
        case .microphone:
            "microphone"
        case .notifications:
            "notifications"
        }
    }

    var symbol: String {
        switch self {
        case .location:
            "location.fill"
        case .camera:
            "video.fill"
        case .microphone:
            "mic.fill"
        case .notifications:
            "bell.fill"
        }
    }

    @MainActor
    var liveTint: Color {
        switch self {
        case .camera:
            .green
        case .microphone:
            .orange
        case .location, .notifications:
            Theme.accent
        }
    }

    var slashedSymbol: String {
        switch self {
        case .location:
            "location.slash.fill"
        case .camera:
            "video.slash.fill"
        case .microphone:
            "mic.slash.fill"
        case .notifications:
            "bell.slash.fill"
        }
    }
}

nonisolated enum PermissionPolicy: String, Codable, Sendable {
    case ask
    case allow
    case deny

    var label: LocalizedStringResource {
        switch self {
        case .ask:
            "Ask"
        case .allow:
            "Always Allow"
        case .deny:
            "Deny"
        }
    }
}

nonisolated enum PopupPolicy: String, Codable, CaseIterable, Sendable {
    case blockAndNotify
    case block
    case allow

    var label: LocalizedStringResource {
        switch self {
        case .blockAndNotify:
            "Block and Notify"
        case .block:
            "Block"
        case .allow:
            "Allow"
        }
    }

    var caption: LocalizedStringResource {
        switch self {
        case .blockAndNotify:
            "A blocked pop-up appears in the toolbar so you can open it."
        case .block:
            "Pop-ups never open."
        case .allow:
            "A website may open pop-ups by itself."
        }
    }

    var blocks: Bool {
        self != .allow
    }
}

nonisolated enum AssistantAccessPolicy: String, Codable, CaseIterable, Sendable {
    case ask
    case readOnly
    case control
    case deny

    var label: LocalizedStringResource {
        switch self {
        case .ask:
            "Ask"
        case .readOnly:
            "Read Only"
        case .control:
            "Allow Control"
        case .deny:
            "No Access"
        }
    }

    /// What the default can be set to. No Access is a choice for one website, not for all of them.
    nonisolated static let defaultChoices: [AssistantAccessPolicy] = [.ask, .readOnly, .control]

    /// The menu item that drops a website's own choice, naming what the website then follows.
    nonisolated static func followsDefaultLabel(_ defaultPolicy: AssistantAccessPolicy) -> String {
        String(localized: "Default (\(String(localized: defaultPolicy.label)))")
    }

    /// The Settings caption for each level of the default.
    nonisolated var defaultCaption: LocalizedStringResource {
        switch self {
        case .ask, .deny:
            "The assistant asks before it reads or uses each website."
        case .readOnly:
            "The assistant reads websites without asking. It asks before it clicks, types, or submits on a website."
        case .control:
            "The assistant reads and uses websites without asking. It still asks before purchases, payments, sending, deleting, and signing in, and on pages with password or payment fields."
        }
    }
}

@MainActor
@Observable
final class SitePermissions {

    /// Pending proposals are device-local. Only the effective records below grant website access.
    nonisolated struct SyncGrant: Codable, Equatable, Sendable {
        let account: String
        let value: String?
        var dismissed: Bool?
        var inheritedAccess: AssistantAccessPolicy?
    }

    private(set) var pendingSyncGrants: [String: SyncGrant] = [:]

    func setSyncGrant(_ grant: SyncGrant?, for key: String) {
        guard canEdit else { return }
        guard pendingSyncGrants[key] != grant else { return }
        pendingSyncGrants[key] = grant
        scheduleSave()
    }

    /// Disable live proposals immediately. Retry from disk even when a previous attempt already cleared memory.
    func discardSyncGrants() throws {
        pendingSyncGrants.removeAll()
        try writes?.withFile { url in
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch CocoaError.fileReadNoSuchFile {
                return
            }
            guard var fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            guard fields.removeValue(forKey: "pendingSyncGrants") != nil else { return }
            try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]).write(to: url, options: .atomic)
        }
    }

    private(set) var records: [String: [WebPermission: PermissionPolicy]] = [:]

    private(set) var defaults: [WebPermission: PermissionPolicy] = [:]

    private(set) var assistantRecords: [String: AssistantAccessPolicy] = [:]

    /// What the assistant may do on a website that has no record of its own: Ask, Read Only or Allow Control. It is
    /// never No Access, and the tabs of a private window never use it (`TabAssistantAccessCenter`).
    private(set) var assistantDefault: AssistantAccessPolicy = .ask

    /// Whether the assistant may close an ordinary tab without asking. It counts only under the Allow Control default
    /// (`allowsClosingTabsWithoutAsking`), and a private window never has it.
    private(set) var assistantTabClosing: AssistantTabClosing = .ask

    private var keptActiveOriginSet: Set<String> = []
    private(set) var keptActiveOrigins: [String] = []

    private var noAutomaticPictureOriginSet: Set<String> = []
    private(set) var noAutomaticPictureOrigins: [String] = []

    private(set) var autoplayRecords: [String: AutoplayPolicy] = [:]

    private(set) var popupRecords: [String: PopupPolicy] = [:]

    private(set) var externalAppRecords: [String: [ExternalAppPermission]] = [:]

    /// Raw engine identifiers kept per canonical HTTP(S) origin.
    /// Explicit `.webKit` choices are stored alongside `.chromium` so they override inherited link engines;
    /// missing entries represent unconfigured sites that fall back to the inherited or WebKit default.
    private(set) var engineRecords: [String: String] = [:]
    var engineOrigins: [String] {
        engineRecords.keys.sorted()
    }
    func hasEngineSetting(for origin: String) -> Bool {
        let key = normalizeEngineOrigin(origin)
        return !key.isEmpty && engineRecords[key] != nil
    }
    var onEngineChanged: ((String) -> Void)?

    private let persists: Bool
    private let writes: QueuedJSONFile?
    @ObservationIgnored private var alreadySaved = false

    init(storageURL: URL, persists: Bool = true) {
        self.persists = persists
        writes = persists ? QueuedJSONFile(storageURL, sortedKeys: true) : nil
        try? loadIfNeeded()
    }

    func loadIfNeeded() throws {
        try writes?.readIfNeeded(Snapshot.self, apply: load)
    }

    private var canEdit: Bool {
        do {
            try loadIfNeeded()
            return true
        } catch {
            Pipeline.log.error("Could not read the website permissions file before changing a setting")
            return false
        }
    }

    func prepareForSync() throws {
        try loadIfNeeded()
        try writes?.flushPending(snapshot())
    }

    private init(staging source: SitePermissions) {
        persists = source.persists
        writes = nil
        load(source.snapshot())
    }

    /// Validate and persist the proposed state before the normal setters publish it to live tabs.
    func applyDurably(_ edit: (SitePermissions) -> Void) throws {
        guard let writes else { throw CocoaError(.fileWriteNoPermission) }
        try loadIfNeeded()
        let draft = SitePermissions(staging: self)
        edit(draft)
        try writes.saveNow(draft.snapshot())
        alreadySaved = true
        defer { alreadySaved = false }
        edit(self)
    }

    // MARK: - Reading

    func policy(for origin: String, _ permission: WebPermission) -> PermissionPolicy {
        if let stored = records[normalize(origin)]?[permission] {
            return stored
        }
        return defaults[permission] ?? .ask
    }

    func recordedPermissions(for origin: String) -> [WebPermission: PermissionPolicy] {
        records[normalize(origin)] ?? [:]
    }

    func origins(for permission: WebPermission) -> [String] {
        records.compactMap { origin, policies in
            policies[permission] != nil ? origin : nil
        }
        .sorted()
    }

    func defaultPolicy(for permission: WebPermission) -> PermissionPolicy {
        defaults[permission] ?? .ask
    }

    /// The website's own choice, including an explicit Ask. `nil` means it follows the default. One choice covers the
    /// whole website (`site(for:)`), so a subdomain answers with the record of the site it belongs to.
    func assistantRecord(for origin: String) -> AssistantAccessPolicy? {
        assistantRecords[Self.site(for: normalize(origin))]
    }

    func assistantAccess(for origin: String) -> AssistantAccessPolicy {
        assistantRecord(for: origin) ?? assistantDefault
    }

    /// True only for the Allow Control default with "Allow closing tabs". Pinned tabs and tabs the agent opened itself are
    /// handled by the caller; this answers for every other tab.
    var allowsClosingTabsWithoutAsking: Bool {
        assistantDefault == .control && assistantTabClosing == .allow
    }

    var assistantOrigins: [String] {
        assistantRecords.keys.sorted()
    }

    func keepsActive(_ origin: String) -> Bool {
        keptActiveOriginSet.contains(normalize(origin))
    }

    func allowsAutomaticPicture(_ origin: String) -> Bool {
        !noAutomaticPictureOriginSet.contains(normalize(origin))
    }

    func autoplay(for origin: String) -> AutoplayPolicy? {
        autoplayRecords[normalize(origin)]
    }

    func popups(for origin: String) -> PopupPolicy? {
        popupRecords[normalize(origin)]
    }
    /// Google sign-in requires WebKit. A site that starts its own session before redirecting there (OpenAI) needs no entry:
    /// the flow's cookies follow the tab to WebKit (`SignInCookieHandoff.copy`) and its session comes back (`mirror`).
    nonisolated private static let builtInWebKitOnlyOrigins: Set<String> = {
        // Experiment, to go once measured: `defaults write io.wsagency.wsurf experiment.chromiumSignIn -bool YES` (or the launch
        // argument `-experiment.chromiumSignIn YES`) lifts the rule from the next launch, to see whether Google still refuses
        // sign-in in embedded Chromium. Read once: every use of the rule sees the same answer for the whole launch.
        UserDefaults.standard.bool(forKey: chromiumSignInKey) ? [] : ["https://accounts.google.com"]
    }()

    nonisolated static let chromiumSignInKey = "experiment.chromiumSignIn"

    /// Sign-in hosts whose engine choice stays on this Mac. Versions up to 0.2.6 refuse a Chromium choice for them and then stop
    /// reading the website settings they share, so a choice made here must never reach them.
    nonisolated static let unsharedEngineOrigins: Set<String> = ["https://accounts.google.com", "https://auth.openai.com"]

    #if DEBUG
    /// A loopback origin a test adds so a local fixture plays the sign-in provider; the real providers are never loaded in tests.
    nonisolated private static let testWebKitOnlyOrigins = OSAllocatedUnfairLock(initialState: Set<String>())

    nonisolated private static let builtInWebKitOnlySites: Set<String> = Set(builtInWebKitOnlyOrigins.map(site(for:)))

    nonisolated static var webKitOnlyOrigins: Set<String> {
        let added = testWebKitOnlyOrigins.withLock { $0 }
        return added.isEmpty ? builtInWebKitOnlyOrigins : builtInWebKitOnlyOrigins.union(added)
    }

    nonisolated static var webKitOnlySites: Set<String> {
        let added = testWebKitOnlyOrigins.withLock { $0 }
        return added.isEmpty ? builtInWebKitOnlySites : builtInWebKitOnlySites.union(added.map(site(for:)))
    }

    /// Runs `body` with `origin` treated as a WebKit-only sign-in provider.
    static func withWebKitOnlyOriginForTesting<T>(_ origin: String, _ body: () async throws -> T) async rethrows -> T {
        testWebKitOnlyOrigins.withLock { _ = $0.insert(origin) }
        defer { testWebKitOnlyOrigins.withLock { _ = $0.remove(origin) } }
        return try await body()
    }
    #else
    nonisolated static let webKitOnlyOrigins: Set<String> = builtInWebKitOnlyOrigins

    /// Websites whose sign-in runs only in WebKit. A WebKit page on one of these sites
    /// holds a session Chromium cannot share even without a fresh sign-in redirect in the tab.
    nonisolated static let webKitOnlySites: Set<String> = Set(webKitOnlyOrigins.map(site(for:)))
    #endif

    /// Returns the explicitly stored engine for `origin` (or `.webKit` for WebKit-only sign-in origins),
    /// or `nil` when no website-specific engine override is stored.
    func storedEngine(for origin: String) -> BrowserEngine? {
        let key = normalizeEngineOrigin(origin)
        guard !key.isEmpty else { return nil }
        if Self.webKitOnlyOrigins.contains(key) {
            return .webKit
        }
        return engineRecords[key].flatMap(BrowserEngine.init(rawValue:))
    }

    func engine(for origin: String) -> BrowserEngine {
        storedEngine(for: origin) ?? .webKit
    }

    func setEngine(_ engine: BrowserEngine, for origin: String) {
        guard canEdit else { return }
        let key = normalizeEngineOrigin(origin)
        // A WebKit-only site takes no Chromium choice; WebKit clears a record left from before.
        guard !key.isEmpty, engine == .webKit || !Self.webKitOnlyOrigins.contains(key) else { return }
        if Self.webKitOnlyOrigins.contains(key) {
            engineRecords[key] = nil
        } else {
            engineRecords[key] = engine.rawValue
        }
        scheduleSave()
        onEngineChanged?(key)
    }

    /// Removes any saved engine override for `origin` so it returns to default unconfigured routing.
    func clearEngine(for origin: String) {
        guard canEdit else { return }
        let key = normalizeEngineOrigin(origin)
        guard !key.isEmpty else { return }
        engineRecords[key] = nil
        scheduleSave()
        onEngineChanged?(key)
    }
    private func normalizeEngineOrigin(_ origin: String) -> String {
        guard let url = URL(string: origin),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return "" }
        return normalize(Self.origin(for: url))
    }

    var autoplayOrigins: [String] {
        autoplayRecords.keys.sorted()
    }

    var popupOrigins: [String] {
        popupRecords.keys.sorted()
    }

    func externalApps(for origin: String) -> [ExternalAppPermission] {
        externalAppRecords[Self.webOrigin(for: URL(string: origin))] ?? []
    }

    func allowExternalApp(_ app: ExternalAppPermission, for origin: String) {
        guard canEdit else { return }
        let origin = Self.webOrigin(for: URL(string: origin))
        guard !origin.isEmpty, !app.scheme.isEmpty, !app.bundleIdentifier.isEmpty else { return }
        var apps = externalAppRecords[origin] ?? []
        apps.removeAll { $0.id == app.id }
        apps.append(app)
        externalAppRecords[origin] = apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        scheduleSave()
    }

    func removeExternalApp(_ app: ExternalAppPermission, for origin: String) {
        guard canEdit else { return }
        let origin = Self.webOrigin(for: URL(string: origin))
        externalAppRecords[origin]?.removeAll { $0.id == app.id }
        if externalAppRecords[origin]?.isEmpty == true {
            externalAppRecords[origin] = nil
        }
        scheduleSave()
    }

    func removeExternalApps(for origin: String) {
        guard canEdit else { return }
        externalAppRecords[Self.webOrigin(for: URL(string: origin))] = nil
        scheduleSave()
    }

    // MARK: - Writing

    func set(_ policy: PermissionPolicy, for origin: String, _ permission: WebPermission) {
        guard canEdit else { return }
        let origin = normalize(origin)
        guard !origin.isEmpty else { return }
        pendingSyncGrants["\(permission.rawValue)|\(origin)"] = nil
        if policy == .ask {
            records[origin]?[permission] = nil
            if records[origin]?.isEmpty == true {
                records[origin] = nil
            }
        } else {
            records[origin, default: [:]][permission] = policy
        }
        scheduleSave()
        if permission == .camera || permission == .microphone {
            onCaptureChanged?([origin])
        }
    }

    /// Fired with the origins whose camera or microphone record changed, so Chromium's own permission state follows
    /// (`ChromiumRuntime.mirrorCapture`). ponytail: a changed default is not sent; it can only add or drop a Deny, never an
    /// Allow, and every page reads it at its next navigation.
    var onCaptureChanged: (([String]) -> Void)?

    func setDefault(_ policy: PermissionPolicy, for permission: WebPermission) {
        guard canEdit else { return }
        defaults[permission] = policy == .deny ? .deny :
            nil
        scheduleSave()
    }

    func removeAll(for permission: WebPermission) {
        guard canEdit else { return }
        pendingSyncGrants = pendingSyncGrants.filter { !$0.key.hasPrefix(permission.rawValue + "|") }
        let origins = self.origins(for: permission)
        for origin in records.keys {
            records[origin]?[permission] = nil
            if records[origin]?.isEmpty == true {
                records[origin] = nil
            }
        }
        scheduleSave()
        if permission == .camera || permission == .microphone {
            onCaptureChanged?(origins)
        }
    }

    /// Fired after any change to the stored Assistant Access records, whoever made it (a tab's own prompt answer, or
    /// Settings > Websites), so every tab's live assistant state is re-evaluated against the store.
    var onAssistantAccessChanged: (() -> Void)?

    /// `nil` removes the record, so the website follows the default again. Ask is a record like any other. The record is
    /// kept for the whole website the origin belongs to.
    func setAssistantAccess(_ policy: AssistantAccessPolicy?, for origin: String) {
        guard canEdit else { return }
        let origin = Self.site(for: normalize(origin))
        guard !origin.isEmpty else { return }
        pendingSyncGrants["assistant|\(origin)"] = nil
        assistantRecords[origin] = policy
        scheduleSave()
        onAssistantAccessChanged?()
    }

    /// No Access is a choice for one website, never for all of them: it is stored as Ask. A store that does not
    /// persist (a private window) has no default.
    func setAssistantDefault(_ policy: AssistantAccessPolicy) {
        guard canEdit else { return }
        guard persists else { return }
        let next = policy == .deny ? AssistantAccessPolicy.ask : policy
        let hadProposal = pendingSyncGrants.removeValue(forKey: "default|assistant") != nil
        guard next != assistantDefault || hadProposal else { return }
        assistantDefault = next
        // A reset inherits this default. Invalidate an approval still showing the earlier permission level.
        for (key, grant) in pendingSyncGrants where key.hasPrefix("assistant|") && grant.value == nil {
            pendingSyncGrants[key]?.inheritedAccess = next
        }
        scheduleSave()
        onAssistantAccessChanged?()
    }

    /// A store that does not persist (a private window) always asks.
    func setAssistantTabClosing(_ setting: AssistantTabClosing) {
        guard canEdit else { return }
        guard persists, setting != assistantTabClosing else { return }
        assistantTabClosing = setting
        scheduleSave()
    }

    func removeAllAssistantAccess() {
        guard canEdit else { return }
        pendingSyncGrants = pendingSyncGrants.filter { !$0.key.hasPrefix("assistant|") }
        assistantRecords = [:]
        scheduleSave()
        onAssistantAccessChanged?()
    }

    func setKeepsActive(_ keepsActive: Bool, for origin: String) {
        guard canEdit else { return }
        let origin = normalize(origin)
        guard !origin.isEmpty else { return }
        if keepsActive {
            keptActiveOriginSet.insert(origin)
        } else {
            keptActiveOriginSet.remove(origin)
        }
        keptActiveOrigins = keptActiveOriginSet.sorted()
        scheduleSave()
    }

    func setAllowsAutomaticPicture(_ allows: Bool, for origin: String) {
        guard canEdit else { return }
        let origin = normalize(origin)
        guard !origin.isEmpty else { return }
        if allows {
            noAutomaticPictureOriginSet.remove(origin)
        } else {
            noAutomaticPictureOriginSet.insert(origin)
        }
        noAutomaticPictureOrigins = noAutomaticPictureOriginSet.sorted()
        scheduleSave()
    }

    func setAutoplay(_ policy: AutoplayPolicy?, for origin: String) {
        guard canEdit else { return }
        let origin = normalize(origin)
        guard !origin.isEmpty else { return }
        autoplayRecords[origin] = policy
        scheduleSave()
    }

    func setPopups(_ policy: PopupPolicy?, for origin: String) {
        guard canEdit else { return }
        let origin = normalize(origin)
        guard !origin.isEmpty else { return }
        popupRecords[origin] = policy
        scheduleSave()
    }

    func removeEverything() {
        guard canEdit else { return }
        pendingSyncGrants = [:]
        let origins = Array(records.keys)
        records = [:]
        assistantRecords = [:]
        autoplayRecords = [:]
        popupRecords = [:]
        engineRecords = [:]
        externalAppRecords = [:]
        keptActiveOriginSet = []
        keptActiveOrigins = []
        noAutomaticPictureOriginSet = []
        noAutomaticPictureOrigins = []
        scheduleSave()
        onAssistantAccessChanged?()
        onCaptureChanged?(origins)
    }

    func waitForPendingSave() async {
        await writes?.waitForPendingSave()
    }

    // MARK: - What counts as one site

    nonisolated static func origin(for url: URL?) -> String {
        guard let url, let scheme = url.scheme?.lowercased(),
              var host = url.host()?.lowercased(), !host.isEmpty
        else { return "" }
        if host.hasSuffix(".") {
            host.removeLast()
        }
        if host.contains(":") {
            host = "[\(host)]"
        }
        guard let port = url.port, port != defaultPort(for: scheme) else {
            return "\(scheme)://\(host)"
        }
        return "\(scheme)://\(host):\(port)"
    }

    /// The website an origin belongs to: its registrable domain under the public suffix list, with the origin's scheme and
    /// port. A host the list cannot reduce keeps its own origin: an IP address, `localhost`, or a name that is itself a
    /// suffix. Names under a private-section suffix such as `github.io` stay separate sites.
    nonisolated static func site(for origin: String) -> String {
        guard let components = URLComponents(string: origin), let scheme = components.scheme,
              let host = components.host, let domain = RelyingPartyPolicy.registrableDomain(of: host)
        else { return origin }
        return components.port.map { "\(scheme)://\(domain):\($0)" } ?? "\(scheme)://\(domain)"
    }

    /// Whether a record for `origin` covers more as a site record than it did for the origin: its host has a registrable
    /// domain, so the site also takes in its subdomains.
    private nonisolated static func widensToSite(_ origin: String) -> Bool {
        URLComponents(string: origin)?.host.flatMap(RelyingPartyPolicy.registrableDomain(of:)) != nil
    }

    /// The stricter of two choices for one website: No Access, then Ask (a stored choice that holds against a more open
    /// default), then Read Only, then Allow Control.
    nonisolated static func stricter(_ first: AssistantAccessPolicy, _ second: AssistantAccessPolicy) -> AssistantAccessPolicy {
        func openness(_ policy: AssistantAccessPolicy) -> Int {
            switch policy {
            case .deny:
                0
            case .ask:
                1
            case .readOnly:
                2
            case .control:
                3
            }
        }
        return openness(first) <= openness(second) ? first : second
    }

    nonisolated static func webOrigin(for url: URL?) -> String {
        guard let scheme = url?.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return "" }
        return origin(for: url)
    }

    private nonisolated static func defaultPort(for scheme: String) -> Int? {
        switch scheme {
        case "https", "wss":
            443
        case "http", "ws":
            80
        default:
            nil
        }
    }

    nonisolated static func isPotentiallyTrustworthy(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "https" || scheme == "wss" || scheme == "file" {
            return true
        }
        guard let host = url.host()?.lowercased() else { return false }
        return host == "localhost" || host.hasSuffix(".localhost")
            || host == "::1" || host.hasPrefix("127.")
    }

    nonisolated static func displayName(for origin: String) -> String {
        let prefix = "https://"
        guard origin.hasPrefix(prefix) else { return origin }
        let rest = origin.dropFirst(prefix.count)
        return rest.contains(":") ? origin : String(rest)
    }

    nonisolated func normalize(_ origin: String) -> String {
        if origin.contains("://") {
            return Self.origin(for: URL(string: origin))
        }
        var host = origin.lowercased()
        if host.hasSuffix(".") {
            host.removeLast()
        }
        return host.isEmpty ? "" : "https://\(host)"
    }

    // MARK: - Persistence

    private nonisolated struct Snapshot: Codable, Sendable {
        var pendingSyncGrants: [String: SyncGrant]?
        var records: [String: [WebPermission: PermissionPolicy]] = [:]
        var defaults: [WebPermission: PermissionPolicy] = [:]
        var assistantAccess: [String: AssistantAccessPolicy] = [:]
        /// True once `assistantAccess` is keyed by website (`site(for:)`). Files from before have per-origin records.
        var assistantAccessBySite: Bool?
        /// Absent for Ask, so a file nobody changed stays as it was and older builds ignore the key.
        var assistantDefault: AssistantAccessPolicy?
        /// Absent for Ask to close tabs, for the same reason.
        var assistantTabClosing: AssistantTabClosing?
        var keptActive: Set<String> = []
        var noAutomaticPicture: Set<String> = []
        var autoplay: [String: AutoplayPolicy] = [:]
        var popups: [String: PopupPolicy] = [:]
        var engines: [String: String] = [:]
        var externalApps: [String: [ExternalAppPermission]] = [:]

        init(
            records: [String: [WebPermission: PermissionPolicy]],
            defaults:
                [WebPermission: PermissionPolicy],
            assistantAccess: [String: AssistantAccessPolicy],
            assistantAccessBySite: Bool?,
            assistantDefault: AssistantAccessPolicy?,
            assistantTabClosing: AssistantTabClosing?,
            keptActive: Set<String>,
            noAutomaticPicture: Set<String>,
            autoplay: [String: AutoplayPolicy],
            popups: [String: PopupPolicy],
            engines: [String: String],
            externalApps: [String: [ExternalAppPermission]]
        ) {
            self.records = records
            self.defaults = defaults
            self.assistantAccess = assistantAccess
            self.assistantAccessBySite = assistantAccessBySite
            self.assistantDefault = assistantDefault
            self.assistantTabClosing = assistantTabClosing
            self.keptActive = keptActive
            self.noAutomaticPicture = noAutomaticPicture
            self.autoplay = autoplay
            self.popups = popups
            self.engines = engines
            self.externalApps = externalApps
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            pendingSyncGrants = try values.decodeIfPresent([String: SyncGrant].self, forKey: .pendingSyncGrants)
            records = try values.decodeIfPresent(
                [String: [WebPermission: PermissionPolicy]].self,
                forKey: .records
            ) ?? [:]
            defaults = try values.decodeIfPresent(
                [WebPermission: PermissionPolicy].self,
                forKey: .defaults
            ) ?? [:]
            assistantAccess = try values.decodeIfPresent(
                [String: AssistantAccessPolicy].self,
                forKey: .assistantAccess
            ) ?? [:]
            assistantAccessBySite = try? values.decodeIfPresent(Bool.self, forKey: .assistantAccessBySite)
            assistantDefault = try? values.decodeIfPresent(AssistantAccessPolicy.self, forKey: .assistantDefault)
            assistantTabClosing = try? values.decodeIfPresent(AssistantTabClosing.self, forKey: .assistantTabClosing)
            keptActive = try values.decodeIfPresent(
                Set<String>.self,
                forKey: .keptActive
            ) ?? []
            noAutomaticPicture = try values.decodeIfPresent(
                Set<String>.self,
                forKey: .noAutomaticPicture
            ) ?? []
            autoplay = try values.decodeIfPresent(
                [String: AutoplayPolicy].self,
                forKey: .autoplay
            ) ?? [:]
            popups = try values.decodeIfPresent(
                [String: PopupPolicy].self,
                forKey: .popups
            ) ?? [:]
            engines = try values.decodeIfPresent(
                [String: String].self,
                forKey: .engines
            ) ?? [:]
            externalApps = try values.decodeIfPresent(
                [String: [ExternalAppPermission]].self,
                forKey: .externalApps
            ) ?? [:]
        }
    }

    nonisolated static func changedSiteCount(in file: URL) -> Int {
        guard let data = try? Data(contentsOf: file),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data)
        else { return 0 }
        return Set(snapshot.records.keys)
            .union(snapshot.assistantAccess.keys)
            .union(snapshot.autoplay.keys)
            .union(snapshot.popups.keys)
            .union(snapshot.engines.keys)
            .union(snapshot.externalApps.keys)
            .count
    }

    private func scheduleSave() {
        guard let writes else { return }
        if !alreadySaved {
            writes.schedule(snapshot())
        }
        // The setter can notify tabs which make another, independent edit.
        alreadySaved = false
        MacSettingsChange.post(self)
    }

    private func snapshot() -> Snapshot {
        var snapshot = Snapshot(
            records: records,
            defaults:
                defaults,
            assistantAccess: assistantRecords,
            assistantAccessBySite: true,
            assistantDefault: assistantDefault == .ask ? nil : assistantDefault,
            assistantTabClosing: assistantTabClosing == .ask ? nil : assistantTabClosing,
            keptActive: keptActiveOriginSet,
            noAutomaticPicture: noAutomaticPictureOriginSet,
            autoplay: autoplayRecords,
            popups: popupRecords,
            engines: engineRecords,
            externalApps: externalAppRecords
        )
        snapshot.pendingSyncGrants = pendingSyncGrants.isEmpty ? nil : pendingSyncGrants
        return snapshot
    }

    private func load(_ snapshot: Snapshot) {
        pendingSyncGrants = snapshot.pendingSyncGrants ?? [:]
        for (key, policies) in snapshot.records {
            let origin = normalize(key)
            guard !origin.isEmpty else { continue }
            records[origin, default: [:]].merge(policies) { existing, _ in existing }
        }
        defaults = snapshot.defaults
        // Records from before access covered whole websites were kept per origin. They fold into their website, the
        // stricter winning, and only No Access and Ask carry over: an old Read Only or Allow Control on one origin would
        // otherwise cover every page of the site, so the person is asked again for the site. A host the suffix list cannot
        // reduce (an address, localhost) covers no more than before and keeps its record.
        let bySite = snapshot.assistantAccessBySite == true
        for (key, policy) in snapshot.assistantAccess {
            let origin = normalize(key)
            let site = Self.site(for: origin)
            guard !site.isEmpty else { continue }
            if !bySite, policy == .readOnly || policy == .control, Self.widensToSite(origin) {
                continue
            }
            assistantRecords[site] = assistantRecords[site].map { Self.stricter($0, policy) } ?? policy
        }
        if let stored = snapshot.assistantDefault, stored != .deny {
            assistantDefault = stored
        }
        assistantTabClosing = snapshot.assistantTabClosing ?? .ask
        for key in snapshot.keptActive {
            let origin = normalize(key)
            if !origin.isEmpty {
                keptActiveOriginSet.insert(origin)
            }
        }
        keptActiveOrigins = keptActiveOriginSet.sorted()
        for key in snapshot.noAutomaticPicture {
            let origin = normalize(key)
            if !origin.isEmpty {
                noAutomaticPictureOriginSet.insert(origin)
            }
        }
        noAutomaticPictureOrigins = noAutomaticPictureOriginSet.sorted()
        for (key, policy) in snapshot.autoplay {
            let origin = normalize(key)
            if !origin.isEmpty, autoplayRecords[origin] == nil {
                autoplayRecords[origin] = policy
            }
        }
        for (key, policy) in snapshot.popups {
            let origin = normalize(key)
            if !origin.isEmpty, popupRecords[origin] == nil {
                popupRecords[origin] = policy
            }
        }
        for (key, rawEngine) in snapshot.engines {
            let origin = normalizeEngineOrigin(key)
            guard !origin.isEmpty,
                  !Self.webKitOnlyOrigins.contains(origin),
                  BrowserEngine(rawValue: rawEngine) != nil else { continue }
            engineRecords[origin] = rawEngine
        }
        for (key, apps) in snapshot.externalApps {
            let origin = Self.webOrigin(for: URL(string: key))
            guard !origin.isEmpty else { continue }
            let valid = apps.filter { !$0.scheme.isEmpty && !$0.bundleIdentifier.isEmpty }
            if !valid.isEmpty {
                externalAppRecords[origin] = valid
            }
        }
    }
}
