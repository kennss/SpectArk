//
//  @file        BackupCoordinator.swift
//  @description Main-actor, observable owner of the job list and per-job runtime state. Persists job
//               config, kicks off passes on the BackupRunner actor, and marshals progress/results
//               back to the UI. The single source of truth the dashboard and menu bar both observe.
//  @author      Kennt Kim
//  @company     Calida Lab
//  @created     2026-06-29
//  @lastUpdated 2026-12-30
//
//  Notes:
//  - @Observable + @MainActor (Swift 6). UI reads `jobs` and `state(for:)`; heavy work is on `runner`.
//  - When a job runs is decided by its PassScheduler (pure, unit-tested): this class only feeds it
//    events and performs the action it returns — start a pass now, or arm the job's single timer.
//    Nothing that arrives while a job is busy is dropped; manual runs are never throttled.
//  - A job never runs two passes at once (the scheduler's busy state). Each disk has its own runner actor
//    (DiskSpace.diskKey — the volume a destination is on, from the mount table): jobs on one disk take turns,
//    so the disk's reserve is kept across all of them (a pass is handed its neighbors there); jobs on
//    different disks run side by side — a slow NAS never holds up the protection of local jobs.
//  - Watchers only fire for changes the job's exclusions would not skip (ChangeFilter).
//  - Realtime jobs get one catch-up pass at launch (changes made while SpectArk was not running), and
//    one when they start running on changes (enabled, switched to realtime) or when what they back
//    up changes (sources, exclusions).
//  - Every operation on a job's backups first finds its destination (`locate`, DestinationIdentity):
//    a share remounted at /Volumes/home-1 is followed and recorded; a destination mounted nowhere fails
//    the operation — never falling back to whatever folder is at the old path. The job's destination
//    fields are recorded only here; a settings edit keeps them.
//  - A destination that is, or lies inside, one of the job's sources is refused (DestinationPlacement): when
//    the job is created, before anything is written there, and before every pass, once the destination is
//    located — the walk would otherwise back up the job's own backups.
//  - When a (browsable) volume is mounted, jobs whose destination was away are found again and resume;
//    a renamed volume re-locates every job. SpectArk's own NAS images are hidden volumes and ignored.
//  - Journal hints: a pass replays the FSEvents journal from where the last one stopped, and a long idle
//    stretch on a busy volume makes that replay outlast its timeout (a full scan instead — measured: 1 h 43 m
//    idle, "journal replay timed out"). So while a realtime job idles, every five minutes its journal is
//    replayed from the cursors its last pass stored (or the last quiet check reached) — a few minutes of
//    events, quick — and when nothing the backup would act on happened, the cursors move up to that replay's
//    start: its next pass starts there. A replay sees everything, SpectArk's own writes (a restore) too; a
//    pass begun meanwhile discards the check. Hints live in memory only.
//  - Quitting (AppShutdown): no pass or migration starts any more, and a pass that stops because of it leaves
//    no error and schedules nothing — the next launch's catch-up pass carries on.
//  - A failed pass or migration logs its error as it is (subsystem ai.calidalab.spectabackup, category
//    backup): what the UI shows is BackupErrorMessage's plain reading, which drops the details (an hdiutil
//    failure's own message, say) needed to tell afterwards what happened.
//

import AppKit
import Foundation
import os

@MainActor
@Observable
final class BackupCoordinator {

    private(set) var jobs: [BackupJob]
    private(set) var states: [UUID: JobRuntimeState] = [:]

