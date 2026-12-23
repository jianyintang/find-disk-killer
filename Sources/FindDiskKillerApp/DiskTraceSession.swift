import AppKit
import FindDiskKillerCore
import FindDiskKillerTraceProtocol
import Foundation
import Observation

@MainActor @Observable
final class DiskTraceSession: Identifiable {
    let id: UUID
    let launch: DiskTraceLaunch?
    private(set) var report: DiskTraceReport?
    private(set) var state = "preparing"
    private(set) var issue: String?
    private(set) var revision = 0
    private(set) var savedRevision: Int?
    private(set) var repository: DiskTraceRepository?
    let helper: TraceHelperController
    @ObservationIgnored private let registry: TraceActivityRegistry
    @ObservationIgnored private var lease: TraceActivityLease?
    @ObservationIgnored private var capture: DiskTraceCapture?
    @ObservationIgnored private var task: Task<Void,Never>?
    @ObservationIgnored private var stopTask: Task<Void,Never>?
    @ObservationIgnored private var sessionID: String?
    @ObservationIgnored private var wantsStop = false
    @ObservationIgnored private var endReason: String?
    @ObservationIgnored private var deviceTask: Task<Void,Never>?
    @ObservationIgnored private var deviceQueueBytes = 0
    @ObservationIgnored private var stopUnconfirmed = false
    @ObservationIgnored private let root: URL
    @ObservationIgnored private let resolveTarget: (@Sendable () async throws -> DiskTraceTarget)?

    var name: String { report?.target.name ?? launch?.name ?? L10n.text("磁盘追踪报告") }
    var isActive: Bool { ["preparing","starting","approval","repairing","running","stopping","draining","finalizing","stopUnconfirmed"].contains(state) }
    var hasUnsavedResults: Bool { report != nil && savedRevision != revision }
    var elapsed: Double { report.map { ($0.endedAt ?? (state == "snapshot" ? $0.snapshotAt : Date())).timeIntervalSince($0.startedAt) } ?? 0 }

    init(launch: DiskTraceLaunch, registry: TraceActivityRegistry, root: URL,
         helper:TraceHelperController? = nil,
         resolveTarget:(@Sendable () async throws -> DiskTraceTarget)? = nil) {
        id = UUID(); self.launch = launch; self.registry = registry; self.root = root
        self.helper = helper ?? TraceHelperController()
        self.resolveTarget = resolveTarget ?? { try await Task.detached(priority:.userInitiated) { try await launch.resolve() }.value }
    }

    init(report: DiskTraceReport, repository: DiskTraceRepository, registry: TraceActivityRegistry, root: URL) {
        id = report.id; launch = nil; self.report = report; self.repository = repository
        self.registry = registry; self.root = root; helper = TraceHelperController(); resolveTarget = nil
        state = report.endReason == "snapshot" ? "snapshot" : "completed"; savedRevision = 0
    }

    func start() {
        guard task == nil, launch != nil, state == "preparing" else { return }
        guard let lease = registry.acquireTrace() else {
            state = "failed"; issue = L10n.text("已有追踪正在运行或结束中，请稍后重试"); return
        }
        self.lease = lease
        task = Task { [weak self] in
            await Task.yield()
            await self?.begin()
        }
    }

    private func begin() async {
        guard let resolveTarget else { return }
        do {
            let target = try await resolveTarget()
            if wantsStop { finish("cancelled"); return }
            let now = Date()
            let folder = root.appendingPathComponent(id.uuidString,isDirectory:true)
            let url = folder.appendingPathComponent("trace.sqlite")
            let repository = try await Task.detached(priority:.userInitiated) {
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                var excluded = folder
                var values = URLResourceValues(); values.isExcludedFromBackup = true
                try excluded.setResourceValues(values)
                return try DiskTraceRepository(url:url)
            }.value
            self.repository = repository
            report = DiskTraceReport(id:id,target:target,startedAt:now)
            try await repository.recordMounts(target.allMounts,at:now)
            capture = DiskTraceCapture(repository:repository,target:target,startedAt:now)
            await prepareAndRun()
        } catch { fail(error) }
    }

