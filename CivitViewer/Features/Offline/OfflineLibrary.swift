import Foundation
import Combine

struct OfflineRepairAccess: Sendable {
    let id = UUID()
    let binding: UUID
    let source: URL
    let permit = OfflineWritePermit()
}

/// A single worker services explicit item requests before inventory work.
struct OfflineCollectionSyncQueue {
    enum Work: Equatable {
        case inventory(manual: Bool)
        case item(Int)
    }

    private var waitingItems: [Int] = []
    private var inventory: Bool?
    private(set) var inFlight: Work?

    var targetIDs: Set<Int> {
        var ids = Set(waitingItems)
        if case .item(let id) = inFlight { ids.insert(id) }
        return ids
    }

    mutating func requestItem(_ id: Int, superseding: Bool = false) {
        guard !waitingItems.contains(id), superseding || inFlight != .item(id) else { return }
        waitingItems.append(id)
    }

    mutating func requestInventory(manual: Bool, reconcile: Bool = false) {
        if case .inventory(let alreadyManual) = inFlight, !reconcile, !manual || alreadyManual { return }
        inventory = (inventory ?? false) || manual
    }

    func hasWork(automatic: Bool) -> Bool {
        !waitingItems.isEmpty || inventory.map { $0 || automatic } == true
    }

    mutating func takeNext(automatic: Bool) -> Work? {
        guard inFlight == nil else { return nil }
        if !waitingItems.isEmpty {
            inFlight = .item(waitingItems.removeFirst())
        } else if let manual = inventory, manual || automatic {
            inFlight = .inventory(manual: manual)
            inventory = nil
        }
        return inFlight
    }

    mutating func finish() { inFlight = nil }

    mutating func suspend() {
        let previous = inFlight
        finish()
        switch previous {
        case .item(let id):
            waitingItems.removeAll { $0 == id }
            waitingItems.insert(id, at: 0)
        case .inventory(let manual):
            requestInventory(manual: manual)
        case nil:
            break
        }
    }

    mutating func discardItems(_ ids: Set<Int>) {
        waitingItems.removeAll { ids.contains($0) }
    }
}

/// Durable, account-scoped files. Browsing-cache eviction never touches this directory.
@MainActor final class OfflineLibrary: ObservableObject {
    private enum Activity {
        case normal(String)
        case attention(String)
        case waitingForNetwork(String)

        var message: String {
            switch self {
            case .normal(let message), .attention(let message), .waitingForNetwork(let message): message
            }
        }
    }

    static let shared = OfflineLibrary()
    @Published private(set) var accountID: Int?
    @Published private(set) var bindingID = UUID()
    @Published private(set) var records: [OfflineRecord] = [] {
        didSet {
            recordsByID.removeAll(keepingCapacity: true)
            recordPositions.removeAll(keepingCapacity: true)
            for (index, record) in records.enumerated() where recordPositions[record.id] == nil {
                recordsByID[record.id] = record
                recordPositions[record.id] = index
            }
        }
    }
    private var recordsByID: [Int: OfflineRecord] = [:]
    private var recordPositions: [Int: Int] = [:]
    @Published private(set) var collectionRequestIDs = Set<Int>()
    private var syncQueue = OfflineCollectionSyncQueue() {
        didSet {
            let pending = syncQueue.targetIDs
            if collectionRequestIDs != pending { collectionRequestIDs = pending }
        }
    }
    @Published private(set) var diskBytes: Int64 = 0
    @Published private(set) var diskUsageKnown = false
    @Published private(set) var busy = false
    @Published private var activity = Activity.normal("等待账号")
    @Published private(set) var currentID: Int?
    @Published private(set) var pausedTaskID: Int?
    @Published private(set) var progress: Double?
    @Published private(set) var downloadedBytes: Int64 = 0
    @Published private(set) var pausedByUser = false
    @Published private(set) var lastScan: Date?
    @Published private(set) var posterIDs = Set<Int>()
    private var omittedIDs = Set<Int>()
    private var worker: Task<Void, Never>?
    private var generation = 0
    private var bindingIdentity: String?
    private var bindingPermit = OfflineWritePermit()
    private var downloadPermit = OfflineWritePermit()
    @Published private(set) var loading = false
    private var cleaning = false
    private var needsStageRecovery = true
    private var membershipVersions: [Int: Int] = [:]
    private var stagedBatchMembership: [Int: (folders: Set<Int>, restoreLocalCopy: Bool)] = [:]
    private var activeTransfer: (id: Int, permit: OfflineWritePermit)?
    private var conditionalRemoval: (ids: Set<Int>, permit: OfflineWritePermit)?
    private var active = true
    private var network = BackgroundNetworkState.offline
    private var networkObservation: AnyCancellable?
    private var healthy = true
    private var lastPersisted = Date.distantPast
    private var indexBytes: Int64 = 0
    private var repairs: [UUID: OfflineRepairAccess] = [:]
    private var repairReservations: [UUID: Int64] = [:]
    private var repairFamilyBytes: [String: Int64] = [:]
    private weak var session: SiteSession?
    private let files = OfflineFileStore()
    private let root: URL
    private(set) var directory: URL?
    var autoEnabled: Bool { true }
    var wifiOnly: Bool { UserDefaults.standard.object(forKey: "offlineWifiOnly") as? Bool ?? true }
    var capacity: Int64 {
        let value = UserDefaults.standard.object(forKey: "offlineLimitGB") as? Int ?? 10
        return Int64([1,5,10,20,50].contains(value) ? value : 10) * 1_000_000_000
    }
    var readyCount: Int { records.filter { $0.fileState == .ready }.count }
    private(set) var status: String {
        get { activity.message }
        set { activity = .normal(newValue) }
    }
    var queueNotice: String? {
        switch activity {
        case .normal: nil
        case .attention(let message), .waitingForNetwork(let message): message
        }
    }
    var networkWaitNotice: String? {
        guard case .waitingForNetwork = activity else { return nil }
        return network.connected ? "连接非计费 Wi-Fi 后可下载" : "联网后可下载"
    }
    var canNetwork: Bool { network.allowsSync(wifiOnly: wifiOnly) }
    var canPauseWork: Bool { worker != nil && !cleaning }
    var downloadRecords: [OfflineRecord] {
        records.filter { $0.fileState != .ready && $0.cloudState == .saved && !omittedIDs.contains($0.id) }
    }
    var mediaItems: [MediaItem] {
        guard let directory else { return [] }
        return records.filter { $0.fileState == .ready }.map { $0.media(in: directory, hasPoster: posterIDs.contains($0.id)) }
    }

    private init() {
        #if DEBUG && targetEnvironment(simulator)
        if ViewportAuditQA.enabled {
            root = ViewportAuditQA.offlineRoot
            active = false; status = "本地高度检查夹具；同步已停用"
            return // Do not start the production network monitor for this isolated run.
        }
        #endif
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CivitOffline", isDirectory: true)
        networkObservation = BackgroundNetworkMonitor.shared.observe { [weak self] in
            self?.networkChanged(to: $0)
        }
    }

