import OSLog
import Foundation
import CloudKit
import CryptoKit
import Combine

private let cloudLog = Logger(subsystem: BoraMinIdentity.bundleIdentifier, category: "iCloud")

/// Log error types and counts without printing record IDs, payloads, or error descriptions.
private func cloudErrorCodes(_ errors: [Error]) -> String {
    let counts = Dictionary(grouping: errors) { error in
        let error = error as NSError
        return "\(error.domain):\(error.code)"
    }.mapValues(\.count)
    return counts.keys.sorted().map { "\($0) ×\(counts[$0, default: 0])" }.joined(separator: ", ")
}

/// Shared by the tvOS, iOS and macOS apps. Passwords never enter this store.
@MainActor final class ICloudSync: ObservableObject, CKSyncEngineDelegate {
    static let shared = ICloudSync()
    static let dataChanged = Notification.Name("BoraMinCloudDataChanged")
    static func localLibraryChanges(in defaults: UserDefaults) -> AnyPublisher<Notification, Never> {
        Publishers.MergeMany([PlaybackPositions.didChange, Favorites.didChange, ConnectionPreferences.didChange].map {
            NotificationCenter.default.publisher(for: $0, object: defaults)
        }).eraseToAnyPublisher()
    }
    static let browserChanges = localLibraryChanges(in: .standard)
        .merge(with: NotificationCenter.default.publisher(for: dataChanged))
        .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
        .eraseToAnyPublisher()

    struct Value: Codable, Equatable {
        var id: String
        var kind: String
        var fields: [String: String]
        var state: String
        var updated: Date
        var operation: String
    }
    struct Item: Codable { var value: Value; var systemFields: Data? }
    struct State: Codable {
        var items: [String: Item] = [:]
        var pending: Set<String> = []
        var engine: CKSyncEngine.State.Serialization?
    }
    struct Snapshot: Equatable {
        var kind: String
        var fields: [String: String]
        var state = "active"
        var updated: Date?
    }
    struct SyncError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
    @Published private(set) var enabled: Bool
    @Published private(set) var status = "Not synced yet"
    @Published private(set) var syncing = false
    @Published private(set) var pendingCount = 0
    @Published private(set) var lastSync: Date?
    var statusAndLastSync: String {
        let message = status == "Up to date" ? "Up to date." : status
        guard let lastSync else { return message }
        return "\(message) Last synced \(lastSync.formatted(date: .abbreviated, time: .shortened))"
    }
    private let defaults: UserDefaults
    private let connections: ConnectionPreferences
    private lazy var container = BoraMinIdentity.cloudKitContainer.map { CKContainer(identifier: $0) } ?? CKContainer.default()
    private static let userDataZone = CKRecordZone.ID(zoneName: "BoraMinUserData-v1")
    private let zone: CKRecordZone.ID
    #if BORAMIN_CLOUD_PROBE
    private(set) var missingRecordRecoveries = 0

    func sendStaleChangesForProbe() async {
        precondition(zone != Self.userDataZone && running == nil)
        await Self.engineTask { [self] in await runSync(fetchFirst: false) }.value
    }
    #endif
    private var engine: CKSyncEngine?
    private var state = State()
    private let worker: Worker
    private var captureTask: Task<Void, Never>?
    private var captureSequence = 0
    private var writeSequence = 0
    private var localEditRevision = 0
    private var playbackKeys: Set<String> = []
    private var fullCaptureNeeded = false
    private var repairNeeded = false
    private var observer: AnyCancellable?
    private var playbackObserver: NSObjectProtocol?
    private var file: URL?
    private var scheduled: Task<Void, Never>?
    private var scheduledDeadline: ContinuousClock.Instant?
    private var running: Task<Void, Never>?
    private var applying = false
    private var localCaptureNeeded = false
    private var started = false
    private var accountBlocked = false
    private var lastFailure: Error?
    private var unresolvedConflicts: Set<CKRecord.ID> = []
    private var conflictChangeTags: [CKRecord.ID: String] = [:]
    private var storeFailure: Error?
    private var accountID = ""

