import Darwin
import Foundation
import Testing
@testable import FindDiskKillerCore

@Suite(.serialized) struct StorageDirectoryIndexTests {
    private func sample() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.resolvingSymlinksInPath()
    }

    @discardableResult private func write(_ file: URL, bytes: Int = 8192) throws -> stat {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 3, count: bytes).write(to: file)
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw POSIXError(.EIO) }
        return info
    }

    @Test func supplementalAccountingExcludesClonedBlocksAndDeduplicatesHardLinks() throws {
        let root = try sample(), manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let first = root.appending(path: "a"), second = root.appending(path: "b")
        let allocation = try write(first, bytes: 1_048_576)
        guard clonefile(first.path, second.path, 0) == 0 else {
            if errno == ENOTSUP { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let independent = root.appending(path: "independent")
        let plain = try write(independent, bytes: 65_536)
        try manager.linkItem(at: independent, to: root.appending(path: "same"))
        var index = StorageDirectoryIndex(boundary: .init(paths: []) { _, _ in false })
        let report = try #require(try index.scan(root: root, volumeID: "volume", purpose: .testRuns))
        #expect(report.bytes == UInt64(plain.st_blocks) * 512)
        #expect(report.linksExcluded == 1)
        #expect(report.excludedSharedBytes == UInt64(allocation.st_blocks) * 1024)
        #expect(report.fallbackAllocationBytes == 0)
        #expect(report.items.allSatisfy { $0.coveragePurpose == .testRuns })
        #expect(report.displaySummary.excludedSharedBytes == report.excludedSharedBytes)
        // Prior tools still report their original allocation even when individual files share blocks.
        var other = StorageDirectoryIndex(boundary: .init(paths: []) { _, _ in false })
        let normal = try #require(try other.scan(root: root, volumeID: "volume", previous: report))
        #expect(normal.bytes == report.bytes + (report.excludedSharedBytes ?? 0))
        #expect(!normal.reused)
    }

    @Test func bulkAccountingMatchesLstatAndExcludesLinksAcrossEveryBoundary() throws {
        let root = try sample(), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let downloads = root.appending(path: "Downloads")
        let child = downloads.appending(path: "例子/target")
        let provider = child.appending(path: "provider")
        let info = try write(provider.appending(path: "payload"))
        let key = StoragePathIdentity(device: UInt64(info.st_dev), inode: info.st_ino)
        try fm.linkItem(at: provider.appending(path: "payload"), to: downloads.appending(path: "alias"))
        let first = try write(child.appending(path: "one"))
        try fm.linkItem(at: child.appending(path: "one"), to: root.appending(path: "second"))
        try fm.createSymbolicLink(at: child.appending(path: "cycle"), withDestinationURL: root)
        let manifest = try write(downloads.appending(path: "例子/Cargo.toml"))
        let lock = try write(downloads.appending(path: "例子/Cargo.lock"))
        let rust = try write(child.appending(path: ".rustc_info.json"))
        let sparse = downloads.appending(path: "sparse.dmg")
        try write(sparse)
        #expect(truncate(sparse.path, 2_000_000_000) == 0)
        var sparseStat = stat()
        #expect(lstat(sparse.path, &sparseStat) == 0)
        var index = StorageDirectoryIndex(boundary: .init(paths: [provider.path]) { key.device == $0 && key.inode == $1 })
        let report = try #require(try index.scan(root: downloads, volumeID: "volume"))
        let parent = try #require(try index.scan(root: root, volumeID: "volume"))
        #expect(try index.scan(root: child, volumeID: "volume") == nil)
        #expect(try index.scan(root: root, volumeID: "volume") == nil)
        let project = try #require(report.items.first { $0.kind == .target })
        #expect(project.manifest && project.lockfile)
        #expect(project.sharedBytes == UInt64(first.st_blocks) * 512)
        #expect(report.linksExcluded == 1 && parent.linksExcluded == 1)
        #expect(report.items.allSatisfy { !$0.isFile })
        #expect(report.skipped == 0 && parent.skipped == 0)
        let expected = [first, manifest, lock, rust, sparseStat].reduce(UInt64(0)) { $0 + UInt64($1.st_blocks) * 512 }
        #expect(report.bytes + parent.bytes == expected)
        #expect(report.items.reduce(UInt64(0)) { $0 + $1.bytes } == report.bytes)
    }

    @Test func directoryGroupsUseOutermostMatchAndRespectBundleAndWorkspaceBoundaries() throws {
        let root = try sample()
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["workspace/lib/package.json", "workspace/lib/yarn.lock", "workspace/lib/node_modules/target/cache",
                     "workspace/repo/.git/HEAD", "workspace/repo/node_modules/pkg", "Tool.app/Contents/node_modules/abc",
                     "CloudStorage/offline", "other/.build/release", "other/Package.swift"] {
            try write(root.appending(path: path))
        }
        var index = StorageDirectoryIndex(boundary: .init(paths: []) { _, _ in false })
        let report = try #require(try index.scan(root: root, volumeID: "volume"))
        let dependencies = report.items.filter { $0.kind == .dependencies }
        #expect(dependencies.count == 1)
        #expect(dependencies.first { $0.path.contains("/lib/") }?.lockfile == true)
        #expect(!dependencies.contains { $0.path.contains("/repo/") })
        #expect(!report.items.contains { $0.kind == .target || $0.path.contains("CloudStorage") })
        #expect(report.items.first { $0.kind == .swiftBuild }?.manifest == true)
        #expect(report.skipped == 1)
    }

    @Test func sameNamesRequireProducerEvidenceAndCannotInheritFromAncestors() throws {
        let root = try sample()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["Cargo.toml", "target/holiday", "stuff/target/.rustc_info.json", "stuff/build/file",
                     "stuff/.git/HEAD", "stuff/node_modules/file", "stuff/DerivedData/file", "stuff/.venv/file",
                     "rust/Cargo.toml", "rust/target/debug/.fingerprint/output", "java/pom.xml", "java/target/maven-status/data",
                     "js/package.json", "js/node_modules/data", "virtual/.venv/pyvenv.cfg", "swift/Package.swift", "swift/.build/data",
                     "fake/target/.rustc_info.json", "web/vite.config.ts", "web/dist/output"] {
            try write(root.appending(path: name))
        }
        try FileManager.default.createSymbolicLink(at: root.appending(path: "fake/Cargo.toml"),
                                                  withDestinationURL: root.appending(path: "Cargo.toml"))
        var index = StorageDirectoryIndex(boundary: .init(paths: []) { _, _ in false })
        let report = try #require(try index.scan(root: root, volumeID: "disk"))
        let identified = report.items.filter { $0.tool != nil }
        #expect(identified.count == 6)
        #expect(Set(identified.compactMap(\.tool)) == [.cargo, .maven, .node, .python, .swift, .javascript])
        #expect(identified.allSatisfy { $0.markers?.isEmpty == false })
        #expect(report.items.contains { $0.path == root.path + "/target" && $0.kind == .folder })
        #expect(report.items.reduce(UInt64(0)) { $0 + $1.bytes } == report.bytes)
    }

    @Test func persistedIndexInvalidatesOnWriteRenameDeletionAndVolumeChange() throws {
        let root = try sample(), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let path = root.appending(path: "project/target/data")
        try write(path)
        func scan(_ old: StorageDirectoryReport?, volume: String = "disk") throws -> StorageDirectoryReport {
            var index = StorageDirectoryIndex(boundary: .init(paths: []) { _, _ in false })
            return try #require(try index.scan(root: root, volumeID: volume, previous: old))
        }
        let encoded = try PropertyListEncoder().encode(scan(nil))
        let previous = try PropertyListDecoder().decode(StorageDirectoryReport.self, from: encoded)
        #expect(try scan(previous).bytes == previous.bytes)
        let presentation = previous.displaySummary
        #expect(presentation.items == previous.items && presentation.bytes == previous.bytes)
        #expect(try !scan(presentation).reused)
        #expect(try !scan(previous, volume: "new").reused)
        let changed = try write(path, bytes: 42000)
        let next = try scan(previous)
        #expect(!next.reused && next.bytes == UInt64(changed.st_blocks) * 512)
        #expect(next.items.first?.previousBytes == previous.bytes)
        let renamed = root.appending(path: "archive")
        try fm.moveItem(at: path, to: renamed)
        let moved = try scan(next)
        #expect(!moved.reused && moved.items.first?.kind == .folder)
        try fm.removeItem(at: renamed)
        #expect(try scan(moved).bytes == 0)
    }

    @Test func incrementalParentChecksBoundaryWithoutRecountingNestedCache() async throws {
        let root = try sample()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: ".npm/_cacache/group/content")
        try write(file)
        let session = StorageAnalysisSession(incremental: true)
        let analyzer = StorageAnalyzer(configuration: .init(homeDirectory: root, environment: [:],
            providerInventoryEnabled: false, discoversCodeRepositories: false), session: session)
        let initial = try await analyzer.scan()
        let repeated = try await analyzer.scan()
        #expect(initial.results == repeated.results)
        #expect(await session.reusedSourceIDs.contains(.npm))
        try write(file, bytes: 42_000)
        let changed = try await analyzer.scan()
        #expect(changed.totalAllocatedBytes > initial.totalAllocatedBytes)
        #expect(await session.reusedSourceIDs.isEmpty)
        #expect(try await analyzer.scan(force: true).results == changed.results)
    }

    @Test func bulkBatchesMatchIndividualStatAcrossBufferBoundaries() throws {
        let root = try sample()
        defer { try? FileManager.default.removeItem(at: root) }
        var expected: UInt64 = 0
        for i in 0..<1240 {
            let entry = try write(root.appending(path: "é-\(i)-" + String(repeating: "z", count: i % 111)), bytes: i + 1)
            expected += UInt64(entry.st_blocks) * 512
        }
        var index = StorageDirectoryIndex(boundary: .init(paths: []) { _, _ in false })
        let report = try #require(try index.scan(root: root, volumeID: "v"))
        #expect(report.bytes == expected && report.count == 1240 && report.skipped == 0)
        #expect(report.items.first?.logicalBytes == 1240 * 1241 / 2)
    }
}
