import CFindDiskKillerTrace
import Darwin
import Foundation
import FindDiskKillerTraceProtocol

private enum TraceHelperStatus {
    static let ready = "ready"
    static let started = "started"
    static let stopped = "stopped"
    static let busy = "busy"
    static let invalidSession = "invalid-session"
    static let invalidRequest = "invalid-request"
    static let launchFailed = "launch-failed"
    static let encodingFailed = "encoding-failed"
}

private final class XPCReply<Value>: @unchecked Sendable {
    private let callback: (Value) -> Void

    init(_ callback: @escaping (Value) -> Void) {
        self.callback = callback
    }

    func callAsFunction(_ value: Value) {
        callback(value)
    }
}

private final class TraceProcessResolver: @unchecked Sendable {
    private struct CachedIdentity {
        let identity: TraceHelperProcessIdentity?
        let expiresAt: ContinuousClock.Instant
    }

    private let lock = NSLock()
    private var cache: [UInt64: CachedIdentity] = [:]
    private let clock = ContinuousClock()
    /// Process-scoped traces provide a bounded PID list. A system trace uses
    /// nil and resolves the thread against the current process table so
    /// descriptor-only fs_usage rows retain a usable process identity.
    private let processIdentifiers: [Int32]?

    init(processIdentifiers: [Int32]?) {
        self.processIdentifiers = processIdentifiers
    }

    func identity(for threadID: UInt64) -> TraceHelperProcessIdentity? {
        let now = clock.now
        lock.lock()
        if let cached = cache[threadID], cached.expiresAt > now {
            lock.unlock()
            if let expected = cached.identity {
                var current = FDKTraceProcessIdentity()
                var pid = expected.pid
                if fdk_trace_resolve_thread_in_processes(threadID,&pid,1,&current) == 1,
                   current.start_abstime == expected.startAbstime { return expected }
                // A dead process or reused PID/TID must resolve afresh.
            } else { return nil }
        } else { lock.unlock() }

        var raw = FDKTraceProcessIdentity()
        let resolved: Bool
        if let processIdentifiers {
            resolved = processIdentifiers.withUnsafeBufferPointer { identifiers in
                fdk_trace_resolve_thread_in_processes(
                    threadID,
                    identifiers.baseAddress,
                    Int32(identifiers.count),
                    &raw
                ) == 1
            }
        } else {
            resolved = fdk_trace_resolve_thread(threadID, &raw) == 1
        }
        let identity: TraceHelperProcessIdentity? = if resolved {
            TraceHelperProcessIdentity(
                pid: raw.pid,
                startAbstime: raw.start_abstime,
                displayName: withUnsafeBytes(of: raw.name) { bytes in
                    let end = bytes.firstIndex(of: 0) ?? bytes.endIndex
                    return String(decoding: bytes[..<end], as: UTF8.self)
                }
            )
        } else {
            nil
        }

        lock.lock()
        cache[threadID] = CachedIdentity(
            identity: identity,
            expiresAt: now.advanced(by: resolved ? .seconds(30) : .seconds(2))
        )
        if cache.count > 4_096 {
            cache = cache.filter { $0.value.expiresAt > now }
            let excess = cache.count - 4_096
            if excess > 0 {
                for key in cache.keys.prefix(excess) {
                    cache.removeValue(forKey: key)
                }
            }
        }
        lock.unlock()
        return identity
    }
}

protocol TraceSessionManaging: AnyObject, Sendable {
    var id: String { get }
    var isRunning: Bool { get }
    var isFinished: Bool { get }
    func stop()
    func forceStopIfNeeded()
    func stopAndWait()
    func discardBufferedOutput()
    func drain(maximumRecordCount: Int) -> TraceHelperDrainPayload
}

extension TraceSessionManaging {
    func discardBufferedOutput() {}
}

final class TraceSession: TraceSessionManaging, @unchecked Sendable {
    private static let maximumBufferedBytes = 32 * 1_024 * 1_024
    private static let maximumLineBytes = 32 * 1_024

