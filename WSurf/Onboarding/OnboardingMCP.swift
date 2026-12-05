// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import SwiftUI

extension OnboardingUI {
    struct MCPScreen: View {
        let coordinator: AppCoordinator
        let model: OnboardingModel
        let clock: ShimmerClock

        @State private var copier = MCPConfigurationCopier()

        private var server: BrowserMCPServer {
            coordinator.mcpServer
        }

        private var trustStore: MCPTrustStore {
            server.trustStore
        }

        private var otherAgentsCaption: LocalizedStringResource {
            if trustStore.isAvailable {
                return "Copy a paired configuration for any other MCP client. Manage permissions later in Settings → Advanced → External connections."
            }
            return "Pairing isn’t available because WSurf can’t reach its secure storage. Apps ask for approval each time they connect."
        }

        var body: some View {
            Screen(scrollable: true) {
                Heading(
                    title: "Connect your AI agents",
                    caption: "Let Claude Code, Codex, Cursor and other MCP tools work in tabs you share — private tabs and your Vault stay protected."
                )

                SettingsCard {
                    DetailRow(
                        title: "MCP server",
                        caption: "Start the local MCP server so paired coding agents can connect to tabs you approve."
                    ) {
                        SettingsToggle(Binding(
                            get: { server.isEnabled },
                            set: { server.setEnabled($0) }
                        ))
                        .disabled(server.isPaused)
                    }

                    if let status = server.status {
                        RowSeparator()
                        DetailRow(verbatimTitle: status) { EmptyView() }
                    }
                }
                .frame(width: OnboardingUI.columnWidth)
                .multilineTextAlignment(.leading)
                .padding(.top, 20)

                SettingsCard {
                    MCPClientSetupRows(trustStore: trustStore)

                    RowSeparator()

                    DetailRow(
                        title: "Other MCP agents",
                        caption: otherAgentsCaption
                    ) {
                        SettingsButton(
                            title: copier.buttonTitle(for: trustStore),
                            minWidth: OnboardingUI.actionWidth
                        ) {
                            copier.requestCopy(server: server)
                        }
                    }

                    MCPConfigurationStatusRows(copier: copier)
                }
                .frame(width: OnboardingUI.columnWidth)
                .multilineTextAlignment(.leading)
                .padding(.top, 12)

                Actions(
                    primary: "Continue",
                    primaryAction: {
                        OnboardingUI.advance(model: model, coordinator: coordinator, clock: clock)
                    },
                    secondary: "Back",
                    secondaryAction: { OnboardingUI.back(model: model) }
                )
            }
            .task { trustStore.loadIfNeeded() }
            .mcpPairingAlert(server: server, copier: copier)
        }
    }
}
