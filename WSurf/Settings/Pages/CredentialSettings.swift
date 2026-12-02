// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WSurfVault

/// Settings > Autofill: a vault picker, then two tabs. Vault holds every entry of the selected vault by section (Logins, Identities,
/// Cards, Addresses, Contacts, Notes…) with Trash, plus Input History and, until they are moved, the offer to move the cards and
/// addresses saved on this Mac into the vault. Settings holds what autofill saves and fills, the vaults, unlock passkeys, import and
/// export.
struct CredentialSettings: View {
    /// How many credentials of a finished import are listed by name; the transfer message has the totals.
    private static let listedResults = 50
    @State var model: CredentialSettingsModel
    @State private var anchor = CredentialWindowAnchor()
    @State var showsCreateWarning = false
    @State var showsVaultMerge = false
    @State var showsMigrationConfirmation = false
    @State var showsTrash = false
    /// Always the Vault tab when the page opens, unless a Settings search result or a deep link names another place.
    @State private var tab = CredentialPageTab.vault
    @State var list: CredentialListState
    /// Which rows are selected and where the keyboard cursor is, for the credential list and the Trash.
    @State var selection: CredentialSelection
    @State private var work: Task<Void, Never>?
    @State private var exportContext: CredentialExportContext?
    /// The backup sheets and the decrypted backup between its password sheet and its review (`CredentialSettings+Backup`).
    @State var backupExport: VaultBackupExportContext?
    @State var backupImport: VaultBackupImportRequest?
    @State var pendingBackup: PendingBackup?
    /// The profile's autofill switches, Input History and the move of the cards and addresses saved on this Mac, which share the page
    /// with the vault. `nil` in the page's tests, which see the vault alone.
    private let context: BrowserProfileContext?
    /// The Settings search result or deep link the page was opened for (`AutofillDestination`).
    private let highlight: String?
    private let passwordsRoute: PasswordsWindow.Route?
    @State var selectedPasswordRequest: UUID?
    @State var completedPasswordRequest: UUID?
    @State var passwordListTarget: PasswordsWindow.Route.Request?
    @Environment(\.settingsScrollProxy) var scrollProxy

    var passwordRequest: PasswordsWindow.Route.Request? {
        guard let request = passwordsRoute?.request, request.target.profileID == model.profile.id else { return nil }
        return request
    }

    /// False in the Passwords window, which has a title bar of its own. The window anchor stays either way.
    let showsHeader: Bool

    /// `openWebsite` opens an address in a new tab of the window that shows this page.
    init(
        context: BrowserProfileContext, highlight: String?, showsHeader: Bool = true, copyGrace: CopyGrace? = nil,
        vaultScope: BrowserVaultScope? = nil, passwordsRoute: PasswordsWindow.Route? = nil,
        openWebsite: @escaping @MainActor (URL) -> Void
    ) {
        let model = CredentialSettingsModel(scope: vaultScope ?? .profile(context.profile))
        model.websiteOpener = openWebsite
        model.copyGrace = copyGrace
        self.init(model: model, context: context, highlight: highlight, showsHeader: showsHeader, passwordsRoute: passwordsRoute)
    }

    /// Test seam: a page over a model that already has its own manager, and the list state and selection a test can drive.
    init(
        model: CredentialSettingsModel, list: CredentialListState = CredentialListState(),
        selection: CredentialSelection = CredentialSelection(), context: BrowserProfileContext? = nil, highlight: String? = nil,
        showsHeader: Bool = true, passwordsRoute: PasswordsWindow.Route? = nil
    ) {
        _model = State(initialValue: model)
        _list = State(initialValue: list)
        _selection = State(initialValue: selection)
        self.context = context
        self.highlight = highlight
        self.showsHeader = showsHeader
        self.passwordsRoute = passwordsRoute
    }

