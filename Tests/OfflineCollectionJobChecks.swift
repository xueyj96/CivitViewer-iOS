import Foundation
import Combine

@MainActor final class JobGate {
    private var continuation: CheckedContinuation<Void, Never>?
    var opened = false
    func wait() async { if opened { return }; await withCheckedContinuation { continuation = $0 } }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}

// INSERT_RESOLVER
// INSERT_SYNC_QUEUE

@MainActor final class SiteSession {
    var membershipCalls: [Int] = []
    var mediaCalls: [Int] = []
    var membership: (Int) async throws -> Set<Int> = { _ in [3, 8] }
    var metadata: (Int) async throws -> MediaItem? = { id in
        MediaItem(id: id, url: "https://example.invalid/item", width: nil, height: nil, type: "video", username: "target", browsingLevel: 1, thumbnail: nil)
    }
    func allSavedMembership(_ id: Int) async throws -> Set<Int> { membershipCalls.append(id); return try await membership(id) }
    func mediaItem(id: Int, includeTags: Bool) async throws -> MediaItem? {
        precondition(includeTags); mediaCalls.append(id); return try await metadata(id)
    }
}

// INSERT_WRITE_PERMIT

@MainActor final class OfflineJobHarness {
    enum Activity { case normal, attention }
    // INSERT_RECORD_INDEX
    private var recordsByID: [Int: OfflineRecord] = [:]
    private var recordPositions: [Int: Int] = [:]
    func record(_ id: Int) -> OfflineRecord? { recordsByID[id] }
    var syncQueue = OfflineCollectionSyncQueue()
    var session: SiteSession?
    func startQueuedSync(session: SiteSession) {}
    // INSERT_BATCH_MEMBERS
    var omittedIDs = Set<Int>()
    var membershipVersions: [Int: Int] = [:]
    var stagedBatchMembership: [Int: (folders: Set<Int>, restoreLocalCopy: Bool)] = [:]
    var activeTransfer: (id: Int, permit: OfflineWritePermit)?
    var accountID: Int? = 42
    var bindingID = UUID()
    var pausedByUser = false
    var conditionalRemoval: (ids: Set<Int>, permit: OfflineWritePermit)?
    func acceptsBinding(_ scope: UUID) -> Bool { valid && scope == bindingID }
    func schedulePersist(force: Bool) { persists += 1 }
    // INSERT_ACCEPT_UPDATE
    var lastScan = Date(timeIntervalSince1970: 100)
    var valid = true
    var activity = Activity.normal
    var status = ""
    var downloads: [Int] = []
    var persists = 0
    func check(_ owner: Int, _ revision: Int) throws {
        try Task.checkCancellation()
        precondition(owner == 42 && revision == 7)
        if !valid { throw CancellationError() }
    }
    func persist(force: Bool) async throws { precondition(force); persists += 1 }
    func download(_ sources: [Int: MediaItem], ids: [Int], versions: [Int: Int],
                  owner: Int, revision: Int, permit: OfflineWritePermit) async throws {
        try check(owner, revision); try permit.check()
        precondition(Set(sources.keys) == Set(ids))
        downloads += ids.filter { acceptsMembership($0, version: versions[$0, default: 0]) }
    }
    // INSERT_SINGLE_ITEM_JOB
}

