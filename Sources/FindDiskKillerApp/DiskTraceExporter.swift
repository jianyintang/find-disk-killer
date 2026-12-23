import AppKit
import CoreGraphics
import CoreText
import Foundation
import FindDiskKillerCore
import UniformTypeIdentifiers

enum DiskTraceExportFormat: Sendable { case report, pdf, csv }

extension UTType {
    static let diskTraceReport = UTType(exportedAs:"com.jianyintang.finddiskkiller.trace-report",conformingTo:.package)
}

enum DiskTraceExporter {
    @MainActor
    static func save(repository:DiskTraceRepository,report:DiskTraceReport,query:DiskTraceQuery,
                     format:DiskTraceExportFormat,fullPaths:Bool,
                     currentReport:(@MainActor () -> DiskTraceReport?)? = nil) async throws -> Bool {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [format == .report ? .diskTraceReport : format == .pdf ? .pdf : .commaSeparatedText]
        let ext = format == .report ? "fdktrace" : format == .pdf ? "pdf" : "csv"
        panel.nameFieldStringValue = "FindDiskKiller-\(report.id.uuidString.prefix(8)).\(ext)"
        panel.message = L10n.text("报告包含进程名称和文件路径，请保存到可信的位置。")
        guard await panel.begin() == .OK,let destination = panel.url else { return false }
        // Re-read session state after the save panel; capture may have ended
        // while the user was choosing a destination.
        let metadata = currentReport?() ?? report
        let language = L10n.effectiveLanguage
        try await export(repository:repository,report:metadata,query:query,format:format,
            fullPaths:fullPaths,language:language,to:destination)
        return true
    }

