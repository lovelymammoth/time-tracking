import XCTest
@testable import TimeTracker

final class MCPServerTests: XCTestCase {
    private var temporaryRoot: URL!
    private var defaults: UserDefaults!
    private var defaultsSuiteName: String!
    private var now = Date(timeIntervalSince1970: 1_750_000_000)
    private var server: MCPServer!

    private var supportDirectory: URL { temporaryRoot.appendingPathComponent("Support", isDirectory: true) }
    private var databaseURL: URL { supportDirectory.appendingPathComponent("TimeTracker/data.json") }

    override func setUpWithError() throws {
        defaultsSuiteName = "TimeTrackerMCPTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)
        temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("TimeTrackerMCPTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        server = MCPServer(tools: MCPTools(
            makeStore: { [unowned self] in self.makeStore(isHeadless: true) },
            now: { [unowned self] in self.now }
        ))
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        try FileManager.default.removeItem(at: temporaryRoot)
    }

    // MARK: Protocol

    func testHandshakeNegotiatesVersion() throws {
        let known = try send("initialize", ["protocolVersion": "2025-06-18"])
        XCTAssertEqual((known["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-06-18")
        let unknown = try send("initialize", ["protocolVersion": "1999-01-01"])
        XCTAssertEqual((unknown["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-11-25")
    }

    func testStatelessRequests() throws {
        let meta: [String: Any] = [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": [String: Any]()
        ]
        let discovered = try XCTUnwrap(send("server/discover", ["_meta": meta])["result"] as? [String: Any])
        XCTAssertEqual(discovered["supportedVersions"] as? [String], ["2026-07-28"])
        XCTAssertEqual(discovered["resultType"] as? String, "complete")

        let listed = try XCTUnwrap(send("tools/list", ["_meta": meta])["result"] as? [String: Any])
        XCTAssertNotNil(listed["ttlMs"])
        XCTAssertFalse(try XCTUnwrap(listed["tools"] as? [Any]).isEmpty)

        var unsupported = meta
        unsupported["io.modelcontextprotocol/protocolVersion"] = "2099-01-01"
        XCTAssertEqual(try errorCode(send("tools/list", ["_meta": unsupported])), -32022)
        var incomplete = meta
        incomplete["io.modelcontextprotocol/clientCapabilities"] = nil
        XCTAssertEqual(try errorCode(send("tools/list", ["_meta": incomplete])), -32602)
    }

    func testMalformedInputAndNotifications() throws {
        let parseError = try XCTUnwrap(server.respond(to: Data("{oops".utf8)))
        XCTAssertTrue(String(decoding: parseError, as: UTF8.self).contains("-32700"))
        XCTAssertNil(server.respond(to: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)))
        XCTAssertEqual(try errorCode(send("nope")), -32601)
        XCTAssertEqual(try errorCode(send("tools/call", ["name": "nope"])), -32602)
    }

    // MARK: Tools

    func testEntryLifecycle() throws {
        try addAcmeWebsite()
        let added = try call("add_entry", [
            "client": "acme", "project": "WEBSITE", "duration_minutes": 90,
            "start": "2026-03-10T23:30", "notes": "Homepage"
        ])
        let entry = try XCTUnwrap(added["entry"] as? [String: Any])
        let id = try XCTUnwrap(entry["id"] as? String)
        XCTAssertEqual(entry["date"] as? String, "2026-03-10")
        XCTAssertEqual(entry["start_time"] as? String, "23:30")

        XCTAssertEqual(try call("list_entries", ["from": "2026-03-10", "to": "2026-03-10"])["total_count"] as? Int, 1)
        XCTAssertEqual(try call("list_entries", ["from": "2026-03-11"])["total_count"] as? Int, 0)

        let updated = try XCTUnwrap(call("update_entry", ["entry_id": id, "duration_minutes": 30])["entry"] as? [String: Any])
        XCTAssertEqual((updated["duration"] as? [String: Any])?["minutes"] as? Double, 30)
        XCTAssertEqual(updated["notes"] as? String, "Homepage")

        _ = try call("delete_entry", ["entry_id": id])
        XCTAssertTrue(makeStore().entries.isEmpty)
    }

    func testPaginationAndSummary() throws {
        try addAcmeWebsite()
        _ = try call("add_project", ["client": "Acme", "name": "App"])
        for (day, project, minutes) in [("01", "Website", 60), ("02", "App", 30), ("02", "Website", 15)] {
            _ = try call("add_entry", [
                "client": "Acme", "project": project, "duration_minutes": minutes, "start": "2026-03-\(day)T09:00"
            ])
        }
        let firstPage = try call("list_entries", ["limit": 2])
        XCTAssertEqual((firstPage["entries"] as? [Any])?.count, 2)
        XCTAssertEqual(firstPage["next_offset"] as? Int, 2)
        XCTAssertNil(try call("list_entries", ["limit": 2, "offset": 2])["next_offset"])

        let byProject = try XCTUnwrap(call("summarize")["groups"] as? [[String: Any]])
        XCTAssertEqual(byProject.map { $0["project"] as? String }, ["Website", "App"])
        let byDay = try XCTUnwrap(call("summarize", ["group_by": "day"])["groups"] as? [[String: Any]])
        XCTAssertEqual(byDay.map { $0["day"] as? String }, ["2026-03-01", "2026-03-02"])
    }

    func testTimerLifecycleExcludesPausedTime() throws {
        try addAcmeWebsite()
        _ = try call("start_timer", ["client": "Acme", "project": "Website", "notes": "Draft"])
        XCTAssertTrue(try callFailing("start_timer", ["client": "Acme", "project": "Website"]).contains("already active"))
        now += 600
        _ = try call("pause_timer")
        now += 600
        _ = try call("resume_timer")
        now += 300
        let entry = try XCTUnwrap(call("stop_timer")["entry"] as? [String: Any])
        XCTAssertEqual((entry["duration"] as? [String: Any])?["minutes"] as? Double, 15)
        XCTAssertEqual(entry["notes"] as? String, "Draft")
        XCTAssertEqual(try call("get_timer")["state"] as? String, "stopped")
    }

    func testInvalidArgumentsExplainTheProblem() throws {
        try addAcmeWebsite()
        XCTAssertTrue(try callFailing("add_client", ["name": "ACME"]).contains("already exists"))
        XCTAssertTrue(try callFailing("list_entries", ["client": "Nobody"]).contains("Acme"))
        XCTAssertTrue(try callFailing("list_entries", ["from": "yesterday"]).contains("date like"))
        XCTAssertTrue(try callFailing("list_entries", ["clinet": "Acme"]).contains("Unknown argument"))
        XCTAssertTrue(try callFailing("list_entries", ["limit": true]).contains("number"))
        XCTAssertTrue(try callFailing("add_entry", [
            "client": "Acme", "project": "Website", "duration_minutes": 0
        ]).contains("greater than 0"))
    }

    // MARK: Sharing data with the app

    func testAppAndServerKeepEachOthersChanges() throws {
        let app = makeStore()
        app.addClient(name: "From app")
        _ = try call("add_client", ["name": "From server"])
        app.addClient(name: "Also from app")
        XCTAssertEqual(makeStore().clients.map(\.name), ["From app", "From server", "Also from app"])
    }

    func testRunningAppPicksUpServerChanges() throws {
        let app = makeStore()
        try addAcmeWebsite()
        _ = try call("start_timer", ["client": "Acme", "project": "Website"])
        let updated = expectation(for: NSPredicate { _, _ in app.isRunning && app.projects.count == 1 }, evaluatedWith: nil)
        wait(for: [updated], timeout: 5)
    }

    func testAppCannotLogATimerTheServerAlreadyStopped() throws {
        try addAcmeWebsite()
        _ = try call("start_timer", ["client": "Acme", "project": "Website"])
        let app = makeStore()
        XCTAssertTrue(app.isRunning)
        _ = try call("stop_timer")
        XCTAssertNil(app.stopTimer())
        XCTAssertEqual(makeStore().entries.count, 1)
    }

    func testUnreadableDatabaseIsNeverOverwritten() throws {
        _ = makeStore()
        let corrupt = Data("not json".utf8)
        try corrupt.write(to: databaseURL)
        XCTAssertTrue(try callFailing("add_client", ["name": "Acme"]).contains("Could not read"))
        XCTAssertFalse(makeStore().addClient(name: "Acme"))
        XCTAssertEqual(try Data(contentsOf: databaseURL), corrupt)
    }

    func testMissingSyncedDatabaseIsReportedWithoutChangingSettings() throws {
        let cloud = temporaryRoot.appendingPathComponent("Cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        try makeStore().connectStorage(to: cloud, existingDatabaseChoice: .replaceWithCurrent)
        _ = try call("add_client", ["name": "Acme"])
        try FileManager.default.removeItem(at: cloud)

        _ = try callFailing("add_client", ["name": "Other"])
        XCTAssertNotNil(defaults.data(forKey: "storage.directoryBookmark"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.path))
    }

    func testTimerIsKeptWhenItsEntryCannotBeSaved() throws {
        try addAcmeWebsite()
        _ = try call("start_timer", ["client": "Acme", "project": "Website"])
        let folder = databaseURL.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }

        XCTAssertTrue(try callFailing("stop_timer").contains("Could not save"))
        XCTAssertEqual(try call("get_timer")["state"] as? String, "running")
    }

    // MARK: Client setup

    func testSetupTextEscapesTheExecutablePath() throws {
        let path = #"/Apps/Mike's "Time" Tracker"#
        let setup = MCPClientSetup(executablePath: path)
        XCTAssertEqual(
            setup.claudeCodeCommand,
            #"claude mcp add --scope user time-tracker -- '/Apps/Mike'\''s "Time" Tracker' --mcp"#
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(setup.jsonConfiguration.utf8)) as? [String: Any])
        let server = (json["mcpServers"] as? [String: Any])?["time-tracker"] as? [String: Any]
        XCTAssertEqual(server?["command"] as? String, path)
        XCTAssertEqual(server?["args"] as? [String], ["--mcp"])
    }

    // MARK: Helpers

    private func makeStore(isHeadless: Bool = false) -> DataStore {
        DataStore(defaults: defaults, applicationSupportDirectory: supportDirectory, isHeadless: isHeadless)
    }

    private func addAcmeWebsite() throws {
        _ = try call("add_client", ["name": "Acme"])
        _ = try call("add_project", ["client": "Acme", "name": "Website"])
    }

    private func send(_ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": method, "params": params]
        let response = try XCTUnwrap(server.respond(to: JSONSerialization.data(withJSONObject: request)))
        XCTAssertFalse(response.contains(UInt8(ascii: "\n")))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
    }

    private func errorCode(_ response: [String: Any]) -> Int? {
        (response["error"] as? [String: Any])?["code"] as? Int
    }

    private func callResult(_ tool: String, _ arguments: [String: Any]) throws -> [String: Any] {
        let response = try send("tools/call", ["name": "timetracker_\(tool)", "arguments": arguments])
        return try XCTUnwrap(response["result"] as? [String: Any])
    }

    private func call(_ tool: String, _ arguments: [String: Any] = [:]) throws -> [String: Any] {
        let result = try callResult(tool, arguments)
        XCTAssertEqual(result["isError"] as? Bool, false, "\(result)")
        return try XCTUnwrap(result["structuredContent"] as? [String: Any], "\(result)")
    }

    private func callFailing(_ tool: String, _ arguments: [String: Any] = [:]) throws -> String {
        let result = try callResult(tool, arguments)
        XCTAssertEqual(result["isError"] as? Bool, true)
        return try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
    }
}
