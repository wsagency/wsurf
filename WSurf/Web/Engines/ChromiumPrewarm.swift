// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit

/// Starts Chromium before the first Chromium tab asks for it, when the session is going to use it, and only at a moment the
/// person is not using the app.
///
/// `ChromiumRuntime.ensureInitialized` blocks the main thread for 110-260 ms (framework load, `cef_initialize`, helper launch).
/// Run by the first Chromium tab it lands on a click or a switch. A session that restored a Chromium tab, a Chromium
/// favourite, has a Chromium site rule or listens for MCP connections pays it once the app has been left alone for
/// `idleInterval` after launch. The helpers cost ~100 MB and some wakeups.
///
/// One attempt per launch: the wait ends at the first idle moment, whether or not it started anything.
@MainActor
final class ChromiumPrewarm {
    static let idleInterval: Duration = .seconds(2)

    private let clock: any Clock<Duration>
    private let idleInterval: Duration
    private let isBusy: @MainActor () -> Bool
    private let onIdle: @MainActor () -> Void
    private var wait: Task<Void, Never>?
    private var inputMonitor: Any?
    var keepWatchingAfterIdle = false
    private var stayedIdle = false
    var canContinue: Bool {
        stayedIdle && !isBusy()
    }
    /// Whether the attempt is over: the app was idle once and the decision was made.
    private(set) var isFinished = false

    convenience init(
        clock: any Clock<Duration> = ContinuousClock(),
        idleInterval: Duration = ChromiumPrewarm.idleInterval,
        usesChromium: @escaping @MainActor () -> Bool,
        isStarted: @escaping @MainActor () -> Bool,
        isBusy: @escaping @MainActor () -> Bool = ChromiumPrewarm.isTrackingInput,
        mcpEnabled: @escaping @MainActor () -> Bool = { false },
        isUnderMemoryPressure: @escaping @MainActor () -> Bool = { false },
        isTerminating: @escaping @MainActor () -> Bool = { false },
        start: @escaping @MainActor () -> Void
    ) {
        self.init(clock: clock, idleInterval: idleInterval, isBusy: isBusy) {
            guard !isTerminating(), !isUnderMemoryPressure(), !isStarted(), mcpEnabled() || usesChromium() else { return }
            start()
        }
    }

    init(
        clock: any Clock<Duration>,
        idleInterval: Duration,
        isBusy: @escaping @MainActor () -> Bool = ChromiumPrewarm.isTrackingInput,
        onIdle: @escaping @MainActor () -> Void
    ) {
        self.clock = clock
        self.idleInterval = idleInterval
        self.isBusy = isBusy
        self.onIdle = onIdle
    }

    isolated deinit {
        wait?.cancel()
        removeInputMonitor()
    }

    /// Begins waiting for an idle moment. Call once the front window has drawn.
    func arm() {
        guard !isFinished else { return }
        restartWait()
    }

    /// The person did something in the app: the idle time starts again.
    func noteInput() {
        stayedIdle = false
        guard wait != nil, !isFinished else { return }
        restartWait()
    }

    /// Stops without a decision.
    func cancel() {
        stayedIdle = false
        wait?.cancel()
        wait = nil
        removeInputMonitor()
    }

    /// Counts this app's own key presses, clicks and scrolls as input. Local monitors see only events sent to this app and need
    /// no permission.
    func watchInput() {
        guard inputMonitor == nil, !isFinished else { return }
        let kinds: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: kinds) { [weak self] event in
            MainActor.assumeIsolated { self?.noteInput() }
            return event
        }
    }

    private func removeInputMonitor() {
        if let inputMonitor {
            NSEvent.removeMonitor(inputMonitor)
        }
        inputMonitor = nil
    }

    private static let busyPoll: Duration = .milliseconds(250)

    private func restartWait() {
        wait?.cancel()
        wait = Task { [weak self, clock, idleInterval] in
            do {
                while true {
                    try await clock.sleep(for: idleInterval)
                    guard !Task.isCancelled, self != nil else { return }
                    if self?.isBusy() == false {
                        self?.idleElapsed()
                        return
                    }
                    // In use without an event the monitor saw (a drag, a menu): look again soon, and count the idle time from
                    // the moment it is over, so Chromium does not start the instant a drag ends.
                    repeat {
                        try await clock.sleep(for: Self.busyPoll)
                    } while self?.isBusy() == true && !Task.isCancelled
                    guard !Task.isCancelled else { return }
                }
            } catch {
                return
            }
        }
    }

    /// A mouse button held down, or a modal tracking loop (a drag, a menu, a resize) running: the app is in use although no event
    /// reached the local monitor.
    static func isTrackingInput() -> Bool {
        NSEvent.pressedMouseButtons != 0 || RunLoop.main.currentMode == .eventTracking
    }

    private func idleElapsed() {
        guard !isFinished else { return }
        isFinished = true
        stayedIdle = true
        wait = nil
        if !keepWatchingAfterIdle {
            removeInputMonitor()
        }
        onIdle()
    }

    /// Whether the session will need Chromium: a site is set to it, or a tab of a window, a Chromium favourite among them,
    /// belongs to a site that runs in it. Reads the tabs' addresses and settings only; no page is built or loaded.
    static func sessionUsesChromium(models: [BrowserModel], permissions: [SitePermissions]) -> Bool {
        // A record is only a Chromium rule if the site still resolves to Chromium (a site kept WebKit-only has none).
        permissions.contains { permission in permission.engineOrigins.contains { permission.engine(for: $0) == .chromium } }
            || models.contains { model in model.tabs.contains { model.engine(for: $0) == .chromium } }
    }
}

extension BrowserApplication {
    /// Starts Chromium once the app is idle after launch, in a session that uses it (`ChromiumPrewarm`).
    func armChromiumPrewarm() {
        // A test host must not start Chromium on its own.
        guard !AppDatabase.isRunningTests, !isTerminating, chromiumPrewarm == nil else { return }
        let standby = ChromiumRuntime.shared.mcpStandby
        standby.monitorMemoryPressure()
        let prewarm = ChromiumPrewarm(
            usesChromium: { [weak self] in
                guard let self else { return false }
                let permissions = ProfileStore.shared.profiles.map { BrowserProfileContext.shared(for: $0).sitePermissions }
                return ChromiumPrewarm.sessionUsesChromium(models: windows.filter { !$0.isClosed }.map(\.browser), permissions: permissions)
            },
            isStarted: { ChromiumRuntime.shared.hasStartedChromium },
            mcpEnabled: { [weak self] in self?.mcpServer.isListening == true },
            isUnderMemoryPressure: { standby.underPressure },
            isTerminating: { [weak self] in self?.isTerminating != false },
            start: { ChromiumRuntime.shared.startEarly() }
        )
        chromiumPrewarm = prewarm
        prewarm.watchInput()
        prewarm.arm()
    }
}

/// What the next start does after an early start failed. On main a failed `cef_initialize` keeps nothing and the next start calls it
/// again; a second call after a failed one is not something to make before the person has seen the first error. So a start after a
/// failed early start reports that failure, once, without calling `cef_initialize`, and the start after that tries as it always did.
nonisolated struct EarlyStartFailure {
    private var error: (any Error)?
    var isPending: Bool {
        error != nil
    }

    /// Runs `initialize` for a start; `early` is whether it is the prewarm's.
    mutating func attempt(early: Bool, _ initialize: () throws -> Void) throws {
        if !early, let kept = error {
            error = nil
            throw kept
        }
        do {
            try initialize()
        } catch {
            if early {
                self.error = error
            }
            throw error
        }
    }
}
