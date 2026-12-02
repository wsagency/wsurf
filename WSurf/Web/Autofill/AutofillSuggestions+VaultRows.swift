// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation
import WSurfVault

/// What the dropdown offers from the credentials vault, and after a fill, decided before anything is read.
extension AutofillSuggestions {
    /// Each lookup starts with fresh grants and reads only unlocked vaults in the request's scope.
    /// Exact matches lead. Sibling logins or codes open through a separate row. A locked vault offers an unlock.
    /// The carry-over lookup can invalidate a previous pick, so it runs only after the page and presentation are verified.
    func managerSuggestions(for request: Request, origin: String, presentation: UUID) async -> [AutofillSuggestion]? {
        let context = request.context
        request.grants = [:]; request.rows = [:]; request.siblingRows = []; request.siblings = []; request.actions = [:]
        request.isLocked = false
        request.allLogins = []; request.crossOriginRows = []
        guard !request.generationOnly, !context.profile.isPrivate, request.matchesPage,
              CredentialAccountSelection.origin(for: request.frameURL) == origin else { return nil }
        // Vaults in ordinal order; a vault the listing does not know (or a locked one) is never read.
        let listing = (try? await request.vaultScope.listing()) ?? []
        let unlocked = request.vaultScope.unlockedManagers
        struct Read {
            let manager: CredentialManager
            let epoch: UInt64
            /// Who each credential is and which secrets it holds, never a secret: one is read only for a pick (`managerAccount`).
            let candidates: AutofillCandidates
            let label: String
            /// What the vault's uses on this website are kept under (`AutofillLastUsed`); `nil` orders nothing.
            let uses: ImportMemoryKey?
        }
        var reads: [Read] = []
        for vault in listing.sorted(by: { $0.ordinal < $1.ordinal }) {
            guard request.matchesPage else { return nil }
            if let manager = unlocked.first(where: { $0.vaultID == vault.vaultID }), let epoch = manager.authorizationEpoch,
               let candidates = try? await manager.autofillCandidates(), manager.authorizationEpoch == epoch {
                let uses = try? await manager.importMemoryKey()
                reads.append(Read(manager: manager, epoch: epoch, candidates: candidates, label: vault.label, uses: uses))
            }
        }
        guard !reads.isEmpty else {
            // Nothing is read from a locked vault: the one row only offers to unlock.
            guard await Self.allVaultsLocked(in: request.vaultScope), request.matchesPage,
                  presentation == presentationID, requests[ObjectIdentifier(request.page)] === request else { return nil }
            request.isLocked = true
            return Self.unlockRow(for: request, origin: origin)
        }
        guard request.matchesPage, reads.allSatisfy({ $0.manager.authorizationEpoch == $0.epoch }),
              presentation == presentationID, requests[ObjectIdentifier(request.page)] === request else { return nil }
        request.grants = Dictionary(
            uniqueKeysWithValues: reads.map { ($0.manager.vaultID, Request.Grant(epoch: $0.epoch, revision: $0.candidates.revision)) })
        if request.field == .password, !request.vaultScope.isRestricted {
            request.allLogins = reads.flatMap { read in
                Self.searchableLogins(
                    read.candidates.candidates, vaultID: read.manager.vaultID, label: reads.count > 1 ? read.label : nil, origin: origin
                )
            }
        }
        // Frame, focus and field must still be the ones asked about before the pick is read (and possibly invalidated).
        guard (try? await validate(request, in: request.page, requiresFocus: true)) != nil,
              presentation == presentationID, requests[ObjectIdentifier(request.page)] === request else { return nil }
        // The earlier pick belongs to a process-unique lease. Ask with its owner's epoch while that lease is live.
        let session = AutofillSaveCoordinator.shared.session(for: request.page)
        let owner = reads.first { $0.epoch == session?.username?.epoch } ?? reads[0]
        let entered = session?.usernameForDisplayHint(request.enteredUsername, origin: origin)
        let pinned = session?.selectedAccount(in: request.page, origin: origin, enteredUsername: entered, epoch: owner.epoch)
        let lastUsed = context.autofillLastUsed
        let result = CredentialAccountSelection.listed(
            in: reads.map {
                (id: $0.manager.vaultID, label: reads.count > 1 ? $0.label : nil, accounts: $0.candidates.candidates)
            },
            origin: origin, pageURL: request.topURL, entered: request.enteredUsername, field: request.field,
            isUsernameField: request.typeToSearch, pinned: pinned.map { (owner.manager.vaultID, $0) }
        ) { vault, account in
            lastUsed.date(reads.first { $0.manager.vaultID == vault }?.uses, account: account, origin: origin)
        }.map { row in
            let rowID = UUID()
            request.rows[rowID] = (row.vault, row.account)
            return AutofillSuggestion(id: rowID, title: row.title, detail: row.detail, origin: origin)
        }
        let anotherIsLocked = listing.contains { vault in
            !unlocked.contains { $0.vaultID == vault.vaultID && $0.isUnlocked }
        }
        if !result.isEmpty {
            return anotherIsLocked ? result + Self.unlockRow(for: request, origin: origin) : result
        }
        var siblings: [AutofillSuggestion] = []
        for read in reads {
            for (account, website) in CredentialAccountSelection.siblings(
                in: read.candidates.candidates, origin: origin, entered: request.enteredUsername, field: request.field
            ) {
                let rowID = UUID()
                request.rows[rowID] = (read.manager.vaultID, account.id)
                request.siblingRows.insert(rowID)
                // A sibling row says which website the account is saved for, that it is a code, and with several vaults open, which vault.
                let code = request.field == .totp ? String(localized: "Verification code") : nil
                let detail = [String(website.dropFirst("https://".count)), code, reads.count > 1 ? read.label : nil]
                    .compactMap { $0 }.joined(separator: " · ")
                siblings.append(AutofillSuggestion(
                    id: rowID, title: CredentialAccountSelection.title(account, origin: website), detail: detail, origin: origin
                ))
            }
        }
        guard case .siblings(let site) = CredentialDropdown.plan(
            exact: result.count, siblings: siblings.count, origin: origin, field: request.field
        ) else { return anotherIsLocked ? Self.unlockRow(for: request, origin: origin) : [] }
        request.siblings = siblings
        let rowID = UUID()
        request.actions[rowID] = .siblings
        let row = AutofillSuggestion(id: rowID, title: String(localized: "Check other logins for *.\(site)"), detail: "", origin: origin)
        return anotherIsLocked ? [row] + Self.unlockRow(for: request, origin: origin) : [row]
    }