    private let store = JobStore()
    /// False in a unit-test host: the saved job list is neither loaded nor overwritten (AppRuntime).
    private let usesSavedJobs: Bool
    /// One runner per disk (DiskSpace.diskKey), created on first use.
    private var runners: [String: BackupRunner] = [:]
    private var watchers: [UUID: FolderWatcher] = [:]
    /// Per-job scheduling state; the source of truth for "busy" and for what runs next.
    private var schedulers: [UUID: PassScheduler] = [:]
    /// The timer of each job's armed automatic pass.
    private var armedPasses: [UUID: Task<Void, Never>] = [:]
    /// inProgress catalog rows older than this belong to a previous run of the app (see refreshAllHistory).
    private let launchedAt = Date()
    private var meters: [UUID: ThroughputMeter] = [:]
    private var scheduleTicker: Task<Void, Never>?
    private var volumeObservers: [NSObjectProtocol] = []
    /// Per job and source: the cursor its last pass stored, and how far its journal is known quiet since
    /// (moved up by quiet checks) — where its next pass may start its replays.
    private var journalHints: [UUID: [String: JournalHint]] = [:]
    /// Per job: passes begun, so a quiet check that a pass overtook is discarded.
    private var passesBegun: [UUID: Int] = [:]
    private var ticks = 0
    private static let log = Logger(subsystem: "ai.calidalab.spectabackup", category: "destination")
    private static let backupLog = Logger(subsystem: "ai.calidalab.spectabackup", category: "backup")
    /// Per job: the number of the latest `locate` started, and of the latest whose result was taken over —
    /// an older one finishing late must not undo a newer one.
    private var locatesStarted: [UUID: Int] = [:]
    private var locatesApplied: [UUID: Int] = [:]

    init(usesSavedJobs: Bool = true) {
        self.usesSavedJobs = usesSavedJobs
        jobs = usesSavedJobs ? store.load() : []
    }

    // MARK: - Accessors

    func state(for id: UUID) -> JobRuntimeState {
        states[id] ?? JobRuntimeState()
    }

    var anyRunning: Bool {
        states.values.contains { $0.isRunning }
    }

    // MARK: - Job management

    /// Create a job: its destination folder is marked (the user just chose it — DestinationIdentity), its
    /// encrypted repo created when `password` is given, then it is added and backed up. Returns the repo's
    /// recovery key when one was just created (show it ONCE).
    func createJob(_ job: BackupJob, password: String?) async throws -> String? {
        var job = job
        try await DestinationPlacement.checkInBackground(destination: job.destination, sources: job.sources)
        job.record(try await DestinationIdentity.identifyInBackground(newDestination: job.destination))
        var recovery: String?
        if let password { recovery = try await createRepo(for: job, password: password) }
        addJob(job)
        return recovery
    }

    private func addJob(_ job: BackupJob) {
        jobs.append(job)
        persist()
        loadHistory(for: job)
        if case .realtime = job.trigger { startWatcher(for: job) }
        // Immediate first backup of the (possibly already-populated) folder — requirement #4.
        runNow(job.id)
    }

    func removeJob(_ id: UUID, deleteSnapshots: Bool = false) {
        stopWatcher(id)
        cancelArmedPass(id)
        schedulers[id] = nil
        journalHints[id] = nil
        let job = jobs.first(where: { $0.id == id })
        jobs.removeAll { $0.id == id }
        states[id] = nil
        persist()
        if deleteSnapshots, let job {
            KeychainStorage.removePassword(for: id)   // drop the encrypted repo's key too, if any
            Task {
                // Where its backups are now; a destination mounted nowhere has nothing to delete — above all
                // not in whatever folder is at its old path.
                let resolution = await DestinationIdentity.resolveInBackground(job)
                var located = job
                switch resolution {
                case let .found(location): located.destination = location.url
                case .notConnected: return
                }
                await runner(for: located).deleteJobData(for: located)
            }
        }
    }

