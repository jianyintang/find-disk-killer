import Foundation
import FindDiskKillerTraceProtocol
import Testing
@testable import FindDiskKillerTraceHelper

@Test(arguments:[
    "read","pread","readv","preadv","read_nocancel","pread_nocancel","readv_nocancel","preadv_nocancel",
    "write","pwrite","writev","pwritev","write_nocancel","pwrite_nocancel","writev_nocancel","pwritev_nocancel",
    "RdData","RdData_nocancel","WrData","WrData_nocancel","RdMeta","WrMeta","RdMetaCS","WrMetaCS",
    "access","eaccess","faccessat","fsgetpath","getattrlist","getattrlistat","getattrlistbulk",
    "getdirentries","getdirentries64","getxattr","listxattr","lstat","lstat64","open","open_nocancel",
    "openat","openat_nocancel","readlink","readlinkat","searchfs","stat","stat64","statfs","close","close_nocancel",
    "RdData[AT1]","*pread","(write)"
])
func diskTraceOperationSelectionRetainsAnalyzedAndDescriptorCalls(_ operation:String) {
    #expect(DiskTraceRecordSelection.includes("12:34:56.123456 \(operation) F=4 B=0x100 /tmp/file 0.000001 sample.42"))
}

@Test func diskTraceOperationSelectionKeepsDiagnosticsWithoutSamplingAnalyzedCalls() {
    for line in ["","fs_usage: trace buffer lost events","TIMESTAMP OPERATION PATH","12:34:56.123456 read","invalid-time pread F=4 /tmp/a 0.000001 app.42"] {
        #expect(DiskTraceRecordSelection.includes(line))
    }
    for operation in ["fcntl","ioctl","select","fsync","mmap"] {
        #expect(!DiskTraceRecordSelection.includes("12:34:56.123456 \(operation) F=4 0.000001 app.42"))
    }
}

private final class FakeTraceSession: TraceSessionManaging, @unchecked Sendable {
    let id = UUID().uuidString
    private let lock = NSLock()
    private let onTermination: @Sendable (String) -> Void
    private var running = true
    private var buffered: [TraceHelperRecord] = []
    private(set) var stopCount = 0
    private(set) var forceStopCount = 0

    init(onTermination: @escaping @Sendable (String) -> Void) {
        self.onTermination = onTermination
    }

    var isRunning: Bool { lock.withLock { running } }
    var isFinished: Bool { !isRunning }

    func stop() {
        lock.withLock { stopCount += 1 }
    }

    func forceStopIfNeeded() {
        let shouldFinish = lock.withLock {
            forceStopCount += 1
            return running
        }
        if shouldFinish { finish() }
    }

    func stopAndWait() {
        stop()
        finish()
    }

    func enqueue(_ records: [TraceHelperRecord]) { lock.withLock { buffered += records } }
    func drain(maximumRecordCount: Int) -> TraceHelperDrainPayload {
        lock.withLock {
            let rows = Array(buffered.prefix(maximumRecordCount)); buffered.removeFirst(rows.count)
            return TraceHelperDrainPayload(records:rows,droppedRecordCount:0,hasMoreRecords:!buffered.isEmpty,isFinished:!running && buffered.isEmpty,exitCode:running ? nil : 0)
        }
    }

    func finish() {
        let shouldNotify = lock.withLock {
            guard running else { return false }
            running = false
            return true
        }
        if shouldNotify { onTermination(id) }
    }
}

private final class SessionHarness: @unchecked Sendable {
    private let lock = NSLock()
    private var storedSession: FakeTraceSession?

    var session: FakeTraceSession? { lock.withLock { storedSession } }

    func make(onTermination: @escaping @Sendable (String) -> Void) -> FakeTraceSession {
        let session = FakeTraceSession(onTermination: onTermination)
        lock.withLock { storedSession = session }
        return session
    }
}

private final class ReplyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValues: [String] = []
    var values: [String] { lock.withLock { storedValues } }
    func append(_ value: String) { lock.withLock { storedValues.append(value) } }
}

