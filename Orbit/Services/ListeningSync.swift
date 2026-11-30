import CloudKit
import CryptoKit
import Foundation
import Observation
import OSLog
import SwiftData

/// The local SwiftData library stays authoritative for UI and offline playback.
@MainActor
@Observable
final class ListeningSync {
    static let shared = ListeningSync()
    static let enabledKey = "listeningSyncEnabled"

    private typealias Revision = ListeningSyncRevision
    private typealias Change = ListeningSyncRevision.Change

    private struct Journal: Codable {
        var account: String?
        var seeded = false
        var pending: [String: Revision] = [:]
        // Saved so a relaunch only fetches changes, not every record (built for thousands).
        var token: Data?
        var cache: [String: CachedRecord]?
        var applied: [String: String]?
        var subscribed: Bool?
    }

    /// A synced record's latest revision plus its CloudKit system fields (record ID, change tag),
    /// enough to update it later without fetching it again.
    private struct CachedRecord: Codable {
        var revision: Revision
        var systemFields: Data
    }

    private struct RemoteEntry {
        var revision: Revision
        var record: CKRecord
        var systemFields: Data
    }

    private enum SyncOutcome {
        case synced
        case stopped
        case retry(after: TimeInterval)
    }

    enum Status: Equatable {
        case idle, syncing, synced, unavailable, differentAccount, retrying
    }

    private(set) var status = Status.idle
    /// Why the last sync failed, shown under the status in Settings so problems can be diagnosed.
    private(set) var lastError: String?
    private let log = Logger(subsystem: "com.warhound.orbit", category: "ListeningSync")
    @ObservationIgnored private var journal: Journal?
    @ObservationIgnored private var scheduled: Task<Void, Never>?
    @ObservationIgnored private var scheduledAt: Date?
    @ObservationIgnored private var activeSync: Task<TimeInterval?, Never>?
    @ObservationIgnored private var isSyncing = false
    @ObservationIgnored private var needsSyncAgain = false
    @ObservationIgnored private var retryCount = 0
    @ObservationIgnored private var differentAccount = false
    @ObservationIgnored private var token: CKServerChangeToken?
    @ObservationIgnored private var zoneReady = false
    @ObservationIgnored private var remote: [String: RemoteEntry] = [:]
    @ObservationIgnored private var applied: [String: String] = [:]
    @ObservationIgnored private var stateDirty = false
    @ObservationIgnored private var feedRetryAfter: [URL: Date] = [:]
    @ObservationIgnored private var restored = false
    private let subscriptionID = "orbit-listening-changes"
    private let zoneID = CKRecordZone.ID(zoneName: "OrbitListening", ownerName: CKCurrentUserDefaultName)
    private let recordType = "ListeningState"
    private let payload = "encryptedPayload"

    private var enabled: Bool {
        !DemoData.isActive && UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    private var journalURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent("OrbitListeningSync.json")
    }

    func recordSubscription(_ podcast: Podcast) {
        record([.subscription(feed: podcast.feedURL, followed: podcast.isSubscribed)])
    }

    func recordPlayback(_ episodes: [Episode]) {
        record(episodes.map { .playback(key: $0.key, position: $0.playbackPosition, played: $0.isPlayed) })
    }

    func recordPlaylist(_ playlist: SmartPlaylist?, id: UUID) {
        record([.playlist(id: id, value: playlist)])
    }

    private func record(_ changes: [Change]) {
        guard !DemoData.isActive, !differentAccount, !changes.isEmpty else { return }
        do {
            var journal = try loadJournal()
            guard enabled || journal.account != nil else { return }
            let now = Date.now
            for change in changes {
                journal.pending[change.key] = Revision(id: UUID().uuidString, date: now, change: change)
            }
            try save(journal)
            schedule()
        } catch {
            status = .retrying
        }
    }