    /// Apply edited settings (content filter / trigger / retention / quota) and restart its watcher.
    /// Interval jobs are picked up by the schedule ticker, which reads `jobs` live. A realtime job gets a
    /// pass now when it starts running on changes (changes since its last pass produced no events we
    /// saw) or when what it backs up changed — e.g. turning "Skip rebuildable files" off must back up
    /// those folders without waiting for an unrelated edit.
    func updateJob(_ edited: BackupJob) {
        guard let idx = jobs.firstIndex(where: { $0.id == edited.id }) else { return }
        let old = jobs[idx]
        var job = edited
        // Where the destination is, and which folder it is, only `locate` records: the settings sheet may
        // hold a copy from before the destination was found elsewhere.
        job.destination = old.destination
        job.destinationID = old.destinationID
        job.destinationSubpath = old.destinationSubpath
        jobs[idx] = job
        persist()
        stopWatcher(job.id)
        guard Self.runsOnChanges(job) else {
            cancelArmedPass(job.id)
            schedulers[job.id]?.automaticRunsStopped()
            return
        }
        startWatcher(for: job)
        let contentChanged = old.sources != job.sources || old.excludeGlobs != job.excludeGlobs
            || old.skipsBuildArtifacts != job.skipsBuildArtifacts
        if !Self.runsOnChanges(old) || contentChanged {
            handleChange(job.id)
        }
    }

    private static func runsOnChanges(_ job: BackupJob) -> Bool {
        job.isEnabled && job.trigger == .realtime
    }

    /// Initialize (or verify) an encrypted job's repo and store its password in the Keychain. Returns
    /// the recovery key when the repo was just created (show it ONCE), or nil if it already existed.
    /// The heavy argon2 KDF / repo creation runs off the main actor.
    func enableEncryption(for job: BackupJob, password: String) async throws -> String? {
        try await createRepo(for: try await locate(job.id), password: password)
    }

    private func createRepo(for job: BackupJob, password: String) async throws -> String? {
        let repoRoot = BackupRunner.jobRoot(for: job).appendingPathComponent("repo", isDirectory: true)
        let pw = Data(password.utf8)
        let recovery = try await Task.detached(priority: .userInitiated) { () -> String? in
            let backend = try LocalBackend(root: repoRoot)
            if await RepoManager.isInitialized(backend) {
                _ = try await RepoManager.unlock(backend: backend, password: pw)   // verify password
                return nil
            }
            return try await RepoManager.create(backend: backend, password: pw).recoveryKey
        }.value
        KeychainStorage.setPassword(password, for: job.id)
        return recovery
    }

    private func persist() {
        guard usesSavedJobs else { return }
        try? store.save(jobs)
    }

    // MARK: - Running

    /// The runner of the disk `job`'s destination is on: every job there takes turns on it, so the disk's
    /// reserve can be kept across them all (BackupRunner.keepDiskReserve).
    private func runner(for job: BackupJob) -> BackupRunner {
        let key = DiskSpace.diskKey(for: job.destination)
        if let runner = runners[key] { return runner }
        let runner = BackupRunner()
        runners[key] = runner
        return runner
    }

    /// The other jobs whose destinations are on the same disk as `job`'s.
    private func neighbors(of job: BackupJob) -> [BackupJob] {
        let volumes = DestinationIdentity.mountedVolumes().map(\.url)
        let disk = DiskSpace.diskKey(for: job.destination, volumes: volumes)
        return jobs.filter { $0.id != job.id && DiskSpace.diskKey(for: $0.destination, volumes: volumes) == disk }
    }

    /// Back up now (the user, a new job, or a due schedule). Starts immediately, or right after the
    /// job's current work if it is busy — never throttled.
    func runNow(_ jobID: UUID) {
        guard jobs.contains(where: { $0.id == jobID }) else { return }
        perform(schedulers[jobID, default: PassScheduler()].manualRequested(), for: jobID)
    }

    private func startPass(_ jobID: UUID, quietWindow: TimeInterval, requested: Bool) {
        guard !AppShutdown.isUnderway, let job = jobs.first(where: { $0.id == jobID }) else { return }
        cancelArmedPass(jobID)   // this pass covers whatever the armed one was for
        schedulers[jobID, default: PassScheduler()].workStarted(.pass(quietWindow: quietWindow, requested: requested))
        var st = state(for: jobID)
        st.isRunning = true
        st.lastError = nil
        st.progress = BackupProgress()
        states[jobID] = st
        let hints = journalHints[jobID] ?? [:]
        passesBegun[jobID, default: 0] += 1

        Task { await execute(job: job, quietWindow: quietWindow, requested: requested, hints: hints) }
    }

