// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import Foundation
import Testing

@testable import WSurf

private func temporaryStore() -> SitePermissions {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("SitePermissionsTests-\(UUID().uuidString).json")
    return SitePermissions(storageURL: url)
}

/// The ledger's rules: ask is the unrecorded default, deny and allow are
/// records, and setting ask again is how a record is forgotten.
struct SitePermissionsStoreTests {
    @Test func engineChoicePersistsPerOriginWithoutReplacingPermissions() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("SiteEngine-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let writer = SitePermissions(storageURL: file)
        writer.set(.allow, for: "https://example.com", .camera)
        writer.setEngine(.chromium, for: "HTTPS://Example.COM.:443")
        await writer.waitForPendingSave()

        let reader = SitePermissions(storageURL: file)
        #expect(reader.engine(for: "https://example.com") == .chromium)
        #expect(reader.policy(for: "https://example.com", .camera) == .allow)
        #expect(reader.engine(for: "http://example.com") == .webKit)
        #expect(reader.engine(for: "https://example.com:8443") == .webKit)
        #expect(temporaryStore().engine(for: "https://example.com") == .webKit)

        reader.setEngine(.webKit, for: "https://example.com")
        await reader.waitForPendingSave()
        let restored = SitePermissions(storageURL: file)
        #expect(restored.engine(for: "https://example.com") == .webKit)
        #expect(restored.storedEngine(for: "https://example.com") == .webKit)
        #expect(restored.policy(for: "https://example.com", .camera) == .allow)

        restored.clearEngine(for: "https://example.com")
        await restored.waitForPendingSave()
        let cleared = SitePermissions(storageURL: file)
        #expect(cleared.storedEngine(for: "https://example.com") == nil)
        #expect(!cleared.hasEngineSetting(for: "https://example.com"))
        #expect(cleared.engine(for: "https://example.com") == .webKit)
        #expect(cleared.policy(for: "https://example.com", .camera) == .allow)
    }

    @Test func googleSignInAlwaysOpensInWebKitAndOtherChoicesStay() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("SiteEngine-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = SitePermissions(storageURL: file)
        store.setEngine(.chromium, for: "https://accounts.google.com")
        store.setEngine(.chromium, for: "https://mail.google.com")
        await store.waitForPendingSave()

        let reader = SitePermissions(storageURL: file)
        #expect(reader.engine(for: "https://accounts.google.com") == .webKit)
        #expect(reader.engine(for: "HTTPS://Accounts.Google.COM.:443") == .webKit)
        #expect(reader.engine(for: "https://mail.google.com") == .chromium)
    }

    @Test func anUnknownSiteGetsAsked() {
        let store = temporaryStore()
        #expect(store.policy(for: "https://example.com", .camera) == .ask)
        #expect(store.assistantAccess(for: "https://example.com") == .ask)
    }

    @Test func answersAreKeptPerSitePerPermission() {
        let store = temporaryStore()
        store.set(.allow, for: "https://meet.example.com", .microphone)
        store.set(.deny, for: "https://meet.example.com", .camera)
        #expect(store.policy(for: "https://meet.example.com", .microphone) == .allow)
        #expect(store.policy(for: "https://meet.example.com", .camera) == .deny)
        #expect(store.policy(for: "https://meet.example.com", .location) == .ask)
        #expect(store.policy(for: "https://other.example.com", .microphone) == .ask)
    }

    @Test func settingAskForgetsTheRecord() {
        let store = temporaryStore()
        store.set(.deny, for: "https://example.com", .location)
        store.set(.ask, for: "https://example.com", .location)
        #expect(store.policy(for: "https://example.com", .location) == .ask)
        #expect(store.origins(for: .location).isEmpty)
    }

    @Test func assistantAccessIsKeptPerOrigin() {
        let store = temporaryStore()
        store.setAssistantAccess(.readOnly, for: "https://example.com")
        store.setAssistantAccess(.control, for: "https://example.com:8443")

        #expect(store.assistantAccess(for: "https://example.com") == .readOnly)
        #expect(store.assistantAccess(for: "http://example.com") == .ask)
        #expect(store.assistantAccess(for: "https://example.com:8443") == .control)
        #expect(store.assistantOrigins == ["https://example.com", "https://example.com:8443"])
    }

    @Test func assistantAccessCoversTheWholeSite() {
        let store = temporaryStore()
        store.setAssistantAccess(.deny, for: "https://www.google.com")

        #expect(store.assistantAccess(for: "https://maps.google.com") == .deny)
        #expect(store.assistantAccess(for: "https://google.com") == .deny)
        #expect(store.assistantRecord(for: "https://google.co.uk") == nil)
        #expect(store.assistantAccess(for: "http://google.com") == .ask)
        #expect(store.assistantOrigins == ["https://google.com"])

        store.setAssistantAccess(nil, for: "https://mail.google.com")
        #expect(store.assistantRecord(for: "https://maps.google.com") == nil)
    }