    let id = UUID().uuidString
    let process: Process
    private let output: Pipe
    private let resolver: TraceProcessResolver?
    private let selectsReportOperations: Bool
    private let lock = NSCondition()
    private var pressureStop = false
    private var discardsOutput = false
    private var pendingBytes = Data()
    private var records: [TraceHelperRecord] = []
    private var recordHead = 0
    private var bufferedBytes = 0
    private var droppedRecordCount: UInt64 = 0
    private var excludedOperationCount: UInt64 = 0
    private let ingestionQueue = DispatchQueue(label: "com.jianyintang.trace.ingestion")
    private var outputEnded = false
    private var processEnded = false
    private var finished = false
    private var exitCode: Int32?
    private var captureEndedAt: Date?
    private let onTermination: @Sendable (String) -> Void

    init(
        maximumDurationSeconds: Int,
        processIdentifiers: [Int32]?,
        executableURL: URL? = nil,
        arguments: [String]? = nil,
        onTermination: @escaping @Sendable (String) -> Void
    ) throws {
        process = Process()
        output = Pipe()
        resolver = executableURL == nil ? TraceProcessResolver(processIdentifiers: processIdentifiers) : nil
        selectsReportOperations = executableURL == nil && processIdentifiers == nil
        self.onTermination = onTermination
        process.executableURL = executableURL ?? URL(fileURLWithPath: "/usr/bin/fs_usage")
        process.arguments = arguments ?? ([
            "-w", "-f", "filesys", "-t", String(maximumDurationSeconds)
        ] + (processIdentifiers ?? []).map(String.init))
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "C",
            "LC_ALL": "C"
        ]
        process.standardOutput = output
        process.standardError = output