    private func networkChanged(to state: BackgroundNetworkState) {
        let wasAllowed = canNetwork
        network = state
        if wasAllowed && !canNetwork && busy {
            pause(with: .waitingForNetwork(networkWaitMessage))
        } else if case .waitingForNetwork = activity {
            activity = canNetwork ? .normal("网络已恢复") : .waitingForNetwork(networkWaitMessage)
        }
        if !wasAllowed && canNetwork && active, let session {
            requestSync(session: session)
        }
    }

    private var networkWaitMessage: String { network.connected ? "等待 Wi-Fi" : "离线，可浏览已保存作品" }

    func bind(accountID: Int?, session: SiteSession) async {
        guard !Task.isCancelled else { return }
        self.session = session
        let identity = session.tagLibraryIdentity
        guard self.accountID != accountID || bindingIdentity != identity else { return }
        bindingPermit.invalidate()
        bindingPermit = OfflineWritePermit()
        repairs.values.forEach { $0.permit.invalidate() }
        bindingID = UUID()
        bindingIdentity = identity
        let scope = bindingID
        let permit = bindingPermit
        loading = accountID != nil
        cleaning = false
        membershipVersions = [:]
        stagedBatchMembership.removeAll()
        conditionalRemoval = nil
        pausedByUser = false
        syncQueue = OfflineCollectionSyncQueue()
        pause(reason: "切换账号")
        pausedTaskID = nil
        self.accountID = accountID; records = []; omittedIDs = []; lastScan = nil; diskBytes = 0; indexBytes = 0; directory = nil; healthy = true; lastPersisted = .distantPast
        diskUsageKnown = false; repairFamilyBytes = [:]; posterIDs = []
        guard let accountID else { status = "登录后可管理当前账号的离线收藏"; return }
        status = "正在读取离线收藏…"
        let folder = OfflineFileStore.directory(root: root, owner: accountID)
        let recoveryRoot = needsStageRecovery ? root : nil
        needsStageRecovery = false
        let load = files.enqueue({
            if let recoveryRoot { OfflineFileStore.recoverStaging(in: recoveryRoot) }
            try permit.check()
            return try OfflineFileStore.load(directory: folder, owner: accountID)
        }, completed: { [weak self] result in
            guard let self, self.acceptsBinding(scope) else { return }
            self.loading = false
            self.directory = folder
            switch result {
            case .success(let value):
                self.records = value.manifest.records.filter { $0.id > 0 }
                self.omittedIDs = value.manifest.omittedIDs
                self.lastScan = value.manifest.lastScan
                if let snapshot = value.snapshot { self.apply(snapshot, directory: folder) }
                self.activity = self.diskUsageKnown ? .normal("已读取本地收藏") : .attention("离线空间暂时无法统计，已暂停写入")
            case .failure:
                self.healthy = false
                self.activity = .attention("本地收藏目录读取失败，已停止自动写入")
            }
        })
        _ = await load.result
    }

    func setActive(_ value: Bool) {
        #if DEBUG && targetEnvironment(simulator)
        if ViewportAuditQA.enabled {
            active = false
            if busy { pause(reason: "本地高度检查夹具；同步已停用") }
            return
        }
        #endif
        active = value
        if !value { pause(reason: "后台已暂停，回到 App 后继续") }
        else if let session { requestSync(session: session) }
    }
    func pause(reason: String = "已暂停") {
        pause(with: .normal(reason))
    }
    private func pause(with activity: Activity) {
        if let currentID { pausedTaskID = currentID }
        syncQueue.suspend()
        generation += 1
        downloadPermit.invalidate()
        downloadPermit = OfflineWritePermit()
        worker?.cancel(); worker = nil; currentID = nil; progress = nil; downloadedBytes = 0
        if !cleaning { busy = false; self.activity = activity }
    }
    func pauseDownloads() {
        syncQueue = OfflineCollectionSyncQueue()
        pausedByUser = true
        pause()
    }
    func resumeAll(session: SiteSession, includeRemovedCopies: Bool = false) {
        guard !loading, !cleaning else { return }
        pausedByUser = false
        if includeRemovedCopies { omittedIDs = []; schedulePersist(force: true) }
        requestSync(session: session, manual: true, reconcile: includeRemovedCopies)
    }

    enum CollectionDownloadState: Equatable {
        case waiting, downloading(Double?), paused, failed
    }

    func collectionDownloadState(_ id: Int, owner: Int?) -> CollectionDownloadState? {
        guard let owner, accountID == owner, !loading else { return nil }
        guard let record = recordsByID[id] else { return .waiting }
        if record.fileState == .ready { return nil }
        if currentID == id && busy { return .downloading(progress) }
        if record.fileState == .failed { return .failed }
        if pausedByUser || pausedTaskID == id { return .paused }
        return .waiting
    }

    func collectionContentState(_ id: Int, owner: Int?) -> OfflineCollectionContentState {
        var mediaURL: URL?
        var posterURL: URL?
        if let owner, accountID == owner, !loading, let directory,
           let file = Self.collectionFiles(recordsByID[id], in: directory, hasPoster: posterIDs.contains(id)) {
            mediaURL = file.media
            posterURL = file.poster
        }
        return OfflineCollectionContentState(bindingID: bindingID, mediaURL: mediaURL, posterURL: posterURL,
                                             downloadState: collectionDownloadState(id, owner: owner))
    }

    func localCollectionPlayback(_ items: [MediaItem], openingID: Int, owner: Int) async ->
        (items: [MediaItem], opening: MediaItem)? {
        let scope = bindingID
        guard !Task.isCancelled, acceptsBinding(scope), accountID == owner, !loading, let directory else { return nil }
        let playback = await Self.projectCollectionPlayback(items, openingID: openingID, in: directory,
                                                            records: recordsByID, posterIDs: posterIDs, binding: scope)
        guard !Task.isCancelled, acceptsBinding(scope), !loading, accountID == owner else { return nil }
        return playback
    }

    @concurrent private static func projectCollectionPlayback(_ items: [MediaItem], openingID: Int, in directory: URL,
        records: [Int: OfflineRecord], posterIDs: Set<Int>, binding: UUID) async -> (items: [MediaItem], opening: MediaItem)? {
        var local: [MediaItem] = []
        var opening: MediaItem?
        for item in items {
            guard !Task.isCancelled else { return nil }
            guard let file = collectionFiles(records[item.id], in: directory, hasPoster: posterIDs.contains(item.id)) else { continue }
            let content = OfflineCollectionContentState(bindingID: binding, mediaURL: file.media,
                                                        posterURL: file.poster, downloadState: nil)
            let work = content.displayItem(item)
            local.append(work)
            if item.id == openingID { opening = work }
        }
        return opening.map { (local, $0) }
    }

    private nonisolated static func collectionFiles(_ record: OfflineRecord?, in directory: URL, hasPoster: Bool) ->
        (media: URL, poster: URL?)? {
        guard let record, record.fileState == .ready else { return nil }
        return (directory.appendingPathComponent(record.fileName),
                record.video && hasPoster ? directory.appendingPathComponent(record.posterName) : nil)
    }

