import Darwin
import Foundation

public enum CapacityScope: Int, Sendable {
    case container, volume, constrainedVolume
}

/// Identity is an in-memory UUID only. The database stores a keyed digest.
struct CapacityReading: Sendable, Equatable {
    let identity: String
    let name: String
    let scope: CapacityScope
    let startup: Bool
    let total: Int64
    let available: Int64

    var valid: Bool { !identity.isEmpty && total > 0 && (0...total).contains(available) }
}

struct CapacityObservation: Sendable {
    let reading: CapacityReading
    let epoch: Int64
    let segment: Int64
}

/// A missing observation, a reconnect, a new session or a resize breaks the line.
struct CapacityTimeline: Sendable {
    private var previous: [String: CapacityObservation] = [:]
    private var lastSlot: Int64?
    private var lastTime: Date?
    private var lastUptime: TimeInterval?
    private var mounts: [String] = []
    private var devices: [UInt64] = []

    mutating func isDue(at date: Date, uptime: TimeInterval, volumes: [VolumeInfo], disks: [RawDiskCounter]) -> Bool {
        let current = volumes.lazy.filter { $0.isLocal && ($0.isWritable || $0.mountPath == "/") }.map(\.id)
        let physical = disks.lazy.filter(\.isPhysical).map(\.registryID)
        if let lastTime, let lastUptime {
            let elapsed = date.timeIntervalSince(lastTime)
            if elapsed <= 0 || elapsed > 90 || abs(elapsed - (uptime - lastUptime)) > 2 {
                previous.removeAll()
                lastSlot = nil
            }
        }
        if !mounts.elementsEqual(current) || !devices.elementsEqual(physical) {
            let newMounts = Array(current), newDevices = Array(physical)
            if Set(mounts) != Set(newMounts) || Set(devices) != Set(newDevices) { lastSlot = nil }
            mounts = newMounts
            devices = newDevices
        }
        lastTime = date
        lastUptime = uptime
        let slot = Int64(date.timeIntervalSince1970) / 300
        guard slot != lastSlot else { return false }
        lastSlot = slot
        return true
    }

    mutating func observe(_ readings: [CapacityReading], at date: Date) -> [CapacityObservation] {
        let epoch = Int64(date.timeIntervalSince1970)
        var next: [String: CapacityObservation] = [:]
        for reading in readings where reading.valid {
            let prior = previous[reading.identity]
            let segment: Int64
            if let prior, prior.reading.total == reading.total, (1...390).contains(epoch - prior.epoch) {
                segment = prior.segment
            } else {
                segment = Int64.random(in: 1...Int64.max)
            }
            next[reading.identity] = .init(reading: reading, epoch: epoch, segment: segment)
        }
        previous = next
        return Array(next.values)
    }
}

enum CapacitySampler {
    struct Mount: Sendable {
        let device: String
        let uuid: UUID
        let name: String
        let startup: Bool
        let apfs: Bool
        let total: Int64
        let available: Int64

        init(device: String, uuid: UUID, name: String, startup: Bool, apfs: Bool, total: Int64, available: Int64) {
            self.device = device
            self.uuid = uuid
            self.name = name
            self.startup = startup
            self.apfs = apfs
            self.total = total
            self.available = available
        }

        init?(_ info: VolumeInfo) {
            guard info.isLocal else { return nil }
            // The boot snapshot has its own UUID. Resolve the writable Data volume instead.
            let startup = info.mountPath == "/"
            let path = startup ? "/System/Volumes/Data" : info.mountPath
            var fs = statfs()
            guard statfs(path, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0,
                  fs.f_flags & UInt32(MNT_RDONLY) == 0, fs.f_bsize > 0,
                  fs.f_blocks <= Int64.max / Int64(fs.f_bsize), fs.f_bavail <= fs.f_blocks,
                  decodeCString(&fs.f_mntonname) == path,
                  let id = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
                  let uuid = UUID(uuidString: id), startup || UUID(uuidString: info.id) == uuid else { return nil }
            let source = decodeCString(&fs.f_mntfromname)
            guard source.hasPrefix("/dev/disk") else { return nil }
            self.init(device: String(source.dropFirst(5)), uuid: uuid, name: info.name, startup: startup,
                      apfs: decodeCString(&fs.f_fstypename) == "apfs",
                      total: Int64(fs.f_blocks) * Int64(fs.f_bsize), available: Int64(fs.f_bavail) * Int64(fs.f_bsize))
        }
    }

