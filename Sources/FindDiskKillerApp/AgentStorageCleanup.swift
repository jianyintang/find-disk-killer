import AppKit
import Darwin
import FindDiskKillerCore
import Foundation
import SwiftUI

struct AgentStorageCleanupReview: Identifiable, Sendable {
    let id = UUID()
    let families: [AgentStorageThreadFamily]
    let totalBytes: UInt64
    init(families: [AgentStorageThreadFamily]) {
        self.families = families.sorted { $0.updatedAt > $1.updatedAt }
        totalBytes = families.reduce(0) { $0.addingClamped($1.attributedBytes) }
    }

    // Only the optional estimate needs this materialization. Opening a sheet
    // must not resolve filesystem paths on the main actor.
    var artifacts: [AgentStorageCleanupArtifact] {
        var identities = Set<AgentStorageCleanupIdentity>()
        return families.flatMap(AgentStorageCleanupValidator.officialArtifacts).filter {
            identities.insert(AgentStorageCleanupIdentity($0)).inserted
        }
    }
    var reclaimableBytes: UInt64 { artifacts.reduce(0) { $0.addingClamped($1.allocatedBytes) } }
    var retainedBytes: UInt64 {
        let reclaimable = reclaimableBytes
        return totalBytes >= reclaimable ? totalBytes - reclaimable : 0
    }
}

enum AgentStorageCleanupAvailability: Equatable, Sendable {
    case checking
    case preview
    case ready
    case active
    case changed
    case unsupported(String)
}

enum AgentStorageCleanupOutcome: Equatable, Sendable {
    case succeeded
    case skipped(String)
    case failed(String)
    case cancelled
}

struct AgentStorageCleanupTarget: Identifiable, Sendable {
    let family: AgentStorageThreadFamily
    let immediateArtifacts: [AgentStorageCleanupArtifact]
    var availability: AgentStorageCleanupAvailability
    var outcome: AgentStorageCleanupOutcome?

    var id: String { family.id }
    var immediateBytes: UInt64 {
        immediateArtifacts.reduce(0) { $0.addingClamped($1.allocatedBytes) }
    }
    var logicalBytes: UInt64 { family.databaseAttributedBytes }
    var retainedBytes: UInt64 {
        family.attributedBytes >= immediateBytes ? family.attributedBytes - immediateBytes : 0
    }
}

struct AgentStorageCleanupResult: Sendable {
    let targets: [AgentStorageCleanupTarget]
    let measuredReleasedBytes: UInt64

    var succeededCount: Int { targets.count(where: { $0.outcome == .succeeded }) }
    var changedStorage: Bool { succeededCount > 0 }
    var providersRequiringRefresh: Set<AgentStorageProvider> {
        Set(targets.compactMap { target in
            guard let outcome = target.outcome, outcome != .cancelled else { return nil }
            return target.family.provider
        })
    }
    var skippedCount: Int {
        targets.count { target in
            if case .skipped = target.outcome { return true }
            return target.outcome == .cancelled
        }
    }
    var failedCount: Int {
        targets.count { target in
            if case .failed = target.outcome { return true }
            return false
        }
    }
}

enum AgentStorageCleanupValidator {
    static func eligibleArtifacts(
        from artifacts: [AgentStorageCleanupArtifact]
    ) -> [AgentStorageCleanupArtifact] {
        artifacts.filter(isStillEligible)
    }

    static func isStillEligible(_ artifact: AgentStorageCleanupArtifact) -> Bool {
        var value = stat()
        guard lstat(artifact.path, &value) == 0,
              (value.st_mode & S_IFMT) == S_IFREG,
              value.st_nlink == 1,
              UInt64(value.st_dev) == artifact.device,
              UInt64(value.st_ino) == artifact.inode,
              Int64(value.st_size) == artifact.logicalBytes,
              Int64(value.st_blocks) == artifact.blocks,
              Int64(value.st_mtimespec.tv_sec) == artifact.modifiedSeconds,
              Int64(value.st_mtimespec.tv_nsec) == artifact.modifiedNanoseconds
        else { return false }
        return true
    }

