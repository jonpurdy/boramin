import Foundation
import Combine
import CloudKit

private enum CallbackContext {
    @TaskLocal static var active = false
}

@main struct CloudSyncSchedulingTests {
    @MainActor static func main() async throws {
        // CKSyncEngine marks its delegate callback context using task-local
        // state. Plain Task inherits that state across actor hops and sleeps.
        await CallbackContext.$active.withValue(true) {
            await Task { @MainActor in
                assert(CallbackContext.active, "Control task should inherit callback context")
            }.value
            let scheduled = ICloudSync.engineTask {
                MainActor.assertIsolated()
                assert(!CallbackContext.active, "Scheduled work must leave callback context")
                try? await Task.sleep(for: .milliseconds(1))
                let running = ICloudSync.engineTask {
                    MainActor.assertIsolated()
                    assert(!CallbackContext.active, "Engine operations must stay outside callback context")
                }
                await running.value
            }
            await scheduled.value
            let cancelled = ICloudSync.engineTask {
                do {
                    try await Task.sleep(for: .seconds(60))
                    assertionFailure("Cancelled work must not reach engine operations")
                } catch is CancellationError { }
                catch { assertionFailure("Unexpected cancellation error: \(error)") }
            }
            cancelled.cancel()
            await cancelled.value
        }
        let cached = ICloudSync.Value(id: "favorite", kind: "favorite", fields: ["server": "smb://example.invalid", "share": "Movies", "path": "Folder"], state: "active", updated: Date(), operation: "old")
        var enriched = cached.fields; enriched["connectionID"] = "saved-id"; enriched["identity"] = "existing-favorite-id"
        let snapshot = ICloudSync.Snapshot(kind: "favorite", fields: enriched)
        precondition(ICloudSync.isConnectionMetadataUpgrade(snapshot, from: cached))
        enriched["server"] = "smb://other.invalid"
        precondition(!ICloudSync.isConnectionMetadataUpgrade(.init(kind: "favorite", fields: enriched), from: cached), "Migration must not overwrite newer cloud location fields")
        precondition(!ICloudSync.isConnectionMetadataUpgrade(.init(kind: "favorite", fields: cached.fields), from: cached))
        let position = ICloudSync.Value(id: "movie", kind: "position", fields: ["seconds": "750"], state: "inProgress", updated: Date(), operation: "first")
        var advanced = position
        advanced.fields["seconds"] = "1080"
        advanced.updated.addTimeInterval(1)
        advanced.operation = "second"
        precondition(ICloudSync.mergeAction(local: position, pending: true, remote: position, acknowledging: true) == .acknowledge)
        precondition(ICloudSync.mergeAction(local: advanced, pending: true, remote: position, acknowledging: true) == .keepLocal)
        precondition(ICloudSync.mergeAction(local: position, pending: true, remote: advanced, acknowledging: false) == .apply)
        let saved = ICloudSync.Snapshot(kind: position.kind, fields: position.fields, state: position.state, updated: position.updated)
        let reset = ICloudSync.Snapshot(kind: position.kind, fields: [:], state: "reset", updated: advanced.updated)
        precondition(!ICloudSync.libraryChanged(from: ["movie": saved], to: ["movie": saved]))
        precondition(!ICloudSync.libraryChanged(from: [:], to: ["movie": reset]))
        precondition(ICloudSync.libraryChanged(from: ["movie": saved], to: ["movie": reset]))
        precondition(ICloudSync.libraryChanged(from: ["movie": saved], to: ["movie": .init(kind: advanced.kind, fields: advanced.fields, state: advanced.state, updated: advanced.updated)]))

        let suite = "BoraMin.LibraryChangeTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var notifications = 0
        let subscription = ICloudSync.localLibraryChanges(in: defaults).sink { _ in notifications += 1 }
        defer { subscription.cancel() }
        defaults.set(Data(), forKey: "cloudOutbox.v1")
        defaults.set(Date(), forKey: "cloudLastSync")
        precondition(notifications == 0)
        let history = PlaybackPositions(defaults: defaults)
        history.save(750, duration: 1800, for: "movie")
        precondition(notifications == 1)
        history.save(750, duration: 1800, for: "movie")
        precondition(notifications == 1)
        try await checkpointSyncTests()
        print("PASS: acknowledgement, stale acknowledgement and incoming change handling; browser change filtering and local edit notifications")
        print("PASS: additive connection-ID migration syncs without overwriting cloud locations")
        print("PASS: sync tasks discard delegate task-local context, retain MainActor isolation and support cancellation")
    }
    @MainActor private static func checkpointSyncTests() async throws {
        let suite = "BoraMin.CheckpointWorker." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let worker = ICloudSync.Worker(suite: suite)
        let profiles = ConnectionPreferences(defaults: defaults, service: suite)
        let history = PlaybackPositions(defaults: defaults)
        defer { defaults.removePersistentDomain(forName: suite) }

        let server = URL(string: "smb://example.invalid")!
        let file = PlaybackFile(server: server, share: "Media", path: "test.mkv", size: 10, username: "", domain: "")!
        let key = file.key
        history.remember(file)
        defaults.set([key: ["seconds": 10.0, "duration": 1800, "updated": 100]], forKey: "playbackPositions.v1")
        let sync = ICloudSync(defaults: defaults, worker: worker, connections: profiles)
        await sync.drainCaptures()
        func outbox() throws -> [String: ICloudSync.Value] {
            try JSONDecoder().decode([String: ICloudSync.Value].self, from: defaults.data(forKey: "cloudOutbox.v1")!)
        }
        let initial = try outbox()
        let original = initial.values.first { $0.kind == "position" }!
        let video = initial.values.first { $0.kind == "video" }!
        try await sync.applyRecords(initial.values.map {
            .received(.init(value: $0, systemFields: Data(), password: nil), acknowledgement: true)
        })
        var advanced = original
        advanced.updated = Date(timeIntervalSince1970: 200)
        advanced.fields["seconds"] = "20"
        advanced.operation = "another-device"

        // A checkpoint written during remote preparation must survive either ordering.
        let incoming = Task { try await sync.applyRecords([.received(.init(value: advanced, systemFields: Data(), password: nil), acknowledgement: false)]) }
        await Task.yield()
        history.save(30, duration: 1800, for: key)
        try await incoming.value
        await sync.drainCaptures()
        precondition(history.progress(for: key)?.seconds == 30)
        let edits = try outbox()
        precondition(edits.count == 1 && edits[original.id]?.fields["seconds"] == "30.0")
        precondition(edits[video.id] == nil)
        try await sync.applyRecords([.received(.init(value: original, systemFields: Data(), password: nil), acknowledgement: true)])
        precondition(history.progress(for: key)?.seconds == 30)

        history.markWatched(file)
        await sync.drainCaptures()
        let complete = try outbox()
        precondition(complete[original.id]?.state == "completed" && complete[video.id]?.state == "deleted")
        history.clear(key)
        await sync.drainCaptures()
        let cleared = try outbox()
        precondition(cleared[original.id]?.state == "reset")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateFile = directory.appendingPathComponent("state.json")
        let newest = ICloudSync.State(items: [advanced.id: .init(value: advanced)], pending: [advanced.id])
        try await worker.persist(newest, file: stateFile, includeOutbox: true, sequence: 1000)
        try await worker.persist(.init(), file: stateFile, includeOutbox: true, sequence: 999)
        let stored = try JSONDecoder().decode(ICloudSync.State.self, from: Data(contentsOf: stateFile))
        let storedOutbox = try outbox()
        precondition(stored.items[advanced.id]?.value == advanced && storedOutbox[advanced.id] == advanced)
        var older = advanced
        older.updated.addTimeInterval(-1)
        older.fields["seconds"] = "10"
        try await checkConflictRecovery(worker: worker, local: advanced, remote: older)
        let repaired = try await worker.prepareChanges([], state: newest, repair: true)
        repaired.writes.apply(to: defaults)
        precondition(history.progress(for: key)?.seconds == 20 && history.completions()[key] == nil)

        // At the cap both keys must reach the partial diff so the evicted position gets its reset.
        let capSuite = suite + ".cap"
        let capDefaults = UserDefaults(suiteName: capSuite)!
        defer { capDefaults.removePersistentDomain(forName: capSuite) }
        capDefaults.set(Dictionary(uniqueKeysWithValues: (0..<500).map {
            ("key-\($0)", ["seconds": 1.0, "duration": 20.0, "updated": Double($0 + 1)])
        }), forKey: "playbackPositions.v1")
        let capWorker = ICloudSync.Worker(suite: capSuite)
        _ = await capWorker.capture(.init(capDefaults, keys: nil), initial: true)
        var affected: Set<String> = []
        let observer = ICloudSync.localLibraryChanges(in: capDefaults).sink {
            affected.formUnion($0.userInfo?[PlaybackPositions.changedKeys] as? Set<String> ?? [])
        }
        defer { observer.cancel() }
        PlaybackPositions(defaults: capDefaults).save(2, duration: 20, for: "new")
        precondition(affected == ["key-0", "new"])
        let delta = await capWorker.plan(.init(capDefaults, keys: affected), initial: false, items: [:])
        precondition(delta.values.count == 2 && delta.values.contains { $0.fields["key"] == "key-0" && $0.state == "reset" })
        print("PASS: one-video outbox, completion/reset, eviction, overlapping checkpoint, stale acknowledgement, ordered persistence and interrupted-apply recovery")
    }