        let output = self.output
        ingestionQueue.async { [weak self] in
            while true {
                let data = output.fileHandleForReading.availableData
                guard let self else { return }
                if data.isEmpty {
                    self.lock.lock()
                    let tail = self.pendingBytes
                    self.pendingBytes.removeAll()
                    self.lock.unlock()
                    if !tail.isEmpty {
                        if tail.count <= Self.maximumLineBytes, let line = String(data:tail,encoding:.utf8) {
                            self.append(line:line)
                        } else { self.markDropped() }
                    }
                    self.lock.lock()
                    self.outputEnded = true
                    self.finished = self.processEnded
                    let notify = self.finished
                    self.lock.unlock()
                    if notify { self.onTermination(self.id) }
                    return
                }
                self.consume(data)
            }
        }
        process.terminationHandler = { [weak self] process in
            guard let self else { return }
            self.lock.lock()
            self.processEnded = true
            self.finished = self.outputEnded
            self.exitCode = process.terminationStatus
            self.captureEndedAt = Date()
            let notify = self.finished
            self.lock.unlock()
            if notify { self.onTermination(self.id) }
        }
        do {
            try process.run()
            try? output.fileHandleForWriting.close()
        } catch {
            try? output.fileHandleForWriting.close()
            throw error
        }
    }

    var isRunning: Bool { process.isRunning }
    var isFinished: Bool { lock.withLock { finished } }

    func stop() {
        if process.isRunning {
            process.terminate()
        }
    }

    func forceStopIfNeeded() {
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }

    func stopAndWait() {
        discardBufferedOutput()
        stop()
        let forceStop = DispatchWorkItem { [weak self] in
            self?.forceStopIfNeeded()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + .seconds(2),
            execute: forceStop
        )
        process.waitUntilExit()
        forceStop.cancel()
    }

    func discardBufferedOutput() {
        lock.lock()
        discardsOutput = true
        records.removeAll(); recordHead = 0; bufferedBytes = 0
        pendingBytes.removeAll()
        lock.broadcast()
        lock.unlock()
    }

    func drain(maximumRecordCount: Int) -> TraceHelperDrainPayload {
        lock.lock()
        defer { lock.unlock() }
        let availableCount = min(maximumRecordCount, records.count - recordHead)
        var count = 0
        var byteCount = 0
        while count < availableCount {
            let nextSize = records[recordHead + count].line.utf8.count + 128
            if count > 0,
               byteCount + nextSize > TraceHelperProtocolConfiguration.maximumDrainSourceBytes {
                break
            }
            byteCount += nextSize
            count += 1
        }
        let end = recordHead + count
        let drained = Array(records[recordHead..<end])
        if count > 0 {
            for record in drained {
                bufferedBytes -= record.line.utf8.count
            }
            recordHead = end
            compactRecordsIfNeeded()
        }
        lock.broadcast()
        let dropped = droppedRecordCount
        droppedRecordCount = 0
        let excluded = excludedOperationCount
        excludedOperationCount = 0
        return TraceHelperDrainPayload(
            records: drained,
            droppedRecordCount: dropped,
            hasMoreRecords: recordHead < records.count,
            isFinished: finished && recordHead == records.count,
            exitCode: exitCode,
            stopReason: pressureStop ? "queueLimit" : nil,
            captureEndedAt: captureEndedAt,
            excludedOperationCount: excluded
        )
    }

    private func consume(_ data: Data) {
        lock.lock()
        if discardsOutput { lock.unlock(); return }
        pendingBytes.append(data)
        var lines: [Data] = []
        while let newline = pendingBytes.firstIndex(of: 0x0A) {
            lines.append(pendingBytes[..<newline])
            pendingBytes.removeSubrange(...newline)
        }
        if pendingBytes.count > Self.maximumLineBytes {
            pendingBytes.removeAll(keepingCapacity: true)
            droppedRecordCount = adding(droppedRecordCount, 1)
        }
        lock.unlock()

        for data in lines {
            guard data.count <= Self.maximumLineBytes,
                  let line = String(data: data, encoding: .utf8)
            else {
                markDropped()
                continue
            }
            append(line: line)
        }
    }

    private func append(line: String) {
        if selectsReportOperations && !DiskTraceRecordSelection.includes(line) {
            lock.withLock { excludedOperationCount = adding(excludedOperationCount,1) }
            return
        }
        let processIdentity = resolver.flatMap { resolver in
            Self.threadID(in: line).flatMap(resolver.identity)
        }
        let record = TraceHelperRecord(line: line, process: processIdentity)
        let byteCount = line.utf8.count

        lock.lock()
        if discardsOutput { lock.unlock(); return }
        if bufferedBytes + byteCount > Self.maximumBufferedBytes, !pressureStop {
            pressureStop = true
            lock.unlock()
            stop()
            DispatchQueue.global(qos:.utility).asyncAfter(deadline:.now()+2) { [weak self] in self?.forceStopIfNeeded() }
            lock.lock()
        }
        // Keep every accepted line, including pipe tail, while the client drains.
        // A missing client cannot retain a helper forever.
        let deadline = Date().addingTimeInterval(60)
        while !discardsOutput && bufferedBytes + byteCount > Self.maximumBufferedBytes {
            if !lock.wait(until:deadline) {
                droppedRecordCount = adding(droppedRecordCount,1)
                lock.unlock()
                return
            }
        }
        guard !discardsOutput else { lock.unlock(); return }
        records.append(record)
        bufferedBytes += byteCount
        compactRecordsIfNeeded()
        lock.unlock()
    }

    private func markDropped() {
        lock.lock()
        droppedRecordCount = adding(droppedRecordCount, 1)
        lock.unlock()
    }

    private func adding(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let result = lhs.addingReportingOverflow(rhs)
        return result.overflow ? UInt64.max : result.partialValue
    }

    private func compactRecordsIfNeeded() {
        guard recordHead > 4_096,
              recordHead >= records.count / 2
        else { return }
        records.removeFirst(recordHead)
        recordHead = 0
    }

    private static func threadID(in line: String) -> UInt64? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let finalField = trimmed.split(whereSeparator: \Character.isWhitespace).last,
              let separator = finalField.lastIndex(of: ".")
        else { return nil }
        return UInt64(finalField[finalField.index(after: separator)...])
    }
}

final class TraceHelperService: @unchecked Sendable {
    typealias SessionFactory = @Sendable (
        Int,
        [Int32]?,
        @escaping @Sendable (String) -> Void
    ) throws -> any TraceSessionManaging

    private let queue = DispatchQueue(label: "com.jianyintang.FindDiskKiller.TraceHelper.session")
    private let sessionFactory: SessionFactory
    private var session: (any TraceSessionManaging)?
    private var sessionOwnerID: UUID?
    private var stoppingSessionID: String?
    private var pendingStopReplies: [XPCReply<NSString>] = []
    private var forceStopWorkItem: DispatchWorkItem?
    private var retainsTail = false
    private var tailExpiry: DispatchWorkItem?

    init(sessionFactory: @escaping SessionFactory = { duration, identifiers, onTermination in
        try TraceSession(
            maximumDurationSeconds: duration,
            processIdentifiers: identifiers,
            onTermination: onTermination
        )
    }) {
        self.sessionFactory = sessionFactory
    }