    /// Names under a private-section suffix belong to different people, so each is its own website.
    @Test func assistantAccessKeepsHostedSitesApart() {
        let store = temporaryStore()
        store.setAssistantAccess(.control, for: "https://alice.github.io")

        #expect(store.assistantAccess(for: "https://docs.alice.github.io") == .control)
        #expect(store.assistantRecord(for: "https://bob.github.io") == nil)
        #expect(store.assistantRecord(for: "https://github.io") == nil)
        #expect(store.assistantRecord(for: "http://127.0.0.1:8080") == nil)
        #expect(store.assistantOrigins == ["https://alice.github.io"])
    }

    /// A file from before access covered whole websites: No Access and Ask fold into their website, the stricter winning.
    /// Read Only and Allow Control on a host with a registrable domain are dropped, so an answer for one origin never becomes
    /// an answer for the whole site; the person is asked again. An address keeps its record, since it covers no more.
    @Test func legacyOriginsFoldOnlyTheirRefusalsIntoTheSite() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SitePermissionsFold-\(UUID().uuidString).json")
        let json = """
            {"assistantDefault":"control","assistantAccess":{\
            "https://maps.google.com":"control","https://www.google.com":"readOnly","https://mail.google.com":"deny",\
            "https://news.ycombinator.com":"control",\
            "https://shop.example.com":"control","https://www.example.com":"ask","https://blog.example.com":"readOnly",\
            "https://alice.github.io":"deny","https://bob.github.io":"control","http://127.0.0.1:8080":"control"}}
            """
        try json.write(to: url, atomically: true, encoding: .utf8)
        let store = SitePermissions(storageURL: url)

