// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND MIT
// Linen portions: Apache-2.0; WSurf modifications: MIT. See NOTICE.

import SwiftUI

struct CommandPaletteGlass: View {
    let referenceHeight: CGFloat

    var body: some View {
        GeometryReader { geometry in
            Color.clear
                .frame(width: geometry.size.width, height: max(referenceHeight, geometry.size.height))
                .glassEffect(.regular, in: .rect(cornerRadius: Theme.Radius.panel, style: .continuous))
        }
        .clipShape(.rect(cornerRadius: Theme.Radius.panel, style: .continuous))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