    private func prepareAndRun() async {
        do {
            state = "starting"
            try await helper.prepareForTracing(recoveryMode:.automatic) { [weak self] phase in
                if phase == .repairing { self?.state = "repairing" }
            }
            guard !wantsStop else { finish("cancelled"); return }
            let now = Date()
            if let target = report?.target,let repository {
                report?.startedAt = now; report?.snapshotAt = now
                capture = DiskTraceCapture(repository:repository,target:target,startedAt:now)
            }
            let started = try await helper.startSystemTrace(maximumDurationSeconds:3_600)
            sessionID = started
            state = "running"
            if let lease { registry.markTraceRunning(lease) }
            if wantsStop { requestStop() }
            await drain(started)
        } catch TraceHelperClientError.approvalRequired {
            if wantsStop { finish("cancelled"); return }
            state = "approval"
            helper.openLoginItemsSettings()
        } catch TraceHelperClientError.installationRequired {
            issue = L10n.text("需要先安装到应用程序文件夹"); finish("failed")
        } catch { fail(error) }
    }

    func refreshApproval() {
        guard state == "approval" else { return }
        helper.refreshStatus()
        if helper.state == .enabled || helper.state == .ready {
            task = Task { [weak self] in await self?.prepareAndRun() }
        }
    }

    func requestStop(reason: String = "userStopped") {
        guard isActive else { return }
        wantsStop = true
        if endReason == nil { endReason = reason }
        guard let sessionID, stopTask == nil else {
            if state == "approval" || (state == "preparing" && task == nil) { finish("cancelled") }
            return
        }
        state = "stopping"
        if let lease { registry.markTraceStopping(lease) }
        stopTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await helper.finishTrace(sessionID:sessionID)
                if isActive && state != "finalizing" { state = "draining" }
            } catch {
                if isActive && state != "finalizing" {
                    state = "stopUnconfirmed"
                    issue = L10n.text("正在确认追踪已结束")
                    if let lease { registry.markTraceStopUnconfirmed(lease) }
                    do { try await helper.stopTrace(sessionID:sessionID) }
                    catch { stopUnconfirmed = true }
                    try? await repository?.quality("tailFailure",count:1,at:Date())
                }
            }
        }
    }

    private func drain(_ id: String) async {
        var published = Date.distantPast
        while !Task.isCancelled {
            do {
                let payload = try await helper.drainTrace(sessionID:id,maximumRecordCount:TraceHelperProtocolConfiguration.maximumDrainRecordCount)
                if let endedAt = payload.captureEndedAt { report?.endedAt = endedAt }
                if let reason = payload.stopReason {
                    endReason = reason
                    issue = L10n.text("传输队列达到限制，已停止采集并保留报告")
                    requestStop(reason:reason)
                }
                try await capture?.consume(payload,at:Date())
                if !payload.isFinished { try await repository?.checkStorageBudget(root:root) }
                if Date().timeIntervalSince(published) >= 0.5 {
                    revision += 1; report?.snapshotAt = Date(); published = Date()
                }
                if payload.isFinished {
                    state = "finalizing"
                    await stopTask?.value
                    await deviceTask?.value
                    if let repository { report?.totals = try await repository.totals(DiskTraceQuery()) }
                    if !wantsStop, let exit = payload.exitCode, exit != 0 {
                        try await repository?.quality("helperFailure",count:1,at:Date())
                        endReason = "helperFailure"
                        issue = L10n.text("系统追踪异常结束")
                    }
                    finish(endReason ?? "durationLimit")
                    return
                }
                if payload.hasMoreRecords { await Task.yield() }
                else { try await Task.sleep(for:.milliseconds(80)) }
            } catch is CancellationError { return }
            catch DiskTraceError.storageLimit {
                issue = L10n.text("临时存储达到限制，已停止采集并保留报告")
                requestStop(reason:"storageLimit")
                // Continue draining without budget checks so buffered evidence is retained.
                await drainTailAfterLimit(id)
                return
            } catch {
                try? await repository?.quality("captureFailure",count:1,at:Date())
                issue = L10n.text("采集或存储中断，报告包含已保留的数据")
                do { try await helper.stopTrace(sessionID:id) }
                catch { stopUnconfirmed = true }
                await deviceTask?.value
                finish("captureFailure")
                return
            }
        }
    }

    private func drainTailAfterLimit(_ id: String) async {
        do {
            while true {
                let payload = try await helper.drainTrace(sessionID:id,maximumRecordCount:TraceHelperProtocolConfiguration.maximumDrainRecordCount)
                if let endedAt = payload.captureEndedAt { report?.endedAt = endedAt }
                try await capture?.consume(payload,at:Date())
                if payload.isFinished { break }
                try await Task.sleep(for:.milliseconds(50))
            }
            await stopTask?.value
            await deviceTask?.value
            if let repository { report?.totals = try await repository.totals(DiskTraceQuery()) }
            finish(endReason ?? "storageLimit")
        } catch {
            do { try await helper.stopTrace(sessionID:id) } catch { stopUnconfirmed = true }
            try? await repository?.quality("tailFailure",count:1,at:Date())
            await deviceTask?.value
            finish("captureFailure")
        }
    }

    func observe(_ snapshot: SystemSnapshot, applications: [String:DiskTraceProcess]) {
        guard state == "running", let capture else { return }
        if deviceQueueBytes > 32 * 1_024 * 1_024 {
            requestStop(reason:"queueLimit"); return
        }
        let bytes = snapshot.disks.count * 160 + snapshot.processes.count * 256
        deviceQueueBytes += bytes
        let previous = deviceTask
        deviceTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { deviceQueueBytes -= bytes }
            do {
                try await capture.applications(applications)
                if try await !capture.sample(snapshot) {
                    try await repository?.quality("targetDisconnected",count:1,at:snapshot.date)
                    requestStop(reason:"targetDisconnected")
                }
            } catch {
                issue = L10n.text("采集或存储中断，报告包含已保留的数据")
                requestStop(reason:"captureFailure")
            }
        }
    }

    private func fail(_ error: Error) {
        issue = L10n.errorDescription(error)
        finish("failed")
    }
    private func finish(_ reason: String) {
        if report?.endedAt == nil { report?.endedAt = Date() }
        report?.snapshotAt = Date(); report?.endReason = reason
        sessionID = nil; task = nil; stopTask = nil
        state = reason == "failed" ? "failed" : "completed"
        revision += 1
        if let lease { registry.releaseTrace(lease) }
        lease = nil
        if stopUnconfirmed { registry.markHelperBusyWithoutLocalLease() }
    }
    func waitUntilStopped() async {
        if !wantsStop { requestStop() }
        await task?.value
        await stopTask?.value
        await deviceTask?.value
    }
    func markSaved(revision: Int? = nil) { savedRevision = revision ?? self.revision }
}