        #expect(store.assistantAccess(for: "https://maps.google.com") == .deny)
        #expect(store.assistantRecord(for: "https://ycombinator.com") == nil)
        #expect(store.assistantRecord(for: "https://shop.example.com") == .ask)
        #expect(store.assistantRecord(for: "https://bob.github.io") == nil)
        #expect(store.assistantAccess(for: "https://alice.github.io") == .deny)
        #expect(store.assistantRecord(for: "http://127.0.0.1:8080") == .control)
        #expect(store.assistantOrigins == ["http://127.0.0.1:8080", "https://alice.github.io", "https://example.com", "https://google.com"])
    }

    @Test func aLegacyAllowOnOneSubdomainGivesTheSiteNoAllow() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SitePermissionsLegacyAllow-\(UUID().uuidString).json")
        try #"{"assistantAccess":{"https://a.example.com":"control"}}"#.write(to: url, atomically: true, encoding: .utf8)
        let store = SitePermissions(storageURL: url)

        #expect(store.assistantRecord(for: "https://a.example.com") == nil)
        #expect(store.assistantRecord(for: "https://example.com") == nil)
        #expect(store.assistantOrigins.isEmpty)
    }

    @Test func aLegacyDenyBeatsALegacyAllowOnTheSameSite() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SitePermissionsLegacyDeny-\(UUID().uuidString).json")
        try #"{"assistantAccess":{"https://a.example.com":"control","https://b.example.com":"deny"}}"#
            .write(to: url, atomically: true, encoding: .utf8)
        let store = SitePermissions(storageURL: url)

        #expect(store.assistantAccess(for: "https://a.example.com") == .deny)
        #expect(store.assistantOrigins == ["https://example.com"])
    }

    /// Once saved by site, an Allow Control record is the person's choice for the whole site and survives a relaunch.
    @Test func aSiteRecordSurvivesRelaunch() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SitePermissionsSiteRecord-\(UUID().uuidString).json")
        let writer = SitePermissions(storageURL: url)
        writer.setAssistantAccess(.control, for: "https://a.example.com")
        await writer.waitForPendingSave()

        let reader = SitePermissions(storageURL: url)
        #expect(reader.assistantAccess(for: "https://b.example.com") == .control)
    }

    /// Resetting a subdomain's page in Settings > Websites drops the whole site's Assistant Access, and the confirmation names
    /// the site.
    @Test func resettingASubdomainResetsTheSitesAssistantAccessAndSaysSo() {
        let store = temporaryStore()
        store.setAssistantAccess(.deny, for: "https://www.google.com")

        store.setAssistantAccess(nil, for: "https://maps.google.com")

        #expect(store.assistantRecord(for: "https://google.com") == nil)
        #expect(WebsiteReset.message(for: "https://maps.google.com").hasSuffix("before reading any page on google.com."))
        #expect(WebsiteReset.message(for: "http://127.0.0.1:8080").hasSuffix("any page on http://127.0.0.1:8080."))
    }

    @Test func theStricterChoiceWins() {
        let order: [AssistantAccessPolicy] = [.deny, .ask, .readOnly, .control]
        for (index, stricter) in order.enumerated() {
            for looser in order[index...] {
                #expect(SitePermissions.stricter(stricter, looser) == stricter)
                #expect(SitePermissions.stricter(looser, stricter) == stricter)
            }
        }
    }

    @Test func useDefaultForgetsAssistantAccess() {
        let store = temporaryStore()
        store.setAssistantAccess(.deny, for: "https://example.com")
        store.setAssistantAccess(nil, for: "https://example.com")

        #expect(store.assistantRecord(for: "https://example.com") == nil)
        #expect(store.assistantAccess(for: "https://example.com") == .ask)
        #expect(store.assistantOrigins.isEmpty)
    }

    /// Ask used to be the absence of a record. It is now a choice a website can hold against a more open default.
    @Test func askIsARecordLikeTheOthers() {
        let store = temporaryStore()
        store.setAssistantDefault(.control)
        store.setAssistantAccess(.ask, for: "https://example.com")

        #expect(store.assistantRecord(for: "https://example.com") == .ask)
        #expect(store.assistantAccess(for: "https://example.com") == .ask)
        #expect(store.assistantAccess(for: "https://other.example") == .control)
        #expect(store.assistantOrigins == ["https://example.com"])
    }

    @Test func aWebsiteWithoutARecordFollowsTheDefault() {
        let store = temporaryStore()
        #expect(store.assistantDefault == .ask)

        store.setAssistantDefault(.readOnly)
        #expect(store.assistantAccess(for: "https://example.com") == .readOnly)
        #expect(store.assistantRecord(for: "https://example.com") == nil)
        #expect(store.assistantOrigins.isEmpty)

        store.setAssistantAccess(.control, for: "https://example.com")
        #expect(store.assistantAccess(for: "https://example.com") == .control)
        #expect(store.assistantAccess(for: "https://other.example") == .readOnly)
    }

    @Test func noAccessCannotBeTheDefault() {
        let store = temporaryStore()
        store.setAssistantDefault(.control)
        store.setAssistantDefault(.deny)

        #expect(store.assistantDefault == .ask)
        #expect(!AssistantAccessPolicy.defaultChoices.contains(.deny))
        #expect(AssistantAccessPolicy.defaultChoices == [.ask, .readOnly, .control])
    }

    @Test func changingTheDefaultTellsEveryTabOnceAndOnlyWhenItChanges() {
        let store = temporaryStore()
        var notified = 0
        store.onAssistantAccessChanged = { notified += 1 }

        store.setAssistantDefault(.control)
        store.setAssistantDefault(.control)
        store.setAssistantDefault(.deny)
        store.setAssistantDefault(.deny)

        #expect(notified == 2)
    }

    @Test func aStoreThatDoesNotPersistHasNoDefault() {
        let store = SitePermissions(
            storageURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("SitePermissionsPrivate-\(UUID().uuidString).json"),
            persists: false
        )
        store.setAssistantDefault(.control)

        #expect(store.assistantDefault == .ask)
    }

    @Test func clearingEverythingKeepsTheDefault() {
        let store = temporaryStore()
        store.setAssistantDefault(.readOnly)
        store.setAssistantAccess(.control, for: "https://example.com")

        store.removeEverything()

        #expect(store.assistantOrigins.isEmpty)
        #expect(store.assistantDefault == .readOnly)
    }

    @Test func alwaysActiveIsKeptPerOrigin() {
        let store = temporaryStore()
        store.setKeepsActive(true, for: "https://example.com")
        store.setKeepsActive(true, for: "https://example.com:8443")

        #expect(store.keepsActive("https://example.com"))
        #expect(!store.keepsActive("http://example.com"))
        #expect(store.keptActiveOrigins == ["https://example.com", "https://example.com:8443"])

        store.setKeepsActive(false, for: "https://example.com")
        #expect(!store.keepsActive("https://example.com"))
        #expect(store.keptActiveOrigins == ["https://example.com:8443"])
    }

    @Test func automaticPictureIsAllowedUntilAWebsiteOptsOut() {
        let store = temporaryStore()
        #expect(store.allowsAutomaticPicture("https://example.com"))

        store.setAllowsAutomaticPicture(false, for: "https://example.com")
        #expect(!store.allowsAutomaticPicture("https://example.com"))
        #expect(store.allowsAutomaticPicture("http://example.com"))
        #expect(store.noAutomaticPictureOrigins == ["https://example.com"])

        store.setAllowsAutomaticPicture(true, for: "https://example.com")
        #expect(store.allowsAutomaticPicture("https://example.com"))
        #expect(store.noAutomaticPictureOrigins.isEmpty)
    }

    @Test func hostsCompareCaseInsensitivelyAndIgnoreTheRootDot() {
        let store = temporaryStore()
        store.set(.allow, for: "HTTPS://Example.COM.", .notifications)
        #expect(store.policy(for: "https://example.com", .notifications) == .allow)
    }

    /// The point of keying on the origin: a grant given to the real site is
    /// not one the plaintext version of it can spend, or another port.
    @Test func aGrantDoesNotCrossSchemeOrPort() {
        let store = temporaryStore()
        store.set(.allow, for: "https://example.com", .location)
        #expect(store.policy(for: "http://example.com", .location) == .ask)
        #expect(store.policy(for: "https://example.com:8443", .location) == .ask)
        // The scheme's own default port is the same site written longhand.
        #expect(store.policy(for: "https://example.com:443", .location) == .allow)
    }

    /// Bare-host records still answer rather than becoming a site the user
    /// has to allow again. The fixture is written by the store and then
    /// re-keyed, so it is in whatever shape `Snapshot` encodes.
    @Test func bareHostRecordsMigrateToHTTPS() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SitePermissionsMigration-\(UUID().uuidString).json")

        let writer = SitePermissions(storageURL: url)
        writer.set(.allow, for: "example.com", .camera)
        await writer.waitForPendingSave()
        let written = try String(contentsOf: url, encoding: .utf8)
        try written
            .replacingOccurrences(of: "https:\\/\\/example.com", with: "example.com")
            .replacingOccurrences(of: "https://example.com", with: "example.com")
            .write(to: url, atomically: true, encoding: .utf8)
        #expect(try String(contentsOf: url, encoding: .utf8).contains("\"example.com\""))

        let store = SitePermissions(storageURL: url)
        #expect(store.policy(for: "https://example.com", .camera) == .allow)
        #expect(store.origins(for: .camera) == ["https://example.com"])
    }

    @Test func filesFromBeforeAssistantAccessStillLoad() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SitePermissionsLegacy-\(UUID().uuidString).json")
        let json = """
            {"defaults":[],"records":{"https://example.com":["camera","allow"]}}
            """
        try json.write(to: url, atomically: true, encoding: .utf8)

        let store = SitePermissions(storageURL: url)
        #expect(store.policy(for: "https://example.com", .camera) == .allow)
        #expect(store.assistantOrigins.isEmpty)
    }

    @Test func assistantAccessSurvivesRelaunch() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SitePermissionsAssistant-\(UUID().uuidString).json")
        let writer = SitePermissions(storageURL: url)
        writer.setAssistantAccess(.control, for: "https://example.com")
        await writer.waitForPendingSave()

        let reader = SitePermissions(storageURL: url)
        #expect(reader.assistantAccess(for: "https://example.com") == .control)
    }

    @Test func defaultSurvivesRelaunchAndNoAccessLoadsAsAsk() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SitePermissionsDefault-\(UUID().uuidString).json")
        let writer = SitePermissions(storageURL: url)
        writer.setAssistantDefault(.control)
        writer.setAssistantAccess(.ask, for: "https://example.com")
        await writer.waitForPendingSave()

        let reader = SitePermissions(storageURL: url)
        #expect(reader.assistantDefault == .control)
        #expect(reader.assistantRecord(for: "https://example.com") == .ask)
        #expect(reader.assistantAccess(for: "https://other.example") == .control)

        let stored = try String(contentsOf: url, encoding: .utf8)
        try stored
            .replacingOccurrences(of: "\"assistantDefault\":\"control\"", with: "\"assistantDefault\":\"deny\"")
            .write(to: url, atomically: true, encoding: .utf8)
        #expect(try String(contentsOf: url, encoding: .utf8).contains("\"assistantDefault\":\"deny\""))
        #expect(SitePermissions(storageURL: url).assistantDefault == .ask)

        try stored
            .replacingOccurrences(of: "\"assistantDefault\":\"control\"", with: "\"assistantDefault\":\"somethingNew\"")
            .write(to: url, atomically: true, encoding: .utf8)
        let unknown = SitePermissions(storageURL: url)
        #expect(unknown.assistantDefault == .ask)
        #expect(unknown.assistantRecord(for: "https://example.com") == .ask)
    }

    /// A file nobody changed stays as it was: Ask is the absence of the key, and an older build ignores the key anyway.
    @Test func askDefaultWritesNoKeyAndOldFilesLoadAsAsk() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SitePermissionsAskDefault-\(UUID().uuidString).json")
        let writer = SitePermissions(storageURL: url)
        writer.setAssistantAccess(.readOnly, for: "https://example.com")
        await writer.waitForPendingSave()
        #expect(!(try String(contentsOf: url, encoding: .utf8)).contains("assistantDefault"))

        writer.setAssistantDefault(.readOnly)
        await writer.waitForPendingSave()
        #expect(try String(contentsOf: url, encoding: .utf8).contains("\"assistantDefault\":\"readOnly\""))

        writer.setAssistantDefault(.ask)
        await writer.waitForPendingSave()
        #expect(!(try String(contentsOf: url, encoding: .utf8)).contains("assistantDefault"))

        let old = FileManager.default.temporaryDirectory
            .appendingPathComponent("SitePermissionsOldAssistant-\(UUID().uuidString).json")
        try """
            {"assistantAccess":{"https://example.com":"readOnly","https://dropped.example":"ask"}}
            """.write(to: old, atomically: true, encoding: .utf8)
        let store = SitePermissions(storageURL: old)
        #expect(store.assistantDefault == .ask)
        // A per-origin Read Only from before site-wide access is dropped; an Ask carries over.
        #expect(store.assistantRecord(for: "https://example.com") == nil)
        #expect(store.assistantRecord(for: "https://dropped.example") == .ask)
        #expect(store.assistantAccess(for: "https://unknown.example") == .ask)
    }

    @Test func alwaysActiveSurvivesRelaunch() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SitePermissionsAlwaysActive-\(UUID().uuidString).json")
        let writer = SitePermissions(storageURL: url)
        writer.setKeepsActive(true, for: "HTTPS://Example.COM.")
        await writer.waitForPendingSave()

        let reader = SitePermissions(storageURL: url)
        #expect(reader.keepsActive("https://example.com"))
        #expect(reader.keptActiveOrigins == ["https://example.com"])
    }

    @Test func noAutomaticPictureSurvivesRelaunch() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SitePermissionsAutomaticPicture-\(UUID().uuidString).json")
        let writer = SitePermissions(storageURL: url)
        writer.setAllowsAutomaticPicture(false, for: "HTTPS://Example.COM.")
        await writer.waitForPendingSave()

        let reader = SitePermissions(storageURL: url)
        #expect(!reader.allowsAutomaticPicture("https://example.com"))
        #expect(reader.noAutomaticPictureOrigins == ["https://example.com"])
    }

    @Test func anAutoplayAnswerIsKeptPerOrigin() {
        let store = temporaryStore()
        store.setAutoplay(.block, for: "HTTPS://Example.COM.")
        store.setAutoplay(.silent, for: "https://video.example.com")

        #expect(store.autoplay(for: "https://example.com") == .block)
        #expect(store.autoplay(for: "https://video.example.com") == .silent)
        #expect(store.autoplay(for: "http://example.com") == nil)
        #expect(store.autoplay(for: "https://nobody.example.com") == nil)
        #expect(store.autoplayOrigins == ["https://example.com", "https://video.example.com"])
    }

    @Test func aPopUpAnswerIsKeptPerOrigin() {
        let store = temporaryStore()
        store.setPopups(.allow, for: "https://example.com")
        store.setPopups(.block, for: "https://example.com:8443")

        #expect(store.popups(for: "https://example.com") == .allow)
        #expect(store.popups(for: "https://example.com:8443") == .block)
        #expect(store.popups(for: "https://other.example.com") == nil)
        #expect(store.popupOrigins == ["https://example.com", "https://example.com:8443"])
    }

    @Test func clearingAWebsitesMediaAnswersForgetsThem() {
        let store = temporaryStore()
        store.setAutoplay(.block, for: "https://example.com")
        store.setPopups(.block, for: "https://example.com")

        store.setAutoplay(nil, for: "https://example.com")
        store.setPopups(nil, for: "https://example.com")

        #expect(store.autoplay(for: "https://example.com") == nil)
        #expect(store.popups(for: "https://example.com") == nil)
        #expect(store.autoplayOrigins.isEmpty)
        #expect(store.popupOrigins.isEmpty)
    }

    @Test func aPageThatIsNoWebsiteRecordsNothing() {
        let store = temporaryStore()
        store.setAutoplay(.block, for: "")
        store.setPopups(.block, for: "")

        #expect(store.autoplayOrigins.isEmpty)
        #expect(store.popupOrigins.isEmpty)
    }

    @Test func mediaAnswersSurviveRelaunch() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SitePermissionsMedia-\(UUID().uuidString).json")
        let writer = SitePermissions(storageURL: url)
        writer.setAutoplay(.silent, for: "HTTPS://Example.COM.")
        writer.setPopups(.allow, for: "https://example.com")
        await writer.waitForPendingSave()

        let reader = SitePermissions(storageURL: url)
        #expect(reader.autoplay(for: "https://example.com") == .silent)
        #expect(reader.popups(for: "https://example.com") == .allow)
        #expect(reader.autoplayOrigins == ["https://example.com"])
        #expect(reader.popupOrigins == ["https://example.com"])
    }

    @Test func onlyATrustworthyOriginCanHoldAPermission() {
        #expect(SitePermissions.isPotentiallyTrustworthy(URL(string: "https://example.com")))
        #expect(SitePermissions.isPotentiallyTrustworthy(URL(string: "http://localhost:3000")))
        #expect(SitePermissions.isPotentiallyTrustworthy(URL(string: "http://127.0.0.53")))
        #expect(!SitePermissions.isPotentiallyTrustworthy(URL(string: "http://example.com")))
        #expect(!SitePermissions.isPotentiallyTrustworthy(URL(string: "http://notlocalhost.com")))
    }

    /// A literal address is one site written in brackets, and a socket scheme
    /// carries the same default ports as the page scheme it belongs to.
    @Test func anAddressIsReducedToTheSiteItBelongsTo() {
        #expect(SitePermissions.origin(for: URL(string: "https://Example.COM./a/b?q=1")) == "https://example.com")
        #expect(SitePermissions.origin(for: URL(string: "https://example.com:8443/")) == "https://example.com:8443")
        #expect(SitePermissions.origin(for: URL(string: "https://[::1]:443/x")) == "https://[::1]")
        #expect(SitePermissions.origin(for: URL(string: "http://[2001:db8::1]:8080/")) == "http://[2001:db8::1]:8080")
        #expect(SitePermissions.origin(for: URL(string: "wss://chat.example.com:443/")) == "wss://chat.example.com")
        #expect(SitePermissions.origin(for: URL(string: "ws://chat.example.com:80/")) == "ws://chat.example.com")
        #expect(SitePermissions.origin(for: URL(string: "ws://chat.example.com:8080/")) == "ws://chat.example.com:8080")
    }

    @Test func anAddressWithNoSiteInItHasNoOrigin() {
        #expect(SitePermissions.origin(for: nil).isEmpty)
        #expect(SitePermissions.origin(for: URL(string: "file:///tmp/page.html")).isEmpty)
        #expect(SitePermissions.origin(for: URL(string: "about:blank")).isEmpty)
    }

    /// The address bar's spelling for an ordinary site, the whole origin
    /// whenever dropping a part would make two sites look like one.
    @Test func theDisplayNameHidesOnlyTheRedundantParts() {
        #expect(SitePermissions.displayName(for: "https://example.com") == "example.com")
        #expect(SitePermissions.displayName(for: "http://localhost:3000") == "http://localhost:3000")
        #expect(SitePermissions.displayName(for: "https://example.com:8443") == "https://example.com:8443")
    }

    @Test func theDefaultAppliesOnlyToUnlistedSites() {
        let store = temporaryStore()
        store.setDefault(.deny, for: .location)
        store.set(.allow, for: "https://maps.example.com", .location)
        #expect(store.policy(for: "https://anywhere.example.com", .location) == .deny)
        #expect(store.policy(for: "https://maps.example.com", .location) == .allow)
    }

    @Test func removeAllClearsOnePermissionAndLeavesTheRest() {
        let store = temporaryStore()
        store.set(.allow, for: "https://a.example.com", .microphone)
        store.set(.deny, for: "https://b.example.com", .microphone)
        store.set(.deny, for: "https://b.example.com", .camera)
        store.removeAll(for: .microphone)
        #expect(store.origins(for: .microphone).isEmpty)
        #expect(store.policy(for: "https://b.example.com", .camera) == .deny)
    }

    @Test func clearingEverythingAlsoClearsAssistantAccess() {
        let store = temporaryStore()
        store.set(.allow, for: "https://example.com", .camera)
        store.setAssistantAccess(.control, for: "https://example.com")
        store.setKeepsActive(true, for: "https://example.com")
        store.setAllowsAutomaticPicture(false, for: "https://example.com")
        store.setAutoplay(.block, for: "https://example.com")
        store.setPopups(.allow, for: "https://example.com")

        store.removeEverything()

        #expect(store.records.isEmpty)
        #expect(store.assistantOrigins.isEmpty)
        #expect(store.keptActiveOrigins.isEmpty)
        #expect(store.noAutomaticPictureOrigins.isEmpty)
        #expect(store.autoplayOrigins.isEmpty)
        #expect(store.popupOrigins.isEmpty)
    }
}

