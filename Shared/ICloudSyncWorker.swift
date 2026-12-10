import CloudKit
import Foundation

extension ICloudSync {
    // UserDefaults returns immutable property lists. Freeze the inputs in one main-actor
    // turn with local writes. Dictionary traversal, decoding and hashing run on Worker.
    struct CaptureInput: @unchecked Sendable {
        let keys: Set<String>?
        let profiles: NSDictionary
        let favorites: Data?
        let bookmarks, resets, audio, subtitles, files, completions: NSDictionary

        init(_ defaults: UserDefaults, keys: Set<String>?) {
            self.keys = keys
            func dictionary(_ name: String) -> NSDictionary {
                defaults.object(forKey: name) as? NSDictionary ?? [:]
            }
            profiles = keys == nil ? dictionary("serverProfiles.v1") : [:]
            favorites = keys == nil ? defaults.data(forKey: "favoriteLocations.v1") : nil
            bookmarks = dictionary("playbackPositions.v1")
            resets = dictionary("playbackResets.v1")
            audio = dictionary("playbackAudio.v1")
            subtitles = dictionary("playbackSubtitles.v1")
            files = dictionary("playbackFiles.v1")
            completions = dictionary("playbackCompletions.v1")
        }
    }

    struct Delta {
        var updates: [String: Snapshot] = [:]
        var removals: [String: Snapshot] = [:]
        var libraryChanged = false
    }

