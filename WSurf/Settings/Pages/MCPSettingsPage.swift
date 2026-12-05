// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND BUSL-1.1
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: BUSL-1.1. See NOTICE.

import AppKit
import SwiftUI

struct MCPSettingsPage: View {
    let server: BrowserMCPServer
    let onBack: () -> Void

    @State private var copier = MCPConfigurationCopier()

    private var trustStore: MCPTrustStore {
        server.trustStore
    }

    var body: some View {
        SubPageHeader(backTitle: "Advanced", onBack: onBack)
        SettingsPageHeader(title: "External connections")

        SettingsCard {
            DetailRow(
                title: "MCP server",
                caption: "Connect external assistants to tabs you choose. Private tabs are never shared."
            ) {
                SettingsToggle(Binding(get: { server.isEnabled }, set: { server.setEnabled($0) }))
                    .disabled(server.isPaused)
            }
            .settingsAnchor("advanced.mcp")

            if let status = server.status {
                RowSeparator()
                DetailRow(verbatimTitle: status) { EmptyView() }
            }
        }

        SettingsSection(title: "Clients", symbol: "app.connected.to.app.below.fill", accessory: {
            SettingsButton(title: copier.buttonTitle(for: trustStore)) {
                copier.requestCopy(server: server)
            }
        }) {
            MCPClientSetupRows(trustStore: trustStore)

            RowSeparator()

            DetailRow(
                title: "Paired apps",
                attributedCaption: trustStore.isAvailable
                    ? SettingsIndex.caption(
                        "Pairing lets WSurf recognize an app. Manage its access and engine in Connected apps.",
                        naming: "Connected apps",
                        at: "assistant.connectedApps"
                    )
                    : AttributedString(String(localized: "Pairing isn’t available because WSurf can’t reach its secure storage. Apps ask for approval each time they connect."))
            ) {
                EmptyView()
            }

            MCPConfigurationStatusRows(copier: copier)
        }
        .task { trustStore.loadIfNeeded() }
        .mcpPairingAlert(server: server, copier: copier)

        if !server.sessions.isEmpty {
            SettingsSection(title: "Connected clients", symbol: "cable.connector") {
                ForEach(server.sessions) { session in
                    if session.id != server.sessions.first?.id {
                        RowSeparator()
                    }
                    MCPConnectionRow(session: session) { server.disconnect(session.id) }
                }
            }
        }
    }
}

private struct MCPConnectionRow: View {
    let session: MCPBrowserSession
    let disconnect: () -> Void

    var body: some View {
        DetailRow(
            verbatimTitle: session.clientName,
            verbatimCaption: caption,
            controlWidth: nil
        ) {
            HStack(spacing: 8) {
                if !session.browser.agentTabs(openedBy: session.id).isEmpty {
                    SettingsButton(title: "Close agent tabs", isDestructive: true) {
                        session.browser.closeAgentTabs(openedBy: session.id)
                    }
                }
                SettingsButton(title: "Disconnect", action: disconnect)
            }
        }
    }

    private var caption: String {
        let count = String(localized: "Shared tabs: \(session.sharedTabs.count) · Tool calls: \(session.completedCalls)")
        guard let action = session.lastActionTitle else { return count }
        return count + "\n" + String(localized: "Latest action: \(action)")
    }
}