/// The ask's lifecycle: how the three verbs and the non-answer resolve, and
/// what leaving the site takes with it.
struct TabPermissionCenterTests {
    /// Runs `decide` while this turn answers the ask it raises.
    private func decide(
        _ permission: WebPermission,
        on center: TabPermissionCenter,
        answering answer: TabPermissionCenter.AskAnswer
    ) async -> Bool {
        async let decision = center.decide(permission)
        #expect(await waitUntil { !(center.currentAsk == nil) })
        #expect(center.currentAsk?.permission == permission)
        #expect(center.isPopoverPresented)
        center.answer(answer)
        return await decision
    }

    @Test func onlyOnceLastsExactlyUntilTheSiteChanges() async {
        let center = TabPermissionCenter(store: temporaryStore())
        center.pageChanged(url: URL(string: "https://example.com/")!)
        #expect(await decide(.microphone, on: center, answering: .once))
        // Granted for the visit: no second ask.
        #expect(await center.decide(.microphone))
        #expect(center.pendingAsks.isEmpty)
        // A new site starts clean.
        center.pageChanged(url: URL(string: "https://elsewhere.com/")!)
        #expect(center.sessionGrants.isEmpty)
        #expect(center.rows.isEmpty)
    }

    /// A store locator that asks the moment the page loads, and again when its
    /// map mounts, raised two identical popovers - so the first click looked
    /// like nothing had happened.
    @Test func repeatedAsksForOnePermissionAreOneQuestion() async {
        let center = TabPermissionCenter(store: temporaryStore())
        center.pageChanged(url: URL(string: "https://example.com/")!)
        async let first = center.decide(.location)
        async let second = center.decide(.location)
        async let third = center.decide(.location)
        #expect(await waitUntil { !((center.pendingAsks.first?.waitingCount ?? 0) < 3) })
        #expect(center.pendingAsks.count == 1)
        #expect(center.pendingAsks.first?.waitingCount == 3)

        center.answer(.once)
        #expect(await first)
        #expect(await second)
        #expect(await third)
        // One click answered all three, so the panel has nothing left to ask.
        #expect(center.pendingAsks.isEmpty)
        #expect(!center.isPopoverPresented)
    }