    init(defaults: UserDefaults = .standard, worker: Worker = Worker(), connections: ConnectionPreferences? = nil,
         zone: CKRecordZone.ID? = nil) {
        self.zone = zone ?? Self.userDataZone
        self.defaults = defaults
        self.worker = worker
        self.connections = connections ?? .shared
        enabled = defaults.object(forKey: "syncViaICloud") as? Bool ?? true
        lastSync = defaults.object(forKey: "cloudLastSync") as? Date
        accountID = defaults.string(forKey: "cloudOwner.v1") ?? ""
        queueRestore(owner: accountID)
        self.connections.reload()
        capture(initial: true)
        // Keep every changed key when a burst of library writes is coalesced.
        observer = Self.localLibraryChanges(in: defaults)
            .filter { [weak self] _ in self?.applying == false }
            .handleEvents(receiveOutput: { [weak self] change in
                guard let self else { return }
                self.localEditRevision += 1
                self.localCaptureNeeded = true
                if let keys = change.userInfo?[PlaybackPositions.changedKeys] as? Set<String> {
                    self.playbackKeys.formUnion(keys)
                } else {
                    self.fullCaptureNeeded = true
                }
            })
            .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                _ = Self.engineTask { [weak self] in self?.captureLocalEditsIfNeeded() }
            }
        playbackObserver=NotificationCenter.default.addObserver(forName:Notification.Name("BoraMinPlaybackSync"),object:nil,queue:.main) { [weak self] _ in
            Task { @MainActor in self?.captureLocalEditsIfNeeded(); self?.schedule(delay:0,urgent:true) }
        }
        if !enabled { status = "Off — saved on this device" }
    }
    nonisolated private static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    nonisolated static func id(_ kind: String, _ key: String) -> String { Self.hash(kind + ":" + key) }
    private func recordID(_ key: String) -> CKRecord.ID { CKRecord.ID(recordName: key, zoneID: zone) }
    private func queueRestore(owner: String) {
        queueCaptureWork { await self.restoreCache(owner: owner) }
    }
    private func restoreCache(owner: String) async {
        let restored = await worker.restore(owner: zone == Self.userDataZone ? owner : "")
        guard !accountBlocked else { return }
        file = restored.file
        // First account discovery can overlap an offline edit. Retain its pending
        // operation and the server change tag loaded from the account cache.
        var restoredState = restored.state
        for key in state.pending {
            guard var item = state.items[key] else { continue }
            if let cached = restoredState.items[key] {
                if Self.newer(cached.value, than: item.value) { continue }
                item.systemFields = cached.systemFields
            }
            restoredState.items[key] = item
            restoredState.pending.insert(key)
        }
        localEditRevision += 1
        state = restoredState
        repairNeeded = restored.loaded || !state.pending.isEmpty
    }
    private func persist(includeOutbox: Bool = true) async throws {
        let count = state.pending.count
        if pendingCount != count { pendingCount = count }
        writeSequence += 1
        try await worker.persist(state, file: file, includeOutbox: includeOutbox, sequence: writeSequence)
    }

    static func serverURL(_ address: String) -> URL? { ConnectionPreferences.connectionURL(address) }
    /// A payload may contain an ID copied from another profile during legacy migration.
    /// Trust it only when it owns this immutable record; otherwise recover the legacy ID.
    nonisolated static func normalizedConnection(_ value: Value) -> Value? {
        guard value.kind == "server" else { return value }
        guard let address = value.fields["server"], let server = ConnectionPreferences.connectionURL(address) else { return nil }
        let legacy = ConnectionPreferences.profileID(server: server,
            username: value.fields["username"] ?? "", domain: value.fields["domain"] ?? "")
        let candidates = [value.fields["id"], legacy].compactMap { $0 }.filter { !$0.isEmpty }
        guard let profileID = candidates.first(where: { hash("server:" + $0) == value.id }) else { return nil }
        var result = value
        result.fields["id"] = profileID
        return result
    }

    nonisolated static func newer(_ left: Value, than right: Value) -> Bool {
        left.updated == right.updated ? left.operation > right.operation : left.updated > right.updated
    }
    nonisolated static func isConnectionMetadataUpgrade(_ snapshot: Snapshot, from cached: Value) -> Bool {
        guard ["server", "favorite", "video"].contains(cached.kind), snapshot.kind == cached.kind,
              snapshot.state == cached.state,
              cached.fields.allSatisfy({ snapshot.fields[$0.key] == $0.value }) else { return false }
        let added = Set(snapshot.fields.keys).subtracting(cached.fields.keys)
        return !added.isEmpty && added.isSubset(of: ["id", "connectionID", "identity", "type"])
    }
    private func captureLocalEditsIfNeeded() {
        guard localCaptureNeeded else { return }
        capture(keys: fullCaptureNeeded ? nil : playbackKeys)
    }

    private func capture(initial: Bool = false, keys: Set<String>? = nil, notify: Bool = false) {
        guard !accountBlocked else { return }
        localCaptureNeeded = false
        fullCaptureNeeded = false
        playbackKeys.removeAll()
        // Freeze recovery baselines before later user edits. Ordinary checkpoints
        // read their preferences on the worker and retry an overlapping local write.
        let baseline = initial ? CaptureInput(defaults, keys: keys) : nil
        queueCaptureWork { [self] in
            let input: CaptureInput
            if let baseline { input = baseline }
            else {
                var revision: Int
                var read: CaptureInput
                repeat {
                    revision = localEditRevision
                    read = await worker.read(keys: keys)
                } while revision != localEditRevision
                input = read
            }
            let plan = await worker.plan(input, initial: initial, items: state.items)
            if !accountBlocked {
                await commit(plan.values, urgent: plan.urgent)
                if notify && plan.libraryChanged { NotificationCenter.default.post(name: Self.dataChanged, object: nil) }
            }
        }
    }

    private func queueCaptureWork(_ work: @escaping @MainActor () async -> Void) {
        let previous = captureTask
        captureSequence += 1
        let sequence = captureSequence
        captureTask = Task {
            await previous?.value
            await work()
            if sequence == captureSequence { captureTask = nil }
        }
    }

    private func commit(_ changes: [Value], urgent: Bool) async {
        if !changes.isEmpty { localEditRevision += 1 }
        for value in changes {
            state.items[value.id] = Item(value: value, systemFields: state.items[value.id]?.systemFields)
            state.pending.insert(value.id)
        }
        if !changes.isEmpty {
            do { try await persist(); storeFailure=nil }
            catch { storeFailure=error; status=error.localizedDescription }
            if started && enabled && running == nil { schedule(delay: urgent ? 1 : 45, urgent: urgent) }
        }
    }
    func setEnabled(_ value: Bool) {
        enabled=value; defaults.set(value,forKey:"syncViaICloud")
        if value { schedule(delay:0,urgent:true) }
        else {
            scheduled?.cancel(); scheduled=nil
            status="Off — saved on this device"
            _ = Self.engineTask { [weak self] in await self?.engine?.cancelOperations() }
        }
    }
    func activate() {
        started=true
        if enabled { schedule(delay:0,urgent:true) }
    }
    func schedule(delay: Double = 1, urgent: Bool = false) {
        guard enabled, !accountBlocked, zone == Self.userDataZone else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(delay))
        if scheduled != nil, !urgent || (scheduledDeadline.map { $0 <= deadline } ?? false) { return }
        scheduledDeadline = deadline
        scheduled?.cancel()
        scheduled=Self.engineTask { [weak self] in
            do { try await Task.sleep(for:.seconds(delay)) } catch { return }
            guard let self else { return }
            self.scheduled=nil
            await self.synchronize()
        }
    }
    func synchronize() async {
        guard enabled, !accountBlocked else { return }
        if let running { await running.value; return }
        let task=Self.engineTask { await self.runSync() }
        running=task
        await task.value
        running=nil
    }
    // Tasks created while handling a CKSyncEngine event otherwise inherit its
    // task-local delegate context, even after a sleep or a MainActor hop. Apple
    // rejects fetch/send/cancel calls from that context. Start an independent
    // task while keeping all access to our mutable sync state on MainActor.
    nonisolated static func engineTask(_ operation: @escaping @MainActor @Sendable () async -> Void) -> Task<Void, Never> {
        Task.detached { @MainActor in await operation() }
    }
    private func prepare() async throws {
        guard engine == nil else { return }
        let status=try await container.accountStatus()
        guard status == .available else { throw SyncError(message:"Sign in to iCloud to sync. Your data stays saved on this device.") }
        let user=try await container.userRecordID()
        let owner=Self.hash(user.recordName)
        if let previous=defaults.string(forKey:"cloudOwner.v1"), previous != owner {
            accountBlocked=true
            throw SyncError(message:"The iCloud account changed. Sync is paused to keep the accounts separate.")
        }
        if accountID.isEmpty {
            accountID=owner; defaults.set(owner,forKey:"cloudOwner.v1")
            queueRestore(owner: owner)
            await drainCaptures()
        }
        _ = try await container.privateCloudDatabase.save(CKRecordZone(zoneID:zone))
        var config=CKSyncEngine.Configuration(database:container.privateCloudDatabase,stateSerialization:state.engine,delegate:self)
        config.automaticallySync=false
        let syncEngine = CKSyncEngine(config)
        // A previous app version may have serialized pending saves for these local preferences.
        syncEngine.state.remove(pendingRecordZoneChanges: ["displayAllFiles", "showDebugInfo"].map {
            .saveRecord(recordID(Self.id("setting", $0)))
        })
        engine = syncEngine
    }
    private func runSync(fetchFirst: Bool = true) async {
        syncing=true
        defer { syncing=false }
        do {
            await drainCaptures()
            status="Syncing…"
            try await prepare()
            guard let engine, enabled, !accountBlocked else { return }
            lastFailure=nil
            if fetchFirst {
                let scope: CKSyncEngine.FetchChangesOptions.Scope = zone == Self.userDataZone ? .all : .zoneIDs([zone])
                try await engine.fetchChanges(.init(scope: scope))
            }
            guard enabled, !accountBlocked else { return }
            // Cached values also repair local preferences after an interrupted apply.
            if repairNeeded {
                try await applyRecords([], repair: true)
                repairNeeded = false
            }
            try await fetchUnresolvedConflicts()
            await drainCaptures()
            enqueue(engine)
            for _ in 0..<4 {
                guard enabled, !accountBlocked else { return }
                do {
                    let scope: CKSyncEngine.SendChangesOptions.Scope = zone == Self.userDataZone ? .all : .zoneIDs([zone])
                    try await engine.sendChanges(.init(scope: scope))
                } catch let error as CKError where error.code == .partialFailure {
                    if let lastFailure { throw lastFailure }
                    guard let failures = error.partialErrorsByItemID, !failures.isEmpty,
                          failures.values.allSatisfy({
                              let code = ($0 as? CKError)?.code
                              return code == .serverRecordChanged || code == .unknownItem
                          }) else { throw error }
                }
                if let lastFailure { throw lastFailure }
                try await fetchUnresolvedConflicts()
                await drainCaptures()
                if state.pending.isEmpty { break }
                enqueue(engine)
            }
            guard enabled, !accountBlocked else { return }
            guard state.pending.isEmpty else { throw SyncError(message:"Changes are queued for the next sync.") }
            try await persist()
            await drainCaptures()
            guard enabled, !accountBlocked else { return }
            if !state.pending.isEmpty {
                schedule(delay: 1, urgent: true)
                return
            }
            lastSync=Date(); defaults.set(lastSync,forKey:"cloudLastSync")
            status="Up to date"
            cloudLog.notice("BORAMIN_ICLOUD synced records=\(self.state.items.count) pending=\(self.pendingCount)")
        } catch {
            lastFailure=error
            if enabled { status=error.localizedDescription }
            let details = cloudErrorCodes([error])
            cloudLog.error("BORAMIN_ICLOUD sync deferred errors=\(details, privacy: .public)")
            if let partialErrors = (error as? CKError)?.partialErrorsByItemID, !partialErrors.isEmpty {
                let codes = cloudErrorCodes(Array(partialErrors.values))
                cloudLog.error("BORAMIN_ICLOUD partial failure errors=\(codes, privacy: .public)")
            }
            if enabled && !accountBlocked { schedule(delay:60) }
        }
    }
    private func fetchUnresolvedConflicts() async throws {
        unresolvedConflicts = unresolvedConflicts.filter { state.pending.contains($0.recordName) }
        guard enabled, !accountBlocked, !unresolvedConflicts.isEmpty else { return }
        let ids = Array(unresolvedConflicts)
        let results = try await container.privateCloudDatabase.records(for: ids)
        guard enabled, !accountBlocked else { return }
        let recovery = await worker.prepareConflictRecovery(ids: ids, results: results)
        try await applyRecords(recovery.changes)
        try await persist()
        #if BORAMIN_CLOUD_PROBE
        missingRecordRecoveries += recovery.missingIDs.filter { state.pending.contains($0.recordName) }.count
        #endif
        unresolvedConflicts.subtract(recovery.resolvedIDs)
        for (id, tag) in recovery.changeTags { conflictChangeTags[id] = tag }
        conflictChangeTags = conflictChangeTags.filter { state.pending.contains($0.key.recordName) && !recovery.missingIDs.contains($0.key) }
        if let error = recovery.error { throw error }
        guard unresolvedConflicts.isEmpty else { throw SyncError(message: "An iCloud record conflict could not be resolved.") }
    }
    private func enqueue(_ engine: CKSyncEngine) {
        engine.state.add(pendingRecordZoneChanges:state.pending.map { .saveRecord(recordID($0)) })
    }
    struct Incoming {
        let value: Value
        let systemFields: Data
        let password: String?
    }

    private func outgoing(_ key: String) async throws -> CKRecord? {
        guard let item = state.items[key] else { return nil }
        let password = item.value.kind == "server" && item.value.state != "deleted"
            ? connections.password(connectionID: item.value.fields["id"]) : nil
        let record = try await worker.outgoing(item, id: recordID(key), password: password)
        if let serverTag = conflictChangeTags[record.recordID] {
            cloudLog.error("BORAMIN_ICLOUD conflict retry tagged=\(record.recordChangeTag != nil) matchesServerTag=\(record.recordChangeTag == serverTag)")
        }
        return record
    }
    enum MergeAction { case keepLocal, acknowledge, apply }
    nonisolated static func mergeAction(local: Value?, pending: Bool, remote: Value, acknowledging: Bool) -> MergeAction {
        if let local, pending, newer(local, than: remote) { return .keepLocal }
        if acknowledging, local == remote { return .acknowledge }
        return .apply
    }

    nonisolated static func libraryChanged(from before: [String: Snapshot], to after: [String: Snapshot]) -> Bool {
        // A reset without a visible position is bookkeeping. A reset that replaces
        // an in-progress or completed position removes a row or its watched badge.
        for (key, value) in before where value.state != "reset" && after[key] != value { return true }
        return after.contains { key, value in value.state != "reset" && before[key] != value }
    }

    enum RecordChange {
        case received(Incoming, acknowledgement: Bool)
        case deleted(String)
        case missingConflict(String)
    }

    func drainCaptures() async {
        captureLocalEditsIfNeeded()
        while let task = captureTask {
            await task.value
            captureLocalEditsIfNeeded()
        }
    }

    // Prepare against a consistent revision, then commit without an actor hop.
    // A local checkpoint or another accepted batch invalidates the entire plan.
    func applyRecords(_ changes: [RecordChange], repair: Bool = false) async throws {
        while enabled && !accountBlocked {
            captureLocalEditsIfNeeded()
            if let task = captureTask { await task.value; continue }
            let revision = localEditRevision
            let plan = try await worker.prepareChanges(changes, state: state, repair: repair)
            guard enabled && !accountBlocked else { return }
            guard revision == localEditRevision, captureTask == nil, !localCaptureNeeded else { continue }
            applying = true
            defer { applying = false }
            var credentialsChanged = false
            for (id, password) in plan.passwords where connections.password(connectionID: id) != password {
                try connections.storePassword(connectionID: id, password: password)
                credentialsChanged = true
            }
            state.items = plan.items
            state.pending = plan.pending
            localEditRevision += 1
            plan.writes.apply(to: defaults)
            for profile in plan.profiles { applyConnection(profile) }
            if plan.writes.changed || !plan.profiles.isEmpty {
                if plan.reloadConnections { connections.reload() }
                capture(initial: true, keys: plan.playbackKeys, notify: !credentialsChanged)
            }
            if credentialsChanged { NotificationCenter.default.post(name: Self.dataChanged, object: nil) }
            return
        }
    }

    private func applyConnection(_ value: Value) {
        let f = value.fields
        switch value.kind {
        case "server":
            guard let key = f["id"] else { return }
            connections.applySyncedProfile(id: key, fields: f,
                updated: value.updated.timeIntervalSince1970, deleted: value.state == "deleted")
        case "connection":
            // Retain old selected-server records only as migration input. Never switch another device's browser.
            guard value.state != "deleted", let address = f["server"], let server = Self.serverURL(address) else { return }
            // Modern profiles (including deletion tombstones) supersede this legacy
            // record. Otherwise deleting the last connection could recreate it on sync.
            guard !state.items.values.contains(where: { $0.value.kind == "server" }) else { return }
            let key = ConnectionPreferences.profileID(server: server, username: f["username"] ?? "", domain: f["domain"] ?? "")
            var profiles = defaults.dictionary(forKey: "serverProfiles.v1") as? [String: [String: String]] ?? [:]
            if profiles.isEmpty {
                var fields = f; fields["id"] = key; fields["updated"] = String(value.updated.timeIntervalSince1970)
                profiles[key] = fields; defaults.set(profiles, forKey: "serverProfiles.v1")
            }
        default: break
        }
    }
    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard enabled, !accountBlocked else { return }
        do {
            switch event {
            case .stateUpdate(let event):
                state.engine = event.stateSerialization
                try await persist(includeOutbox: false)
            case .accountChange(let event):
                switch event.changeType {
                case .signIn(let user):
                    if Self.hash(user.recordName) != accountID { accountBlocked=true }
                case .signOut, .switchAccounts: accountBlocked=true
                @unknown default: accountBlocked=true
                }
                if accountBlocked { status="The iCloud account changed. Sync is paused to keep the accounts separate."; return }
            case .fetchedRecordZoneChanges(let event):
                guard !event.modifications.isEmpty || !event.deletions.isEmpty else { return }
                let incoming = await worker.decode(event.modifications.map(\.record), acknowledging: false)
                var changes = incoming.changes
                changes += event.deletions.map { .deleted($0.recordID.recordName) }
                try await applyRecords(changes)
                try await persist()
                if let error = incoming.error { throw error }
            case .sentRecordZoneChanges(let event):
                guard !event.savedRecords.isEmpty || !event.failedRecordSaves.isEmpty else { return }
                let conflictFailures = event.failedRecordSaves.filter { $0.error.code == .serverRecordChanged }
                let serverRecords = conflictFailures.compactMap { failure -> CKRecord? in
                    guard let record = failure.error.serverRecord, record.recordID == failure.record.recordID,
                          record.recordChangeTag != nil else { return nil }
                    return record
                }
                unresolvedConflicts.formUnion(conflictFailures.map { $0.record.recordID })
                let saved = await worker.decode(event.savedRecords, acknowledging: true)
                let conflicts = await worker.decode(serverRecords, acknowledging: false)
                if !event.failedRecordSaves.isEmpty {
                    let codes = cloudErrorCodes(event.failedRecordSaves.map(\.error))
                    cloudLog.error("BORAMIN_ICLOUD record save errors=\(codes, privacy: .public) conflicts=\(conflictFailures.count) serverRecords=\(serverRecords.count) decoded=\(conflicts.changes.count)")
                }
                for record in event.savedRecords { conflictChangeTags.removeValue(forKey: record.recordID) }
                for record in serverRecords { conflictChangeTags[record.recordID] = record.recordChangeTag }
                try await applyRecords(saved.changes + conflicts.changes)
                conflictChangeTags = conflictChangeTags.filter { state.pending.contains($0.key.recordName) }
                for case .received(let incoming, _) in conflicts.changes {
                    unresolvedConflicts.remove(recordID(incoming.value.id))
                }
                for failure in event.failedRecordSaves {
                    if failure.error.code == .serverRecordChanged { continue }
                    if failure.error.code == .unknownItem, failure.record.recordChangeTag != nil {
                        unresolvedConflicts.insert(failure.record.recordID)
                        continue
                    }
                    if failure.error.code == .zoneNotFound { syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zone))]) }
                    else { lastFailure = failure.error }
                }
                try await persist()
                if let error = saved.error { throw error }
            case .sentDatabaseChanges(let event):
                if let failure = event.failedZoneSaves.first {
                    let codes = cloudErrorCodes(event.failedZoneSaves.map(\.error))
                    cloudLog.error("BORAMIN_ICLOUD zone save errors=\(codes, privacy: .public)")
                    lastFailure = failure.error
                }
            default: break
            }
        } catch { lastFailure=error; repairNeeded=true }
    }
    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard enabled, !accountBlocked else { return nil }
        let changes=syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges:changes) { [weak self] recordID in
            guard let self else { return nil }
            do { return try await self.outgoing(recordID.recordName) }
            catch { await self.recordFailure(error); return nil }
        }
    }
    private func recordFailure(_ error: Error) { lastFailure=error }

    /// Device regression hook; never invoked by ordinary launches.
    func runPreferenceCheckIfRequested() async {
        let args=CommandLine.arguments
        guard let index=args.firstIndex(of:"--icloud-preference-check"),args.count>index+1 else { return }
        switch args[index+1] {
        case "disable-and-toggle":
            setEnabled(false)
            defaults.set(!defaults.bool(forKey:"displayAllFiles"),forKey:"displayAllFiles")
            capture()
        case "enable": setEnabled(true); await synchronize()
        case "toggle":
            defaults.set(!defaults.bool(forKey:"displayAllFiles"),forKey:"displayAllFiles")
            capture(); await synchronize()
        default: return
        }
        await drainCaptures()
        print("BORAMIN_ICLOUD_PREFERENCE_CHECK action=\(args[index+1]) enabled=\(enabled) pending=\(pendingCount)")
    }

    /// No readable paths or secret values in diagnostic summaries.
    func diagnosticSummary() -> [String: Any] {
        let active=state.items.values.map(\.value).filter { $0.state != "deleted" }
        let encoder=JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let data=(try? encoder.encode(active.sorted { $0.id < $1.id })) ?? Data()
        return ["records":active.count,"pending":pendingCount,"status":status,
                "digest":SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined(),
                "servers":active.filter { $0.kind == "server" }.count,
                "credentials":active.filter { value in
                    value.kind == "server" && connections.password(connectionID: value.fields["id"]) != nil
                }.count,
                "favorites":active.filter { $0.kind == "favorite" }.count,
                "positions":active.filter { $0.kind == "position" && $0.state == "inProgress" }.count]
    }
}