    func clientDisconnected(_ clientID: UUID) {
        queue.async {
            guard self.sessionOwnerID == clientID,
                  let session = self.session else { return }
            self.retainsTail = false
            session.discardBufferedOutput()
            self.beginStopping(session)
        }
    }

    func shutdown() {
        let activeSession = queue.sync { session }
        activeSession?.stopAndWait()
    }

    func ping(
        clientProtocolVersion: NSNumber,
        withReply reply: @escaping (NSNumber, NSString) -> Void
    ) {
        let replyBox = XPCReply<(NSNumber, NSString)> { reply($0.0, $0.1) }
        queue.async {
            let status: String
            if clientProtocolVersion.intValue != TraceHelperProtocolConfiguration.version {
                status = "protocol-mismatch"
            } else if self.session != nil || self.stoppingSessionID != nil {
                status = TraceHelperStatus.busy
            } else {
                status = TraceHelperStatus.ready
            }
            replyBox((
                NSNumber(value: TraceHelperProtocolConfiguration.version),
                status as NSString
            ))
        }
    }

    func startTrace(
        clientID: UUID,
        maximumDurationSeconds: NSNumber,
        processIdentifiers: NSArray,
        withReply reply: @escaping (NSString, NSString) -> Void
    ) {
        let requestedDuration = maximumDurationSeconds.intValue
        let rawIdentifiers = processIdentifiers.compactMap { ($0 as? NSNumber)?.int64Value }
        let originalIdentifierCount = processIdentifiers.count
        let replyBox = XPCReply<(NSString, NSString)> { reply($0.0, $0.1) }
        queue.async {
            guard let duration = TraceHelperProtocolConfiguration.validatedDuration(
                requestedDuration
            ), let identifiers = TraceHelperProtocolConfiguration.validatedProcessIdentifiers(
                rawIdentifiers.map(NSNumber.init(value:))
            ), identifiers.count == originalIdentifierCount else {
                replyBox(("" as NSString, TraceHelperStatus.invalidRequest as NSString))
                return
            }
            if let session = self.session {
                replyBox((session.id as NSString, TraceHelperStatus.busy as NSString))
                return
            }
            guard self.stoppingSessionID == nil else {
                replyBox(("" as NSString, TraceHelperStatus.busy as NSString))
                return
            }
            do {
                let session = try self.sessionFactory(
                    duration,
                    identifiers,
                    { [weak self] sessionID in
                        self?.queue.async { [weak self] in
                            self?.sessionDidTerminate(sessionID)
                        }
                    }
                )
                self.session = session
                self.sessionOwnerID = clientID
                replyBox((session.id as NSString, TraceHelperStatus.started as NSString))
            } catch {
                self.session = nil
                replyBox(("" as NSString, TraceHelperStatus.launchFailed as NSString))
            }
        }
    }

    func startSystemTrace(
        clientID: UUID,
        maximumDurationSeconds: NSNumber,
        withReply reply: @escaping (NSString, NSString) -> Void
    ) {
        let requestedDuration = maximumDurationSeconds.intValue
        let replyBox = XPCReply<(NSString, NSString)> { reply($0.0, $0.1) }
        queue.async {
            guard let duration = TraceHelperProtocolConfiguration.validatedDuration(
                requestedDuration
            ) else {
                replyBox(("" as NSString, TraceHelperStatus.invalidRequest as NSString))
                return
            }
            if let session = self.session {
                replyBox((session.id as NSString, TraceHelperStatus.busy as NSString))
                return
            }
            guard self.stoppingSessionID == nil else {
                replyBox(("" as NSString, TraceHelperStatus.busy as NSString))
                return
            }
            do {
                let session = try self.sessionFactory(
                    duration,
                    nil,
                    { [weak self] sessionID in
                        self?.queue.async { [weak self] in
                            self?.sessionDidTerminate(sessionID)
                        }
                    }
                )
                self.session = session
                self.sessionOwnerID = clientID
                replyBox((session.id as NSString, TraceHelperStatus.started as NSString))
            } catch {
                self.session = nil
                replyBox(("" as NSString, TraceHelperStatus.launchFailed as NSString))
            }
        }
    }