    /// Two permissions are two questions; answering the first leaves the panel
    /// up for the second.
    @Test func answeringOneOfTwoQuestionsKeepsThePanelUp() async {
        let center = TabPermissionCenter(store: temporaryStore())
        center.pageChanged(url: URL(string: "https://example.com/")!)
        async let camera = center.decide(.camera)
        #expect(await waitUntil { !(center.currentAsk == nil) })
        async let microphone = center.decide(.microphone)
        #expect(await waitUntil { !(center.pendingAsks.count < 2) })

        center.answer(.once)
        #expect(center.isPopoverPresented)
        #expect(center.currentAsk?.permission == .microphone)
        center.answer(.deny)
        #expect(await camera)
        #expect(await microphone == false)
        #expect(!center.isPopoverPresented)
    }

    @Test func alwaysAllowAndDenyOutliveTheVisit() async {
        let store = temporaryStore()
        let center = TabPermissionCenter(store: store)
        center.pageChanged(url: URL(string: "https://example.com/")!)
        #expect(await decide(.camera, on: center, answering: .always))
        #expect(await decide(.location, on: center, answering: .deny) == false)
        #expect(store.policy(for: "https://example.com", .camera) == .allow)
        #expect(store.policy(for: "https://example.com", .location) == .deny)
        // Denied is remembered: no ask, straight refusal.
        #expect(await center.decide(.location) == false)
    }

