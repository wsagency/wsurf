// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: MIT

import Foundation
import MCP
import Testing

@testable import WSurf

extension MCPv2CoreTests {
    @Test func openAndShareFollowsTheRequestingConnectionAndCanBeRenewedAtAnotherOrigin() async throws {
        try await withRig { rig in
            let server = BrowserMCPServer(trustStore: rig.trust, target: { rig.browser }, available: { _ in true })
            let earlier = try #require(server.makeSessionForConnection())
            var approved = false
            var accessPrompts = 0
            let opener = try #require(server.makeSessionForConnection(
                consent: { _, _, _, _ in
                    accessPrompts += 1
                    return .readOnly
                },
                openConsent: { _, _, window in
                    #expect(window === rig.window)
                    return await waitUntil { approved }
                }
            ))
            defer {
                earlier.revoke()
                opener.revoke()
            }
            earlier.clientName = "Fixture"
            opener.clientName = earlier.clientName
            let source = try await HTTPFixtureServer.start(routes: ["/start": .html("<h1>Initial page</h1>")])
            defer { _ = source }
            let url = try source.url("/start")
            let opened = try await call(opener, "newTab", ["url": .string(url.absoluteString), "engine": "chromium"])
            let id = try #require(opened.structuredContent?.objectValue?["tabID"]?.stringValue.flatMap(UUID.init(uuidString:)))
            #expect(opened.structuredContent?.objectValue?["status"] == "awaiting_user_approval")
            approved = true
            let ready = try await call(opener, "waitForPage", ["tabID": .string(id.uuidString), "condition": "text", "value": "Initial page", "timeout": 15])
            try #require(ready.isError == false, "\(everything(ready))")
            let tab = try #require(rig.browser.tabsByID[id])
            let listed = try await call(opener, "listTabs")
            let row = listed.structuredContent?.objectValue?["tabs"]?.arrayValue?.first?.objectValue
            #expect(row?["tabID"] == .string(id.uuidString) && row?["canControl"] == true)
            #expect(try await call(opener, "switchTab", tab: tab).isError == false)
            #expect(rig.browser.activeTab === tab && accessPrompts == 0)
            #expect(try await call(earlier, "listTabs").structuredContent?.objectValue?["tabs"]?.arrayValue == [])
            #expect(try await call(earlier, "readPage", tab: tab).structuredContent?.objectValue?["status"] == "never_shared")

