// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import Observation
import SwiftUI

/// The Passwords window: the page of Settings › Autofill (`CredentialSettings`) in a window of its own, so the vault can be opened
/// without a browser window. There is one; later requests bring it to the front. It is native and outside every tab, so no page,
/// assistant or connected app can open or read it.
///
/// Its content is built on each open and dropped when the window closes: SwiftUI's `onDisappear` does not reliably run when an
/// `NSWindow` closes, and the page's `onDisappear` is what forgets the unlocked session (`CredentialSettingsModel.close()`).
@MainActor
final class PasswordsWindow: NSObject, NSWindowDelegate {
    /// A test swaps it for a window with its own content, so the menu's ⌥⌘K and ⌘W can be driven without opening a vault.
    static var shared = PasswordsWindow()
    /// The window ⌘W and its menu item act on. A test swaps it: a test host in the background never has a key window.
    static var keyWindow: () -> NSWindow? = { NSApp.keyWindow }
    nonisolated static let frameAutosaveName = "WSurfPasswordsWindow"
    static let defaultContentSize = NSSize(width: 760, height: 640)
    static let minimumContentSize = NSSize(width: 560, height: 480)

    struct Target: Equatable {
        let profileID: UUID
        let vaultID: UUID
        let credentialID: UUID
    }

    @MainActor @Observable
    final class Route {
        var request: Request? {
            didSet { selectedRequestID = nil }
        }
        private(set) var selectedRequestID: UUID?

        /// The route chooses a vault once, even if it then waits for that vault to unlock before focusing the item.
        func startSelecting(for request: Request) {
            guard self.request == request else { return }
            selectedRequestID = request.id
        }

        func finish(_ request: Request) {
            guard self.request == request else { return }
            self.request = nil
        }

        /// A choice in the vault picker takes effect before its asynchronous load starts.
        func cancelForManualVaultSelection(_ vaultID: UUID, in profileID: UUID) -> Bool {
            guard let request, request.target.profileID == profileID, request.target.vaultID != vaultID else { return false }
            finish(request)
            return true
        }

        struct Request: Equatable {
            let id = UUID()
            let target: Target
        }
    }

    let route = Route()
    private let profiles: () -> ProfileStore
    private let makeContent: ((Profile) -> NSViewController)?
    private let autosaveName: String?
    private(set) var window: NSWindow?
    /// The profile the content is bound to. A profile switch locks the profile being left, so `show()` rebinds when it changed.
    private(set) var boundProfileID: UUID?

    /// The parameters are seams for tests, which must not open a real vault or write the window's frame to the preferences.
    init(
        profiles: @escaping () -> ProfileStore = { BrowserApplication.shared.passwordsProfileStore() },
        autosaveName: String? = PasswordsWindow.frameAutosaveName,
        makeContent: ((Profile) -> NSViewController)? = nil
    ) {
        self.profiles = profiles
        self.autosaveName = autosaveName
        self.makeContent = makeContent
        super.init()
    }

    /// Any Passwords window, found by its delegate, so the menu needs no reference to the one in use.
    static func isPasswordsWindow(_ window: NSWindow?) -> Bool {
        window?.delegate is PasswordsWindow
    }

    /// The Passwords window the key window belongs to, or nil. While a sheet of the page is up (editor, import review, passkey
    /// sheet) the key window is the sheet, so its parent is the one to ask: otherwise ⌘W would reach a browser window behind.
    static func passwordsWindow(key: NSWindow?) -> NSWindow? {
        let window = key?.sheetParent ?? key
        return isPasswordsWindow(window) ? window : nil
    }

    /// The profile whose vault the window shows: never a private one, which keeps no vault.
    var profile: Profile {
        profiles().passwordsProfile
    }

    /// Opens the window, or brings it to the front. Opens no browser window and never goes through `MainMenu.coordinator`.
    func show(target: Target? = nil) {
        if let target {
            route.request = target.profileID == profile.id ? Route.Request(target: target) : nil
        }
        let window = window ?? makeWindow()
        bindProfile(in: window)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let window {
            bindProfile(in: window)
        }
    }

    private func bindProfile(in window: NSWindow) {
        let shown = profile
        guard window.contentViewController == nil || boundProfileID != shown.id else { return }
        let frame = window.frame
        if let request = route.request, request.target.profileID != shown.id {
            route.finish(request)
        }
        boundProfileID = shown.id
        if let makeContent {
            window.contentViewController = makeContent(shown)
        } else {
            let controller = NSHostingController(rootView: PasswordsWindowContent(profile: shown, route: route))
            controller.sizingOptions = []
            window.contentViewController = controller
        }
        window.setFrame(frame, display: false)
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        boundProfileID = nil
        route.request = nil
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Passwords")
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.level = .normal
        window.contentMinSize = Self.minimumContentSize
        if let autosaveName {
            if !window.setFrameUsingName(autosaveName) {
                window.center()
            }
            window.setFrameAutosaveName(autosaveName)
        } else {
            window.center()
        }
        self.window = window
        return window
    }
}