    @Test func aDismissedAskRecordsNothing() async {
        let store = temporaryStore()
        let center = TabPermissionCenter(store: store)
        center.pageChanged(url: URL(string: "https://example.com/")!)
        #expect(await decide(.notifications, on: center, answering: .dismissed) == false)
        // Nothing stored, so the site may ask again.
        #expect(store.policy(for: "https://example.com", .notifications) == .ask)
    }

    @Test func leavingThePageResolvesItsAskUnanswered() async {
        let store = temporaryStore()
        let center = TabPermissionCenter(store: store)
        center.pageChanged(url: URL(string: "https://example.com/")!)
        async let decision = center.decide(.camera)
        #expect(await waitUntil { !(center.currentAsk == nil) })
        center.pageChanged(url: URL(string: "https://elsewhere.com/")!)
        #expect(await decision == false)
        #expect(store.policy(for: "https://example.com", .camera) == .ask)
        #expect(!center.isPopoverPresented)
    }

    @Test func theBadgeWearsTheMostUrgentState() async {
        let center = TabPermissionCenter(store: temporaryStore())
        center.pageChanged(url: URL(string: "https://example.com/")!)
        #expect(center.badge == .hidden)

        #expect(await decide(.microphone, on: center, answering: .once))
        #expect(center.badge == .granted(.microphone))

        _ = await decide(.location, on: center, answering: .deny)
        #expect(center.badge == .denied(.location))

        center.setLive(.microphone, true)
        #expect(center.badge == .live(.microphone))
        center.setLive(.microphone, false)
        #expect(center.badge == .denied(.location))
    }

