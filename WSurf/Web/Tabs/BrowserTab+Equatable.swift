// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

/// Identity, for Swift and for Objective-C collections alike. A class that is Equatable but not Hashable hashes to one constant
/// as the key of an `NSMapTable` (and the Swift runtime warns about it), so every lookup there walks all of the map's tabs.
extension BrowserTab: Hashable {
    nonisolated static func == (lhs: BrowserTab, rhs: BrowserTab) -> Bool {
        lhs === rhs
    }

    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}