    private func execute(job: BackupJob, quietWindow: TimeInterval, requested: Bool,
                         hints: [String: JournalHint]) async {
        let jobID = job.id
        meters[jobID] = ThroughputMeter()
        let progress: @Sendable (BackupProgress) -> Void = { p in
            Task { @MainActor [weak self] in self?.applyProgress(p, for: jobID) }
        }
        let started = Date()
        let deferredCount: Int
        let succeeded: Bool
        do {
            let job = try await locate(jobID)
            try await DestinationPlacement.checkInBackground(destination: job.destination, sources: job.sources)
            updateFreeSpace(jobID)
            let result = try await runner(for: job).run(job: job, neighbors: neighbors(of: job), quietWindow: quietWindow,
                                                        forceCheckpoint: requested, journalHints: hints, progress: progress)
            let history = try? await runner(for: job).history(for: job)
            guard jobs.contains(where: { $0.id == jobID }) else { return forgetRemovedJob(jobID) }
            var st = state(for: jobID)
            st.isRunning = false
            st.throughputBytesPerSec = 0
            st.lastBackup = result.finishedAt
            st.lastWarning = result.warning
            if let history { st.apply(history) }
            states[jobID] = st
            updateFreeSpace(jobID)
            deferredCount = result.deferredCount
            succeeded = true
            journalHints[jobID] = result.journalCursors.mapValues(JournalHint.init(stored:))
        } catch {
            guard jobs.contains(where: { $0.id == jobID }) else { return forgetRemovedJob(jobID) }
            var st = state(for: jobID)
            st.isRunning = false
            st.throughputBytesPerSec = 0
            if error is CancellationError || AppShutdown.isUnderway {
                // Stopped for the quit: nothing failed, and nothing more is scheduled.
                Self.backupLog.notice("pass of \(job.name, privacy: .public) stopped: SpectArk is quitting")
                states[jobID] = st
                return
            }
            Self.backupLog.error("pass of \(job.name, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            st.lastError = BackupErrorMessage.describe(error)
            states[jobID] = st
            deferredCount = 0
            succeeded = false
        }
        let ended = Date()
        let next = schedulers[jobID, default: PassScheduler()]
            .passFinished(now: ended, duration: ended.timeIntervalSince(started),
                          deferredCount: deferredCount, succeeded: succeeded)
        perform(next, for: jobID)
    }

    /// A job removed while its pass ran: drop what the pass would otherwise write back.
    private func forgetRemovedJob(_ jobID: UUID) {
        schedulers[jobID] = nil
        meters[jobID] = nil
        states[jobID] = nil
        journalHints[jobID] = nil
        passesBegun[jobID] = nil
    }

    private func applyProgress(_ p: BackupProgress, for jobID: UUID) {
        var meter = meters[jobID] ?? ThroughputMeter()
        meter.update(totalBytes: p.bytesCopied, now: Date())
        meters[jobID] = meter
        guard var st = states[jobID] else { return }
        st.progress = p
        st.throughputBytesPerSec = meter.bytesPerSecond
        states[jobID] = st
    }

    private func updateFreeSpace(_ jobID: UUID) {
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }
        let info = try? Syscalls.volumeInfo(at: job.destination.path)
        var st = state(for: jobID)
        st.destinationFreeBytes = info?.freeBytes
        st.destinationTotalBytes = info?.totalBytes
        states[jobID] = st
    }

    // MARK: - History

    /// Load the timeline of all jobs (call at launch).
    func refreshAllHistory() {
        for job in jobs {
            let j = job
            Task {
                // Drop orphaned 0-file inProgress rows left by a previous run — never a row of a pass
                // this run has already started (the launch catch-up pass may beat this cleanup).
                if let located = try? await locate(j.id) {
                    await runner(for: located).cleanupIncompleteSnapshots(for: located, startedBefore: launchedAt)
                }
                loadHistory(for: j)
            }
        }
    }

    /// Refresh destination free space for all jobs (e.g. when the menu bar opens).
    func refreshMetrics() {
        for job in jobs { updateFreeSpace(job.id) }
    }

