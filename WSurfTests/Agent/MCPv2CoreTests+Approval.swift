// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: MIT

import Foundation
import MCP
import Testing

@testable import WSurf

extension MCPv2CoreTests {
    @Test func redirectedBackgroundTabsReportOnePendingApproval() async throws {
        try await withRig { rig in
            let landing = try rig.server.url("/dashboard")
            let origin = SitePermissions.origin(for: landing)
            let source = try await HTTPFixtureServer.start(routes: ["/a": .redirect(to: landing), "/b": .redirect(to: landing)])
            defer { _ = source }
            var prompts: [String] = []
            var decision: Bool?
            let session = MCPBrowserSession(
                browser: rig.browser, trust: rig.trust, available: { true },
                openConsent: { _, url in
                    let site = SitePermissions.origin(for: url)
                    prompts.append(site)
                    if site != origin {
                        return true
                    }
                    _ = await waitUntil { decision != nil }
                    return decision == true
                })
            defer {
                decision = false
                session.revoke()
            }
            @MainActor func open(_ route: String) async throws -> CallTool.Result {
                let url = try source.url(route)
                return try await call(session, "newTab", ["url": .string(url.absoluteString), "engine": "chromium"])
            }
            let first = try await open("/a")
            let second = try await open("/b")
            let pending = Value.string("awaiting_user_approval")
            let ids = try [first, second].map { result in
                let fields = try #require(result.structuredContent?.objectValue)
                #expect(fields["status"] == pending, "\(everything(result))")
                #expect(fields["origin"] == .string(origin))
                #expect(fields["observationID"] == nil && fields["content"] == nil)
                return try #require(fields["tabID"]?.stringValue)
            }
            #expect(ids[0] != ids[1])
            let listed = try await call(session, "listTabs")
            let rows = try #require(listed.structuredContent?.objectValue?["tabs"]?.arrayValue)
            #expect(Set(rows.compactMap { $0.objectValue?["tabID"]?.stringValue }) == Set(ids))
            #expect(rows.allSatisfy { $0.objectValue?["status"] == pending })
            #expect(!everything(listed).contains("Dashboard") && !everything(listed).contains("/dashboard"))
            let read = try await call(session, "readPage", ["tabID": .string(ids[0])])
            #expect(read.structuredContent?.objectValue?["status"] == pending)
            let duplicate = try await open("/a")
            #expect(duplicate.structuredContent?.objectValue?["tabID"] == .string(ids[0]))
            #expect(rig.browser.tabs.count == 3)
            #expect(prompts.count == 2, "one sheet per origin")
            let start = ContinuousClock.now
            let timeout = try await call(session, "waitForPage", ["tabID": .string(ids[0]), "condition": "ready", "value": "", "timeout": 1])
            #expect(timeout.structuredContent?.objectValue?["status"] == pending)
            #expect(start.duration(to: .now) >= .seconds(1))
            let waiting = Task { @MainActor in
                try await call(session, "waitForPage", ["tabID": .string(ids[1]), "condition": "ready", "value": ""])
            }
            await Task.yield()
            decision = true
            let result = try await waiting.value
            #expect(everything(result).contains("Welcome to the dashboard"))
            let other = try await call(session, "readPage", ["tabID": .string(ids[0])])
            #expect(everything(other).contains("Welcome to the dashboard"))
        }
    }

