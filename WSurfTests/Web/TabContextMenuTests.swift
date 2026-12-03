// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import AppKit
import Foundation
import Testing
import WebKit

@testable import WSurf

@MainActor
struct TabContextMenuTests {
    private func menu(_ entries: [String?]) -> NSMenu {
        let menu = NSMenu()
        for entry in entries {
            guard let entry else {
                menu.addItem(.separator())
                continue
            }
            let item = NSMenuItem(title: entry, action: nil, keyEquivalent: "")
            item.identifier = entry.hasPrefix("WKMenuItemIdentifier")
                ? NSUserInterfaceItemIdentifier(entry)
                : nil
            menu.addItem(item)
        }
        return menu
    }

    private func marks(_ menu: NSMenu) -> [String] {
        menu.items.map { item in
            if item.isSeparatorItem {
                return "—"
            }
            return item.identifier?.rawValue ?? item.title
        }
    }

    private var linkMenu: NSMenu {
        menu([
            "WKMenuItemIdentifierOpenLinkInNewWindow",
            "Open Link in Peek",
            "Summarize Link",
            "WKMenuItemIdentifierCopyLink",
            "WKMenuItemIdentifierShareMenu",
            "WKMenuItemIdentifierDownloadLinkedFile",
            nil,
            "WKMenuItemIdentifierInspectElement",
        ])
    }