    actor Worker {
        private var observed: [String: Snapshot] = [:]
        private let defaults: UserDefaults
        init(suite: String? = nil) { defaults = suite.flatMap(UserDefaults.init(suiteName:)) ?? .standard }

        func read(keys: Set<String>?) -> CaptureInput { CaptureInput(defaults, keys: keys) }

        func decode(_ records: [CKRecord], acknowledging: Bool) -> (changes: [RecordChange], error: Error?) {
            var changes: [RecordChange] = []
            var firstError: Error?
            for record in records {
                do {
                    if let incoming = try incoming(record) { changes.append(.received(incoming, acknowledgement: acknowledging)) }
                } catch { firstError = firstError ?? error }
            }
            return (changes, firstError)
        }

        private func incoming(_ record: CKRecord) throws -> Incoming? {
            guard record.recordType == "BoraMinUserData", let data=record.encryptedValues["payload"] as? Data else { throw SyncError(message:"An iCloud record could not be decrypted.") }
            let decoded=try JSONDecoder().decode(Value.self,from:data)
            guard decoded.id == record.recordID.recordName else { throw SyncError(message:"Invalid iCloud record identity.") }
            guard decoded.kind != "setting" else { return nil }
            guard let remote = ICloudSync.normalizedConnection(decoded) else { throw SyncError(message: "A connection’s iCloud identity could not be verified.") }
            let coder = NSKeyedArchiver(requiringSecureCoding: true)
            record.encodeSystemFields(with: coder)
            coder.finishEncoding()
            return Incoming(value: remote, systemFields: coder.encodedData, password: record.encryptedValues["password"] as? String)
        }

        func outgoing(_ item: Item, id: CKRecord.ID, password: String?) throws -> CKRecord {
            let record: CKRecord
            if let data=item.systemFields {
                let coder=try NSKeyedUnarchiver(forReadingFrom:data); coder.requiresSecureCoding=true
                guard let restored=CKRecord(coder:coder) else { throw SyncError(message:"Could not load iCloud record metadata.") }
                coder.finishDecoding(); record=restored
            } else { record=CKRecord(recordType:"BoraMinUserData",recordID:id) }
            guard let value = ICloudSync.normalizedConnection(item.value) else { throw SyncError(message: "A connection’s iCloud identity could not be verified.") }
            record.encryptedValues["payload"]=try JSONEncoder().encode(value) as NSData
            if value.kind == "server" {
                if value.state == "deleted" { record.encryptedValues["password"] = nil }
                else if let password { record.encryptedValues["password"] = password as NSString }
            }
            return record
        }

        struct ConflictRecovery {
            var changes: [RecordChange] = []
            var resolvedIDs: Set<CKRecord.ID> = []
            var missingIDs: Set<CKRecord.ID> = []
            var changeTags: [CKRecord.ID: String] = [:]
            var error: Error?

            mutating func add(_ id: CKRecord.ID, result: Result<(Incoming, String), Error>) {
                switch result {
                case .success(let (record, tag)):
                    changes.append(.received(record, acknowledgement: false))
                    changeTags[id] = tag
                    resolvedIDs.insert(id)
                case .failure(let failure) where (failure as? CKError)?.code == .unknownItem:
                    changes.append(.missingConflict(id.recordName))
                    missingIDs.insert(id)
                    resolvedIDs.insert(id)
                case .failure(let failure):
                    if error == nil { error = failure }
                }
            }
        }

        func prepareConflictRecovery(ids: [CKRecord.ID], results: [CKRecord.ID: Result<CKRecord, Error>]) -> ConflictRecovery {
            var recovery = ConflictRecovery()
            for id in ids {
                let result = Result {
                    guard let result = results[id] else { throw SyncError(message: "iCloud did not return a conflicting record.") }
                    let record = try result.get()
                    guard let tag = record.recordChangeTag else { throw SyncError(message: "An iCloud record is missing its change tag.") }
                    guard let decoded = try incoming(record) else { throw SyncError(message: "An iCloud record conflict could not be resolved.") }
                    return (decoded, tag)
                }
                recovery.add(id, result: result)
            }
            return recovery
        }

        func prepareChanges(_ changes: [RecordChange], state: State, repair: Bool) throws -> RemotePlan {
            var plan = RemotePlan(items: state.items, pending: state.pending)
            var values = repair ? state.items.values.map(\.value) : []
            for change in changes {
                switch change {
                case .received(let incoming, let acknowledgement):
                    let remote = incoming.value, key = remote.id
                    let action = ICloudSync.mergeAction(local: plan.items[key]?.value, pending: plan.pending.contains(key),
                                                        remote: remote, acknowledging: acknowledgement)
                    if action == .keepLocal { plan.items[key]?.systemFields = incoming.systemFields; continue }
                    plan.items[key] = Item(value: remote, systemFields: incoming.systemFields)
                    plan.pending.remove(key)
                    if action == .apply {
                        values.append(remote)
                        if remote.kind == "server", remote.state != "deleted", let id = remote.fields["id"], let password = incoming.password {
                            plan.passwords.append((id, password))
                        }
                    }
                case .missingConflict(let key):
                    // Preserve the pending value and recreate it at the same record ID.
                    if plan.pending.contains(key) { plan.items[key]?.systemFields = nil }
                case .deleted(let key):
                    if var item = plan.items[key] {
                        item.value.state = item.value.kind == "position" ? "reset" : "deleted"
                        if item.value.kind == "position" {
                            item.value.fields.removeValue(forKey: "audio")
                            item.value.fields.removeValue(forKey: "subtitle")
                        }
                        item.value.updated = Date()
                        item.value.operation = UUID().uuidString
                        plan.items[key] = item
                        values.append(item.value)
                    }
                    plan.pending.remove(key)
                }
            }
            var touched = Set(values.compactMap { $0.fields["key"] })
            if values.contains(where: { $0.kind == "video" || $0.kind == "position" }) {
                let previous = LocalPlayback(defaults)
                var next = previous
                for value in values where value.kind == "video" || value.kind == "position" { next.apply(value) }
                if values.contains(where: { $0.kind == "position" }) {
                    let active = next.positions.filter { PlaybackPositions.decodeProgress($0.value) != nil }
                    next.audio = next.audio.filter { active[$0.key] != nil }
                    next.subtitles = next.subtitles.filter { active[$0.key] != nil }
                }
                if previous.positions != next.positions {
                    plan.writes.positions = next.positions
                    touched.formUnion(previous.positions.keys.filter { next.positions[$0] == nil })
                }
                if previous.resets != next.resets {
                    plan.writes.resets = next.resets
                    touched.formUnion(previous.resets.keys.filter { next.resets[$0] == nil })
                }
                if previous.files != next.files {
                    plan.writes.files = next.files
                    touched.formUnion(previous.files.keys.filter { next.files[$0] == nil })
                }
                if previous.completions != next.completions { plan.writes.completions = next.completions }
                if previous.audio != next.audio { plan.writes.audio = next.audio }
                if previous.subtitles != next.subtitles { plan.writes.subtitles = next.subtitles }
            }
            if values.contains(where: { $0.kind == "favorite" }) {
                let previous = defaults.data(forKey: "favoriteLocations.v1").flatMap { try? JSONDecoder().decode([FavoriteLocation].self, from: $0) } ?? []
                var favorites = previous
                for value in values where value.kind == "favorite" {
                    let f = value.fields
                    guard let address = f["server"], let server = ConnectionPreferences.connectionURL(address),
                          let share = f["share"], let path = f["path"],
                          let favorite = FavoriteLocation(server: server, share: share, path: path, connectionID: f["connectionID"], identity: f["identity"]) else { continue }
                    favorites.removeAll { $0.id == favorite.id }
                    if value.state != "deleted" { favorites.append(favorite) }
                }
                favorites.sort(by: FavoriteLocation.alphabeticallyPrecedes)
                if favorites != previous { plan.writes.favorites = try JSONEncoder().encode(favorites) }
            }
            plan.profiles = try values.filter { $0.kind == "server" || $0.kind == "connection" }.map {
                guard let value = ICloudSync.normalizedConnection($0) else {
                    throw SyncError(message: "A connection’s iCloud identity could not be verified.")
                }
                return value
            }
            plan.reloadConnections = !plan.profiles.isEmpty || (plan.writes.changed && values.contains {
                ($0.kind == "video" || $0.kind == "favorite") && $0.state != "deleted" && $0.fields["connectionID"] == nil
            })
            if !repair, !plan.reloadConnections, plan.writes.favorites == nil { plan.playbackKeys = touched }
            return plan
        }

        func restore(owner: String) -> (state: State, file: URL?, loaded: Bool) {
            var state = State()
            var file: URL?
            var loaded = false
            if !owner.isEmpty {
                let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("BoraMinCloud/\(owner)", isDirectory: true)
                file = directory.appendingPathComponent("state.json")
                if let file, let data = try? Data(contentsOf: file),
                   let cached = try? JSONDecoder().decode(State.self, from: data) {
                    loaded = true
                    state = cached
                    let retiredSettings = state.items.compactMap { key, item in
                        item.value.kind == "setting" ? key : nil
                    }
                    for key in retiredSettings {
                        state.items.removeValue(forKey: key)
                        state.pending.remove(key)
                    }
                    for key in state.items.keys {
                        if let value = ICloudSync.normalizedConnection(state.items[key]!.value) {
                            state.items[key]?.value = value
                        }
                    }
                }
            }
            if let data = defaults.data(forKey: "cloudOutbox.v1"),
               let pending = try? JSONDecoder().decode([String: Value].self, from: data) {
                for (key, stored) in pending where stored.kind != "setting" {
                    let value = ICloudSync.normalizedConnection(stored) ?? stored
                    if let existing = state.items[key], ICloudSync.newer(existing.value, than: value) { continue }
                    state.items[key] = Item(value: value, systemFields: state.items[key]?.systemFields)
                    state.pending.insert(key)
                }
            }
            return (state, file, loaded)
        }

        private var lastOutboxWrite = 0
        private var lastFileWrite = 0
        func persist(_ state: State, file: URL?, includeOutbox: Bool, sequence: Int) throws {
            if includeOutbox && sequence > lastOutboxWrite {
                lastOutboxWrite = sequence
                let pending = state.pending.reduce(into: [String: Value]()) { $0[$1] = state.items[$1]?.value }
                let outbox = try JSONEncoder().encode(pending)
                guard outbox.count < 250_000 else {
                    throw SyncError(message: "Too many changes are waiting for iCloud. Sync now to finish saving them.")
                }
                defaults.set(outbox, forKey: "cloudOutbox.v1")
            }
            if let file, sequence > lastFileWrite {
                lastFileWrite = sequence
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? JSONEncoder().encode(state).write(to: file, options: .atomic)
            }
        }

        func plan(_ input: CaptureInput, initial: Bool, items: [String: Item]) -> (values: [Value], urgent: Bool, libraryChanged: Bool) {
            let delta = capture(input, initial: initial)
            var urgent = false
            var values: [Value] = []
            for (key, snapshot) in delta.updates {
                var metadataUpgrade = false
                if let cached = items[key]?.value {
                    if cached.kind == snapshot.kind && cached.fields == snapshot.fields && cached.state == snapshot.state,
                       snapshot.updated == nil || snapshot.updated! <= cached.updated { continue }
                    metadataUpgrade = ICloudSync.isConnectionMetadataUpgrade(snapshot, from: cached)
                    if initial && !metadataUpgrade && (snapshot.updated ?? .distantPast) <= cached.updated { continue }
                }
                let value = Value(id:key,kind:snapshot.kind,fields:snapshot.fields,state:snapshot.state,
                                  updated:metadataUpgrade ? Date() : (snapshot.updated ?? (initial ? Date(timeIntervalSince1970:0) : Date())),operation:UUID().uuidString)
                values.append(value)
                urgent = urgent || snapshot.kind != "position" || snapshot.state != "inProgress"
            }
            if !initial {
                for (key, old) in delta.removals {
                    if old.kind == "position" && old.state == "reset" { continue }
                    var fields = old.fields
                    if old.kind == "position" { fields.removeValue(forKey: "subtitle"); fields.removeValue(forKey: "audio") }
                    let value = Value(id:key,kind:old.kind,fields:fields,state:old.kind == "position" ? "reset":"deleted",updated:Date(),operation:UUID().uuidString)
                    values.append(value)
                    urgent = true
                }
            }
            return (values, urgent, delta.libraryChanged)
        }

        func capture(_ input: CaptureInput, initial: Bool) -> Delta {
            var current: [String: Snapshot] = [:]
            if input.keys == nil {
                for (key, var fields) in input.profiles as? [String: [String: String]] ?? [:] {
                    fields["id"] = key
                    let time = fields.removeValue(forKey: "updated").flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
                    current[id("server", key)] = Snapshot(kind: "server", fields: fields, updated: time)
                }
                if let data = input.favorites, let favorites = try? JSONDecoder().decode([FavoriteLocation].self, from: data) {
                    for favorite in favorites {
                        var fields = ["server": favorite.server, "share": favorite.share, "path": favorite.path]
                        fields["connectionID"] = favorite.connectionID
                        fields["identity"] = favorite.identity
                        current[id("favorite", favorite.id)] = Snapshot(kind: "favorite", fields: fields)
                    }
                }
            }
            let keys = input.keys ?? Set([input.bookmarks, input.resets, input.completions].flatMap { $0.allKeys.compactMap { $0 as? String } })
            var previous: [String: Snapshot] = [:]
            for key in keys {
                let positionID = id("position", key), videoID = id("video", key)
                if input.keys != nil {
                    previous[positionID] = observed[positionID]
                    previous[videoID] = observed[videoID]
                }
                let bookmark = input.bookmarks[key] as? [String: Double]
                let updated = bookmark?["updated"] ?? 0
                let reset = input.resets[key] as? Double
                if let bookmark, let seconds = bookmark["seconds"], let duration = bookmark["duration"],
                   bookmark["updated"] != nil, updated.isFinite, seconds.isFinite, duration.isFinite,
                   seconds > 0, seconds < duration, (reset ?? 0) < updated {
                    var fields = ["key": key, "seconds": String(seconds), "duration": String(duration)]
                    fields["audio"] = SavedTrackSelection.decode(input.audio[key] as? String)?.encoded
                    fields["subtitle"] = SavedSubtitleSelection.decode(input.subtitles[key] as? String)?.encoded
                    current[positionID] = Snapshot(kind: "position", fields: fields, state: "inProgress", updated: Date(timeIntervalSince1970: updated))
                    if let fields = input.files[key] as? [String: String], let file = PlaybackFile(fields: fields), file.key == key {
                        var video = file.fields
                        video["key"] = key
                        current[videoID] = Snapshot(kind: "video", fields: video)
                    }
                }
                if let reset, reset.isFinite, reset >= updated {
                    current[positionID] = Snapshot(kind: "position", fields: ["key": key], state: "reset", updated: Date(timeIntervalSince1970: reset))
                }
                if var fields = input.completions[key] as? [String: String],
                   let time = fields.removeValue(forKey: "completedAt").flatMap(Double.init), time.isFinite,
                   time >= (reset ?? 0), time >= updated {
                    current[positionID] = Snapshot(kind: "position", fields: fields, state: "completed", updated: Date(timeIntervalSince1970: time))
                }
            }
            if input.keys == nil { previous = observed }
            let delta = Delta(updates: initial ? current : current.filter { previous[$0.key] != $0.value },
                              removals: previous.filter { current[$0.key] == nil },
                              libraryChanged: ICloudSync.libraryChanged(from: previous, to: current))
            if input.keys == nil { observed = current }
            else {
                for key in delta.removals.keys { observed.removeValue(forKey: key) }
                observed.merge(current) { _, new in new }
            }
            return delta
        }
    }
    struct LocalPlayback: Equatable {
        var positions: [String: [String: Double]]
        var resets: [String: Double]
        var completions: [String: [String: String]]
        var files: [String: [String: String]]
        var audio, subtitles: [String: String]

