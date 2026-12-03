// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import Foundation
import WSurfVault

/// What the dropdown offers from the credentials vault, and after a fill, decided before anything is read.
extension AutofillSuggestions {
    func manager(for request: Request, vault vaultID: UUID) -> CredentialManager? {
        guard request.matchesPage, let epoch = request.grants[vaultID]?.epoch else { return nil }
        return CredentialPicker.manager(in: request.vaultScope, vaultID: vaultID, epoch: epoch)
    }

    /// Every vault the request read still has the lease and content that supplied its rows.
    func managersAreCurrent(for request: Request) -> Bool {
        !request.grants.isEmpty && request.grants.allSatisfy { vault, grant in
            guard let manager = manager(for: request, vault: vault) else { return false }
            return grant.generation.map { manager.stableGeneration == $0 } ?? true
        }
    }

    /// What may be delivered for the row `rowID` now: the picked credential's one secret for the request's field
    /// (`autofillLogin`), read from the vault that owns the row at the revision the choice was shown under; the credential must
    /// still be there, still be associated with this origin (a sibling row: with a sibling website of it), and the vault must be the
    /// same unlock. The returned generation is the vault content generation the answer is valid for: it was available (no write in
    /// flight) before the read and is unchanged after it, and the caller must see it unchanged again immediately before delivering.
    func managerAccount(
        _ rowID: UUID, request: Request, origin: String
    ) async throws -> (manager: CredentialManager, login: AutofillLogin, generation: UInt64) {
        guard let row = request.rows[rowID], let manager = manager(for: request, vault: row.vaultID),
              let grant = request.grants[row.vaultID],
              CredentialAccountSelection.origin(for: request.frameURL) == origin,
              let generation = manager.stableGeneration else { throw ContactAutofillError.changedPage }
        let login: AutofillLogin
        do {
            login = try await manager.autofillLogin(
                accountID: row.accountID, field: request.field == .totp ? .totp : .password, expectedRevision: grant.revision
            )
        } catch CredentialVaultError.staleRevision {
            // A write since the row was shown, or the credential is gone: as before, the page changed.
            throw ContactAutofillError.changedPage
        }
        guard manager.authorizationEpoch == grant.epoch, manager.stableGeneration == generation,
              login.candidate.origins.contains(origin)
                || (request.siblingRows.contains(rowID) && CredentialAccountSelection.isSibling(login.candidate, of: origin))
                || (request.crossOriginRows.contains(rowID) && request.field == .password && !request.vaultScope.isRestricted) else {
            throw ContactAutofillError.changedPage
        }
        return (manager, login, generation)
    }

    /// A card or contact still in the old Keychain lists (until their move into the vault is confirmed), read before `fill`'s final
    /// checks. The card list asks for Touch ID itself.
    func keychainFields(_ id: UUID, request: Request) async throws -> [String: Any] {
        guard request.matchesPage, !request.vaultScope.isRestricted else { throw ContactAutofillError.changedPage }
        switch request.kind {
        case .password:
            return [:]
        case .card:
            guard let card = try await AutofillVaults.cards(for: request.context.profile.id).cards().first(where: { $0.id == id }), !card.isExpired() else { throw PaymentCardError.noField }
            return ["number": card.number, "cardholder": card.cardholder, "securityCode": card.securityCode ?? "", "month": card.month ?? 0, "year": card.year ?? 0]
        case .contact:
            guard let contact = try await AutofillVaults.contacts(for: request.context.profile.id).records().first(where: { $0.id == id }) else { throw ContactAutofillError.noField }
            return contact.fields
        }
    }