    /// Refused without being asked about, and without being written down -
    /// the site may try again once it is reachable over TLS.
    @Test func aPlaintextPageIsRefusedWithoutAsking() async {
        let store = temporaryStore()
        let center = TabPermissionCenter(store: store)
        center.pageChanged(url: URL(string: "http://example.com/")!)

        #expect(await center.decide(.location) == false)
        #expect(center.pendingAsks.isEmpty)
        #expect(!center.isPopoverPresented)
        #expect(store.policy(for: "http://example.com", .location) == .ask)
        #expect(center.badge == .denied(.location))
    }

    /// The gate sits above the store, so a migrated bare-host record cannot
    /// be spent by the http version of that host.
    @Test func aStoredGrantDoesNotSurviveOnAPlaintextPage() async {
        let store = temporaryStore()
        store.set(.allow, for: "https://example.com", .camera)
        let center = TabPermissionCenter(store: store)

        center.pageChanged(url: URL(string: "https://example.com/")!)
        #expect(await center.decide(.camera))

        center.pageChanged(url: URL(string: "http://example.com/")!)
        #expect(!center.isGranted(.camera))
        #expect(await center.decide(.camera) == false)
    }

    /// Same host, different scheme, is a different site: the visit's grants
    /// do not follow the tab across.
    @Test func changingSchemeStartsTheSiteOver() async {
        let center = TabPermissionCenter(store: temporaryStore())
        center.pageChanged(url: URL(string: "https://example.com/")!)
        #expect(await decide(.microphone, on: center, answering: .once))

        center.pageChanged(url: URL(string: "http://example.com/")!)
        #expect(center.sessionGrants.isEmpty)
        #expect(center.origin == "http://example.com")
    }

