import AppKit
import SwiftUI

struct MCPSettingsPane: View {
    @Bindable var server: MCPServerManager
    @State private var copies = 0
    @State private var showsCopied = false

    var body: some View {
        SettingsForm {
            SettingsRow(String(localized: "Settings.MCP")) {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(String(localized: "Settings.MCP.Enable"), isOn: $server.isEnabled)
                    Toggle(String(localized: "Settings.MCP.ReadOnly"), isOn: $server.isReadOnly)
                        .disabled(!server.isEnabled)
                    SettingsNote(text: String(localized: "Settings.MCP.Description"))
                }
            }
            if server.isRunning {
                SettingsRow(String(localized: "Settings.MCP.Endpoint")) {
                    Text(verbatim: server.endpoint)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                }
                SettingsRow(String(localized: "Settings.MCP.Configuration")) {
                    HStack(spacing: 8) {
                        Button(String(localized: showsCopied ? "Settings.MCP.Copied" : "Settings.MCP.CopyConfig")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(server.clientConfiguration, forType: .string)
                            copies += 1
                        }
                        Button(String(localized: "Settings.MCP.RegenerateToken")) { server.regenerateToken() }
                    }
                }
            }
            if let error = server.lastError {
                SettingsRow("") { SettingsNote(text: error, color: .red) }
            }
            SettingsRow(String(localized: "Settings.MCP.Folders")) {
                VStack(alignment: .leading, spacing: 8) {
                    if !server.folders.isEmpty { folderList }
                    Button(String(localized: "Settings.MCP.AddFolder")) { pickFolder() }
                    SettingsNote(text: String(localized: "Settings.MCP.Folders.Note"))
                }
            }
        }
        .task(id: copies) {
            guard copies > 0 else { return }
            showsCopied = true
            guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            showsCopied = false
        }
    }

    private var folderList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(server.folders) { folder in
                HStack(spacing: 8) {
                    Text(verbatim: folder.path)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(folder.path)
                    Spacer(minLength: 4)
                    Button(role: .destructive) {
                        server.removeFolder(folder)
                    } label: {
                        Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(format: String(localized: "Settings.MCP.RemoveFolder"), folder.path))
                }
            }
        }
        .padding(8)
        .frame(maxWidth: 360, alignment: .leading)
        .background(.fill.quinary, in: .rect(cornerRadius: 6))
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = String(localized: "Settings.MCP.Authorize")
        panel.begin { response in
            if response == .OK, let url = panel.url { server.addFolder(url) }
        }
    }
}