    /// Each lookup starts with fresh grants and reads only unlocked vaults in the request's scope.
    /// Exact matches lead. Sibling logins or codes open through a separate row. A locked vault offers an unlock.
    /// The carry-over lookup can invalidate a previous pick, so it runs only after the page and presentation are verified.
    func managerSuggestions(for request: Request, origin: String, presentation: UUID) async -> [AutofillSuggestion]? {
        let context = request.context
        request.grants = [:]; request.rows = [:]; request.siblingRows = []; request.siblings = []; request.actions = [:]
        request.isLocked = false
        request.allLogins = []; request.crossOriginRows = []; request.crossOriginNotices = [:]; request.confirmedCrossOriginRow = nil
        guard !request.generationOnly, !context.profile.isPrivate, request.matchesPage,
              CredentialAccountSelection.origin(for: request.frameURL) == origin else { return nil }
        // Vaults in ordinal order; a vault the listing does not know (or a locked one) is never read.
        let listing = (try? await request.vaultScope.listing()) ?? []
        let unlocked = request.vaultScope.unlockedManagers
        struct Read {
            let manager: CredentialManager
            let epoch: UInt64
            let generation: UInt64
            /// Who each credential is and which secrets it holds, never a secret: one is read only for a pick (`managerAccount`).
            let candidates: AutofillCandidates
            let label: String
            /// What the vault's uses on this website are kept under (`AutofillLastUsed`); `nil` orders nothing.
            let uses: ImportMemoryKey?
        }
        var reads: [Read] = []
        for vault in listing.sorted(by: { $0.ordinal < $1.ordinal }) {
            guard request.matchesPage else { return nil }
            guard let manager = unlocked.first(where: { $0.vaultID == vault.vaultID }),
                  let epoch = manager.authorizationEpoch, let generation = manager.stableGeneration,
                  let candidates = try? await manager.autofillCandidates() else { continue }
            let uses = try? await manager.importMemoryKey()
            guard manager.authorizationEpoch == epoch, manager.stableGeneration == generation else { continue }
            reads.append(Read(manager: manager, epoch: epoch, generation: generation, candidates: candidates, label: vault.label, uses: uses))
        }
        guard !reads.isEmpty else {
            // Nothing is read from a locked vault: the one row only offers to unlock.
            guard await Self.allVaultsLocked(in: request.vaultScope), request.matchesPage,
                  presentation == presentationID, requests[ObjectIdentifier(request.page)] === request else { return nil }
            request.isLocked = true
            return Self.unlockRow(for: request, origin: origin)
        }
        guard request.matchesPage, reads.allSatisfy({ $0.manager.authorizationEpoch == $0.epoch && $0.manager.stableGeneration == $0.generation }),
              presentation == presentationID, requests[ObjectIdentifier(request.page)] === request else { return nil }
        request.grants = Dictionary(
            uniqueKeysWithValues: reads.map {
                ($0.manager.vaultID, Request.Grant(epoch: $0.epoch, revision: $0.candidates.revision, generation: $0.generation))
            }
        )
        if request.field == .password, !request.vaultScope.isRestricted {
            request.allLogins = reads.flatMap { read in
                Self.searchableLogins(
                    read.candidates.candidates, vaultID: read.manager.vaultID, label: reads.count > 1 ? read.label : nil, origin: origin
                )
            }.sorted(by: SearchableLogin.precedes)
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
        let siblings = reads.flatMap {
            siblingSuggestions($0.candidates.candidates, vaultID: $0.manager.vaultID, label: reads.count > 1 ? $0.label : nil,
                               origin: origin, request: request)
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

    func siblingSuggestions(
        _ candidates: [AutofillCandidate], vaultID: UUID, label: String?, origin: String, request: Request
    ) -> [AutofillSuggestion] {
        CredentialAccountSelection.siblings(in: candidates, origin: origin, entered: request.enteredUsername, field: request.field).map { account, website in
            let rowID = UUID()
            request.rows[rowID] = (vaultID, account.id)
            request.siblingRows.insert(rowID)
            let code = request.field == .totp ? String(localized: "Verification code") : nil
            let detail = [WebsiteLookalike.displayHost(of: website), code, label].compactMap { $0 }.joined(separator: " · ")
            let title = CredentialAccountSelection.title(account, origin: website).displaySafe
            if request.field == .password {
                let name = account.displayName?.displaySafe ?? ""
                request.crossOriginNotices[rowID] = CrossOriginNotice(
                    account: name.isEmpty ? title : name, detail: !account.usernameIsConcealed && name != title && !name.isEmpty ? title : "",
                    savedOrigins: account.origins
                )
            }
            return AutofillSuggestion(id: rowID, title: title, detail: detail, origin: origin)
        }
    }

    nonisolated struct SearchableLogin {
        let row: AutofillSuggestion
        let key: String
        let accountID: UUID
        let vaultID: UUID
        let siteRank: Int
        let savedOrigins: [String]
        var crossOrigin: Bool {
            siteRank != 0
        }
        let username: String

        var notice: CrossOriginNotice {
            CrossOriginNotice(account: row.title, detail: username == row.title ? "" : username, savedOrigins: savedOrigins)
        }

        static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
            if lhs.siteRank != rhs.siteRank {
                return lhs.siteRank < rhs.siteRank
            }
            return lhs.row.title.localizedStandardCompare(rhs.row.title) == .orderedAscending
        }
    }

    /// The all-logins search reads only candidate metadata from the unlocked profile vaults.
    private nonisolated static func searchableLogins(
        _ accounts: [AutofillCandidate], vaultID: UUID, label: String?, origin: String
    ) -> [SearchableLogin] {
        let receivingSite = CredentialAccountSelection.site(of: origin)
        var sites = ImportDuplicates.Sites()
        return accounts.compactMap { account -> SearchableLogin? in
            guard !account.usernameIsConcealed, account.hasPassword || !account.username.isEmpty else { return nil }
            let hosts = account.origins.compactMap(WebsiteLookalike.displayHost(of:))
            let title = [account.displayName, hosts.first, account.username]
                .compactMap { $0?.displaySafe }.first { !$0.isEmpty } ?? String(localized: "Credential")
            let detail = [account.username.displaySafe, hosts.first, label]
                .compactMap { $0?.displaySafe }.filter { !$0.isEmpty && $0 != title }.joined(separator: " · ")
            let key = AutofillSuggestionSearch.fold(([title, account.username] + hosts).joined(separator: "\n"))
            let suggestion = AutofillSuggestion(id: UUID(), title: title, detail: detail, origin: origin)
            let rank: Int
            if account.origins.contains(origin) {
                rank = 0
            } else if let receivingSite, account.origins.contains(where: { sites.site(ofOrigin: $0) == receivingSite }) {
                rank = 1
            } else {
                rank = 2
            }
            return SearchableLogin(
                row: suggestion, key: key, accountID: account.id, vaultID: vaultID, siteRank: rank,
                savedOrigins: account.origins, username: account.username.displaySafe
            )
        }
    }

    nonisolated struct CrossOriginNotice {
        let account: String
        let detail: String
        let savedOrigins: [String]

        var savedHosts: [String] {
            savedOrigins.compactMap(WebsiteLookalike.displayHost(of:))
        }
    }

    /// Consent applies to one row of this live request. Recheck the real frame and its field after the user answers.
    func confirmCrossOrigin(
        _ notice: CrossOriginNotice?, rowID: UUID, request: Request, in page: BrowserPage,
        present: ((CrossOriginNotice, String, String?) async -> Bool)? = nil,
        validateTarget: (() async throws -> Void)? = nil
    ) async throws -> Bool {
        guard request.needsCrossOriginConsent(rowID) else { return true }
        guard let notice, let row = request.rows[rowID],
              let grant = request.grants[row.vaultID], let generation = grant.generation,
              let origin = SavedPassword.origin(for: request.frameURL), !notice.savedOrigins.contains(origin),
              let receivingHost = WebsiteLookalike.displayHost(of: origin), let window = page.window else { return false }
        try requireAuthority(request, in: page)
        let lookalike = WebsiteLookalike.imitated(by: origin, among: notice.savedOrigins)
        let accepted: Bool
        if let present {
            accepted = await present(notice, receivingHost, lookalike)
        } else {
            accepted = await CrossOriginFillConfirmation.present(
                notice: notice, receivingHost: receivingHost, lookalike: lookalike, in: window, page: page,
                vaultIDs: Set(request.grants.keys)
            )
        }
        guard accepted else { return false }
        if let validateTarget {
            try await validateTarget()
        } else {
            try await validate(request, in: page)
        }
        try requireAuthority(request, in: page)
        guard page.window === window,
              request.rows[rowID]?.vaultID == row.vaultID, request.rows[rowID]?.accountID == row.accountID,
              request.grants[row.vaultID] == grant,
              manager(for: request, vault: row.vaultID)?.stableGeneration == generation else {
            throw ContactAutofillError.changedPage
        }
        request.confirmedCrossOriginRow = rowID
        return true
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