    func verifiedCollectionMediaURL(_ id: Int, owner: Int?) async -> URL? {
        let scope = bindingID
        guard !Task.isCancelled, acceptsBinding(scope),
              let file = collectionContentState(id, owner: owner).mediaURL else { return nil }
        let permit = bindingPermit
        let exists = try? await files.enqueue {
            try permit.check()
            return FileManager.default.fileExists(atPath: file.path)
        }.value
        #if DEBUG && targetEnvironment(simulator)
        if exists == true, CollectionOpenFileQA.enabled { await CollectionOpenFileQA.shared.waitForRelease() }
        #endif
        guard !Task.isCancelled, exists == true, acceptsBinding(scope),
              collectionContentState(id, owner: owner).mediaURL == file else { return nil }
        return file
    }

    @discardableResult
    func requestCollectionItem(_ id: Int, session: SiteSession) -> Bool {
        #if DEBUG && targetEnvironment(simulator)
        if ViewportAuditQA.enabled { return false }
        #endif
        guard canScheduleSync(session), !loading, !cleaning else { return false }
        if omittedIDs.remove(id) != nil { schedulePersist(force: true) }
        // Requesting this work does not resume the rest of a paused inventory.
        syncQueue.requestItem(id)
        startQueuedSync(session: session)
        return true
    }

    func download(_ id: Int, session: SiteSession) {
        guard !busy, downloadRecords.contains(where: { $0.id == id }) else { return }
        requestCollectionItem(id, session: session)
    }

    func requestSync(session: SiteSession, manual: Bool = false, reconcile: Bool = false) {
        #if DEBUG && targetEnvironment(simulator)
        if ViewportAuditQA.enabled {
            if ViewportAuditQA.downloadTasksEnabled, manual, !busy, let pausedTaskID {
                seedDownloadProgressForQA(pausedTaskID)
            }
            return
        }
        #endif
        guard canScheduleSync(session) else { return }
        if manual || (autoEnabled && !pausedByUser) {
            syncQueue.requestInventory(manual: manual, reconcile: reconcile)
        }
        startQueuedSync(session: session)
    }

    private func canScheduleSync(_ session: SiteSession) -> Bool {
        healthy && acceptsBinding(bindingID) && accountID != nil &&
            session.account?.id == accountID && session.hasCollectionAccess
    }

