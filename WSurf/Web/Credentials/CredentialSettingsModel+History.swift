// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import Foundation
import WSurfVault

/// The History panel beside the editor (spec §14.1): a credential's earlier versions, read-only. Copying a value into the draft
/// changes only the draft; saving is the ordinary commit, which keeps the value it replaces as a new earlier version. Everything
/// decrypted lives in the authorization session (`HistoryState`), so a lock or another unlock drops it.
extension CredentialSettingsModel {
    var history: HistoryState? {
        live?.history
    }

    /// Opens History for `accountID`: starts editing it unless the editor is already on it, then reads the newest earlier values.
    /// A vault that changed since the draft opened is refused, so the versions always describe the stored credential the draft is
    /// based on.
    func openHistory(accountID: UUID) async throws {
        if draft?.accountID != accountID {
            try await beginEditing(accountID: accountID)
        }
        guard let live, let draft = live.draft, draft.accountID == accountID, let manager else { throw CredentialVaultError.unauthorized }
        let (epoch, snapshot) = try await authorizedSnapshot(epoch: live.epoch)
        guard let current = snapshot.accounts.first(where: { $0.id == accountID }) else { throw CredentialVaultError.invalidData }
        guard snapshot.revision == draft.revision else { throw CredentialVaultError.staleRevision }
        let page = try await manager.revisionValuePage(accountID: accountID, after: nil)
        let versions = try await Self.versions(current: current, revisions: page.items)
        try update(epoch) {
            guard $0.draft?.accountID == accountID else { return }
            $0.history = HistoryState(accountID: accountID, revision: snapshot.revision, values: page.items, next: page.next, versions: versions)
        }
    }

    /// The next page of older values, appended to what is loaded. A page that no longer follows the one shown (History closed or
    /// reopened meanwhile) is dropped.
    func loadOlderVersions() async throws {
        guard let live, let state = live.history, let after = state.next, let manager, let current = state.versions.first?.account else { return }
        let page = try await manager.revisionValuePage(accountID: state.accountID, after: after)
        try Task.checkCancellation()
        let known = Set(state.values.map(\.item.id))
        let values = state.values + page.items.filter { !known.contains($0.item.id) }
        let versions = try await Self.versions(current: current, revisions: values)
        // Values shown unmasked were shown under a Touch ID check of what was loaded then; an older card or document loaded now is
        // masked again until it is shown with its own check. So is an older password while the editor has not answered its prompt
        // (a password replaced or saved under another username stays in History): Show Secrets is offered again, and asks.
        let addsSensitive = versions.contains { Self.holdsSensitiveItems($0) } && !state.versions.contains { Self.holdsSensitiveItems($0) }
        let holdsPasswords = versions.contains { $0.account.password != nil }
        try update(live.epoch) { session in
            guard session.history?.accountID == state.accountID, session.history?.next == after else { return }
            session.history?.values = values
            session.history?.next = page.next
            session.history?.versions = versions
            if addsSensitive || (holdsPasswords && !session.editorIsVerified) {
                session.history?.revealsSecrets = false
            }
        }
    }

    /// Whether History shows passwords as they are: after Show Secrets, and only while the editor has answered its one prompt
    /// (`+PasswordPrivacy`). Notes, items and a concealed username follow Show Secrets alone.
    var historyShowsPasswords: Bool {
        history?.revealsSecrets == true && editorIsVerified
    }

    /// Shows `id` (a version's `id`, `nil` for the current one) against the draft. An id History does not list changes nothing.
    func selectVersion(_ id: UUID?) {
        guard let live, live.history?.versions.contains(where: { $0.id == id }) == true else { return }
        try? update(live.epoch) { $0.history?.selected = id }
    }

    /// Unmasks the passwords, notes and items History shows. The current unlock is the authority, as for every other Show: the vault
    /// is read under it. A password, the draft's own included, needs the editor's one prompt (`+PasswordPrivacy`); a version that held
    /// a card or an identity document asks every time, whether or not the editor was verified. Both are one prompt, asked before the
    /// read, and an answer to either counts as the editor's, so a card's prompt to an editor not yet verified names passwords too.
    /// Passwords show only while the editor is verified (`historyShowsPasswords`).
    func revealHistorySecrets() async throws {
        guard let live, let history = live.history else { throw CredentialVaultError.invalidData }
        let generation = revealGeneration
        let editor = live.editor
        let holdsPasswords = history.versions.contains { $0.account.password != nil } || live.draft?.password?.isEmpty == false
        let asksForPasswords = holdsPasswords && !live.editorIsVerified
        let asksForItems = history.versions.contains(where: Self.holdsSensitiveItems)
        if asksForItems || asksForPasswords {
            let reason = if asksForItems && !live.editorIsVerified {
                String(localized: "show saved passwords, cards and documents")
            } else if asksForItems {
                String(localized: "show saved cards, documents and hidden fields")
            } else {
                String(localized: "show or copy a saved password or verification code")
            }
            guard try await verifyOwner(reason) == live.epoch else { throw CredentialVaultError.unauthorized }
            guard generation == revealGeneration else { return }
            try markVerified(editor, epoch: live.epoch)
        }
        let (epoch, _) = try await authorizedSnapshot(epoch: live.epoch)
        guard generation == revealGeneration else { return }
        try update(epoch) {
            guard $0.editor == editor else { return }
            $0.history?.revealsSecrets = true
        }
        guard self.live?.editor == editor else { throw CredentialVaultError.unauthorized }
    }

    private static func holdsSensitiveItems(_ version: CredentialVersion) -> Bool {
        version.account.secureItems?.contains(where: \.isSensitive) == true
    }

    func hideHistorySecrets() {
        guard let live else { return }
        try? update(live.epoch) { $0.history?.revealsSecrets = false }
    }

    /// Puts one part of a version into the draft. Nothing is written until the user chooses Save. Items go through `copyItemsToDraft`.
    func copyToDraft(_ field: CredentialHistoryField, from versionID: UUID?) {
        guard field != .secureItems, let version = live?.history?.versions.first(where: { $0.id == versionID }) else { return }
        draft?.take(field, from: version.account)
    }

    /// Puts a version's cards and other items into the draft. A card or an identity document asks for Touch ID first: the editor was
    /// opened without it when the credential holds none now, and the draft shows and copies what it holds without asking again.
    func copyItemsToDraft(from versionID: UUID?) async throws {
        guard let live, let version = live.history?.versions.first(where: { $0.id == versionID }) else { return }
        try await verifySensitiveItems(of: version.account)
        guard self.live?.epoch == live.epoch, self.live?.history?.versions.contains(where: { $0.id == versionID }) == true else {
            throw CredentialVaultError.unauthorized
        }
        draft?.take(.secureItems, from: version.account)
    }

    /// Closes History and drops what it decrypted; the editor stays open.
    func closeHistory() {
        guard let live else { return }
        try? update(live.epoch) { $0.history = nil }
    }

    /// Rebuilt away from the main actor: a note can be megabytes, and a page holds up to 50 values.
    private static func versions(current: CredentialAccount, revisions: [RevisionValue]) async throws -> [CredentialVersion] {
        try await Task.detached { try CredentialHistory.versions(current: current, revisions: revisions) }.value
    }
}