    @Test func parallelOpensShareOneAnswerAndKeepTheirOwnIDs() async throws {
        try await withRig { rig in
            var prompts = 0
            var allow = false
            var escalations = 0
            let session = MCPBrowserSession(
                browser: rig.browser, trust: rig.trust, available: { true },
                consent: { _, _, development in
                    #expect(development)
                    escalations += 1
                    return .development
                },
                openConsent: { _, _ in
                    prompts += 1
                    return await waitUntil { allow }
                })
            defer { session.revoke() }
            let url = try rig.server.url("/other")
            let args: [String: Value] = ["url": .string(url.absoluteString), "engine": "webkit", "waitAndRead": false]
            let opening = Task { @MainActor in try await call(session, "newTab", args) }
            try #require(await waitUntil { prompts == 1 })
            let duplicate = try await call(session, "newTab", args)
            var otherArgs = args
            otherArgs["url"] = .string(try rig.server.url("/next").absoluteString)
            let other = try await call(session, "newTab", otherArgs)
            let first = try await opening.value
            let firstID = try #require(first.structuredContent?.objectValue?["tabID"])
            let secondID = try #require(other.structuredContent?.objectValue?["tabID"])
            #expect(firstID != secondID)
            #expect(duplicate.structuredContent?.objectValue?["tabID"] == firstID)
            for pending in [first, duplicate, other] {
                #expect(pending.structuredContent?.objectValue?["status"] == "awaiting_user_approval")
                #expect(MCPBrowserSession.text(of: pending).contains("Do not open another tab"))
                #expect(!everything(pending).contains("/other") && !everything(pending).contains("/next"))
            }
            #expect(rig.browser.tabs.count == 1 && session.grants.isEmpty)
            let listed = try await call(session, "listTabs")
            #expect(listed.structuredContent?.objectValue?["tabs"]?.arrayValue?.count == 2)
            let stranger = MCPBrowserSession(browser: rig.browser, trust: rig.trust, available: { true })
            defer { stranger.revoke() }
            let unrelated = try await call(stranger, "listTabs")
            #expect(unrelated.structuredContent?.objectValue?["tabs"]?.arrayValue == [])
            let probe = try await call(stranger, "readPage", ["tabID": firstID])
            #expect(probe.structuredContent?.objectValue?["status"] == "never_shared")
            let waiter = Task { @MainActor in
                try await call(session, "waitForPage", ["tabID": secondID, "condition": "text", "value": "Next destination"])
            }
            try #require(await waitUntil { session.lastTool == "waitForPage" })
            allow = true
            let ready = try await waiter.value
            #expect(ready.isError == false && everything(ready).contains("Next destination"), "\(everything(ready))")
            #expect(session.grants.count == 2 && session.grants.values.allSatisfy { $0.access == .control })
            #expect(session.grants[rig.owner.id] == nil)
            #expect(rig.browser.tabs.count == 3 && rig.browser.activeTabID == rig.owner.id)
            #expect(prompts == 1)
            _ = try await call(session, "requestAccess", ["development": true])
            #expect(escalations == 1 && session.grants[rig.owner.id]?.access == .development)
            let unseen = try await call(session, "newTab", ["url": .string(try rig.server.url("/mine?private=1").absoluteString)])
            #expect(unseen.isError == true && rig.browser.tabs.count == 3, "an origin approval cannot bypass the observed-link rule")
        }
    }

    @Test func refusedAndClosedTabsDoNotDisappearOrRevealContent() async throws {
        try await withRig { rig in
            var prompts = 0
            var allow = false
            let session = MCPBrowserSession(browser: rig.browser, trust: rig.trust, available: { true }, openConsent: { _, _ in
                prompts += 1
                return allow
            })
            defer { session.revoke() }
            let args: [String: Value] = ["url": .string(try rig.server.url("/other").absoluteString), "engine": "webkit", "waitAndRead": false]
            let denied = try await call(session, "newTab", args)
            let deniedID = try #require(denied.structuredContent?.objectValue?["tabID"])
            #expect(denied.isError == true && rig.browser.tabs.count == 1)
            allow = true
            let first = try await call(session, "newTab", args)
            let second = try await call(session, "newTab", args)
            let firstID = try #require(first.structuredContent?.objectValue?["tabID"])
            let secondID = try #require(second.structuredContent?.objectValue?["tabID"])
            #expect(firstID != secondID && prompts == 2)
            let secondTab = try #require(rig.browser.tabs.first { $0.id.uuidString == secondID.stringValue })
            rig.browser.close(secondTab)
            rig.browser.reopenLastClosedTab()
            try #require(rig.browser.tabsByID[secondTab.id] != nil && rig.browser.tabsByID[secondTab.id] !== secondTab)
            let reopened = try await call(session, "readPage", ["tabID": secondID])
            #expect(reopened.structuredContent?.objectValue?["status"] == "closed")
            _ = try await call(session, "closeTab", ["tabID": firstID])
            for (id, status) in [(deniedID, "denied"), (firstID, "closed"), (secondID, "closed"), (Value.string(rig.owner.id.uuidString), "never_shared")] {
                let read = try await call(session, "readPage", ["tabID": id])
                let wait = try await call(session, "waitForPage", ["tabID": id, "condition": "ready", "value": ""])
                for result in [read, wait] {
                    #expect(result.isError == true && result.structuredContent?.objectValue?["status"] == .string(status), "\(everything(result))")
                }
            }
            let list = try await call(session, "listTabs")
            #expect(list.structuredContent?.objectValue?["tabs"]?.arrayValue == [])
            let recent = try #require(list.structuredContent?.objectValue?["unavailableTabs"]?.arrayValue)
            #expect(recent.count == 3 && recent.allSatisfy { $0.objectValue?.count == 2 })
            #expect(!everything(list).contains(rig.owner.id.uuidString))
        }
    }

