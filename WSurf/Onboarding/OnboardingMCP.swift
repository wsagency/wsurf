// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: BUSL-1.1

import AppKit
import SwiftUI

extension OnboardingUI {
    struct MCPScreen: View {
        let coordinator: AppCoordinator
        let model: OnboardingModel
        let clock: ShimmerClock

        @State private var namingConfiguration = false
        @State private var configurationName = ""
        @State private var configurationFailure: String?
        @State private var configurationNotice: String?

        private var server: BrowserMCPServer {
            coordinator.mcpServer
        }

        private var trustStore: MCPTrustStore {
            server.trustStore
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
                        caption: "Copy a paired configuration for any other MCP client. Manage permissions later in Settings → Advanced → External connections."
                    ) {
                        SettingsButton(
                            title: trustStore.isAvailable ? "Copy Configuration…" : "Copy Configuration",
                            minWidth: OnboardingUI.actionWidth
                        ) {
                            if trustStore.isAvailable {
                                configurationName = ""
                                namingConfiguration = true
                            } else {
                                copy(server.configuration, concealed: false)
                            }
                        }
                    }

                    if let configurationFailure {
                        RowSeparator()
                        DetailRow(verbatimTitle: configurationFailure) { EmptyView() }
                    }

                    if let configurationNotice {
                        RowSeparator()
                        DetailRow(verbatimTitle: configurationNotice) { EmptyView() }
                    }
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
            .alert("Name This App", isPresented: $namingConfiguration) {
                TextField("Name", text: $configurationName)
                Button("Copy") { copyPairedConfiguration() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("WSurf copies a configuration that pairs the app you paste it into. Keep it private.")
            }
        }

        private func copyPairedConfiguration() {
            do {
                let token = try MCPPairing.makeToken()
                try trustStore.pair(token: token, name: configurationName, kind: nil)
                copy(server.configuration(pairedWith: token), concealed: true)
                configurationFailure = nil
                configurationNotice = String(localized: "Copied. It leaves the clipboard in a minute.")
                Task {
                    try? await Task.sleep(for: .seconds(6))
                    configurationNotice = nil
                }
            } catch {
                configurationNotice = nil
                configurationFailure = String(localized: "WSurf couldn’t pair this app. Try again.")
            }
        }

        private func copy(_ configuration: String, concealed: Bool) {
            if concealed {
                SecretClipboard.shared.copy(configuration, from: .mcp)
                return
            }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(configuration, forType: .string)
        }
    }
}