        init(_ defaults: UserDefaults) {
            positions = defaults.dictionary(forKey: "playbackPositions.v1") as? [String: [String: Double]] ?? [:]
            resets = defaults.dictionary(forKey: "playbackResets.v1") as? [String: Double] ?? [:]
            completions = defaults.dictionary(forKey: "playbackCompletions.v1") as? [String: [String: String]] ?? [:]
            files = defaults.dictionary(forKey: "playbackFiles.v1") as? [String: [String: String]] ?? [:]
            audio = defaults.dictionary(forKey: "playbackAudio.v1") as? [String: String] ?? [:]
            subtitles = defaults.dictionary(forKey: "playbackSubtitles.v1") as? [String: String] ?? [:]
        }
        mutating func apply(_ value: Value) {
            let fields = value.fields
            guard let key = fields["key"] else { return }
            if value.kind == "video" {
                guard value.state != "deleted", let file = PlaybackFile(fields: fields), file.key == key,
                      files[key] != file.fields else { return }
                files[key] = file.fields
                if files.count > 501 {
                    let unused = files.keys.filter { $0 != key && PlaybackPositions.decodeProgress(positions[$0]) == nil }.sorted()
                    for victim in unused.prefix(files.count - 501) { files.removeValue(forKey: victim) }
                }
                return
            }
            let updated = value.updated.timeIntervalSince1970
            if value.state == "inProgress", let seconds = fields["seconds"].flatMap(Double.init),
               let duration = fields["duration"].flatMap(Double.init), seconds.isFinite, duration.isFinite,
               seconds > 0, seconds < duration {
                positions[key] = ["seconds": seconds, "duration": duration, "updated": updated]
                resets.removeValue(forKey: key)
            } else {
                positions.removeValue(forKey: key)
                resets[key] = updated
            }
            if positions.count > 500 {
                let newest = positions.sorted { ($0.value["updated"] ?? 0) > ($1.value["updated"] ?? 0) }
                for (victim, _) in newest.dropFirst(500) { positions.removeValue(forKey: victim) }
            }
            if resets.count > 500 {
                for (victim, _) in resets.sorted(by: { $0.value > $1.value }).dropFirst(500) { resets.removeValue(forKey: victim) }
            }
            completions[key] = PlaybackPositions.completionFields(value.state == "completed" ? fields : nil, for: key, updated: updated)
            audio[key] = value.state == "inProgress" ? SavedTrackSelection.decode(fields["audio"])?.encoded : nil
            subtitles[key] = value.state == "inProgress" ? SavedSubtitleSelection.decode(fields["subtitle"])?.encoded : nil
        }
    }

    struct PreferenceWrites {
        var positions: [String: [String: Double]]?
        var resets: [String: Double]?
        var completions, files: [String: [String: String]]?
        var audio, subtitles: [String: String]?
        var favorites: Data?
        func apply(to defaults: UserDefaults) {
            if let positions { defaults.set(positions, forKey: "playbackPositions.v1") }
            if let resets { defaults.set(resets, forKey: "playbackResets.v1") }
            if let completions { defaults.set(completions, forKey: "playbackCompletions.v1") }
            if let files { defaults.set(files, forKey: "playbackFiles.v1") }
            if let audio { defaults.set(audio, forKey: "playbackAudio.v1") }
            if let subtitles { defaults.set(subtitles, forKey: "playbackSubtitles.v1") }
            if let favorites { defaults.set(favorites, forKey: "favoriteLocations.v1") }
        }
        var changed: Bool {
            positions != nil || resets != nil || completions != nil || files != nil || audio != nil || subtitles != nil || favorites != nil
        }
    }

    struct RemotePlan {
        var items: [String: Item]
        var pending: Set<String>
        var profiles: [Value] = []
        var passwords: [(String, String)] = []
        var writes = PreferenceWrites()
        var playbackKeys: Set<String>?
        var reloadConnections = false
    }
}
