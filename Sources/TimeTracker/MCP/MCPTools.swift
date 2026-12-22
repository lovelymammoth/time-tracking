import Foundation

struct MCPToolError: Error {
    var message: String

    init(_ message: String) {
        self.message = message
    }
}

/// The tools offered to MCP clients, implemented on top of `DataStore`.
///
/// Each call opens a fresh store, so it always sees the latest data, timer, and storage
/// location chosen in the app.
final class MCPTools {
    private struct Tool {
        var name: String
        var title: String
        var description: String
        var properties: [String: [String: Any]] = [:]
        var required: [String] = []
        var isReadOnly = false
        var isDestructive = false
        var isIdempotent = false
        var run: (DataStore, MCPArguments) throws -> [String: Any]
    }

    /// What the app shows about a tool.
    struct Summary: Identifiable {
        var name: String
        var title: String
        var isReadOnly: Bool

        var id: String { name }
    }

    private let makeStore: () -> DataStore
    private let now: () -> Date
    private lazy var tools = makeTools()

    init(
        makeStore: @escaping () -> DataStore = { DataStore(isHeadless: true) },
        now: @escaping () -> Date = Date.init
    ) {
        self.makeStore = makeStore
        self.now = now
    }

    var summaries: [Summary] {
        tools.map { Summary(name: $0.name, title: $0.title, isReadOnly: $0.isReadOnly) }
    }

    var definitions: [[String: Any]] {
        tools.map { tool in
            var schema: [String: Any] = ["type": "object", "additionalProperties": false]
            if !tool.properties.isEmpty { schema["properties"] = tool.properties }
            if !tool.required.isEmpty { schema["required"] = tool.required }
            return [
                "name": tool.name,
                "title": tool.title,
                "description": tool.description,
                "inputSchema": schema,
                "annotations": [
                    "readOnlyHint": tool.isReadOnly,
                    "destructiveHint": tool.isDestructive,
                    "idempotentHint": tool.isReadOnly || tool.isIdempotent,
                    "openWorldHint": false
                ]
            ]
        }
    }

    func contains(_ name: String) -> Bool {
        tools.contains { $0.name == name }
    }

    func call(_ name: String, arguments: [String: Any]) throws -> [String: Any] {
        guard let tool = tools.first(where: { $0.name == name }) else {
            throw MCPToolError("Unknown tool: \(name)")
        }
        if let unknown = arguments.keys.sorted().first(where: { tool.properties[$0] == nil }) {
            let accepted = tool.properties.keys.sorted().joined(separator: ", ")
            throw MCPToolError("Unknown argument '\(unknown)'. Accepted arguments: \(accepted.isEmpty ? "none" : accepted).")
        }
        let parsed = MCPArguments(values: arguments.filter { !($0.value is NSNull) })
        for key in tool.required where !parsed.has(key) {
            throw MCPToolError("Missing required argument '\(key)'.")
        }

        let store = makeStore()
        if let problem = store.storageErrorMessage { throw MCPToolError(problem) }
        return try tool.run(store, parsed)
    }

    // MARK: Definitions