    nonisolated struct SearchableLogin {
        let row: AutofillSuggestion
        let key: String
        let accountID: UUID
        let vaultID: UUID
        let crossOrigin: Bool
    }

    /// The all-logins search reads only candidate metadata from the unlocked profile vaults.
    private nonisolated static func searchableLogins(
        _ accounts: [AutofillCandidate], vaultID: UUID, label: String?, origin: String
    ) -> [SearchableLogin] {
        let logins = accounts.compactMap { account -> SearchableLogin? in
            guard !account.usernameIsConcealed, account.hasPassword || !account.username.isEmpty else { return nil }
            let hosts = account.origins.compactMap(WebsiteLookalike.displayHost(of:))
            let title = [account.displayName, hosts.first, account.username]
                .compactMap { $0?.displaySafe }.first { !$0.isEmpty } ?? String(localized: "Credential")
            let detail = [account.username.displaySafe, hosts.first, label]
                .compactMap { $0?.displaySafe }.filter { !$0.isEmpty && $0 != title }.joined(separator: " · ")
            let key = AutofillSuggestionSearch.fold(([title, account.username] + hosts).joined(separator: "\n"))
            let suggestion = AutofillSuggestion(id: UUID(), title: title, detail: detail, origin: origin)
            return SearchableLogin(row: suggestion, key: key, accountID: account.id, vaultID: vaultID, crossOrigin: !account.origins.contains(origin))
        }
        return logins.sorted { lhs, rhs in
            if lhs.crossOrigin != rhs.crossOrigin {
                return !lhs.crossOrigin
            }
            return lhs.row.title.localizedStandardCompare(rhs.row.title) == .orderedAscending
        }
    }

    /// The action offers the Space's locked vaults without reading them. Unlocked logins stay available.
    static func unlockRow(for request: Request, origin: String) -> [AutofillSuggestion] {
        let rowID = UUID()
        request.actions[rowID] = .unlock
        return [AutofillSuggestion(id: rowID, title: String(localized: "Unlock Credentials…"), detail: "", origin: origin)]
    }

    /// Whether the profile has vaults and every one of them is locked. The dropdown then offers to unlock and reads nothing.
    static func allVaultsLocked(of profile: Profile) async -> Bool {
        await allVaultsLocked(in: .profile(profile))
    }

    static func allVaultsLocked(in scope: BrowserVaultScope) async -> Bool {
        guard let listing = try? await scope.listing(), !listing.isEmpty else { return false }
        let unlocked = Set(scope.unlockedManagers.map(\.vaultID))
        return !listing.contains { unlocked.contains($0.vaultID) }
    }

    /// What a card or address field is offered from the credentials vault, decided before anything is read: nothing in a tab the
    /// assistant or a connected app controls (so no agent can have one filled into a page it reads), one row that only unlocks while
    /// every vault of the profile is locked, and otherwise the unlocked vaults' cards or addresses.
    nonisolated enum VaultItemRows: Equatable {
        case none, unlock, items
    }

    nonisolated static func vaultItemRows(kind: AutofillSaveKind, underAssistantControl: Bool, allVaultsLocked: Bool) -> VaultItemRows {
        guard kind != .password, !underAssistantControl else { return .none }
        return allVaultsLocked ? .unlock : .items
    }

    /// Follow the manual pick's association rules for an unrelated website.
    func offerWebsiteAfterFill(_ id: UUID, request: Request, in page: BrowserPage) {
        let crossOrigin = request.crossOriginRows.contains(id)
        guard crossOrigin || Self.offersWebsiteAfterFill(kind: request.kind, fromSiblingRow: request.siblingRows.contains(id)),
              (try? requireAuthority(request, in: page)) != nil, let picked = request.rows[id], let epoch = request.grants[picked.vaultID]?.epoch,
              let origin = SavedPassword.origin(for: request.frameURL),
              let session = AutofillSaveCoordinator.shared.session(for: page) else { return }
        if crossOrigin {
            // A submit after a manual search pick must not create a duplicate in the vault.
            session.manualPick = .init(accountID: picked.accountID, epoch: epoch, origin: origin, deadline: .now.advanced(by: .seconds(300)))
        }
        let documentID = request.documentID
        Task { await session.offerWebsite(accountID: picked.accountID, epoch: epoch, origin: origin, documentID: documentID, manual: crossOrigin) }
    }

    /// After a fill from "Check other logins", a login or a verification code alike, the page's website is offered to that credential
    /// ("Add Website"), so the next time it is an exact match. Nothing else offers it here.
    nonisolated static func offersWebsiteAfterFill(kind: AutofillSaveKind, fromSiblingRow: Bool) -> Bool {
        kind == .password && fromSiblingRow
    }
}