private func makeService() -> (TraceHelperService, SessionHarness) {
    let harness = SessionHarness()
    let service = TraceHelperService { _, _, onTermination in
        harness.make(onTermination: onTermination)
    }
    return (service, harness)
}

private func start(_ connection: TraceHelperConnection) async -> (String, String) {
    await withCheckedContinuation { continuation in
        connection.startTrace(
            maximumDurationSeconds: 60,
            processIdentifiers: [NSNumber(value: 123)]
        ) { sessionID, status in
            continuation.resume(returning: (sessionID as String, status as String))
        }
    }
}

private func startSystem(_ connection: TraceHelperConnection) async -> (String, String) {
    await withCheckedContinuation { continuation in
        connection.startSystemTrace(maximumDurationSeconds: 60) { sessionID, status in
            continuation.resume(returning: (sessionID as String, status as String))
        }
    }
}

private func ping(_ connection: TraceHelperConnection) async -> String {
    await withCheckedContinuation { continuation in
        connection.ping(
            clientProtocolVersion: NSNumber(value: TraceHelperProtocolConfiguration.version)
        ) { _, status in
            continuation.resume(returning: status as String)
        }
    }
}

private func drain(_ connection: TraceHelperConnection, sessionID: String) async -> String {
    await withCheckedContinuation { continuation in
        connection.drainTrace(sessionID: sessionID as NSString, maximumRecordCount: 10) {
            _, status in
            continuation.resume(returning: status as String)
        }
    }
}

@Test
func ownerControlsSession() async throws {
    let (service, harness) = makeService()
    let owner = TraceHelperConnection(service: service)
    let observer = TraceHelperConnection(service: service)
    let started = await start(owner)
    #expect(started.1 == "started")
    #expect(await ping(observer) == "busy")

    #expect(await drain(observer, sessionID: started.0) == "invalid-session")
    observer.clientDisconnected()
    try await Task.sleep(for: .milliseconds(30))
    #expect(harness.session?.stopCount == 0)
    #expect(await ping(owner) == "busy")

    owner.clientDisconnected()
    try await Task.sleep(for: .milliseconds(30))
    #expect(harness.session?.stopCount == 1)
    #expect(await ping(observer) == "busy")
    harness.session?.finish()
    try await Task.sleep(for: .milliseconds(30))
    #expect(await ping(observer) == "ready")
}

@Test
func systemTraceStartsWithoutProcessIdentifiers() async throws {
    let (service, harness) = makeService()
    let owner = TraceHelperConnection(service: service)

    let started = await startSystem(owner)

    #expect(started.1 == "started")
    #expect(harness.session != nil)
    harness.session?.finish()
}

@Test
func stopRepliesWaitForExit() async throws {
    let (service, harness) = makeService()
    let owner = TraceHelperConnection(service: service)
    let started = await start(owner)
    let replies = ReplyRecorder()

    owner.stopTrace(sessionID: started.0 as NSString) { status in
        replies.append(status as String)
    }
    owner.stopTrace(sessionID: started.0 as NSString) { status in
        replies.append(status as String)
    }
    try await Task.sleep(for: .milliseconds(30))
    #expect(replies.values.isEmpty)
    #expect(await ping(owner) == "busy")

    harness.session?.finish()
    try await Task.sleep(for: .milliseconds(30))
    #expect(replies.values == ["stopped", "stopped"])
    #expect(await ping(owner) == "ready")
}

@Test
func naturalExitRemainsDrainable() async throws {
    let (service, harness) = makeService()
    let owner = TraceHelperConnection(service: service)
    let started = await start(owner)

    harness.session?.finish()
    try await Task.sleep(for: .milliseconds(30))
    #expect(await ping(owner) == "busy")
    #expect(await drain(owner, sessionID: started.0) == "ready")
    #expect(await ping(owner) == "ready")
}

@Test
func forceStopPrecedesReply() async throws {
    let (service, harness) = makeService()
    let owner = TraceHelperConnection(service: service)
    let started = await start(owner)
    let replies = ReplyRecorder()

    owner.stopTrace(sessionID: started.0 as NSString) { status in
        replies.append(status as String)
    }
    try await Task.sleep(for: .seconds(2.2))

    #expect(harness.session?.forceStopCount == 1)
    #expect(replies.values == ["stopped"])
    #expect(await ping(owner) == "ready")
}

