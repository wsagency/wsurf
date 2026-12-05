// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import AppKit
import Foundation
import os
import WebKit

extension AppCoordinator {
    // MARK: - Launch

    func bootstrap() async {
        prepareBrowser(restoring: true)
    }

    func prepareBrowser(
        restoring: Bool,
        show: Bool = true,
        urls: [URL] = [],
        openerSignIn: BrowserTab.OpenerSignIn? = nil,
        inheritedEngine: BrowserEngine? = nil,
        linkPlacement: BrowserModel.LinkPlacement? = nil
    ) {
        guard !isBootstrapped, !isClosed else { return }
        isBootstrapped = true
        var timing = BootstrapTiming()
        Pipeline.log.notice("bootstrap: begin")
        if application == nil {
            OutputDucker.restoreAfterUncleanExit()
            BrowserSettings.application.applyAppearance()
            let menu = MainMenu(coordinator: self)
            menu.install()
            mainMenu = menu
        }
        applyProfileStores(profiles.current)
        timing.mark("profile and assistant")
        memoryPressure.onPressure = { [weak self] level in
            self?.browser.relieveMemoryPressure(level)
        }
        memoryPressure.start()
        prepareWindowWebServices()
        followSettings()
        timing.mark("web setup")
        if restoring {
            browser.restoreSession()
        } else {
            browser.attachProfilePins()
            browser.sharedSpaceService?.applyCatalog(to: browser)
        }
        openInitialURLs(urls, openerSignIn: openerSignIn, inheritedEngine: inheritedEngine, placement: linkPlacement)
        // The profile's pins fill a window before it has a page of its own, so the first tab would be a pin.
        if browser.activeTabID == nil {
            browser.newTab(transition: isAgentMicro ? .agent : .typed)
        }
        retainAgentMemory()
        timing.mark("session")
        wireMedia()
        bindBrowserLinkCallbacks()
        linkPeek.begin()
        // A micro window has no onboarding to show and no release notes to open: those belong to the window to browse in.
        if !isMicro, application?.isOpeningFirstWindow ?? true {
            onboarding.beginIfNeeded()
        }
        if onboarding.isPresented {
            prepareWindowBloom()
        }
        timing.mark("window preparation")
        if isAgentMicro, !show {
            showBrowser(activate: false, orderBack: true)
        } else {
            showBrowser(activate: show)
        }
        timing.mark("show window")
        if application == nil {
            mcpServer.resume()
        }
        if onboarding.isPresented {
            bloomWindowOpen()
        }
        // A window of an app object that was told otherwise (a test) answers to that; the app itself asks the database.
        if !(application?.ownsSession ?? AppDatabase.ownsSession) {
            self.show(notice: String(localized: "Another copy of WSurf is running. Changes in this window won’t be saved."))
        }
        drainQueuedExternalURLs()
        timing.mark("post-window setup")
        if application == nil {
            updates.setChannel(settings.updateChannel)
            updates.start()
        }
        if !isMicro, application?.isOpeningFirstWindow ?? true {
            MoveToApplications.reregisterDefaultBrowserIfNeeded()
            releaseNotes.checkForNewVersion()
        }
        timing.mark("updates")
        Task { [extensions] in
            await extensions.startOnce()
        }
        activation.onPress = { [weak self] in
            guard let self, isKeyWindow, !onboarding.isPresented, microphoneIsReady() else { return }
            voiceInput.begin()
        }
        activation.onRelease = { [weak self] in
            guard let self, !onboarding.isPresented else { return }
            voiceInput.scheduleFinish()
        }
        activation.setSuspended(!isKeyWindow)
        activation.start()
        installKeyMonitors()
        timing.mark("services")
        timing.log()
    }

    private func openInitialURLs(
        _ urls: [URL],
        openerSignIn: BrowserTab.OpenerSignIn?,
        inheritedEngine: BrowserEngine?,
        placement: BrowserModel.LinkPlacement?
    ) {
        let transition: HistoryStore.Transition = isAgentMicro ? .agent : .link
        for url in urls.reversed() {
            if openerSignIn != nil || inheritedEngine != nil || placement != nil {
                browser.openTab(
                    url,
                    openerSignIn: openerSignIn,
                    inheritedEngine: inheritedEngine,
                    placement: placement,
                    transition: transition,
                    byPerson: true
                )
            } else {
                browser.newTab(url: url, transition: transition)
            }
        }
    }

