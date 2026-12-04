import Foundation

enum OmpVersion {
    static let fallback = "0.22.3"

    static func isVersionRequest(_ arguments: [String]) -> Bool {
        arguments.dropFirst().first.map { $0 == "--version" || $0 == "version" } ?? false
    }

    static func versionLine() -> String { "omp-bridge \(fallback)" }

    static func unknownCommand(_ arguments: [String]) -> String? {
        guard let first = arguments.dropFirst().first, !isVersionRequest(arguments),
            first != "pair"
        else {
            return nil
        }
        return first
    }

    static func describe(source: String?) -> String {
        guard let source,
            let described = Shell.run("git", ["describe", "--tags", "--always", "--dirty"], cwd: source)
                .trimmedOrNil()
        else { return fallback }
        return described
    }

    /// Whether the checkout holds commits the running program was not built from: work committed
    /// straight into the checkout leaves nothing to pull, so the project alone never offered it and
    /// the bridge ran the old build until someone rebuilt by hand. Short hashes of unequal length
    /// name the same commit when one starts with the other.
    static func builtBehind(stamped: String?, checkout: String?) -> Bool {
        guard let stamped, let checkout, !stamped.isEmpty, !checkout.isEmpty else { return false }
        return !(stamped.hasPrefix(checkout) || checkout.hasPrefix(stamped))
    }

    static func commit(source: String?) -> String? {
        guard let source else { return nil }
        return Shell.run("git", ["rev-parse", "--short", "HEAD"], cwd: source).trimmedOrNil()
    }

    static func sourceDirectory() -> String? {
        if let configured = ProcessInfo.processInfo.environment["OMP_SRC"], !configured.isEmpty {
            return isCheckout(configured) ? configured : nil
        }
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            return nil
        }
        var directory = executable.deletingLastPathComponent()
        for _ in 0..<6 {
            if isCheckout(directory.path) { return directory.path }
            let parent = directory.deletingLastPathComponent()
            guard parent.path != directory.path else { break }
            directory = parent
        }
        return nil
    }

    private static func isCheckout(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: "\(path)/Package.swift")
            && FileManager.default.fileExists(atPath: "\(path)/.git")
    }

    struct Stamp: Decodable {
        let version: String
        let commit: String?
        let builtAt: Date?
        let source: String?
    }

    static let running: Stamp? = {
        guard let stamp = onDisk() else { return nil }
        return describesThisBinary(stamp) ? stamp : nil
    }()

    /// The stamp as the installer last wrote it — which, between a build and a restart, describes
    /// the binary waiting on disk rather than the one running.
    static func onDisk() -> Stamp? {
        let environment = ProcessInfo.processInfo.environment
        let directory =
            environment["OMP_STATE_DIR"]
            ?? environment["OMP_STORE"].map {
                URL(fileURLWithPath: $0).deletingLastPathComponent().path
            }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".omp-bridge").path
        return onDisk(in: URL(fileURLWithPath: directory))
    }

    static func onDisk(in directory: URL) -> Stamp? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("build.json"))
        else { return nil }
        return try? JSONCoding.decoder.decode(Stamp.self, from: data)
    }

    private static func describesThisBinary(_ stamp: Stamp) -> Bool {
        let executable = Bundle.main.executableURL?.resolvingSymlinksInPath()
        let modified = executable.flatMap {
            try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date
        }
        return stampDescribes(builtAt: stamp.builtAt, executableModified: modified ?? nil)
    }

    static let stampSlack: TimeInterval = 60

    static func stampDescribes(builtAt: Date?, executableModified: Date?) -> Bool {
        guard let builtAt, let executableModified else { return true }
        return executableModified <= builtAt.addingTimeInterval(stampSlack)
    }
}

enum Shell {
    private final class Output: @unchecked Sendable {
        var data = Data()
    }

    @discardableResult
    static func run(
        _ executable: String, _ arguments: [String], cwd: String? = nil, timeout: TimeInterval = 30
    ) -> String {
        String(
            data: data(executable, arguments, cwd: cwd, timeout: timeout), encoding: .utf8) ?? ""
    }