    static func collect(volumes: [VolumeInfo], disks: [RawDiskCounter]) async -> [CapacityReading] {
        let physical = Set(disks.filter(\.isPhysical).map(\.bsdName))
        guard !physical.isEmpty else { return [] }
        let mounts = volumes.compactMap(Mount.init)
        let data = mounts.contains(where: \.apfs) ? try? await DiskutilCommandRunner().runAPFSContainers() : nil
        return resolve(mounts: mounts, physical: physical, inventory: data)
    }

    static func resolve(mounts: [Mount], physical: Set<String>, inventory: Data?) -> [CapacityReading] {
        var result: [String: CapacityReading] = [:]
        for mount in mounts where !mount.apfs {
            guard let disk = wholeDiskBSDName(mount.device), physical.contains(disk) else { continue }
            let id = "volume:" + mount.uuid.uuidString
            result[id] = .init(identity: id, name: mount.name, scope: .volume, startup: mount.startup,
                               total: mount.total, available: mount.available)
        }
        // Never substitute a mounted volume for an unresolved APFS container.
        let list = inventory.flatMap { try? PropertyListDecoder().decode(Inventory.self, from: $0) }
        let byDevice = Dictionary(mounts.filter(\.apfs).map { ($0.device, $0) }, uniquingKeysWith: { a, _ in a })
        for container in list?.Containers ?? [] {
            guard let id = container.APFSContainerUUID.flatMap(UUID.init(uuidString:)),
                  let total = container.CapacityCeiling, let free = container.CapacityFree,
                  let stores = container.PhysicalStores, !stores.isEmpty,
                  stores.allSatisfy({ wholeDiskBSDName($0.DeviceIdentifier).map(physical.contains) == true }) else { continue }
            var owner: Mount?
            for volume in container.Volumes ?? [] {
                guard let device = volume.DeviceIdentifier, let mount = byDevice[device],
                      volume.APFSVolumeUUID.flatMap(UUID.init(uuidString:)) == mount.uuid else { continue }
                if owner == nil || mount.startup { owner = mount }
                let quota = volume.CapacityQuota ?? 0
                if quota > 0 || (volume.CapacityReserve ?? 0) > 0 {
                    let key = "limited:" + mount.uuid.uuidString
                    var available = mount.available
                    if quota > 0 {
                        guard let used = volume.CapacityInUse, used >= 0 else { continue }
                        available = min(available, max(0, quota - used))
                    }
                    result[key] = .init(identity: key, name: mount.name, scope: .constrainedVolume, startup: false,
                                        total: quota > 0 ? min(quota, mount.total) : mount.total, available: available)
                }
            }
            if let owner {
                let key = "container:" + id.uuidString
                result[key] = .init(identity: key, name: owner.name, scope: .container,
                                    startup: owner.startup, total: total, available: free)
            }
        }
        return result.values.filter(\.valid)
    }

    private struct Inventory: Decodable {
        var Containers: [Container]
        struct Container: Decodable {
            var APFSContainerUUID: String?
            var CapacityCeiling, CapacityFree: Int64?
            var PhysicalStores: [Store]?
            var Volumes: [Volume]?
        }
        struct Store: Decodable { var DeviceIdentifier: String }
        struct Volume: Decodable {
            var DeviceIdentifier, APFSVolumeUUID: String?
            var CapacityQuota, CapacityReserve, CapacityInUse: Int64?
        }
    }
}