    /// Free/total space per destination VOLUME, aggregated across jobs that target the same disk.
    /// Volumes that aren't mounted (e.g. a disconnected NAS) are skipped.
    func destinationUsages() -> [DestinationUsage] {
        let keys: Set<URLResourceKey> = [.volumeURLKey, .volumeNameKey]
        var byVolume: [String: DestinationUsage] = [:]
        for job in jobs {
            guard let rv = try? job.destination.resourceValues(forKeys: keys),
                  let volumeURL = rv.volume else { continue }
            let mount = volumeURL.path
            if byVolume[mount] != nil {
                byVolume[mount]?.jobCount += 1
            } else {
                // Free/total via statfs (Syscalls.volumeInfo) — the SAME source the detail pane uses,
                // so the footer matches it. NOT volumeAvailableCapacityForImportantUsage, which returns
                // 0 on SMB/NAS network volumes (showed "Zero KB free" with a full red bar).
                guard let info = try? Syscalls.volumeInfo(at: job.destination.path) else { continue }
                byVolume[mount] = DestinationUsage(
                    id: mount,
                    name: rv.volumeName ?? volumeURL.lastPathComponent,
                    freeBytes: info.freeBytes,
                    totalBytes: info.totalBytes,
                    jobCount: 1)
            }
        }
        return byVolume.values.sorted { $0.name < $1.name }
    }

    private func loadHistory(for job: BackupJob) {
        let jobID = job.id
        Task {
            guard let located = try? await locate(jobID),
                  let history = try? await runner(for: located).history(for: located) else { return }
            var st = state(for: jobID)
            st.apply(history)
            states[jobID] = st
        }
    }

    // MARK: - Restore

    /// Open a job's backups for the restore sheet; a NAS job's image is attached off the main actor and
    /// stays attached until `endBrowsing`.
    func beginBrowsing(_ jobID: UUID) async throws -> BackupRunner.BrowseSession {
        let job = try await locate(jobID)
        return try await Task.detached(priority: .userInitiated) { try BackupRunner.beginBrowsing(job: job) }.value
    }

    /// Close a browsing session. Off the main actor: the image's lease may be busy attaching or compacting.
    func endBrowsing(_ session: BackupRunner.BrowseSession) {
        Task.detached(priority: .utility) { BackupRunner.endBrowsing(session) }
    }

    /// Lists a restore point of an open session item by item (nil for encrypted snapshots).
    func browser(session: BackupRunner.BrowseSession, point: RestorePoint, sourceName: String) -> (any RestoreBrowser)? {
        BackupRunner.browser(session: session, point: point, sourceName: sourceName)
    }

    /// Restore selected items of a restore point into a target directory (runs off the main actor).
    func restore(jobID: UUID, point: RestorePoint, sourceName: String,
                 relPaths: [String], to target: URL, conflict: RestoreEngine.ConflictPolicy,
                 progress: @escaping @Sendable (Int) -> Void) async throws -> RestoreEngine.Outcome {
        let job = try await locate(jobID)
        return try await runner(for: job).restore(job: job, point: point, sourceName: sourceName,
                                        relPaths: relPaths, to: target, conflict: conflict, progress: progress)
    }

    /// Restore an entire encrypted snapshot into a target folder.
    func restoreEncrypted(jobID: UUID, snapshotDirName: String, to target: URL) async throws {
        let job = try await locate(jobID)
        try await runner(for: job).restoreEncrypted(job: job, snapshotID: snapshotDirName, to: target)
    }

    // MARK: - Encryption migration

    /// How many plaintext restore points a job still has (used to decide whether to migrate).
    func plaintextSnapshotCount(_ jobID: UUID) async -> Int {
        guard let job = try? await locate(jobID) else { return 0 }   // not connected: nothing to act on now
        return await runner(for: job).plaintextSnapshotCount(for: job)
    }

    /// Dismiss the post-migration success note.
    func clearMigrationMessage(_ jobID: UUID) {
        var s = state(for: jobID)
        s.migrationMessage = nil
        states[jobID] = s
    }