    @Test(arguments: [false, true])
    func aLateAnswerCannotBypassRevocationOrDeny(disconnect: Bool) async throws {
        try await withRig { rig in
            let url = try rig.server.url("/dashboard")
            var release = false
            var ended = false
            let session = MCPBrowserSession(browser: rig.browser, trust: rig.trust, available: { true }, openConsent: { _, _ in
                _ = await waitUntil { release }
                ended = true
                return true
            })
            defer { session.revoke() }
            let result = try await call(session, "newTab", ["url": .string(url.absoluteString)])
            let id = try #require(result.structuredContent?.objectValue?["tabID"])
            if disconnect {
                session.revoke()
            } else {
                rig.browser.sitePermissions.setAssistantAccess(.deny, for: SitePermissions.origin(for: url))
            }
            release = true
            try #require(await waitUntil { ended && session.approvals.pending.isEmpty })
            #expect(session.grants.isEmpty && session.approvals.approved.isEmpty && rig.browser.tabs.count == 1)
            if !disconnect {
                let read = try await call(session, "readPage", ["tabID": id])
                #expect(read.structuredContent?.objectValue?["status"] == "denied")
            }
        }
    }

    @Test func pendingPlaywrightTabNeverFallsBackToTheUsersTab() async throws {
        try await withRig { rig in
            var allow = false
            let session = MCPBrowserSession(
                browser: rig.browser, trust: rig.trust, available: { true },
                consent: { _, _, _ in .control }, openConsent: { _, _ in await waitUntil { allow } })
            defer { session.revoke() }
            _ = try await call(session, "requestAccess")
            let opened = try await call(session, "browser_tabs", ["action": "new", "url": .string(try rig.server.url("/other").absoluteString)])
            let id = try #require(opened.structuredContent?.objectValue?["tabID"])
            let snapshot = try await call(session, "browser_snapshot")
            #expect(snapshot.structuredContent?.objectValue?["tabID"] == id)
            #expect(snapshot.structuredContent?.objectValue?["status"] == "awaiting_user_approval")
            #expect(!everything(snapshot).contains("personal"))
            let other = MCPBrowserSession(browser: rig.browser, trust: rig.trust, available: { true }, consent: { _, _, _ in
                Issue.record("An approval is already on screen")
                return nil
            })
            defer { other.revoke() }
            let blocked = try await call(other, "requestAccess")
            #expect(blocked.structuredContent?.objectValue?["code"] == "busy")
            let waiter = Task { @MainActor in try await call(session, "browser_wait_for", ["text": "Other destination"]) }
            try #require(await waitUntil { session.lastTool == "waitForPage" })
            allow = true
            let ready = try await waiter.value
            #expect(ready.isError == false && everything(ready).contains("Other destination"), "\(everything(ready))")
            #expect(session.currentPlaywrightTab()?.uuidString == id.stringValue)
            #expect(rig.browser.activeTab === rig.owner)
        }
    }