    static func runCapturingErrors(
        _ executable: String, _ arguments: [String], cwd: String? = nil, timeout: TimeInterval = 30
    ) -> String {
        guard let url = which(executable) else { return "\(executable) is not on the PATH" }
        let process = Process()
        process.executableURL = url
        process.arguments = arguments
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        process.standardOutput = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let launched = try? Spawning.serialized {
            let pipe = Pipe()
            process.standardError = pipe
            try process.runAllowingBusyExecutable()
            return pipe
        }
        guard let pipe = launched else { return "could not run \(executable)" }
        let output = Output()
        let handle = pipe.fileHandleForReading
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            output.data = handle.readDataToEndOfFile()
            finished.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            end(process, finished: finished)
            return "timed out after \(Int(timeout))s"
        }
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return "" }
        return String(data: output.data, encoding: .utf8) ?? ""
    }

    static func data(
        _ executable: String, _ arguments: [String], cwd: String? = nil, timeout: TimeInterval = 30
    ) -> Data {
        guard let url = which(executable) else { return Data() }
        let process = Process()
        process.executableURL = url
        process.arguments = arguments
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        process.standardError = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let launched = try? Spawning.serialized {
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.runAllowingBusyExecutable()
            return pipe
        }
        guard let pipe = launched else { return Data() }
        let output = Output()
        let handle = pipe.fileHandleForReading
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            output.data = handle.readDataToEndOfFile()
            finished.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            end(process, finished: finished)
        } else {
            process.waitUntilExit()
        }
        return output.data
    }

    /// Ends a child that outran its deadline and reaps it: SIGTERM first, SIGKILL for one still
    /// there five seconds later, so the wait that lets Foundation release it is bounded even for a
    /// child that ignores the polite signal.
    private static func end(_ process: Process, finished: DispatchSemaphore) {
        process.terminate()
        if finished.wait(timeout: .now() + 5) == .timedOut, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        process.waitUntilExit()
    }

    static func spawn(_ executable: String, _ arguments: [String], environment: [String: String]) {
        guard let url = which(executable) else { return }
        let process = Process()
        process.executableURL = url
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        var merged = ProcessInfo.processInfo.environment
        for (key, value) in environment { merged[key] = value }
        process.environment = merged
        process.terminationHandler = { $0.releaseFinished() }
        try? process.runAllowingBusyExecutable()
    }

    static func which(_ executable: String) -> URL? {
        if executable.hasPrefix("/") {
            return FileManager.default.isExecutableFile(atPath: executable)
                ? URL(fileURLWithPath: executable) : nil
        }
        let path =
            ProcessInfo.processInfo.environment["PATH"]
            ?? "/usr/local/bin:/usr/bin:/bin"
        for directory in path.split(separator: ":") {
            let candidate = "\(directory)/\(executable)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        return nil
    }
}

extension String {
    func trimmedOrNil() -> String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

enum JSONCoding {
    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
}

enum OmpToolchain {
    static let candidates = [
        "\(NSHomeDirectory())/.local/share/swiftly/bin",
        "/usr/local/swift/usr/bin",
        "/opt/swift/usr/bin",
    ]

