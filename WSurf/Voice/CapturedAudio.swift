// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND MIT
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: MIT. See NOTICE.

import AVFAudio

nonisolated struct CapturedAudio: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}