            // A later navigation is outside the first approval. Even a lower grant must work after fresh consent.
            let destination = try rig.server.url("/other")
            tab.load(destination, byPerson: true)
            try #require(await waitUntil { tab.page.url == destination && !tab.page.isLoading })
            let moved = try await call(opener, "listTabs")
            #expect(moved.structuredContent?.objectValue?["tabs"]?.arrayValue == [])
            #expect(moved.structuredContent?.objectValue?["unavailableTabs"]?.arrayValue?.first?.objectValue?["status"] == "origin_changed")
            let blocked = try await call(opener, "readPage", tab: tab)
            #expect(blocked.isError == true && blocked.structuredContent?.objectValue?["status"] == "origin_changed")
            #expect(!everything(moved).contains("/other") && !everything(blocked).contains("Other destination"))
            let renewed = try await call(opener, "requestAccess")
            let current = renewed.structuredContent?.objectValue?["tabs"]?.arrayValue?.first?.objectValue
            #expect(current?["tabID"] == .string(id.uuidString) && current?["canControl"] == false, "\(everything(renewed))")
            #expect(accessPrompts == 1 && !opener.permits(tab, capability: .control))
            #expect(everything(try await call(opener, "readPage", tab: tab)).contains("Other destination"))
            #expect(try await call(earlier, "listTabs").structuredContent?.objectValue?["tabs"]?.arrayValue == [])
        }
    }

    @Test func changedPageLeavesTheConnectionFreeToAskAgain() async throws {
        try await withRig { rig in
            let destination = try rig.server.url("/next")
            var prompts = 0
            let session = MCPBrowserSession(browser: rig.browser, trust: rig.trust, available: { true }, consent: { _, _, _ in
                prompts += 1
                if prompts == 1 {
                    rig.owner.load(destination)
                    _ = await waitUntil { rig.owner.page.url == destination && !rig.owner.page.isLoading }
                }
                return .control
            })
            defer { session.revoke() }
            let missed = try await call(session, "requestAccess")
            #expect(missed.isError == true && missed.structuredContent?.objectValue?["status"] == "no_tabs_shared", "\(everything(missed))")
            #expect(missed.structuredContent?.objectValue?["canRetry"] == true)
            #expect(!everything(missed).contains(rig.owner.id.uuidString) && !everything(missed).contains("/next"))
            #expect(session.grants.isEmpty)
            let granted = try await call(session, "requestAccess")
            #expect(granted.isError == false && session.permits(rig.owner, capability: .control), "\(everything(granted))")
            #expect(try await call(session, "requestAccess").isError == true)
            #expect(prompts == 2)
        }
    }

    @Test func interruptedSheetLeavesTheConnectionFreeToAskAgain() async throws {
        try await withRig { rig in
            var prompts = 0
            let server = BrowserMCPServer(trustStore: rig.trust, target: { rig.browser }, available: { _ in true })
            let session = try #require(server.makeSessionForConnection(consent: { _, _, _, _ in
                prompts += 1
                if prompts == 1 {
                    throw CancellationError()
                }
                return .readOnly
            }))
            defer { session.revoke() }
            let interrupted = try await call(session, "requestAccess")
            #expect(interrupted.isError == true && interrupted.structuredContent?.objectValue?["code"] == "cancelled")
            #expect(interrupted.structuredContent?.objectValue?["canRetry"] == true && session.grants.isEmpty)
            let shared = try await call(session, "requestAccess")
            #expect(shared.isError == false && prompts == 2 && session.permits(rig.owner, capability: .read))
        }
    }

    @Test(arguments: [false, true])
    func aReplacementAtTheSameURLNeedsItsOwnConsent(reopen: Bool) async throws {
        try await withRig { rig in
            let url = try rig.server.url("/mine")
            var prompts = 0
            let session = MCPBrowserSession(browser: rig.browser, trust: rig.trust, available: { true }, consent: { _, _, _ in
                prompts += 1
                if prompts == 1 {
                    let epoch = rig.owner.documentCommitEpoch
                    if reopen {
                        rig.browser.close(rig.owner)
                        rig.browser.reopenLastClosedTab()
                    } else {
                        rig.owner.load(url)
                    }
                    let ready = await waitUntil {
                        guard let active = rig.browser.activeTab, active.id == rig.owner.id, active.page.url == url,
                              !active.page.isLoading, active.page.mainDocumentID != nil else { return false }
                        return reopen ? active !== rig.owner : active.documentCommitEpoch != epoch
                    }
                    #expect(ready)
                }
                return .control
            })
            defer { session.revoke() }
            let missed = try await call(session, "requestAccess")
            #expect(missed.isError == true && missed.structuredContent?.objectValue?["canRetry"] == true)
            #expect(session.grants.isEmpty)
            let active = try #require(rig.browser.activeTab)
            #expect(active.id == rig.owner.id && (active !== rig.owner) == reopen)
            #expect(try await call(session, "requestAccess").isError == false)
            #expect(prompts == 2 && session.permits(active, capability: .control))
        }
    }

    @Test func refusingAccessDoesNotAllowAnotherPrompt() async throws {
        try await withRig { rig in
            var prompts = 0
            let session = MCPBrowserSession(browser: rig.browser, trust: rig.trust, available: { true }, consent: { _, _, _ in
                prompts += 1
                return nil
            })
            defer { session.revoke() }
            let refused = try await call(session, "requestAccess")
            #expect(refused.isError == true && refused.structuredContent?.objectValue?["status"] == "denied")
            #expect(refused.structuredContent?.objectValue?["canRetry"] == false)
            #expect(try await call(session, "requestAccess").isError == true)
            #expect(prompts == 1 && session.grants.isEmpty)
        }
    }
}
