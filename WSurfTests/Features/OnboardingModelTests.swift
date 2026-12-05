// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import Foundation
import Testing

@testable import WSurf

@MainActor
struct OnboardingModelTests {
    @Test func setupAdvancesOnceAndStaysCompleted() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = OnboardingModel(defaults: defaults)

        #expect(!model.isPresented)
        model.beginIfNeeded()
        #expect(model.step == .welcome)

        model.advance()
        #expect(model.step == .tour)
        model.advance()
        #expect(model.step == .model)
        model.advance()
        #expect(model.step == .mcp)
        model.advance()
        #expect(model.step == .layout)
        model.advance()
        #expect(model.step == .extensions)
        model.advance()
        #expect(model.step == .bookmarks)
        model.advance()
        #expect(model.step == .passwords)
        model.advance()
        #expect(model.step == .finish)
        #expect(model.isLastStep)
        model.advance()
        #expect(!model.isPresented)

        let reopened = OnboardingModel(defaults: defaults)
        reopened.beginIfNeeded()
        #expect(!reopened.isPresented)
    }

    @Test func goingBackWalksToTheFirstStepAndStops() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = OnboardingModel(defaults: defaults)

        model.beginIfNeeded()
        for _ in OnboardingModel.Step.allCases.dropLast() {
            model.advance()
        }
        #expect(model.step == .finish)

        model.back()
        #expect(model.step == .passwords)
        model.back()
        #expect(model.step == .bookmarks)
        model.back()
        #expect(model.step == .extensions)
        model.back()
        #expect(model.step == .layout)
        model.back()
        #expect(model.step == .mcp)
        model.back()
        #expect(model.step == .model)
        model.back()
        #expect(model.step == .tour)
        model.back()
        #expect(model.step == .welcome)

        model.back()
        #expect(model.step == .welcome)
        #expect(model.isPresented)
    }

    @Test func onlyTheMiddleStepsCarryNavigation() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = OnboardingModel(defaults: defaults)

        model.beginIfNeeded()
        #expect(!model.showsNavigation)
        model.advance()
        #expect(model.step == .tour)
        #expect(model.showsNavigation)
        model.advance()
        #expect(model.step == .model)
        #expect(model.showsNavigation)
        model.advance()
        #expect(model.step == .mcp)
        #expect(model.showsNavigation)
        model.advance()
        #expect(model.step == .layout)
        #expect(model.showsNavigation)
        model.advance()
        #expect(model.step == .extensions)
        #expect(model.showsNavigation)
        model.advance()
        #expect(model.step == .bookmarks)
        #expect(model.showsNavigation)
        model.advance()
        #expect(model.step == .passwords)
        #expect(model.showsNavigation)
        model.advance()
        #expect(model.step == .finish)
        #expect(!model.showsNavigation)
    }

    @Test func finishingBeforeSetupDoesNotMarkItComplete() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = OnboardingModel(defaults: defaults)

        model.finish()
        model.beginIfNeeded()

        #expect(model.step == .welcome)
    }

    @Test func aLayoutChosenDuringSetupIsAppliedWhenItCompletes() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settingsSuite = AppDatabase.defaultsSuite("WSurf.OnboardingModelTests.settings.\(UUID().uuidString)")
        let settingsDefaults = UserDefaults(suiteName: settingsSuite)!
        defer { settingsDefaults.removePersistentDomain(forName: settingsSuite) }
        let settings = BrowserSettings(defaults: settingsDefaults, appliesAppearanceGlobally: false)
        let model = OnboardingModel(defaults: defaults)

        model.beginIfNeeded()
        model.advance()
        model.advance()
        model.advance()
        model.advance()
        #expect(model.step == .layout)
        model.windowStyleChoice = .minimal
        #expect(settings.windowStyle == .standard)

        model.applyChoices(to: settings)
        #expect(settings.windowStyle == .minimal)
    }

    @Test func skippingWithoutChoosingKeepsStandard() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settingsSuite = AppDatabase.defaultsSuite("WSurf.OnboardingModelTests.settings.\(UUID().uuidString)")
        let settingsDefaults = UserDefaults(suiteName: settingsSuite)!
        defer { settingsDefaults.removePersistentDomain(forName: settingsSuite) }
        let settings = BrowserSettings(defaults: settingsDefaults, appliesAppearanceGlobally: false)
        let model = OnboardingModel(defaults: defaults)

        model.beginIfNeeded()
        model.applyChoices(to: settings)

        #expect(settings.windowStyle == .standard)
    }

    @Test func setAsDefaultIsOfferedUntilWSurfIsTheDefaultBrowser() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var isDefault = false
        var requests = 0
        let model = OnboardingModel(
            defaults: defaults,
            defaultBrowserCheck: { isDefault },
            defaultBrowserRequest: {
                requests += 1
                return .answered
            }
        )

        #expect(!model.isDefaultBrowser)
        #expect(model.canRequestDefaultBrowser)

        isDefault = true
        #expect(model.canRequestDefaultBrowser, "Nothing is read before the screen asks")
        model.refreshDefaultBrowser()
        #expect(model.isDefaultBrowser)
        #expect(!model.canRequestDefaultBrowser)
        // Disabled means disabled: a request now must never reach the system.
        model.requestDefaultBrowser()
        for _ in 0..<5 {
            await Task.yield()
        }
        #expect(requests == 0)

        isDefault = false
        model.refreshDefaultBrowser()
        #expect(model.canRequestDefaultBrowser)
        model.requestDefaultBrowser()
        #expect(await waitUntil { requests == 1 })
    }

    @Test func openApplePasswordsLaunchesThroughInjectedHandlerAndTracksAvailability() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var launches = 0
        var available = true
        let model = OnboardingModel(
            defaults: defaults,
            applePasswordsLauncher: {
                launches += 1
                return available
            }
        )

        #expect(!model.applePasswordsUnavailable)

        model.openApplePasswords()
        #expect(await waitUntil { launches == 1 })
        #expect(!model.applePasswordsUnavailable)

        available = false
        model.openApplePasswords()
        #expect(await waitUntil { launches == 2 && model.applePasswordsUnavailable })

        available = true
        model.openApplePasswords()
        #expect(await waitUntil { launches == 3 && !model.applePasswordsUnavailable })
    }

    @Test func replayResetsIntroAndPreservesExistingSettingsUntilChanged() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = OnboardingModel(defaults: defaults)

        #expect(model.replayGeneration == 0)
        model.beginIfNeeded()
        model.markIntroPlayed()
        model.finish()
        #expect(!model.isPresented)
        #expect(model.hasPlayedIntro)

        model.replay(currentProviderID: ProviderCatalog.appleOnDevice.id)
        #expect(model.isPresented)
        #expect(model.isReplaying)
        #expect(model.replayGeneration == 1)
        #expect(!model.hasPlayedIntro)
        #expect(model.step == .welcome)
        #expect(model.modelChoice == .onDevice)
        #expect(!model.shouldApplyModelChoice)
        #expect(model.windowStyleChoice == nil)

        // Re-tapping the already active choice keeps model settings untouched.
        model.selectModelChoice(.onDevice)
        #expect(!model.shouldApplyModelChoice)

        model.selectModelChoice(.remote)
        #expect(model.shouldApplyModelChoice)
        #expect(model.modelChoice == .remote)

        // Returning to the original choice cancels the pending change.
        model.selectModelChoice(.onDevice)
        #expect(!model.shouldApplyModelChoice)

        // Replaying again while already on .welcome bumps replayGeneration and resets the intro.
        model.markIntroPlayed()
        model.replay(currentProviderID: ProviderCatalog.appleOnDevice.id)
        #expect(model.replayGeneration == 2)
        #expect(!model.hasPlayedIntro)
        #expect(model.step == .welcome)

        model.windowStyleChoice = .minimal
        model.finish()
        #expect(!model.isPresented)
        #expect(!model.isReplaying)
        #expect(!model.didChangeModelChoice)
        #expect(model.windowStyleChoice == nil)
        #expect(model.step == nil)

        let reopened = OnboardingModel(defaults: defaults)
        reopened.beginIfNeeded()
        #expect(!reopened.isPresented)

        model.replay(currentProviderID: "anthropic")
        #expect(model.replayGeneration == 3)
        #expect(model.modelChoice == .remote)
        #expect(!model.shouldApplyModelChoice)

        model.selectModelChoice(.remote)
        #expect(!model.shouldApplyModelChoice)
        model.selectModelChoice(.onDevice)
        #expect(model.shouldApplyModelChoice)
    }

    @Test func replayingDuringIncompleteFirstRunKeepsChoicesAndReplaysIntro() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = OnboardingModel(defaults: defaults)

        model.beginIfNeeded()
        model.markIntroPlayed()
        model.advance()
        model.advance()
        model.selectModelChoice(.remote)
        model.advance()
        #expect(model.step == .mcp)
        model.advance()
        #expect(model.step == .layout)
        model.windowStyleChoice = .minimal

        model.replay(currentProviderID: ProviderCatalog.appleOnDevice.id)
        #expect(model.isPresented)
        #expect(!model.isReplaying)
        #expect(model.replayGeneration == 1)
        #expect(!model.hasPlayedIntro)
        #expect(model.step == .welcome)
        #expect(model.shouldApplyModelChoice)
        #expect(model.modelChoice == .remote)
        #expect(model.windowStyleChoice == .minimal)
    }

    @Test func tourScenesCycleAcrossAllFiveBeatsInOrder() {
        let scenes = OnboardingTourScene.allCases
        #expect(scenes == [.tabs, .sleeping, .shared, .vault, .mcp])
        let expectedNext = Array(scenes.dropFirst()) + [scenes[0]]
        for (scene, nextScene) in zip(scenes, expectedNext) {
            #expect(scene.next == nextScene)
        }
    }

    private func makeDefaults() -> (UserDefaults, String) {
        let suite = AppDatabase.defaultsSuite("WSurf.OnboardingModelTests.\(UUID().uuidString)")
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }
}
