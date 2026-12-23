import Foundation
import SQLite3

private let traceTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private func traceUnsignedSumStep(_ context: OpaquePointer?, _ count: Int32, _ values: UnsafeMutablePointer<OpaquePointer?>?) {
    guard let context, let values, count == 1,
          let storage = sqlite3_aggregate_context(context,16) else { return }
    let total = storage.assumingMemoryBound(to:UInt64.self)
    guard sqlite3_value_type(values[0]) != SQLITE_NULL else { return }
    guard let text = sqlite3_value_text(values[0]),let amount = UInt64(String(cString:text)) else { return }
    let sum = total[0].addingReportingOverflow(amount)
    total[0] = sum.partialValue
    if sum.overflow { total[1] = 1 }
}
private func traceUnsignedSumFinal(_ context: OpaquePointer?) {
    guard let context else { return }
    guard let storage = sqlite3_aggregate_context(context,0) else { sqlite3_result_int64(context,0); return }
    let total = storage.assumingMemoryBound(to:UInt64.self)
    if total[1] != 0 { sqlite3_result_error(context,"byte-total-overflow",-1); return }
    sqlite3_result_text(context,String(total[0]),-1,traceTransient)
}

private struct TraceSummaryKey: Hashable {
    let kind: String
    let key: Int64
    let layer: String
}
private struct TraceSummary {
    var read: UInt64 = 0, write: UInt64 = 0
    var events: Int64 = 0, metadata: Int64 = 0, unknown: Int64 = 0
    var first = Double.greatestFiniteMagnitude, last = -Double.greatestFiniteMagnitude
    mutating func add(_ event: DiskTraceEvent) throws {
        if let bytes = event.bytes {
            let sum = (event.direction == "read" ? read : write).addingReportingOverflow(bytes)
            if event.direction != "metadata",sum.overflow { throw DiskTraceError.database("byte-total-overflow") }
            if event.direction == "read" { read = sum.partialValue }
            if event.direction == "write" { write = sum.partialValue }
        } else if event.direction != "metadata" { unknown += 1 }
        events += 1
        if event.direction == "metadata" { metadata += 1 }
        first = min(first,event.timestamp.timeIntervalSince1970); last = max(last,event.timestamp.timeIntervalSince1970)
    }
}

private final class TraceSQL: @unchecked Sendable {
    let handle: OpaquePointer
    private var reusableStatements: [String:OpaquePointer] = [:]
    init(url: URL, readOnly: Bool = false) throws {
        var db: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE
        guard sqlite3_open_v2(url.path, &db, flags | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db else { throw DiskTraceError.database("open") }
        handle = db
        sqlite3_busy_timeout(db, 3_000)
        sqlite3_create_function_v2(db,"fdk_sum",1,SQLITE_UTF8 | SQLITE_DETERMINISTIC,nil,nil,traceUnsignedSumStep,traceUnsignedSumFinal,nil)
        sqlite3_create_function_v2(db,"fdk_add",2,SQLITE_UTF8 | SQLITE_DETERMINISTIC,nil,{ context,_,values in
            guard let context,let values else { return }
            func number(_ index:Int) -> UInt64 { sqlite3_value_text(values[index]).flatMap { UInt64(String(cString:$0)) } ?? 0 }
            let sum = number(0).addingReportingOverflow(number(1))
            if sum.overflow { sqlite3_result_error(context,"byte-total-overflow",-1) }
            else { sqlite3_result_text(context,String(sum.partialValue),-1,traceTransient) }
        },nil,nil,nil)
    }
    deinit {
        for statement in reusableStatements.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(handle)
    }
    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw DiskTraceError.database(String(cString: sqlite3_errmsg(handle)))
        }
    }
    func prepare(_ sql: String, _ bindings: [String?] = []) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DiskTraceError.database(String(cString: sqlite3_errmsg(handle)))
        }
        for (index, value) in bindings.enumerated() {
            if let value { sqlite3_bind_text(statement, Int32(index + 1), value, -1, traceTransient) }
            else { sqlite3_bind_null(statement, Int32(index + 1)) }
        }
        return statement
    }
    func run(_ sql: String, _ bindings: [String?] = []) throws {
        let statement = try reusableStatement(sql,bindings)
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DiskTraceError.database(String(cString: sqlite3_errmsg(handle)))
        }
    }
    func id(_ sql: String, _ bindings: [String?]) throws -> Int64 {
        let statement = try reusableStatement(sql,bindings)
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw DiskTraceError.database("identity") }
        return sqlite3_column_int64(statement, 0)
    }
    private func reusableStatement(_ sql:String,_ bindings:[String?]) throws -> OpaquePointer {
        let statement: OpaquePointer
        if let cached = reusableStatements[sql] { statement = cached }
        else {
            if reusableStatements.count >= 64 {
                for cached in reusableStatements.values { sqlite3_finalize(cached) }
                reusableStatements.removeAll(keepingCapacity:true)
            }
            statement = try prepare(sql)
            reusableStatements[sql] = statement
        }
        sqlite3_reset(statement); sqlite3_clear_bindings(statement)
        for (index,value) in bindings.enumerated() {
            if let value { sqlite3_bind_text(statement,Int32(index+1),value,-1,traceTransient) }
        }
        return statement
    }
    func rows(_ sql: String, _ bindings: [String?] = []) throws -> [[String?]] {
        let statement = try prepare(sql, bindings)
        sqlite3_progress_handler(handle,10_000,{ _ in Task.isCancelled ? 1 : 0 },nil)
        defer { sqlite3_progress_handler(handle,0,nil,nil); sqlite3_finalize(statement) }
        var result: [[String?]] = []
        while true {
            if Task.isCancelled { sqlite3_interrupt(handle); throw CancellationError() }
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else {
                if Task.isCancelled { throw CancellationError() }
                throw DiskTraceError.database(String(cString: sqlite3_errmsg(handle)))
            }
            result.append((0..<sqlite3_column_count(statement)).map {
                sqlite3_column_text(statement, $0).map { String(cString: $0) }
            })
        }
    }
}