    func schedule(delay: TimeInterval = 3) {
        guard enabled else { return }
        if isSyncing {
            needsSyncAgain = true
            return
        }
        let wait = max(0, delay)
        let fireAt = Date.now.addingTimeInterval(wait)
        if scheduled != nil, let scheduledAt, scheduledAt <= fireAt { return }
        scheduled?.cancel()
        scheduledAt = fireAt
        scheduled = Task {
            if wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
            }
            guard !Task.isCancelled else { return }
            scheduled = nil
            scheduledAt = nil
            await sync()
        }
    }

    func sync() async {
        guard enabled, AppEnvironment.container?.mainContext != nil,
              let bundleID = Bundle.main.bundleIdentifier else { return }
        if let activeSync {
            needsSyncAgain = true
            _ = await activeSync.value
            return
        }
        scheduled?.cancel()
        scheduled = nil
        scheduledAt = nil
        isSyncing = true

        let task = Task<TimeInterval?, Never> { @MainActor in
            guard let context = AppEnvironment.container?.mainContext else { return nil }
            var retryAfter: TimeInterval?
            repeat {
                needsSyncAgain = false
                switch await syncOnce(context: context, bundleID: bundleID) {
                case .synced:
                    retryCount = 0
                    retryAfter = nil
                case .stopped:
                    retryCount = 0
                    needsSyncAgain = false
                    retryAfter = nil
                case .retry(let delay):
                    needsSyncAgain = false
                    retryAfter = delay
                }
            } while needsSyncAgain && enabled
            return retryAfter
        }
        activeSync = task
        let retryAfter = await task.value
        activeSync = nil
        isSyncing = false

        if let retryAfter, enabled {
            schedule(delay: retryAfter)
        }
    }

    private func syncOnce(context: ModelContext, bundleID: String) async -> SyncOutcome {
        status = .syncing
        let cloud = CKContainer(identifier: "iCloud." + bundleID)
        do {
            guard try await cloud.accountStatus() == .available else {
                status = .unavailable
                return .stopped
            }
            let account = try await cloud.userRecordID().recordName
            guard enabled else { return .stopped }
            var journal = try loadJournal()
            differentAccount = journal.account != nil && journal.account != account
            guard !differentAccount else {
                status = .differentAccount
                return .stopped
            }
            if journal.account == nil {
                journal.account = account
                try save(journal)
            }
            restoreState(from: journal)

            let database = cloud.privateCloudDatabase
            if !zoneReady {
                do {
                    _ = try await database.recordZone(for: zoneID)
                } catch let error as CKError where [.zoneNotFound, .unknownItem].contains(error.code) {
                    _ = try await database.save(CKRecordZone(zoneID: zoneID))
                }
                zoneReady = true
            }
            try await subscribeIfNeeded(database)
            try await pull(from: database)
            guard enabled else { return .stopped }
            try seedIfNeeded(context)
            try await applyRemote(in: context)
            guard enabled else { return .stopped }
            try await push(to: database)
            try persistState()
            status = .synced
            lastError = nil
            return .synced
        } catch let error as CKError where [.zoneNotFound, .changeTokenExpired].contains(error.code) {
            zoneReady = false
            token = nil
            remote.removeAll()
            applied.removeAll()
            stateDirty = true
            try? persistState()
            record(error)
            status = .retrying
            retryCount += 1
            return .retry(after: retryCount == 1 ? 0 : backoffDelay(for: error))
        } catch {
            record(error)
            status = .retrying
            retryCount += 1
            return .retry(after: backoffDelay(for: error))
        }
    }

    private func record(_ error: Error) {
        var text = error.localizedDescription
        if let ck = error as? CKError {
            text = "CKError \(ck.code.rawValue): " + text
            // Batch failures carry the real reason per item.
            if let first = ck.partialErrorsByItemID?.values.first {
                text += " (" + first.localizedDescription + ")"
            }
        }
        lastError = text
        log.error("Sync failed: \(text, privacy: .public)")
    }

    private func backoffDelay(for error: Error) -> TimeInterval {
        let exponent = min(max(0, retryCount - 1), 6)
        let base = min(300.0, 5.0 * Double(1 << exponent))
        let retryAfter = (error as? CKError)?.retryAfterSeconds ?? 0
        return max(base, retryAfter)
    }

    // MARK: - Saved state

    private static func encodeSystemFields(_ record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    private func storeRemote(revision: Revision, record: CKRecord) {
        remote[revision.change.key] = RemoteEntry(
            revision: revision,
            record: record,
            systemFields: Self.encodeSystemFields(record)
        )
        stateDirty = true
    }

    private func markApplied(key: String, id: String) {
        guard applied[key] != id else { return }
        applied[key] = id
        stateDirty = true
    }

    private func restoreState(from journal: Journal) {
        guard !restored else { return }
        restored = true
        if let data = journal.token {
            token = try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
        }
        for (key, cached) in journal.cache ?? [:] {
            guard let coder = try? NSKeyedUnarchiver(forReadingFrom: cached.systemFields) else { continue }
            coder.requiresSecureCoding = true
            if let record = CKRecord(coder: coder) {
                remote[key] = RemoteEntry(revision: cached.revision, record: record, systemFields: cached.systemFields)
            }
            coder.finishDecoding()
        }
        applied = journal.applied ?? [:]
        stateDirty = false
    }

    private func persistState() throws {
        guard stateDirty else { return }
        var journal = try loadJournal()
        journal.token = token.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
        journal.cache = remote.mapValues { CachedRecord(revision: $0.revision, systemFields: $0.systemFields) }
        journal.applied = applied
        try save(journal)
        stateDirty = false
    }

    // MARK: - Change notifications

    /// Asks CloudKit to send a silent push when another device changes something, so Orbit
    /// syncs in the background instead of polling. No permission prompt: nothing is shown.
    private func subscribeIfNeeded(_ database: CKDatabase) async throws {
        guard try loadJournal().subscribed != true else { return }
        let subscription = CKDatabaseSubscription(subscriptionID: subscriptionID)
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        _ = try await database.modifySubscriptions(saving: [subscription], deleting: [])
        var journal = try loadJournal()
        journal.subscribed = true
        try save(journal)
    }

    /// Called by the app delegate when a CloudKit push arrives.
    func handleRemoteNotification(_ userInfo: [AnyHashable: Any]) async -> Bool {
        guard enabled, let note = CKNotification(fromRemoteNotificationDictionary: userInfo),
              note.subscriptionID == subscriptionID else { return false }
        await sync()
        return true
    }

    private func loadJournal() throws -> Journal {
        if let journal { return journal }
        do {
            let loaded = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL))
            journal = loaded
            return loaded
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Journal()
        }
    }

    private func save(_ journal: Journal) throws {
        try FileManager.default.createDirectory(at: journalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(journal).write(to: journalURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        self.journal = journal
    }

    private func seedIfNeeded(_ context: ModelContext) throws {
        var journal = try loadJournal()
        guard !journal.seeded else { return }
        let shows = try context.fetch(FetchDescriptor<Podcast>(predicate: #Predicate { $0.isSubscribed }))
        let episodes = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.isPlayed || $0.playbackPosition > 0 }))
        var initial = shows.map { Change.subscription(feed: $0.feedURL, followed: true) }
        initial += episodes.map { .playback(key: $0.key, position: $0.playbackPosition, played: $0.isPlayed) }
        initial += SmartPlaylists.shared.items.map { .playlist(id: $0.id, value: $0) }
        for change in initial where journal.pending[change.key] == nil && remote[change.key] == nil {
            journal.pending[change.key] = Revision(id: UUID().uuidString, date: .distantPast, change: change)
        }
        journal.seeded = true
        try save(journal)
    }

    private func pull(from database: CKDatabase) async throws {
        var moreComing: Bool
        repeat {
            let page = try await database.recordZoneChanges(inZoneWith: zoneID, since: token)
            guard enabled else { return }
            var fetchFailure: Error?
            for result in page.modificationResultsByID.values {
                let record: CKRecord
                do {
                    record = try result.get().record
                } catch let error as CKError where error.code == .unknownItem {
                    // Record was deleted between enumeration and fetch; safe to skip.
                    continue
                } catch {
                    fetchFailure = fetchFailure ?? error
                    continue
                }
                guard record.recordType == recordType, let data = record.encryptedValues[payload] as? Data else { continue }
                do {
                    let revision = try JSONDecoder().decode(Revision.self, from: data)
                    storeRemote(revision: revision, record: record)
                } catch {
                    // Ignore corrupt or future-schema records so the change token can advance.
                    continue
                }
            }
            if !page.deletions.isEmpty {
                let deleted = Set(page.deletions.map(\.recordID))
                let before = remote.count
                remote = remote.filter { !deleted.contains($0.value.record.recordID) }
                if remote.count != before { stateDirty = true }
            }
            if let fetchFailure {
                // Retry this page on the next sync rather than advancing past a failed record fetch.
                throw fetchFailure
            }
            if token != page.changeToken {
                token = page.changeToken
                stateDirty = true
            }
            moreComing = page.moreComing
        } while moreComing
    }

    private func applyRemote(in context: ModelContext) async throws {
        // Follow shows first so feed episodes are available for incoming listening state.
        let revisions = remote.values.map(\.revision)
        let subscriptions = try revisions.filter { revision in
            guard case .subscription = revision.change else { return false }
            return try shouldApply(revision)
        }
        let podcasts = subscriptions.isEmpty ? [] : try context.fetch(FetchDescriptor<Podcast>())
        let byFeed = Dictionary(podcasts.map { ($0.feedURL, $0) }, uniquingKeysWith: { first, _ in first })
        for revision in subscriptions {
            guard case .subscription(let feed, let followed) = revision.change,
                  try shouldApply(revision) else { continue }
            if let existing = byFeed[feed] {
                applySubscription(followed, to: existing)
            } else if followed {
                guard (feedRetryAfter[feed] ?? .distantPast) <= .now else { continue }
                feedRetryAfter[feed] = .now.addingTimeInterval(300)
                let podcast: Podcast
                do {
                    podcast = try await FeedService.podcast(for: feed, context: context)
                } catch {
                    continue
                }
                guard try shouldApply(revision) else { continue }
                applySubscription(true, to: podcast)
            }
            try context.save()
            markApplied(key: revision.change.key, id: revision.id)
            SpotlightIndex.schedule(context: context)
        }
        let playback = try revisions.filter { revision in
            guard case .playback = revision.change else { return false }
            return try shouldApply(revision)
        }
        if !playback.isEmpty {
            let keys = Array(Set(playback.compactMap { revision -> String? in
                guard case .playback(let key, _, _) = revision.change else { return nil }
                return key
            }))
            var byKey: [String: Episode] = [:]
            byKey.reserveCapacity(keys.count)
            for start in stride(from: 0, to: keys.count, by: 200) {
                let chunk = Array(keys[start..<min(start + 200, keys.count)])
                let fetched = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { chunk.contains($0.key) }))
                for episode in fetched where byKey[episode.key] == nil {
                    byKey[episode.key] = episode
                }
            }
            var updated: [Revision] = []
            for revision in playback {
                guard case .playback(let key, let position, let played) = revision.change,
                      let episode = byKey[key],
                      AudioPlayer.shared.applySyncedPlayback(to: episode, position: position, played: played) else { continue }
                updated.append(revision)
            }
            if !updated.isEmpty {
                try context.save()
                for revision in updated { markApplied(key: revision.change.key, id: revision.id) }
            }
        }
        for revision in revisions {
            guard case .playlist(let id, let playlist) = revision.change, try shouldApply(revision) else { continue }
            SmartPlaylists.shared.apply(playlist, id: id)
            markApplied(key: revision.change.key, id: revision.id)
        }
    }

    private func shouldApply(_ revision: Revision) throws -> Bool {
        let key = revision.change.key
        guard enabled, applied[key] != revision.id else { return false }
        if let pending = try loadJournal().pending[key], pending.isNewer(than: revision) { return false }
        return true
    }

    private func applySubscription(_ followed: Bool, to podcast: Podcast) {
        guard podcast.isSubscribed != followed else { return }
        podcast.isSubscribed = followed
        podcast.subscribedAt = followed ? .now : nil
    }

    private func push(to database: CKDatabase) async throws {
        var journal = try loadJournal()
        var outgoing: [CKRecord.ID: Revision] = [:]
        var discarded = false
        var records: [CKRecord] = []
        for (key, revision) in journal.pending {
            if let saved = remote[key]?.revision, !revision.isNewer(than: saved) {
                journal.pending.removeValue(forKey: key)
                discarded = true
                continue
            }
            guard records.count < 100 else { continue }
            let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
            let id = CKRecord.ID(recordName: hash, zoneID: zoneID)
            let record = remote[key]?.record ?? CKRecord(recordType: recordType, recordID: id)
            record.encryptedValues[payload] = try JSONEncoder().encode(revision) as NSData
            records.append(record)
            outgoing[id] = revision
        }
        if discarded { try save(journal) }
        guard !records.isEmpty, enabled else { return }

        let result = try await database.modifyRecords(saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
        journal = try loadJournal()
        var failure: Error?
        for (id, revision) in outgoing {
            switch result.saveResults[id] {
            case .success(let record):
                let key = revision.change.key
                storeRemote(revision: revision, record: record)
                markApplied(key: key, id: revision.id)
                if journal.pending[key]?.id == revision.id { journal.pending.removeValue(forKey: key) }
            case .failure(let error):
                failure = error
            case nil:
                break
            }
        }
        try save(journal)
        if let failure { throw failure }
        if !journal.pending.isEmpty { schedule() }
    }
}