@Test func finishRetainsTailUntilOwnerDrains() async throws {
    let (service,harness) = makeService()
    let owner = TraceHelperConnection(service:service)
    let started = await startSystem(owner)
    harness.session?.enqueue((0..<25).map { TraceHelperRecord(line:"tail-\($0)",process:nil) })
    let replies = ReplyRecorder()
    owner.finishTrace(sessionID:started.0 as NSString) { status in replies.append(status as String) }
    try await Task.sleep(for:.milliseconds(30))
    #expect(replies.values.isEmpty)
    harness.session?.finish()
    try await Task.sleep(for:.milliseconds(30))
    #expect(replies.values == ["stopped"])
    #expect(await ping(owner) == "busy")
    var retained: [TraceHelperRecord] = []
    for _ in 0..<3 {
        let payload: TraceHelperDrainPayload = try await withCheckedThrowingContinuation { continuation in
            owner.drainTrace(sessionID:started.0 as NSString,maximumRecordCount:10) { data,status in
                do { continuation.resume(returning:try JSONDecoder().decode(TraceHelperDrainPayload.self,from:data as Data)) }
                catch { continuation.resume(throwing:error) }
            }
        }
        retained += payload.records
    }
    #expect(retained.count == 25)
    #expect(retained.last?.line == "tail-24")
    #expect(await ping(owner) == "ready")
}

@Test func diskTraceRealPipeRetainsFinalLineAfterEOF() async throws {
    let session = try TraceSession(maximumDurationSeconds:60,processIdentifiers:nil,
        executableURL:URL(fileURLWithPath:"/usr/bin/printf"),arguments:["first\nsecond\nlast-without-newline"],
        onTermination:{ _ in })
    defer { session.stopAndWait() }
    let deadline = ContinuousClock.now.advanced(by:.seconds(5))
    var lines:[String] = []
    var finished = false
    var drops:UInt64 = 0
    var captureEndedAt:Date?
    while ContinuousClock.now < deadline {
        let payload = session.drain(maximumRecordCount:1)
        captureEndedAt = payload.captureEndedAt ?? captureEndedAt
        lines += payload.records.map(\.line); drops += payload.droppedRecordCount
        if payload.isFinished { finished = true; break }
        try await Task.sleep(for:.milliseconds(10))
    }
    #expect(finished)
    #expect(lines == ["first","second","last-without-newline"])
    #expect(drops == 0)
    #expect(captureEndedAt != nil)
    #expect(captureEndedAt.map { $0 <= Date() } == true)
}

@Test func diskTraceRealPipeDrainsBufferedOutputAfterStop() async throws {
    let script = "trap 'printf final-tail; exit 0' TERM; printf 'ready\\n'; while :; do sleep 0.02; done"
    let session = try TraceSession(maximumDurationSeconds:60,processIdentifiers:nil,
        executableURL:URL(fileURLWithPath:"/bin/sh"),arguments:["-c",script],onTermination:{ _ in })
    defer { session.stopAndWait() }
    var lines:[String] = []
    let readyDeadline = ContinuousClock.now.advanced(by:.seconds(3))
    while !lines.contains("ready") && ContinuousClock.now < readyDeadline {
        lines += session.drain(maximumRecordCount:10).records.map(\.line)
        try await Task.sleep(for:.milliseconds(10))
    }
    #expect(lines == ["ready"])
    session.stop()
    let deadline = ContinuousClock.now.advanced(by:.seconds(4))
    var finished = false
    while ContinuousClock.now < deadline {
        let payload = session.drain(maximumRecordCount:10)
        lines += payload.records.map(\.line)
        #expect(payload.droppedRecordCount == 0)
        if payload.isFinished { finished = true; break }
        try await Task.sleep(for:.milliseconds(10))
    }
    #expect(finished)
    #expect(lines.first == "ready")
    #expect(lines.last == "final-tail")
    #expect(lines.filter { $0 == "final-tail" }.count == 1)
}