    static func resolve() -> String? {
        if let onPath = Shell.which("swift") { return onPath.path }
        for directory in candidates {
            let candidate = "\(directory)/swift"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    static func describe(_ path: String) -> String? {
        guard
            let first = Shell.run(path, ["--version"], timeout: 20)
                .split(separator: "\n").first.map(String.init)?.trimmedOrNil()
        else { return path }
        return "\(first) · \(path)"
    }
}

struct RemoteCheck: Codable, Sendable {
    var checked: Bool
    var ok: Bool
    var at: Date?
    var error: String?
    var ref: String?
}

struct UpdateObstacle: Codable, Sendable {
    var kind: String
    var summary: String
    var items: [String]
    var more: Int

    static let itemLimit = 8

    init(kind: String, summary: String, items: [String] = []) {
        self.kind = kind
        self.summary = summary
        self.items = Array(items.prefix(Self.itemLimit))
        more = max(0, items.count - Self.itemLimit)
    }
}

struct UpdateAutomation: Codable, Sendable {
    var enabled: Bool
    var lastTakenAt: Date?
    var lastTarget: String?
    var nextLookAt: Date?
    var holdingOff: String?
}

struct UpdateStatus: Codable, Sendable {
    var version: String
    var running: String?
    var restartRequired = false
    var builtAt: Date?
    var remote: RemoteCheck?
    var ahead: Int?
    var commit: String?
    var latestVersion: String?
    var latestCommit: String?
    var updateAvailable = false
    var behind: Int?
    var changes: [String] = []
    var canUpdate = false
    var reason: String?
    var manager: String
    var source: String?
    var phase: String
    var startedAt: Date?
    var finishedAt: Date?
    var log: String?
    var obstacle: UpdateObstacle?
    var busy: MachineQuiet?
    var waitingSince: Date?
    var canRestart = false
    var automation: UpdateAutomation?
    var toolchain: String?
    /// The job in flight, or the last one to end, with how it ended.
    var job: UpdateJob?
    /// What the newer build carries, in words a person reads. Only on an answer that consulted
    /// the project.
    var release: UpdateRelease?
}

struct UpdateState: Codable, Sendable {
    var phase: String
    var startedAt: Date?
    var finishedAt: Date?
    var pid: Int32?
    /// The phase a failure happened in, written by the installer beside `failed`.
    var failedIn: String?
    var target: String?
}

struct UpdatePolicy: Codable, Sendable {
    var enabled = false
    var lastTakenAt: Date?
    var lastTarget: String?
    var failedTarget: String?
    var failures = 0
    var retryAfter: Date?

    static let firstBackoff: TimeInterval = 3600
    static let maximumBackoff: TimeInterval = 24 * 3600

    static func key(_ commit: String) -> String {
        commit.contains(".") ? commit : String(commit.prefix(7))
    }

    mutating func noteFailure(target: String, now: Date = Date()) {
        let target = Self.key(target)
        failures = failedTarget == target ? failures + 1 : 1
        failedTarget = target
        let delay = min(
            Self.maximumBackoff, Self.firstBackoff * pow(2, Double(min(failures - 1, 8))))
        retryAfter = now.addingTimeInterval(delay)
    }

    mutating func noteSuccess(target: String?, now: Date = Date()) {
        lastTakenAt = now
        lastTarget = target.map(Self.key)
        failedTarget = nil
        failures = 0
        retryAfter = nil
    }

    func allows(target: String, now: Date = Date()) -> Bool {
        guard failedTarget == Self.key(target), let retryAfter else { return true }
        return now >= retryAfter
    }
}

struct UpdateHooks: Sendable {
    var manager: @Sendable () -> String
    var stamp: @Sendable () -> OmpVersion.Stamp?
    var terminate: @Sendable () -> Void
    var home: String

    static let live = UpdateHooks(
        manager: { UpdateService.serviceManager() }, stamp: { OmpVersion.running },
        terminate: { exit(0) }, home: FileManager.default.homeDirectoryForCurrentUser.path)
}

actor UpdateService {
    private let source: String?
    private let stateDirectory: URL
    private let stateURL: URL
    private let logURL: URL
    private let policyURL: URL
    private let jobURL: URL
    private var policy: UpdatePolicy
    /// The job in flight, or the last one to end. Written through on every change, because the
    /// process that finishes it is not the one that started it.
    private var job: UpdateJob?
    private var releaseCache: (key: String, release: UpdateRelease)?
    private var lastFetch: Date?
    private var cachedRemote: RemoteState?
    private let hooks: UpdateHooks
    private let releaseInstall: ReleaseInstall?
    private var cachedRelease: ReleaseSnapshot?
    private var lookNow = false
    private var waitingSince: Date?
    private var barrier: Task<Void, Never>?
    private var ticker: Task<Void, Never>?

    private var quiet: (@Sendable () async -> MachineQuiet)?
    private var settle: (@Sendable () async -> Void)?

    private struct RemoteState {
        let commit: String
        let describe: String?
        let changes: [String]
        let release: UpdateRelease
        let behind: Int
        let ahead: Int
        let aheadSubjects: [String]
        let ref: String?
        let at: Date
        let fetchFailed: String?
    }

    private var lastRemoteError: String?

    init(
        stateDirectory: URL, sourceOverride: String? = nil, deriveSource: Bool = true,
        hooks: UpdateHooks = .live
    ) {
        let chosen = sourceOverride ?? (deriveSource ? OmpVersion.sourceDirectory() : nil)
        source = chosen
        self.hooks = hooks
        releaseInstall = chosen == nil ? ReleaseInstall.read(stateDirectory: stateDirectory) : nil
        self.stateDirectory = stateDirectory
        stateURL = stateDirectory.appendingPathComponent("update.state.json")
        logURL = stateDirectory.appendingPathComponent("update.log")
        policyURL = stateDirectory.appendingPathComponent("update.policy.json")
        jobURL = stateDirectory.appendingPathComponent("update.job.json")
        try? FileManager.default.createDirectory(
            at: stateDirectory, withIntermediateDirectories: true)
        policy =
            (try? Data(contentsOf: policyURL)).flatMap {
                try? JSONCoding.decoder.decode(UpdatePolicy.self, from: $0)
            } ?? UpdatePolicy()
        job = (try? Data(contentsOf: jobURL)).flatMap {
            try? JSONCoding.decoder.decode(UpdateJob.self, from: $0)
        }
    }

    func attach(
        quiet: @escaping @Sendable () async -> MachineQuiet,
        settle: (@Sendable () async -> Void)? = nil
    ) {
        self.quiet = quiet
        self.settle = settle
    }

    /// - Parameter fetchingNow: somebody pressed Check now, so the project is asked again rather
    ///   than answered from a fetch made inside the last few minutes.
    func status(refreshing: Bool = true, fetchingNow: Bool = false) async -> UpdateStatus {
        if fetchingNow {
            lastFetch = nil
            lookNow = true
        }
        var status = await read(refreshing: refreshing)
        status.automation = automation(
            manager: status.manager, blocked: status.canUpdate ? nil : status.reason,
            owed: status.restartRequired && !status.canRestart)
        if status.phase == "failed", job?.isFinished == false { failJob(nil) }
        status.job = job
        return status
    }

    private func read(refreshing: Bool) async -> UpdateStatus {
        let state = readState()
        let phase = settled(state)
        let checkout = OmpVersion.describe(source: source)
        let manager = hooks.manager()
        let busy = await quiet?() ?? .unknown
        let owed = restartOwed()
        var status = UpdateStatus(
            version: checkout,
            running: hooks.stamp()?.version,
            restartRequired: owed,
            builtAt: hooks.stamp()?.builtAt,
            remote: RemoteCheck(checked: false, ok: false),
            commit: OmpVersion.commit(source: source),
            manager: manager,
            source: source,
            phase: phase,
            startedAt: state?.startedAt,
            finishedAt: state?.finishedAt,
            log: phase == "idle" ? nil : logTail(),
            busy: busy,
            waitingSince: waitingSince,
            canRestart: owed && manager != "manual")
        guard let source else {
            if let releaseInstall {
                return await readRelease(status, install: releaseInstall, refreshing: refreshing)
            }
            status.reason =
                "This bridge was not installed from a git checkout, so it cannot update itself."
            status.obstacle = UpdateObstacle(
                kind: "noCheckout", summary: "There is no checkout on that machine to update from.")
            status.remote = RemoteCheck(
                checked: false, ok: false,
                error: "There is no checkout here to compare against the project.")
            return status
        }
        guard Shell.which("git") != nil else {
            status.reason = "git is needed to update, and it is not on this machine's PATH."
            status.obstacle = UpdateObstacle(
                kind: "noGit", summary: "git is not on that machine's PATH.")
            status.remote = RemoteCheck(
                checked: false, ok: false, error: "git is not on this machine's PATH.")
            return status
        }
        if let toolchain = OmpToolchain.resolve() {
            status.toolchain = OmpToolchain.describe(toolchain)
            if let obstacle = dirt(source) {
                status.reason = obstacle.summary
                status.obstacle = obstacle
            } else {
                status.canUpdate = true
                if manager == "manual" {
                    status.reason =
                        "No service supervises this bridge, so it will rebuild but you will have "
                        + "to start it again yourself."
                }
            }
        } else {
            status.reason =
                "A Swift toolchain is needed to rebuild, and none was found on that machine."
            status.obstacle = UpdateObstacle(
                kind: "noToolchain",
                summary: "No Swift toolchain on that machine, so nothing there can rebuild.",
                items: OmpToolchain.candidates)
        }
        guard refreshing else {
            status.remote = RemoteCheck(
                checked: false, ok: false, error: "This answer did not consult the project.")
            return status
        }
        guard let remote = remoteState() else {
            status.remote = RemoteCheck(
                checked: true, ok: false, at: Date(),
                error: lastRemoteError ?? "The project could not be reached.")
            return status
        }
        status.latestCommit = remote.commit
        status.latestVersion = remote.describe
        status.changes = remote.changes
        status.release = remote.release
        status.behind = remote.behind
        status.ahead = remote.ahead
        status.updateAvailable =
            remote.behind > 0
            || OmpVersion.builtBehind(stamped: hooks.stamp()?.commit, checkout: status.commit)
        status.remote = RemoteCheck(
            checked: true, ok: remote.fetchFailed == nil, at: remote.at,
            error: remote.fetchFailed, ref: remote.ref)
        if remote.ahead > 0 {
            status.canUpdate = false
            let summary =
                "That checkout has \(remote.ahead) commits of its own, so it cannot be "
                + "fast-forwarded onto the project."
            status.reason = summary
            status.obstacle = UpdateObstacle(
                kind: "ahead", summary: summary, items: remote.aheadSubjects)
        }
        return status
    }

    private func readRelease(
        _ base: UpdateStatus, install: ReleaseInstall, refreshing: Bool
    ) async -> UpdateStatus {
        var status = base
        if let obstacle = releaseObstacle() {
            status.reason = obstacle.summary
            status.obstacle = obstacle
        } else {
            status.canUpdate = true
            if status.manager == "manual" {
                status.reason =
                    "No service supervises this bridge, so it will install the new program but "
                    + "you will have to start it again yourself."
            }
        }
        guard refreshing else {
            status.remote = RemoteCheck(
                checked: false, ok: false, error: "This answer did not consult the project.")
            return status
        }
        let feed = ReleaseFeed(install: install, stateDirectory: stateDirectory)
        let force = lookNow
        lookNow = false
        let snapshot = await Task.detached { feed.look(force: force) }.value
        cachedRelease = snapshot
        return Self.applying(snapshot, to: status, running: runningVersion())
    }

    static func applying(
        _ snapshot: ReleaseSnapshot, to base: UpdateStatus, running: String?
    ) -> UpdateStatus {
        var status = base
        guard let latest = snapshot.latest else {
            status.remote = RemoteCheck(
                checked: true, ok: false, at: snapshot.checkedAt,
                error: snapshot.failure ?? "The project could not be reached.")
            return status
        }
        let installed = running.flatMap(ReleaseVersion.init)
        let offered = ReleaseVersion(latest)
        let behind = installed.flatMap { mine in offered.map { mine.isOlder(than: $0) } } ?? false
        let release = UpdateRelease.assemble(
            changelog: snapshot.changelog, running: running, tag: latest, commitsPastTag: 0,
            untaggedSubjects: [], newSubjects: [])
        status.latestVersion = latest
        status.release = release
        status.changes = Array(release.notes.flatMap(\.items).prefix(20))
        status.updateAvailable = behind
        status.remote = RemoteCheck(
            checked: true, ok: snapshot.failure == nil && installed != nil, at: snapshot.checkedAt,
            error: snapshot.failure
                ?? (installed == nil
                    ? "This build is stamped \(running ?? "unknown"), which cannot be ranked "
                        + "against release \(latest)."
                    : nil),
            ref: "releases/latest")
        return status
    }

    private func releaseObstacle() -> UpdateObstacle? {
        switch KeptInstaller(stateDirectory: stateDirectory).verdict() {
        case .missing:
            return UpdateObstacle(
                kind: "noInstaller",
                summary:
                    "The installer that came with this program is not on that machine, so it "
                    + "cannot update itself. Run the install command there once.")
        case .changed:
            return UpdateObstacle(
                kind: "installerChanged",
                summary:
                    "The installer kept on that machine no longer matches its checksum, so it "
                    + "will not be run. Run the install command there once.")
        case .verified:
            break
        }
        if Shell.which("curl") == nil {
            return UpdateObstacle(
                kind: "noCurl", summary: "curl is needed to download an update, and it is not on that machine's PATH.")
        }
        if ReleaseInstall.platform == nil {
            return UpdateObstacle(
                kind: "noPrebuilt", summary: "There is no prebuilt program for that kind of machine.")
        }
        return nil
    }

    private func landedTarget(running: Bool) -> String? {
        if releaseInstall != nil {
            return running
                ? hooks.stamp()?.version : OmpVersion.onDisk(in: stateDirectory)?.version
        }
        return running ? hooks.stamp()?.commit : OmpVersion.commit(source: source)
    }

    private func automation(manager: String, blocked: String?, owed: Bool) -> UpdateAutomation {
        UpdateAutomation(
            enabled: policy.enabled, lastTakenAt: policy.lastTakenAt,
            lastTarget: policy.lastTarget,
            nextLookAt: policy.enabled ? Date().addingTimeInterval(Self.lookEvery) : nil,
            holdingOff: policy.enabled
                ? holdingOff(manager: manager, blocked: blocked, owed: owed) : nil)
    }

    private func holdingOff(manager: String, blocked: String?, owed: Bool) -> String? {
        if manager == "manual" {
            return "Nothing supervises this bridge, so it will not replace itself unattended."
        }
        if owed {
            return "A build is waiting on that machine and nothing there would start it again."
        }
        if let blocked { return blocked }
        guard let failed = policy.failedTarget, let retry = policy.retryAfter, retry > Date() else {
            return nil
        }
        return
            "Held off after \(policy.failures) failed attempts at \(failed). A newer commit, or an "
            + "update taken by hand, clears it."
    }

    private func installerAlive() -> Bool {
        guard let state = readState(), Self.installing.contains(state.phase),
            let pid = state.pid, pid > 0
        else { return false }
        return kill(pid, 0) == 0
    }

    private static let installing: Set<String> = ["running", "building"]

    private func settled(_ state: UpdateState?) -> String {
        guard let state else { return "idle" }
        let unfinished = ["running", "building", "restarting", "waiting"].contains(state.phase)
        guard unfinished else { return terminal(state) }
        if state.phase == "waiting" { return waitingSince == nil ? "failed" : "waiting" }
        if state.phase == "restarting" { return aged(state) ? "succeeded" : state.phase }
        if installerAlive() { return state.phase }
        guard state.pid != nil || aged(state, over: 120) else { return state.phase }
        return "failed"
    }

    private func aged(_ state: UpdateState, over: TimeInterval = 6 * 3600) -> Bool {
        guard let started = state.startedAt else { return true }
        return Date().timeIntervalSince(started) > over
    }

    private func terminal(_ state: UpdateState) -> String {
        guard state.phase == "failed", let built = hooks.stamp()?.builtAt,
            let finished = state.finishedAt, finished < built
        else { return state.phase }
        return "idle"
    }

    func start(automatic: Bool = false) async -> (accepted: Bool, status: UpdateStatus) {
        var current = await status(refreshing: false)
        guard current.canUpdate else { return (false, current) }
        guard !installerAlive(), current.phase != "restarting", current.phase != "waiting" else {
            return (false, current)
        }
        let script: String?
        if let source {
            script = stagedScript(source: source)
            if script == nil {
                current.reason = "install.sh is missing from the checkout, so there is nothing to run."
            }
        } else {
            script = KeptInstaller(stateDirectory: stateDirectory).stage(
                into: stateDirectory.appendingPathComponent("staging"))
            if script == nil {
                current.reason = "The installer kept on that machine is missing or has been changed, so there is nothing safe to run."
            }
        }
        guard let script else { return (false, current) }
        try? Data().write(to: logURL, options: .atomic)
        begin(.update, automatic: automatic, target: cachedRemote?.describe ?? cachedRelease?.latest)
        write(
            UpdateState(phase: "running", startedAt: Date(), finishedAt: nil, pid: nil),
            inheritingInstaller: false)
        detach(script: script, source: source)
        watch()
        lastFetch = nil
        return (true, await status(refreshing: false))
    }

    func restart(anyway: Bool = false) async -> (accepted: Bool, status: UpdateStatus) {
        var current = await status(refreshing: false)
        guard hooks.manager() != "manual" else {
            current.reason =
                "Nothing supervises this bridge, so it would not come back. Start it on that "
                + "machine instead."
            return (false, current)
        }
        let owed = current.restartRequired || current.phase == "restarting"
        guard anyway || owed else {
            current.reason = "This bridge is already running the build in its checkout."
            return (false, current)
        }
        guard barrier == nil else { return (true, current) }
        guard job?.isFinished != false else {
            current.reason = "An update is already under way on that machine."
            return (false, current)
        }
        begin(
            .restart, automatic: false, target: OmpVersion.onDisk()?.version, reloadOnly: !owed)
        beginRestart()
        return (true, await status(refreshing: false))
    }

    func setAutomation(enabled: Bool) async -> UpdateStatus {
        policy.enabled = enabled
        writePolicy()
        return await status(refreshing: true)
    }

    private func detach(script: String, source: String?) {
        var environment = ["OMP_STATE_DIR": stateDirectory.path]
        if let source { environment["OMP_SRC"] = source }
        if source == nil, let releaseInstall {
            environment["OMP_RELEASE_BASE"] = releaseInstall.base.absoluteString
        }
        environment["HOME"] = hooks.home
        if source != nil, let toolchain = OmpToolchain.resolve() {
            environment["OMP_SWIFT"] = toolchain
        }
        Shell.spawn("/bin/bash", [script, "--update", "--managed"], environment: environment)
    }

    func resume() {
        let state = readState()
        switch state?.phase {
        case "restarting", "waiting":
            if !restartsOnly {
                policy.noteSuccess(target: landedTarget(running: true))
                writePolicy()
            }
            write(
                UpdateState(
                    phase: "succeeded", startedAt: state?.startedAt, finishedAt: Date(), pid: nil))
            concludeJob()
        case "running", "building":
            watch()
        case "failed":
            failJob(InstallerLog.failure(in: logTail(lines: 40, characters: 6000)))
        default:
            concludeJob()
        }
    }

    /// The job that was in flight when the last process stopped, judged by the process that came
    /// back: did it come back on the build the job made.
    private func concludeJob() {
        guard var current = job, !current.isFinished else { return }
        let (outcome, reason) = UpdateJob.conclusion(
            of: current, runningBuiltAt: hooks.stamp()?.builtAt ?? Self.executableModified(),
            processStarted: Self.processStarted, restartStillOwed: restartOwed())
        current.finish(outcome, reason: reason, landed: runningVersion())
        job = current
        writeJob()
    }

    private func watch() {
        Task { [weak self] in
            guard let self else { return }
            while true {
                try? await Task.sleep(for: .seconds(2))
                let phase = await self.phaseOnDisk()
                await self.follow(installerPhase: phase)
                if phase == "restarting" {
                    await self.beginRestart()
                    return
                }
                if phase == "failed" {
                    await self.noteFailedAttempt()
                    await self.failJob(nil)
                    return
                }
                if phase == "succeeded" || phase == nil { return }
                if await self.installerAlive() == false {
                    if await self.restartOwed() {
                        await self.beginRestart()
                    } else {
                        await self.markFailed()
                    }
                    return
                }
            }
        }
    }

    private func phaseOnDisk() -> String? { readState()?.phase }

    /// The job's step, moved to wherever the installer says the build has got to.
    ///
    /// Once the download is done the checkout sits on exactly what is being built, so the job's
    /// target is read from it then: the version a client last saw offered can be a push behind the
    /// one the installer's own fetch found.
    private func follow(installerPhase phase: String?) {
        guard let phase, let step = UpdateJob.Step(installerPhase: phase),
            step != .waitForIdle, step != .restart, var current = job, !current.isFinished
        else { return }
        let before = current.step
        current.advance(to: step)
        guard current.step != before else { return }
        if before == .download, current.kind == .update {
            if let source {
                current.target = OmpVersion.describe(source: source)
            } else if let target = readState()?.target {
                current.target = target
            }
        }
        job = current
        writeJob()
    }

    /// Starts a job, replacing whatever finished one was on record.
    private func begin(
        _ kind: UpdateJob.Kind, automatic: Bool, target: String?, reloadOnly: Bool = false
    ) {
        job = UpdateJob.begin(
            kind, automatic: automatic, from: runningVersion(), target: target,
            reloadOnly: reloadOnly)
        writeJob()
    }

    /// Ends the job as failed, on the step the installer says it failed in — a refusal in the first
    /// second of a build is the build's, whatever step the last poll happened to see.
    private func failJob(_ reason: String?) {
        guard var current = job, !current.isFinished else { return }
        if let failedIn = readState()?.failedIn, let step = UpdateJob.Step(installerPhase: failedIn) {
            if current.step == .download, step != .download, let source {
                current.target = OmpVersion.describe(source: source)
            }
            current.advance(to: step)
        }
        let named =
            reason ?? InstallerLog.failure(in: logTail(lines: 40, characters: 6000))
            ?? "The update stopped without saying why — the log on that machine has the rest."
        current.finish(.failed, reason: named, landed: runningVersion())
        job = current
        writeJob()
    }

    private func deferJob(_ reason: String) {
        guard var current = job, !current.isFinished else { return }
        current.finish(.deferred, reason: reason, landed: runningVersion())
        job = current
        writeJob()
    }

    private func advanceJob(to step: UpdateJob.Step) {
        guard var current = job, !current.isFinished else { return }
        current.advance(to: step)
        job = current
        writeJob()
    }

    /// What this process is running, as the job records it at either end.
    private func runningVersion() -> String? {
        hooks.stamp()?.version ?? source.map { OmpVersion.describe(source: $0) }
            ?? (releaseInstall == nil ? nil : OmpVersion.fallback)
    }

    private func writeJob() {
        guard let job, let data = try? JSONCoding.encoder.encode(job) else { return }
        try? data.write(to: jobURL, options: .atomic)
    }

    /// When the file this process is running was last written.
    static func executableModified() -> Date? {
        guard let path = Bundle.main.executableURL?.resolvingSymlinksInPath().path,
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        else { return nil }
        return attributes[.modificationDate] as? Date
    }

    /// When this process began. `main` reads it at launch; a static is only set when first read.
    static let processStarted = Date()

    /// A restart is owed only when a build newer than this process is waiting on disk. A commit
    /// nobody has built yet is an update: comparing the checkout's head against the running build
    /// owed a restart for a docs commit, and the restart came back on the same binary still owing
    /// it, so the automation took the bridge down every two minutes.
    /// A restart taken with no build waiting is not an update: it neither counts as one taken nor
    /// forgives the build that last refused to land.
    private var restartsOnly: Bool { job?.reloadOnly == true }

    private func restartOwed() -> Bool {
        guard let built = Self.executableModified() else { return false }
        return built > Self.processStarted.addingTimeInterval(OmpVersion.stampSlack)
    }

    private func markFailed() {
        write(
            UpdateState(
                phase: "failed", startedAt: readState()?.startedAt, finishedAt: Date(), pid: nil))
        noteFailedAttempt()
        failJob(
            InstallerLog.failure(in: logTail(lines: 40, characters: 6000))
                ?? "The installer stopped before it finished, without saying why.")
    }

    private func noteFailedAttempt() {
        let target =
            cachedRemote?.commit ?? cachedRelease?.latest ?? remoteHead(source ?? "") ?? "unknown"
        policy.noteFailure(target: UpdatePolicy.key(target))
        writePolicy()
    }

    private func beginRestart() {
        guard barrier == nil else { return }
        guard hooks.manager() != "manual" else {
            write(
                UpdateState(
                    phase: "succeeded", startedAt: readState()?.startedAt, finishedAt: Date(),
                    pid: nil))
            deferJob(
                "Built. Nothing on that machine would start the bridge again, so it keeps running "
                    + "the old build until somebody starts it there.")
            return
        }
        advanceJob(to: .waitForIdle)
        waitingSince = Date()
        write(
            UpdateState(
                phase: "waiting", startedAt: readState()?.startedAt, finishedAt: nil, pid: nil))
        barrier = Task { [weak self] in
            guard let self else { return }
            let deadline = Date().addingTimeInterval(Self.quietDeadline)
            while Date() < deadline {
                if await self.machineIsQuiet() {
                    await self.finishAndExit()
                    return
                }
                try? await Task.sleep(for: .seconds(5))
            }
            await self.abandonRestart()
        }
    }

    private func machineIsQuiet() async -> Bool {
        guard let quiet else { return false }
        guard await quiet().quiet else { return false }
        try? await Task.sleep(for: .seconds(1))
        return await quiet().quiet
    }

    private func abandonRestart() {
        barrier = nil
        waitingSince = nil
        write(
            UpdateState(
                phase: "succeeded", startedAt: readState()?.startedAt, finishedAt: Date(), pid: nil))
        guard !restartsOnly else {
            failJob("That machine was never idle long enough to restart, so nothing changed.")
            return
        }
        deferJob(
            "Built, but the machine was never idle long enough to restart. The new build loads the "
                + "next time the bridge restarts.")
    }

    private func finishAndExit() async {
        advanceJob(to: .restart)
        write(
            UpdateState(
                phase: "restarting", startedAt: readState()?.startedAt, finishedAt: Date(),
                pid: nil))
        if !restartsOnly {
            policy.noteSuccess(target: landedTarget(running: false))
            writePolicy()
        }
        await settle?()
        try? await Task.sleep(for: .milliseconds(300))
        hooks.terminate()
    }

    func startAutomation() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            while !Task.isCancelled {
                await self?.considerUpdating()
                try? await Task.sleep(for: .seconds(Self.lookEvery))
            }
        }
    }

