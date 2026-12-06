// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import Observation

/// One unowned Chromium browser, created at idle and handed to a tab only after MCP has authorized its navigation.
@MainActor
final class MCPChromiumStandby {
    struct Key {
        let context: BrowserProfileContext
        let scope: BrowserVaultScope
        let mode: ChromiumOOP.Mode
        private let javaScriptEnabled: Bool

        init?(context: BrowserProfileContext, scope: BrowserVaultScope, mode: ChromiumOOP.Mode, privately: Bool = false) {
            guard !privately, !context.profile.isPrivate, scope.owner != nil else { return nil }
            self.context = context
            self.scope = scope
            self.mode = mode
            // CEF reads this preference at browser creation as well as on navigation.
            javaScriptEnabled = context.settings.javaScriptEnabled
        }

        func matches(_ other: Self?) -> Bool {
            guard let other else { return false }
            return context === other.context && scope == other.scope && mode == other.mode
                && javaScriptEnabled == other.javaScriptEnabled
        }
    }

    final class Entry {
        let key: Key
        let page: ChromiumPage
        var window: NSWindow?
        var ready = false

        init(key: Key) {
            self.key = key
            page = ChromiumPage(context: key.context)
        }

        func materialize() throws {
            if key.mode == .inProcess {
                // In-process CEF needs an AppKit host. This borderless window is never ordered in.
                let host = NSWindow(contentRect: page.bounds, styleMask: .borderless, backing: .buffered, defer: true)
                host.isReleasedWhenClosed = false
                window = host
                host.contentView = page
            }
            try page.materialize()
        }

        func detach() {
            autoreleasepool {
                window?.contentView = nil
                window?.close()
                window = nil
            }
        }
    }

    private let clock: any Clock<Duration>
    private let observeInput: Bool
    private let isBusy: @MainActor () -> Bool
    private let startRuntime: () -> Bool
    private let contextReady: (Key) throws -> Bool
    private let materialize: (Entry) throws -> Void
    private let prepareRenderer: @MainActor (ChromiumPage) async throws -> Void
    private var target: (() -> Key?)?
    private var isTerminating: (() -> Bool)?
    private var listenerGeneration = UUID()
    private var pressure: MemoryPressureMonitor?
    private(set) var underPressure = false
    private var retiredProfiles: Set<UUID> = []
    private var idle: ChromiumPrewarm?
    private var entry: Entry?
    private var preparation: Task<Void, Never>?
    private var closing: Task<Void, Never>?
    private var idleDelay = ChromiumPrewarm.idleInterval

    init(
        clock: any Clock<Duration> = ContinuousClock(),
        observeInput: Bool = true,
        isBusy: @escaping @MainActor () -> Bool = ChromiumPrewarm.isTrackingInput,
        startRuntime: @escaping () -> Bool,
        contextReady: @escaping (Key) throws -> Bool,
        materialize: @escaping (Entry) throws -> Void = { try $0.materialize() },
        prepareRenderer: @escaping @MainActor (ChromiumPage) async throws -> Void = { try await $0.confirmStandbyRenderer() }
    ) {
        self.clock = clock
        self.observeInput = observeInput
        self.isBusy = isBusy
        self.startRuntime = startRuntime
        self.contextReady = contextReady
        self.materialize = materialize
        self.prepareRenderer = prepareRenderer
    }

    isolated deinit {
        stop()
    }

    /// Begin when the listener is ready. Track changes to the chosen profile, Space and preferences while it listens.
    func listen(isTerminating: @escaping () -> Bool = { false }, target: @escaping () -> Key?) {
        guard self.target == nil else { return }
        self.target = target
        self.isTerminating = isTerminating
        watchTarget(generation: listenerGeneration)
        schedule()
    }

    func monitorMemoryPressure() {
        guard pressure == nil else { return }
        let monitor = MemoryPressureMonitor()
        monitor.onPressure = { [weak self] _ in self?.memoryPressureChanged(true) }
        monitor.onNormal = { [weak self] in self?.memoryPressureChanged(false) }
        monitor.start()
        pressure = monitor
    }

    func stop() {
        listenerGeneration = UUID()
        target = nil
        isTerminating = nil
        cancelIdle()
        discard()
    }

    func waitForClose() async {
        await closing?.value
    }

    func memoryPressureChanged(_ underPressure: Bool) {
        self.underPressure = underPressure
        if underPressure {
            cancelIdle()
            discard()
        } else {
            schedule()
        }
    }

    func discard(profileID: UUID) {
        retiredProfiles.insert(profileID)
        guard let key = entry?.key, key.context.profile.id == profileID || key.scope.owner?.id == profileID else { return }
        discard()
    }

    func profileReadopted(_ profileID: UUID) {
        guard retiredProfiles.remove(profileID) != nil else { return }
        schedule()
    }

    private func eligibleTarget() -> Key? {
        guard isTerminating?() == false, let key = target?(), let owner = key.scope.owner,
              !retiredProfiles.contains(key.context.profile.id), !retiredProfiles.contains(owner.id) else { return nil }
        return key
    }

