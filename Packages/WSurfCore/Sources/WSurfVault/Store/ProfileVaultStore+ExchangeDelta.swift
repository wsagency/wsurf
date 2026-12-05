// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation

/// Computes `CredentialExchangeDelta` off the main actor against the store snapshot, import memory key,
/// and revision history so large vaults never stall UI updates on `load`, `refresh` or `save`.
extension ProfileVaultStore {
    public func exchangeDeltaReport(
        vaultID: UUID,
        expectedRevision: UInt64,
        using access: VaultAccess
    ) async throws -> CredentialExchangeReport {
        let snapshot = try await snapshot(vaultID: vaultID, using: access)
        guard snapshot.revision == expectedRevision else { throw CredentialVaultError.staleRevision }
        let importMemoryKey = try importMemoryKey(vaultID: vaultID, using: access)
        let revisions = try await revisionLog(vaultID: vaultID, using: access)
        var deltas: [UUID: CredentialExchangeDelta] = [:]
        deltas.reserveCapacity(snapshot.accounts.count)
        for account in snapshot.accounts {
            deltas[account.id] = CredentialExchangeDelta(
                account: account,
                importMemoryKey: importMemoryKey,
                revisions: revisions[account.id] ?? []
            )
        }
        _ = try authorizedGrant(vaultID, access)
        return CredentialExchangeReport(vaultID: vaultID, revision: snapshot.revision, deltas: deltas)
    }
}