@MainActor final class LegacyMembershipHarness {
    @Published var records: [OfflineRecord] = [] {
        didSet { recordsByID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
    }
    private(set) var recordsByID: [Int: OfflineRecord] = [:]

    func applyMembership(_ folders: Set<Int>) {
        for id in records.map(\.id) {
            guard let index = records.firstIndex(where: { $0.id == id }) else { continue }
            records[index].collectionIDs = folders
            records[index].cloudState = .saved
            records[index].checkedAt = Date()
        }
    }
}

@main struct OfflineCollectionJobChecks {
    @MainActor static func main() async throws {
        var checks = 0
        func check(_ value: Bool, _ message: String) { precondition(value, message); checks += 1 }
        let unrelated = OfflineRecord(id: 999, video: false, username: "other", collectionIDs: [9], cloudState: .saved, fileState: .ready, bytes: 123)
        let existing = OfflineRecord(id: 123, video: true, username: "old", collectionIDs: [3], cloudState: .unknown)
        func harness() -> OfflineJobHarness { let value = OfflineJobHarness(); value.records = [existing, unrelated]; return value }
        let job = harness(), session = SiteSession(), permit = OfflineWritePermit()
        try await job.syncCollectionItem(123, session: session, owner: 42, revision: 7, permit: permit)
        check(session.membershipCalls == [123] && session.mediaCalls == [123], "A target reads only its own authorization and metadata")
        check(job.downloads == [123] && job.record(123)?.collectionIDs == [3, 8], "The requested job retains all authorized membership")
        check(job.record(999) == unrelated && job.lastScan == Date(timeIntervalSince1970: 100), "A partial result does not change another record or inventory timestamp")

        let added = OfflineJobHarness()
        try await added.syncCollectionItem(123, session: SiteSession(), owner: 42, revision: 7, permit: OfflineWritePermit())
        check(added.records.count == 1 && added.downloads == [123], "A newly saved target can download without an inventory scan")
        let removed = harness(), removedSession = SiteSession()
        removed.records[0].fileState = .ready; removed.records[0].bytes = 456
        removedSession.membership = { _ in [] }
        try await removed.syncCollectionItem(123, session: removedSession, owner: 42, revision: 7, permit: OfflineWritePermit())
        check(removedSession.mediaCalls.isEmpty && removed.downloads.isEmpty, "Confirmed missing membership does not fetch or download media")
        check(removed.record(123)?.cloudState == .localOnly && removed.record(123)?.bytes == 456 && removed.record(123)?.fileState == .ready && removed.record(999) == unrelated, "Missing membership preserves the local file and unrelated records")

        for stage in [0, 1, 2, 3] {
            let failed = harness(), failedSession = SiteSession()
            switch stage {
            case 0: failedSession.membership = { _ in throw URLError(.timedOut) }
            case 1: failedSession.metadata = { _ in throw URLError(.timedOut) }
            case 2: failedSession.metadata = { _ in nil }
            default: failedSession.metadata = { _ in MediaItem(id: 456, url: "", width: nil, height: nil, type: "image", username: nil, browsingLevel: nil, thumbnail: nil) }
            }
            do { try await failed.syncCollectionItem(123, session: failedSession, owner: 42, revision: 7, permit: OfflineWritePermit()); check(false, "Expected target lookup failure") }
            catch { check(failed.records == [existing, unrelated] && failed.downloads.isEmpty && failed.persists == 0, "A failed lookup is never treated as confirmed removal or a download source") }
        }
        for stage in [0, 1, 2, 3] {
            let stale = harness(), staleSession = SiteSession()
            if stage < 2 {
                staleSession.membership = { _ in stale.valid = false; if stage == 1 { throw URLError(.timedOut) }; return [3] }
            } else {
                staleSession.metadata = { _ in stale.valid = false; if stage == 3 { throw URLError(.timedOut) }; return nil }
            }
            do { try await stale.syncCollectionItem(123, session: staleSession, owner: 42, revision: 7, permit: OfflineWritePermit()); check(false, "An expired job must cancel") }
            catch is CancellationError { check(stale.records == [existing, unrelated] && stale.downloads.isEmpty && stale.persists == 0, "Success and failure of both reads revalidate the job before mutation") }
        }
        let updated = harness(), updatedSession = SiteSession()
        updatedSession.metadata = { _ in updated.membershipVersions[123] = 1; return nil }
        do { try await updated.syncCollectionItem(123, session: updatedSession, owner: 42, revision: 7, permit: OfflineWritePermit()); check(false, "A newer membership update wins over a stale job") }
        catch is CancellationError { check(updated.records == [existing, unrelated] && updated.downloads.isEmpty, "A target membership change cancels the stale resolution") }
        let newJob = OfflineJobHarness(), newSession = SiteSession(), metadataStarted = JobGate(), metadataRelease = JobGate()
        newSession.metadata = { id in
            metadataStarted.open(); await metadataRelease.wait()
            return MediaItem(id: id, url: "https://example.invalid/item", width: nil, height: nil, type: "image", username: "new", browsingLevel: 1, thumbnail: nil)
        }
        let newRun = Task { try await newJob.syncCollectionItem(123, session: newSession, owner: 42, revision: 7, permit: OfflineWritePermit()) }
        await metadataStarted.wait()
        newJob.accept(SavedMembershipUpdate(accountID: 42, imageID: 123, collectionIDs: []))
        metadataRelease.open()
        do { try await newRun.value; check(false, "Cancellation of a new favorite must invalidate its pending lookup") }
        catch is CancellationError {
            check(newJob.membershipVersions[123] == 1 && newJob.records.isEmpty && newJob.downloads.isEmpty && newJob.persists == 0,
                  "A real accepted cancellation during metadata lookup cannot append or download an item without an existing local record")
        }
        let omitted = harness(); omitted.omittedIDs = [123]
        try await omitted.syncCollectionItem(123, session: SiteSession(), owner: 42, revision: 7, permit: OfflineWritePermit())
        check(omitted.downloads.isEmpty && omitted.records == [existing, unrelated], "Manual omission cannot be bypassed by the resolver")
        let revoked = harness(), revokedPermit = OfflineWritePermit(); revokedPermit.invalidate()
        do { try await revoked.syncCollectionItem(123, session: SiteSession(), owner: 42, revision: 7, permit: revokedPermit); check(false, "Expected revoked permit") }
        catch is CancellationError { check(revoked.records == [existing, unrelated] && revoked.downloads.isEmpty, "Revoked write permission cancels the job") }
        let batch = harness()
        let oldVersions = batch.membershipVersions
        batch.accept(.init(accountID: 42, imageID: 123, collectionIDs: []))
        batch.commitMembership([(123, [3]), (999, [9, 10])], versions: oldVersions)
        check(batch.record(123)?.cloudState == .localOnly && batch.record(123)?.collectionIDs.isEmpty == true,
              "A complete scan cannot restore a favorite removed after the scan started")
        check(batch.record(999)?.collectionIDs == [9, 10] && batch.record(999)?.bytes == 123,
              "Inventory membership changes preserve unrelated local-file fields")

        let staged = harness()
        staged.pausedByUser = true
        staged.omittedIDs = [999]
        let inventoryPermit = OfflineWritePermit()
        let mediaPermit = OfflineWritePermit(parent: inventoryPermit)
        let deletionPermit = OfflineWritePermit()
        staged.activeTransfer = (123, mediaPermit)
        staged.conditionalRemoval = ([999], deletionPermit)
        var stagedPublications = 0
        let stagedToken = staged.$records.dropFirst().sink { _ in stagedPublications += 1 }
        staged.stageBatchMembership(.init(accountID: 42, imageID: 123, collectionIDs: []), restoreLocalCopy: false)
        staged.stageBatchMembership(.init(accountID: 42, imageID: 999, collectionIDs: [8]), restoreLocalCopy: true)
        staged.stageBatchMembership(.init(accountID: 7, imageID: 999, collectionIDs: []), restoreLocalCopy: false)
        check(!staged.acceptsMembership(123, version: 0) && !staged.acceptsMembership(999, version: 0),
              "Each confirmed edit immediately invalidates older inventory work")
        check((try? mediaPermit.check()) == nil && (try? inventoryPermit.check()) != nil,
              "A confirmed removal revokes its active transfer without canceling unrelated transfers")
        check((try? deletionPermit.check()) == nil, "A confirmed re-add invalidates conditional file removal immediately")
        check(stagedPublications == 0 && staged.records == [existing, unrelated] && staged.syncQueue.targetIDs.isEmpty,
              "Staged results do not publish records or start individual requests mid-batch")
        staged.commitMembership([(123, [3]), (999, [9])], versions: oldVersions)
        staged.commitBatchMembership()
        check(stagedPublications == 1 && staged.record(123)?.cloudState == .localOnly &&
              staged.record(999)?.collectionIDs == [8] && staged.record(999)?.fileState == .ready && !staged.omittedIDs.contains(999),
              "Committing confirmed batch changes preserves saved files, clears obsolete omissions and publishes once")
        check(staged.pausedByUser && staged.syncQueue.targetIDs.isEmpty,
              "Completing a bulk update preserves manual pause and leaves reconciliation to the inventory scheduler")
        withExtendedLifetime(stagedToken) {}

        let interrupted = harness()
        interrupted.stageBatchMembership(.init(accountID: 42, imageID: 123, collectionIDs: []), restoreLocalCopy: false)
        interrupted.discardBatchMembership()
        interrupted.commitBatchMembership()
        check(interrupted.record(123) == existing && !interrupted.acceptsMembership(123, version: 0),
              "Login interruption never commits staged updates or revives an old scan")
        check(interrupted.acceptsMembership(123, version: 1),
              "A fresh scan can reconcile an interrupted batch on the same account")

        var queue = OfflineCollectionSyncQueue()
        check(!queue.hasWork(automatic: true), "An empty queue does not report a network wait")
        queue.requestInventory(manual: false)
        check(!queue.hasWork(automatic: false), "A paused automatic scan is not ready to run")
        check(queue.takeNext(automatic: true) == .inventory(manual: false), "Initial scan can start")
        queue.requestInventory(manual: false)
        queue.requestItem(123)
        queue.requestItem(999)
        queue.requestItem(123)
        check(queue.targetIDs == [123, 999], "Queued work IDs are deduplicated")
        queue.finish()
        check(queue.takeNext(automatic: false) == .item(123), "A direct request remains usable with automatic scans paused")
        queue.suspend()
        check(queue.hasWork(automatic: false), "A suspended manual item is eligible when the network or foreground returns")
        check(queue.takeNext(automatic: false) == .item(123), "A network or lifecycle interruption preserves the active item")
        queue.requestItem(123)
        queue.finish()
        check(queue.targetIDs == [999] && queue.takeNext(automatic: false) == .item(999),
              "Repeated requests for the active item do not add work or drop another item")
        queue.requestItem(999, superseding: true)
        queue.finish()
        check(queue.takeNext(automatic: false) == .item(999), "A new membership version can replace a stale in-flight target")
        queue.finish()
        check(queue.targetIDs.isEmpty && queue.takeNext(automatic: true) == nil,
              "Finishing direct requests does not reschedule a full scan")
        queue.requestInventory(manual: false)
        _ = queue.takeNext(automatic: true)
        queue.requestInventory(manual: false, reconcile: true)
        queue.finish()
        check(queue.takeNext(automatic: true) == .inventory(manual: false),
              "An uncertain or batched mutation during inventory requests one fresh inventory")

        let seed = (1...1_000).map { OfflineRecord(id: $0, video: false, username: "fixture", collectionIDs: [3], cloudState: .unknown) }
        let resolved = seed.map { (id: $0.id, folders: Optional(Set([8]))) }
        let clock = ContinuousClock()
        var oldTimes: [Duration] = []
        var currentTimes: [Duration] = []
        for _ in 0..<3 {
            let legacy = LegacyMembershipHarness()
            legacy.records = seed
            let current = OfflineJobHarness()
            current.records = seed
            var legacyPublished = 0
            var currentPublished = 0
            let legacyToken = legacy.$records.dropFirst().sink { _ in legacyPublished += 1 }
            let currentToken = current.$records.dropFirst().sink { _ in currentPublished += 1 }
            oldTimes.append(clock.measure { legacy.applyMembership([8]) })
            currentTimes.append(clock.measure { current.commitMembership(resolved, versions: [:]) })
            check(legacyPublished == 3_000 && currentPublished == 1,
                  "One thousand successful lookups produce one batched publication")
            check(zip(legacy.records, current.records).allSatisfy { old, new in
                var comparable = old
                comparable.checkedAt = new.checkedAt
                return comparable == new && new.checkedAt != nil
            }, "Batch preserves order and the per-record result")
            withExtendedLifetime([legacyToken, currentToken]) {}
        }
        print("Membership scan median for 1,000 cached records: \(oldTimes.sorted()[1]) legacy, \(currentTimes.sorted()[1]) batch")
        print("OfflineCollectionJobChecks: \(checks) regression checks passed")
    }
}