    @MainActor private static func checkConflictRecovery(
        worker: ICloudSync.Worker, local: ICloudSync.Value, remote: ICloudSync.Value
    ) async throws {
        let id = CKRecord.ID(recordName: local.id, zoneID: .init(zoneName: "ConflictTest"))
        let staleFields = Data([1])
        let serverFields = Data([2])
        let state = ICloudSync.State(items: [local.id: .init(value: local, systemFields: staleFields)], pending: [local.id])

        let missing = await worker.prepareConflictRecovery(ids: [id], results: [id: .failure(CKError(.unknownItem))])
        precondition(missing.error == nil && missing.resolvedIDs == [id] && missing.missingIDs == [id])
        let recreate = try await worker.prepareChanges(missing.changes, state: state, repair: false)
        precondition(recreate.pending == [local.id] && recreate.items[local.id]?.value == local)
        precondition(recreate.items[local.id]?.systemFields == nil)
        let fresh = try await worker.outgoing(recreate.items[local.id]!, id: id, password: nil)
        precondition(fresh.recordID == id && fresh.recordChangeTag == nil)

        // Simulate a decoded CloudKit record. Public APIs do not assign server change tags to new records.
        var found = ICloudSync.Worker.ConflictRecovery()
        found.add(id, result: .success((.init(value: remote, systemFields: serverFields, password: nil), "server-tag")))
        precondition(found.error == nil && found.resolvedIDs == [id] && found.changeTags[id] == "server-tag")
        let retry = try await worker.prepareChanges(found.changes, state: state, repair: false)
        precondition(retry.pending == [local.id] && retry.items[local.id]?.value == local)
        precondition(retry.items[local.id]?.systemFields == serverFields)

        let failed = await worker.prepareConflictRecovery(ids: [id], results: [id: .failure(CKError(.networkFailure))])
        precondition((failed.error as? CKError)?.code == .networkFailure)
        precondition(failed.resolvedIDs.isEmpty && failed.changes.isEmpty)
        let deferred = try await worker.prepareChanges(failed.changes, state: state, repair: false)
        precondition(deferred.pending == [local.id] && deferred.items[local.id]?.value == local)
        precondition(deferred.items[local.id]?.systemFields == staleFields)
        print("PASS: missing CloudKit record is recreated, fetched server fields rebase a pending edit, and failed fetch defers retry")
    }

}