    @Test(arguments: [true, false])
    func onlyAnAgentReplacementKeepsTheGrantBeforeFirstCommit(byPerson: Bool) async throws {
        try await withRig { rig in
            let gate = ResponseGate()
            let source = try await HTTPFixtureServer.start(routes: [
                "/slow": .html("<p>slow</p>", gate: gate), "/next": .html("<p>Agent replacement</p>"),
            ])
            defer { gate.open() }
            var prompts = 0
            let session = MCPBrowserSession(browser: rig.browser, trust: rig.trust, available: { true }, openConsent: { _, _ in
                prompts += 1
                return true
            })
            defer { session.revoke() }
            let url = try source.url("/slow")
            let opened = try await call(session, "newTab", ["url": .string(url.absoluteString), "engine": "webkit", "waitAndRead": false])
            let id = try #require(opened.structuredContent?.objectValue?["tabID"]?.stringValue.flatMap(UUID.init(uuidString:)))
            let tab = try #require(rig.browser.tabsByID[id])
            try #require(await waitUntil { gate.requestCount > 0 })
            if !byPerson {
                let next = try source.url("/next")
                let moved = try await call(session, "navigate", tab: tab, ["url": .string(next.absoluteString)])
                #expect(moved.structuredContent?.objectValue?["status"] == "ready", "\(everything(moved))")
                #expect(everything(moved).contains("Agent replacement"))
                #expect(session.permits(tab, capability: .control) && prompts == 1)
                return
            }
            let personal = try rig.server.url("/mine")
            tab.load(personal, byPerson: true)
            try #require(await waitUntil { tab.page.url == personal && tab.page.mainDocumentID != nil && !tab.page.isLoading })
            let list = try await call(session, "listTabs")
            #expect(!everything(list).contains(SitePermissions.origin(for: personal)))
            #expect(session.grants[id] == nil && session.approvals.pending.isEmpty && prompts == 1)
            #expect(rig.browser.agentTabOrigin(for: tab) == nil)
            #expect(try await call(session, "readPage", tab: tab).isError == true)
        }
    }

    @Test func newTabPolicyChangesAndReSharingHaveOneCurrentState() async throws {
        try await withRig { rig in
            let session = MCPBrowserSession(
                browser: rig.browser, trust: rig.trust, available: { true },
                consent: { _, _, _ in .control }, openConsent: { _, _ in true })
            defer { session.revoke() }
            let url = try rig.server.url("/other")
            let opened = try await call(session, "newTab", ["url": .string(url.absoluteString), "engine": "webkit"])
            let id = try #require(opened.structuredContent?.objectValue?["tabID"]?.stringValue.flatMap(UUID.init(uuidString:)))
            let tab = try #require(rig.browser.tabsByID[id])
            rig.browser.sitePermissions.setAssistantAccess(.deny, for: SitePermissions.origin(for: url))
            let denied = try await call(session, "listTabs")
            let row = denied.structuredContent?.objectValue?["unavailableTabs"]?.arrayValue?.first?.objectValue
            #expect(row?["tabID"] == .string(id.uuidString) && row?["status"] == "denied")
            #expect(!everything(denied).contains("/other"))
            rig.browser.sitePermissions.setAssistantAccess(nil, for: SitePermissions.origin(for: url))
            session.handBack(tab)
            rig.browser.activate(tab)
            let shared = try await call(session, "requestAccess")
            #expect(shared.structuredContent?.objectValue?["tabs"]?.arrayValue?.first?.objectValue?["tabID"] == .string(id.uuidString))
            #expect(shared.structuredContent?.objectValue?["unavailableTabs"] == nil)
            let run = try await call(session, "runSteps", tab: tab, [
                "steps": .array([.object(["tool": "waitForPage", "arguments": .object(["condition": "ready", "value": ""])])]),
            ])
            #expect(run.isError == false && run.structuredContent?.objectValue?["completedSteps"] == 1, "\(everything(run))")
        }
    }
}
