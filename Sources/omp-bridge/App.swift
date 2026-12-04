import Foundation

enum BridgeError: Error, LocalizedError {
    case badRequest(String)
    case notFound(String)
    case conflict(String)

    var errorDescription: String? {
        switch self {
        case .badRequest(let message), .notFound(let message), .conflict(let message):
            return message
        }
    }
}

actor App {
    let config: Config
    let hub: Hub
    let store: SessionStore
    let quietRegistry: QuietRegistry
    let authFlow: AuthFlow
    let updateService: UpdateService

    private var sessions: [String: OmpSession] = [:]
    private let journal: TurnJournal
    private var lastSummaries: [String: SessionSummary] = [:]
    private var sweeps = 0
    /// Sweeps run once a second, so this is hourly: how often forgotten conversations' marks are
    /// pruned and the sightings that kept the others alive are written down.
    private static let marksPruneInterval = 3600
    private var version = "unknown"
    private var interruptedBySession: [String: Interruption] = [:]
    private var ownedTranscriptsBySession: [String: Set<String>] = [:]
    private let discoveryCache = DiscoveryCache()
    private var lastStoredAt: [String: Date] = [:]
    /// A model-written title lands without moving `updatedAt`, so the store has to be told about
    /// the name as well as the clock or the new title would live only until the next restart.
    private var lastStoredTitle: [String: String] = [:]
    /// The chapters' count and the turn the title was last looked at, for the same reason: both
    /// change without moving `updatedAt`.
    private var lastStoredChapters: [String: String] = [:]
    /// The schedules this machine keeps, made once the sessions are back.
    private(set) var scheduler: Scheduler?

    init(config: Config) {
        self.config = config
        self.hub = Hub()
        self.store = SessionStore(path: config.storePath)
        self.quietRegistry = QuietRegistry()
        self.authFlow = AuthFlow(config: config)
        self.updateService = UpdateService(
            stateDirectory: URL(fileURLWithPath: config.stateDir),
            sourceOverride: config.srcPath)
        self.journal = TurnJournal(path: config.stateDir + "/turns.json")
        self.version = "unknown"
    }

    func prepare() async {
        if let source = config.srcPath {
            let described = Shell.run("git", ["describe", "--tags", "--always", "--dirty"], cwd: source)
            if !described.isEmpty { version = described.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        await restorePersistedSessions()
        await recoverInterruptedTurns()
        await startScheduler()
        Task { [weak self] in await self?.backfillTitles() }
    }

    /// Chats that ran before anything could name them keep the slice of first prompt they were
    /// born with, and nothing about opening one would ever change that — so the recent ones are
    /// named once, in the background. The flags persist, so this walks a shrinking list and then
    /// has nothing left to do.
    ///
    /// One at a time, and neighbours by engine: a machine serving local models one at a time would
    /// otherwise load and unload the same weights down the whole list.
    private func backfillTitles() async {
        let floor = Date().addingTimeInterval(-Self.titleBackfillWindow)
        var candidates: [(updatedAt: Date, model: String, session: OmpSession)] = []
        for (_, session) in sessions {
            let updatedAt = await session.updatedDate()
            guard updatedAt > floor else { continue }
            candidates.append((updatedAt, await session.modelName(), session))
        }
        let recent = candidates.sorted { $0.updatedAt > $1.updatedAt }
            .prefix(Self.titleBackfillLimit)
        for entry in recent.sorted(by: { $0.model < $1.model }) {
            await entry.session.autoTitleNow()
        }
    }

    private static let titleBackfillLimit = 25
    private static let titleBackfillWindow: TimeInterval = 14 * 24 * 60 * 60

    // MARK: sessions

    func createSession(
        title: String?, directory: String?, model: String?, effort: String?
    ) -> OmpSession {
        let dir = directory.map { NSString(string: $0).expandingTildeInPath } ?? config.workdir
        var isDirectory: ObjCBool = false
        let resolved =
            FileManager.default.fileExists(atPath: dir, isDirectory: &isDirectory)
            && isDirectory.boolValue ? dir : config.workdir
        let session = OmpSession(
            title: title.flatMap { $0.isEmpty ? nil : $0 } ?? "New chat",
            directory: resolved,
            model: model.flatMap { $0.isEmpty ? nil : $0 } ?? config.defaultModel ?? "",
            effort: effort ?? config.defaultEffort,
            config: config, hub: hub, quietRegistry: quietRegistry, journal: journal)
        sessions[session.id] = session
        return session
    }

    /// Writes a chat made from a client to the store at once rather than on the next sweep, so a
    /// bridge that stops in the seconds before its first prompt still knows the chat afterwards.
    func persistNewSession(_ session: OmpSession) async {
        await store.upsert(await record(for: session))
        await store.flush()
    }

    func liveSession(id: String) -> OmpSession? { sessions[id] }

    func liveSessionIDs() -> [String] { Array(sessions.keys) }

    func knowsSession(id: String) -> Bool { sessions[id] != nil }

    func adoptDiscovered(id wanted: String) async -> OmpSession? {
        if let live = await sessionOwning(transcriptID: wanted) { return live }
        let claimedFiles = await claimedFiles()
        let hidden = await store.hiddenList()
        let found = Discovery.scan(
            root: config.ompSessionsRoot, hidden: hidden, claimedFiles: claimedFiles,
            cache: discoveryCache)
        let match = found.first(where: { $0.ompSessionID == wanted })
        guard let match, match.directory.map({ !Discovery.isJunkDirectory($0) }) ?? true else {
            return nil
        }
        return await adopt(file: match.file, ompID: match.ompSessionID)
    }

    /// The live session that already answers for this bridge id, omp session id, or transcript
    /// file, if any. Adoption MUST consult this first: the App actor is reentrant, and a client
    /// opening a chat fires several requests at once — without the lookup each one adopts the same
    /// transcript under a fresh UUID and the list grows a twin.
    private func sessionOwning(transcriptID: String? = nil, file: String? = nil) async -> OmpSession? {
        if let transcriptID {
            if let live = sessions[transcriptID] { return live }
            for (id, owned) in ownedTranscriptsBySession where owned.contains(transcriptID) {
                if let live = sessions[id] { return live }
            }
            for (_, session) in sessions where await session.currentOmpSessionID() == transcriptID {
                return session
            }
        }
        if let file {
            for (_, session) in sessions where await session.sessionFile() == file {
                return session
            }
        }
        return nil
    }

    private var adoptionsInFlight: [String: Task<OmpSession, Never>] = [:]

    func adopt(file: String, ompID: String?) async -> OmpSession {
        if let existing = await sessionOwning(transcriptID: ompID, file: file) { return existing }
        if let inFlight = adoptionsInFlight[file] { return await inFlight.value }
        let task = Task { [config, hub, quietRegistry, journal] in
            let adopted = TranscriptLoader.load(sessionFile: file)
            let session = OmpSession(
                title: adopted.title ?? OmpSession.derivedTitle(from: adopted.firstUserText ?? "Session"),
                directory: adopted.cwd ?? config.workdir,
                model: config.defaultModel ?? "",
                effort: config.defaultEffort,
                ompSessionFile: file, config: config, hub: hub, quietRegistry: quietRegistry,
                journal: journal)
            await session.adoptExternally(loaded: adopted, ompID: ompID)
            return session
        }
        adoptionsInFlight[file] = task
        let session = await task.value
        adoptionsInFlight.removeValue(forKey: file)
        if let existing = await sessionOwning(transcriptID: ompID, file: file) { return existing }
        sessions[session.id] = session
        ownedTranscriptsBySession[session.id] = Set(await session.ownedTranscriptIDs())
        await store.upsert(await record(for: session))
        return session
    }

    /// Records a person's decision about a conversation, dated against the conversation's last
    /// movement as this bridge last listed it. The change reaches connected clients as the
    /// ordinary list upsert the next sweep finds, not through a publish of its own.
    func applyMarks(id: String, change: MarkChange) async {
        await store.applyMarks(id, change, updatedAt: lastSummaries[id]?.updatedAt)
    }

    func deleteSession(id: String) async {
        if let session = sessions.removeValue(forKey: id) {
            await session.shutdown()
            await session.discardQueue()
            ownedTranscriptsBySession.removeValue(forKey: id)
            _ = await store.remove(id)
        } else {
            _ = await store.remove(id)
        }
        await store.forgetMarks(id)
        lastSummaries.removeValue(forKey: id)
        lastStoredAt.removeValue(forKey: id)
        lastStoredTitle.removeValue(forKey: id)
        lastStoredChapters.removeValue(forKey: id)
        await hub.publish(.listRemove(id: id))
    }

    func forkSession(id: String) async throws -> OmpSession {
        guard let source = sessions[id] else { throw BridgeError.notFound("not found") }
        let forkDirectory = config.stateDir + "/forks"
        try? FileManager.default.createDirectory(atPath: forkDirectory, withIntermediateDirectories: true)
        let copyPath = forkDirectory + "/\(UUID().uuidString).jsonl"
        let sourceFile = await source.sessionFile()
        if let file = sourceFile, FileManager.default.fileExists(atPath: file) {
            try? FileManager.default.copyItem(atPath: file, toPath: copyPath)
        }
        let forkTitle = (await source.titleText()) + " (fork)"
        let session = OmpSession(
            title: forkTitle,
            directory: await source.directoryPath(),
            model: await source.modelName(),
            effort: await source.effortLevel(),
            ompSessionFile: FileManager.default.fileExists(atPath: copyPath) ? copyPath : nil,
            config: config, hub: hub, quietRegistry: quietRegistry, journal: journal, forkedAt: Date())
        if FileManager.default.fileExists(atPath: copyPath) {
            let loaded = TranscriptLoader.load(sessionFile: copyPath)
            await session.adoptExternally(loaded: loaded, ompID: nil)
        }
        let carried = await source.chapterRecord()
        if let chapters = carried.chapters {
            await session.restoreChapters(
                ChapterBook.forked(chapters, title: forkTitle), revision: carried.revision ?? 1,
                titledAtTurn: carried.titledAtTurn)
        }
        sessions[session.id] = session
        return session
    }

    // MARK: listing / observer

    func currentSummaries() async -> [String: SessionSummary] {
        var byID: [String: SessionSummary] = [:]
        for (_, session) in sessions {
            byID[session.id] = await session.summarySnapshot()
        }
        let claimedFiles = await claimedFiles()
        let hidden = await hiddenIDs()
        let discovered = Discovery.scan(
            root: config.ompSessionsRoot, hidden: hidden, claimedFiles: claimedFiles,
            cache: discoveryCache)
        let claimedIDs = Set(ownedTranscriptsBySession.values.flatMap { $0 })
        for item in discovered where !claimedIDs.contains(item.ompSessionID) {
            byID[item.ompSessionID] = SessionSummary(
                id: item.ompSessionID, title: item.title, directory: item.directory,
                model: item.model ?? "", effort: item.effort ?? "",
                createdAt: item.createdAt, updatedAt: item.updatedAt)
        }
        let stamped = await store.stampingMarks(Array(byID.values))
        return Dictionary(uniqueKeysWithValues: stamped.map { ($0.id, $0) })
    }

    private func claimedFiles() async -> Set<String> {
        var files = Set<String>()
        for (_, session) in sessions {
            if let file = await session.sessionFile() { files.insert(file) }
        }
        return files
    }

    private func hiddenIDs() async -> [String] {
        await store.hiddenList()
    }

    func runObserver() async {
        while !Task.isCancelled {
            await sweep()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Clears a conversation and hides the transcript it leaves behind, which would otherwise be
    /// listed as a chat of its own the moment the conversation stopped owning it.
    func clear(_ session: OmpSession) async throws {
        guard let retired = try await session.clear(),
            retired != (await session.currentOmpSessionID())
        else { return }
        await store.hide(retired)
    }

    func runReaper() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(60))
            await reapIdleEngines()
        }
    }

    /// Lets go of engines nobody is using: each one idle past ``Config/processTTL``, and the
    /// longest-idle ones past ``Config/processPool`` whatever their keep, as claude-bridge keeps
    /// its CLIs. Before this an engine stayed for the life of the bridge once its chat had been
    /// used, a few hundred megabytes for every chat touched since the last restart.
    func reapIdleEngines(now: Date = Date()) async {
        var idle: [(session: OmpSession, since: Date)] = []
        for (_, session) in sessions {
            if let since = await session.idleEngineSince() { idle.append((session, since)) }
        }
        idle.sort { $0.since < $1.since }
        for (index, entry) in idle.enumerated() {
            let overKeep = now.timeIntervalSince(entry.since) > config.processTTL
            let overPool = idle.count - index > config.processPool
            guard overKeep || overPool else { continue }
            _ = await entry.session.releaseIdleEngine(quietSince: entry.since)
        }
    }

    private func sweep() async {
        let current = await currentSummaries()
        for (id, summary) in current where lastSummaries[id] != summary {
            await hub.publish(.listUpsert(summary))
        }
        for id in lastSummaries.keys where current[id] == nil {
            await hub.publish(.listRemove(id: id))
        }
        lastSummaries = current
        sweeps += 1
        if sweeps % Self.marksPruneInterval == 0 {
            await store.pruneMarks(listed: Set(current.keys))
        }
        for (_, session) in sessions {
            await session.healIfStale()
            await session.refreshFromTranscriptIfIdle()
            ownedTranscriptsBySession[session.id] = Set(await session.ownedTranscriptIDs())
            let updatedAt = await session.updatedDate()
            let title = await session.titleText()
            let chapters = await session.chapterRecord()
            let chapterMark = "\(chapters.revision ?? 0):\(chapters.titledAtTurn ?? 0)"
            guard lastStoredAt[session.id] != updatedAt || lastStoredTitle[session.id] != title
                || lastStoredChapters[session.id] != chapterMark
            else { continue }
            lastStoredAt[session.id] = updatedAt
            lastStoredTitle[session.id] = title
            lastStoredChapters[session.id] = chapterMark
            await store.upsert(await record(for: session))
        }
    }

    private func ownedTranscriptIDs(for session: OmpSession) -> [String]? {
        guard let ids = ownedTranscriptsBySession[session.id], !ids.isEmpty else { return nil }
        return ids.sorted()
    }

    private func record(for session: OmpSession) async -> SessionRecord {
        SessionRecord(
            id: session.id,
            title: await session.titleText(),
            directory: await session.directoryPath(),
            model: await session.modelName(),
            effort: await session.effortLevel(),
            createdAt: await session.createdDate(),
            updatedAt: await session.updatedDate(),
            ompSessionID: await session.currentOmpSessionID(),
            ompSessionFile: await session.sessionFile(),
            customTitle: await session.customTitleValue(),
            titledByModel: await session.autoTitledValue(),
            turns: await session.turnsSnapshot(),
            totalCostUSD: await session.spendTotalsSnapshot().costUSD,
            totalTokens: await session.spendTotalsSnapshot().tokens,
            lastCostUSD: await session.turnsSnapshot().last?.costUSD,
            lastTokens: await session.turnsSnapshot().last?.tokens.total,
            interruption: interruptedBySession[session.id],
            autoResume: nil,
            ownedTranscriptIDs: ownedTranscriptIDs(for: session),
            forkedAt: session.forkedAt,
            scheduleID: await session.scheduleID,
            chapters: await session.chapterRecord().chapters,
            chaptersRevision: await session.chapterRecord().revision,
            titledAtTurn: await session.chapterRecord().titledAtTurn)
    }

    func flushAll() async {
        for (_, session) in sessions {
            await store.upsert(await record(for: session))
        }
        await store.flush()
    }

    // MARK: interruptions
    /// Restores the store, keeping exactly one session per transcript file: earlier builds could
    /// adopt the same transcript twice under different UUIDs, and a store carrying such twins would
    /// re-grow the doubled row on every launch. The newest record wins; the losers are removed for
    /// good, not hidden, so the survivor keeps answering for the transcript.
    ///
    /// A chat that has no transcript yet is restored empty. oh-my-pi writes the file only once the
    /// first prompt reaches it, so skipping such a record answered 404 to the client that had just
    /// made the chat whenever the bridge restarted before that prompt, and every send after it
    /// failed with "not found". A record whose transcript existed and is gone stays dropped.
    private func restorePersistedSessions() async {
        var ownerByFile: [String: SessionRecord] = [:]
        var twins: [SessionRecord] = []
        for record in await store.allRecords().sorted(by: { $0.updatedAt > $1.updatedAt }) {
            guard let file = record.ompSessionFile else { continue }
            if ownerByFile[file] == nil {
                ownerByFile[file] = record
            } else {
                twins.append(record)
            }
        }
        for twin in twins {
            _ = await store.removeWithoutHiding(twin.id)
        }
        for record in await store.allRecords() {
            guard sessions[record.id] == nil else { continue }
            if let file = record.ompSessionFile, !FileManager.default.fileExists(atPath: file) {
                continue
            }
            let session = OmpSession(
                id: record.id, title: record.title,
                directory: record.directory ?? config.workdir,
                model: record.model, effort: record.effort, ompSessionFile: record.ompSessionFile,
                config: config, hub: hub, quietRegistry: quietRegistry, journal: journal,
                restoredDates: (record.createdAt, record.updatedAt), forkedAt: record.forkedAt,
                namedByHand: record.customTitle ?? false,
                namedByModel: record.titledByModel ?? false)
            if let file = record.ompSessionFile {
                await session.adoptExternally(
                    loaded: TranscriptLoader.load(sessionFile: file), ompID: record.ompSessionID)
            }
            await session.setScheduleID(record.scheduleID)
            if record.chapters != nil || record.chaptersRevision != nil || record.titledAtTurn != nil {
                await session.restoreChapters(
                    record.chapters ?? [], revision: record.chaptersRevision ?? 0,
                    titledAtTurn: record.titledAtTurn)
            }
            sessions[record.id] = session
            ownedTranscriptsBySession[record.id] = Set(await session.ownedTranscriptIDs())
            await session.announceRestoredQueue()
        }
    }

    private func recoverInterruptedTurns() async {
        for entry in await journal.interruptedEntries() {
            var progress = InterruptionProgress()
            if let file = entry.ompSessionFile {
                let loaded = TranscriptLoader.load(sessionFile: file)
                let duringTurn = loaded.messages.filter { $0.createdAt >= entry.startedAt }
                let toolParts = duringTurn.flatMap { message in
                    message.parts.compactMap { part -> ToolCall? in
                        if case .tool(let call) = part { return call }
                        return nil
                    }
                }
                progress.toolCount = toolParts.count
                progress.lastTool = toolParts.last?.name
                progress.partialAnswer = duringTurn.last(where: { $0.role == .assistant })
                    .flatMap { message in
                        message.parts.compactMap { part -> String? in
                            if case .text(let text) = part { return text }
                            return nil
                        }.first
                    }
                    .map { String($0.prefix(400)) }
            }
            let interruption = Interruption(
                turnID: entry.turnID, prompt: entry.prompt, startedAt: entry.startedAt,
                detectedAt: Date(), ompSessionFile: entry.ompSessionFile, progress: progress,
                queued: [], resumedAt: nil)
            interruptedBySession[entry.sessionID] = interruption
            let owner: OmpSession?
            if let existing = sessions[entry.sessionID] {
                owner = existing
            } else if let file = entry.ompSessionFile, FileManager.default.fileExists(atPath: file) {
                owner = await adopt(file: file, ompID: nil)
            } else {
                owner = nil
            }
            if let owner {
                await owner.settleOwnTurn()
                await owner.markInterrupted(toolCount: progress.toolCount, endedAt: interruption.detectedAt)
            }
            await journal.clear(entry.sessionID)
            await hub.publish(.session(id: entry.sessionID, event: .interrupted(interruption)))
        }
    }

    func interruption(for id: String) -> Interruption? {
        interruptedBySession[id]
    }

    func dismissInterruption(id: String) async -> Bool {
        guard interruptedBySession[id] != nil else { return false }
        interruptedBySession.removeValue(forKey: id)
        await hub.publish(.session(id: id, event: .interrupted(nil)))
        return true
    }

    func resumeInterrupted(id: String) async throws {
        guard let interruption = interruptedBySession[id] else {
            throw BridgeError.conflict("Nothing interrupted to pick back up")
        }
        guard !interruption.isResumed else {
            throw BridgeError.conflict("This interrupted turn was already picked back up")
        }
        guard let session = sessions[id] else {
            throw BridgeError.notFound("not found")
        }
        interruptedBySession[id]?.resumedAt = Date()
        let continuation =
            "The previous turn was cut off before it finished. Here is what was asked; pick up where it left off:\n\n\(interruption.prompt)"
        _ = try await session.send(text: continuation, displayText: continuation, model: nil, effort: nil)
        interruptedBySession.removeValue(forKey: id)
        await hub.publish(.session(id: id, event: .interrupted(nil)))
    }

    // MARK: status / hub plumbing

    func statusPayload() async -> BridgeStatus {
        BridgeStatus(
            agent: "omp", model: config.defaultModel ?? "", version: version,
            authenticated: await authFlow.isAuthenticatedCached(), proto: 2,
            epoch: hub.epoch, turnWait: 2, marks: 1, queue: 1)
    }

    func hubEpoch() -> String { hub.epoch }

    func oldestReplayableSeqValue() async -> UInt64 {
        await hub.oldestReplayableSeq
    }

    func hubAttachment(sinceEpoch: String?, sinceSeq: UInt64?) async -> Hub.Attachment {
        await hub.attach(sinceEpoch: sinceEpoch, sinceSeq: sinceSeq)
    }

    func detachHub(id: UUID) async {
        await hub.detach(id)
    }

    func updateStatus(refreshing: Bool, fetchingNow: Bool = false) async -> UpdateStatus {
        await updateService.status(refreshing: refreshing, fetchingNow: fetchingNow)
    }

    func startUpdate() async -> (accepted: Bool, status: UpdateStatus) {
        await updateService.start()
    }

    func restartUpdate() async -> (accepted: Bool, status: UpdateStatus) {
        await updateService.restart()
    }

    func runHeartbeats() async {
        await hub.runHeartbeats()
    }

    private var cachedModels: (fetchedAt: Date, catalogStamp: Date?, models: [JSONValue])?
    private var failedModelsAt: Date?
    private var modelFetchTask: Task<[JSONValue], Never>?
    private var modelScratchProcess: OmpProcess?
    private var modelScratchCatalogStamp: Date?

    func modelCatalog() async -> [JSONValue] {
        if let cached = cachedModels, Date().timeIntervalSince(cached.fetchedAt) < 300,
            !CatalogFreshness.isStale(seen: cached.catalogStamp, current: CatalogFreshness.changedAt())
        {
            return cached.models
        }
        if let failedAt = failedModelsAt, Date().timeIntervalSince(failedAt) < 60 {
            return cachedModels?.models ?? []
        }
        if let inFlight = modelFetchTask { return await inFlight.value }
        let task = Task { await self.fetchModelCatalog() }
        modelFetchTask = task
        let models = await task.value
        modelFetchTask = nil
        return models
    }

    private func fetchModelCatalog() async -> [JSONValue] {
        await retireScratchOnStaleCatalog()
        let process: OmpProcess
        if let existing = await modelScratchRunning() {
            process = existing
        } else {
            let created = OmpProcess(ompBin: config.ompBin, directory: config.workdir) { _ in }
            let catalogStamp = CatalogFreshness.changedAt()
            do {
                try await created.start()
            } catch {
                FileHandle.standardError.write(Data("models: scratch start failed: \(error)\n".utf8))
                failedModelsAt = Date()
                return []
            }
            process = await adoptScratch(created, catalogStamp: catalogStamp)
        }
        let listedStamp = modelScratchCatalogStamp
        let response = await process.request("get_available_models", timeout: 120)
        guard response.success, let list = response.data?["models"]?.arrayValue else {
            FileHandle.standardError.write(Data("models: request failed: \(response.error ?? "unknown")\n".utf8))
            failedModelsAt = Date()
            await process.stop()
            if modelScratchProcess === process { modelScratchProcess = nil }
            return []
        }
        let models = list.compactMap { entry -> JSONValue? in
            guard let id = entry["id"]?.stringValue else { return nil }
            var model: [String: JSONValue] = [
                "id": .string(id),
                "name": .string(entry["name"]?.stringValue ?? id),
                "provider": .string(
                    entry["provider"]?.stringValue
                        ?? id.split(separator: "/").first.map(String.init) ?? ""),
            ]
            let efforts = entry["thinking"]?["efforts"]?.arrayValue?.compactMap(\.stringValue) ?? []
            if !efforts.isEmpty {
                model["variants"] = .array(efforts.map { JSONValue.string($0) })
            }
            // A client sizes the context ring against the limit the server's catalog states;
            // without it the name guess on the client can read a million-token model as two
            // hundred thousand and call a compaction due long before it is.
            if let window = entry["contextWindow"]?.intValue, window > 0 {
                model["contextWindow"] = JSONValue.number(Double(window))
            }
            if let tokens = entry["maxTokens"]?.intValue, tokens > 0 {
                model["maxTokens"] = JSONValue.number(Double(tokens))
            }
            return .object(model)
        }
        failedModelsAt = nil
        cachedModels = (Date(), listedStamp, models)
        return models
    }
    private var cachedCommands: [String: (fetchedAt: Date, commands: [AgentCommandDTO])] = [:]
    private var commandFetchTasks: [String: Task<[AgentCommandDTO], Never>] = [:]

    /// The machine's slash catalog for a directory no chat is open in — a quick ask, or a
    /// composer before its first turn. A live session already standing in that directory has
    /// heard the catalog and answers for free; otherwise the scratch process that serves the
    /// model catalog is asked, or a short-lived one is stood up in the directory itself, since
    /// project skills and command files belong to the tree omp was started in. The answer is
    /// kept a few minutes per directory so a keystroke never waits on a process launch twice.
    func commandCatalog(directory: String?) async -> [AgentCommandDTO] {
        let wanted = directory ?? config.workdir
        for live in sessions.values where await live.directory == wanted {
            let known = await live.commandCatalog()
            guard !known.isEmpty else { continue }
            cachedCommands[wanted] = (Date(), known)
            return known
        }
        if let cached = cachedCommands[wanted], Date().timeIntervalSince(cached.fetchedAt) < 300 {
            return cached.commands
        }
        if let inFlight = commandFetchTasks[wanted] { return await inFlight.value }
        let task = Task { await self.fetchCommandCatalog(in: wanted) }
        commandFetchTasks[wanted] = task
        let commands = await task.value
        commandFetchTasks[wanted] = nil
        return commands
    }

    private func fetchCommandCatalog(in directory: String) async -> [AgentCommandDTO] {
        let owned = directory != config.workdir
        let process: OmpProcess
        if !owned, let existing = await modelScratchRunning() {
            process = existing
        } else {
            let created = OmpProcess(ompBin: config.ompBin, directory: directory) { _ in }
            let catalogStamp = CatalogFreshness.changedAt()
            do {
                try await created.start()
            } catch {
                FileHandle.standardError.write(
                    Data("commands: scratch start failed: \(error)\n".utf8))
                return cachedCommands[directory]?.commands ?? []
            }
            process = owned ? created : await adoptScratch(created, catalogStamp: catalogStamp)
        }
        let response = await process.request("get_available_commands", timeout: 60)
        if owned { await process.stop() }
        guard response.success, let list = response.data?["commands"]?.arrayValue else {
            FileHandle.standardError.write(
                Data("commands: request failed: \(response.error ?? "unknown")\n".utf8))
            if !owned {
                await process.stop()
                if modelScratchProcess === process { modelScratchProcess = nil }
            }
            return cachedCommands[directory]?.commands ?? []
        }
        let commands = CommandCatalog.parse(list)
        cachedCommands[directory] = (Date(), commands)
        return commands
    }

    /// The scratch engine the machine keeps, given one just started for it: the catalog of models
    /// and the catalog of commands start one independently, and whichever lands second while the
    /// other's start was awaited stops its own rather than leaving an engine nobody holds.
    private func adoptScratch(_ created: OmpProcess, catalogStamp: Date?) async -> OmpProcess {
        if let existing = await modelScratchRunning() {
            await created.stop()
            return existing
        }
        modelScratchProcess = created
        modelScratchCatalogStamp = catalogStamp
        return created
    }

    /// The catalog helper read `models.yml` when it started, so a helper older than the file
    /// would list the old catalog for as long as it lives; it is let go and the next listing
    /// stands up a fresh one.
    private func retireScratchOnStaleCatalog() async {
        guard let scratch = modelScratchProcess,
            CatalogFreshness.isStale(seen: modelScratchCatalogStamp, current: CatalogFreshness.changedAt())
        else { return }
        modelScratchProcess = nil
        await scratch.stop()
    }

    private func modelScratchRunning() async -> OmpProcess? {
        guard let existing = modelScratchProcess, await existing.isRunning else {
            modelScratchProcess = nil
            return nil
        }
        return existing
    }

    func shutdown() async {
        await flushAll()
        for (_, session) in sessions {
            await session.shutdown()
        }
        await hub.closeAll()
    }
}

extension App: ScheduleHost {
    /// The schedules come back after the sessions do, so a catch-up run finds the conversation it
    /// keeps; a quiet run's conversation is marked read on this machine's clock.
    func startScheduler() async {
        let scheduler = Scheduler(
            url: URL(fileURLWithPath: config.stateDir).appendingPathComponent("schedules.json"),
            store: self)
        self.scheduler = scheduler
        let hub = self.hub
        await scheduler.observe { Task { await hub.publish(.machine(topic: "schedules")) } }
        TurnEnds.shared.listen { [weak self] id, note in
            await self?.scheduler?.turnEnded(id, note)
            if note.quiet { await self?.markQuietRead(id) }
        }
        await scheduler.start()
    }

    private func markQuietRead(_ id: String) async {
        let now = Date()
        _ = await store.applyMarks(id, MarkChange(read: .seen, at: now), updatedAt: now, now: now)
    }

    func scheduledConversationExists(_ id: String) async -> Bool { sessions[id] != nil }

    func makeScheduledConversation(
        title: String, directory: String?, model: String?, effort: String?, scheduleID: String
    ) async -> String {
        let session = createSession(title: title, directory: directory, model: model, effort: effort)
        await session.setScheduleID(scheduleID)
        await session.rename(title)
        await store.upsert(await record(for: session))
        return session.id
    }

    func sendScheduled(_ id: String, text: String, model: String?, effort: String?, quiet: Bool) async
        -> ScheduledSend
    {
        guard let session = sessions[id] else { return .failed("The conversation is gone.") }
        return await session.sendScheduled(text: text, model: model, effort: effort, quiet: quiet)
    }
}