public actor DiskTraceRepository {
    public nonisolated let url: URL
    private let db: TraceSQL
    private let reader: DiskTraceReader
    private var files: [String: Int64] = [:]
    private var processes: [String: Int64] = [:]
    private var directories: [String: Int64] = [:]
    private var budgetCheckCount = 0
    private var fileAncestors: [Int64:[(Int64,Bool)]] = [:]
    private var knownFileProcesses: Set<String> = []
    public static let sessionBudget: Int64 = 2 * 1_024 * 1_024 * 1_024
    public static let totalBudget: Int64 = 4 * 1_024 * 1_024 * 1_024

    public init(url: URL, readOnly: Bool = false) throws {
        self.url = url
        db = try TraceSQL(url: url, readOnly: readOnly)
        if !readOnly { try db.execute("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        PRAGMA foreign_keys=ON;
        CREATE TABLE IF NOT EXISTS processes(id INTEGER PRIMARY KEY, identity TEXT UNIQUE, name TEXT,
          pid INTEGER, start TEXT, app_id TEXT, app_name TEXT);
        CREATE TABLE IF NOT EXISTS files(id INTEGER PRIMARY KEY, path TEXT UNIQUE, directory TEXT);
        CREATE TABLE IF NOT EXISTS directories(id INTEGER PRIMARY KEY, path TEXT UNIQUE, parent TEXT);
        CREATE INDEX IF NOT EXISTS directory_parent ON directories(parent);
        CREATE TABLE IF NOT EXISTS ancestors(file_id INTEGER, directory_id INTEGER, direct INTEGER,
          PRIMARY KEY(file_id,directory_id));
        CREATE INDEX IF NOT EXISTS ancestor_directory ON ancestors(directory_id,file_id);
        CREATE TABLE IF NOT EXISTS events(id INTEGER PRIMARY KEY, time REAL, operation TEXT, layer TEXT,
          direction TEXT, bytes TEXT, file_id INTEGER, process_id INTEGER, device TEXT,
          attribution TEXT, succeeded INTEGER);
        CREATE INDEX IF NOT EXISTS event_layer_time ON events(layer,time);
        CREATE INDEX IF NOT EXISTS event_file_time ON events(file_id,time);
        CREATE INDEX IF NOT EXISTS event_process_time ON events(process_id,time);
        CREATE TABLE IF NOT EXISTS summaries(kind TEXT, entity INTEGER, layer TEXT, read_bytes TEXT,
          write_bytes TEXT, events INTEGER, metadata INTEGER, unknown_bytes INTEGER, first REAL, last REAL,
          PRIMARY KEY(kind,entity,layer));
        CREATE INDEX IF NOT EXISTS summary_layer_kind ON summaries(layer,kind);
        CREATE TABLE IF NOT EXISTS file_processes(file_id INTEGER,process_id INTEGER,layer TEXT,
          PRIMARY KEY(file_id,process_id,layer));
        CREATE INDEX IF NOT EXISTS file_process_layer ON file_processes(layer,file_id,process_id);
        CREATE TABLE IF NOT EXISTS mount_changes(time REAL, mapping BLOB);
        CREATE TABLE IF NOT EXISTS quality(reason TEXT PRIMARY KEY, count INTEGER, first REAL, last REAL);
        CREATE TABLE IF NOT EXISTS device_samples(time REAL, duration REAL, read_bytes INTEGER,
          write_bytes INTEGER, device TEXT, PRIMARY KEY(time,device));
        """) }
        if readOnly {
            try db.execute("PRAGMA trusted_schema=OFF; PRAGMA query_only=ON")
            guard try db.rows("PRAGMA quick_check").first?.first == "ok",
                  try db.rows("SELECT name FROM sqlite_master WHERE type='table' AND name IN ('events','processes','files','directories','ancestors','quality','device_samples')").count == 7 else {
                throw DiskTraceError.invalidReport
            }
            let validation = try db.prepare("SELECT e.time,e.operation,e.layer,e.direction,e.bytes,e.file_id,e.process_id,e.device,e.attribution,e.succeeded,p.identity,p.name,p.pid,p.start,p.app_id,p.app_name,f.path,f.directory FROM events e JOIN processes p ON p.id=e.process_id LEFT JOIN files f ON f.id=e.file_id LIMIT 0")
            sqlite3_finalize(validation)
        }
        reader = try DiskTraceReader(url: url)
        if !readOnly { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
    }

    public func append(_ events: [DiskTraceEvent]) throws {
        guard !events.isEmpty else { return }
        try db.execute("BEGIN IMMEDIATE")
        do {
            let insert = try db.prepare("INSERT INTO events VALUES(NULL,?,?,?,?,?,?,?,?,?,?)")
            defer { sqlite3_finalize(insert) }
            var summaries: [TraceSummaryKey:TraceSummary] = [:]
            var qualities: [String:(count:Int64,first:Date,last:Date)] = [:]
            func recordQuality(_ reason:String,at time:Date) {
                let prior = qualities[reason]
                qualities[reason] = ((prior?.count ?? 0)+1,min(prior?.first ?? time,time),max(prior?.last ?? time,time))
            }
            for event in events {
                let processID = try processID(event.process)
                let eventFileID: Int64? = try event.path.map { try self.fileID($0) }
                let values: [String?] = [String(event.timestamp.timeIntervalSince1970), event.operation,
                    event.layer, event.direction, event.bytes.map(String.init), eventFileID.map(String.init),
                    String(processID), event.device, event.attribution, event.succeeded ? "1" : "0"]
                sqlite3_reset(insert); sqlite3_clear_bindings(insert)
                for (i, value) in values.enumerated() {
                    if let value { sqlite3_bind_text(insert, Int32(i + 1), value, -1, traceTransient) }
                }
                guard sqlite3_step(insert) == SQLITE_DONE else { throw DiskTraceError.database("insert") }
                if event.attribution == "target",event.succeeded {
                    var keys = [TraceSummaryKey(kind:"total",key:0,layer:event.layer),
                        TraceSummaryKey(kind:"process",key:processID,layer:event.layer),
                        TraceSummaryKey(kind:"second",key:Int64(floor(event.timestamp.timeIntervalSince1970)),layer:event.layer)]
                    if let fileID = eventFileID {
                        keys.append(TraceSummaryKey(kind:"file",key:fileID,layer:event.layer))
                        for (directoryID,direct) in fileAncestors[fileID] ?? [] {
                            keys.append(TraceSummaryKey(kind:"directory",key:directoryID,layer:event.layer))
                            if direct { keys.append(TraceSummaryKey(kind:"direct",key:directoryID,layer:event.layer)) }
                        }
                        let pair = "\(fileID):\(processID):\(event.layer)"
                        if !knownFileProcesses.contains(pair) {
                            try db.run("INSERT OR IGNORE INTO file_processes VALUES(?,?,?)",[String(fileID),String(processID),event.layer])
                            if knownFileProcesses.count > 65_536 { knownFileProcesses.removeAll(keepingCapacity:true) }
                            knownFileProcesses.insert(pair)
                        }
                    }
                    for key in keys { try summaries[key,default:TraceSummary()].add(event) }
                }
                if event.attribution != "target" { recordQuality(event.attribution,at:event.timestamp) }
                if !event.succeeded { recordQuality("failed",at:event.timestamp) }
                if event.bytes == nil && event.direction != "metadata" {
                    recordQuality("unknownBytes",at:event.timestamp)
                }
                if event.process.pid == nil { recordQuality("unknownProcess",at:event.timestamp) }
            }
            for (reason,value) in qualities {
                try db.run("""
                INSERT INTO quality VALUES(?,?,?,?) ON CONFLICT(reason) DO UPDATE SET
                count=count+excluded.count,first=MIN(first,excluded.first),last=MAX(last,excluded.last)
                """,[reason,String(value.count),String(value.first.timeIntervalSince1970),String(value.last.timeIntervalSince1970)])
            }
            let update = try db.prepare("""
                INSERT INTO summaries VALUES(?,?,?,?,?,?,?,?,?,?) ON CONFLICT(kind,entity,layer) DO UPDATE SET
                read_bytes=fdk_add(read_bytes,excluded.read_bytes),write_bytes=fdk_add(write_bytes,excluded.write_bytes),
                events=events+excluded.events,metadata=metadata+excluded.metadata,unknown_bytes=unknown_bytes+excluded.unknown_bytes,
                first=MIN(first,excluded.first),last=MAX(last,excluded.last)
                """)
            defer { sqlite3_finalize(update) }
            for (key,value) in summaries {
                let values = [key.kind,String(key.key),key.layer,String(value.read),String(value.write),String(value.events),String(value.metadata),String(value.unknown),String(value.first),String(value.last)]
                sqlite3_reset(update); sqlite3_clear_bindings(update)
                for (i,value) in values.enumerated() { sqlite3_bind_text(update,Int32(i+1),value,-1,traceTransient) }
                guard sqlite3_step(update) == SQLITE_DONE else { throw DiskTraceError.database("summary-update") }
            }
            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
            files.removeAll(); processes.removeAll(); directories.removeAll();fileAncestors.removeAll();knownFileProcesses.removeAll()
            throw error
        }
    }

    private func processID(_ process: DiskTraceProcess) throws -> Int64 {
        if let id = processes[process.id] { return id }
        try db.run("INSERT OR IGNORE INTO processes(identity,name,pid,start,app_id,app_name) VALUES(?,?,?,?,?,?)",
                   [process.id, process.name, process.pid.map(String.init), process.startAbstime.map(String.init),
                    process.applicationID, process.applicationName])
        let id = try db.id("SELECT id FROM processes WHERE identity=?", [process.id])
        if processes.count > 16_384 { processes.removeAll(keepingCapacity: true) }
        processes[process.id] = id
        return id
    }

    private func fileID(_ path: String) throws -> Int64 {
        if let id = files[path] { return id }
        let parent = NSString(string: path).deletingLastPathComponent
        try db.run("INSERT OR IGNORE INTO files(path,directory) VALUES(?,?)", [path, parent])
        let id = try db.id("SELECT id FROM files WHERE path=?", [path])
        var indexedAncestors: [(Int64,Bool)] = []
        var current = parent
        while !current.isEmpty {
            let did: Int64
            if let cached = directories[current] { did = cached }
            else {
                let next = current == "/" ? "" : NSString(string: current).deletingLastPathComponent
                try db.run("INSERT OR IGNORE INTO directories(path,parent) VALUES(?,?)", [current, next])
                did = try db.id("SELECT id FROM directories WHERE path=?", [current])
                if directories.count > 32_768 { directories.removeAll(keepingCapacity: true) }
                directories[current] = did
            }
            indexedAncestors.append((did,current == parent))
            try db.run("INSERT OR IGNORE INTO ancestors VALUES(?,?,?)", [String(id), String(did), current == parent ? "1" : "0"])
            if current == "/" { break }
            current = NSString(string: current).deletingLastPathComponent
        }
        if files.count > 32_768 { files.removeAll(keepingCapacity: true); fileAncestors.removeAll(keepingCapacity:true) }
        fileAncestors[id] = indexedAncestors
        files[path] = id
        return id
    }

    public func updateProcesses(_ values:[DiskTraceProcess]) throws {
        try db.execute("BEGIN IMMEDIATE")
        do {
            for process in values where process.applicationID != nil {
                try db.run("UPDATE processes SET app_id=?,app_name=? WHERE identity=? AND app_id IS NULL",
                    [process.applicationID,process.applicationName,process.id])
            }
            try db.execute("COMMIT")
        } catch { try? db.execute("ROLLBACK"); throw error }
    }
    public func recordMounts(_ mounts:[DiskTraceMount],at date:Date) throws {
        let text = String(decoding:try JSONEncoder().encode(mounts),as:UTF8.self)
        try db.run("INSERT INTO mount_changes VALUES(?,?)",[String(date.timeIntervalSince1970),text])
    }

    public func quality(_ reason: String, count: Int64, at date: Date) throws {
        try db.run("""
        INSERT INTO quality VALUES(?,?,?,?) ON CONFLICT(reason) DO UPDATE SET
        count=count+excluded.count, first=MIN(first,excluded.first), last=MAX(last,excluded.last)
        """, [reason, String(count), String(date.timeIntervalSince1970), String(date.timeIntervalSince1970)])
    }

    public func appendDeviceSample(time: Date, duration: Double, read: UInt64, write: UInt64, device: String) throws {
        try db.run("INSERT OR IGNORE INTO device_samples VALUES(?,?,?,?,?)",
                   [String(time.timeIntervalSince1970), String(duration), String(read), String(write), device])
    }

    public func checkStorageBudget(root: URL, availableCapacity: Int64? = nil, sessionLimit: Int64 = sessionBudget, totalLimit: Int64 = totalBudget) throws {
        budgetCheckCount += 1
        guard budgetCheckCount % 10 == 1 else { return }
        func size(_ url: URL) -> Int64 {
            (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        }
        let ownSize = size(url) + size(URL(fileURLWithPath: url.path + "-wal"))
        let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var total: Int64 = 0
        for entry in entries {
            for file in (try? FileManager.default.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil)) ?? [] {
                total += size(file)
            }
        }
        let values = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard ownSize < sessionLimit, total < totalLimit,
              (availableCapacity ?? values.volumeAvailableCapacityForImportantUsage ?? Int64.max) >= 1_024 * 1_024 * 1_024 else {
            throw DiskTraceError.storageLimit
        }
    }

    public func analysis(_ request:DiskTraceAnalysisRequest) async throws -> DiskTraceAnalysis { try await reader.analysis(request) }

    public func totals(_ query: DiskTraceQuery) async throws -> DiskTraceTotals { try await reader.totals(query) }
    public func ranks(_ dimension: DiskTraceQuery.Dimension, query: DiskTraceQuery,
                      parent: String? = nil, direct: Bool = false) async throws -> [DiskTraceRank] {
        try await reader.ranks(dimension, query: query, parent: parent, direct: direct)
    }
    public func points(_ query: DiskTraceQuery) async throws -> [DiskTracePoint] { try await reader.points(query) }
    public func events(_ query: DiskTraceQuery) async throws -> [DiskTraceEvent] { try await reader.events(query) }
    public func qualities() async throws -> [DiskTraceQuality] { try await reader.qualities() }
    public func devicePoints(_ query: DiskTraceQuery = DiskTraceQuery()) async throws -> [DiskTracePoint] { try await reader.devicePoints(query) }

    public func snapshot(to destination: URL) throws {
        let target = try TraceSQL(url: destination)
        guard let backup = sqlite3_backup_init(target.handle, "main", db.handle, "main") else {
            throw DiskTraceError.database("backup-init")
        }
        let status = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard status == SQLITE_DONE, finish == SQLITE_OK else { throw DiskTraceError.database("snapshot") }
        try target.execute("PRAGMA journal_mode=DELETE")
    }
}

private actor DiskTraceReader {
    let db: TraceSQL
    let hasSummaries: Bool
    init(url: URL) throws {
        db = try TraceSQL(url:url,readOnly:true)
        hasSummaries = try !db.rows("SELECT name FROM sqlite_master WHERE type='table' AND name='summaries'").isEmpty
    }
    func analysis(_ request:DiskTraceAnalysisRequest) throws -> DiskTraceAnalysis {
        try db.execute("BEGIN DEFERRED")
        defer { try? db.execute("ROLLBACK") }
        var result = DiskTraceAnalysis()
        var query = request.query
        query.includeDiagnostics = false
        // All layers is an event-evidence view. Request and device bytes must
        // never become one ranked denominator or a combined timeline.
        if query.layer == "all" {
            result.quality = try qualities()
            if request.includeEvents { result.events = try events(request.query) }
            return result
        }
        result.totals = try totals(query)
        result.points = try points(query)
        result.quality = try qualities()
        if request.includeDevice { result.devicePoints = try devicePoints(query) }
        if let dimension = request.dimension {
            result.rows = try ranks(dimension,query:query,parent:request.parent,direct:request.direct)
        }
        for (parent,page) in request.children {
            var childQuery = query; childQuery.page = page
            result.children[parent] = try ranks(.directory,query:childQuery,parent:parent,direct:false)
        }
        if request.includeDetails {
            result.detailProcesses = try ranks(.process,query:query,parent:nil,direct:false)
            result.detailDirectories = try ranks(.directory,query:query,parent:nil,direct:true)
            result.detailFiles = try ranks(.file,query:query,parent:nil,direct:false)
        }
        if request.includeEvents { result.events = try events(request.query) }
        if request.includeOverview {
            var top = query;top.page = 0;top.pageSize = 10;top.sort = .read
            result.readDirectories = try ranks(.directory,query:top,parent:nil,direct:true)
            result.readProcesses = try ranks(.process,query:top,parent:nil,direct:false)
            top.sort = .write
            result.writeDirectories = try ranks(.directory,query:top,parent:nil,direct:true)
            result.writeProcesses = try ranks(.process,query:top,parent:nil,direct:false)
        }
        return result
    }

    private func summarized(_ q:DiskTraceQuery) -> Bool {
        hasSummaries && q.diagnosticReason == nil && !q.includeDiagnostics && q.start == nil && q.end == nil && q.direction == nil
            && q.processID == nil && q.applicationID == nil && q.directory == nil && q.file == nil && q.search.isEmpty
    }
    private let from = " FROM events e JOIN processes p ON p.id=e.process_id LEFT JOIN files f ON f.id=e.file_id "
    private let metrics = "fdk_sum(CASE WHEN e.direction='read' THEN e.bytes ELSE 0 END),fdk_sum(CASE WHEN e.direction='write' THEN e.bytes ELSE 0 END),COUNT(*),COUNT(DISTINCT e.process_id),MIN(e.time),MAX(e.time)"

    private func predicate(_ q: DiskTraceQuery) -> (String, [String?]) {
        var conditions = ["1=1"]
        var args: [String?] = []
        if q.layer != "all" { conditions.append("e.layer=?"); args.append(q.layer) }
        if let reason = q.diagnosticReason {
            switch reason {
            case "failed": conditions.append("e.succeeded=0")
            case "unknownBytes": conditions.append("e.bytes IS NULL AND e.direction!='metadata'")
            case "unknownProcess": conditions.append("p.pid IS NULL")
            default: conditions.append("e.attribution=?"); args.append(reason)
            }
        }
        if !q.includeDiagnostics { conditions += ["e.attribution='target'", "e.succeeded=1"] }
        if let start = q.start { conditions.append("e.time>=?"); args.append(String(start.timeIntervalSince1970)) }
        if let end = q.end { conditions.append("e.time<?"); args.append(String(end.timeIntervalSince1970)) }
        if let direction = q.direction { conditions.append("e.direction=?"); args.append(direction) }
        if let process = q.processID { conditions.append("p.identity=?"); args.append(process) }
        if let app = q.applicationID { conditions.append("COALESCE(p.app_id,p.identity)=?"); args.append(app) }
        if let file = q.file { conditions.append("f.path=?"); args.append(file) }
        if let directory = q.directory {
            conditions.append("EXISTS(SELECT 1 FROM ancestors a JOIN directories d ON d.id=a.directory_id WHERE a.file_id=e.file_id AND d.path=?)")
            args.append(directory)
        }
        if !q.search.isEmpty {
            conditions.append("(instr(lower(COALESCE(f.path,'')),lower(?))>0 OR instr(lower(p.name),lower(?))>0 OR instr(lower(e.operation),lower(?))>0)")
            args += [q.search, q.search, q.search]
        }
        return (" WHERE " + conditions.joined(separator: " AND "), args)
    }
    private func u(_ row: [String?], _ i: Int) -> UInt64 { UInt64(row[i] ?? "") ?? 0 }
    private func n(_ row: [String?], _ i: Int) -> Int64 { Int64(row[i] ?? "") ?? 0 }
    private func date(_ value: String?) -> Date { Date(timeIntervalSince1970: Double(value ?? "") ?? 0) }

    func totals(_ q: DiskTraceQuery) throws -> DiskTraceTotals {
        if summarized(q) {
            var totals = DiskTraceTotals()
            if let row = try db.rows("SELECT read_bytes,write_bytes,events,metadata,unknown_bytes,first,last FROM summaries WHERE kind='total' AND entity=0 AND layer=?",[q.layer]).first {
                totals.readBytes = u(row,0);totals.writeBytes = u(row,1);totals.events = n(row,2)
                totals.metadataEvents = n(row,3);totals.unknownBytes = n(row,4);totals.first = date(row[5]);totals.last = date(row[6])
                let counts = try db.rows("SELECT SUM(kind='process'),SUM(kind='file') FROM summaries WHERE layer=? AND kind IN ('process','file')",[q.layer]).first
                if let counts { totals.processCount = n(counts,0);totals.fileCount = n(counts,1) }
            }
            return totals
        }
        let (whereSQL, args) = predicate(q)
        let rows = try db.rows("SELECT \(metrics),SUM(e.direction='metadata'),SUM(e.bytes IS NULL AND e.direction!='metadata'),COUNT(DISTINCT e.file_id)" + from + whereSQL, args)
        var totals = DiskTraceTotals()
        if let r = rows.first {
            totals.readBytes = u(r,0); totals.writeBytes = u(r,1); totals.events = n(r,2)
            totals.processCount = n(r,3); totals.first = r[4].map { date($0) }; totals.last = r[5].map { date($0) }
            totals.metadataEvents = n(r,6); totals.unknownBytes = n(r,7); totals.fileCount = n(r,8)
        }
        return totals
    }

    func ranks(_ dimension: DiskTraceQuery.Dimension, query q: DiskTraceQuery,
               parent: String?, direct: Bool) throws -> [DiskTraceRank] {
        if summarized(q) { return try summaryRanks(dimension,query:q,parent:parent,direct:direct) }
        var (whereSQL, args) = predicate(q)
        var join = ""
        let key: String
        let name: String
        switch dimension {
        case .process: key = "p.identity"; name = "p.name"
        case .application: key = "COALESCE(p.app_id,p.identity)"; name = "COALESCE(p.app_name,p.name)"
        case .file: key = "f.path"; name = "f.path"; whereSQL += " AND e.file_id IS NOT NULL"
        case .directory:
            key = "d.path"; name = "d.path"
            join = " JOIN ancestors a ON a.file_id=e.file_id JOIN directories d ON d.id=a.directory_id "
            if direct { whereSQL += " AND a.direct=1" }
            if let parent { whereSQL += " AND d.parent=?"; args.append(parent) }
        }
        let order: String
        switch q.sort { case .total: order = "(CAST(COALESCE(r,0) AS REAL)+CAST(COALESCE(w,0) AS REAL))"; case .read: order = "CAST(r AS REAL)"; case .write: order = "CAST(w AS REAL)"; case .events: order = "c" }
        let directMetrics = dimension == .directory ? ",fdk_sum(CASE WHEN a.direct=1 AND e.direction='read' THEN e.bytes ELSE 0 END),fdk_sum(CASE WHEN a.direct=1 AND e.direction='write' THEN e.bytes ELSE 0 END)" : ",0,0"
        let sql = "SELECT \(key),\(name),fdk_sum(CASE WHEN e.direction='read' THEN e.bytes ELSE 0 END) r,fdk_sum(CASE WHEN e.direction='write' THEN e.bytes ELSE 0 END) w,COUNT(*) c,COUNT(DISTINCT e.process_id),MIN(e.time),MAX(e.time)" + directMetrics + from + join + whereSQL + " GROUP BY \(key) ORDER BY \(order) DESC,\(key) ASC LIMIT ? OFFSET ?"
        args += [String(max(1,q.pageSize)), String(max(0,q.page) * max(1,q.pageSize))]
        return try db.rows(sql,args).map { r in
            DiskTraceRank(id:r[0] ?? "", name:r[1] ?? "", readBytes:u(r,2),writeBytes:u(r,3),events:n(r,4),processes:n(r,5),first:date(r[6]),last:date(r[7]),directReadBytes:u(r,8),directWriteBytes:u(r,9))
        }
    }

    private func summaryRanks(_ dimension:DiskTraceQuery.Dimension,query q:DiskTraceQuery,parent:String?,direct:Bool) throws -> [DiskTraceRank] {
        let kind:String, key:String, name:String, join:String, processCount:String, directRead:String, directWrite:String
        var conditions = "s.kind=? AND s.layer=?", args:[String?] = []
        switch dimension {
        case .process:
            kind="process";key="p.identity";name="p.name";join=" JOIN processes p ON p.id=s.entity"
            processCount="1";directRead="0";directWrite="0"
        case .application:
            kind="process";key="COALESCE(p.app_id,p.identity)";name="COALESCE(p.app_name,p.name)";join=" JOIN processes p ON p.id=s.entity"
            processCount="COUNT(*)";directRead="0";directWrite="0"
        case .file:
            kind="file";key="f.path";name="f.path";join=" JOIN files f ON f.id=s.entity"
            processCount="(SELECT COUNT(*) FROM file_processes fp WHERE fp.file_id=s.entity AND fp.layer=s.layer)";directRead="0";directWrite="0"
        case .directory:
            kind=direct ? "direct" : "directory";key="d.path";name="d.path";join=" JOIN directories d ON d.id=s.entity"
            processCount="(SELECT COUNT(DISTINCT fp.process_id) FROM ancestors a JOIN file_processes fp ON fp.file_id=a.file_id AND fp.layer=s.layer WHERE a.directory_id=s.entity\(direct ? " AND a.direct=1" : ""))"
            directRead="(SELECT ds.read_bytes FROM summaries ds WHERE ds.kind='direct' AND ds.entity=s.entity AND ds.layer=s.layer)"
            directWrite="(SELECT ds.write_bytes FROM summaries ds WHERE ds.kind='direct' AND ds.entity=s.entity AND ds.layer=s.layer)"
            if parent != nil { conditions += " AND d.parent=?" }
        }
        args=[kind,q.layer]; if let parent,dimension == .directory { args.append(parent) }
        let read = dimension == .application ? "fdk_sum(s.read_bytes)" : "s.read_bytes"
        let write = dimension == .application ? "fdk_sum(s.write_bytes)" : "s.write_bytes"
        let count = dimension == .application ? "SUM(s.events)" : "s.events"
        let first = dimension == .application ? "MIN(s.first)" : "s.first", last = dimension == .application ? "MAX(s.last)" : "s.last"
        let order:String
        switch q.sort {
        case .total:order="CAST(r AS REAL)+CAST(w AS REAL)"
        case .read:order="CAST(r AS REAL)"
        case .write:order="CAST(w AS REAL)"
        case .events:order="c"
        }
        let group = dimension == .application ? " GROUP BY \(key)" : ""
        // Apply LIMIT before the distinct source count for directory rows.
        let sql = "SELECT \(key),\(name),\(read) r,\(write) w,\(count) c,\(processCount),\(first),\(last),\(directRead),\(directWrite) FROM summaries s" + join + " WHERE " + conditions + group + " ORDER BY \(order) DESC,\(key) LIMIT ? OFFSET ?"
        args += [String(max(1,q.pageSize)),String(max(0,q.page)*max(1,q.pageSize))]
        return try db.rows(sql,args).map { row in
            DiskTraceRank(id:row[0] ?? "",name:row[1] ?? "",readBytes:u(row,2),writeBytes:u(row,3),events:n(row,4),processes:n(row,5),first:date(row[6]),last:date(row[7]),directReadBytes:u(row,8),directWriteBytes:u(row,9))
        }
    }

    func points(_ q: DiskTraceQuery) throws -> [DiskTracePoint] {
        if summarized(q) {
            return try db.rows("SELECT entity,read_bytes,write_bytes,events FROM summaries WHERE kind='second' AND layer=? ORDER BY entity",[q.layer]).map {
                DiskTracePoint(second:n($0,0),readBytes:u($0,1),writeBytes:u($0,2),events:n($0,3))
            }
        }
        let (whereSQL,args) = predicate(q)
        return try db.rows("SELECT CAST(e.time AS INTEGER),fdk_sum(CASE WHEN e.direction='read' THEN e.bytes ELSE 0 END),fdk_sum(CASE WHEN e.direction='write' THEN e.bytes ELSE 0 END),COUNT(*)" + from + whereSQL + " GROUP BY CAST(e.time AS INTEGER) ORDER BY 1",args).map {
            DiskTracePoint(second:n($0,0),readBytes:u($0,1),writeBytes:u($0,2),events:n($0,3))
        }
    }
    func devicePoints(_ query: DiskTraceQuery) throws -> [DiskTracePoint] {
        // Counters are interval deltas, not one-second samples. Distribute the
        // observed interval into buckets; never infer totals from smoothed rates.
        let samples = try db.rows("SELECT time,duration,read_bytes,write_bytes,device FROM device_samples ORDER BY time")
        var buckets: [Int64:(Double,Double)] = [:]
        for row in samples {
            guard let end = Double(row[0] ?? ""), let duration = Double(row[1] ?? ""),
                  duration > 0, duration < 15 else { continue }
            let start = end - duration
            let lower = max(start,query.start?.timeIntervalSince1970 ?? start)
            let upper = min(end,query.end?.timeIntervalSince1970 ?? end)
            guard lower < upper else { continue }
            let read = Double(row[2] ?? "") ?? 0, write = Double(row[3] ?? "") ?? 0
            for second in Int64(floor(lower))...Int64(ceil(upper)-1) {
                let overlap = max(0,min(upper,Double(second)+1)-max(lower,Double(second)))
                let old = buckets[second] ?? (0,0)
                buckets[second] = (old.0+read*overlap/duration,old.1+write*overlap/duration)
            }
        }
        return buckets.keys.sorted().map { second in
            let values = buckets[second]!
            return DiskTracePoint(second:second,readBytes:UInt64(max(0,values.0.rounded())),writeBytes:UInt64(max(0,values.1.rounded())),events:0)
        }
    }
    func qualities() throws -> [DiskTraceQuality] {
        try db.rows("SELECT reason,count,first,last FROM quality ORDER BY count DESC,reason").map {
            DiskTraceQuality(reason:$0[0] ?? "",count:n($0,1),first:date($0[2]),last:date($0[3]))
        }
    }
    func events(_ q: DiskTraceQuery) throws -> [DiskTraceEvent] {
        let (whereSQL, bindings) = predicate(q)
        let sql = "SELECT e.id,e.time,e.operation,e.layer,e.direction,e.bytes,f.path,e.device,p.identity,p.name,p.pid,p.start,p.app_id,p.app_name,e.attribution,e.succeeded" + from + whereSQL + " ORDER BY e.time,e.id LIMIT ? OFFSET ?"
        return try db.rows(sql, bindings + [String(max(1,q.pageSize)),String(max(0,q.page)*max(1,q.pageSize))]).map { r in
            var event = DiskTraceEvent(timestamp:date(r[1]),operation:r[2] ?? "",layer:r[3] ?? "",direction:r[4] ?? "",bytes:r[5].flatMap(UInt64.init),path:r[6],device:r[7],process:DiskTraceProcess(id:r[8] ?? "",name:r[9] ?? "",pid:r[10].flatMap(Int32.init),startAbstime:r[11].flatMap(UInt64.init),applicationID:r[12],applicationName:r[13]),attribution:r[14] ?? "",succeeded:r[15] == "1")
            event.id = n(r,0)
            return event
        }
    }
}
