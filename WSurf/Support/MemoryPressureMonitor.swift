// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import Dispatch
import Foundation

@MainActor
final class MemoryPressureMonitor {
    enum Level: Sendable {
        case warning
        case critical
    }

    var onPressure: ((Level) -> Void)?
    var onNormal: (() -> Void)?

    private var source: (any DispatchSourceMemoryPressure)?

    func start() {
        guard source == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: onNormal == nil ? [.warning, .critical] : [.normal, .warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let data = self.source?.data else { return }
                if data.contains(.critical) {
                    self.onPressure?(.critical)
                } else if data.contains(.warning) {
                    self.onPressure?(.warning)
                } else if data.contains(.normal) {
                    self.onNormal?()
                }
            }
        }
        source.resume()
        self.source = source
    }

    func stop() {
        source?.cancel()
        source = nil
    }

    deinit {
        source?.cancel()
    }
}
