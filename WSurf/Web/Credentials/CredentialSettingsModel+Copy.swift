// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import Foundation
import WSurfVault

/// Copying a credential's values to the clipboard from the list, the editor and History. Every copy reads the vault under the
/// current unlock, like every Show: a locked vault or a stale authorization copies nothing, and a secret goes out with the
/// concealed marker (`deliver`). A password or a verification code asks for Touch ID before that read (`+PasswordPrivacy`), and so
/// does a hidden value of a card or an identity document.
extension CredentialSettingsModel {
    /// Puts one part of a credential on the clipboard. A draft or a History version copies only while the session it was read in
    /// is the current one. A History version never yields a verification code: its setup key stays out of the clipboard.
    /// `now` is read after the last suspension so a step boundary crossed while waiting yields the new code.
    func copy(
        _ part: CredentialCopyPart,
        of source: CredentialCopySource,
        now: @MainActor () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) async throws {
        var bound: UInt64?
        var editor: UUID?
        switch source {
        case .stored:
            bound = nil
        case .draft, .version:
            guard let live else { throw CredentialVaultError.unauthorized }
            bound = live.epoch
            editor = live.editor
        }
        // A password or a code asks first: from the list once, then not again for the 30 s `CopyGrace` window of a model that has one
        // (otherwise every time), in the editor and its History once per editor. An earlier version yields no code, so it asks for none.
        switch (part, source) {
        case (.password, .stored):
            bound = try await verifyOwnerForCopy(String(localized: "copy a saved password"))
        case (.code, .stored):
            bound = try await verifyOwnerForCopy(String(localized: "copy a verification code"))
        case (.password, .draft), (.code, .draft), (.password, .version):
            try await verifyEditor()
        default:
            break
        }
        // A card's or an ID document's hidden value asks on every copy from the list or History, also before the read. The editor
        // was opened with that authentication (`beginEditing`), so its own copies don't ask again.
        let asksForItem = asksToCopyHiddenValue(part, of: source)
        if asksForItem {
            let asked = try await verifyOwner(String(localized: "copy a saved card, document or hidden field"))
            guard bound == nil || bound == asked else { throw CredentialVaultError.unauthorized }
            bound = asked
        }
        let asksForUsername = part == .username && usernameIsConcealed(in: source)
        if asksForUsername {
            let asked = try await verifyOwner(String(localized: "copy a concealed username"))
            guard bound == nil || bound == asked else { throw CredentialVaultError.unauthorized }
            bound = asked
        }
        let (epoch, snapshot) = try await authorizedSnapshot(epoch: bound)
        // The editor the copy was asked from is still the open one, so its answer is the one that counts.
        if let editor, live?.editor != editor {
            throw CredentialVaultError.unauthorized
        }
        let parts = try copyParts(of: source, in: snapshot, epoch: epoch)
        // A hidden value that was not known to ask when the copy began was not asked for: nothing is copied, and the list catches
        // up, so the next copy asks.
        let usernameBecameConcealed = part == .username && parts.usernameIsConcealed && !asksForUsername
        if usernameBecameConcealed || (source != .draft && parts.isSensitive(part) && !asksForItem) {
            if case .stored = source {
                try update(epoch) { $0.refresh(snapshot) }
            }
            throw CredentialPromptError.listChanged
        }
        try deliver(epoch: epoch, notice: part.copiedNotice) { try parts.value(of: part, now: now) }
    }

    private func usernameIsConcealed(in source: CredentialCopySource) -> Bool {
        switch source {
        case .stored(let id):
            return live?.summaries.first(where: { $0.id == id })?.usernameIsConcealed == true
        case .draft:
            return live?.draft?.usernameIsConcealed == true
        case .version:
            guard let account = live?.history?.shown?.account else { return false }
            return CredentialCopyParts(account, allowsCode: false).usernameIsConcealed
        }
    }

    /// Whether copying `part` of `source` asks for Touch ID as a hidden value of a card or an identity document, judged before the
    /// vault is read: by the list's summary for a stored credential, by the version History shows for an earlier one.
    private func asksToCopyHiddenValue(_ part: CredentialCopyPart, of source: CredentialCopySource) -> Bool {
        guard case let .secureField(item, field) = part else { return false }
        switch source {
        case .stored(let id):
            return live?.summaries.first { $0.id == id }?.asksToCopy(item: item, field: field) == true
        case .version:
            guard let version = live?.history?.shown else { return false }
            return CredentialCopyParts(version.account, allowsCode: false).isSensitive(part)
        case .draft:
            return false
        }
    }

    private func copyParts(of source: CredentialCopySource, in snapshot: StoreSnapshot, epoch: UInt64) throws -> CredentialCopyParts {
        switch source {
        case .stored(let id):
            guard let account = snapshot.accounts.first(where: { $0.id == id }) else { throw CredentialVaultError.invalidData }
            return CredentialCopyParts(account)
        case .draft:
            guard let live, live.epoch == epoch else { throw CredentialVaultError.unauthorized }
            guard let draft = live.draft else { throw CredentialVaultError.invalidData }
            return CredentialCopyParts(draft)
        case .version:
            guard let live, live.epoch == epoch else { throw CredentialVaultError.unauthorized }
            guard let version = live.history?.shown else { throw CredentialVaultError.invalidData }
            return CredentialCopyParts(version.account, allowsCode: false)
        }
    }

    /// The one clipboard exit. `produce` runs first, so whatever it costs (a code calculation, a clock read)
    /// is over before the last authorization and cancellation check; a failure leaves the pasteboard untouched.
    /// A secret also carries the concealed marker, which clipboard managers skip.
    func deliver(epoch: UInt64, notice: LocalizedStringResource, _ produce: () throws -> CredentialCopyValue) throws {
        let value = try produce()
        try Task.checkCancellation()
        guard let manager, manager.authorizationEpoch == epoch else { throw CredentialVaultError.unauthorized }
        if value.isSecret {
            // For this Mac only, concealed, and gone after a minute, when this vault locks, or at quit, if still ours. A secret never
            // takes the plain path below.
            clipboard.copy(value.text, from: .vault(profile: manager.profileID, vault: manager.vaultID))
            showNotice(LocalizedStringResource("\(String(localized: notice)). It leaves the clipboard in a minute."))
        } else {
            pasteboard.declareTypes([.string], owner: nil)
            pasteboard.setString(value.text, forType: .string)
            showNotice(notice)
        }
    }
}