@MainActor @Observable
final class DiskTraceCoordinator {
    private(set) var sessions: [DiskTraceSession] = []
    private(set) var error: String?
    let registry: TraceActivityRegistry
    let root: URL
    @ObservationIgnored private var cleanupTask: Task<Void,Never>?
    private let temporaryBase: URL
    var active: DiskTraceSession? { sessions.first { $0.isActive } }

    init(registry: TraceActivityRegistry) {
        self.registry = registry
        var namespace = "FindDiskKiller-DiskTrace-\(getuid())"
        #if DEBUG
        if ProcessInfo.processInfo.environment["FINDDISKKILLER_VALIDATION_INSTANCE"]?.isEmpty == false {
            namespace += "-validation-\(getpid())"
        }
        #endif
        temporaryBase = FileManager.default.temporaryDirectory.appendingPathComponent(namespace,isDirectory:true)
        root = temporaryBase.appendingPathComponent(UUID().uuidString,isDirectory:true)
    }

    func prepare() async {
        guard cleanupTask == nil else { await cleanupTask?.value; return }
        let root = root; let base = temporaryBase
        cleanupTask = Task {
            _ = await Task.detached(priority:.utility) {
                try? FileManager.default.createDirectory(at:base,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                for entry in (try? FileManager.default.contentsOfDirectory(at:base,includingPropertiesForKeys:nil)) ?? [] where entry != root {
                    try? FileManager.default.removeItem(at:entry)
                }
                try? FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            }.value
        }
        await cleanupTask?.value
    }
    func session(_ id: UUID) -> DiskTraceSession? { sessions.first { $0.id == id } }
    func create(_ launch: DiskTraceLaunch) -> DiskTraceSession {
        if let active { return active }
        let session = DiskTraceSession(launch:launch,registry:registry,root:root)
        sessions.insert(session,at:0)
        return session
    }
    func remove(_ session: DiskTraceSession) async {
        await session.waitUntilStopped()
        sessions.removeAll { $0.id == session.id }
        let directory = root.appendingPathComponent(session.id.uuidString)
        _ = await Task.detached { try? FileManager.default.removeItem(at:directory) }.value
    }
    func observe(_ snapshot: SystemSnapshot, processes: [ProcessActivity]) {
        guard let active else { return }
        var map: [String:DiskTraceProcess] = [:]
        for process in processes {
            for member in process.sessions {
                let key = "\(member.pid):\(member.startAbstime)"
                map[key] = DiskTraceProcess(id:key,name:process.name,pid:member.pid,startAbstime:member.startAbstime,
                    applicationID:process.appBundlePath,applicationName:process.appBundlePath == nil ? nil : process.name)
            }
        }
        for raw in snapshot.processes {
            let key = "\(raw.pid):\(raw.startAbstime)"
            if var process = map[key] { process.name = raw.name; map[key] = process }
            else { map[key] = DiskTraceProcess(id:key,name:raw.name,pid:raw.pid,startAbstime:raw.startAbstime) }
        }
        active.observe(snapshot,applications:map)
    }
    func stopAll(reason: String = "userStopped") async {
        for session in sessions where session.isActive { session.requestStop(reason:reason) }
        for session in sessions { await session.waitUntilStopped() }
    }
    func cleanup() async {
        await stopAll()
        sessions.removeAll()
        let root = root
        _ = await Task.detached { try? FileManager.default.removeItem(at:root) }.value
    }
    func importReport(from source: URL? = nil) async -> DiskTraceSession? {
        let url: URL
        if let source { url = source }
        else {
            let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.canChooseFiles = true
            panel.allowedContentTypes = [.diskTraceReport]; panel.treatsFilePackagesAsDirectories = false
            panel.allowsMultipleSelection = false
            guard await panel.begin() == .OK, let selected = panel.url else { return nil }
            url = selected
        }
        do {
            let root = root
            let imported = try await Task.detached(priority:.userInitiated) {
                let manifest = url.appendingPathComponent("manifest.json")
                let database = url.appendingPathComponent("trace.sqlite")
                let canonicalRoot = url.resolvingSymlinksInPath().standardizedFileURL
                for file in [manifest,database] {
                    let info = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
                    guard info.isRegularFile == true, info.isSymbolicLink != true,
                          file.resolvingSymlinksInPath().deletingLastPathComponent() == canonicalRoot,
                          Int64(info.fileSize ?? 0) <= DiskTraceRepository.sessionBudget else { throw DiskTraceError.invalidReport }
                }
                guard (try manifest.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0) <= 1_048_576 else { throw DiskTraceError.invalidReport }
                let data = try Data(contentsOf:manifest)
                var report = try JSONDecoder().decode(DiskTraceReport.self,from:data)
                guard report.schemaVersion == 1 else { throw DiskTraceError.unsupportedVersion }
                report.id = UUID()
                let folder = root.appendingPathComponent(report.id.uuidString,isDirectory:true)
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                let dbURL = folder.appendingPathComponent("trace.sqlite")
                do {
                    try FileManager.default.copyItem(at:database,to:dbURL)
                    let repository = try DiskTraceRepository(url:dbURL,readOnly:true)
                    report.totals = try await repository.totals(DiskTraceQuery())
                    return (report,repository)
                } catch { try? FileManager.default.removeItem(at:folder); throw error }
            }.value
            let session = DiskTraceSession(report:imported.0,repository:imported.1,registry:registry,root:root)
            sessions.insert(session,at:0); return session
        } catch { self.error = L10n.text("无法打开追踪报告，文件可能损坏或版本不受支持"); return nil }
    }
}

extension DiskTraceCoordinator {
    func confirmTermination() async -> Bool {
        guard sessions.contains(where: { $0.hasUnsavedResults || $0.isActive }) else { return true }
        let alert = NSAlert()
        alert.messageText = L10n.text("保存本次追踪报告？")
        alert.informativeText = L10n.text("退出会结束采集并清除未保存的临时报告。")
        alert.addButton(withTitle:L10n.text("保存并退出"))
        alert.addButton(withTitle:L10n.text("放弃并退出"))
        alert.addButton(withTitle:L10n.text("取消"))
        let choice = alert.runModal()
        if choice == .alertThirdButtonReturn { return false }
        await stopAll(reason:"applicationQuit")
        if choice == .alertSecondButtonReturn { return true }
        for session in sessions where session.hasUnsavedResults {
            guard let repository = session.repository,let report = session.report else { continue }
            do {
                guard try await DiskTraceExporter.save(repository:repository,report:report,query:DiskTraceQuery(),format:.report,fullPaths:true) else { return false }
                session.markSaved()
            } catch { self.error = L10n.text("无法保存或导出报告，请检查目标位置和可用空间");return false }
        }
        return true
    }
}