    func drainTrace(
        clientID: UUID,
        sessionID: NSString,
        maximumRecordCount: NSNumber,
        withReply reply: @escaping (NSData, NSString) -> Void
    ) {
        let requestedSessionID = sessionID as String
        let requestedRecordCount = maximumRecordCount.intValue
        let replyBox = XPCReply<(NSData, NSString)> { reply($0.0, $0.1) }
        queue.async {
            guard self.sessionOwnerID == clientID,
                  let session = self.session,
                  session.id == requestedSessionID else {
                replyBox((NSData(), TraceHelperStatus.invalidSession as NSString))
                return
            }
            let count = TraceHelperProtocolConfiguration.boundedDrainRecordCount(
                requestedRecordCount
            )
            self.tailExpiry?.cancel()
            if self.retainsTail { self.scheduleTailExpiry(session.id) }
            let payload = session.drain(maximumRecordCount: count)
            guard let data = try? JSONEncoder().encode(payload) else {
                replyBox((NSData(), TraceHelperStatus.encodingFailed as NSString))
                return
            }
            replyBox((data as NSData, TraceHelperStatus.ready as NSString))
            if payload.isFinished, self.stoppingSessionID == nil {
                self.session = nil
                self.sessionOwnerID = nil
                self.retainsTail = false
                self.tailExpiry?.cancel()
            }
        }
    }

    func finishTrace(clientID: UUID, sessionID: NSString,
                     withReply reply: @escaping (NSString) -> Void) {
        let requestedID = sessionID as String
        let replyBox = XPCReply<NSString>(reply)
        queue.async {
            guard self.sessionOwnerID == clientID, let session = self.session,
                  session.id == requestedID else {
                replyBox(TraceHelperStatus.invalidSession as NSString)
                return
            }
            self.retainsTail = true
            self.pendingStopReplies.append(replyBox)
            self.beginStopping(session)
        }
    }

    private func scheduleTailExpiry(_ id: String) {
        tailExpiry?.cancel()
        let expiry = DispatchWorkItem { [weak self] in
            guard let self, self.session?.id == id, self.stoppingSessionID == nil else { return }
            self.session = nil
            self.sessionOwnerID = nil
            self.retainsTail = false
        }
        tailExpiry = expiry
        queue.asyncAfter(deadline: .now() + .seconds(60), execute: expiry)
    }

    func stopTrace(
        clientID: UUID,
        sessionID: NSString,
        withReply reply: @escaping (NSString) -> Void
    ) {
        let requestedSessionID = sessionID as String
        let replyBox = XPCReply<NSString>(reply)
        queue.async {
            guard self.sessionOwnerID == clientID,
                  let session = self.session,
                  session.id == requestedSessionID else {
                replyBox(TraceHelperStatus.invalidSession as NSString)
                return
            }
            self.retainsTail = false
            session.discardBufferedOutput()
            self.pendingStopReplies.append(replyBox)
            self.beginStopping(session)
        }
    }

    private func beginStopping(_ session: any TraceSessionManaging) {
        guard stoppingSessionID == nil else { return }
        stoppingSessionID = session.id
        if session.isRunning {
            session.stop()
            let sessionID = session.id
            let forceStop = DispatchWorkItem { [weak self, weak session] in
                guard let self, let session,
                      self.stoppingSessionID == sessionID else { return }
                session.forceStopIfNeeded()
            }
            forceStopWorkItem = forceStop
            queue.asyncAfter(deadline: .now() + .seconds(2), execute: forceStop)
        } else if session.isFinished {
            completeStop(session.id)
        }
    }

    private func sessionDidTerminate(_ sessionID: String) {
        guard session?.id == sessionID else { return }
        if stoppingSessionID == sessionID {
            completeStop(sessionID)
        } else {
            retainsTail = true
            scheduleTailExpiry(sessionID)
        }
    }

    private func completeStop(_ sessionID: String) {
        guard session?.id == sessionID, stoppingSessionID == sessionID else { return }
        forceStopWorkItem?.cancel()
        forceStopWorkItem = nil
        if retainsTail {
            scheduleTailExpiry(sessionID)
        } else {
            session = nil
            sessionOwnerID = nil
        }
        stoppingSessionID = nil
        let replies = pendingStopReplies
        pendingStopReplies.removeAll()
        for reply in replies {
            reply(TraceHelperStatus.stopped as NSString)
        }
    }
}

final class TraceHelperConnection: NSObject, TraceHelperXPCProtocol, @unchecked Sendable {
    let clientID = UUID()
    private let service: TraceHelperService