    private func bindBrowserLinkCallbacks() {
        browser.onAnchorChanged = { [weak self] from, to in
            if self?.conversationAnchorID == from {
                self?.conversationVoice?.stop()
            }
            self?.agentTurns.reassignAnchor(from: from, to: to)
        }
        browser.onLinkHovered = { [weak self] tab, url, modifiers, anchor in
            guard let self else { return }
            noteLinkModifiers(modifiers)
            linkPeek.hovered(url, flags: modifiers, tabID: tab.id, anchor: anchor, context: context)
        }
        browser.onOpenInPeek = { [weak self] tab, url, origin in
            self?.openPeek(url: url, from: tab, at: origin)
        }
        browser.onOpenInNewWindow = { [weak self] tab, url, isPrivate in
            guard let self else { return }
            if isAgentMicro {
                browser.openTab(
                    url,
                    openerSignIn: isPrivate ? nil : tab.openerSignInContext,
                    placement: isPrivate ? nil : browser.linkPlacement(from: tab),
                    transition: .agent,
                    byPerson: false
                )
                return
            }
            openLinkInNewWindow(url, isPrivate: isPrivate, from: tab)
        }
        browser.onSummarizeLink = { [weak self] tab, url, anchor in
            guard let self, let tab else { return }
            linkPeek.show(url, tabID: tab.id, anchor: anchor, context: context)
        }
    }

    func prepareWindowWebServices() {
        context.contentBlocker.refresh()
        if let application {
            application.prepareWebScripts(for: self)
        } else {
            context.webViewPool.configurePage = { [weak self] page in
                self?.media.install(in: page)
                GeolocationBridge.shared.install(in: page)
                NotificationBridge.shared.install(in: page)
            }
            GeolocationBridge.shared.tabResolver = { [weak self] page in
                self?.browser.tabs.first { $0.liveView === page }
            }
            NotificationBridge.shared.tabResolver = GeolocationBridge.shared.tabResolver
            PageClickWatcher.shared.onClick = { [weak self] page, point in
                guard let self, browser.tabs.contains(where: { $0.liveView === page })
                    || peek.tab?.liveView === page else { return }
                downloadFlights.noteClick(at: point)
            }
        }
        context.webViewPool.installExtensionController(extensions.controller) { [weak extensions] in
            extensions?.hasEnabledExtensions == true
        }
        prepareWindowHost()
        installDownloadFlights()
    }

    func engine(for configuration: Provider) -> any ModelProvider {
        modelProviders.resolve(configuration)
    }

    /// At launch a window draws before its engine, the assistant's tools and the voices are built: they wait for the next turn of
    /// the main queue, when the windows are on screen. What the first frame shows, the provider, model and effort chosen, is set
    /// at once.
    func configureEngines() {
        guard !isClosed else { return }
        guard application?.isLaunching == true else {
            configureEnginesNow()
            return
        }
        LLMSettings.$scoped.withValue(modelSettings) {
            configureEngineChoice()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, application?.isTerminating != true else { return }
            configureEnginesNow()
        }
    }

    private func configureEnginesNow() {
        guard !isClosed else { return }
        LLMSettings.$scoped.withValue(modelSettings) {
            configureWindowEngines()
        }
    }

    func reloadAssistantConfiguration() {
        let windows = application?.windows.filter { !$0.isClosed && $0.context === context } ?? [self]
        windows.forEach { $0.configureEngines() }
    }

    /// The provider, model and reasoning effort the person chose, which the assistant's chip shows: settings only.
    private func configureEngineChoice() {
        selectedProvider = ProviderCatalog.shared.selection(for: modelSettings)
        selectedModel = modelSettings.model(for: selectedProvider)
        selectedEffort = ReasoningCatalog.resolve(
            modelSettings.reasoningEffort(for: selectedProvider),
            for: selectedProvider,
            model: selectedModel
        )
        supportsReasoningEffort = modelProviders.resolve(selectedProvider).capabilities.contains(.reasoning)
    }