    /// Migrate a job's plaintext restore points into its encrypted repo (off-main), surfacing progress and
    /// keeping the plaintext intact if anything fails. Waits for a running pass to end first.
    func migrateToEncrypted(_ jobID: UUID) {
        guard jobs.contains(where: { $0.id == jobID }) else { return }
        perform(schedulers[jobID, default: PassScheduler()].migrationRequested(), for: jobID)
    }

    private func startMigration(_ jobID: UUID) {
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }
        cancelArmedPass(jobID)   // pending work carries over to the migration's end (PassScheduler)
        schedulers[jobID, default: PassScheduler()].workStarted(.migration)
        // Queued behind a pass, the request may have outlived the setting (encryption turned off again).
        guard job.encryptionEnabled else {
            perform(schedulers[jobID, default: PassScheduler()].migrationFinished(now: Date()), for: jobID)
            return
        }
        var st = state(for: jobID)
        st.isMigrating = true
        st.migrationProgress = MigrationProgress(done: 0, total: 0)
        st.lastError = nil
        states[jobID] = st

        let progress: @Sendable (Int, Int) -> Void = { done, total in
            Task { @MainActor [weak self] in
                guard var s = self?.states[jobID] else { return }
                s.migrationProgress = MigrationProgress(done: done, total: total)
                self?.states[jobID] = s
            }
        }
        Task {
            var succeeded = false
            do {
                let job = try await locate(jobID)
                try await runner(for: job).migrateToEncrypted(job: job, progress: progress)
                loadHistory(for: job)
                succeeded = true
            } catch {
                Self.backupLog.error("migration of \(job.name, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                var s = state(for: jobID)
                s.lastError = "Migration stopped — your plaintext backups are safe. " + BackupErrorMessage.describe(error)
                states[jobID] = s
            }
            guard jobs.contains(where: { $0.id == jobID }) else { return forgetRemovedJob(jobID) }
            var s = state(for: jobID)
            s.isMigrating = false
            s.migrationProgress = nil
            if succeeded { s.migrationMessage = "Encryption complete — plaintext backups converted and removed." }
            states[jobID] = s
            updateFreeSpace(jobID)
            perform(schedulers[jobID, default: PassScheduler()].migrationFinished(now: Date()), for: jobID)
        }
    }

    // MARK: - Realtime monitoring

    /// Start FSEvents watchers for all enabled realtime jobs (call at launch), each with one catch-up
    /// pass: changes made while SpectArk was not running produced no events we could have seen.
    func startMonitoring() {
        for job in jobs where job.isEnabled {
            guard case .realtime = job.trigger else { continue }
            startWatcher(for: job)
            handleChange(job.id)
        }
        startScheduleTicker()
        startVolumeWatcher()
    }

