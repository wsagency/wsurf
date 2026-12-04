// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import Foundation
import WebKit

extension BrowserTab {
    func coverUntilPresented() {
        hasPresentedContent = false
        coverHold?.cancel()
        coverHold = nil
        awaitPresentation()
    }

    private func awaitPresentation() {
        guard let view = liveView, view.window != nil else { return }
        guard let native = view.webKit else {
            uncover()
            return
        }
        if (native.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value == 0 {
            uncover()
            return
        }
        guard native.responds(to: Self.presentationUpdateSelector),
              let method = native.method(for: Self.presentationUpdateSelector)
        else {
            uncover()
            return
        }
        let done: @convention(block) () -> Void = { [weak self, weak view] in
            MainActor.assumeIsolated {
                guard let self, let view, self.liveView === view else { return }
                if self.isArmingPresentation {
                    self.uncover()
                } else {
                    self.didPresentContent()
                }
            }
        }
        // This SPI returns void; invoke its block-taking IMP without perform's object-return ABI.
        typealias SchedulePresentationUpdate = @convention(c) (
            AnyObject,
            Selector,
            @convention(block) () -> Void
        ) -> Void
        let schedule = unsafeBitCast(method, to: SchedulePresentationUpdate.self)
        isArmingPresentation = true
        schedule(native, Self.presentationUpdateSelector, done)
        isArmingPresentation = false
    }

    func didPresentContent() {
        guard !hasPresentedContent, let view = liveView else { return }
        guard presentedFrameWouldFlash(view) else {
            uncover()
            return
        }
        if coverHold == nil {
            coverHold = Task { [weak self, presentationClock] in
                try? await presentationClock.sleep(for: Self.coverCeiling)
                guard !Task.isCancelled else { return }
                self?.uncover()
            }
        }
        awaitPresentation()
    }

    private func uncover() {
        guard !hasPresentedContent, let view = liveView else { return }
        coverHold?.cancel()
        coverHold = nil
        hasPresentedContent = true
        refreshCanvas(from: view)
        // A Chromium tab that has just been brought back or shown takes its band capture after it has settled.
        refreshPageColor(from: view, onShow: true)
    }

    private func presentedFrameWouldFlash(_ view: BrowserPage) -> Bool {
        Self.wouldFlash(
            painting: view.underPageBackgroundColor,
            inDark: view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        )
    }
}