    private func makeTools() -> [Tool] {
        let client: [String: Any] = ["type": "string", "description": "Client name (case-insensitive) or id"]
        let project: [String: Any] = ["type": "string", "description": "Project name (case-insensitive) or id"]
        let notes: [String: Any] = ["type": "string", "description": "What was worked on"]
        let from: [String: Any] = ["type": "string", "description": "First day to include, YYYY-MM-DD"]
        let to: [String: Any] = ["type": "string", "description": "Last day to include, YYYY-MM-DD"]
        let entryId: [String: Any] = ["type": "string", "description": "Entry id from timetracker_list_entries"]
        let minutes: [String: Any] = [
            "type": "number", "exclusiveMinimum": 0, "description": "Duration in minutes, e.g. 90 for 1h 30m"
        ]
        let start: [String: Any] = [
            "type": "string",
            "description": "Start as YYYY-MM-DDTHH:MM in local time, or ISO 8601 with a UTC offset"
        ]

        return [
            Tool(
                name: "timetracker_list_projects",
                title: "List clients and projects",
                description: "List every client with its projects.",
                isReadOnly: true,
                run: listProjects
            ),
            Tool(
                name: "timetracker_add_client",
                title: "Add client",
                description: "Create a client. Fails if one with the same name exists.",
                properties: ["name": ["type": "string", "description": "Client name"]],
                required: ["name"],
                run: addClient
            ),
            Tool(
                name: "timetracker_add_project",
                title: "Add project",
                description: "Create a project under an existing client. Fails if that client already has a project with the same name.",
                properties: ["client": client, "name": ["type": "string", "description": "Project name"]],
                required: ["client", "name"],
                run: addProject
            ),
            Tool(
                name: "timetracker_list_entries",
                title: "List time entries",
                description: "List logged time entries, newest first, with the total duration of all matches. Does not include a running timer.",
                properties: [
                    "client": client, "project": project, "from": from, "to": to,
                    "search": ["type": "string", "description": "Only entries whose notes contain this text"],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 200, "default": 50],
                    "offset": ["type": "integer", "minimum": 0, "default": 0]
                ],
                isReadOnly: true,
                run: listEntries
            ),
            Tool(
                name: "timetracker_summarize",
                title: "Summarize tracked time",
                description: "Total logged time grouped by client, project, day, or month. Prefer this over adding up entries. Does not include a running timer.",
                properties: [
                    "group_by": ["type": "string", "enum": ["client", "project", "day", "month"], "default": "project"],
                    "client": client, "project": project, "from": from, "to": to
                ],
                isReadOnly: true,
                run: summarize
            ),
            Tool(
                name: "timetracker_add_entry",
                title: "Add time entry",
                description: "Log time that was already worked. To time work as it happens, use timetracker_start_timer.",
                properties: [
                    "client": client, "project": project, "duration_minutes": minutes, "notes": notes,
                    "start": start.merging(["description": "\(start["description"]!). Defaults to now minus the duration"]) { $1 }
                ],
                required: ["client", "project", "duration_minutes"],
                run: addEntry
            ),
            Tool(
                name: "timetracker_update_entry",
                title: "Update time entry",
                description: "Change fields of a logged entry. Omitted fields keep their value. Moving an entry to another client also requires a project.",
                properties: [
                    "entry_id": entryId, "client": client, "project": project,
                    "start": start, "duration_minutes": minutes, "notes": notes
                ],
                required: ["entry_id"],
                isDestructive: true,
                isIdempotent: true,
                run: updateEntry
            ),
            Tool(
                name: "timetracker_delete_entry",
                title: "Delete time entry",
                description: "Permanently delete a logged entry. This cannot be undone.",
                properties: ["entry_id": entryId],
                required: ["entry_id"],
                isDestructive: true,
                run: deleteEntry
            ),
            Tool(
                name: "timetracker_get_timer",
                title: "Get timer",
                description: "Show whether the timer is running, for which project, and its elapsed time.",
                isReadOnly: true,
                run: { store, _ in self.timerStatus(store) }
            ),
            Tool(
                name: "timetracker_start_timer",
                title: "Start timer",
                description: "Start the live timer. Only one timer can run at a time; fails if one is already running or paused.",
                properties: ["client": client, "project": project, "notes": notes],
                required: ["client", "project"],
                run: startTimer
            ),
            Tool(
                name: "timetracker_pause_timer",
                title: "Pause timer",
                description: "Pause the running timer. Paused time is not counted.",
                run: { store, _ in
                    guard store.pauseTimer(at: self.now()) else {
                        throw self.failure(store, store.isRunning ? "The timer is already paused." : "No timer is running.")
                    }
                    return self.timerStatus(store)
                }
            ),
            Tool(
                name: "timetracker_resume_timer",
                title: "Resume timer",
                description: "Resume the paused timer.",
                run: { store, _ in
                    guard store.resumeTimer(at: self.now()) else {
                        throw self.failure(store, store.isRunning ? "The timer is not paused." : "No timer is running.")
                    }
                    return self.timerStatus(store)
                }
            ),
            Tool(
                name: "timetracker_stop_timer",
                title: "Stop timer",
                description: "Stop the timer and log its time as an entry.",
                properties: ["notes": ["type": "string", "description": "Replaces the notes on the timer. Omit to keep them"]],
                run: { store, arguments in
                    let notes = try arguments.string("notes")
                    guard let entry = store.stopTimer(at: self.now(), notes: notes) else {
                        throw self.failure(store, "No timer is running.")
                    }
                    return ["entry": self.describe(entry, in: store)]
                }
            )
        ]
    }

    // MARK: Clients and projects

    private func listProjects(_ store: DataStore, _: MCPArguments) throws -> [String: Any] {
        ["clients": store.clients.map { client in
            [
                "id": client.id.uuidString,
                "name": client.name,
                "projects": store.projects(for: client.id).map { ["id": $0.id.uuidString, "name": $0.name] }
            ] as [String: Any]
        }]
    }

    private func addClient(_ store: DataStore, _ arguments: MCPArguments) throws -> [String: Any] {
        let name = try arguments.name("name")
        if let existing = store.clients.first(where: { Self.matches($0.name, name) }) {
            throw MCPToolError("A client named '\(existing.name)' already exists (id \(existing.id.uuidString)).")
        }
        guard store.addClient(name: name), let client = store.clients.last else { throw failure(store) }
        return ["client": ["id": client.id.uuidString, "name": client.name]]
    }

    private func addProject(_ store: DataStore, _ arguments: MCPArguments) throws -> [String: Any] {
        let client = try findClient(arguments.name("client"), in: store)
        let name = try arguments.name("name")
        if let existing = store.projects(for: client.id).first(where: { Self.matches($0.name, name) }) {
            throw MCPToolError("\(client.name) already has a project named '\(existing.name)' (id \(existing.id.uuidString)).")
        }
        guard store.addProject(name: name, clientId: client.id), let project = store.projects.last else {
            throw failure(store)
        }
        return ["project": ["id": project.id.uuidString, "name": project.name, "client": client.name]]
    }

    // MARK: Entries

    private func filteredEntries(_ store: DataStore, _ arguments: MCPArguments) throws -> [TimeEntry] {
        let client = try arguments.string("client").map { try findClient($0, in: store) }
        // A project name can exist under several clients; without a client, match them all.
        let projectIds = try arguments.string("project").map { reference in
            Set(try findProjects(reference, client: client, in: store).map(\.id))
        }
        let from = try arguments.day("from")
        let to = try arguments.day("to")
        if let from, let to, from > to {
            throw MCPToolError("'from' must not be after 'to'.")
        }
        let end = to.flatMap { Calendar.current.date(byAdding: .day, value: 1, to: $0) }
        let search = try arguments.string("search")

        return store.entries.filter { entry in
            if let client, entry.clientId != client.id { return false }
            if let projectIds, !projectIds.contains(entry.projectId) { return false }
            if let from, entry.date < from { return false }
            if let end, entry.date >= end { return false }
            if let search, !search.isEmpty, !entry.notes.localizedCaseInsensitiveContains(search) { return false }
            return true
        }
        .sorted { $0.startTime > $1.startTime }
    }

    private func listEntries(_ store: DataStore, _ arguments: MCPArguments) throws -> [String: Any] {
        let matches = try filteredEntries(store, arguments)
        let limit = try arguments.integer("limit", in: 1...200) ?? 50
        let offset = try arguments.integer("offset", in: 0...Int(Int32.max)) ?? 0
        let page = matches.dropFirst(offset).prefix(limit)
        var result: [String: Any] = [
            "entries": page.map { describe($0, in: store) },
            "total_count": matches.count,
            "total": Self.duration(matches.reduce(0) { $0 + $1.durationSeconds })
        ]
        if offset + page.count < matches.count { result["next_offset"] = offset + page.count }
        return result
    }

    private func summarize(_ store: DataStore, _ arguments: MCPArguments) throws -> [String: Any] {
        let grouping = try arguments.string("group_by") ?? "project"
        let label: (TimeEntry) -> [String]
        switch grouping {
        case "client": label = { [Self.clientName($0.clientId, in: store)] }
        case "project":
            label = { [Self.clientName($0.clientId, in: store), Self.projectName($0.projectId, in: store)] }
        case "day": label = { [Self.format($0.date, "yyyy-MM-dd")] }
        case "month": label = { [Self.format($0.date, "yyyy-MM")] }
        default: throw MCPToolError("'group_by' must be one of: client, project, day, month.")
        }

        let entries = try filteredEntries(store, arguments)
        let isByTime = grouping == "day" || grouping == "month"
        let groups = Dictionary(grouping: entries, by: label)
            .map { (labels: $0.key, count: $0.value.count, seconds: $0.value.reduce(0) { $0 + $1.durationSeconds }) }
            .sorted { isByTime || $0.seconds == $1.seconds
                ? $0.labels.lexicographicallyPrecedes($1.labels)
                : $0.seconds > $1.seconds }

        return [
            "groups": groups.map { group in
                var item: [String: Any] = ["entry_count": group.count, "total": Self.duration(group.seconds)]
                if grouping == "project" {
                    item["client"] = group.labels[0]
                    item["project"] = group.labels[1]
                } else {
                    item[grouping] = group.labels[0]
                }
                return item
            },
            "entry_count": entries.count,
            "total": Self.duration(entries.reduce(0) { $0 + $1.durationSeconds })
        ]
    }

    private func addEntry(_ store: DataStore, _ arguments: MCPArguments) throws -> [String: Any] {
        let (client, project) = try requiredProject(store, arguments)
        guard let seconds = try arguments.durationSeconds("duration_minutes") else {
            throw MCPToolError("Missing required argument 'duration_minutes'.")
        }
        let start = try arguments.dateTime("start") ?? now().addingTimeInterval(-seconds)
        let entry = TimeEntry(
            clientId: client.id,
            projectId: project.id,
            date: start,
            startTime: start,
            durationSeconds: seconds,
            notes: try arguments.string("notes") ?? ""
        )
        guard store.addEntry(entry) else { throw failure(store) }
        return ["entry": describe(entry, in: store)]
    }

    private func updateEntry(_ store: DataStore, _ arguments: MCPArguments) throws -> [String: Any] {
        var entry = try findEntry(store, arguments)

        if let reference = try arguments.string("client") {
            let client = try findClient(reference, in: store)
            if client.id != entry.clientId && !arguments.has("project") {
                throw MCPToolError("Moving an entry to another client also requires 'project'.")
            }
            entry.clientId = client.id
        }
        if let reference = try arguments.string("project") {
            guard let client = store.clients.first(where: { $0.id == entry.clientId }) else {
                throw MCPToolError("This entry's client no longer exists. Pass 'client' as well.")
            }
            entry.projectId = try findProject(reference, client: client, in: store).id
        }
        if let start = try arguments.dateTime("start") {
            entry.date = start
            entry.startTime = start
        }
        if let seconds = try arguments.durationSeconds("duration_minutes") { entry.durationSeconds = seconds }
        if let notes = try arguments.string("notes") { entry.notes = notes }

        guard store.updateEntry(entry) else { throw failure(store, "That entry no longer exists.") }
        return ["entry": describe(entry, in: store)]
    }

    private func deleteEntry(_ store: DataStore, _ arguments: MCPArguments) throws -> [String: Any] {
        let entry = try findEntry(store, arguments)
        guard store.deleteEntry(entry) else { throw failure(store) }
        return ["deleted_entry": describe(entry, in: store)]
    }

    // MARK: Timer

    private func startTimer(_ store: DataStore, _ arguments: MCPArguments) throws -> [String: Any] {
        let (client, project) = try requiredProject(store, arguments)
        let notes = try arguments.string("notes") ?? ""
        guard store.startTimer(clientId: client.id, projectId: project.id, at: now(), notes: notes) else {
            throw failure(store, "A timer is already active. Stop it with timetracker_stop_timer first.")
        }
        return timerStatus(store)
    }

    private func timerStatus(_ store: DataStore) -> [String: Any] {
        guard store.isRunning, let start = store.runningStart else { return ["state": "stopped"] }
        return [
            "state": store.isPaused ? "paused" : "running",
            "client": store.runningClientId.map { Self.clientName($0, in: store) } ?? "Unknown",
            "project": store.runningProjectId.map { Self.projectName($0, in: store) } ?? "Unknown",
            "started_at": Self.format(start, "yyyy-MM-dd'T'HH:mm:ssxxx"),
            "elapsed": Self.duration(store.elapsedDuration(at: now())),
            "notes": store.runningNotes
        ]
    }

    // MARK: Lookup

    private func requiredProject(_ store: DataStore, _ arguments: MCPArguments) throws -> (Client, Project) {
        let client = try findClient(arguments.name("client"), in: store)
        return (client, try findProject(arguments.name("project"), client: client, in: store))
    }

    private func findClient(_ reference: String, in store: DataStore) throws -> Client {
        let matches = store.clients.filter { $0.id == UUID(uuidString: reference) || Self.matches($0.name, reference) }
        guard let client = matches.first else {
            throw MCPToolError("No client '\(reference)'. Existing clients: \(Self.list(store.clients.map(\.name))).")
        }
        guard matches.count == 1 else {
            throw MCPToolError("Several clients are named '\(reference)'. Use an id: \(Self.list(matches.map(\.id.uuidString))).")
        }
        return client
    }

    private func findProjects(_ reference: String, client: Client?, in store: DataStore) throws -> [Project] {
        let candidates = client.map { store.projects(for: $0.id) } ?? store.projects
        let matches = candidates.filter { $0.id == UUID(uuidString: reference) || Self.matches($0.name, reference) }
        guard !matches.isEmpty else {
            let owner = client.map { " for \($0.name)" } ?? ""
            throw MCPToolError("No project '\(reference)'\(owner). Existing projects: \(Self.list(candidates.map(\.name))).")
        }
        return matches
    }

    private func findProject(_ reference: String, client: Client, in store: DataStore) throws -> Project {
        let matches = try findProjects(reference, client: client, in: store)
        guard matches.count == 1 else {
            throw MCPToolError("\(client.name) has several projects named '\(reference)'. Use an id: \(Self.list(matches.map(\.id.uuidString))).")
        }
        return matches[0]
    }

    private func findEntry(_ store: DataStore, _ arguments: MCPArguments) throws -> TimeEntry {
        let reference = try arguments.name("entry_id")
        guard let id = UUID(uuidString: reference), let entry = store.entries.first(where: { $0.id == id }) else {
            throw MCPToolError("No entry with id '\(reference)'. Find ids with timetracker_list_entries.")
        }
        return entry
    }

    // MARK: Output

    private func failure(_ store: DataStore, _ fallback: String = "The change could not be saved.") -> MCPToolError {
        MCPToolError(store.storageErrorMessage ?? fallback)
    }

    private func describe(_ entry: TimeEntry, in store: DataStore) -> [String: Any] {
        [
            "id": entry.id.uuidString,
            "client": Self.clientName(entry.clientId, in: store),
            "project": Self.projectName(entry.projectId, in: store),
            // The app stores and edits the day and the time of day separately.
            "date": Self.format(entry.date, "yyyy-MM-dd"),
            "start_time": Self.format(entry.startTime, "HH:mm"),
            "duration": Self.duration(entry.durationSeconds),
            "notes": entry.notes
        ]
    }

    private static func duration(_ seconds: Double) -> [String: Any] {
        let total = Int(seconds)
        return [
            "minutes": (seconds / 60 * 100).rounded() / 100,
            "text": String(format: "%dh %02dm", total / 3600, (total % 3600) / 60)
        ]
    }

    private static func format(_ date: Date, _ pattern: String) -> String {
        MCPArguments.formatter(pattern).string(from: date)
    }

    private static func clientName(_ id: UUID, in store: DataStore) -> String {
        store.clients.first { $0.id == id }?.name ?? "Unknown"
    }

    private static func projectName(_ id: UUID, in store: DataStore) -> String {
        store.projects.first { $0.id == id }?.name ?? "Unknown"
    }

    private static func matches(_ lhs: String, _ rhs: String) -> Bool {
        lhs.trimmingCharacters(in: .whitespaces)
            .localizedCaseInsensitiveCompare(rhs.trimmingCharacters(in: .whitespaces)) == .orderedSame
    }

    private static func list(_ items: [String]) -> String {
        items.isEmpty ? "none" : items.joined(separator: ", ")
    }
}