    private func configureWindowEngines() {
        let toolkit = AgentToolkit(
            browser: browser,
            media: media,
            log: conversationLog,
            questions: agentQuestions
        )
        agentTurns.onCancel = { [weak self] in self?.agentQuestions.abandon() }
        configureEngineChoice()

        let selected = modelProviders.resolve(selectedProvider)
        let onDeviceFallback = modelProviders.resolve(ProviderCatalog.appleOnDevice)
        let hostedFallback = modelProviders.resolve(ProviderCatalog.openAI)
        let decision = AgentProviderSelection.decide(
            selected: AgentProviderCandidate(
                configuration: selected.configuration,
                availability: selected.availability
            ),
            onDeviceFallback: AgentProviderCandidate(
                configuration: onDeviceFallback.configuration,
                availability: onDeviceFallback.availability
            ),
            hostedFallback: AgentProviderCandidate(
                configuration: hostedFallback.configuration,
                availability: hostedFallback.availability
            )
        )

        func use(_ provider: any ModelProvider) {
            let configuration = provider.configuration
            let built = provider.makeAgent(
                model: modelSettings.model(for: configuration),
                reasoningEffort: modelSettings.reasoningEffort(for: configuration),
                toolkit: toolkit,
                log: conversationLog
            )
            built.prepare()
            agentTurns.use(built)
            activeProvider = configuration
            isUsingSelectedProvider = configuration.id == selectedProvider.id
        }

        func unavailable() {
            agentTurns.use(nil)
            activeProvider = nil
            isUsingSelectedProvider = false
        }

        switch decision {
        case .use(let configuration, let notice):
            use(modelProviders.resolve(configuration))
            activeNotice = notice
        case .unavailable(let message):
            activeNotice = message
            unavailable()
        }
        statusMessage = selected.availability == .needsCredentials ? nil : activeNotice
        configureRemoteTools(for: activeProvider ?? selectedProvider)
        configureVoice()
        Pipeline.log.notice("Assistant engine configured")
        discoverContextWindow()
    }

    /// Runs the idle-tab sweep while Sleep inactive tabs has a duration; otherwise the timer does not exist. The archive
    /// sweep follows its own setting.
    func applySleepTimer() {
        browser.applyArchiveSweeper(running: !isClosed)
        let minutes = settings.sleepAfterMinutes
        guard !isClosed, settings.sleepsInactiveTabs, minutes > 0 else {
            sleepTimer.stop()
            return
        }
        let limit = Duration.seconds(minutes * 60)
        sleepTimer.start(every: min(.seconds(60), limit / 4)) { [weak self] in
            self?.browser.sleepIdleTabs(after: limit)
        }
    }

    func followSettings() {
        let context = context
        let targets: () -> [AppCoordinator] = { [weak context, weak application, weak self] in
            guard let context else { return [] }
            return application?.windows.filter { !$0.isClosed && $0.context === context }
                ?? self.map { $0.isClosed ? [] : [$0] } ?? []
        }
        settings.onWebPreferencesChanged = {
            targets().forEach { $0.browser.applyWebSettings() }
        }
        settings.onSpaceTabSharingChanged = {
            let windows = targets().filter { !$0.isMicro }
            let models = windows.map(\.browser)
            // Turning sharing off leaves the rows in the window iCloud follows, else in the window in front.
            let front = (windows.first { $0.isKeyWindow } ?? windows.first)?.browser
            let keeper = front.flatMap { $0.sharedSpaceService?.slotOwner(of: $0.context.profile, among: models, fallback: $0) } ?? front
            BrowserModel.spaceTabSharingChanged(in: models, keeper: keeper)
        }
        media.isEnabled = settings.showsMediaPlayer
        applyPictureLending()
        sidePanel.setAvailable(settings.showsLyrics, for: .lyrics)
        sidePanel.setAvailable(!context.profile.isPrivate, for: .watches)
        applySleepTimer()
        updateWindowAppearance()
        browser.downloads.webViewProvider = {
            let windows = targets()
            guard let tab = (windows.first { $0.isKeyWindow } ?? windows.last)?.browser.activeTab,
                  tab.isMaterialised else { return nil }
            return tab.page.webKit
        }
        browser.downloads.onFinished = { filename in
            let windows = targets()
            (windows.first { $0.isKeyWindow } ?? windows.last)?
                .show(notice: String(localized: "Downloaded \(filename)"))
        }
        browser.downloads.onBegin = {
            targets().first { $0.isKeyWindow }?.downloadFlights.launch()
        }
    }

    func reloadBrowserConfiguration() {
        let windows = application?.windows.filter { !$0.isClosed && $0.context === context } ?? [self]
        windows.forEach {
            $0.browser.applyWebSettings()
            $0.updateWindowAppearance()
        }
    }

    private func discoverContextWindow() {
        guard let provider = activeProvider, !provider.isOnDevice else { return }
        let context = context
        let settings = context.modelSettings
        let model = settings.model(for: provider)
        guard !model.isEmpty, settings.discoveredContextWindow(for: provider, model: model) == nil else { return }
        Task { [weak self] in
            guard let window = await LLMSettings.$scoped.withValue(settings, operation: {
                await ProviderContextProbe().effectiveWindow(
                    for: provider, model: model, apiKey: CredentialStore.key(for: provider)
                )
            }), window != settings.discoveredContextWindow(for: provider, model: model) else { return }
            settings.setDiscoveredContextWindow(window, for: provider, model: model)
            Pipeline.log.notice("Model context window discovered")
            guard let self, !isClosed, self.context === context else { return }
            reloadAssistantConfiguration()
        }
    }

