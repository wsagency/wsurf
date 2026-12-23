// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation

/// The two signatures share an Application Support directory, but never a CKSyncEngine cursor.
/// Only the session owner may claim a new directory. A transfer writes its marker last, after
/// verifying the destination and rebinding the local checkpoints with WSurf closed.
enum CloudSyncEnvironment: String {
    case development = "Development"
    case production = "Production"

    static let marker = "iCloudEnvironment"

    static func prepare(_ gate: CloudSyncGate.Inputs, in root: URL) -> Bool {
        guard CloudSyncGate.canOfferMacSync(gate),
              let label = gate.entitlement("com.apple.developer.icloud-container-environment") as? String,
              let signed = Self(rawValue: label),
              let push = gate.entitlement("com.apple.developer.aps-environment") as? String,
              signed.rawValue.lowercased() == push else { return false }
        do {
            let manager = FileManager.default
            let names = try manager.contentsOfDirectory(atPath: root.path)
            let markerURL = root.appending(path: marker)
            let expected = Data(signed.rawValue.utf8)
            if names.contains(marker) {
                let info = try markerURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink == false else { return false }
                return try Data(contentsOf: markerURL) == expected
            }
            guard !gate.tabsFlag, !gate.vaultFlag, !names.contains(where: { $0.lowercased().hasPrefix("icloud") }),
                  !hasVaultState(names), try !ProfileStore.hasCloudHistory(in: root) else { return false }
            if names.contains(where: { $0.lowercased() == "profiles" }) {
                let profiles = root.appending(path: "Profiles", directoryHint: .isDirectory)
                for entry in try manager.contentsOfDirectory(atPath: profiles.path) where UUID(uuidString: entry) != nil {
                    if try hasVaultState(manager.contentsOfDirectory(atPath: profiles.appending(path: entry).path)) {
                        return false
                    }
                }
            }
            try expected.write(to: markerURL, options: .withoutOverwriting)
            return true
        } catch {
            // Unreadable state, failed writes and ambiguous ownership all require review.
            return false
        }
    }

    private static func hasVaultState(_ names: [String]) -> Bool {
        names.contains { $0.lowercased().hasPrefix("credentials.sync") }
    }
}