    static func export(repository:DiskTraceRepository,report:DiskTraceReport,query:DiskTraceQuery,
                       format:DiskTraceExportFormat,fullPaths:Bool,language:AppLanguage,to destination:URL) async throws {
        // Keep interrupted exports inside the session's cleanup boundary.
        let stage = repository.url.deletingLastPathComponent()
            .appendingPathComponent("export-" + UUID().uuidString,isDirectory:true)
        let dbURL = stage.appendingPathComponent("trace.sqlite")
        do {
            try await Task.detached(priority:.utility) {
                try FileManager.default.createDirectory(at:stage,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                var excluded = stage; var values = URLResourceValues(); values.isExcludedFromBackup = true
                try excluded.setResourceValues(values)
            }.value
            // Backup runs on the writer actor, yielding one consistent database.
            try await repository.snapshot(to:dbURL)
            let snapshot = try await Task.detached(priority:.userInitiated) {
                try DiskTraceRepository(url:dbURL,readOnly:true)
            }.value
            var metadata = report
            metadata.snapshotAt = Date()
            if metadata.endedAt == nil { metadata.endReason = "snapshot" }
            metadata.totals = try await snapshot.totals(DiskTraceQuery())
            switch format {
            case .report:
                let manifest = try JSONEncoder().encode(metadata)
                try await Task.detached(priority:.userInitiated) {
                    try manifest.write(to:stage.appendingPathComponent("manifest.json"),options:.atomic)
                    if FileManager.default.fileExists(atPath:destination.path) {
                        _ = try FileManager.default.replaceItemAt(destination,withItemAt:stage)
                    } else { try FileManager.default.moveItem(at:stage,to:destination) }
                }.value
            case .csv:
                try await Task.detached(priority:.userInitiated) {
                    try await writeCSV(repository:snapshot,query:query,to:destination,fullPaths:fullPaths)
                }.value
            case .pdf:
                let text = try await pdfText(repository:snapshot,report:metadata,query:query,fullPaths:fullPaths,language:language)
                try await Task.detached(priority:.userInitiated) {
                    try pdfData(text:text).write(to:destination,options:.atomic)
                }.value
            }
        } catch {
            _ = await Task.detached { try? FileManager.default.removeItem(at:stage) }.value
            throw error
        }
        _ = await Task.detached { try? FileManager.default.removeItem(at:stage) }.value
    }

    static func redactedPath(_ path:String,fullPaths:Bool) -> String {
        guard !fullPaths else { return path }
        let prefix: String
        if path.hasPrefix("/Users/") { prefix = "/Users/" }
        else if path.hasPrefix("/System/Volumes/Data/Users/") { prefix = "/System/Volumes/Data/Users/" }
        else { return path }
        let rest = path.dropFirst(prefix.count)
        guard let slash = rest.firstIndex(of:"/") else { return prefix + "~" }
        return prefix + "~" + rest[slash...]
    }
    static func csvField(_ value:String) -> String {
        // Avoid interpreting process names and user paths as spreadsheet formulas.
        let safe = ["=","+","-","@","\t","\r"].contains(where:value.hasPrefix) ? "'" + value : value
        return "\"" + safe.replacingOccurrences(of:"\"",with:"\"\"") + "\""
    }
    static func csvRow(_ event:DiskTraceEvent,fullPaths:Bool) -> String {
        let iso = ISO8601DateFormatter()
        return [String(event.id),iso.string(from:event.timestamp),event.layer,event.direction,event.operation,
                event.bytes.map(String.init) ?? "",event.path.map { redactedPath($0,fullPaths:fullPaths) } ?? "",
                event.device ?? "",event.process.name,event.process.id,event.process.pid.map(String.init) ?? "",
                event.process.applicationName ?? "",event.attribution,event.succeeded ? "true" : "false"]
            .map(csvField).joined(separator:",") + "\r\n"
    }
    static func writeCSV(repository:DiskTraceRepository,query:DiskTraceQuery,to url:URL,fullPaths:Bool) async throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".fdk-export-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:temporary) }
        FileManager.default.createFile(atPath:temporary.path,contents:nil,attributes:[.posixPermissions:0o600])
        let handle = try FileHandle(forWritingTo:temporary)
        defer { try? handle.close() }
        try handle.write(contentsOf:Data("event_id,timestamp,layer,direction,operation,bytes,path,device,process,process_identity,pid,application,attribution,succeeded\r\n".utf8))
        var q = query; q.page = 0; q.pageSize = 1_000
        while true {
            let records = try await repository.events(q)
            if records.isEmpty { break }
            let text = await Task.detached(priority:.utility) {
                records.map { csvRow($0,fullPaths:fullPaths) }.joined()
            }.value
            try handle.write(contentsOf:Data(text.utf8))
            q.page += 1
        }
        try handle.synchronize()
        if FileManager.default.fileExists(atPath:url.path) { _ = try FileManager.default.replaceItemAt(url,withItemAt:temporary) }
        else { try FileManager.default.moveItem(at:temporary,to:url) }
    }
    @MainActor
    static func pdfText(repository:DiskTraceRepository,report:DiskTraceReport,query:DiskTraceQuery,
                        fullPaths:Bool,language:AppLanguage) async throws -> String {
        func tr(_ key:String) -> String { L10n.text(key,language:language) }
        if query.layer == "all" {
            var request = query;request.layer = "request"
            var device = query;device.layer = "device"
            let requestText = try await pdfText(repository:repository,report:report,query:request,fullPaths:fullPaths,language:language)
            let deviceText = try await pdfText(repository:repository,report:report,query:device,fullPaths:fullPaths,language:language)
            return [tr("全部层级"),tr("请求量与物理设备吞吐使用不同口径，不可相加。"),requestText,deviceText].joined(separator:"\n\n")
        }
        var q = query; q.page = 0; q.pageSize = 30
        q.includeDiagnostics = false
        let totals = try await repository.totals(q)
        let points = try await repository.points(q)
        let quality = try await repository.qualities()
        let direction = q.direction.map { tr($0 == "read" ? "读取" : $0 == "write" ? "写入" : "元数据") }
        let filters = [q.directory,q.file,q.processID,q.applicationID,direction,q.search.isEmpty ? nil : q.search]
            .compactMap { $0 }.map { redactedPath($0,fullPaths:fullPaths) }
        var lines = [tr("磁盘追踪报告"),report.target.name,
            L10n.date(report.startedAt,date:.abbreviated,time:.standard,language:language) + " – " + L10n.date(report.endedAt ?? report.snapshotAt,date:.abbreviated,time:.standard,language:language),
            tr("事件层级") + ": " + (q.layer == "request" ? tr("文件请求") : tr("底层 I/O 事件")),
            tr("当前筛选") + ": " + (filters.isEmpty ? tr("全部") : filters.joined(separator:" · ")),
            tr("读取") + ": " + ByteRateFormatter.bytes(totals.readBytes),
            tr("写入") + ": " + ByteRateFormatter.bytes(totals.writeBytes),
            tr("事件数") + ": " + L10n.number(Int(totals.events),language:language),
            tr("请求量与物理设备吞吐使用不同口径，不可相加。"),""]
        if let start = q.start { lines.append(tr("时间范围") + ": " + L10n.date(start,date:.abbreviated,time:.standard,language:language) + " – " + L10n.date(q.end ?? report.snapshotAt,date:.abbreviated,time:.standard,language:language)) }
        if let peak = points.max(by:{ $0.writeBytes < $1.writeBytes }) {
            let read = ByteRateFormatter.bytes(points.map(\.readBytes).max() ?? 0)
            let write = ByteRateFormatter.bytes(peak.writeBytes)
            lines.append(tr("1 秒峰值 · 读 / 写") + ": " + read + " / " + write)
            lines.append("")
        }
        for dimension in [DiskTraceQuery.Dimension.directory,.process,.file] {
            lines.append(tr(dimension == .directory ? "目录分析" : dimension == .process ? "进程与应用" : "热点文件"))
            let ranks = try await repository.ranks(dimension,query:q,direct:dimension == .directory)
            for (i,row) in ranks.enumerated() {
                let name = "\(i+1). " + (row.name.isEmpty ? tr("未知") : redactedPath(row.name,fullPaths:fullPaths))
                let read = tr("读取") + " " + ByteRateFormatter.bytes(row.readBytes)
                let write = tr("写入") + " " + ByteRateFormatter.bytes(row.writeBytes)
                lines.append(name + "\n   " + read + " · " + write)
            }
            lines.append("")
        }
        lines += [tr("数据质量与已知限制")]
        for item in quality { lines.append(qualityText(item.reason,language:language) + ": " + L10n.number(Int(item.count),language:language)) }
        lines += [tr("未归属的系统级记录可能来自其他磁盘；不会计入目标排名。传输缺口无法推算目标丢失字节。")]
        return lines.joined(separator:"\n")
    }
    static func pdfData(text:String) throws -> Data {
        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data:output as CFMutableData) else { throw DiskTraceError.invalidReport }
        var bounds = CGRect(x:0,y:0,width:595,height:842)
        guard let context = CGContext(consumer:consumer,mediaBox:&bounds,nil) else { throw DiskTraceError.invalidReport }
        let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = 5
        let attributed = NSAttributedString(string:text,attributes:[.font:NSFont.systemFont(ofSize:10),.foregroundColor:NSColor.black,.paragraphStyle:paragraph])
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let path = CGPath(rect:CGRect(x:44,y:44,width:507,height:754),transform:nil)
        var offset = 0
        while offset < attributed.length {
            context.beginPDFPage(nil);context.setFillColor(NSColor.white.cgColor);context.fill(bounds)
            let frame = CTFramesetterCreateFrame(framesetter,CFRange(location:offset,length:0),path,nil)
            CTFrameDraw(frame,context)
            let visible = CTFrameGetVisibleStringRange(frame)
            guard visible.length > 0 else { throw DiskTraceError.invalidReport }
            offset += visible.length;context.endPDFPage()
        }
        context.closePDF()
        return output as Data
    }
}
