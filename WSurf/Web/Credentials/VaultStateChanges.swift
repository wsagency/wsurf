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
    private var membership: [UUID: Set<UUID>] = [:]
    @ObservationIgnored private var monitors: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var revisions: [UUID: UInt64] = [:]

    func count(for profileID: UUID) -> UInt64 {
        counts[profileID, default: 0]
    }

    func note(_ profileID: UUID) {
        counts[profileID, default: 0] &+= 1
    }

    func containsVault(_ vaultID: UUID, in profile: Profile) -> Bool {
        let id = profile.id
        guard !CredentialManager.retiredProfiles.contains(id) else { return false }
        if monitors[id] == nil, let store = try? CredentialManager.store(for: profile) {
            monitorMembership(id, in: store)
        }
        return membership[id]?.contains(vaultID) == true
    }

    private func monitorMembership(_ id: UUID, in store: ProfileVaultStore) {
        monitors[id] = Task { [weak self] in
            var last: ProfileVaultStore.MembershipStamp?
            while !Task.isCancelled, self != nil {
                let stamp = await store.membershipStamp()
                if last != stamp {
                    let revision = self?.revisions[id]
                    let listing = try? await store.listing()
                    let after = await store.membershipStamp()
                    guard !Task.isCancelled, let self else { return }
                    // A local mutation or an external commit can race the listing. Retry a snapshot that crossed either one.
                    if revision == self.revisions[id], stamp == after {
                        self.publish(Set(listing?.map(\.vaultID) ?? []), for: id)
                        last = listing == nil ? nil : stamp
                    }
                }
                do {
                    try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(250))
                } catch { return }
            }
        }
    }

    func recordMembership(_ vaultID: UUID, profileID: UUID, exists: Bool) {
        guard !CredentialManager.retiredProfiles.contains(profileID) else { return }
        revisions[profileID, default: 0] &+= 1
        var ids = membership[profileID] ?? []
        if exists {
            ids.insert(vaultID)
        } else {
            ids.remove(vaultID)
        }
        publish(ids, for: profileID)
    }

    func forgetMembership(_ profileID: UUID) {
        monitors.removeValue(forKey: profileID)?.cancel()
        revisions[profileID] = nil
        membership[profileID] = nil
        BrowserProfileContext.vaultMembershipChanged()
    }

    private func publish(_ ids: Set<UUID>, for profileID: UUID) {
        guard membership[profileID] != ids else { return }
        membership[profileID] = ids
        BrowserProfileContext.vaultMembershipChanged()
    }
}