    // MARK: - Key monitors

    private func installKeyMonitors() {
        installEscapeHandler()
        installTabSwitchHandler()
        installDownloadFlights()
    }

    private func installDownloadFlights() {
        downloadFlights.watchClicks { [weak self] in self?.nativeWindow }
        browser.downloads.apply(settings.downloadRetention)
    }

    private func installTabSwitchHandler() {
        guard tabSwitchMonitor == nil else { return }
        noteLinkModifiers(NSEvent.modifierFlags)
        tabSwitchMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.isKeyWindow else { return }
                self.controlChanged(isDown: event.modifierFlags.contains(.control), at: event.timestamp)
                self.noteLinkModifiers(event.modifierFlags)
            }
            return event
        }
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.controlChanged(isDown: false, at: ProcessInfo.processInfo.systemUptime)
                self?.noteLinkModifiers([])
            }
        }
        becomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isKeyWindow else { return }
                self.noteLinkModifiers(NSEvent.modifierFlags)
            }
        }
    }

    func noteLinkModifiers(_ flags: NSEvent.ModifierFlags) {
        let wanted = flags.intersection([.command, .shift])
        guard wanted != linkModifiers else { return }
        linkModifiers = wanted
    }

    private func controlChanged(isDown: Bool, at timestamp: TimeInterval) {
        guard isDown else {
            controlDownAt = nil
            browser.endTabSwitching()
            return
        }
        if controlDownAt == nil {
            controlDownAt = timestamp
        }
    }

    private func installEscapeHandler() {
        guard escapeMonitor == nil else { return }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            var claimed = false
            MainActor.assumeIsolated {
                claimed = self?.handleKey(event) ?? false
            }
            return claimed ? nil : event
        }
    }

    func handleKey(_ event: NSEvent) -> Bool {
        guard isKeyWindow else { return false }
        if keyUnitResponder is NSText {
            return false
        }
        if peek.isOpen,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "o" {
            keepPeek()
            return true
        }
        guard event.keyCode == 53 else { return false }
        return handleEscape()
    }

    private func handleEscape() -> Bool {
        guard isKeyWindow else { return false }
        if keyUnitResponder is NSText {
            return false
        }
        if onboarding.isPresented {
            OnboardingUI.finish(model: onboarding, coordinator: self)
            return true
        }
        if isProfileSwitcherOpen {
            isProfileSwitcherOpen = false
            return true
        }
        if isMinimalTabListOpen {
            isMinimalTabListOpen = false
            return true
        }
        if closePeek() {
            return true
        }
        let closedInspector = sidePanel.close()
        if conversationVoice?.isActive == true || state == .listening || state == .executing {
            voiceInput.cancel()
            stopAgent()
            return true
        }
        if isAgentSpeaking {
            speech.stopSpeaking()
            return true
        }
        if let tab = browser.activeTab, tab.isLoading {
            tab.stopLoading()
            return true
        }
        return closedInspector
    }

    /// Re-opens the intro and onboarding flow from the welcome screen on demand.
    func showOnboarding() {
        showBrowser()
        closePalette()
        isProfileSwitcherOpen = false
        isMinimalTabListOpen = false
        onboarding.replay(currentProviderID: modelSettings.providerID)
    }
}

private extension ExtensionManager {
    /// The profile's running start, if one is: every window of a profile starts the same manager when it opens, as all of them do
    /// at launch.
    static var runningStarts: [ObjectIdentifier: Task<Void, Never>] = [:]

    /// `start()` and the update check, one run at a time: a window that opens while a run is going waits for it instead of
    /// starting another, which would read every manifest and write every shim again.
    func startOnce() async {
        let key = ObjectIdentifier(self)
        if let running = Self.runningStarts[key] {
            await running.value
            return
        }
        // The task keeps the manager, so its identifier is not reused before the entry goes.
        let run = Task {
            await start()
            await updateInstalledIfDue()
        }
        Self.runningStarts[key] = run
        await run.value
        Self.runningStarts[key] = nil
    }
}

private struct BootstrapTiming {
    private let start = ContinuousClock.now
    private var last: ContinuousClock.Instant?
    private var phases: [String] = []

    mutating func mark(_ phase: String) {
        let now = ContinuousClock.now
        phases.append("\(phase) \((now - (last ?? start)).milliseconds)ms")
        last = now
    }

    func log() {
        let total = (ContinuousClock.now - start).milliseconds
        let detail = phases.joined(separator: ", ")
        Pipeline.log.notice("bootstrap: done in \(total, privacy: .public)ms, \(detail, privacy: .public)")
    }
}