    init(service: TraceHelperService) {
        self.service = service
    }

    func clientDisconnected() {
        service.clientDisconnected(clientID)
    }

    func ping(
        clientProtocolVersion: NSNumber,
        withReply reply: @escaping (NSNumber, NSString) -> Void
    ) {
        service.ping(clientProtocolVersion: clientProtocolVersion, withReply: reply)
    }

    func startTrace(
        maximumDurationSeconds: NSNumber,
        processIdentifiers: NSArray,
        withReply reply: @escaping (NSString, NSString) -> Void
    ) {
        service.startTrace(
            clientID: clientID,
            maximumDurationSeconds: maximumDurationSeconds,
            processIdentifiers: processIdentifiers,
            withReply: reply
        )
    }

    func startSystemTrace(
        maximumDurationSeconds: NSNumber,
        withReply reply: @escaping (NSString, NSString) -> Void
    ) {
        service.startSystemTrace(
            clientID: clientID,
            maximumDurationSeconds: maximumDurationSeconds,
            withReply: reply
        )
    }

    func drainTrace(
        sessionID: NSString,
        maximumRecordCount: NSNumber,
        withReply reply: @escaping (NSData, NSString) -> Void
    ) {
        service.drainTrace(
            clientID: clientID,
            sessionID: sessionID,
            maximumRecordCount: maximumRecordCount,
            withReply: reply
        )
    }

    func finishTrace(sessionID: NSString, withReply reply: @escaping (NSString) -> Void) {
        service.finishTrace(clientID: clientID, sessionID: sessionID, withReply: reply)
    }

    func stopTrace(
        sessionID: NSString,
        withReply reply: @escaping (NSString) -> Void
    ) {
        service.stopTrace(clientID: clientID, sessionID: sessionID, withReply: reply)
    }
}

private final class TraceHelperListenerDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let service = TraceHelperService()

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        guard connection.effectiveUserIdentifier != 0 else { return false }

        let client = TraceHelperConnection(service: service)
        connection.exportedInterface = NSXPCInterface(with: TraceHelperXPCProtocol.self)
        connection.exportedObject = client
        connection.invalidationHandler = { [client] in
            client.clientDisconnected()
        }
        connection.activate()
        return true
    }

    func shutdown() {
        service.shutdown()
    }
}

@main
private enum TraceHelperMain {
    static func main() {
        var serviceName = TraceHelperProtocolConfiguration.machServiceName
        var clientRequirement = TraceHelperProtocolConfiguration.appCodeSigningRequirement
        #if DEBUG
        var validationClientPID: pid_t?
        #endif
        #if DEBUG
        if CommandLine.arguments.count > 1 {
            let arguments = CommandLine.arguments
            guard geteuid() == 0, arguments.count == 4,
                  arguments[1] == "--validation-client-cdhash",
                  arguments[2].count == 40,
                  arguments[2].allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let pid = pid_t(arguments[3]), pid > 1 else { exit(EX_USAGE) }
            serviceName = "com.jianyintang.FindDiskKiller.TraceHelper.validation"
            clientRequirement = "cdhash H\"\(arguments[2])\""
            validationClientPID = pid
        }
        #endif
        let listener = NSXPCListener(machServiceName: serviceName)
        listener.setConnectionCodeSigningRequirement(clientRequirement)

        let delegate = TraceHelperListenerDelegate()
        listener.delegate = delegate
        listener.activate()

        signal(SIGTERM, SIG_IGN)
        let terminationSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        terminationSource.setEventHandler {
            delegate.shutdown()
            exit(EXIT_SUCCESS)
        }
        terminationSource.resume()
        #if DEBUG
        let validationLifetime = DispatchSource.makeTimerSource(queue: .main)
        if let pid = validationClientPID {
            let deadline = Date().addingTimeInterval(7_200)
            validationLifetime.schedule(deadline: .now() + 2, repeating: 2)
            validationLifetime.setEventHandler {
                if kill(pid, 0) != 0 || Date() >= deadline {
                    delegate.shutdown()
                    exit(EXIT_SUCCESS)
                }
            }
        }
        validationLifetime.resume()
        #endif
        withExtendedLifetime(terminationSource) {
            #if DEBUG
            withExtendedLifetime(validationLifetime) { RunLoop.current.run() }
            #else
            RunLoop.current.run()
            #endif
        }
    }
}
