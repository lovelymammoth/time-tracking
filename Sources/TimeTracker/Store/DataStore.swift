import Foundation
import Combine
import AppKit

final class DataStore: ObservableObject {
    enum ExistingDatabaseChoice {
        case useExisting
        case replaceWithCurrent
    }

    static let syncedDatabaseFilename = "TimeTracker-data.json"

    @Published var clients: [Client] = []
    @Published var projects: [Project] = []
    @Published var entries: [TimeEntry] = []

    @Published var isRunning: Bool = false
    @Published var runningClientId: UUID?
    @Published var runningProjectId: UUID?
    @Published var runningStart: Date?
    @Published var isPaused: Bool = false
    @Published var runningPausedAt: Date?
    @Published var runningPausedDuration: TimeInterval = 0
    @Published var runningNotes: String = ""

    @Published private(set) var databaseURL: URL
    @Published private(set) var lastSavedAt: Date?
    @Published private(set) var storageErrorMessage: String?

    private struct PersistedData: Codable {
        var clients: [Client]
        var projects: [Project]
        var entries: [TimeEntry]
    }

    private static let storageBookmarkKey = "storage.directoryBookmark"

    private static let externalChangeNotification = Notification.Name(
        "com.lovelymammoth.timetracker.externalChange"
    )

    /// True when this store belongs to the MCP server process rather than the app.
    /// A headless store never changes the user's storage settings and refuses to
    /// write when it cannot be sure it is looking at the real database.
    private let isHeadless: Bool
    /// False until the database has been read (or confirmed not to exist yet), so an
    /// unreadable file is never overwritten with empty data.
    private var hasLoadedDatabase = false
    private var hasUnsavedChanges = false
    private var isStorageUnavailable = false

    private let lockURL: URL
    private var lockDepth = 0
    private var changedWhileLocked = false

    private let localDatabaseURL: URL
    private let defaults: UserDefaults
    private var securityScopedDirectoryURL: URL?
    private var cancellables: Set<AnyCancellable> = []

    var isUsingCustomStorage: Bool {
        databaseURL.standardizedFileURL != localDatabaseURL.standardizedFileURL
    }

    var storageDirectoryURL: URL {
        databaseURL.deletingLastPathComponent()
    }

    init(
        defaults: UserDefaults = .standard,
        applicationSupportDirectory: URL? = nil,
        isHeadless: Bool = false
    ) {
        self.defaults = defaults
        self.isHeadless = isHeadless

        let supportDir = (applicationSupportDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
            .appendingPathComponent("TimeTracker", isDirectory: true)
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)

        let localURL = supportDir.appendingPathComponent("data.json")
        localDatabaseURL = localURL
        databaseURL = localURL
        lockURL = supportDir.appendingPathComponent("data.lock")

        // Pick up values another process may have written to the same defaults domain.
        defaults.synchronize()
        restoreStorageLocation()
        load()
        restoreRunningTimer()

        guard !isHeadless else { return }

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.refreshFromOtherProcesses() }
            .store(in: &cancellables)