    /// Periodically fire interval-triggered jobs that have come due (also catches missed runs).
    private func startScheduleTicker() {
        scheduleTicker?.cancel()
        scheduleTicker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if Task.isCancelled { break }
                self?.checkSchedules()
                self?.refreshJournalHintsEveryFewMinutes()
            }
        }
    }

    private func checkSchedules() {
        let now = Date()
        for job in jobs where job.isEnabled {
            guard case .interval(let spec) = job.trigger else { continue }
            // A busy job is re-checked on the next tick; queueing a follow-up here would run a
            // redundant pass right after the one that is already making it current.
            guard schedulers[job.id]?.isBusy != true else { continue }
            let last = state(for: job.id).lastBackup
            if Scheduler.isDue(spec: spec, lastBackup: last, now: now) {
                runNow(job.id)
            }
        }
    }

    private func startWatcher(for job: BackupJob) {
        let jobID = job.id
        let filter = ChangeFilter(sources: job.sources, exclusions: BackupExclusions(job: job))
        let watcher = FolderWatcher(paths: job.sources.map(\.path),
                                    isRelevant: { filter.containsRelevantChange($0) }) { [weak self] in
            Task { @MainActor in self?.handleChange(jobID) }
        }
        watcher.start()
        watchers[jobID] = watcher
    }

    /// Every five minutes: move each idle realtime job's journal hints up past the quiet stretch since.
    private func refreshJournalHintsEveryFewMinutes() {
        ticks += 1
        guard ticks % 5 == 0 else { return }
        for job in jobs where Self.runsOnChanges(job) {
            guard let hints = journalHints[job.id], !hints.isEmpty,
                  schedulers[job.id]?.isBusy != true, armedPasses[job.id] == nil else { continue }
            let jobID = job.id
            let begun = passesBegun[jobID, default: 0]
            Task {
                let advanced = await Task.detached(priority: .utility) { Self.quietCursors(job, from: hints) }.value
                // A pass begun meanwhile stored newer cursors of its own.
                guard passesBegun[jobID, default: 0] == begun, journalHints[jobID] == hints else { return }
                journalHints[jobID] = advanced
            }
        }
    }

    /// Each source's hint moved up to where its journal is quiet: replayed from the hint, a source with
    /// nothing the backup would act on since moves to the replay's start (ChangeJournal); any other keeps its
    /// hint. The base — what the hint vouches from — never moves.
    nonisolated static func quietCursors(_ job: BackupJob, from hints: [String: JournalHint]) -> [String: JournalHint] {
        let exclusions = BackupExclusions(job: job)
        var advanced = hints
        for source in job.sources {
            let name = source.lastPathComponent
            guard let hint = hints[name],
                  case let .directories(dirty, lastEventID) = ChangeJournal.changes(in: source, since: hint.cursor,
                                                                                   exclusions: exclusions),
                  dirty.isEmpty, let lastEventID, lastEventID > hint.cursor.eventID else { continue }
            advanced[name] = JournalHint(base: hint.base,
                                         cursor: JournalCursor(eventID: lastEventID, volumeUUID: hint.cursor.volumeUUID))
        }
        return advanced
    }

    /// Stop watching a job's sources. An armed pass is kept: after a settings edit it still runs,
    /// reading the job's current config when it fires.
    private func stopWatcher(_ id: UUID) {
        watchers[id]?.stop()
        watchers[id] = nil
    }

    /// A relevant change arrived (or a catch-up is due).
    private func handleChange(_ jobID: UUID) {
        guard jobs.contains(where: { $0.id == jobID }) else { return }
        perform(schedulers[jobID, default: PassScheduler()].changeArrived(now: Date()), for: jobID)
    }

    // MARK: - Destination identity

    /// The job, with its destination found where it is mounted now; a destination found elsewhere, or
    /// identified for the first time, is recorded. Throws DestinationNotConnected when it is mounted
    /// nowhere. The search runs off the main actor: it looks at each mounted volume.
    private func locate(_ jobID: UUID) async throws -> BackupJob {
        guard let job = jobs.first(where: { $0.id == jobID }) else { throw CocoaError(.fileNoSuchFile) }
        let number = locatesStarted[jobID, default: 0] + 1
        locatesStarted[jobID] = number
        let resolution = await DestinationIdentity.resolveInBackground(job)
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { throw CocoaError(.fileNoSuchFile) }
        var current = jobs[index]
        // A newer locate got its answer first: that one stands.
        guard number > locatesApplied[jobID, default: 0] else {
            if state(for: jobID).destinationMissing { throw DestinationNotConnected() }
            return current
        }
        locatesApplied[jobID] = number
        var st = state(for: jobID)
        st.destinationMissing = resolution == .notConnected
        states[jobID] = st
        switch resolution {
        case .notConnected:
            throw DestinationNotConnected()
        case let .found(location):
            let before = current
            current.record(location)
            if current != before {
                if current.destination != before.destination {
                    Self.log.notice("destination of \(current.name, privacy: .public) found at \(current.destination.path, privacy: .public) (was \(before.destination.path, privacy: .public))")
                } else if before.destinationID == nil {
                    Self.log.notice("destination of \(current.name, privacy: .public) identified at \(current.destination.path, privacy: .public)")
                }
                jobs[index] = current
                persist()
            }
            return current
        }
    }

    /// Watch volumes come and go: a destination that was away may be back, or turn up at another path.
    private func startVolumeWatcher() {
        guard volumeObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        volumeObservers.append(center.addObserver(forName: NSWorkspace.didMountNotification, object: nil,
                                                  queue: .main) { [weak self] note in
            // SpectArk's own NAS images mount hidden (and come and go with every use): not a destination.
            if let volume = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL,
               (try? volume.resourceValues(forKeys: [.volumeIsBrowsableKey]))?.volumeIsBrowsable == false { return }
            MainActor.assumeIsolated { self?.destinationsMayHaveReturned() }
        })
        volumeObservers.append(center.addObserver(forName: NSWorkspace.didRenameVolumeNotification, object: nil,
                                                  queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.relocateAll() }
        })
    }

    /// A volume was mounted: jobs whose destination was away are looked for again, and resume.
    private func destinationsMayHaveReturned() {
        for job in jobs {
            let state = state(for: job.id)
            guard state.destinationMissing || state.lastError != nil else { continue }
            relocate(job.id)
        }
    }

    /// A volume was renamed: every destination on it is at another path now.
    private func relocateAll() {
        for job in jobs { relocate(job.id) }
    }

    private func relocate(_ jobID: UUID) {
        Task {
            guard let located = try? await locate(jobID) else { return }
            updateFreeSpace(jobID)
            loadHistory(for: located)
            // Its last pass failed while the destination was away: back up now, not after the retry delay.
            if Self.runsOnChanges(located), state(for: jobID).lastError != nil { handleChange(jobID) }
        }
    }

    // MARK: - Performing scheduler actions

    private func perform(_ action: PassScheduler.Action, for jobID: UUID) {
        guard !AppShutdown.isUnderway else { return }
        switch action {
        case .none:
            break
        case let .start(quietWindow, requested):
            startPass(jobID, quietWindow: quietWindow, requested: requested)
        case .startMigration:
            startMigration(jobID)
        case .arm(let delay, _):   // the scheduler remembers the armed quiet window itself
            arm(jobID, delay: delay)
        }
    }

    /// (Re)arm the job's single automatic-pass timer — only for jobs that run on changes.
    private func arm(_ jobID: UUID, delay: TimeInterval) {
        guard let job = jobs.first(where: { $0.id == jobID }), Self.runsOnChanges(job) else {
            cancelArmedPass(jobID)
            schedulers[jobID]?.automaticRunsStopped()
            return
        }
        armedPasses[jobID]?.cancel()
        armedPasses[jobID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.armedPasses[jobID] = nil
            guard let job = self.jobs.first(where: { $0.id == jobID }), Self.runsOnChanges(job) else {
                self.schedulers[jobID]?.automaticRunsStopped()
                return
            }
            self.perform(self.schedulers[jobID, default: PassScheduler()].armedPassFired(), for: jobID)
        }
    }

    private func cancelArmedPass(_ id: UUID) {
        armedPasses[id]?.cancel()
        armedPasses[id] = nil
    }
}

extension JobRuntimeState {
    /// Take over what the destination says about the job's backups. `lastBackup` only moves forward:
    /// a pass that just finished may be newer than anything the timeline records.
    mutating func apply(_ history: BackupHistory) {
        restorePoints = history.points
        storageBytes = history.storageBytes
        if let last = history.lastBackup { lastBackup = max(lastBackup ?? last, last) }
    }
}

extension BackupJob {
    /// Take over where the destination folder was found. The recorded URL changes only when the folder is
    /// somewhere else (not for another spelling of the same path); an identity is never cleared by a find
    /// that could not tell it.
    mutating func record(_ location: DestinationIdentity.Location) {
        if destination.standardizedFileURL.path != location.url.standardizedFileURL.path { destination = location.url }
        if let id = location.id { destinationID = id }
        if let subpath = location.subpath { destinationSubpath = subpath }
        if let isLocal = location.isLocal { destinationIsLocal = isLocal }
    }
}