    /// "Clear website data" reaches the open tab, not only the ledger.
    @Test func clearingSiteDataCutsWhatIsLiveOnAnOpenTab() async {
        let store = temporaryStore()
        let center = TabPermissionCenter(store: store)
        center.pageChanged(url: URL(string: "https://example.com/")!)
        var revoked: [WebPermission] = []
        center.onRevoke = { revoked.append($0) }

        #expect(await decide(.camera, on: center, answering: .once))
        center.setLive(.camera, true)

        center.siteDataCleared()
        #expect(revoked == [.camera])
        #expect(center.sessionGrants.isEmpty)
        #expect(center.rows.isEmpty)
    }

    @Test func revokingSomethingLiveCutsTheStream() async {
        let center = TabPermissionCenter(store: temporaryStore())
        center.pageChanged(url: URL(string: "https://example.com/")!)
        var revoked: [WebPermission] = []
        center.onRevoke = { revoked.append($0) }

        #expect(await decide(.microphone, on: center, answering: .always))
        center.setLive(.microphone, true)
        center.set(.deny, for: .microphone)
        #expect(revoked == [.microphone])
        #expect(!center.live.contains(.microphone))
        // And the refusal is now the stored answer.
        #expect(await center.decide(.microphone) == false)
    }

    @Test func revokingPendingLocationNotifiesItsConsumer() async {
        let center = TabPermissionCenter(store: temporaryStore())
        center.pageChanged(url: URL(string: "https://example.com/")!)
        #expect(await decide(.location, on: center, answering: .once))

        var revoked: [WebPermission] = []
        center.onRevoke = { revoked.append($0) }
        center.set(.deny, for: .location)

        #expect(revoked == [.location])
        #expect(!center.isGranted(.location))
        #expect(await center.decide(.location) == false)
        #expect(center.pendingAsks.isEmpty)
    }
}