        DistributedNotificationCenter.default()
            .publisher(for: Self.externalChangeNotification)
            .filter { ($0.object as? String) == supportDir.path }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshFromOtherProcesses() }
            .store(in: &cancellables)
    }

    deinit {
        securityScopedDirectoryURL?.stopAccessingSecurityScopedResource()
    }

    func load() {
        guard !isStorageUnavailable else { return }

        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            if isHeadless && isUsingCustomStorage {
                storageErrorMessage = "The synced database was not found at \(databaseURL.path)."
            } else {
                hasLoadedDatabase = true
            }
            return
        }

        do {
            let decoded = try readPersistedData(from: databaseURL)
            apply(decoded)
            hasLoadedDatabase = true
            hasUnsavedChanges = false
            storageErrorMessage = nil
        } catch {
            storageErrorMessage = "Could not read the database: \(error.localizedDescription)"
        }
    }

    func reloadFromDisk() {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else { return }
        load()
    }

    func save() {
        do {
            try writeCurrentData(to: databaseURL)
            lastSavedAt = Date()
            hasUnsavedChanges = false
            storageErrorMessage = nil
            changedWhileLocked = true
        } catch {
            hasUnsavedChanges = true
            storageErrorMessage = "Could not save the database: \(error.localizedDescription)"
        }
    }

    // MARK: Sharing data between the app and the MCP server

    private func refreshFromOtherProcesses() {
        if !hasUnsavedChanges { reloadFromDisk() }
        syncRunningTimer()
    }

    /// Applies a change on top of the latest data on disk, so the app and the MCP
    /// server never overwrite each other's changes. Returns whether it was saved.
    @discardableResult
    private func mutate(_ change: () -> Void) -> Bool {
        withDatabaseLock {
            // After a failed save, memory is newer than the file: keep it.
            if !hasUnsavedChanges { load() }
            guard hasLoadedDatabase, !isStorageUnavailable else { return false }
            change()
            save()
            return !hasUnsavedChanges
        } ?? false
    }

    /// Runs `body` while holding a lock shared by every Time Tracker process.
    /// Re-entrant within one store. Returns nil only for a headless store that could
    /// not get the lock; the app carries on instead, so its UI can never be blocked.
    private func withDatabaseLock<T>(_ body: () -> T) -> T? {
        guard lockDepth == 0 else { return body() }

        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        var isLocked = false
        if descriptor >= 0 {
            let deadline = Date().addingTimeInterval(2)
            repeat {
                isLocked = flock(descriptor, LOCK_EX | LOCK_NB) == 0
                if !isLocked { usleep(20_000) }
            } while !isLocked && Date() < deadline
        }
        defer {
            if descriptor >= 0 { close(descriptor) }
        }

        if !isLocked && isHeadless {
            storageErrorMessage = "The database is busy. Try again in a moment."
            return nil
        }

        lockDepth += 1
        changedWhileLocked = false
        let result = body()
        lockDepth -= 1

        if isHeadless && changedWhileLocked {
            defaults.synchronize()
            DistributedNotificationCenter.default().postNotificationName(
                Self.externalChangeNotification,
                object: lockURL.deletingLastPathComponent().path,
                userInfo: nil,
                deliverImmediately: true
            )
        }
        return result
    }

    func connectStorage(
        to directoryURL: URL,
        existingDatabaseChoice: ExistingDatabaseChoice
    ) throws {
        let destinationURL = directoryURL.appendingPathComponent(Self.syncedDatabaseFilename)
        let bookmark = try directoryURL.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        if !hasUnsavedChanges { reloadFromDisk() }
        let startedAccessing = directoryURL.startAccessingSecurityScopedResource()
        var shouldStopNewAccess = startedAccessing

        do {
            if FileManager.default.fileExists(atPath: destinationURL.path),
               existingDatabaseChoice == .useExisting {
                let existingData = try readPersistedData(from: destinationURL)
                apply(existingData)
            } else {
                try writeCurrentData(to: destinationURL)
            }

            securityScopedDirectoryURL?.stopAccessingSecurityScopedResource()
            securityScopedDirectoryURL = startedAccessing ? directoryURL : nil
            shouldStopNewAccess = false

            databaseURL = destinationURL
            defaults.set(bookmark, forKey: Self.storageBookmarkKey)
            lastSavedAt = Date()
            hasLoadedDatabase = true
            hasUnsavedChanges = false
            storageErrorMessage = nil
        } catch {
            if shouldStopNewAccess {
                directoryURL.stopAccessingSecurityScopedResource()
            }
            storageErrorMessage = "Could not use the selected folder: \(error.localizedDescription)"
            throw error
        }
    }

    func returnToLocalStorage() throws {
        if !hasUnsavedChanges { reloadFromDisk() }
        do {
            try writeCurrentData(to: localDatabaseURL)
            securityScopedDirectoryURL?.stopAccessingSecurityScopedResource()
            securityScopedDirectoryURL = nil
            databaseURL = localDatabaseURL
            defaults.removeObject(forKey: Self.storageBookmarkKey)
            lastSavedAt = Date()
            hasLoadedDatabase = true
            hasUnsavedChanges = false
            storageErrorMessage = nil
        } catch {
            storageErrorMessage = "Could not return to local storage: \(error.localizedDescription)"
            throw error
        }
    }

    func clearStorageError() {
        storageErrorMessage = nil
    }

    private func restoreStorageLocation() {
        guard let bookmark = defaults.data(forKey: Self.storageBookmarkKey) else { return }

        do {
            var isStale = false
            let directoryURL = try URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )

            let startedAccessing = directoryURL.startAccessingSecurityScopedResource()
            securityScopedDirectoryURL = startedAccessing ? directoryURL : nil
            databaseURL = directoryURL.appendingPathComponent(Self.syncedDatabaseFilename)

            if isStale && !isHeadless {
                let refreshedBookmark = try directoryURL.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                defaults.set(refreshedBookmark, forKey: Self.storageBookmarkKey)
            }
        } catch {
            if isHeadless {
                isStorageUnavailable = true
                storageErrorMessage = "The synced storage folder is not available: \(error.localizedDescription)"
                return
            }
            defaults.removeObject(forKey: Self.storageBookmarkKey)
            databaseURL = localDatabaseURL
            storageErrorMessage = "The saved storage folder is no longer available. Using local storage."
        }
    }

    private func readPersistedData(from url: URL) throws -> PersistedData {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(PersistedData.self, from: data)
    }

    private func writeCurrentData(to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let persistedData = PersistedData(clients: clients, projects: projects, entries: entries)
        let encoded = try JSONEncoder().encode(persistedData)
        try encoded.write(to: url, options: .atomic)
    }

    private func apply(_ data: PersistedData) {
        assign(\.clients, data.clients)
        assign(\.projects, data.projects)
        assign(\.entries, data.entries)
    }

    /// Publishes only real changes, so reloads do not redraw the UI needlessly.
    private func assign<Value: Equatable>(
        _ keyPath: ReferenceWritableKeyPath<DataStore, Value>,
        _ value: Value
    ) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    // MARK: Clients

    @discardableResult
    func addClient(name: String) -> Bool {
        mutate { clients.append(Client(name: name)) }
    }

    func deleteClient(_ client: Client) {
        mutate {
            let projectIds = projects.filter { $0.clientId == client.id }.map { $0.id }
            entries.removeAll { projectIds.contains($0.projectId) || $0.clientId == client.id }
            projects.removeAll { $0.clientId == client.id }
            clients.removeAll { $0.id == client.id }
        }
    }

    // MARK: Projects

    @discardableResult
    func addProject(name: String, clientId: UUID) -> Bool {
        mutate { projects.append(Project(name: name, clientId: clientId)) }
    }

    func deleteProject(_ project: Project) {
        mutate {
            entries.removeAll { $0.projectId == project.id }
            projects.removeAll { $0.id == project.id }
        }
    }

    func projects(for clientId: UUID) -> [Project] {
        projects.filter { $0.clientId == clientId }
    }

    // MARK: Entries

    @discardableResult
    func addEntry(_ entry: TimeEntry) -> Bool {
        mutate { entries.append(entry) }
    }

    @discardableResult
    func deleteEntry(_ entry: TimeEntry) -> Bool {
        mutate { entries.removeAll { $0.id == entry.id } }
    }

    @discardableResult
    func updateEntry(_ entry: TimeEntry) -> Bool {
        var found = false
        let saved = mutate {
            guard let idx = entries.firstIndex(where: { $0.id == entry.id }) else { return }
            entries[idx] = entry
            found = true
        }
        return saved && found
    }

    func entries(for clientId: UUID) -> [TimeEntry] {
        entries.filter { $0.clientId == clientId }.sorted { $0.startTime > $1.startTime }
    }

    // MARK: Stopwatch

    /// Runs a timer change on top of the latest timer state from any process.
    private func withCurrentTimer<T>(_ body: () -> T) -> T? {
        withDatabaseLock {
            syncRunningTimer()
            return body()
        }
    }

    /// Returns false, leaving the timer alone, if one is already running.
    @discardableResult
    func startTimer(clientId: UUID, projectId: UUID, at start: Date = Date(), notes: String? = nil) -> Bool {
        withCurrentTimer {
            guard !isRunning else { return false }
            isRunning = true
            isPaused = false
            runningClientId = clientId
            runningProjectId = projectId
            runningStart = start
            runningPausedAt = nil
            runningPausedDuration = 0
            if let notes { runningNotes = notes }
            persistRunningTimer()
            return true
        } ?? false
    }

    @discardableResult
    func pauseTimer(at pauseDate: Date = Date()) -> Bool {
        withCurrentTimer {
            guard isRunning, !isPaused else { return false }
            isPaused = true
            runningPausedAt = pauseDate
            persistRunningTimer()
            return true
        } ?? false
    }

    @discardableResult
    func resumeTimer(at resumeDate: Date = Date()) -> Bool {
        withCurrentTimer {
            guard isRunning, isPaused, let pausedAt = runningPausedAt else { return false }
            runningPausedDuration += max(0, resumeDate.timeIntervalSince(pausedAt))
            isPaused = false
            runningPausedAt = nil
            persistRunningTimer()
            return true
        } ?? false
    }

    func updateRunningNotes(_ notes: String) {
        guard isRunning else {
            runningNotes = notes
            return
        }
        _ = withCurrentTimer {
            guard isRunning else { return }
            runningNotes = notes
            persistRunningTimer()
        }
    }

    func elapsedDuration(at date: Date = Date()) -> TimeInterval {
        guard let start = runningStart else { return 0 }
        let effectiveEnd = isPaused ? (runningPausedAt ?? date) : date
        return max(0, effectiveEnd.timeIntervalSince(start) - runningPausedDuration)
    }

    /// Logs the running timer as an entry. The timer is kept if the entry could not be recorded.
    @discardableResult
    func stopTimer(at stopDate: Date = Date(), notes: String? = nil) -> TimeEntry? {
        withCurrentTimer { () -> TimeEntry? in
            guard let start = runningStart, let clientId = runningClientId, let projectId = runningProjectId else { return nil }
            let entry = TimeEntry(
                clientId: clientId,
                projectId: projectId,
                date: start,
                startTime: start,
                durationSeconds: elapsedDuration(at: stopDate),
                notes: notes ?? runningNotes
            )
            let isSaved = addEntry(entry)
            // The app keeps an unsaved entry in memory and retries with the next save.
            // A headless store is discarded, so there the entry would be lost.
            guard isSaved || (!isHeadless && entries.contains { $0.id == entry.id }) else { return nil }
            resetRunningTimer()
            clearPersistedRunningTimer()
            return entry
        } ?? nil
    }

    func cancelTimer() {
        _ = withCurrentTimer {
            resetRunningTimer()
            clearPersistedRunningTimer()
        }
    }

    private func persistRunningTimer() {
        defaults.set(runningClientId?.uuidString, forKey: "running.clientId")
        defaults.set(runningProjectId?.uuidString, forKey: "running.projectId")
        defaults.set(runningStart, forKey: "running.start")
        defaults.set(isPaused, forKey: "running.isPaused")
        defaults.set(runningPausedAt, forKey: "running.pausedAt")
        defaults.set(runningPausedDuration, forKey: "running.pausedDuration")
        defaults.set(runningNotes, forKey: "running.notes")
        changedWhileLocked = true
    }

    private func clearPersistedRunningTimer() {
        defaults.removeObject(forKey: "running.clientId")
        defaults.removeObject(forKey: "running.projectId")
        defaults.removeObject(forKey: "running.start")
        defaults.removeObject(forKey: "running.isPaused")
        defaults.removeObject(forKey: "running.pausedAt")
        defaults.removeObject(forKey: "running.pausedDuration")
        defaults.removeObject(forKey: "running.notes")
        changedWhileLocked = true
    }

    private func resetRunningTimer() {
        isRunning = false
        isPaused = false
        runningClientId = nil
        runningProjectId = nil
        runningStart = nil
        runningPausedAt = nil
        runningPausedDuration = 0
        runningNotes = ""
    }

    /// Matches the in-memory timer to the persisted one. Notes typed before a timer
    /// starts are not persisted, so they are left alone while nothing is running.
    private func syncRunningTimer() {
        defaults.synchronize()
        if defaults.string(forKey: "running.clientId") != nil {
            restoreRunningTimer()
        } else if isRunning {
            resetRunningTimer()
        }
    }

    private func restoreRunningTimer() {
        guard let clientIdStr = defaults.string(forKey: "running.clientId"),
              let clientId = UUID(uuidString: clientIdStr),
              let projectIdStr = defaults.string(forKey: "running.projectId"),
              let projectId = UUID(uuidString: projectIdStr),
              let start = defaults.object(forKey: "running.start") as? Date else { return }
        assign(\.isRunning, true)
        assign(\.runningClientId, clientId)
        assign(\.runningProjectId, projectId)
        assign(\.runningStart, start)
        assign(\.isPaused, defaults.bool(forKey: "running.isPaused"))
        assign(\.runningPausedAt, defaults.object(forKey: "running.pausedAt") as? Date)
        assign(\.runningPausedDuration, defaults.double(forKey: "running.pausedDuration"))
        assign(\.runningNotes, defaults.string(forKey: "running.notes") ?? "")

        if isPaused, runningPausedAt == nil {
            isPaused = false
        }
    }
}
