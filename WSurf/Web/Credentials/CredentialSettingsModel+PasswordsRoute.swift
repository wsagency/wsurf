// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import WSurfVault

extension CredentialSettingsModel {
    /// Refresh the current list under its existing authorization, preserving the window's Undo and Redo history.
    func refreshForPasswordRoute(while isCurrent: () -> Bool) async -> Bool {
        guard let manager, let current = live else { return false }
        let selection = vaultSelectionGeneration
        do {
            let (epoch, snapshot) = try await authorizedSnapshot(epoch: current.epoch)
            guard isCurrent(), self.manager === manager, vaultSelectionGeneration == selection, let live else { return false }
            if snapshot.revision > live.revision {
                try update(epoch) { $0.refresh(snapshot) }
            }
            return true
        } catch {
            guard self.manager === manager, vaultSelectionGeneration == selection,
                  authorizationEpoch == current.epoch || authorizationEpoch == nil else { return false }
            if noteClosed(error) {
                return false
            }
            switch error {
            case CredentialVaultError.unauthorized, CredentialVaultError.expired, CredentialStoreError.integrityFailure:
                dropLoadedVault()
            default:
                break
            }
            if isCurrent() {
                self.error = Self.message(for: error)
            }
            return false
        }
    }
}