    private func startQueuedSync(session: SiteSession) {
        #if DEBUG && targetEnvironment(simulator)
        if ViewportAuditQA.enabled { return }
        #endif
        guard canScheduleSync(session), active, !loading, !cleaning, repairs.isEmpty,
              !busy, let owner = accountID else { return }
        let automatic = autoEnabled && !pausedByUser
        guard syncQueue.hasWork(automatic: automatic) else { return }
        guard canNetwork else { activity = .waitingForNetwork(networkWaitMessage); return }
        guard let work = syncQueue.takeNext(automatic: automatic) else { return }
        let targetID: Int?
        switch work {
        case .item(let id): targetID = id
        case .inventory: targetID = nil
        }
        let revision = generation
        let permit = downloadPermit
        let resumedID = targetID == nil ? pausedTaskID : nil
        if targetID == nil || targetID == pausedTaskID { pausedTaskID = nil }
        busy = true
        status = "正在核对本地空间…"
        worker = Task { [weak self] in
            guard let self else { return }
            defer {
                if revision == self.generation {
                    self.syncQueue.finish()
                    self.busy = false; self.currentID = nil; self.progress = nil; self.downloadedBytes = 0; self.worker = nil
                    self.startQueuedSync(session: session)
                }
            }
            do {
                let known = await self.reconcileFiles()
                try self.check(owner, revision)
                guard known else { self.activity = .attention("离线空间暂时无法统计，已暂停下载和转换"); return }
                self.status = targetID == nil ? "正在扫描全部收藏…" : "正在核对作品收藏…"
                try await self.sync(session: session, owner: owner, revision: revision, permit: permit, targetID: targetID, resumedID: resumedID)
            } catch is CancellationError {
                if revision == self.generation { self.status = "已暂停" }
            } catch {
                guard (try? self.check(owner, revision)) != nil else { return }
                self.activity = .attention("同步未完成，已保存文件保留，可稍后重试")
                try? await self.persist(force: true)
            }
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    /// Exercise the actual Published progress fields at the production 0.2s
    /// cadence, with the isolated fixture store and network worker disabled.
    func publishContentProgress179(tick: Int) {
        guard ContentPerformance179QA.enabled, ViewportAuditQA.enabled, !active, worker == nil else { return }
        if currentID != 179_999_999 { currentID = 179_999_999 }
        downloadedBytes = Int64(tick + 1) * 1_024
        progress = Double(tick % 100) / 100
        ContentPerformance179QA.progressTicks += 1
    }
    /// Drive the real card controls with a cancellable local fixture, without fetching media.
    func seedCollectionCornersForQA() {
        guard ViewportAuditQA.enabled, ProcessInfo.processInfo.arguments.contains("--qa-collection-corners162"), worker == nil,
              let first = records.firstIndex(where: { $0.id == 28_037_100 }),
              let second = records.firstIndex(where: { $0.id == 28_037_101 }) else { return }
        records[first].fileState = .pending
        records[second].fileState = .failed
        seedDownloadProgressForQA(28_037_100)
    }
    func seedDownloadProgressForQA(_ id: Int) {
        guard (ViewportAuditQA.downloadTasksEnabled || ProcessInfo.processInfo.arguments.contains("--qa-collection-corners162")), worker == nil, downloadRecords.contains(where: { $0.id == id }) else { return }
        pausedTaskID = nil; currentID = id; progress = 0.42; busy = true
        worker = Task { _ = try? await Task.sleep(for: .seconds(600)) }
    }
    #endif

    private func acceptsBinding(_ scope: UUID) -> Bool {
        bindingID == scope && bindingIdentity == session?.tagLibraryIdentity
    }

    private func check(_ owner: Int, _ revision: Int) throws {
        try Task.checkCancellation()
        guard accountID == owner, session?.account?.id == owner, generation == revision, acceptsBinding(bindingID), active else {
            throw CancellationError()
        }
        guard canNetwork else { throw CancellationError() }
    }

    /// Mutate each value locally and commit an entire batch in one publication.
    private func mergeRecords<Change>(_ changes: some Sequence<Change>, id: (Change) -> Int,
                                     applying apply: (Change, OfflineRecord?) -> OfflineRecord?) {
        var updated = records
        var positions = recordPositions
        var changed = false
        for change in changes {
            let workID = id(change)
            let index = positions[workID]
            let previous = index.map { updated[$0] }
            guard let record = apply(change, previous), record != previous else { continue }
            if let index {
                updated[index] = record
            } else {
                positions[workID] = updated.count
                updated.append(record)
            }
            changed = true
        }
        if changed { records = updated }
    }

    private func commitMembership(_ results: [(id: Int, folders: Set<Int>?)], versions: [Int: Int]) {
        let checkedAt = Date()
        mergeRecords(results, id: { $0.id }) { result, current in
            guard self.acceptsMembership(result.id, version: versions[result.id, default: 0]),
                  var record = current else { return nil }
            if let folders = result.folders {
                record.collectionIDs = folders
                record.cloudState = folders.isEmpty ? .localOnly : .saved
                record.checkedAt = checkedAt
            } else {
                record.cloudState = .unknown
            }
            return record
        }
    }

    func refreshTags(session: SiteSession) async {
        guard !busy, !loading, acceptsBinding(bindingID), active, canNetwork, let owner = accountID, session.account?.id == owner else { return }
        let ids = records.filter { $0.tagNames == nil }.map(\.id)
        guard !ids.isEmpty else { return }
        busy = true; let revision = generation
        defer {
            if revision == generation {
                busy = false
                startQueuedSync(session: session)
            }
        }
        for offset in stride(from: 0, to: ids.count, by: 30) {
            do {
                try check(owner, revision)
                let batch = Array(ids[offset..<min(offset + 30, ids.count)])
                let items = try await session.mediaItems(ids: batch)
                try check(owner, revision)
                mergeRecords(items, id: { $0.id }) { item, current in
                    guard let names = item.tagNames, var record = current else { return nil }
                    record.tagNames = names
                    return record
                }
                try await persist(force: true)
            } catch { break }
        }
        if revision == generation { status = "收藏标签已更新；仍有 \(records.filter { $0.tagNames == nil }.count) 项待核实" }
    }

    private func sync(session: SiteSession, owner: Int, revision: Int, permit: OfflineWritePermit, targetID: Int?, resumedID: Int?) async throws {
        if let targetID {
            try await syncCollectionItem(targetID, session: session, owner: owner, revision: revision, permit: permit)
            return
        }
        let versions = membershipVersions
        try await session.refreshCollections(); try check(owner, revision)
        var sources: [Int: MediaItem] = [:], membership: [Int: Set<Int>] = [:]
        for collection in session.collections {
            var cursor: String?, cursors = Set<String>()
            repeat {
                try check(owner, revision)
                let page = try await session.collectionPage(id: collection.id, filter: FeedFilter(), cursor: cursor, allAccessibleLevels: true, includeTags: true)
                try check(owner, revision)
                for id in page.metadata.sourceIDs ?? page.items.map(\.id) { membership[id, default: []].insert(collection.id) }
                let visibleItems = page.items.filter { $0.id > 0 && $0.isSupported }
                for item in visibleItems { sources[item.id] = item }
                mergeRecords(visibleItems, id: { $0.id }) { item, current in
                    guard self.acceptsMembership(item.id, version: versions[item.id, default: 0]) else { return nil }
                    guard current != nil || !self.omittedIDs.contains(item.id) else { return nil }
                    var record = current ?? OfflineRecord(id: item.id, video: item.isVideo, username: nil,
                        creatorID: nil, browsingLevel: item.browsingLevel, collectionIDs: [collection.id], cloudState: .saved)
                    record.username = item.username
                    record.creatorID = item.creatorID
                    if let names = item.tagNames { record.tagNames = names }
                    return record
                }
                status = "已扫描 \(sources.count) 项可访问收藏"
                try await persist()
                try check(owner, revision)
                cursor = page.metadata.nextCursor
                if let cursor, !cursors.insert(cursor).inserted { throw ClientError.invalidResponse }
            } while cursor != nil
        }
        // Only a complete scan may establish missing candidates. Check membership
        // separately because a hidden/unavailable image can be omitted from a grid.
        commitMembership(membership.map { (id: $0.key, folders: $0.value) }, versions: versions)
        let missing = records.filter { membership[$0.id] == nil && $0.cloudState != .localOnly }.map(\.id)
        var results: [(id: Int, folders: Set<Int>?)] = []
        for id in missing {
            try check(owner, revision)
            guard acceptsMembership(id, version: versions[id, default: 0]) else { continue }
            do {
                let folders = try await session.allSavedMembership(id)
                try check(owner, revision)
                results.append((id, folders))
            } catch is CancellationError { throw CancellationError() }
            catch {
                try check(owner, revision)
                results.append((id, nil))
            }
            if results.count == 30 {
                commitMembership(results, versions: versions)
                results.removeAll(keepingCapacity: true)
            }
        }
        commitMembership(results, versions: versions)
        lastScan = Date(); try await persist(force: true)
        try check(owner, revision)
        var downloadIDs = sources.keys.sorted(by: >)
        if let resumedID, let index = downloadIDs.firstIndex(of: resumedID) {
            downloadIDs.remove(at: index)
            downloadIDs.insert(resumedID, at: 0)
        }
        try await download(sources, ids: downloadIDs, versions: versions, owner: owner, revision: revision, permit: permit)
        try check(owner, revision)
        guard case .normal = activity else { return }
        let failed = records.filter { $0.fileState == .failed }.count
        let skipped = Set(sources.keys).intersection(omittedIDs).count
        status = failed == 0 ? (skipped == 0 ? "已保存全部可访问收藏" : "已保存 \(readyCount) 项，按你的设置跳过 \(skipped) 项") : "已保存 \(readyCount) 项，\(failed) 项失败，可重试"
    }

    private func syncCollectionItem(_ id: Int, session: SiteSession, owner: Int, revision: Int, permit: OfflineWritePermit) async throws {
        let membershipVersion = membershipVersions[id, default: 0]
        let resolution = try await OfflineCollectionItemResolver.resolve(id: id,
            membership: { try await session.allSavedMembership($0) },
            media: { try await session.mediaItem(id: $0, includeTags: true) },
            validate: {
                try self.check(owner, revision); try permit.check()
                guard self.acceptsMembership(id, version: membershipVersion) else { throw CancellationError() }
            })
        try check(owner, revision)
        try permit.check()
        switch resolution {
        case .notSaved:
            // This response establishes only this item's membership, never a complete inventory.
            commitMembership([(id, [])], versions: [id: membershipVersion])
            try await persist(force: true)
            try check(owner, revision)
            status = "作品已不在收藏中，保留本地副本"
        case .saved(let item, let folders):
            guard !omittedIDs.contains(id) else { return }
            mergeRecords([item], id: { $0.id }) { item, current in
                var record = current ?? OfflineRecord(id: id, video: item.isVideo, username: nil,
                    creatorID: nil, browsingLevel: item.browsingLevel, collectionIDs: folders, cloudState: .saved)
                record.username = item.username
                record.creatorID = item.creatorID
                if let names = item.tagNames { record.tagNames = names }
                record.collectionIDs = folders
                record.cloudState = .saved
                record.checkedAt = Date()
                return record
            }
            try await persist(force: true)
            try check(owner, revision)
            try await download([id: item], ids: [id], versions: [id: membershipVersion],
                               owner: owner, revision: revision, permit: permit)
            try check(owner, revision)
            if acceptsMembership(id, version: membershipVersion), case .normal = activity {
                status = recordsByID[id]?.fileState == .ready ? "已下载作品 #\(id)" : "作品 #\(id) 暂未下载，可稍后重试"
            }
        }
    }

    private func download(_ sources: [Int: MediaItem], ids downloadIDs: [Int], versions: [Int: Int],
                          owner: Int, revision: Int, permit: OfflineWritePermit) async throws {
        for id in downloadIDs {
            try check(owner, revision)
            let membershipVersion = versions[id, default: 0]
            guard acceptsMembership(id, version: membershipVersion), !omittedIDs.contains(id),
                  let item = sources[id], let record = recordsByID[id],
                  record.cloudState == .saved, record.fileState != .ready else { continue }
            let budget = await downloadBudget()
            try check(owner, revision)
            guard acceptsMembership(id, version: membershipVersion), !omittedIDs.contains(id) else { continue }
            guard budget > 1024 else {
                recordDownloadFailure(OfflineDownloadDiagnostic.Failure.limit, mediaID: id, stage: .quota)
                activity = .attention("离线空间已满或可用空间不足，整理后继续")
                try await persist(force: true)
                return
            }
            currentID = id; progress = nil; downloadedBytes = 0; status = "正在保存 \(item.isVideo ? "视频" : "图片") #\(id)…"
            let transferPermit = OfflineWritePermit(parent: permit)
            activeTransfer = (id, transferPermit)
            defer { if activeTransfer?.permit === transferPermit { activeTransfer = nil } }
            var stage = OfflineDownloadDiagnostic.Stage.validate
            do { try await save(item, owner: owner, revision: revision, budget: budget, permit: transferPermit, stage: { stage = $0 }) }
            catch let error where OfflineDownloadDiagnostic.isCancellation(error) {
                try check(owner, revision)
                guard acceptsMembership(id, version: membershipVersion) else { continue }
                throw CancellationError()
            }
            catch let error where OfflineDownloadDiagnostic.isSpaceLimit(downloadDiagnosticError(error)) {
                try check(owner, revision)
                guard acceptsMembership(id, version: membershipVersion) else { continue }
                recordDownloadFailure(OfflineDownloadDiagnostic.Failure.limit, mediaID: id, stage: stage)
                activity = .attention("当前作品超过剩余离线空间，扩大上限或整理后继续")
                try await persist(force: true)
                return
            }
            catch {
                try check(owner, revision)
                guard acceptsMembership(id, version: membershipVersion) else { continue }
                recordDownloadFailure(error, mediaID: id, stage: stage)
                if let index = recordPositions[id], records[index].fileState != .ready {
                    records[index].fileState = .failed
                }
                try await persist()
                try check(owner, revision)
            }
        }
        let known = await reconcileFiles()
        try check(owner, revision)
        guard known else { activity = .attention("离线空间暂时无法统计，已暂停写入"); return }
        try await persist(force: true)
        try check(owner, revision)
    }

    private func downloadDiagnosticError(_ error: Error) -> Error {
        switch error {
        case ClientError.http(let status), MediaDownloadError.http(let status):
            return OfflineDownloadDiagnostic.Failure.http(status)
        case is ClientError, MediaDownloadError.notImage, MediaDownloadError.videoContent:
            return OfflineDownloadDiagnostic.Failure.client
        case MediaDownloadError.limitExceeded, OfflineFileStoreError.limitExceeded,
             MediaRepairError.lowSpace, ImageLoadError.lowSpace:
            return OfflineDownloadDiagnostic.Failure.limit
        case MediaRepairError.storageUnknown, MediaRepairError.output:
            return OfflineDownloadDiagnostic.Failure.storage
        default: return error
        }
    }

    private func recordDownloadFailure(_ error: Error, mediaID: Int, stage: OfflineDownloadDiagnostic.Stage) {
        guard let context = OfflineDownloadDiagnostic.classify(mediaID: mediaID, stage: stage,
                                                               error: downloadDiagnosticError(error)) else { return }
        LocalDiagnosticsStore.shared.note(area: .cache, code: context.diagnosticCode,
                                          httpStatus: context.httpStatus, download: context)
    }

    private func save(_ item: MediaItem, owner: Int, revision: Int, budget: Int64, permit: OfflineWritePermit,
                      stage: (OfflineDownloadDiagnostic.Stage) -> Void) async throws {
        stage(.validate)
        guard diskUsageKnown else { throw MediaRepairError.storageUnknown }
        guard let directory, let source = item.mediaURL, source.scheme == "https", source.pathExtension.lowercased() != "m3u8",
              let record = recordsByID[item.id] else { throw ClientError.invalidResponse }
        let target = directory.appendingPathComponent(record.fileName)
        var copied = false
        if let lease = await MediaCache.shared.leaseCached(source, video: item.isVideo) {
            let cached = lease.file
            do {
                stage(.install)
                _ = try await files.enqueue {
                    try OfflineFileStore.install(cached, at: target, copying: true, limit: budget, permit: permit)
                }.value
                copied = true
                await MediaCache.shared.release(lease)
            } catch let error where OfflineDownloadDiagnostic.isCancellation(error) {
                await MediaCache.shared.release(lease); throw CancellationError()
            }
            catch let error where OfflineDownloadDiagnostic.isSpaceLimit(downloadDiagnosticError(error)) {
                await MediaCache.shared.release(lease); throw error
            }
            catch {
                await MediaCache.shared.release(lease)
                // The protected file was unreadable. Retry the source without
                // treating a failed copy as a completed offline installation.
                try check(owner, revision)
                try permit.check()
            }
        }
        if !copied {
            try permit.check()
            stage(.fetch)
            let temporary = try await BoundedDownload.fetch(source, maxBytes: budget, reserveBytes: 1_000_000_000) { [weak self] bytes, total in
                Task { @MainActor in
                    guard let self, self.generation == revision, self.currentID == item.id else { return }
                    self.downloadedBytes = max(0, bytes)
                    self.progress = total > 0 ? min(1, Double(bytes) / Double(total)) : nil
                }
            }
            defer { discardTemporary(temporary) }
            try check(owner, revision)
            let limit = min(budget, max(0, capacity - diskBytes))
            stage(.install)
            _ = try await files.enqueue {
                try OfflineFileStore.install(temporary, at: target, copying: false, limit: limit, permit: permit)
            }.value
        }
        try check(owner, revision)
        try permit.check()
        mergeRecords([item.id], id: { $0 }) { _, current in
            guard var record = current else { return nil }
            record.fileState = .ready
            record.savedAt = Date()
            return record
        }
        await refreshFileSize(item.id)
        try check(owner, revision)
        stage(.persist)
        try await persist()
        try check(owner, revision)
        if item.isVideo, let poster = item.posterURL, !posterIDs.contains(item.id) {
            let posterTarget = directory.appendingPathComponent(record.posterName)
            let limit = min(await downloadBudget(), 16 * 1024 * 1024)
            try check(owner, revision)
            try permit.check()
            if limit > 1024, let file = try? await BoundedDownload.fetch(poster, maxBytes: limit, reserveBytes: 1_000_000_000) {
                defer { discardTemporary(file) }
                try check(owner, revision)
                let remaining = min(limit, max(0, capacity - diskBytes))
                _ = try? await files.enqueue {
                    try OfflineFileStore.install(file, at: posterTarget, copying: false, limit: remaining, permit: permit)
                }.value
            }
        }
        try check(owner, revision)
        await refreshFileSize(item.id)
        try check(owner, revision)
        stage(.persist)
        try await persist()
    }

    private func acceptsMembership(_ id: Int, version: Int) -> Bool {
        membershipVersions[id, default: 0] == version && stagedBatchMembership[id] == nil
    }

    private func invalidateMembership(_ id: Int) {
        // A confirmed edit supersedes inventory reads, active transfers, and conditional deletes.
        membershipVersions[id, default: 0] += 1
        if let activeTransfer, activeTransfer.id == id { activeTransfer.permit.invalidate() }
        if let conditionalRemoval, conditionalRemoval.ids.contains(id) { conditionalRemoval.permit.invalidate() }
    }

    func stageBatchMembership(_ update: SavedMembershipUpdate, restoreLocalCopy: Bool) {
        guard acceptsBinding(bindingID), update.accountID == accountID else { return }
        let id = update.imageID
        invalidateMembership(id)
        stagedBatchMembership[id] = (update.collectionIDs, restoreLocalCopy)
        if update.collectionIDs.isEmpty { syncQueue.discardItems([id]) }
    }

    // The login sheet can invalidate a batch without replacing the account
    // binding. Keep version fences, but let the next inventory read these IDs.
    func discardBatchMembership() {
        stagedBatchMembership.removeAll(keepingCapacity: true)
    }

    func commitBatchMembership() {
        guard acceptsBinding(bindingID), !stagedBatchMembership.isEmpty else { return }
        let changes = stagedBatchMembership
        stagedBatchMembership.removeAll(keepingCapacity: true)
        commitMembership(changes.map { (id: $0.key, folders: $0.value.folders) }, versions: membershipVersions)
        for (id, change) in changes where change.restoreLocalCopy && !change.folders.isEmpty {
            omittedIDs.remove(id)
        }
        schedulePersist(force: true)
    }

    func accept(_ update: SavedMembershipUpdate) {
        guard acceptsBinding(bindingID), update.accountID == accountID else { return }
        let id = update.imageID
        invalidateMembership(id)
        let previous = recordsByID[id]
        commitMembership([(id, update.collectionIDs)], versions: membershipVersions)
        let wasOmitted: Bool
        if update.collectionIDs.isEmpty {
            wasOmitted = false
            syncQueue.discardItems([id])
        } else {
            wasOmitted = omittedIDs.remove(id) != nil
            syncQueue.requestItem(id, superseding: true)
        }
        if wasOmitted || previous != recordsByID[id] { schedulePersist(force: true) }
        if let session { startQueuedSync(session: session) }
    }

    func opened(_ id: Int, binding scope: UUID) {
        guard acceptsBinding(scope), let index = recordPositions[id] else { return }
        records[index].lastOpenedAt = Date()
        schedulePersist()
    }

    func removeLocal(_ ids: Set<Int>, ifUnfavorited: Bool = false) {
        guard acceptsBinding(bindingID), !loading, !cleaning, healthy, let directory, let accountID else { return }
        pause(reason: "正在清理本地副本…")
        if let pausedTaskID, ids.contains(pausedTaskID) { self.pausedTaskID = nil }
        syncQueue.discardItems(ids)
        cleaning = true
        busy = true
        invalidateRepairs(for: ids)
        let scope = bindingID
        let permit = bindingPermit
        let exclusions = omittedIDs.union(ids)
        let intent = OfflineManifest(accountID: accountID, records: records, omittedIDs: exclusions, lastScan: lastScan)
        let targets = records.filter { ids.contains($0.id) }
        let membership = ifUnfavorited ? OfflineWritePermit() : nil
        if let membership { conditionalRemoval = (ids, membership) }
        files.enqueue({
            try OfflineFileStore.removeAfterExcluding(targets, manifest: intent, in: directory,
                                                      binding: permit, membership: membership)
        }, completed: { [weak self] result in
            guard let self, self.acceptsBinding(scope) else { return }
            self.cleaning = false
            self.busy = false
            self.conditionalRemoval = nil
            switch result {
            case .success(let value):
                let membershipChanged = membership.map { (try? $0.check()) == nil } ?? false
                if !membershipChanged {
                    self.omittedIDs = exclusions
                    if let removed = value.removed { self.records.removeAll { removed.contains($0.id) } }
                }
                self.applyIndexSize(value.indexSize)
                if let snapshot = value.snapshot { self.apply(snapshot, directory: directory) }
                else { self.diskUsageKnown = false }
                if membershipChanged {
                    self.activity = .attention("收藏状态已更新，请重新核对")
                } else {
                    self.activity = value.removed?.count == ids.count
                        ? .normal("已清理 \(ids.count) 项本地副本，云端收藏保留")
                        : .attention("部分文件暂时无法清理，请稍后重试")
                }
            case .failure(let error):
                self.activity = .attention(error is CancellationError ? "收藏状态已更新，请重新核对" : "本地目录未能保存，清理已停止")
            }
            self.schedulePersist(force: true)
            if let session = self.session { self.startQueuedSync(session: session) }
        })
    }

    func cleanUnfavorited(session: SiteSession, ids: Set<Int>? = nil) {
        guard !busy, !loading, !cleaning, acceptsBinding(bindingID), canNetwork,
              let owner = accountID, session.account?.id == owner, session.hasCollectionAccess else {
            activity = .attention("请联网后核对并清理")
            return
        }
        let candidates = records.filter { ids?.contains($0.id) ?? true }.map(\.id)
        let revision = generation
        busy = true
        worker = Task {
            var confirmed = Set<Int>()
            defer {
                if generation == revision {
                    busy = false
                    worker = nil
                    startQueuedSync(session: session)
                }
            }
            for (offset, id) in candidates.enumerated() {
                let membershipVersion = membershipVersions[id, default: 0]
                do {
                    try check(owner, revision)
                    status = "正在核对 \(offset + 1) / \(candidates.count)…"
                    let folders = try await session.allSavedMembership(id)
                    try check(owner, revision)
                    guard acceptsMembership(id, version: membershipVersion) else { continue }
                    if folders.isEmpty { confirmed.insert(id) }
                    commitMembership([(id, folders)], versions: [id: membershipVersion])
                } catch {
                    guard (try? check(owner, revision)) != nil else { return }
                    if error is CancellationError { return }
                    guard acceptsMembership(id, version: membershipVersion) else { continue }
                    commitMembership([(id, nil)], versions: [id: membershipVersion])
                }
            }
            guard (try? check(owner, revision)) != nil else { return }
            if confirmed.isEmpty {
                schedulePersist(force: true)
                activity = .attention("没有确认可清理的已取消收藏；待核对文件保留")
            } else {
                // A membership event can supersede a prior successful check.
                let stillConfirmed = Set(records.filter {
                    $0.cloudState == .localOnly && stagedBatchMembership[$0.id] == nil
                }.map(\.id))
                let removable = confirmed.intersection(stillConfirmed)
                if removable.isEmpty {
                    schedulePersist(force: true)
                    activity = .attention("没有确认可清理的已取消收藏；待核对文件保留")
                } else { removeLocal(removable, ifUnfavorited: true) }
            }
        }
    }

    func clearAll() {
        guard acceptsBinding(bindingID), !loading, !cleaning, let directory, let accountID else { return }
        syncQueue = OfflineCollectionSyncQueue()
        pausedByUser = true
        if healthy {
            removeLocal(Set(records.map(\.id)))
            return
        }
        pause(reason: "正在清理离线目录…")
        pausedTaskID = nil
        cleaning = true
        busy = true
        invalidateRepairs()
        let scope = bindingID
        let permit = bindingPermit
        files.enqueue({
            try permit.check()
            try OfflineFileStore.empty(directory: directory)
            return try OfflineFileStore.load(directory: directory, owner: accountID)
        }, completed: { [weak self] result in
            guard let self, self.acceptsBinding(scope) else { return }
            self.cleaning = false
            self.busy = false
            switch result {
            case .success(let value):
                self.records = []
                self.omittedIDs = []
                self.lastScan = nil
                self.diskBytes = 0
                self.indexBytes = 0
                self.posterIDs = []
                self.repairFamilyBytes = [:]
                self.healthy = true
                self.diskUsageKnown = false
                if let snapshot = value.snapshot { self.apply(snapshot, directory: directory) }
                self.schedulePersist(force: true)
                self.status = "离线目录已清理，自动保存已关闭"
            case .failure:
                self.diskUsageKnown = false
                self.activity = .attention("部分本地文件无法清理，请稍后重试")
            }
        })
    }

    private func downloadBudget() async -> Int64 {
        guard diskUsageKnown, let directory else { return 0 }
        let scope = bindingID
        let free = try? await files.enqueue { OfflineFileStore.freeBytes(in: directory) }.value
        guard acceptsBinding(scope), diskUsageKnown else { return 0 }
        let reserved = repairReservations.values.reduce(0, +)
        return OfflineQuota.downloadBudget(used: diskBytes + reserved, limit: capacity, free: free)
    }

    func ownsRepairSource(_ source: URL) -> Bool {
        guard acceptsBinding(bindingID), healthy, !loading, !cleaning, let directory, source.isFileURL,
              source.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL else { return false }
        return records.contains { $0.fileName == source.lastPathComponent && $0.fileState == .ready }
    }

    func beginRepair(_ source: URL) -> OfflineRepairAccess? {
        guard ownsRepairSource(source) else { return nil }
        let access = OfflineRepairAccess(binding: bindingID, source: source)
        repairs[access.id] = access
        return access
    }

    func acceptsRepair(_ access: OfflineRepairAccess) -> Bool {
        acceptsBinding(access.binding) && repairs[access.id] != nil
            && (try? access.permit.check()) != nil && ownsRepairSource(access.source)
    }

    func repairIdentity(_ access: OfflineRepairAccess) async throws -> MediaRepairStore.Identity {
        guard acceptsRepair(access) else { throw CancellationError() }
        let identity = try await files.enqueue {
            try access.permit.check()
            guard let identity = MediaRepairStore.identity(access.source) else { throw MediaRepairError.unavailable }
            return identity
        }.value
        guard acceptsRepair(access) else { throw CancellationError() }
        return identity
    }

    func reserveRepairBudget(_ access: OfflineRepairAccess) async throws -> Int64 {
        guard acceptsRepair(access) else { throw CancellationError() }
        if busy { pause(reason: "正在修复离线视频，收藏下载稍后继续") }
        let known = await reconcileFiles()
        guard acceptsRepair(access) else { throw CancellationError() }
        guard known else { throw MediaRepairError.storageUnknown }
        let budget = min(536_870_912, await downloadBudget())
        guard acceptsRepair(access) else { throw CancellationError() }
        repairReservations[access.id] = budget
        return budget
    }

    func releaseRepairBudget(_ access: OfflineRepairAccess) {
        repairReservations[access.id] = nil
    }

    func makeRepairStaging(_ access: OfflineRepairAccess) async throws -> URL {
        guard acceptsRepair(access) else { throw CancellationError() }
        let root = self.root
        return try await files.enqueue {
            try access.permit.check()
            let temporary = root.appendingPathComponent(".repair-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
            return temporary
        }.value
    }

    func discardRepairStaging(_ directory: URL) {
        discardTemporary(directory)
    }

    func commitRepair(_ access: OfflineRepairAccess, staged: URL, identity: MediaRepairStore.Identity,
                      content: String, transcoded: Bool) async throws -> URL {
        guard acceptsRepair(access), let directory, let reservation = repairReservations[access.id] else {
            throw CancellationError()
        }
        let final = directory.appendingPathComponent(MediaRepairStore.outputName(access.source, content: content, transcoded: transcoded))
        let stageDirectory = staged.deletingLastPathComponent()
        let receipt = MediaRepairStore.receiptURL(access.source, directory: directory)
        let stageReceipt = MediaRepairStore.receiptURL(access.source, directory: stageDirectory)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let job = files.enqueue {
                try access.permit.check()
                guard MediaRepairStore.identity(access.source) == identity else { throw CancellationError() }
                let outputSize = try OfflineFileStore.sizeOrAbsent(staged)
                guard outputSize > 0, outputSize <= max(0, reservation - 4096) else { throw MediaRepairError.output }
                try MediaRepairStore.commit(access.source, original: access.source, content: content, transcoded: transcoded,
                                            output: staged, directory: stageDirectory)
                for url in [staged, stageReceipt] {
                    try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
                }
                try access.permit.check()
                try OfflineFileStore.replace(staged, at: final)
                try OfflineFileStore.replace(stageReceipt, at: receipt)
            }
            try await job.value
            try Task.checkCancellation()
        } onCancel: { access.permit.invalidate() }
        guard acceptsRepair(access) else { throw CancellationError() }
        return final
    }

    func finishRepair(_ access: OfflineRepairAccess) {
        access.permit.invalidate()
        repairs[access.id] = nil
        repairReservations[access.id] = nil
        if acceptsBinding(access.binding) {
            Task { [weak self] in
                guard let self, self.acceptsBinding(access.binding), !self.cleaning else { return }
                if await self.reconcileFiles(), self.acceptsBinding(access.binding) {
                    self.schedulePersist(force: true)
                    if let session = self.session { self.startQueuedSync(session: session) }
                }
            }
        } else if let session { startQueuedSync(session: session) }
    }

    private func invalidateRepairs(for ids: Set<Int>? = nil) {
        let targetNames = ids.map { ids in Set(records.filter { ids.contains($0.id) }.map(\.fileName)) }
        for access in repairs.values where targetNames?.contains(access.source.lastPathComponent) ?? true {
            access.permit.invalidate()
        }
    }

    private func reconcileFiles() async -> Bool {
        guard acceptsBinding(bindingID), let directory else { return false }
        let scope = bindingID
        let job = files.enqueue({
            try OfflineFileStore.scan(directory: directory)
        }, completed: { [weak self] result in
            guard let self, self.acceptsBinding(scope) else { return }
            if case .success(let snapshot) = result { self.apply(snapshot, directory: directory) }
            else { self.diskUsageKnown = false }
        })
        _ = await job.result
        return acceptsBinding(scope) && diskUsageKnown
    }

    private func apply(_ snapshot: OfflineFileStore.Snapshot, directory: URL) {
        let disk = snapshot.disk
        let repairBytes = snapshot.repairBytes
        var updated = records
        var known = Set(updated.map(\.id))
        // Recover the durable media left by an interrupted index write.
        for file in disk.files where ["img", "mp4"].contains(file.pathExtension) && !file.lastPathComponent.contains(".poster.") {
            guard let id = Int(file.deletingPathExtension().lastPathComponent), id > 0, known.insert(id).inserted else { continue }
            var record = OfflineRecord(id: id, video: file.pathExtension == "mp4", username: nil, creatorID: nil,
                                       browsingLevel: nil, collectionIDs: [], cloudState: .unknown)
            record.savedAt = disk.created[file.standardizedFileURL.path]
            updated.append(record)
        }
        var posters = Set<Int>()
        for index in updated.indices {
            let file = directory.appendingPathComponent(updated[index].fileName)
            let size = disk.sizes[file.standardizedFileURL.path] ?? 0
            let poster = disk.sizes[directory.appendingPathComponent(updated[index].posterName).standardizedFileURL.path] ?? 0
            if poster > 0 { posters.insert(updated[index].id) }
            updated[index].bytes = size + poster + (repairBytes[MediaRepairStore.stem(file)] ?? 0)
            if size > 0 { updated[index].fileState = .ready }
            else if updated[index].fileState == .ready { updated[index].fileState = .pending }
        }
        updated.removeAll { omittedIDs.contains($0.id) && $0.bytes == 0 }
        if records != updated { records = updated }
        if posterIDs != posters { posterIDs = posters }
        diskBytes = disk.totalBytes
        indexBytes = disk.sizes[directory.appendingPathComponent("index.json").standardizedFileURL.path] ?? 0
        repairFamilyBytes = repairBytes
        diskUsageKnown = true
    }

    private func refreshFileSize(_ id: Int) async {
        guard acceptsBinding(bindingID), let directory, let record = recordsByID[id] else { return }
        let scope = bindingID
        let file = directory.appendingPathComponent(record.fileName)
        let poster = directory.appendingPathComponent(record.posterName)
        let job = files.enqueue({
            try (OfflineFileStore.sizeOrAbsent(file), OfflineFileStore.sizeOrAbsent(poster))
        }, completed: { [weak self] result in
            guard let self, self.acceptsBinding(scope), let index = self.recordPositions[id] else { return }
            guard case .success(let sizes) = result else { self.diskUsageKnown = false; return }
            let prior = self.records[index].bytes
            let size = sizes.0 + sizes.1 + (self.repairFamilyBytes[MediaRepairStore.stem(file)] ?? 0)
            if size != prior { self.records[index].bytes = size }
            if sizes.1 > 0 {
                if !self.posterIDs.contains(id) { self.posterIDs.insert(id) }
            } else if self.posterIDs.contains(id) {
                self.posterIDs.remove(id)
            }
            self.diskBytes += size - prior
        })
        _ = await job.result
    }

    private func discardTemporary(_ url: URL) {
        files.enqueue { try? FileManager.default.removeItem(at: url) }
    }

    @discardableResult private func schedulePersist(force: Bool = false) -> Task<Int64, Error>? {
        guard acceptsBinding(bindingID), healthy, !loading, !cleaning, let directory, let accountID else { return nil }
        let stamp = Date()
        guard force || stamp.timeIntervalSince(lastPersisted) > 2 else { return nil }
        lastPersisted = stamp
        let scope = bindingID
        let manifest = OfflineManifest(accountID: accountID, records: records, omittedIDs: omittedIDs, lastScan: lastScan)
        // Capture before returning to the caller. Even a synchronous UI
        // update followed by a rebind is ordered before reopening its index.
        return files.enqueue({
            try OfflineFileStore.persist(manifest, in: directory)
        }, completed: { [weak self] result in
            guard let self, self.acceptsBinding(scope) else { return }
            if case .success(let size) = result { self.applyIndexSize(size) }
            else if self.lastPersisted == stamp { self.lastPersisted = .distantPast }
        })
    }

    private func persist(force: Bool = false) async throws {
        if let job = schedulePersist(force: force) { _ = try await job.value }
    }

    private func applyIndexSize(_ size: Int64) {
        diskBytes += size - indexBytes
        indexBytes = size
    }
}

struct OfflineCollectionContentState: Equatable {
    let bindingID: UUID
    let mediaURL: URL?
    let posterURL: URL?
    let downloadState: OfflineLibrary.CollectionDownloadState?

    func displayItem(_ item: MediaItem) -> MediaItem {
        guard let mediaURL else { return item }
        var local = item
        local.offlineMediaURL = mediaURL
        if let posterURL { local.offlinePosterURL = posterURL }
        local.collectionLocalPlayback = true
        return local
    }
}

/// A short lived, per-work subscription. Global byte progress is observed only
/// by the work currently downloading; all other work projections stay quiet.
@MainActor final class OfflineCollectionContentProjection: ObservableObject {
    let workID: Int
    let owner: Int?
    @Published private(set) var state: OfflineCollectionContentState

    private let library: OfflineLibrary
    private var changes: AnyCancellable?
    private var progressChange: AnyCancellable?
    private var refreshTask: Task<Void, Never>?

    init(workID: Int, owner: Int?, library: OfflineLibrary = .shared) {
        self.workID = workID
        self.owner = owner
        self.library = library
        state = library.collectionContentState(workID, owner: owner)

        let sources: [AnyPublisher<Void, Never>] = [
            library.$bindingID.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            library.$accountID.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            library.$loading.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            library.$records.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            library.$posterIDs.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            library.$currentID.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            library.$busy.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            library.$pausedTaskID.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            library.$pausedByUser.dropFirst().map { _ in () }.eraseToAnyPublisher()
        ]
        changes = Publishers.MergeMany(sources).sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleRefresh() }
        }
        updateProgressSubscription()
    }