    var body: some View {
        // Kept by every state below. On the branching `Group` the modifier applied to each child of the current branch,
        // and the weak anchor kept whichever view updated last, which could be one already removed from the window.
        // Without the header it stays on a zero-height view: every `withWindow` action (unlock, passkeys, create or delete a vault,
        // import, export) needs the window, and without the anchor each would only say it cannot find it.
        pageHeader
            .background(CredentialWindowAnchorView(anchor: anchor))
            .modifier(CredentialVaultMergePresentation(model: model, isPresented: $showsVaultMerge))
        scratchWarnings
        Group {
            if !model.isAvailable {
                SettingsCard {
                    SettingsEmptyState(
                        symbol: "lock",
                        title: "Credentials are unavailable",
                        caption: "Private Browsing and removed profiles don’t keep a credential vault."
                    )
                }
                if let context {
                    AutofillOptions(context: context)
                }
            } else {
                tabs
            }
        }
        .settingsAnchor("autofill.credentials")
        .onChange(of: highlight, initial: true) { _, anchor in
            if let destination = AutofillDestination(anchor: anchor) {
                open(destination)
            }
        }
        // A queued system import is reviewed from the Vault tab. Showing it fetches nothing and unlocks nothing.
        .onChange(of: model.pendingImportToken, initial: true) { _, token in
            if token != nil {
                open(.vault(.all))
            }
        }
        .onChange(of: model.selectedVaultID) { _, vaultID in passwordVaultChanged(to: vaultID) }
        .task(id: CredentialSettingsLoadKey(epoch: model.authorizationEpoch, request: passwordRequest?.id, routeBlocked: passwordRouteBlocked)) {
            await loadAndFocusPassword()
        }
        .task {
            if model.spaceVaultID == nil {
                await model.legacy.refresh()
            }
        }
        // Entries another Mac synced were written to the open vault: read it again, unless an editor or an import review is open.
        .onChange(of: model.manager?.syncWrites) { Task { await model.reloadAfterSync() } }
        .onChange(of: model.draft == nil && model.importReview == nil) { Task { await model.reloadIfSyncWaited() } }
        .onDisappear {
            work?.cancel()
            showsCreateWarning = false
            exportContext = nil
            backupExport = nil
            backupImport = nil
            pendingBackup = nil
            model.cancelImport()
            model.close()
            model.legacy.endSession()
        }
        .sheet(
            isPresented: Binding(get: { model.draft != nil }, set: { if !$0 { model.cancelEditing() } }),
            onDismiss: { selection.takeKeyboard() }
        ) {
            CredentialEditorSheet(model: model)
        }
        .sheet(
            isPresented: Binding(get: { model.importReview != nil }, set: { if !$0 { model.cancelImport() } })
        ) {
            CredentialImportReviewSheet(model: model, run: run)
        }
        .sheet(
            isPresented: Binding(get: { model.syncReview != nil }, set: { if !$0 { model.closeSyncReview() } })
        ) {
            VaultSyncReviewSheet(
                conflicts: model.syncReview ?? [],
                isBusy: model.isBusy,
                resolve: { ids, keepLocal in Task { await model.resolveSync(ids, keepLocal: keepLocal) } },
                done: { model.closeSyncReview() }
            )
        }
        .sheet(item: $exportContext) { context in
            CredentialExportSheet(model: model, csv: context.csv) { selection in
                if context.csv {
                    saveCSV(selection, epoch: context.epoch)
                    return
                }
                withWindow { window in
                    let outcome = await model.exportCredentials(
                        selection: selection, epoch: context.epoch, in: window
                    )
                    // Cancelled before any data was passed leaves the sheet for another try; every other result is
                    // reported on the page, so the sheet closes instead of inviting a second export.
                    if let outcome, outcome != .cancelled {
                        exportContext = nil
                    }
                }
            }
        }
        .sheet(item: $backupExport) { context in
            VaultBackupExportSheet(model: model, encrypted: context.encrypted) { ids, password in
                saveBackup(ids, password: password, epoch: context.epoch)
            }
        }
        .sheet(item: $backupImport, onDismiss: stagePendingBackup) { request in
            VaultBackupPasswordSheet(request: request) { await openBackup(request, password: $0) }
        }
        // The sheet's revision and epoch are only meaningful for the authorization it was opened under, and a search or filter
        // belongs to the vault it was typed in.
        .onChange(of: model.authorizationEpoch) {
            exportContext = nil
            backupExport = nil
            backupImport = nil
            pendingBackup = nil
            showsTrash = false
            list.reset()
            selection.reset()
            passwordListTarget = nil
            model.legacy.endSession()
        }
        .onChange(of: model.selectedVaultID) {
            showsTrash = false
            list.reset()
            selection.reset()
        }
        .legacyRemovalDialog(model: model, run: run)
        .confirmationDialog(
            "Remove Unlock Passkey?",
            isPresented: Binding(get: { model.pendingUnlockRemoval != nil && !model.isBusy }, set: { _ in }),
            presenting: model.pendingUnlockRemoval
        ) { pending in
            Button("Remove Unlock Passkey", role: .destructive) {
                withWindow { window in await model.confirmUnlockRemoval(pending, in: window) }
            }
            Button("Cancel", role: .cancel) { model.cancelUnlockRemoval() }
        } message: { pending in
            // The model words the request, so the confirmation and what it will do come from one place.
            Text(verbatim: pending.text)
        }
        .confirmationDialog("Upgrade This Vault?", isPresented: $showsMigrationConfirmation) {
            Button("Upgrade and Unlock") {
                withWindow { window in await model.unlock(in: window, confirmMigration: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("""
                This vault was saved by an older version of WSurf. Unlocking it upgrades it to a new format that every \
                other WSurf build, including older ones, cannot read. A copy from before the upgrade is kept next to \
                the vault, but it won’t include anything you change afterwards.
                """)
        }
        .sheet(isPresented: $showsCreateWarning) {
            CredentialNewVaultSheet(
                suggestedName: model.suggestedVaultName,
                canUseNewPasskey: model.canCreateWithNewPasskey,
                existingPasskeys: model.existingPasskeys
            ) { name, choice in
                showsCreateWarning = false
                withWindow { window in await model.createVault(name: name, choice: choice, in: window) }
            } cancel: {
                showsCreateWarning = false
            }
        }
    }

    @ViewBuilder
    private var pageHeader: some View {
        if showsHeader {
            SettingsPageHeader(title: "Autofill", caption: "WSurf stores saved details on this Mac.")
        } else {
            Color.clear.frame(height: 0)
        }
    }

    // MARK: Tabs

    /// The tab bar with the vault picker beside it, then what the chosen tab shows. The transfer ending sits above both tabs, so it
    /// is seen wherever the user is when an import or export finishes.
    @ViewBuilder
    private var tabs: some View {
        HStack(spacing: 10) {
            SegmentedControl(
                items: [.init(value: .vault, label: "Vault"), .init(value: .settings, label: "Settings")],
                selection: tab,
                onSelect: { next in
                    if next != .vault {
                        leaveTrash()
                    }
                    tab = next
                }
            )
            .frame(width: 260)
            Spacer(minLength: 0)
            CredentialVaultPicker(model: model, run: run)
        }
        if model.isLoaded {
            transferEnding
        }
        switch tab {
        case .vault:
            vaultTab
        case .settings:
            if let context {
                AutofillOptions(context: context)
            }
            vaultContent { settingsTab } locked: { lockedSettings }
        }
    }

    /// The sections, then the vault's entries (or Input History).
    @ViewBuilder
    private var vaultTab: some View {
        // Vaults other Macs synced, entries waiting for a choice and a removal from iCloud are told whatever the vault's state.
        VaultSyncCard(model: model, withWindow: withWindow, showSettings: { open(.settings) })
        // The import of the passwords saved before Credential Manager is on the Settings tab; a locked vault says so in its own card.
        // The cards and addresses saved on this Mac move into the open vault from their own card.
        if model.spaceVaultID == nil, model.presentation == .content, !showsTrash, !list.showsInputHistory {
            LegacyPasswordCard(state: model.legacy.state) { open(.settings) }
            if context != nil {
                AutofillMigrationCard(model: model)
            }
        }
        if !showsTrash {
            VaultSectionBar(list: list, showsCounts: model.presentation == .content, offersInputHistory: context != nil)
        }
        if list.showsInputHistory, let context {
            if context.profile.id == model.profile.id {
                InputHistorySettings(context: context, vaults: model.vaults, selectedVaultID: model.selectedVaultID)
            } else {
                ProfileInputHistorySettings(context: context)
            }
        } else {
            vaultContent { credentialsTab } locked: { lockedCredentials }
        }
    }

    /// What a tab shows of the vault for its state; only the branch shown is built. A store that refused to open shows only its paths
    /// and a re-check, on both tabs, while the rest of Autofill stays usable.
    @ViewBuilder
    private func vaultContent<Content: View, Locked: View>(
        @ViewBuilder content: () -> Content, @ViewBuilder locked: () -> Locked
    ) -> some View {
        if let failClosed = model.failClosed {
            failClosedContent(failClosed)
        } else {
            switch model.presentation {
            case .opening:
                openingPlaceholder
            case .content:
                content()
            case .locked:
                locked()
            }
        }
    }

    /// Opens the tab and section a Settings search result, a deep link or a queued import names. Leaving the Trash deletes what was
    /// marked there, as its Active switch does.
    func open(_ destination: AutofillDestination) {
        if showsTrash {
            leaveTrash()
            selection.reset()
            showsTrash = false
        }
        switch destination {
        case .vault(let filter):
            tab = .vault
            list.showsInputHistory = false
            list.filter = filter
        case .inputHistory:
            tab = .vault
            list.showsInputHistory = true
        case .settings:
            tab = .settings
        }
    }

    // MARK: Opening

    /// Until the first load ends the vault may well be unlocked already, so this says nothing of a lock, offers no Unlock and lists no vault.
    private var openingPlaceholder: some View {
        SettingsCard {
            VStack(spacing: 12) {
                Spinner(size: 22)
                Text("Opening…").font(Theme.Font.row)
            }
            .foregroundStyle(.secondary)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, minHeight: 160)
        }
    }

    // MARK: Locked

    /// A locked vault shows no content, so this tab holds only the way in. A profile with several vaults picks which one to open with
    /// the picker beside the tabs.
    @ViewBuilder
    private var lockedCredentials: some View {
        SettingsCard {
            VStack(spacing: 12) {
                if model.isBusy {
                    Spinner(size: 22)
                    if model.isVerifying {
                        Text("Verifying your credentials…").font(Theme.Font.row)
                        Text("WSurf is checking the vault before opening it. This can take a moment.")
                            .font(Theme.Font.label)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("Accessing credentials…").font(Theme.Font.row)
                    }
                } else {
                    Image(systemName: "lock")
                        .font(.system(size: 26))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    Text("Credentials are locked").font(Theme.Font.row).fontWeight(.medium)
                    Text(lockedCaption)
                        .font(Theme.Font.label)
                        .fixedSize(horizontal: false, vertical: true)
                    legacyLockedHint
                    if let token = model.pendingImportToken {
                        Text("""
                            Unlock the profile “\(model.profile.name)” to review the credentials another app is \
                            sending to WSurf. Dismiss declines them; to import them later, send them again from the \
                            other app.
                            """)
                            .font(Theme.Font.label)
                            .fixedSize(horizontal: false, vertical: true)
                        SettingsButton(title: "Dismiss Incoming Credentials") { model.discardPendingImport(token: token) }
                    }
                    if model.hasUnconfirmedPasskeys {
                        Text("A passkey was saved here, but WSurf could not confirm that the website received it. Unlock to see which one.")
                            .font(Theme.Font.label)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let message = model.transferMessage {
                        Text(verbatim: message.text).font(Theme.Font.label).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                        SettingsButton(title: "Dismiss") { model.dismissTransferMessage() }
                    }
                    if let error = model.error {
                        Text(verbatim: error)
                            .font(Theme.Font.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    lockedAction
                }
            }
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity, minHeight: 160)
        }
    }

    /// The vaults stay reachable, and the entries of the unlocked tab stay visible but off.
    @ViewBuilder
    private var lockedSettings: some View {
        vaultsSection
        // The same entries as the unlocked tab, visible but off, so it is clear why nothing can be imported or exported yet.
        SettingsSection(title: "Import & Export", symbol: "arrow.up.arrow.down", footnote: lockedTransferReason) {
            AutofillImportRows(model: model) { showsCreateWarning = true }
            DetailRow(title: "Import passwords from a CSV file") {
                Button("Choose File…") {}.buttonStyle(.bordered).disabled(true)
            }
            RowSeparator()
            DetailRow(title: "Import a WSurf backup (.wsurfvault or .json)") {
                Button("Import Backup…") {}.buttonStyle(.bordered).disabled(true)
            }
            RowSeparator()
            DetailRow(title: "Export to another app") {
                Button("Export…") {}.buttonStyle(.bordered).disabled(true)
            }
            RowSeparator()
            DetailRow(title: "Export passwords to a CSV file") {
                Button("Export to CSV…") {}.buttonStyle(.bordered).disabled(true)
            }
            RowSeparator()
            DetailRow(title: "Export everything to an encrypted backup") {
                Button("Export Encrypted Backup…") {}.buttonStyle(.bordered).disabled(true)
            }
            RowSeparator()
            DetailRow(title: "Export everything to an unencrypted backup (JSON)") {
                Button("Export Unencrypted Backup…") {}.buttonStyle(.bordered).disabled(true)
            }
        }
    }

    /// Why the Import & Export entries are off while the vault is not open.
    var lockedTransferReason: LocalizedStringResource {
        switch model.vaultExists {
        case .some(true):
            "Unlock the vault to import or export credentials. Nothing is read or saved while it is locked."
        case .some(false):
            "Create a vault first: imports are saved into a vault, and there is nothing to export yet."
        case .none:
            "Import and export wait until WSurf knows whether a credential vault exists."
        }
    }

    var lockedCaption: LocalizedStringResource {
        switch model.vaultExists {
        case .some(true):
            model.needsMigrationConfirmation
                ? "This vault was saved by an older version of WSurf. Unlocking it upgrades it to the new format."
                : "Unlock with a passkey to view and edit your credentials."
        case .some(false):
            "Create a vault protected by a passkey to store passwords, passkeys and verification codes."
        case .none:
            model.error == nil
                ? "WSurf is checking for your credential vault."
                : "WSurf can’t tell whether a credential vault exists, so it won’t offer to create one. Nothing was changed."
        }
    }

    /// The one next step a transfer ending allows. The model decides which; this only draws it. `.exportAgain` means the
    /// other app has to send the import again (the message says so): it is not WSurf's own export, and WSurf has no button
    /// for it.
    @ViewBuilder
    private func nextStep(_ action: CredentialTransferMessage.Action) -> some View {
        switch action {
        case .none, .exportAgain:
            EmptyView()
        case .checkSavedCredentials:
            Button("Show Credentials") {
                open(.vault(.all))
                model.dismissTransferMessage()
            }
        }
    }

    func openExport(csv: Bool = false) {
        guard let epoch = model.authorizationEpoch else { return }
        exportContext = CredentialExportContext(epoch: epoch, csv: csv)
    }

    private func importCSV() {
        // The authorization the user was looking at; checked again after the panel, which can stay open past a lock.
        guard let epoch = model.authorizationEpoch else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = String(localized: "Choose a password CSV file, such as one exported from Passwords.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run { await model.beginCSVImport(from: url, epoch: epoch) }
    }

    /// The save panel runs only after the user clicked Choose File…, and the vault is read and the selection proved current
    /// only after it returns, so a change made while the panel was open writes nothing. The panel itself asks before replacing a file.
    private func saveCSV(_ selection: [CredentialExportSelection], epoch: UInt64) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = String(localized: "WSurf Passwords.csv")
        panel.message = String(localized: "The file will not be encrypted. Anyone who can open it can read the passwords in it.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        work?.cancel()
        work = Task {
            guard model.authorizationEpoch == epoch else { return }
            await model.exportCSV(selection: selection, epoch: epoch, to: url)
            exportContext = nil
        }
    }

    private func resultCaption(_ result: CredentialImportOutcome.Result) -> String {
        let action: String = switch result.action {
        case .added:
            String(localized: "Added")
        case .updated:
            String(localized: "Updated")
        case .unchanged:
            String(localized: "Already saved")
        case .skipped:
            String(localized: "Skipped")
        }
        let parts = [action, result.kind.label, result.relyingParty].compactMap { $0 }
        return parts.joined(separator: " · ")
    }

    // MARK: Transfer ending

    /// Above both tabs while the vault is open.
    @ViewBuilder
    private var transferEnding: some View {
        // One ending for a transfer, from the model: its text, the one next step it allows, and (after a saved import) what
        // became of each credential. Dismissing it removes all of it; nothing here repeats it.
        if let message = model.transferMessage {
            SettingsSection(
                title: message.kind == .succeeded ? "Transfer finished" : "Transfer",
                symbol: message.kind == .succeeded ? "checkmark.circle" : "exclamationmark.triangle"
            ) {
                DetailRow(verbatimTitle: message.text) {
                    HStack(spacing: 8) {
                        nextStep(message.action)
                        Button("Dismiss") { model.dismissTransferMessage() }
                    }
                    .buttonStyle(.bordered)
                }
                if message.receipt != nil, let results = model.lastImport?.results {
                    // A real import is thousands of credentials: the first rows, and the count of the rest (the message has the totals).
                    ForEach(results.prefix(Self.listedResults)) { result in
                        RowSeparator()
                        DetailRow(verbatimTitle: result.title, verbatimCaption: resultCaption(result)) { EmptyView() }
                    }
                    if results.count > Self.listedResults {
                        RowSeparator()
                        DetailRow(verbatimTitle: String(localized: "and \(results.count - Self.listedResults) more")) { EmptyView() }
                    }
                }
            }
        }
    }

    // MARK: Settings tab

    @ViewBuilder
    private var settingsTab: some View {
        AutofillPageStatus(isBusy: model.isBusy, error: model.error, kind: .password)
        vaultsSection
        SettingsSection(
            title: "Unlock passkeys",
            symbol: "person.badge.key",
            footnote: "Any one of these passkeys unlocks the vault. Keep at least one.",
            accessory: {
                ToolbarChip(symbol: "plus", label: "Add Unlock Passkey") {
                    withWindow { window in await model.addUnlock(in: window) }
                }
                .disabled(model.isBusy)
            },
            content: {
                let unlocks = model.unlockCredentials
                ForEach(Array(unlocks.enumerated()), id: \.element.credentialID) { index, unlock in
                    DetailRow(verbatimTitle: String(localized: "Unlock passkey \(index + 1)")) {
                        Button("Remove…", role: .destructive) { model.requestUnlockRemoval(credentialID: unlock.credentialID) }
                            .buttonStyle(.bordered)
                            .disabled(unlocks.count < 2 || model.isBusy)
                            .accessibilityLabel("Remove unlock passkey \(index + 1)")
                    }
                    if index < unlocks.count - 1 {
                        RowSeparator()
                    }
                }
            }
        )
        statisticsSection
        SettingsSection(
            title: "Import & Export",
            symbol: "arrow.up.arrow.down",
            footnote: """
                A CSV file holds passwords with their websites only, and isn’t encrypted: delete it once you have used it. \
                A WSurf backup holds every part of the chosen entries, their files included, and imports back into WSurf. \
                Keep an unencrypted backup as safe as the vault itself.
                """
        ) {
            if model.spaceVaultID == nil {
                legacyImportRows
            }
            AutofillImportRows(model: model) { showsCreateWarning = true }
            DetailRow(title: "Import passwords from a CSV file") {
                Button("Choose File…") { importCSV() }
                    .buttonStyle(.bordered)
                    .disabled(model.isBusy)
            }
            RowSeparator()
            DetailRow(title: "Import a WSurf backup (.wsurfvault or .json)") {
                Button("Import Backup…") { importBackup() }
                    .buttonStyle(.bordered)
                    .disabled(model.isBusy)
            }
            RowSeparator()
            DetailRow(title: "Export to another app") {
                Button("Export…") { openExport() }
                    .buttonStyle(.bordered)
                    .disabled(model.isBusy || model.summaries.isEmpty)
            }
            RowSeparator()
            DetailRow(title: "Export passwords to a CSV file") {
                Button("Export to CSV…") { openExport(csv: true) }
                    .buttonStyle(.bordered)
                    .disabled(model.isBusy || !model.summaries.contains(where: CredentialCSVExport.isExportable))
            }
            RowSeparator()
            DetailRow(title: "Export everything to an encrypted backup") {
                Button("Export Encrypted Backup…") { openBackupExport(encrypted: true) }
                    .buttonStyle(.bordered)
                    .disabled(model.isBusy || model.summaries.isEmpty)
            }
            RowSeparator()
            DetailRow(title: "Export everything to an unencrypted backup (JSON)") {
                Button("Export Unencrypted Backup…") { openBackupExport(encrypted: false) }
                    .buttonStyle(.bordered)
                    .disabled(model.isBusy || model.summaries.isEmpty)
            }
        }
        saveSuggestionsCard
    }

    // MARK: Actions

    /// One cancellable UI task; leaving the page cancels it. A mutation that already committed still returns
    /// its receipt to the model, so cancellation only skips presentation.
    func run(_ operation: @escaping () async throws -> Void) {
        let epoch = model.authorizationEpoch
        work?.cancel()
        work = Task {
            // A lock and re-unlock before this task starts must not hand the queued action the fresh authorization.
            guard model.authorizationEpoch == epoch else { return }
            await model.attempt { try await operation() }
        }
    }

    func withWindow(_ operation: @escaping (NSWindow) async -> Void) {
        guard let window = anchor.window, window.isVisible else {
            model.error = String(localized: "Couldn’t find this window to show the passkey prompt. Bring it to the front and try again.")
            return
        }
        let epoch = model.authorizationEpoch
        work?.cancel()
        work = Task {
            guard model.authorizationEpoch == epoch else { return }
            await operation(window)
        }
    }
}

// MARK: - Row

/// What a credential row calls, shared by every row of a list. The list refreshes the closures each pass; the rows keep the one
/// object, so a row is not given new closures (which would make it differ from what it drew last) every time the list is evaluated.
@MainActor
final class CredentialRowActions {
    /// How many exist: the lifetime test's probe that a torn-down list leaves none behind.
    nonisolated(unsafe) private(set) static var live = 0

    init() {
        #if DEBUG
        Self.live += 1
        #endif
    }

    deinit {
        #if DEBUG
        Self.live -= 1
        #endif
    }

    private(set) var run: (@escaping () async throws -> Void) -> Void = { _ in }
    /// Moves credentials to the Trash, without a dialog: this one, or the selection it is part of.
    private(set) var trash: ([UUID]) -> Void = { _ in }
    /// Merges credentials: this one with its suggestion or the ones the user selects next, or the selection it is part of.
    private(set) var merge: ([UUID]) -> Void = { _ in }
    /// Opens the editor on a credential.
    private(set) var open: (UUID) -> Void = { _ in }
    private(set) var history: (UUID) -> Void = { _ in }
    /// The Move to Trash in flight, if any (`CredentialListView` starts it).
    var removal: Task<Void, Never>?

    func bind(
        run: @escaping (@escaping () async throws -> Void) -> Void, trash: @escaping ([UUID]) -> Void,
        merge: @escaping ([UUID]) -> Void, open: @escaping (UUID) -> Void, history: @escaping (UUID) -> Void
    ) {
        self.run = run
        self.trash = trash
        self.merge = merge
        self.open = open
        self.history = history
    }
}

struct CredentialRow: View, Equatable {
    let model: CredentialSettingsModel
    let summary: CredentialSummary
    /// Read here, row by row, so a change redraws only the rows that are built.
    let selection: CredentialSelection
    let actions: CredentialRowActions

    /// A row is the same while its credential and the objects it reads are. What it shows of the model (a revealed value, busy) it
    /// reads itself, so a change there still redraws it. A summary's `==` leaves `dates` out, which the row shows.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.summary == rhs.summary && lhs.summary.dates == rhs.summary.dates && lhs.model === rhs.model
            && lhs.selection === rhs.selection && lhs.actions === rhs.actions
    }

    private func run(_ operation: @escaping () async throws -> Void) {
        actions.run(operation)
    }

    private func open() {
        actions.open(summary.id)
    }

    private func trash(_ ids: [UUID]) {
        actions.trash(ids)
    }

    private var host: String {
        summary.origins.lazy.compactMap { URL(string: $0)?.host }.first ?? summary.title
    }

    /// Secret-free: a concealed username is described, never shown, until revealed.
    private var detail: String {
        var parts: [String] = []
        if summary.usernameIsConcealed {
            parts.append(String(localized: "Username hidden"))
        } else if let username = summary.username {
            parts.append(username)
        }
        if summary.hasPassword { parts.append(String(localized: "Password")) }
        if summary.passkeys.count == 1 {
            parts.append(String(localized: "Passkey"))
        } else if !summary.passkeys.isEmpty {
            parts.append(String(localized: "\(summary.passkeys.count) passkeys"))
        }
        if summary.hasTOTP { parts.append(String(localized: "Verification code")) }
        if summary.hasNotes { parts.append(String(localized: "Notes")) }
        parts += summary.itemTitles
        if summary.fileCount == 1 {
            parts.append(String(localized: "1 file"))
        } else if summary.fileCount > 1 {
            parts.append(String(localized: "\(summary.fileCount) files"))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SiteRow(host: host, summary: detail.isEmpty ? nil : detail, caption: summary.dates.caption(style: .list)) {
                HStack(spacing: 8) {
                    CredentialHealthBadges(health: summary.health)
                    CredentialRowMoreButton(model: model, summary: summary, selection: selection, actions: actions)
                    if let website = summary.website {
                        Button {
                            model.openWebsite(website)
                        } label: {
                            Image(systemName: "arrow.up.forward.square")
                        }
                        .buttonStyle(CredentialRowButtonStyle(iconOnly: true))
                        .help("Open Website in a New Tab")
                        .accessibilityLabel("Open website of \(summary.title) in a new tab")
                    }
                    Button("Edit…", action: open)
                        .buttonStyle(CredentialRowButtonStyle())
                        .disabled(model.isBusy)
                    Button("Remove", role: .destructive) { trash([summary.id]) }
                        .buttonStyle(CredentialRowButtonStyle())
                        .disabled(model.isBusy)
                        .help("Move to Trash")
                        .accessibilityLabel("Move \(summary.title) to Trash")
                }
                .fixedSize()
            }
            revealed
        }
        .credentialRowSelection(
            selection, id: summary.id, title: summary.title, open: open, remove: { trash([summary.id]) }, removeName: "Move to Trash"
        )
        .accessibilityAction(named: "Open", open)
        .accessibilityAction(named: "Open Website") { model.openWebsite(summary.website) }
        // A view of its own: the selection state the menu reads redraws the menu, never this row (its detail, dates and buttons).
        .contextMenu {
            CredentialRowMenu(model: model, summary: summary, selection: selection, run: run, trash: trash, merge: { actions.merge($0) }, open: open)
        }
    }

    @ViewBuilder
    private var revealed: some View {
        if let username = model.revealedUsername, username.accountID == summary.id {
            revealedLine("Username", value: username.value)
        }
        if let password = model.revealedPassword, password.accountID == summary.id {
            revealedLine("Password", value: password.value)
        }
        if let revealed = model.revealedItems, revealed.accountID == summary.id {
            ForEach(revealed.items.indices, id: \.self) { index in
                let item = revealed.items[index]
                Text(verbatim: item.title).font(Theme.Font.label).fontWeight(.medium)
                ForEach(item.fields.indices, id: \.self) { position in
                    revealedItemLine(item, index: index, position: position)
                }
            }
        }
        if model.shownTOTPAccountID == summary.id {
            // Ticks only while this row shows a code, which only exists while the vault is unlocked.
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if let code = model.totpCode(now: context.date.timeIntervalSince1970) {
                    HStack(spacing: 8) {
                        Text("Verification code").foregroundStyle(.secondary)
                        Text(verbatim: code.value)
                            .font(.system(.body, design: .monospaced))
                            .privacySensitive()
                        Spacer(minLength: 8)
                        Text("Expires in \(Int(code.remainingSeconds.rounded(.up))) s")
                            .foregroundStyle(.secondary)
                    }
                    .font(Theme.Font.label)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    /// One value of a shown item. Copying it reads the vault again (and asks for Touch ID for a card's or a document's hidden value).
    private func revealedItemLine(_ item: SecureItem, index: Int, position: Int) -> some View {
        let field = item.fields[position]
        let title = item.label(of: field)
        return HStack(spacing: 8) {
            Text(verbatim: title).foregroundStyle(.secondary)
            Text(verbatim: field.value)
                .font(.system(.body, design: .monospaced))
                .lineLimit(3)
                .selectable(!item.isConcealed(field))
                .privacySensitive()
            Spacer(minLength: 0)
            CredentialCopyButton(label: "Copy \(title)", extent: 18) {
                run { try await model.copy(.secureField(item: index, field: position), of: .stored(summary.id)) }
            }
        }
        .font(Theme.Font.label)
        .accessibilityElement(children: .contain)
    }

    private func revealedLine(_ title: LocalizedStringResource, value: String) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.system(.body, design: .monospaced))
                .privacySensitive()
            Spacer(minLength: 0)
        }
        .font(Theme.Font.label)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Row menu

/// The right-click menu of one credential row (`CredentialSelection.menu(for:)` decides which entries, and on which credentials). It reads
/// the row's selection state itself, so selecting rows redraws this menu and not the row that owns it.
private struct CredentialRowMenu: View {
    let model: CredentialSettingsModel
    let summary: CredentialSummary
    let selection: CredentialSelection
    let run: (@escaping () async throws -> Void) -> Void
    let trash: ([UUID]) -> Void
    let merge: ([UUID]) -> Void
    let open: () -> Void

    var body: some View {
        ForEach(selection.menu(for: summary), id: \.self, content: menuItem)
    }

    /// One entry of the menu.
    @ViewBuilder
    private func menuItem(_ item: CredentialRowMenuItem) -> some View {
        switch item {
        case .openWebsite(let url):
            Button("Open Website") { model.openWebsite(url) }
        case .copyUsername:
            Button("Copy Username") { run { try await model.copy(.username, of: .stored(summary.id)) } }
        case .copyPassword:
            Button("Copy Password") { run { try await model.copyPassword(accountID: summary.id) } }
        case .edit:
            Divider()
            Button("Edit…", action: open).disabled(model.isBusy)
        // The targets are read on click, so the menu costs the same however many credentials are selected.
        case .merge(let ofSelection):
            Group {
                if ofSelection {
                    Button("Merge Selected Credentials…") { merge(selection.menuTargets(for: summary.id)) }
                } else {
                    Button("Merge…") { merge([summary.id]) }
                }
            }
            .disabled(model.isBusy)
        case .moveToTrash(let ofSelection):
            Group {
                if ofSelection {
                    Button("Move Selected Credentials to Trash", role: .destructive) { trash(selection.menuTargets(for: summary.id)) }
                } else {
                    Button("Move to Trash", role: .destructive) { trash([summary.id]) }
                }
            }
            .disabled(model.isBusy)
        case .select:
            Divider()
            Button("Select") { selection.beginSelecting(with: summary.id) }
        case .deselect:
            Divider()
            Button("Deselect") { selection.toggle(summary.id) }
        }
    }
}

// MARK: - Window anchor

/// The exact window hosting this page, read when a native passkey prompt is requested.
@MainActor
final class CredentialWindowAnchor {
    weak var view: NSView?
    var window: NSWindow? {
        view?.window
    }
}

/// Named so a test can find the view the anchor reads the window from.
final class CredentialWindowAnchorNSView: NSView {}

struct CredentialWindowAnchorView: NSViewRepresentable {
    let anchor: CredentialWindowAnchor

    func makeNSView(context: Context) -> NSView {
        let view = CredentialWindowAnchorNSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        anchor.view = view
    }
}
