import SwiftUI
import AppKit

struct MCPView: View {
    private let setup = MCPClientSetup()
    private let tools = MCPTools().summaries

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                if setup.isTemporaryLocation { locationWarning }
                connectCard
                toolsSection
                privacyNote
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .top)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("AI Assistants (MCP)")
                .font(.title2.bold())
            Text("Let Claude and other assistants log time, run the timer, and answer questions about your hours.")
                .foregroundStyle(.secondary)
        }
    }

    private var locationWarning: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("Move Time Tracker to the Applications folder and reopen it before connecting. It is running from a temporary location that will stop working.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private var connectCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            CopyableSnippet(
                title: "Claude Code",
                caption: "Run this command in Terminal, then start a new Claude Code session.",
                text: setup.claudeCodeCommand
            )
            Divider()
            CopyableSnippet(
                title: "Claude Desktop and other apps",
                caption: "Add this to the app's MCP configuration file, then restart the app. If the file already has an \"mcpServers\" section, add only the \"time-tracker\" part to it.",
                text: setup.jsonConfiguration
            )
        }
        .padding(18)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }

    private var toolsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("What assistants can do", systemImage: "wrench.and.screwdriver")
                .font(.headline)

            ForEach(tools) { tool in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: tool.isReadOnly ? "eye" : "pencil")
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                        .accessibilityLabel(tool.isReadOnly ? "Reads data" : "Changes data")
                        .help(tool.isReadOnly ? "Reads data" : "Changes data")
                    Text(tool.title)
                    Spacer()
                    Text(tool.name)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            Text("Deleting clients and projects is only possible in this app, because it also deletes their entries.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var privacyNote: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock")
                .foregroundStyle(.secondary)
            Text("The server runs on this Mac only when an assistant starts it, and opens no network port. An assistant you connect can read your clients, projects, and entries, and may send them to its AI provider.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

private struct CopyableSnippet: View {
    let title: String
    let caption: String
    let text: String

    @State private var isCopied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.headline)
                Spacer()
                Button {
                    copy()
                } label: {
                    Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(isCopied ? "Copied" : "Copy \(title) setup")
            }
            Text(caption)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        isCopied = true
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            isCopied = false
        }
    }
}