    private func updateProgressSubscription() {
        guard library.currentID == workID else { progressChange = nil; return }
        guard progressChange == nil else { return }
        progressChange = library.$progress.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleRefresh() }
        }
    }

    private func scheduleRefresh() {
        guard refreshTask == nil else { return }
        refreshTask = Task { @MainActor [weak self] in
            // OfflineLibrary publishes before its recordsByID didSet commits.
            await Task.yield()
            guard let self else { return }
            self.refreshTask = nil
            self.updateProgressSubscription()
            let next = self.library.collectionContentState(self.workID, owner: self.owner)
            if next != self.state { self.state = next }
        }
    }
}


/// A requested item has a separate lookup from a complete collection inventory.
/// Validation runs after every suspension before returning data to the download job.
@MainActor enum OfflineCollectionItemResolver {
    enum Resolution {
        case notSaved
        case saved(MediaItem, Set<Int>)
    }

    static func resolve(id: Int, membership: (Int) async throws -> Set<Int>,
                        media: (Int) async throws -> MediaItem?, validate: () throws -> Void) async throws -> Resolution {
        try validate()
        let folders: Set<Int>
        do { folders = try await membership(id) }
        catch { try validate(); throw error }
        try validate()
        guard !folders.isEmpty else { return .notSaved }
        let item: MediaItem?
        do { item = try await media(id) }
        catch { try validate(); throw error }
        try validate()
        guard let item, item.id == id, item.id > 0, item.isSupported else { throw ClientError.invalidResponse }
        return .saved(item, folders)
    }
}