    func considerUpdating() async {
        guard policy.enabled, hooks.manager() != "manual", !installerAlive(),
            barrier == nil
        else { return }
        let current = await status(refreshing: true)
        if current.restartRequired, current.canRestart {
            if job?.isFinished != false {
                begin(.restart, automatic: true, target: OmpVersion.onDisk()?.version)
            }
            beginRestart()
            return
        }
        guard current.canUpdate, current.updateAvailable, current.remote?.ok == true,
            let target = current.latestCommit ?? current.latestVersion, policy.allows(target: target)
        else { return }
        _ = await start(automatic: true)
    }

    private func stagedScript(source: String) -> String? {
        let directory = stateDirectory.appendingPathComponent("staging")
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let staged = directory.appendingPathComponent("install.sh").path
        if let head = remoteHead(source) {
            let script = Shell.run("git", ["show", "\(head):install.sh"], cwd: source)
            if script.contains("#!"), write(script, to: staged) { return staged }
        }
        let local = "\(source)/install.sh"
        guard let script = try? String(contentsOfFile: local, encoding: .utf8),
            write(script, to: staged)
        else { return nil }
        return staged
    }

    private func write(_ script: String, to path: String) -> Bool {
        guard (try? script.write(toFile: path, atomically: true, encoding: .utf8)) != nil else {
            return false
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return true
    }

    private func remoteState() -> RemoteState? {
        guard let source else {
            lastRemoteError = "There is no checkout here to compare against the project."
            return nil
        }
        if lastFetch.map({ Date().timeIntervalSince($0) >= 300 }) ?? true {
            let complaint = Shell.runCapturingErrors(
                "git", ["fetch", "--quiet", "--tags", "origin"], cwd: source, timeout: 25)
            lastFetch = Date()
            lastRemoteError = complaint.trimmedOrNil().map {
                "Could not reach the project: \(String($0.prefix(200)))"
            }
        }
        guard let upstream = remoteRef(source), let head = remoteHead(source) else {
            lastRemoteError =
                lastRemoteError ?? "This checkout tracks nothing that could be compared against."
            return nil
        }
        let behind =
            Int(
                Shell.run("git", ["rev-list", "--count", "HEAD..\(head)"], cwd: source)
                    .trimmedOrNil() ?? "")
        let ahead =
            Int(
                Shell.run("git", ["rev-list", "--count", "\(head)..HEAD"], cwd: source)
                    .trimmedOrNil() ?? "")
        guard let behind, let ahead else {
            lastRemoteError = "git could not count how far this checkout is from the project."
            return nil
        }
        let changes = Shell.run(
            "git", ["log", "--pretty=format:%s", "-20", "HEAD..\(head)"], cwd: source
        ).split(separator: "\n").map(String.init)
        let mine =
            ahead > 0
            ? Shell.run(
                "git", ["log", "--pretty=format:%s", "-20", "\(head)..HEAD"], cwd: source
            ).split(separator: "\n").map(String.init) : []
        let describe = Shell.run("git", ["describe", "--tags", "--always", head], cwd: source)
            .trimmedOrNil()
        let state = RemoteState(
            commit: String(head.prefix(7)), describe: describe, changes: changes,
            release: release(source: source, head: head, changes: changes), behind: behind,
            ahead: ahead, aheadSubjects: mine, ref: upstream, at: Date(),
            fetchFailed: lastRemoteError)
        cachedRemote = state
        return state
    }

    /// What the project's head would bring, in the changelog's own words: the releases newer than
    /// what this process runs, and the headlines of anything past the newest tag. Read once per
    /// head — the answer only changes when the head does or this process is replaced.
    private func release(source: String, head: String, changes: [String]) -> UpdateRelease {
        let running = runningVersion()
        let key = "\(head)|\(running ?? "-")"
        if let releaseCache, releaseCache.key == key { return releaseCache.release }
        let tag = Shell.run("git", ["describe", "--tags", "--abbrev=0", head], cwd: source)
            .trimmedOrNil()
        let past = tag.flatMap {
            Int(
                Shell.run("git", ["rev-list", "--count", "\($0)..\(head)"], cwd: source)
                    .trimmedOrNil() ?? "")
        }
        let untagged =
            (past ?? 0) > 0 && tag != nil
            ? Shell.run(
                "git", ["log", "--pretty=format:%s", "-20", "\(tag!)..\(head)", "^HEAD"],
                cwd: source
            ).split(separator: "\n").map(String.init) : []
        let changelog = Shell.run("git", ["show", "\(head):CHANGELOG.md"], cwd: source)
        let release = UpdateRelease.assemble(
            changelog: changelog, running: running, tag: tag, commitsPastTag: past,
            untaggedSubjects: untagged, newSubjects: changes)
        releaseCache = (key, release)
        return release
    }

    private func remoteRef(_ source: String) -> String? {
        if let upstream = Shell.run(
            "git", ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"], cwd: source
        ).trimmedOrNil() {
            return upstream
        }
        for candidate in ["origin/HEAD", "origin/master", "origin/main"]
        where Shell.run("git", ["rev-parse", candidate], cwd: source).trimmedOrNil() != nil {
            return candidate
        }
        return nil
    }

    private func remoteHead(_ source: String) -> String? {
        guard !source.isEmpty else { return nil }
        if let upstream = Shell.run(
            "git", ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"], cwd: source
        ).trimmedOrNil() {
            return Shell.run("git", ["rev-parse", upstream], cwd: source).trimmedOrNil()
        }
        for candidate in ["origin/HEAD", "origin/master", "origin/main"] {
            if let resolved = Shell.run("git", ["rev-parse", candidate], cwd: source).trimmedOrNil()
            {
                return resolved
            }
        }
        return nil
    }

    private func dirt(_ source: String) -> UpdateObstacle? {
        let porcelain = Shell.run("git", ["status", "--porcelain"], cwd: source)
            .split(separator: "\n").map(String.init)
        guard !porcelain.isEmpty else { return nil }
        let untracked = porcelain.filter { $0.hasPrefix("??") }
        let changed = porcelain.filter { !$0.hasPrefix("??") }
        let summary =
            changed.isEmpty
            ? "The checkout at \(source) has \(untracked.count) untracked files, and the installer "
                + "refuses to build a tree it did not expect."
            : "The checkout at \(source) has \(changed.count) uncommitted changes"
                + (untracked.isEmpty ? "." : " and \(untracked.count) untracked files.")
        return UpdateObstacle(
            kind: "dirty", summary: summary,
            items: (changed + untracked).map { String($0.dropFirst(3)) })
    }


    private func readState() -> UpdateState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONCoding.decoder.decode(UpdateState.self, from: data)
    }

