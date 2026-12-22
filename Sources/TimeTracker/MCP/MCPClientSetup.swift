import Foundation

/// The text a user needs to connect an MCP client to this copy of the app.
struct MCPClientSetup {
    var executablePath: String = Bundle.main.executablePath ?? CommandLine.arguments[0]

    /// macOS runs a quarantined app from a temporary path until it is moved, and that
    /// path stops working once the app quits.
    var isTemporaryLocation: Bool {
        executablePath.contains("/AppTranslocation/")
    }

    var claudeCodeCommand: String {
        let quotedPath = "'" + executablePath.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
        return "claude mcp add --scope user time-tracker -- \(quotedPath) --mcp"
    }

    var jsonConfiguration: String {
        let configuration = ["mcpServers": ["time-tracker": ["command": executablePath, "args": ["--mcp"]] as [String: Any]]]
        let data = try? JSONSerialization.data(
            withJSONObject: configuration,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