    /// Main-actor ownership changes before detaching the native view. Concurrent calls can only take the same entry once.
    func claim(in browser: BrowserModel, for tab: BrowserTab) -> ChromiumPage? {
        guard let entry, entry.ready,
              let requested = Key(context: tab.context, scope: browser.vaultScope(for: tab),
                                  mode: ChromiumOOP.latch.mode ?? .inProcess, privately: browser.opensPrivately),
              requested.matches(entry.key), entry.key.matches(eligibleTarget()), !entry.page.isClosed else { return nil }
        self.entry = nil
        entry.detach()
        entry.page.claimStandby()
        idleDelay = .seconds(10)
        schedule()
        return entry.page
    }

    private func watchTarget(generation: UUID) {
        withObservationTracking {
            _ = target?()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, listenerGeneration == generation else { return }
                watchTarget(generation: generation)
                if let entry, !entry.key.matches(eligibleTarget()) {
                    discard()
                }
                schedule()
            }
        }
    }

    private func schedule() {
        guard isTerminating?() == false, !underPressure, idle == nil, entry == nil, closing == nil else { return }
        let idle = ChromiumPrewarm(clock: clock, idleInterval: idleDelay, isBusy: isBusy) { [weak self] in
            self?.warmAfterIdle()
        }
        self.idle = idle
        if observeInput {
            idle.keepWatchingAfterIdle = true
            idle.watchInput()
        }
        idle.arm()
    }

    private func cancelIdle() {
        idle?.cancel()
        idle = nil
    }

    private func warmAfterIdle() {
        let gate = idle
        idle = nil
        guard isTerminating?() == false, !underPressure else { return }
        guard startRuntime() else {
            retryAfterFailure()
            return
        }
        guard let key = eligibleTarget() else { return }
        do {
            // If loading the disk context needed time, try creation at another idle moment.
            guard try contextReady(key) else {
                idleDelay = ChromiumPrewarm.idleInterval
                schedule()
                return
            }
            idleDelay = .seconds(10)
            let entry = Entry(key: key)
            self.entry = entry
            entry.page.mayCreateStandby = { [weak self, weak entry] in
                guard let self, let entry, self.entry === entry else { return false }
                return gate?.canContinue == true && entry.key.matches(eligibleTarget())
            }
            entry.page.onStandbyLost = { [weak self, weak entry] in
                guard let self, let entry, self.entry === entry else { return }
                retryAfterFailure()
            }
            entry.page.navigationDecision = { request, _, _, _, _, _, _ in
                request.url?.absoluteString == "about:blank"
            }
            try materialize(entry)
            guard self.entry === entry else { return }
            preparation = Task { [weak self, weak entry, prepareRenderer] in
                guard let entry, !Task.isCancelled else { return }
                do {
                    try await prepareRenderer(entry.page)
                    guard let self, self.entry === entry else { return }
                    guard entry.key.matches(eligibleTarget()) else {
                        discard()
                        return
                    }
                    gate?.cancel()
                    entry.page.mayCreateStandby = nil
                    entry.ready = true
                    preparation = nil
                } catch {
                    guard let self, self.entry === entry else { return }
                    retryAfterFailure()
                }
            }
        } catch {
            retryAfterFailure()
        }
    }

    private func retryAfterFailure() {
        idleDelay = .seconds(30)
        discard()
        schedule()
    }

    private func discard() {
        guard let entry else { return }
        self.entry = nil
        entry.page.mayCreateStandby = nil
        let preparing = preparation
        preparing?.cancel()
        preparation = nil
        autoreleasepool { entry.page.beginClose() }
        closing = Task { [weak self] in
            await entry.page.close()
            await preparing?.value
            entry.detach()
            self?.closing = nil
            self?.schedule()
        }
    }
}

extension ChromiumPage {
    func prepareDocument(popup: Bool = false) async throws {
        if onStandbyLost != nil {
            // Ask the renderer to execute in its initial blank document. Site scripts are installed only after adoption.
            let deadline = ContinuousClock.now + .seconds(2)
            while true {
                do {
                    let reply = try await command("Runtime.evaluate", params: ["expression": "location.href", "returnByValue": true])
                    guard (reply["result"] as? [String: Any])?["value"] as? String == "about:blank" else { throw ChromiumError.closed }
                    return
                } catch ChromiumError.protocolFailure("Inspected target navigated or closed") where ContinuousClock.now < deadline {
                    // The initial blank document can replace CEF's first execution context while this read is in flight.
                    try await Task.sleep(for: ChromiumDevTools.commitWait)
                }
            }
        }
        try await devTools.prepare(marksNewDocuments: popup)
        if popup {
            await devTools.runScriptsInEarlierDocuments()
        }
        pageZoom = zoom
    }

    func confirmStandbyRenderer() async throws {
        guard onStandbyLost != nil, let preparation else { throw ChromiumError.closed }
        try await preparation.value
    }

    func claimStandby() {
        onStandbyLost = nil
        mayCreateStandby = nil
        navigationDecision = nil
        remote?.isStandby = false
        guard raw != nil || remote != nil else { return }
        startClaimedPreparation()
    }

    func startClaimedPreparation() {
        preparation = Task { [weak self, weak browser = remote] in
            guard let self else { throw ChromiumError.closed }
            do {
                try await prepareDocument()
            } catch {
                if let browser {
                    abandonRemoteBrowser(browser)
                } else if !closing, !isClosed {
                    // DevTools keeps successful registrations and can retry the failed preparation on the next load.
                    preparation = nil
                }
                throw error
            }
        }
    }
}