    static func officialArtifacts(for family: AgentStorageThreadFamily) -> [AgentStorageCleanupArtifact] {
        if family.provider.usesTranscriptTrash { return family.cleanupArtifacts }
        if family.provider == .openCode { return [] }
        let artifacts: [AgentStorageCleanupArtifact]
        if family.provider == .claude {
            guard family.sourceKind == .claudeCode else { return [] }
            guard let mainPath = family.path else { return [] }
            let sessionDirectory = URL(fileURLWithPath: mainPath)
                .deletingLastPathComponent()
                .appending(path: family.nativeThreadID, directoryHint: .isDirectory)
                .standardizedFileURL.path
            artifacts = family.cleanupArtifacts.filter { artifact in
                let path = URL(fileURLWithPath: artifact.path).standardizedFileURL.path
                return path == URL(fileURLWithPath: mainPath).standardizedFileURL.path
                    || path.hasPrefix(sessionDirectory + "/")
            }
        } else {
            guard family.provider == .codex, let sourcePath = family.sourcePath else { return [] }
            let canonicalSource = URL(fileURLWithPath: sourcePath, isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL.path
            let sourcePrefix = canonicalSource.hasSuffix("/") ? canonicalSource : canonicalSource + "/"
            artifacts = family.cleanupArtifacts.filter { artifact in
                guard artifact.category == .conversation else { return false }
                let canonicalPath = URL(fileURLWithPath: artifact.path)
                    .resolvingSymlinksInPath()
                    .standardizedFileURL.path
                guard canonicalPath.hasPrefix(sourcePrefix) else { return false }
                let relativePath = String(canonicalPath.dropFirst(sourcePrefix.count))
                let first = relativePath.split(separator: "/").first.map(String.init)
                return first == "sessions" || first == "archived_sessions"
            }
        }
        var identities = Set<AgentStorageCleanupIdentity>()
        return artifacts.filter { identities.insert(AgentStorageCleanupIdentity($0)).inserted }
    }

    static func sourceIdentityIsValid(_ family: AgentStorageThreadFamily) -> Bool {
        guard !family.nativeThreadID.isEmpty,
              let sourcePath = family.sourcePath,
              sourcePath.hasPrefix("/"),
              let mainPath = family.path
        else { return false }
        let canonicalSource = URL(fileURLWithPath: sourcePath).standardizedFileURL.path
        let canonicalMain = URL(fileURLWithPath: mainPath).standardizedFileURL.path
        guard canonicalMain == canonicalSource || canonicalMain.hasPrefix(canonicalSource + "/") else {
            return false
        }
        let subagentIDs = Set(family.subagents.map(\.nativeID))
        guard subagentIDs.count == family.subagents.count,
              !subagentIDs.contains(family.nativeThreadID),
              family.subagents.allSatisfy({ node in
                  guard node.depth > 0,
                        let parentID = node.parentID,
                        parentID == family.nativeThreadID || subagentIDs.contains(parentID),
                        parentID != node.nativeID
                  else { return false }
                  guard let path = node.path else { return true }
                  let canonicalPath = URL(fileURLWithPath: path).standardizedFileURL.path
                  return canonicalPath.hasPrefix(canonicalSource + "/")
              })
        else { return false }
        if family.provider.usesTranscriptTrash || family.provider == .ollama { return family.sourceKind == .localChats }
        if family.provider == .claude {
            return canonicalMain.contains(family.nativeThreadID)
                && family.projectPath?.hasPrefix("/") == true
        }
        if family.provider == .openCode {
            guard family.sourceKind == .openCode,
                  OpenCodeDataDirectory.environment(for: canonicalSource) != nil,
                  canonicalMain == URL(fileURLWithPath: canonicalSource)
                      .appending(path: "opencode.db")
                      .standardizedFileURL.path
            else { return false }
            var value = stat()
            return lstat(canonicalMain, &value) == 0
                && (value.st_mode & S_IFMT) == S_IFREG
        }
        return family.sourceKind == .codexHome
    }

    static func deletionScopeMatchesSnapshot(
        _ family: AgentStorageThreadFamily,
        artifacts: [AgentStorageCleanupArtifact], home: URL = StorageReadScope.home
    ) -> Bool {
        if family.provider == .ollama {
            return artifacts.isEmpty && family.ollamaSnapshot?.matches(family, home: home) == true
        }
        if family.provider.usesTranscriptTrash {
            return artifacts == family.cleanupArtifacts && LocalTranscriptScope.matches(family, home: home)
        }
        if family.provider == .openCode {
            guard family.sourceKind == .openCode,
                  let sourcePath = family.sourcePath,
                  let mainPath = family.path,
                  OpenCodeDataDirectory.environment(for: sourcePath) != nil
            else { return false }
            let expectedMain = URL(fileURLWithPath: sourcePath)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .appending(path: "opencode.db")
                .standardizedFileURL.path
            var value = stat()
            return URL(fileURLWithPath: mainPath)
                .resolvingSymlinksInPath()
                .standardizedFileURL.path == expectedMain
                && lstat(expectedMain, &value) == 0
                && (value.st_mode & S_IFMT) == S_IFREG
                && artifacts.isEmpty
        }
        guard family.provider == .claude else { return family.sourceKind == .codexHome }
        guard family.sourceKind == .claudeCode, let mainPath = family.path else { return false }
        let main = URL(fileURLWithPath: mainPath).standardizedFileURL
        let sessionDirectory = main.deletingLastPathComponent()
            .appending(path: family.nativeThreadID, directoryHint: .isDirectory)
        var currentPaths: Set<String> = []
        var mainStat = stat()
        guard lstat(main.path, &mainStat) == 0, (mainStat.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        currentPaths.insert(main.path)
        if FileManager.default.fileExists(atPath: sessionDirectory.path) {
            guard let enumerator = FileManager.default.enumerator(
                at: sessionDirectory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { return false }
            for case let url as URL in enumerator {
                var value = stat()
                guard lstat(url.path, &value) == 0 else { return false }
                if (value.st_mode & S_IFMT) == S_IFREG { currentPaths.insert(url.standardizedFileURL.path) }
            }
        }
        return currentPaths == Set(artifacts.map {
            URL(fileURLWithPath: $0.path).standardizedFileURL.path
        })
    }
}

struct LocalTranscriptTrashAdapter: AgentStorageCleanupCapabilityProviding {
    let home: URL
    let move: @Sendable (URL) throws -> URL

    init(home: URL = StorageReadScope.home, move: @escaping @Sendable (URL) throws -> URL = { url in
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        guard let destination else { throw CocoaError(.fileWriteUnknown) }
        return destination as URL
    }) {
        self.home = home
        self.move = move
    }

    func availability(for family: AgentStorageThreadFamily) async -> AgentStorageCleanupAvailability {
        family.provider.usesTranscriptTrash ? .ready : .changed
    }

    func delete(_ family: AgentStorageThreadFamily) async -> AgentStorageCleanupOutcome {
        guard !StorageReadScope.isReadOnly, LocalTranscriptScope.matches(family, home: home),
              family.cleanupArtifacts.allSatisfy(AgentStorageCleanupValidator.isStillEligible) else {
            return .skipped("文件身份已变化")
        }
        // Move the main transcript last. Restore earlier moves on failure without replacing new files.
        var moved: [(from: URL, to: URL)] = []
        do {
            for item in family.cleanupArtifacts.sorted(by: { $0.path != family.path && $1.path == family.path }) {
                let source = URL(fileURLWithPath: item.path)
                guard LocalTranscriptScope.isCanonical(item.path),
                      AgentStorageCleanupValidator.isStillEligible(item) else { throw CocoaError(.fileReadUnknown) }
                let destination = try move(source)
                moved.append((source, destination))
                var value = stat()
                guard lstat(destination.path, &value) == 0, UInt64(value.st_ino) == item.inode,
                      UInt64(value.st_dev) == item.device, lstat(source.path, &value) != 0, errno == ENOENT else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            return .succeeded
        } catch {
            for item in moved.reversed() where LocalTranscriptScope.isCanonical(item.from.deletingLastPathComponent().path) {
                try? FileManager.default.moveItem(at: item.to, to: item.from)
            }
            return .failed("移动未完成，请检查废纸篓并重新分析。")
        }
    }
}

private struct ReadOnlyChatAdapter: AgentStorageCleanupCapabilityProviding {
    func availability(for family: AgentStorageThreadFamily) async -> AgentStorageCleanupAvailability {
        .unsupported(L10n.text("仅分析"))
    }
    func delete(_ family: AgentStorageThreadFamily) async -> AgentStorageCleanupOutcome {
        .skipped(L10n.text("仅分析"))
    }
}

protocol AgentStorageCleanupCapabilityProviding: Sendable {
    func availability(for family: AgentStorageThreadFamily) async -> AgentStorageCleanupAvailability
    func delete(_ family: AgentStorageThreadFamily) async -> AgentStorageCleanupOutcome
    func resetDetection() async
}

extension AgentStorageCleanupCapabilityProviding {
    func resetDetection() async {}
}

protocol AgentStorageCleanupActivityInspecting: Sendable {
    func isActive(
        family: AgentStorageThreadFamily,
        artifacts: [AgentStorageCleanupArtifact]
    ) async throws -> Bool
}

struct AgentStorageLsofActivityInspector: AgentStorageCleanupActivityInspecting {
    func isActive(
        family: AgentStorageThreadFamily,
        artifacts: [AgentStorageCleanupArtifact]
    ) async throws -> Bool {
        if family.provider == .ollama, let databasePath = family.path {
            return try await hasOpenHandle(for: [databasePath])
        }
        if family.provider == .openCode, let databasePath = family.path {
            guard OpenCodeSessionSchema.verified(family) != nil else { return true }
            return try await hasOpenHandle(for: [databasePath])
        }
        if family.provider.usesTranscriptTrash {
            if family.updatedAt > Date().addingTimeInterval(-300) || artifacts.contains(where: {
                $0.modifiedSeconds > Int64(Date().timeIntervalSince1970) - 300
            }) { return true }
            return try await hasOpenHandle(for: artifacts.map(\.path))
        }
        if try await hasOpenWriter(for: artifacts) { return true }
        guard family.sourceKind == .claudeCode, let projectPath = family.projectPath else {
            return false
        }
        return try await hasClaudeCodeProcess(in: projectPath)
    }

    func hasOpenWriter(for artifacts: [AgentStorageCleanupArtifact]) async throws -> Bool {
        guard !artifacts.isEmpty else { return false }
        return try await hasOpenWriter(for: artifacts.map(\.path))
    }

    private func hasOpenWriter(for paths: [String]) async throws -> Bool {
        return try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            process.arguments = ["-Fpa", "-w"] + paths
            let output = Pipe()
            process.standardOutput = output
            process.standardError = Pipe()
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 || process.terminationStatus == 1 else {
                throw AgentStorageCleanupError.activityInspectionUnavailable
            }
            return String(decoding: data, as: UTF8.self)
                .split(separator: "\n")
                .contains { $0 == "aw" || $0 == "au" }
        }.value
    }

    private func hasOpenHandle(for paths: [String]) async throws -> Bool {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            process.arguments = ["-Fpa", "-w"] + paths
            let output = Pipe()
            process.standardOutput = output
            process.standardError = Pipe()
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 || process.terminationStatus == 1 else {
                throw AgentStorageCleanupError.activityInspectionUnavailable
            }
            return String(decoding: data, as: UTF8.self)
                .split(separator: "\n")
                .contains { $0.first == "p" }
        }.value
    }

    private func hasClaudeCodeProcess(in projectPath: String) async throws -> Bool {
        try await Task.detached(priority: .userInitiated) {
            let processList = Process()
            processList.executableURL = URL(fileURLWithPath: "/bin/ps")
            processList.arguments = ["-axo", "pid=,command="]
            let output = Pipe()
            processList.standardOutput = output
            processList.standardError = Pipe()
            try processList.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            processList.waitUntilExit()
            guard processList.terminationStatus == 0 else {
                throw AgentStorageCleanupError.activityInspectionUnavailable
            }

            let pids = String(decoding: data, as: UTF8.self)
                .split(separator: "\n")
                .compactMap(Self.claudeCodePID)
            guard !pids.isEmpty else { return false }

            let lsof = Process()
            lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            lsof.arguments = [
                "-Fpn", "-w", "-a", "-d", "cwd", "-p",
                pids.map(String.init).joined(separator: ",")
            ]
            let cwdOutput = Pipe()
            lsof.standardOutput = cwdOutput
            lsof.standardError = Pipe()
            try lsof.run()
            let cwdData = cwdOutput.fileHandleForReading.readDataToEndOfFile()
            lsof.waitUntilExit()
            guard lsof.terminationStatus == 0 || lsof.terminationStatus == 1 else {
                throw AgentStorageCleanupError.activityInspectionUnavailable
            }
            let expected = URL(fileURLWithPath: projectPath)
                .resolvingSymlinksInPath().standardizedFileURL.path
            return String(decoding: cwdData, as: UTF8.self)
                .split(separator: "\n")
                .filter { $0.first == "n" }
                .map { String($0.dropFirst()) }
                .contains {
                    URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
                        == expected
                }
        }.value
    }

    private static func claudeCodePID(_ line: Substring) -> Int32? {
        let fields = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        guard fields.count == 2, let pid = Int32(fields[0]) else { return nil }
        let command = fields[1].lowercased()
        guard !command.contains("/claude.app/contents/") else { return nil }
        let executable = command.split(whereSeparator: { $0.isWhitespace })
            .first.map(String.init) ?? ""
        let basename = URL(fileURLWithPath: executable).lastPathComponent
        guard basename == "claude"
                || command.contains("/bin/claude")
                || command.contains("@anthropic-ai/claude-code")
        else { return nil }
        return pid
    }
}

enum AgentStorageCleanupError: LocalizedError {
    case activityInspectionUnavailable
    case helperUnavailable
    case invalidProtocol
    case providerHomeMismatch
    case timedOut

    var errorDescription: String? {
        switch self {
        case .activityInspectionUnavailable: L10n.text("无法确认文件是否正在写入")
        case .helperUnavailable: L10n.text("未找到兼容的官方清理入口")
        case .invalidProtocol: L10n.text("官方清理协议不兼容")
        case .providerHomeMismatch: L10n.text("官方服务的数据目录与扫描来源不一致")
        case .timedOut: L10n.text("官方清理服务响应超时")
        }
    }
}

actor AgentStorageCleanupCoordinator {
    private static let maximumConcurrentPreparationChecks = 6

    private let codex: any AgentStorageCleanupCapabilityProviding
    private let claude: any AgentStorageCleanupCapabilityProviding
    private let openCode: any AgentStorageCleanupCapabilityProviding
    private let activityInspector: any AgentStorageCleanupActivityInspecting
    private let transcript: LocalTranscriptTrashAdapter
    private let previewOnly: Bool
    private var capabilityCache: [String: AgentStorageCleanupAvailability] = [:]

    init(
        codex: any AgentStorageCleanupCapabilityProviding = CodexAppServerCleanupAdapter(),
        claude: any AgentStorageCleanupCapabilityProviding = ClaudeSDKCleanupAdapter(),
        openCode: any AgentStorageCleanupCapabilityProviding = OpenCodeCLIAdapter(),
        activityInspector: any AgentStorageCleanupActivityInspecting = AgentStorageLsofActivityInspector(),
        transcript: LocalTranscriptTrashAdapter = LocalTranscriptTrashAdapter(),
        previewOnly: Bool = false
    ) {
        self.transcript = transcript
        self.codex = codex
        self.claude = claude
        self.openCode = openCode
        self.activityInspector = activityInspector
        self.previewOnly = StorageReadScope.isReadOnly || previewOnly
    }

    func prepare(
        _ review: AgentStorageCleanupReview,
        didUpdate: @Sendable ([AgentStorageCleanupTarget]) async -> Void = { _ in }
    ) async -> [AgentStorageCleanupTarget] {
        var targets = [AgentStorageCleanupTarget]()
        targets.reserveCapacity(review.families.count)
        for family in review.families {
            guard !Task.isCancelled else { return [] }
            targets.append(Self.checkingTarget(for: family))
        }
        await didUpdate(targets)
        guard !Task.isCancelled else { return targets }

        // Each published array can force copy-on-write. Bound the number of copies on
        // large selections while delivering the first change and the final state.
        let stride = max(1, targets.count / 24)
        let isPreview = previewOnly
        let home = transcript.home
        let validationIndices = Array(targets.indices)
        await withTaskGroup(of: (Int, Bool).self) { group in
            var iterator = validationIndices.makeIterator()

            func submit(_ index: Int) {
                let target = targets[index]
                group.addTask {
                    let isValid = AgentStorageCleanupValidator.sourceIdentityIsValid(target.family)
                        && target.immediateArtifacts.allSatisfy(AgentStorageCleanupValidator.isStillEligible)
                        && AgentStorageCleanupValidator.deletionScopeMatchesSnapshot(
                            target.family,
                            artifacts: target.immediateArtifacts, home: home
                        )
                    return (index, isValid)
                }
            }

            for _ in 0..<min(Self.maximumConcurrentPreparationChecks, validationIndices.count) {
                if let index = iterator.next() { submit(index) }
            }
            var changed = 0
            while let (index, isValid) = await group.next() {
                if Task.isCancelled { group.cancelAll(); break }
                if !isValid || isPreview {
                    if targets[index].family.provider == .ollama && targets[index].family.ollamaSnapshot == nil {
                        targets[index].availability = .unsupported("请退出 Ollama 后重新分析")
                    } else {
                        targets[index].availability = isValid ? .preview : .changed
                    }
                    changed += 1
                    if changed == 1 || changed.isMultiple(of: stride) { await didUpdate(targets) }
                }
                if let nextIndex = iterator.next() { submit(nextIndex) }
            }
        }

        guard !Task.isCancelled else { return targets }
        if previewOnly {
            // No CLI, runtime probing, process inspection, or database open in preview.
            await didUpdate(targets)
            return targets
        }

        var representativeByCapabilityKey: [String: Int] = [:]
        for index in targets.indices where targets[index].availability == .checking {
            let key = capabilityKey(for: targets[index].family)
            representativeByCapabilityKey[key] = representativeByCapabilityKey[key] ?? index
        }
        for (key, representativeIndex) in representativeByCapabilityKey {
            guard !Task.isCancelled else { return targets }
            let availability: AgentStorageCleanupAvailability
            if targets[representativeIndex].family.provider == .ollama {
                let family = targets[representativeIndex].family
                if (try? await activityInspector.isActive(family: family, artifacts: [])) != false {
                    availability = .active
                } else if family.ollamaSnapshot?.supportsDeletion(home: home) == true {
                    availability = .ready
                } else {
                    availability = .unsupported("不支持此版本的会话数据库")
                }
                for index in targets.indices where targets[index].availability == .checking && capabilityKey(for: targets[index].family) == key {
                    targets[index].availability = availability
                }
                await didUpdate(targets)
                continue
            } else if let cached = capabilityCache[key] {
                availability = cached
            } else {
                let family = targets[representativeIndex].family
                availability = await adapter(for: family).availability(for: family)
                guard !Task.isCancelled else { return targets }
                capabilityCache[key] = availability
            }
            guard availability != .ready else { continue }
            for index in targets.indices
            where targets[index].availability == .checking
                && capabilityKey(for: targets[index].family) == key {
                targets[index].availability = availability
            }
            await didUpdate(targets)
        }

        guard !Task.isCancelled else { return targets }
        let pendingIndices = targets.indices.filter { targets[$0].availability == .checking }
        let inspector = activityInspector
        await withTaskGroup(of: (Int, AgentStorageCleanupAvailability).self) { group in
            var iterator = pendingIndices.makeIterator()

            func submit(_ index: Int) {
                let family = targets[index].family
                let artifacts = targets[index].immediateArtifacts
                group.addTask {
                    guard !Task.isCancelled else { return (index, .checking) }
                    do {
                        let isActive = try await inspector.isActive(family: family, artifacts: artifacts)
                        return (index, isActive ? .active : .ready)
                    } catch {
                        return (index, .active)
                    }
                }
            }

            for _ in 0..<min(Self.maximumConcurrentPreparationChecks, pendingIndices.count) {
                if let index = iterator.next() { submit(index) }
            }
            var checked = 0
            var lastUpdate = ContinuousClock.now
            while let (index, availability) = await group.next() {
                if Task.isCancelled { group.cancelAll(); break }
                targets[index].availability = availability
                checked += 1
                if checked == 1 || checked == pendingIndices.count || checked.isMultiple(of: stride)
                    || lastUpdate.duration(to: .now) >= .milliseconds(120) {
                    await didUpdate(targets)
                    lastUpdate = .now
                }
                if let nextIndex = iterator.next() { submit(nextIndex) }
            }
        }
        return targets
    }

    func resetDetection() async {
        capabilityCache.removeAll()
        await codex.resetDetection()
        await claude.resetDetection()
        await openCode.resetDetection()
    }

    private static func checkingTarget(for family: AgentStorageThreadFamily) -> AgentStorageCleanupTarget {
        AgentStorageCleanupTarget(
            family: family,
            immediateArtifacts: AgentStorageCleanupValidator.officialArtifacts(for: family),
            availability: .checking,
            outcome: nil
        )
    }

    func execute(
        _ prepared: [AgentStorageCleanupTarget],
        shouldCancel: @Sendable () async -> Bool,
        didUpdate: @Sendable ([AgentStorageCleanupTarget]) async -> Void
    ) async -> AgentStorageCleanupResult {
        var targets = prepared
        let before = allocatedBytesStillPresent(in: targets)
        for index in targets.indices {
            let cancelled = await shouldCancel()
            if previewOnly || StorageReadScope.isReadOnly || cancelled {
                for pending in targets.indices where targets[pending].outcome == nil {
                    targets[pending].outcome = .cancelled
                }
                await didUpdate(targets)
                break
            }
            guard targets[index].outcome == nil else { continue }
            guard targets[index].availability == .ready else {
                targets[index].outcome = .skipped(skipReason(targets[index].availability))
                await didUpdate(targets)
                continue
            }
            if targets[index].family.provider == .ollama {
                // A single transaction per shared store. A successful first delete would
                // otherwise invalidate the file signature for every remaining selection.
                let family = targets[index].family
                let batch = targets.indices.filter {
                    targets[$0].availability == .ready && targets[$0].family.provider == .ollama
                        && targets[$0].family.path == family.path && targets[$0].outcome == nil
                }
                let outcome: AgentStorageCleanupOutcome
                if (try? await activityInspector.isActive(family: family, artifacts: [])) != false {
                    outcome = Task.isCancelled ? .cancelled : .skipped("聊天仍在活动")
                } else if await shouldCancel() {
                    outcome = .cancelled
                } else if family.ollamaSnapshot?.delete(batch.map({ targets[$0].family }), home: transcript.home) == true {
                    outcome = .succeeded
                } else {
                    outcome = Task.isCancelled ? .cancelled : .failed("数据库未更新，请重新分析")
                }
                for i in batch { targets[i].outcome = outcome }
                await didUpdate(targets)
                continue
            }
            let artifacts = targets[index].immediateArtifacts
            guard AgentStorageCleanupValidator.sourceIdentityIsValid(targets[index].family),
                  artifacts.allSatisfy(AgentStorageCleanupValidator.isStillEligible),
                  AgentStorageCleanupValidator.deletionScopeMatchesSnapshot(
                    targets[index].family,
                    artifacts: artifacts, home: transcript.home
                  )
            else {
                targets[index].outcome = .skipped("文件身份已变化")
                await didUpdate(targets)
                continue
            }
            do {
                guard try await !activityInspector.isActive(
                    family: targets[index].family,
                    artifacts: artifacts
                ) else {
                    targets[index].outcome = .skipped("聊天仍在活动")
                    await didUpdate(targets)
                    continue
                }
            } catch {
                targets[index].outcome = .skipped("无法确认活动状态")
                await didUpdate(targets)
                continue
            }
            targets[index].outcome = await adapter(for: targets[index].family)
                .delete(targets[index].family)
            await didUpdate(targets)
        }
        let after = allocatedBytesStillPresent(in: targets)
        return AgentStorageCleanupResult(
            targets: targets,
            measuredReleasedBytes: before >= after ? before - after : 0
        )
    }

    private func adapter(for family: AgentStorageThreadFamily) -> any AgentStorageCleanupCapabilityProviding {
        switch family.provider {
        case .codex: codex
        case .claude: claude
        case .openCode: openCode
        case .pi, .gemini, .antigravity: transcript
        case .ollama, .lmStudio, .huggingFace: ReadOnlyChatAdapter()
        }
    }

    private func capabilityKey(for family: AgentStorageThreadFamily) -> String {
        "\(family.provider.rawValue)|\(family.sourceKind?.rawValue ?? "unknown")|\(family.sourcePath ?? "")"
    }

    private func allocatedBytesStillPresent(in targets: [AgentStorageCleanupTarget]) -> UInt64 {
        targets.filter { !$0.family.provider.usesTranscriptTrash }.flatMap(\.immediateArtifacts).reduce(0) { total, artifact in
            guard AgentStorageCleanupValidator.isStillEligible(artifact) else { return total }
            return total.addingClamped(artifact.allocatedBytes)
        }
    }

    private func skipReason(_ availability: AgentStorageCleanupAvailability) -> String {
        switch availability {
        case .preview: "只读验收"
        case .checking: "能力检查尚未完成"
        case .ready: ""
        case .active: "聊天仍在活动"
        case .changed: "文件身份已变化"
        case .unsupported(let reason): reason
        }
    }
}

private struct AgentStorageCleanupIdentity: Hashable {
    let device: UInt64
    let inode: UInt64

    init(_ artifact: AgentStorageCleanupArtifact) {
        device = artifact.device
        inode = artifact.inode
    }
}

private extension UInt64 {
    func addingClamped(_ other: UInt64) -> UInt64 {
        let result = addingReportingOverflow(other)
        return result.overflow ? .max : result.partialValue
    }
}

@MainActor
final class AgentStorageCleanupSession: ObservableObject, Identifiable {
    enum Phase: Equatable { case checking, ready, deleting, finished }

    let id = UUID()
    let review: AgentStorageCleanupReview
    @Published var phase: Phase = .checking
    @Published var targets: [AgentStorageCleanupTarget] = []
    @Published var result: AgentStorageCleanupResult?
    private let coordinator: AgentStorageCleanupCoordinator
    private var cancellationRequested = false
    private var submission: Task<AgentStorageCleanupResult, Never>?

    init(
        review: AgentStorageCleanupReview,
        coordinator: AgentStorageCleanupCoordinator = AgentStorageCleanupCoordinator()
    ) {
        self.review = review
        self.coordinator = coordinator
        targets = review.families.map { family in
            AgentStorageCleanupTarget(
                family: family,
                immediateArtifacts: [],
                availability: .checking,
                outcome: nil
            )
        }
    }

    var movesToTrash: Bool { review.families.first?.provider.usesTranscriptTrash == true }
    var readyCount: Int { targets.count(where: { $0.availability == .ready }) }
    var checkedCount: Int { targets.count(where: { $0.availability != .checking }) }
    var immediateBytes: UInt64 {
        targets.filter { $0.availability == .ready }.reduce(0) {
            $0.addingClamped($1.immediateBytes)
        }
    }
    var logicalBytes: UInt64 {
        targets.filter { $0.availability == .ready }.reduce(0) {
            $0.addingClamped($1.logicalBytes)
        }
    }
    var retainedBytes: UInt64 {
        review.totalBytes >= immediateBytes ? review.totalBytes - immediateBytes : 0
    }

    func prepare() async {
        guard phase == .checking else { return }
        let prepared = await coordinator.prepare(
            review,
            didUpdate: { [weak self] updated in
                await MainActor.run { self?.targets = updated }
            }
        )
        guard !Task.isCancelled else { return }
        targets = prepared
        phase = .ready
    }

    func redetect() async {
        guard phase != .deleting else { return }
        phase = .checking
        result = nil
        cancellationRequested = false
        targets = review.families.map { family in
            AgentStorageCleanupTarget(
                family: family,
                immediateArtifacts: [],
                availability: .checking,
                outcome: nil
            )
        }
        await coordinator.resetDetection()
        guard !Task.isCancelled else { return }
        await prepare()
    }

    func execute() async {
        guard !StorageReadScope.isReadOnly, phase == .ready, readyCount > 0 else { return }
        cancellationRequested = false
        phase = .deleting
        let task = Task { [coordinator, targets] in
            await coordinator.execute(
                targets,
                shouldCancel: { [weak self] in await MainActor.run { self?.cancellationRequested ?? true } },
                didUpdate: { [weak self] updated in await MainActor.run { self?.targets = updated } }
            )
        }
        submission = task
        result = await task.value
        submission = nil
        if let result { targets = result.targets }
        phase = .finished
    }

    func cancelRemaining() {
        cancellationRequested = true
        // The other adapters can only cancel between irreversible submissions.
        if review.families.first?.provider == .ollama { submission?.cancel() }
    }

    var canRedetectCodexRuntime: Bool {
        targets.contains { target in
            guard target.family.provider == .codex else { return false }
            if case .unsupported = target.availability { return true }
            if case .failed = target.outcome { return true }
            return false
        }
    }
}

struct AgentStorageCleanupReviewView: View {
    @AppStorage(AgentStoragePreferences.mockTitlesKey) private var usesMockTitles = false
    @AppStorage(AgentStoragePreferences.hidePrivateDetailsKey) private var privacy = false
    @ObservedObject var session: AgentStorageCleanupSession
    let close: () -> Void
    let didFinish: (AgentStorageCleanupResult) -> Void
    let hasRemainingItems: Bool
    @State private var didReportResult = false

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    metrics
                    safetyNote
                    groupedTargets
                }
                .padding(24)
            }
            actions
        }
        .frame(minWidth: 660, idealWidth: 720, minHeight: session.targets.count == 1 ? 480 : 560,
               idealHeight: session.targets.count == 1 ? 506 : 640)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: session.id) { await session.prepare() }
        .onChange(of: session.phase) { _, phase in
            if phase == .checking { didReportResult = false }
            guard phase == .finished,
                  !didReportResult,
                  let result = session.result else { return }
            didReportResult = true
            didFinish(result)
        }
        .accessibilityIdentifier("agent-storage-cleanup-review")
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: session.phase == .finished ? "checkmark.shield.fill" : "trash.slash")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(session.phase == .finished ? Color.green : Color.red)
                .frame(width: 42, height: 42)
                .background((session.phase == .finished ? Color.green : Color.red).opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(session.phase == .finished ? L10n.text("清理结果") : L10n.text(session.movesToTrash ? "移到废纸篓" : "复核永久删除"))
                    .font(.title3.weight(.semibold))
                Text(headerSubtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if session.phase != .deleting {
                Button(action: dismissReview) { Image(systemName: "xmark") }
                    .buttonStyle(AppIconButtonStyle(size: 30, isFramed: false))
                    .help(L10n.text("关闭"))
            }
        }
        .padding(.horizontal, 24)
        .frame(height: 76)
        .background(.bar)
    }

    private var headerSubtitle: String {
        if StorageReadScope.isReadOnly {
            if session.phase == .checking {
                return L10n.text("核验中") + " · " + L10n.format("进度 %d / %d", session.checkedCount, session.targets.count)
            }
            return L10n.format("已选 %d 项", session.review.families.count) + " · " + L10n.text("仅核对本地记录，未检查活动状态和删除能力。")
        }
        return switch session.phase {
        case .checking:
            "\(L10n.text("正在核对对话和活动状态")) · \(session.checkedCount)/\(session.targets.count)"
        case .ready: L10n.format("已核对，可处理 %d 个对话", session.readyCount)
        case .deleting: L10n.text("正在串行提交；可取消尚未开始的聊天")
        case .finished: L10n.format("成功 %d · 跳过 %d · 失败 %d", session.result?.succeededCount ?? 0, session.result?.skippedCount ?? 0, session.result?.failedCount ?? 0)
        }
    }

    private var metrics: some View {
        HStack(spacing: 0) {
            metric(session.movesToTrash ? "移到废纸篓" : "预计立即释放", metricValue(session.immediateBytes),
                   session.movesToTrash ? "trash" : "internaldrive")
            Divider().frame(height: 48)
            if session.movesToTrash {
                metric("预计立即释放", 0, "internaldrive")
            } else {
                metric("逻辑清理", metricValue(session.logicalBytes), "cylinder.split.1x2")
            }
            Divider().frame(height: 48)
            metric("占用", session.review.totalBytes, "doc.on.doc")
        }
        .padding(.vertical, 14)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.62), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.6)) }
    }

    private func metricValue(_ bytes: UInt64) -> UInt64? {
        session.phase == .checking || StorageReadScope.isReadOnly ? nil : bytes
    }

    private func metric(_ title: String, _ bytes: UInt64?, _ symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(L10n.text(title), systemImage: symbol).font(.caption).foregroundStyle(.secondary)
            Text(bytes.map(AgentStorageSizeFormatter.string) ?? "—")
                .font(.system(size: 21, weight: .semibold)).monospacedDigit()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var safetyTitle: String {
        if session.movesToTrash { return L10n.text("移到废纸篓") }
        return L10n.text(session.review.families.first?.provider == .ollama ? "永久删除本地会话" : "由官方接口永久删除")
    }

    private var safetyDetail: String {
        switch session.review.families.first?.provider {
        case .antigravity:
            L10n.text("只移动所选会话文件。关联产物、共享索引和云端记录保留。清空废纸篓后才会释放空间。")
        case .ollama:
            L10n.text("永久删除所选会话、消息和库内附件。外部图片和模型保留。请先退出 Ollama。此操作不可撤销。")
        default:
            L10n.text(session.movesToTrash
                ? "仅移动所选对话及其子对话的记录。共享数据保留，清空废纸篓后才会释放空间。"
                : "将同时永久删除所选对话的子对话。活动中或已变更的对话会跳过，此操作不可撤销。")
        }
    }

    private var safetyNote: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.shield.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(safetyTitle).font(.callout.weight(.semibold))
                Text(safetyDetail)
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(Color.orange.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    private var groupedTargets: some View {
        let groups = Dictionary(grouping: session.targets, by: { $0.family.provider })
        return LazyVStack(alignment: .leading, spacing: 16) {
            ForEach(AgentStorageProvider.conversationProviders) { provider in
                if let providerTargets = groups[provider] {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        AgentStorageProviderLabel(provider: provider, size: 22)
                            .font(.headline)
                        ForEach(providerTargets) { target in targetRow(target) }
                    }
                }
            }
            if session.phase == .checking {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(L10n.text("正在逐项核验…")).foregroundStyle(.secondary)
                    Text("\(session.checkedCount)/\(session.targets.count)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                    .frame(maxWidth: .infinity, minHeight: 80)
            }
        }
    }

    private func targetRow(_ target: AgentStorageCleanupTarget) -> some View {
        HStack(spacing: 12) {
            Image(systemName: statusSymbol(target)).foregroundStyle(statusColor(target)).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(AgentStorageProjectionEngine.visibleFamilyTitle(target.family, hidesPrivateDetails: privacy,
                                                                     usesMockTitles: usesMockTitles)).lineLimit(1)
                Text(privacy ? target.family.provider.displayName : target.family.conversationSubtitle)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 12)
            if target.family.sourceKind == .claudeDesktop
                || target.family.sourceKind == .claudeDesktopAgent {
                Button {
                    if let url = NSWorkspace.shared.urlForApplication(
                        withBundleIdentifier: "com.anthropic.claudefordesktop"
                    ) { NSWorkspace.shared.open(url) }
                } label: {
                    Label(L10n.text("打开 Claude"), systemImage: "arrow.up.forward.app")
                }
                .buttonStyle(.borderless)
            }
            VStack(alignment: .trailing, spacing: 2) {
                Text(statusText(target)).font(.caption.weight(.medium)).foregroundStyle(statusColor(target))
                if !target.family.subagents.isEmpty {
                    Text(L10n.text("子代理") + " · " + String(target.family.subagents.count)).font(.caption)
                }
                if target.immediateBytes > 0 {
                    Text(AgentStorageSizeFormatter.string(target.immediateBytes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12).frame(height: 52)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.42), in: RoundedRectangle(cornerRadius: 7))
    }

    private func statusText(_ target: AgentStorageCleanupTarget) -> String {
        if let outcome = target.outcome {
            switch outcome {
            case .succeeded: return L10n.text(session.movesToTrash ? "已移到废纸篓" : "已删除")
            case .cancelled: return L10n.text("已取消")
            case .skipped(let reason): return L10n.text(reason)
            case .failed(let reason): return L10n.text(reason)
            }
        }
        switch target.availability {
        case .checking: return L10n.text("核验中")
        case .preview: return L10n.text("只读验收")
        case .ready: return L10n.text("可安全删除")
        case .active: return L10n.text("活动中，跳过")
        case .changed: return L10n.text("数据已变化，跳过")
        case .unsupported(let reason): return L10n.text(reason)
        }
    }

    private func statusSymbol(_ target: AgentStorageCleanupTarget) -> String {
        if let outcome = target.outcome {
            switch outcome {
            case .succeeded: return "checkmark.circle.fill"
            case .failed: return "xmark.octagon.fill"
            case .skipped, .cancelled: return "minus.circle.fill"
            }
        }
        switch target.availability {
        case .preview: return "lock.circle"
        case .checking: return "clock"
        case .ready: return "checkmark.circle.fill"
        case .active: return "waveform.circle.fill"
        case .changed, .unsupported: return "minus.circle.fill"
        }
    }

    private func statusColor(_ target: AgentStorageCleanupTarget) -> Color {
        if let outcome = target.outcome {
            switch outcome {
            case .succeeded: return .green
            case .failed: return .red
            case .skipped, .cancelled: return .secondary
            }
        }
        switch target.availability {
        case .ready: return .green
        case .active: return .orange
        case .checking, .preview, .changed, .unsupported: return .secondary
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if StorageReadScope.isReadOnly {
                Text(L10n.text("可检查所选对话，验收模式不会删除任何数据。")).font(.caption).foregroundStyle(.secondary)
            } else if session.movesToTrash {
                Text(L10n.text("最近 5 分钟更新或仍在使用的对话将跳过。")).font(.caption).foregroundStyle(.secondary)
            } else if session.phase == .finished, let result = session.result {
                Text(L10n.format("实际复核释放 %@", AgentStorageSizeFormatter.string(result.measuredReleasedBytes)))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(L10n.text("数据库逻辑删除不会计入立即释放；不会执行 VACUUM 或 checkpoint。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if StorageReadScope.isReadOnly {
                Button(L10n.text("关闭"), action: close)
                    .buttonStyle(AppActionButtonStyle(kind: .primary, size: .large))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("agent-close-cleanup-preview")
            } else if session.phase == .deleting {
                Button(L10n.text("取消剩余任务")) { session.cancelRemaining() }
                    .buttonStyle(AppActionButtonStyle(kind: .secondary, size: .large))
            } else if session.phase == .finished {
                if session.canRedetectCodexRuntime {
                    Button {
                        Task { await session.redetect() }
                    } label: {
                        Label(L10n.text("重新检测"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(AppActionButtonStyle(kind: .secondary, size: .large))
                }
                Button(
                    L10n.text(shouldContinueCleaning ? "继续清理" : "完成"),
                    action: dismissReview
                )
                    .buttonStyle(AppActionButtonStyle(kind: .primary, size: .large))
                    .keyboardShortcut(.defaultAction)
            } else {
                Button(L10n.text("取消"), action: close)
                    .buttonStyle(AppActionButtonStyle(kind: .secondary, size: .large))
                    .keyboardShortcut(.cancelAction)
                if session.phase == .ready, session.canRedetectCodexRuntime {
                    Button {
                        Task { await session.redetect() }
                    } label: {
                        Label(L10n.text("重新检测"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(AppActionButtonStyle(kind: .secondary, size: .large))
                }
                Button {
                    Task { await session.execute() }
                } label: {
                    Label(L10n.text(session.movesToTrash ? "移到废纸篓" : "永久删除"), systemImage: "trash")
                }
                .buttonStyle(AppActionButtonStyle(kind: .destructive, size: .large))
                .disabled(StorageReadScope.isReadOnly || session.phase != .ready || session.readyCount == 0)
                .accessibilityIdentifier("agent-confirm-thread-deletion")
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 74)
        .background(.bar)
    }

    private func dismissReview() {
        close()
    }

    private var shouldContinueCleaning: Bool {
        hasRemainingItems
            || (session.result?.failedCount ?? 0) > 0
            || (session.result?.skippedCount ?? 0) > 0
    }
}