/// Typed access to tool arguments, with errors a model can act on.
struct MCPArguments {
    var values: [String: Any]

    func has(_ key: String) -> Bool {
        values[key] != nil
    }

    func string(_ key: String) throws -> String? {
        guard let value = values[key] else { return nil }
        guard let string = value as? String else { throw MCPToolError("'\(key)' must be a string.") }
        return string
    }

    /// A required, non-blank string.
    func name(_ key: String) throws -> String {
        let value = try string(key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !value.isEmpty else { throw MCPToolError("'\(key)' must not be empty.") }
        return value
    }

    private func number(_ key: String) throws -> Double? {
        guard let value = values[key] else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw MCPToolError("'\(key)' must be a number.")
        }
        return number.doubleValue
    }

    func integer(_ key: String, in range: ClosedRange<Int>) throws -> Int? {
        guard let value = try number(key) else { return nil }
        guard let integer = Int(exactly: value), range.contains(integer) else {
            throw MCPToolError("'\(key)' must be a whole number from \(range.lowerBound) to \(range.upperBound).")
        }
        return integer
    }

    func durationSeconds(_ key: String) throws -> Double? {
        guard let minutes = try number(key) else { return nil }
        // The upper bound (one year) only guards against nonsense values.
        guard minutes > 0, minutes <= 525_600 else {
            throw MCPToolError("'\(key)' must be greater than 0 and at most 525600.")
        }
        return minutes * 60
    }

    /// Local midnight of a YYYY-MM-DD day.
    func day(_ key: String) throws -> Date? {
        guard let text = try string(key) else { return nil }
        guard let date = Self.parse(text, "yyyy-MM-dd") else {
            throw MCPToolError("'\(key)' must be a date like 2026-01-31.")
        }
        return Calendar.current.startOfDay(for: date)
    }

    func dateTime(_ key: String) throws -> Date? {
        guard let text = try string(key) else { return nil }
        let patterns = [
            "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd'T'HH:mmXXXXX", "yyyy-MM-dd'T'HH:mm:ssXXXXX", "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX"
        ]
        for pattern in patterns {
            if let date = Self.parse(text, pattern) { return date }
        }
        throw MCPToolError("'\(key)' must be a date and time like 2026-01-31T09:30.")
    }

    private static func parse(_ text: String, _ pattern: String) -> Date? {
        let formatter = formatter(pattern)
        formatter.isLenient = false
        return formatter.date(from: text)
    }

    static func formatter(_ pattern: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = pattern
        return formatter
    }
}
