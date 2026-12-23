import Darwin
import Foundation
import FindDiskKillerCore
import FindDiskKillerTraceProtocol

struct DiskTraceLaunch: Sendable {
    let volume: VolumeInfo?
    let diskID: UInt64?
    let diskBSDName: String?
    let name: String
    let volumes: [VolumeInfo]

    func resolve() async throws -> DiskTraceTarget {
        var mountsPointer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&mountsPointer, MNT_NOWAIT)
        guard count > 0, let mountsPointer else { throw DiskTraceError.invalidReport }
        var entries: [(String,String)] = []
        for i in 0..<Int(count) {
            var entry = mountsPointer[i]
            let path = withUnsafeBytes(of: &entry.f_mntonname) { bytes in
                String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            let source = withUnsafeBytes(of: &entry.f_mntfromname) { bytes in
                String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            entries.append((path,source))
        }
        var mounts: [DiskTraceMount] = []
        for (path,source) in entries {
            let known = volumes.first { $0.mountPath == path }
            let rootVolume = volumes.first { $0.mountPath == "/" }
            let device = source.hasPrefix("/dev/") ? String(source.dropFirst(5)) : source
            // System/Data share the startup APFS container. Other hidden mounts
            // remain explicit and are never inferred to be startup storage.
            var physical = known?.physicalDiskBSDNames
                ?? (path == "/System/Volumes/Data" ? rootVolume?.physicalDiskBSDNames : nil) ?? []
            let url = URL(fileURLWithPath: path)
            let sensitivity = (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
                .volumeSupportsCaseSensitiveNames ?? true
            let runner = DiskutilCommandRunner()
            let info = (try? await runner.runDiskutil(bsdName:device,timeout:.seconds(2),maximumOutputBytes:262_144))
                .flatMap { (try? PropertyListSerialization.propertyList(from:$0,format:nil)) as? [String:Any] }
            if physical.isEmpty, let info {
                let identifiers = (info["APFSPhysicalStores"] as? [[String:Any]])?.compactMap { ($0["APFSPhysicalStore"] ?? $0["DeviceIdentifier"]) as? String }
                    ?? (info["ParentWholeDisk"] as? String).map { [$0] } ?? []
                physical = Array(Set(identifiers.compactMap { identifier in
                    guard identifier.hasPrefix("disk") else { return nil }
                    return "disk" + identifier.dropFirst(4).prefix(while: { $0.isNumber })
                })).sorted()
            }
            var aliases: [String] = []
            if info?["APFSSnapshot"] as? Bool == true,
               let snapshotID = info?["APFSSnapshotUUID"] as? String,
               let boundary = device.range(of:"s",options:.backwards), boundary.lowerBound > device.startIndex {
                let candidate = String(device[..<boundary.lowerBound])
                if let data = try? await runner.runAPFSSnapshots(bsdName:path),
                   Self.snapshotList(data,contains:snapshotID),
                   let parentData = try? await runner.runDiskutil(bsdName:candidate,timeout:.seconds(2),maximumOutputBytes:262_144),
                   let parent = (try? PropertyListSerialization.propertyList(from:parentData,format:nil)) as? [String:Any],
                   let group = info?["APFSVolumeGroupID"] as? String,
                   parent["APFSVolumeGroupID"] as? String == group,
                   parent["DeviceIdentifier"] as? String == candidate,
                   parent["APFSSnapshot"] as? Bool == false { aliases.append(candidate) }
            }
            mounts.append(DiskTraceMount(id: known?.id ?? source + ":" + path,
                name: known?.name ?? url.lastPathComponent, path: path,
                device: device, physicalDevices: physical, caseSensitive: sensitivity,
                deviceAliases:aliases,containerDevice:info?["APFSContainerReference"] as? String))
        }
        let selected: [DiskTraceMount]
        if let volume {
            selected = mounts.filter { $0.id == volume.id || (volume.mountPath == "/" && $0.path == "/System/Volumes/Data") }
        } else {
            selected = mounts.filter { $0.physicalDevices.contains(diskBSDName ?? "") }
        }
        // An unmounted physical device can still produce confirmed device I/O.
        // It has no path rankings until one of its volumes is mounted.
        guard !selected.isEmpty || (volume == nil && diskID != nil && diskBSDName?.isEmpty == false) else {
            throw DiskTraceError.invalidReport
        }
        return DiskTraceTarget(id: volume.map { "volume:" + $0.id } ?? "disk:\(diskID ?? 0)",
            name: name, kind: volume == nil ? .physicalDisk : .volume, mounts: selected,
            allMounts: mounts, physicalDevices: volume?.physicalDiskBSDNames ?? [diskBSDName ?? ""], registryID: diskID)
    }

    static func snapshotList(_ data:Data, contains uuid:String) -> Bool {
        guard let plist = (try? PropertyListSerialization.propertyList(from:data,format:nil)) as? [String:Any],
              let snapshots = plist["Snapshots"] as? [[String:Any]] else { return false }
        return snapshots.contains { ($0["SnapshotUUID"] as? String)?.caseInsensitiveCompare(uuid) == .orderedSame }
    }

}

actor DiskTraceCapture {
    let repository: DiskTraceRepository
    private var target: DiskTraceTarget
    private let startedAt: Date
    private var descriptors = FileAccessTraceDescriptorIndex()
    private var applicationByProcess: [String: DiskTraceProcess] = [:]
    private var priorDevices: [UInt64: RawDiskCounter] = [:]
    private var priorUptime: Double?
    private var priorDate: Date?
    private var descriptorRefresh: [String:Date] = [:]
    private var sampledDescriptors: [String:(path:String, validFrom:Date, special:Bool)] = [:]
    private let sampler = OpenFileSampler(budget:.init(maximumProcesses:32,maximumFilesPerProcess:8192,maximumDuration:.milliseconds(200)))
    private var mountSignature: Set<String>?
    private var specialPaths: [String:Bool] = [:]
    private var nonRegularDescriptors: Set<String> = []
    private var resolvedPaths: [String:(canonical:String,attribution:String)] = [:]

    init(repository: DiskTraceRepository, target: DiskTraceTarget, startedAt: Date) {
        self.repository = repository; self.target = target; self.startedAt = startedAt
    }

    func applications(_ values: [String: DiskTraceProcess]) async throws {
        applicationByProcess = values
        try await repository.updateProcesses(Array(values.values))
    }

    func consume(_ payload: TraceHelperDrainPayload, at date: Date) async throws {
        if let excluded = payload.excludedOperationCount, excluded > 0 {
            try await repository.quality("excludedOperation",count:Int64(clamping:excluded),at:date)
        }
        if payload.droppedRecordCount > 0 {
            try await repository.quality("transport", count: Int64(clamping: payload.droppedRecordCount), at: date)
        }
        let identities = Dictionary(payload.records.compactMap { record -> (String,TraceHelperProcessIdentity)? in
            guard let process = record.process else { return nil }
            return ("\(process.pid):\(process.startAbstime)",process)
        },uniquingKeysWith:{ first,_ in first })
        let unresolved = identities.filter { date.timeIntervalSince(descriptorRefresh[$0.key] ?? .distantPast) > 5 }
            .sorted { (descriptorRefresh[$0.key] ?? .distantPast) < (descriptorRefresh[$1.key] ?? .distantPast) }.prefix(32)
        if !unresolved.isEmpty {
            let sessions = unresolved.map { ProcessSession(pid:$0.value.pid,startAbstime:$0.value.startAbstime) }
            for item in unresolved { descriptorRefresh[item.key] = date }
            let snapshot = await sampler.sample(sessions:sessions)
            let prefixes = sessions.map { "\($0.pid):\($0.startAbstime):" }
            sampledDescriptors = sampledDescriptors.filter { key,_ in !prefixes.contains(where:key.hasPrefix) }
            let validFrom = Date()
            let byPID = Dictionary(sessions.map { ($0.pid,$0) },uniquingKeysWith:{ first,_ in first })
            for file in snapshot.records {
                guard let session = byPID[file.pid] else { continue }
                let key = "\(session.pid):\(session.startAbstime):\(file.fileDescriptor)"
                // Sampling observes the descriptor now, not when buffered rows
                // were generated. Never apply this baseline retroactively.
                sampledDescriptors[key] = (file.path,validFrom,file.vnodeType != 1 && file.vnodeType != 2)
            }
            if snapshot.permissionLimited { try await repository.quality("descriptorPermission",count:1,at:date) }
            if snapshot.budgetLimited { try await repository.quality("descriptorBudget",count:1,at:date) }
        }
        if descriptorRefresh.count > 16_384 {
            let stale = descriptorRefresh.filter { date.timeIntervalSince($0.value) > 60 }
            let stalePIDs = Set(stale.keys.compactMap { $0.split(separator:":").first.flatMap { Int32($0) } })
            descriptors.removeAll(processIdentifiers:stalePIDs)
            descriptorRefresh = descriptorRefresh.filter { date.timeIntervalSince($0.value) <= 60 }
            sampledDescriptors = sampledDescriptors.filter { date.timeIntervalSince($0.value.validFrom) <= 5 }
            nonRegularDescriptors = nonRegularDescriptors.filter { key in !stale.keys.contains(where:{ key.hasPrefix($0+":") }) }
        }
        var batch: [DiskTraceEvent] = []
        batch.reserveCapacity(payload.records.count)
        for record in payload.records {
            let identity = record.process.map {
                FileAccessTraceProcessIdentity(pid:$0.pid,startAbstime:$0.startAbstime,displayName:$0.displayName)
            }
            switch VolumeAccessTraceParser.parse(line: record.line, on: date, includeFailedCalls: true) {
            case .event(let parsed):
                guard parsed.timestamp >= startedAt.addingTimeInterval(-1) else { continue }
                if parsed.succeeded, let identity, let fd = parsed.fileDescriptor, let path = parsed.path,
                   ["open","openat","open_nocancel","openat_nocancel"].contains(parsed.operation) {
                    sampledDescriptors.removeValue(forKey:"\(identity.pid):\(identity.startAbstime):\(fd)")
                    nonRegularDescriptors.remove("\(identity.pid):\(identity.startAbstime):\(fd)")
                    descriptors.register(path:path,process:identity,fileDescriptor:fd)
                }
                var path = parsed.path
                if path == nil, !parsed.isDeviceIO, let identity, let fd = parsed.fileDescriptor {
                    path = descriptors.path(process:identity,fileDescriptor:fd)
                    let descriptorKey = "\(identity.pid):\(identity.startAbstime):\(fd)"
                    if path == nil, let baseline = sampledDescriptors[descriptorKey],
                       parsed.timestamp >= baseline.validFrom,
                       parsed.timestamp.timeIntervalSince(baseline.validFrom) <= 5 {
                        path = baseline.path
                        if baseline.special { nonRegularDescriptors.insert(descriptorKey) }
                    }
                }
                let resolvedPath = path.map(resolvePath)
                let key = identity.map { "\($0.pid):\($0.startAbstime)" }
                    ?? "unknown:\(parsed.threadID):\(parsed.processLabel)"
                var process = applicationByProcess[key] ?? DiskTraceProcess(
                    id:key,name:identity?.displayName ?? parsed.processLabel,pid:identity?.pid,startAbstime:identity?.startAbstime)
                process.name = identity?.displayName ?? parsed.processLabel
                let attribution: String
                if parsed.isDeviceIO {
                    if let device = parsed.devicePath, target.contains(device:device) { attribution = "target" }
                    else if parsed.devicePath == nil || parsed.devicePath == "/dev/NOTFOUND" || parsed.devicePath == "/dev/UNKNOWN" {
                        attribution = "unknownDevice"
                    } else { continue }
                } else if path != nil {
                    if identity.flatMap({ id in parsed.fileDescriptor.map { nonRegularDescriptors.contains("\(id.pid):\(id.startAbstime):\($0)") } }) == true { attribution = "excludedSpecial" }
                    else if let resolvedPath, resolvedPath.attribution != "other" { attribution = resolvedPath.attribution }
                    else { continue }
                } else {
                    // A live descriptor inspection cannot establish the kind
                    // of a historical, buffered call. Preserve unknown paths
                    // instead of repeatedly scanning the current FD table.
                    attribution = "unknownPath"
                }
                let direction: String = switch parsed.category { case .read: "read"; case .write: "write"; case .metadata: "metadata" }
                batch.append(DiskTraceEvent(timestamp:parsed.timestamp,operation:parsed.operation,
                    layer:parsed.isDeviceIO ? "device" : "request",direction:direction,
                    bytes:parsed.requestedBytes,path:resolvedPath?.canonical,device:parsed.devicePath,process:process,
                    attribution:attribution,succeeded:parsed.succeeded))
            case .unsupportedFormat:
                let fields = record.line.split(whereSeparator: \Character.isWhitespace)
                let process = DiskTraceProcess(id:identity.map { "\($0.pid):\($0.startAbstime)" } ?? "unknown:format",
                    name:identity?.displayName ?? "",pid:identity?.pid,startAbstime:identity?.startAbstime)
                batch.append(DiskTraceEvent(timestamp:date,operation:fields.dropFirst().first.map(String.init) ?? "",
                    layer:"request",direction:"metadata",bytes:nil,path:nil,device:nil,process:process,attribution:"format"))
            case .ignored:
                if let identity, case .closed(let fd) = FileAccessTraceDescriptorParser.parse(line:record.line) {
                    sampledDescriptors.removeValue(forKey:"\(identity.pid):\(identity.startAbstime):\(fd)")
                    nonRegularDescriptors.remove("\(identity.pid):\(identity.startAbstime):\(fd)")
                    descriptors.close(process:identity,fileDescriptor:fd)
                }
            case .failedCall: break
            }
        }
        try await repository.append(batch)
    }

    func sample(_ snapshot: SystemSnapshot) async throws -> Bool {
        defer {
            priorDevices = Dictionary(uniqueKeysWithValues: snapshot.disks.map { ($0.registryID,$0) })
            priorUptime = snapshot.uptime; priorDate = snapshot.date
        }
        let selectedStillPresent: Bool
        if let id = target.registryID {
            selectedStillPresent = snapshot.disks.contains { $0.registryID == id }
        } else {
            let expected = Set(target.mounts.filter { !$0.path.hasPrefix("/System/Volumes/") }.map(\.id))
            selectedStillPresent = expected.isSubset(of:Set(snapshot.volumes.map(\.id)))
        }
        guard selectedStillPresent else { return false }
        for current in snapshot.disks where target.physicalDevices.contains(current.bsdName) {
            if let prior = priorDevices.values.first(where: { $0.bsdName == current.bsdName }),prior.registryID != current.registryID { return false }
        }
        let signature = Set(snapshot.volumes.map { $0.id + ":" + $0.mountPath })
        if let prior = mountSignature, prior != signature {
            try await repository.quality("mountChanged",count:1,at:snapshot.date)
            let launch = DiskTraceLaunch(volume:nil,diskID:target.registryID,diskBSDName:target.physicalDevices.first,name:target.name,volumes:snapshot.volumes)
            if let resolved = try? await launch.resolve() {
                // Retain the selected stable mount identities for volume traces;
                // refresh all mounted boundaries so new external mounts cannot
                // silently become startup-volume paths.
                target.allMounts = resolved.allMounts
                resolvedPaths.removeAll(keepingCapacity:true)
                try await repository.recordMounts(resolved.allMounts,at:snapshot.date)
                if target.kind == .physicalDisk { target.mounts = resolved.mounts }
            }
        }
        mountSignature = signature
        if let priorUptime, let priorDate, priorDate >= startedAt,
           snapshot.uptime > priorUptime, snapshot.uptime - priorUptime < 15 {
            for current in snapshot.disks where current.isPhysical && target.physicalDevices.contains(current.bsdName) {
                guard let previous = priorDevices[current.registryID], current.bytesRead >= previous.bytesRead,
                      current.bytesWritten >= previous.bytesWritten else { continue }
                try await repository.appendDeviceSample(time:snapshot.date,duration:snapshot.uptime-priorUptime,
                    read:current.bytesRead-previous.bytesRead,write:current.bytesWritten-previous.bytesWritten,device:current.bsdName)
            }
        }
        return true
    }

    private func resolvePath(_ path:String) -> (canonical:String,attribution:String) {
        if let cached = resolvedPaths[path] { return cached }
        let value = (DiskTraceTarget.canonicalPath(path),isSpecial(path) ? "excludedSpecial" : target.contains(path:path) ? "target" : "other")
        if resolvedPaths.count >= 32_768 { resolvedPaths.removeAll(keepingCapacity:true) }
        resolvedPaths[path] = value
        return value
    }

    private func isSpecial(_ path:String) -> Bool {
        if path == "/dev" || path.hasPrefix("/dev/") { return true }
        if let cached = specialPaths[path] { return cached }
        var info = stat()
        guard lstat(path,&info) == 0 else { return false }
        let kind = info.st_mode & S_IFMT
        let special = kind == S_IFIFO || kind == S_IFSOCK || kind == S_IFCHR || kind == S_IFBLK
        if specialPaths.count > 32_768 { specialPaths.removeAll(keepingCapacity:true) }
        specialPaths[path] = special
        return special
    }
}
