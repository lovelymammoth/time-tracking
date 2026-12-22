import Foundation

/// A Model Context Protocol server speaking newline-delimited JSON-RPC over stdio.
///
/// Supports the stateless 2026-07-28 revision, where each request carries its protocol
/// version in `_meta`, and the earlier revisions that open with an `initialize` handshake.
final class MCPServer {
    static let modernVersions = ["2026-07-28"]
    static let handshakeVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private static let versionKey = "io.modelcontextprotocol/protocolVersion"
    private static let capabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
    private static let serverInfoKey = "io.modelcontextprotocol/serverInfo"

    private static let instructions = """
    Tracks time per client and project in the Time Tracker macOS app. Every project belongs to a client. \
    Refer to clients and projects by name or id; use timetracker_list_projects to see what exists. \
    Dates and times are in the user's local time zone. Changes appear in the app immediately.
    """

    private struct RPCError: Error {
        var code: Int
        var message: String
        var data: [String: Any]?
    }

    private let tools: MCPTools

    init(tools: MCPTools = MCPTools()) {
        self.tools = tools
    }

    /// Serves requests until the client closes stdin.
    func run() {
        while let line = readLine() {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            autoreleasepool {
                if let response = respond(to: Data(line.utf8)) {
                    FileHandle.standardOutput.write(response + Data("\n".utf8))
                }
            }
        }
    }

    /// Handles one line of input. Returns nil when no response is due.
    func respond(to line: Data) -> Data? {
        let response: Any?
        if let message = try? JSONSerialization.jsonObject(with: line) {
            if let batch = message as? [Any], !batch.isEmpty {
                let responses = batch.compactMap(handle)
                response = responses.isEmpty ? nil : responses
            } else {
                response = handle(message)
            }
        } else {
            response = Self.errorResponse(id: NSNull(), RPCError(code: -32700, message: "Parse error"))
        }
        return response.flatMap {
            try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes])
        }
    }

    private func handle(_ message: Any) -> [String: Any]? {
        guard let request = message as? [String: Any], let method = request["method"] as? String else {
            return Self.errorResponse(id: NSNull(), RPCError(code: -32600, message: "Invalid request"))
        }
        // Messages without an id are notifications, which never get a response.
        guard let id = request["id"] else { return nil }

        do {
            let params = request["params"] as? [String: Any] ?? [:]
            return ["jsonrpc": "2.0", "id": id, "result": try result(for: method, params: params)]
        } catch let error as RPCError {
            return Self.errorResponse(id: id, error)
        } catch {
            return Self.errorResponse(id: id, RPCError(code: -32603, message: error.localizedDescription))
        }
    }

    private func result(for method: String, params: [String: Any]) throws -> [String: Any] {
        let meta = params["_meta"] as? [String: Any] ?? [:]
        guard method == "server/discover" || meta[Self.versionKey] != nil else {
            return try handshakeResult(for: method, params: params)
        }

        guard let version = meta[Self.versionKey] as? String else {
            throw RPCError(code: -32602, message: "Missing required _meta field \(Self.versionKey)")
        }
        guard Self.modernVersions.contains(version) else {
            throw RPCError(
                code: -32022,
                message: "Unsupported protocol version",
                data: ["supported": Self.modernVersions, "requested": version]
            )
        }
        guard meta[Self.capabilitiesKey] is [String: Any] else {
            throw RPCError(code: -32602, message: "Missing required _meta field \(Self.capabilitiesKey)")
        }

        var result: [String: Any]
        switch method {
        case "server/discover":
            result = [
                "supportedVersions": Self.modernVersions,
                "capabilities": Self.capabilities,
                "instructions": Self.instructions,
                "ttlMs": 3_600_000,
                "cacheScope": "public"
            ]
        case "tools/list":
            result = ["tools": tools.definitions, "ttlMs": 3_600_000, "cacheScope": "public"]
        case "tools/call":
            result = try callTool(params)
        default:
            throw Self.methodNotFound(method)
        }
        result["resultType"] = "complete"
        result["_meta"] = [Self.serverInfoKey: Self.serverInfo]
        return result
    }

    private func handshakeResult(for method: String, params: [String: Any]) throws -> [String: Any] {
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            return [
                "protocolVersion": Self.handshakeVersions.contains(requested) ? requested : Self.handshakeVersions[0],
                "capabilities": Self.capabilities,
                "serverInfo": Self.serverInfo,
                "instructions": Self.instructions
            ]
        case "ping":
            return [:]
        case "tools/list":
            return ["tools": tools.definitions]
        case "tools/call":
            return try callTool(params)
        default:
            throw Self.methodNotFound(method)
        }
    }

    private func callTool(_ params: [String: Any]) throws -> [String: Any] {
        guard let name = params["name"] as? String else {
            throw RPCError(code: -32602, message: "Missing tool name")
        }
        guard tools.contains(name) else {
            throw RPCError(code: -32602, message: "Unknown tool: \(name)")
        }

        do {
            let output = try tools.call(name, arguments: params["arguments"] as? [String: Any] ?? [:])
            let json = try JSONSerialization.data(
                withJSONObject: output,
                options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
            )
            return [
                "content": [["type": "text", "text": String(decoding: json, as: UTF8.self)]],
                "structuredContent": output,
                "isError": false
            ]
        } catch let error as MCPToolError {
            // Reported inside the result so the model can read it and correct the call.
            return ["content": [["type": "text", "text": error.message]], "isError": true]
        }
    }

    private static let capabilities: [String: Any] = ["tools": [String: Any]()]

    private static var serverInfo: [String: Any] {
        [
            "name": "time-tracker",
            "title": "Time Tracker",
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        ]
    }

    private static func methodNotFound(_ method: String) -> RPCError {
        RPCError(code: -32601, message: "Method not found: \(method)")
    }

    private static func errorResponse(id: Any, _ error: RPCError) -> [String: Any] {
        var body: [String: Any] = ["code": error.code, "message": error.message]
        body["data"] = error.data
        return ["jsonrpc": "2.0", "id": id, "error": body]
    }
}