    @Test func theLinkTailSinksBelowEverythingElse() {
        let menu = linkMenu
        TabContextMenu.sinkLinkTail(in: menu)

        #expect(marks(menu) == [
            "WKMenuItemIdentifierOpenLinkInNewWindow",
            "Open Link in Peek",
            "Summarize Link",
            "—",
            "WKMenuItemIdentifierInspectElement",
            "—",
            "WKMenuItemIdentifierCopyLink",
            "WKMenuItemIdentifierShareMenu",
            "WKMenuItemIdentifierDownloadLinkedFile",
        ])
    }

    @Test func theTailReadsCopyThenShareThenDownload() {
        let menu = menu([
            "WKMenuItemIdentifierOpenLinkInNewWindow",
            "WKMenuItemIdentifierDownloadLinkedFile",
            "WKMenuItemIdentifierShareMenu",
            "WKMenuItemIdentifierCopyLink",
        ])
        TabContextMenu.sinkLinkTail(in: menu)

        #expect(marks(menu).suffix(3) == [
            "WKMenuItemIdentifierCopyLink",
            "WKMenuItemIdentifierShareMenu",
            "WKMenuItemIdentifierDownloadLinkedFile",
        ])
    }

    @Test func inspectElementEndsUpLast() {
        let menu = linkMenu
        TabContextMenu.sinkLinkTail(in: menu)
        TabContextMenu.sinkInspect(in: menu)

        #expect(marks(menu) == [
            "WKMenuItemIdentifierOpenLinkInNewWindow",
            "Open Link in Peek",
            "Summarize Link",
            "—",
            "WKMenuItemIdentifierCopyLink",
            "WKMenuItemIdentifierShareMenu",
            "WKMenuItemIdentifierDownloadLinkedFile",
            "—",
            "WKMenuItemIdentifierInspectElement",
        ])
    }

    @Test func sinkingInspectTwiceChangesNothing() {
        let menu = linkMenu
        TabContextMenu.sinkInspect(in: menu)
        let once = marks(menu)
        TabContextMenu.sinkInspect(in: menu)

        #expect(marks(menu) == once)
        #expect(marks(menu).filter { $0 == "—" }.count == 1)
    }

    @Test func aMenuWithoutTheseItemsIsLeftAlone() {
        let menu = menu(["Reload Page", nil, "Save Page As…"])
        let before = marks(menu)
        TabContextMenu.sinkLinkTail(in: menu)
        TabContextMenu.sinkInspect(in: menu)

        #expect(marks(menu) == before)
    }

    @Test(.boundedWebViews) func aLinkMenuComesOutOfTheWebViewInThatOrder() throws {
        let view = TabWebView(
            frame: NSRect(x: 0, y: 0, width: 400, height: 300),
            configuration: WebViewPool.makeConfiguration()
        )
        let event = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: 10, y: 10),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        let menu = menu([
            "WKMenuItemIdentifierOpenLinkInNewWindow",
            "WKMenuItemIdentifierCopyLink",
            "WKMenuItemIdentifierShareMenu",
            "WKMenuItemIdentifierDownloadLinkedFile",
            nil,
            "WKMenuItemIdentifierReload",
            nil,
            "WKMenuItemIdentifierInspectElement",
        ])
        view.willOpenMenu(menu, with: event)

        #expect(marks(menu) == [
            "WKMenuItemIdentifierOpenLinkInNewWindow",
            "WSurfOpenLinkInNewWindow",
            "WSurfOpenLinkInNewPrivateWindow",
            "peekAtContextLink",
            "summarizeContextLink",
            "—",
            "WKMenuItemIdentifierReload",
            "—",
            "savePage",
            "printPage",
            "—",
            "WKMenuItemIdentifierCopyLink",
            "WKMenuItemIdentifierShareMenu",
            "WKMenuItemIdentifierDownloadLinkedFile",
            "—",
            "WKMenuItemIdentifierInspectElement",
        ])
    }

    /// The tail is lifted out of the middle of the menu, and the rule that was
    /// holding it apart from what came before goes with it.
    @Test func theRuleTheTailLeavesBehindGoesWithIt() {
        let menu = menu([
            "WKMenuItemIdentifierOpenLinkInNewWindow",
            nil,
            "WKMenuItemIdentifierCopyLink",
            "WKMenuItemIdentifierShareMenu",
            "WKMenuItemIdentifierDownloadLinkedFile",
        ])
        TabContextMenu.sinkLinkTail(in: menu)

        #expect(marks(menu) == [
            "WKMenuItemIdentifierOpenLinkInNewWindow",
            "—",
            "WKMenuItemIdentifierCopyLink",
            "WKMenuItemIdentifierShareMenu",
            "WKMenuItemIdentifierDownloadLinkedFile",
        ])
    }

    @Test func aRunOfRulesLeftBehindGoesTooRatherThanTheLastOfThem() {
        let menu = menu([
            "Reload Page",
            nil,
            nil,
            "WKMenuItemIdentifierCopyLink",
            "WKMenuItemIdentifierShareMenu",
            "WKMenuItemIdentifierDownloadLinkedFile",
        ])
        TabContextMenu.sinkLinkTail(in: menu)

        #expect(marks(menu) == [
            "Reload Page",
            "—",
            "WKMenuItemIdentifierCopyLink",
            "WKMenuItemIdentifierShareMenu",
            "WKMenuItemIdentifierDownloadLinkedFile",
        ])
    }

    @Test func aMenuOfNothingButTheTailGrowsNoSeparator() {
        let menu = menu([
            "WKMenuItemIdentifierCopyLink",
            "WKMenuItemIdentifierShareMenu",
            "WKMenuItemIdentifierDownloadLinkedFile",
        ])
        TabContextMenu.sinkLinkTail(in: menu)

        #expect(marks(menu) == [
            "WKMenuItemIdentifierCopyLink",
            "WKMenuItemIdentifierShareMenu",
            "WKMenuItemIdentifierDownloadLinkedFile",
        ])
    }

    @Test func aMenuOfNothingButTheInspectorGrowsNoSeparator() {
        let menu = menu(["WKMenuItemIdentifierInspectElement"])
        TabContextMenu.sinkInspect(in: menu)

        #expect(marks(menu) == ["WKMenuItemIdentifierInspectElement"])
    }

    // MARK: - Pick Credential…

    private func pickCredentialView() throws -> (view: TabWebView, event: NSEvent) {
        let view = TabWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WebViewPool.makeConfiguration())
        let event = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: NSPoint(x: 10, y: 10), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1
        ))
        return (view, event)
    }

    private static let editable = ["WKMenuItemIdentifierCopy", "WKMenuItemIdentifierPaste", "WKMenuItemIdentifierSpellingMenu"]

    /// The WebKit menu hook tells the log why it has no usable item, by its fixed reason only (`AutofillDiagnostics.menuRefusal`).
    @Test(.boundedWebViews) func theMenuHookLogsWhyItHasNoUsableItem() throws {
        let (view, event) = try pickCredentialView()
        var offered = true
        var reason: CredentialPicker.Refusal?
        view.canPickCredential = { offered }
        view.credentialRefusal = { reason }
        @MainActor func logged(_ identifiers: [String]) -> [AutofillDiagnostics.Event] {
            AutofillDiagnostics.watch(view)
            view.willOpenMenu(menu(identifiers.map { Optional($0) }), with: event)
            return AutofillDiagnostics.offered(to: view)
        }

        #expect(logged(Self.editable).isEmpty, "an offered item is no refusal")
        #expect(logged(["WKMenuItemIdentifierCopy"]) == [.menuNotEditable])
        offered = false
        #expect(logged(Self.editable) == [.menuNotOffered], "editable, not offered, and no reason to show")
        reason = .agentControl
        #expect(logged(Self.editable) == [.agentControlled])
        reason = .insecurePage
        #expect(logged(Self.editable) == [.insecurePage])
    }

    @Test(.boundedWebViews) func theGeneratorFollowsThePickCommandAndSharesItsGate() throws {
        let (view, event) = try pickCredentialView()
        var offered = true
        var opened = 0
        view.canPickCredential = { offered }
        view.credentialRefusal = { .agentControl }
        view.onGeneratePassword = { _ in opened += 1 }

        let editable = menu(Self.editable)
        view.willOpenMenu(editable, with: event)
        let generator = try #require(editable.item(at: 1))
        #expect(generator.identifier == TabContextMenu.generatePasswordItem && generator.isEnabled)
        _ = (generator.target as? NSObject)?.perform(generator.action)
        _ = (generator.target as? NSObject)?.perform(generator.action)
        #expect(opened == 1, "the native menu target is consumed by the first action")

        offered = false
        let blocked = menu(Self.editable)
        view.willOpenMenu(blocked, with: event)
        let disabled = try #require(blocked.item(at: 1))
        #expect(disabled.identifier == TabContextMenu.generatePasswordItem && !disabled.isEnabled && disabled.action == nil)
    }

    /// WebKit's menu for a `readonly` or disabled field has Paste, like a writable field's, so only the page's own hit test can
    /// tell them apart (Chromium's `is_editable` is false for them): no item, whether the answer comes before the menu or after it.
    @Test(.boundedWebViews) func aReadOnlyOrDisabledFieldGetsNoItemWhicheverComesFirstTheMenuOrTheAnswer() throws {
        let (view, event) = try pickCredentialView()
        view.canPickCredential = { true }
        view.onPickCredential = { _ in }
        @MainActor func hasItem(_ menu: NSMenu) -> Bool {
            menu.items.contains { $0.identifier == CredentialPicker.menuItemIdentifier }
        }
        @MainActor func opened() -> NSMenu {
            let built = menu(Self.editable.map { Optional($0) })
            view.willOpenMenu(built, with: event)
            return built
        }

        // The answer first: the item is never added.
        view.contextFieldResolved(locked: true)
        let early = opened()
        #expect(!hasItem(early) && early.items.count == Self.editable.count)

        // The menu first: the item and its rule are taken out when the answer comes, and nothing else.
        view.contextFieldResolved(locked: false)
        let late = opened()
        #expect(hasItem(late) && late.items[1].identifier == TabContextMenu.generatePasswordItem && late.items[2].isSeparatorItem)
        view.contextFieldResolved(locked: true)
        #expect(!hasItem(late) && late.items.compactMap { $0.identifier?.rawValue } == Self.editable)

        // An answer that says the field is writable leaves the item where it is.
        view.contextFieldResolved(locked: false)
        let writable = opened()
        view.contextFieldResolved(locked: false)
        #expect(hasItem(writable) && writable.items[1].identifier == TabContextMenu.generatePasswordItem && writable.items[2].isSeparatorItem)
    }
}
