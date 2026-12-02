// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation
import Observation
import WSurfVault

/// Tracks each profile's unlock and lock events and the vault IDs verified by its store.
@MainActor
@Observable
final class VaultStateChanges {
    static let shared = VaultStateChanges()
    private var counts: [UUID: UInt64] = [:]
    // This cache holds IDs only. Locking a vault does not remove it from the store's catalog.
    private var membership: [UUID: [UUID: Bool]] = [:]
    @ObservationIgnored private var listedProfiles: Set<UUID> = []
    @ObservationIgnored private var listingProfiles: Set<UUID> = []
    @ObservationIgnored private var retryListingAt: [UUID: ContinuousClock.Instant] = [:]

    func count(for profileID: UUID) -> UInt64 {
        counts[profileID, default: 0]
    }

    func note(_ profileID: UUID) {
        counts[profileID, default: 0] &+= 1
    }

    func containsVault(_ vaultID: UUID, in profile: Profile) -> Bool {
        let id = profile.id
        guard !CredentialManager.retiredProfiles.contains(id) else { return false }
        if let exists = membership[id]?[vaultID] {
            return exists
        }
        guard !listedProfiles.contains(id), retryListingAt[id].map({ $0 <= .now }) ?? true,
              listingProfiles.insert(id).inserted else { return false }
        Task {
            defer { listingProfiles.remove(id) }
            do {
                let store = try CredentialManager.store(for: profile)
                let listing = try await store.listing()
                guard !CredentialManager.retiredProfiles.contains(id) else { return }
                // A create or delete can commit while the listing is suspended. Keep the newer answer.
                var existing = membership[id] ?? [:]
                for vault in listing where existing[vault.vaultID] == nil {
                    existing[vault.vaultID] = true
                }
                listedProfiles.insert(id)
                membership[id] = existing
                BrowserProfileContext.vaultMembershipChanged()
            } catch {
                retryListingAt[id] = .now.advanced(by: .seconds(3))
            }
        }
        return false
    }

    func recordMembership(_ vaultID: UUID, profileID: UUID, exists: Bool) {
        guard !CredentialManager.retiredProfiles.contains(profileID) else { return }
        membership[profileID, default: [:]][vaultID] = exists
        BrowserProfileContext.vaultMembershipChanged()
    }

    func forgetMembership(_ profileID: UUID) {
        membership[profileID] = nil
        listedProfiles.remove(profileID)
        retryListingAt[profileID] = nil
        BrowserProfileContext.vaultMembershipChanged()
    }
}