    /// A phase written from here keeps the installer's pid while the installer could still be
    /// running — but a new job inherits nothing: the pid on disk after a failed build is that
    /// build's installer, dead, and carried into the next job it would have that job judged failed
    /// before its own installer had written a line.
    private func write(_ state: UpdateState, inheritingInstaller: Bool = true) {
        var state = state
        if inheritingInstaller, state.pid == nil, Self.installing.contains(state.phase) {
            state.pid = readState()?.pid
        }
        guard let data = try? JSONCoding.encoder.encode(state) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    private func writePolicy() {
        guard let data = try? JSONCoding.encoder.encode(policy) else { return }
        try? data.write(to: policyURL, options: .atomic)
    }

    private func logTail(lines: Int = 12, characters: Int = 2000) -> String? {
        guard let contents = try? String(contentsOf: logURL, encoding: .utf8) else { return nil }
        let tail = contents.split(separator: "\n").suffix(lines).joined(separator: "\n")
        return String(tail.suffix(characters)).trimmedOrNil()
    }

    private static let lookEvery: TimeInterval = 30 * 60
    private static let quietDeadline: TimeInterval = 12 * 3600

    static func serviceManager() -> String {
        #if os(macOS)
            return Shell.run("launchctl", ["list"], timeout: 10)
                .contains("com.omp.bridge") ? "launchd" : "manual"
        #else
            guard let unit = systemdUnit() else { return "manual" }
            let restart = Shell.run(
                "systemctl", ["--user", "show", unit, "-p", "Restart", "--value"], timeout: 10
            ).trimmedOrNil()
            return restart == "always" || restart == "on-success" ? "systemd" : "manual"
        #endif
    }

    private static func systemdUnit() -> String? {
        guard let cgroup = try? String(contentsOfFile: "/proc/self/cgroup", encoding: .utf8) else {
            return nil
        }
        for line in cgroup.split(separator: "\n") {
            let units = line.split(separator: "/").filter { $0.hasSuffix(".service") }
            if let unit = units.last, !unit.hasPrefix("user@") { return String(unit) }
        }
        return nil
    }
}
