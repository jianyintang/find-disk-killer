import SQLite3
import Darwin
import Foundation
import Testing
@testable import FindDiskKillerApp
@testable import FindDiskKillerCore

private actor FakeCleanupAdapter: AgentStorageCleanupCapabilityProviding {
    let availabilityValue: AgentStorageCleanupAvailability
    let outcomes: [AgentStorageCleanupOutcome]
    private(set) var deletedIDs: [String] = []
    private(set) var availabilityCallCount = 0

    init(
        availability: AgentStorageCleanupAvailability = .ready,
        outcomes: [AgentStorageCleanupOutcome] = [.succeeded]
    ) {
        availabilityValue = availability
        self.outcomes = outcomes
    }

    func availability(for family: AgentStorageThreadFamily) -> AgentStorageCleanupAvailability {
        availabilityCallCount += 1
        return availabilityValue
    }

    func delete(_ family: AgentStorageThreadFamily) -> AgentStorageCleanupOutcome {
        deletedIDs.append(family.nativeThreadID)
        return outcomes[min(deletedIDs.count - 1, outcomes.count - 1)]
    }
}

private actor TrackingActivityInspector: AgentStorageCleanupActivityInspecting {
    private(set) var callCount = 0
    private(set) var maximumConcurrentCallCount = 0
    private var activeCallCount = 0

    func isActive(
        family: AgentStorageThreadFamily,
        artifacts: [AgentStorageCleanupArtifact]
    ) async throws -> Bool {
        callCount += 1
        activeCallCount += 1
        maximumConcurrentCallCount = max(maximumConcurrentCallCount, activeCallCount)
        try await Task.sleep(for: .milliseconds(30))
        activeCallCount -= 1
        return false
    }
}

private actor PreparationUpdateRecorder {
    private(set) var updates: [[AgentStorageCleanupTarget]] = []

    func record(_ targets: [AgentStorageCleanupTarget]) {
        updates.append(targets)
    }
}

private struct FakeActivityInspector: AgentStorageCleanupActivityInspecting {
    let hasWriter: Bool
    func isActive(
        family: AgentStorageThreadFamily,
        artifacts: [AgentStorageCleanupArtifact]
    ) async throws -> Bool {
        hasWriter
    }
}

private actor CancellationGate {
    private var checks = 0
    func shouldCancelAfterFirstSubmission() -> Bool {
        defer { checks += 1 }
        return checks > 0
    }
}

@MainActor @Test func cancelledChatReviewNeverPublishesReadyOrStartsChecks() async throws {
    let fixture = try CleanupFixture(provider: .codex, count: 2)
    defer { fixture.destroy() }
    let inspector = TrackingActivityInspector()
    let adapter = FakeCleanupAdapter()
    let coordinator = AgentStorageCleanupCoordinator(codex: adapter, activityInspector: inspector)
    let session = AgentStorageCleanupSession(review: AgentStorageCleanupReview(families: fixture.families), coordinator: coordinator)
    let task = Task { @MainActor in await session.prepare() }
    task.cancel()
    await task.value
    #expect(session.phase != .ready)
    #expect(await inspector.callCount == 0)
    #expect(await adapter.availabilityCallCount == 0)
}

@MainActor @Test func cancellationAtCapabilityResponseDoesNotDispatchActivityChecks() async throws {
    actor CancellingAdapter: AgentStorageCleanupCapabilityProviding {
        private(set) var checked = false
        func availability(for family: AgentStorageThreadFamily) async -> AgentStorageCleanupAvailability {
            checked = true
            withUnsafeCurrentTask { $0?.cancel() }
            return .ready
        }
        func delete(_ family: AgentStorageThreadFamily) async -> AgentStorageCleanupOutcome { .cancelled }
    }
    let fixture = try CleanupFixture(provider: .codex, count: 2)
    defer { fixture.destroy() }
    let inspector = TrackingActivityInspector()
    let adapter = CancellingAdapter()
    let coordinator = AgentStorageCleanupCoordinator(codex: adapter, activityInspector: inspector)
    let session = AgentStorageCleanupSession(review: AgentStorageCleanupReview(families: fixture.families), coordinator: coordinator)
    await Task { @MainActor in await session.prepare() }.value
    #expect(await adapter.checked)
    #expect(session.phase != .ready)
    #expect(await inspector.callCount == 0)
}

@Test func readOnlyBatchReviewSkipsActivityAndRuntimeEvenWhenSubmissionIsRequested() async throws {
    let fixture = try CleanupFixture(provider: .codex, count: 2)
    defer { fixture.destroy() }
    let adapter = FakeCleanupAdapter()
    let inspector = TrackingActivityInspector()
    let coordinator = AgentStorageCleanupCoordinator(codex: adapter, claude: adapter, openCode: adapter,
                                                       activityInspector: inspector, previewOnly: true)
    let prepared = await coordinator.prepare(AgentStorageCleanupReview(families: fixture.families))
    #expect(prepared.count == 2)
    #expect(prepared.allSatisfy { $0.availability == .preview })
    let result = await coordinator.execute(prepared, shouldCancel: { false }, didUpdate: { _ in })
    #expect(!result.changedStorage && result.skippedCount == 2)
    #expect(await adapter.availabilityCallCount == 0)
    #expect(await adapter.deletedIDs.isEmpty)
    #expect(await inspector.callCount == 0)
    for file in fixture.artifactURLs { #expect(try Data(contentsOf: file) == fixture.contents) }
}

@Test func cleanupOfficialFailureNeverFallsBackToFileDeletion() async throws {
    let fixture = try CleanupFixture(provider: .codex, count: 1)
    defer { fixture.destroy() }
    let adapter = FakeCleanupAdapter(outcomes: [.failed("official failure")])
    let coordinator = AgentStorageCleanupCoordinator(
        codex: adapter,
        claude: adapter,
        activityInspector: FakeActivityInspector(hasWriter: false)
    )
    let prepared = await coordinator.prepare(AgentStorageCleanupReview(families: fixture.families))
    let result = await coordinator.execute(prepared, shouldCancel: { false }, didUpdate: { _ in })

    #expect(result.failedCount == 1)
    #expect(!result.changedStorage)
    #expect(FileManager.default.fileExists(atPath: fixture.artifactURLs[0].path))
    #expect(try Data(contentsOf: fixture.artifactURLs[0]) == fixture.contents)
}

@Test func cleanupResultInvalidatesTheSnapshotOnlyAfterOfficialSuccess() async throws {
    let fixture = try CleanupFixture(provider: .codex, count: 1)
    defer { fixture.destroy() }
    let adapter = FakeCleanupAdapter(outcomes: [.succeeded])
    let coordinator = AgentStorageCleanupCoordinator(
        codex: adapter,
        claude: adapter,
        activityInspector: FakeActivityInspector(hasWriter: false)
    )
    let prepared = await coordinator.prepare(AgentStorageCleanupReview(families: fixture.families))
    let result = await coordinator.execute(prepared, shouldCancel: { false }, didUpdate: { _ in })

    #expect(result.succeededCount == 1)
    #expect(result.changedStorage)
}

@Test func cleanupActivityAndIdentityGatesSkipWithoutProviderCall() async throws {
    let activeFixture = try CleanupFixture(provider: .codex, count: 1)
    defer { activeFixture.destroy() }
    let adapter = FakeCleanupAdapter()
    let activeCoordinator = AgentStorageCleanupCoordinator(
        codex: adapter,
        claude: adapter,
        activityInspector: FakeActivityInspector(hasWriter: true)
    )
    let active = await activeCoordinator.prepare(
        AgentStorageCleanupReview(families: activeFixture.families)
    )
    #expect(active.first?.availability == .active)

    let changedFixture = try CleanupFixture(provider: .codex, count: 1)
    defer { changedFixture.destroy() }
    try Data(repeating: 0x42, count: 8_192).write(to: changedFixture.artifactURLs[0])
    let changedCoordinator = AgentStorageCleanupCoordinator(
        codex: adapter,
        claude: adapter,
        activityInspector: FakeActivityInspector(hasWriter: false)
    )
    let changed = await changedCoordinator.prepare(
        AgentStorageCleanupReview(families: changedFixture.families)
    )
    #expect(changed.first?.availability == .changed)
    #expect(await adapter.deletedIDs.isEmpty)
}

@Test func cleanupPreflightsOnceAndShortCircuitsActivityForUnsupportedSources() async throws {
    let fixture = try CleanupFixture(provider: .codex, count: 4)
    defer { fixture.destroy() }
    let adapter = FakeCleanupAdapter(availability: .unsupported("unsupported"))
    let inspector = TrackingActivityInspector()
    let coordinator = AgentStorageCleanupCoordinator(
        codex: adapter,
        activityInspector: inspector
    )

    let prepared = await coordinator.prepare(AgentStorageCleanupReview(families: fixture.families))

    #expect(prepared.allSatisfy { $0.availability == .unsupported("unsupported") })
    #expect(await adapter.availabilityCallCount == 1)
    #expect(await inspector.callCount == 0)
}

@Test func cleanupPreparesActivityChecksConcurrentlyAndReportsIncrementalProgress() async throws {
    let fixture = try CleanupFixture(provider: .codex, count: 8)
    defer { fixture.destroy() }
    let adapter = FakeCleanupAdapter()
    let inspector = TrackingActivityInspector()
    let recorder = PreparationUpdateRecorder()
    let coordinator = AgentStorageCleanupCoordinator(
        codex: adapter,
        activityInspector: inspector
    )

    let prepared = await coordinator.prepare(
        AgentStorageCleanupReview(families: fixture.families),
        didUpdate: { targets in await recorder.record(targets) }
    )
    let updates = await recorder.updates

    #expect(prepared.allSatisfy { $0.availability == .ready })
    #expect(await adapter.availabilityCallCount == 1)
    #expect(await inspector.callCount == fixture.families.count)
    #expect(await inspector.maximumConcurrentCallCount > 1)
    #expect(updates.first?.count == fixture.families.count)
    #expect(updates.first?.allSatisfy { $0.availability == .checking } == true)
    #expect(updates.contains { targets in
        let checkedCount = targets.count { $0.availability != .checking }
        return checkedCount > 0 && checkedCount < targets.count
    })
}

@Test func cleanupDetectsARealOpenWriterWithoutWaitingOrTakingALock() async throws {
    let fixture = try CleanupFixture(provider: .claude, count: 1)
    defer { fixture.destroy() }
    let descriptor = Darwin.open(fixture.artifactURLs[0].path, O_WRONLY | O_APPEND)
    #expect(descriptor >= 0)
    defer { if descriptor >= 0 { Darwin.close(descriptor) } }

    let hasWriter = try await AgentStorageLsofActivityInspector().isActive(
        family: fixture.families[0],
        artifacts: fixture.families[0].cleanupArtifacts
    )
    #expect(hasWriter)
}

@Test func cleanupTreatsAClaudeCodeProcessInTheSameProjectAsActive() async throws {
    let fixture = try CleanupFixture(provider: .claude, count: 1)
    defer { fixture.destroy() }
    let project = try #require(fixture.families[0].projectPath)
    try FileManager.default.createDirectory(
        at: URL(fileURLWithPath: project),
        withIntermediateDirectories: true
    )
    let executable = fixture.root.appending(path: "claude")
    try FileManager.default.createSymbolicLink(at: executable, withDestinationURL: URL(fileURLWithPath: "/bin/sleep"))
    let process = Process()
    process.executableURL = executable
    process.arguments = ["10"]
    process.currentDirectoryURL = URL(fileURLWithPath: project)
    try process.run()
    defer { if process.isRunning { process.terminate() } }

    let isActive = try await AgentStorageLsofActivityInspector().isActive(
        family: fixture.families[0],
        artifacts: fixture.families[0].cleanupArtifacts
    )
    #expect(isActive)
}

@Test func cleanupRejectsAChangedMainSubagentRelationship() async throws {
    let fixture = try CleanupFixture(provider: .codex, count: 1)
    defer { fixture.destroy() }
    let original = fixture.families[0]
    let invalidSubagent = AgentStorageThreadNode(
        id: "subagent",
        nativeID: "00000000-0000-0000-0000-000000000099",
        parentID: "00000000-0000-0000-0000-000000000098",
        depth: 1,
        title: "Subagent",
        updatedAt: original.updatedAt,
        allocatedBytes: 0,
        artifactCount: 0,
        path: nil
    )
    let changed = AgentStorageThreadFamily(
        id: original.id,
        provider: original.provider,
        sourceID: original.sourceID,
        nativeThreadID: original.nativeThreadID,
        title: original.title,
        project: original.project,
        updatedAt: original.updatedAt,
        isArchived: original.isArchived,
        mainAllocatedBytes: original.mainAllocatedBytes,
        subagentAllocatedBytes: original.subagentAllocatedBytes,
        familyOtherAllocatedBytes: original.familyOtherAllocatedBytes,
        artifactCount: original.artifactCount,
        path: original.path,
        subagents: [invalidSubagent],
        composition: original.composition,
        cleanupArtifacts: original.cleanupArtifacts,
        sourceKind: original.sourceKind,
        sourcePath: original.sourcePath,
        projectPath: original.projectPath
    )
    let adapter = FakeCleanupAdapter()
    let coordinator = AgentStorageCleanupCoordinator(
        codex: adapter,
        claude: adapter,
        activityInspector: FakeActivityInspector(hasWriter: false)
    )
    let prepared = await coordinator.prepare(AgentStorageCleanupReview(families: [changed]))
    #expect(prepared.first?.availability == .changed)
    #expect(await adapter.deletedIDs.isEmpty)
}

@Test func cleanupSerialQueueReportsPartialFailureAndCancelsUnsubmittedTargets() async throws {
    let fixture = try CleanupFixture(provider: .codex, count: 3)
    defer { fixture.destroy() }
    let adapter = FakeCleanupAdapter(outcomes: [.failed("first failed"), .succeeded])
    let coordinator = AgentStorageCleanupCoordinator(
        codex: adapter,
        claude: adapter,
        activityInspector: FakeActivityInspector(hasWriter: false)
    )
    let prepared = await coordinator.prepare(AgentStorageCleanupReview(families: fixture.families))
    let gate = CancellationGate()
    let result = await coordinator.execute(
        prepared,
        shouldCancel: { await gate.shouldCancelAfterFirstSubmission() },
        didUpdate: { _ in }
    )

    #expect(result.failedCount == 1)
    #expect(result.skippedCount == 2)
    #expect(result.providersRequiringRefresh == [.codex])
    #expect(await adapter.deletedIDs == [fixture.families[0].nativeThreadID])
}

@Test func claudeDesktopAndCoworkAreNeverEnabledForInAppDeletion() async throws {
    let fixture = try CleanupFixture(
        provider: .claude,
        count: 1,
        sourceKind: .claudeDesktopAgent
    )
    defer { fixture.destroy() }
    let availability = await ClaudeSDKCleanupAdapter(helperOverride: "/bin/false")
        .availability(for: fixture.families[0])
    #expect(availability == .unsupported("请在 Claude Desktop 中删除"))
}

@Test func claudeImmediateReleaseExcludesRetainedProjectData() throws {
    let fixture = try CleanupFixture(provider: .claude, count: 1)
    defer { fixture.destroy() }
    let conversation = fixture.families[0].cleanupArtifacts[0]
    let retainedURL = fixture.root.appending(path: "tasks/task.json")
    try FileManager.default.createDirectory(
        at: retainedURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try fixture.contents.write(to: retainedURL)
    let retained = try cleanupArtifactForOfficialTest(at: retainedURL, category: .task)
    let original = fixture.families[0]
    let family = AgentStorageThreadFamily(
        id: original.id,
        provider: original.provider,
        sourceID: original.sourceID,
        nativeThreadID: original.nativeThreadID,
        title: original.title,
        project: original.project,
        updatedAt: original.updatedAt,
        isArchived: false,
        mainAllocatedBytes: conversation.allocatedBytes.addingClamped(retained.allocatedBytes),
        subagentAllocatedBytes: 0,
        familyOtherAllocatedBytes: 0,
        artifactCount: 2,
        path: original.path,
        subagents: [],
        composition: [.conversation: conversation.allocatedBytes, .task: retained.allocatedBytes],
        cleanupArtifacts: [conversation, retained],
        sourceKind: .claudeCode,
        sourcePath: original.sourcePath,
        projectPath: original.projectPath
    )
    let review = AgentStorageCleanupReview(families: [family])
    #expect(review.artifacts == [conversation])
    #expect(review.reclaimableBytes == conversation.allocatedBytes)
    #expect(review.retainedBytes == retained.allocatedBytes)
}

@Test func codexImmediateReleaseIncludesOnlyRolloutFiles() throws {
    let fixture = try CleanupFixture(provider: .codex, count: 1)
    defer { fixture.destroy() }
    let conversation = fixture.families[0].cleanupArtifacts[0]
    let snapshotURL = fixture.root.appending(
        path: "shell_snapshots/\(fixture.families[0].nativeThreadID).sh"
    )
    let visualizationURL = fixture.root.appending(
        path: "visualizations/\(fixture.families[0].nativeThreadID)/preview.png"
    )
    try FileManager.default.createDirectory(
        at: snapshotURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try FileManager.default.createDirectory(
        at: visualizationURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try fixture.contents.write(to: snapshotURL)
    try fixture.contents.write(to: visualizationURL)
    let snapshot = try cleanupArtifactForOfficialTest(at: snapshotURL, category: .snapshot)
    let visualization = try cleanupArtifactForOfficialTest(at: visualizationURL, category: .snapshot)
    let original = fixture.families[0]
    let family = AgentStorageThreadFamily(
        id: original.id,
        provider: original.provider,
        sourceID: original.sourceID,
        nativeThreadID: original.nativeThreadID,
        title: original.title,
        project: original.project,
        updatedAt: original.updatedAt,
        isArchived: original.isArchived,
        mainAllocatedBytes: conversation.allocatedBytes
            .addingClamped(snapshot.allocatedBytes)
            .addingClamped(visualization.allocatedBytes),
        subagentAllocatedBytes: 0,
        familyOtherAllocatedBytes: 0,
        artifactCount: 3,
        path: original.path,
        subagents: [],
        composition: [
            .conversation: conversation.allocatedBytes,
            .snapshot: snapshot.allocatedBytes.addingClamped(visualization.allocatedBytes)
        ],
        cleanupArtifacts: [conversation, snapshot, visualization],
        sourceKind: .codexHome,
        sourcePath: original.sourcePath,
        projectPath: original.projectPath
    )

    let review = AgentStorageCleanupReview(families: [family])

    #expect(review.artifacts == [conversation])
    #expect(review.reclaimableBytes == conversation.allocatedBytes)
    #expect(review.retainedBytes == snapshot.allocatedBytes.addingClamped(visualization.allocatedBytes))
}

@Test func codexLocatorFindsCommonInstallationsAndDeduplicatesAliases() throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "fdk-codex-locator-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appending(path: "home", directoryHint: .isDirectory)
    let appRoot = root.appending(path: "Applications", directoryHint: .isDirectory)
    let paths: [(String, CodexRuntimeCandidate.Origin)] = [
        ("path-bin/codex", .path),
        ("home/.npm-global/bin/codex", .npm),
        ("home/.nvm/versions/node/v24/bin/codex", .nvm),
        ("home/.local/share/fnm/node-versions/v22/installation/bin/codex", .fnm),
        ("home/.volta/bin/codex", .volta),
        ("home/.bun/bin/codex", .bun),
        ("Applications/ChatGPT.app/Contents/Resources/codex", .application),
        ("Applications/Codex.app/Contents/Resources/codex", .application)
    ]
    for (relativePath, _) in paths {
        try makeExecutable(at: root.appending(path: relativePath), script: "#!/bin/sh\nexit 0\n")
    }
    let override = root.appending(path: "override-codex")
    try makeExecutable(at: override, script: "#!/bin/sh\nexit 0\n")
    let pathAliasDirectory = root.appending(path: "path-alias", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: pathAliasDirectory, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        at: pathAliasDirectory.appending(path: "codex"),
        withDestinationURL: root.appending(path: "path-bin/codex")
    )

    let candidates = CodexExecutableLocator.locate(
        environment: [
            "PATH": [root.appending(path: "path-bin").path, pathAliasDirectory.path]
                .joined(separator: ":"),
            "FDK_CODEX_APP_SERVER": override.path
        ],
        homeDirectory: home,
        applicationDirectories: [appRoot],
        includeSystemLocations: false
    )

    #expect(candidates.count == paths.count + 1)
    #expect(candidates.first?.origin == .override)
    #expect(Set(candidates.map(\.origin)) == Set(paths.map(\.1)).union([.override]))
    #expect(Set(candidates.map { "\($0.device):\($0.inode)" }).count == candidates.count)
    let pathCanonical = root.appending(path: "path-bin/codex").resolvingSymlinksInPath().path
    #expect(candidates.count(where: { $0.canonicalPath == pathCanonical }) == 1)
}

@Test func codexAvailabilityDoesNotLaunchVersionOrCapabilityProbes() async throws {
    let fixture = try CleanupFixture(
        provider: .codex,
        count: 1,
        usesSymlinkedCodexSource: true
    )
    defer { fixture.destroy() }
    let script = fixture.root.appending(path: "fake-codex")
    let log = fixture.root.appending(path: "requests.log")
    let scriptText = """
    #!/usr/bin/ruby
    require 'json'
    File.open('\(log.path)', 'a') { |file| file.puts(ARGV.join(' ')) }
    reads = 0
    STDIN.each_line do |line|
      request = JSON.parse(line)
      next unless request['id']
      File.open('\(log.path)', 'a') { |file| file.puts(request['method'].to_s + ':' + request.dig('params', 'threadId').to_s) }
      case request['method']
      when 'initialize'
        puts({id: request['id'], result: {userAgent: 'Codex fixture', codexHome: File.realpath(ENV.fetch('CODEX_HOME')), platformFamily: 'unix', platformOs: 'macos'}}.to_json)
      when 'thread/read'
        reads += 1
        if reads == 1
          puts({id: request['id'], result: {thread: {id: request['params']['threadId']}}}.to_json)
        else
          puts({id: request['id'], error: {code: -32600, message: 'thread not loaded: ' + request['params']['threadId']}}.to_json)
        end
      when 'thread/delete'
        puts({id: request['id'], result: {}}.to_json)
      end
      STDOUT.flush
    end
    """
    try makeExecutable(at: script, script: scriptText)

    let adapter = CodexAppServerCleanupAdapter(executableOverride: script.path)
    let availability = await adapter.availability(for: fixture.families[0])
    #expect(availability == .ready)
    #expect(!FileManager.default.fileExists(atPath: log.path))
    let outcome = await adapter.delete(fixture.families[0])
    #expect(outcome == .succeeded)
    let requests = try String(contentsOf: log, encoding: .utf8)
    #expect(!requests.contains("--version"))
    #expect(!requests.contains("find-disk-killer-capability-probe"))
    #expect(requests.contains("thread/read:\(fixture.families[0].nativeThreadID)"))
    #expect(requests.contains("thread/delete:\(fixture.families[0].nativeThreadID)"))
}

@Test func codexCleanupFailsOverAfterTheFirstRuntimeCannotStart() async throws {
    let fixture = try CleanupFixture(provider: .codex, count: 1)
    defer { fixture.destroy() }
    let first = fixture.root.appending(path: "01-codex")
    let second = fixture.root.appending(path: "02-codex")
    try makeExecutable(at: first, script: "#!/bin/sh\nexit 9\n")
    try makeExecutable(at: second, script: successfulCodexScript())

    let adapter = CodexAppServerCleanupAdapter(candidatePaths: [first.path, second.path])
    #expect(await adapter.availability(for: fixture.families[0]) == .ready)
    #expect(await adapter.delete(fixture.families[0]) == .succeeded)
}

@Test func codexCleanupReusesTheSuccessfulRuntimeAndSkipsFailedCandidates() async throws {
    let fixture = try CleanupFixture(provider: .codex, count: 2)
    defer { fixture.destroy() }
    let first = fixture.root.appending(path: "01-codex")
    let second = fixture.root.appending(path: "02-codex")
    let firstLog = fixture.root.appending(path: "first.log")
    let secondLog = fixture.root.appending(path: "second.log")
    try makeExecutable(
        at: first,
        script: "#!/bin/sh\necho start >> '\(firstLog.path)'\nexit 9\n"
    )
    let secondScript = successfulCodexScript().replacingOccurrences(
        of: "require 'json'",
        with: "require 'json'\nFile.open('\(secondLog.path)', 'a') { |file| file.puts('start') }"
    )
    try makeExecutable(at: second, script: secondScript)

    let adapter = CodexAppServerCleanupAdapter(candidatePaths: [first.path, second.path])
    #expect(await adapter.delete(fixture.families[0]) == .succeeded)
    #expect(await adapter.delete(fixture.families[1]) == .succeeded)
    let firstStarts = try String(contentsOf: firstLog, encoding: .utf8).split(separator: "\n")
    let secondStarts = try String(contentsOf: secondLog, encoding: .utf8).split(separator: "\n")
    #expect(firstStarts.count == 1)
    #expect(secondStarts.count == 2)
}

@Test func codexCleanupTreatsADeleteWithLostResponseAsIdempotentSuccess() async throws {
    let fixture = try CleanupFixture(provider: .codex, count: 1)
    defer { fixture.destroy() }
    let first = fixture.root.appending(path: "01-codex")
    let second = fixture.root.appending(path: "02-codex")
    let deletionMarker = fixture.root.appending(path: "deleted.marker")
    try makeExecutable(at: first, script: """
    #!/usr/bin/ruby
    require 'json'
    STDIN.each_line do |line|
      request = JSON.parse(line)
      next unless request['id']
      case request['method']
      when 'initialize'
        puts({id: request['id'], result: {userAgent: 'Codex fixture', codexHome: ENV.fetch('CODEX_HOME')}}.to_json)
      when 'thread/read'
        puts({id: request['id'], result: {thread: {id: request['params']['threadId']}}}.to_json)
      when 'thread/delete'
        File.write('\(deletionMarker.path)', 'deleted')
        exit 0
      end
      STDOUT.flush
    end
    """)
    try makeExecutable(at: second, script: """
    #!/usr/bin/ruby
    require 'json'
    STDIN.each_line do |line|
      request = JSON.parse(line)
      next unless request['id']
      if request['method'] == 'initialize'
        puts({id: request['id'], result: {userAgent: 'Codex fixture', codexHome: ENV.fetch('CODEX_HOME')}}.to_json)
      elsif request['method'] == 'thread/read' && File.exist?('\(deletionMarker.path)')
        puts({id: request['id'], error: {code: -32600, message: 'thread not found: ' + request['params']['threadId']}}.to_json)
      else
        puts({id: request['id'], error: {code: -32600, message: 'unexpected request'}}.to_json)
      end
      STDOUT.flush
    end
    """)

    let adapter = CodexAppServerCleanupAdapter(
        candidatePaths: [first.path, second.path],
        requestTimeout: 2
    )
    #expect(await adapter.delete(fixture.families[0]) == .succeeded)
    #expect(FileManager.default.fileExists(atPath: deletionMarker.path))
}

@Test func codexCleanupDoesNotFailOverAroundThreadIdentityChanges() async throws {
    let fixture = try CleanupFixture(provider: .codex, count: 1)
    defer { fixture.destroy() }
    let first = fixture.root.appending(path: "01-codex")
    let second = fixture.root.appending(path: "02-codex")
    let secondStarted = fixture.root.appending(path: "second-started")
    try makeExecutable(at: first, script: """
    #!/usr/bin/ruby
    require 'json'
    STDIN.each_line do |line|
      request = JSON.parse(line)
      next unless request['id']
      if request['method'] == 'initialize'
        puts({id: request['id'], result: {userAgent: 'Codex fixture', codexHome: ENV.fetch('CODEX_HOME')}}.to_json)
      elsif request['method'] == 'thread/read'
        puts({id: request['id'], result: {thread: {id: request['params']['threadId'], parentThreadId: 'changed-parent'}}}.to_json)
      end
      STDOUT.flush
    end
    """)
    try makeExecutable(at: second, script: "#!/bin/sh\ntouch '\(secondStarted.path)'\nexit 0\n")

    let outcome = await CodexAppServerCleanupAdapter(candidatePaths: [first.path, second.path])
        .delete(fixture.families[0])
    guard case .failed(let reason) = outcome else {
        Issue.record("Expected a safety refusal")
        return
    }
    #expect(reason == L10n.text("Codex 聊天身份或父子关系已变化"))
    #expect(!FileManager.default.fileExists(atPath: secondStarted.path))
}

@Test func codexRedetectionReenumeratesPreviouslyMissingCandidates() async throws {
    let fixture = try CleanupFixture(provider: .codex, count: 1)
    defer { fixture.destroy() }
    let executable = fixture.root.appending(path: "late-codex")
    let adapter = CodexAppServerCleanupAdapter(candidatePaths: [executable.path])

    #expect(await adapter.availability(for: fixture.families[0]) == .unsupported("未找到 Codex 官方执行器"))
    try makeExecutable(at: executable, script: successfulCodexScript())
    #expect(await adapter.availability(for: fixture.families[0]) == .unsupported("未找到 Codex 官方执行器"))
    await adapter.resetDetection()
    #expect(await adapter.availability(for: fixture.families[0]) == .ready)
}

@Test func openCodeCleanupAcceptsOfficialXDGDataLayout() async throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "fdk-opencode-cleanup-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appending(path: ".local/share/opencode", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try Data("placeholder".utf8).write(to: source.appending(path: "opencode.db"))

    let adapter = FakeCleanupAdapter()
    let coordinator = AgentStorageCleanupCoordinator(
        openCode: adapter,
        activityInspector: FakeActivityInspector(hasWriter: false)
    )
    let family = openCodeFamily(source: source)
    let prepared = await coordinator.prepare(AgentStorageCleanupReview(families: [family]))
    #expect(prepared.first?.availability == .ready)

    let result = await coordinator.execute(prepared, shouldCancel: { false }, didUpdate: { _ in })
    #expect(result.succeededCount == 1)
    #expect(await adapter.deletedIDs == [family.nativeThreadID])
}

@Test func openCodeCleanupRejectsArbitraryOpencodeNamedDirectory() async throws {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "fdk-opencode-cleanup-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appending(path: "custom/opencode", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try Data("placeholder".utf8).write(to: source.appending(path: "opencode.db"))

    let adapter = FakeCleanupAdapter()
    let coordinator = AgentStorageCleanupCoordinator(
        openCode: adapter,
        activityInspector: FakeActivityInspector(hasWriter: false)
    )
    let prepared = await coordinator.prepare(
        AgentStorageCleanupReview(families: [openCodeFamily(source: source)])
    )

    #expect(prepared.first?.availability == .changed)
    #expect(await adapter.deletedIDs.isEmpty)
}

private final class CleanupFixture {
    let root: URL
    let contents = Data(repeating: 0x41, count: 4_096)
    let artifactURLs: [URL]
    let families: [AgentStorageThreadFamily]

    init(
        provider: AgentStorageProvider,
        count: Int,
        sourceKind: AgentStorageSourceKind? = nil,
        usesSymlinkedCodexSource: Bool = false
    ) throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "fdk-cleanup-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sourcePath: String
        if usesSymlinkedCodexSource {
            let sourceLink = root.appending(path: "linked-codex-home")
            try FileManager.default.createSymbolicLink(at: sourceLink, withDestinationURL: root)
            sourcePath = sourceLink.path
        } else {
            sourcePath = root.path
        }
        var urls: [URL] = []
        var values: [AgentStorageThreadFamily] = []
        for index in 0..<count {
            let threadID = String(format: "00000000-0000-0000-0000-%012d", index + 1)
            let url = provider == .codex
                ? root.appending(path: "sessions/2026/08/03/rollout-\(threadID).jsonl")
                : root.appending(path: "projects/project/\(threadID).jsonl")
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try contents.write(to: url)
            let artifact = try cleanupArtifactForOfficialTest(at: url, category: .conversation)
            urls.append(url)
            values.append(AgentStorageThreadFamily(
                id: "family-\(index)",
                provider: provider,
                sourceID: "\(provider.rawValue):\(root.path)",
                nativeThreadID: threadID,
                title: "Thread \(index + 1)",
                project: "Project",
                updatedAt: Date(timeIntervalSince1970: Double(count - index)),
                isArchived: false,
                mainAllocatedBytes: artifact.allocatedBytes,
                subagentAllocatedBytes: 0,
                familyOtherAllocatedBytes: 0,
                artifactCount: 1,
                path: url.path,
                subagents: [],
                composition: [.conversation: artifact.allocatedBytes],
                cleanupArtifacts: [artifact],
                sourceKind: sourceKind ?? (provider == .codex ? .codexHome : .claudeCode),
                sourcePath: sourcePath,
                projectPath: root.appending(path: "workspace").path
            ))
        }
        artifactURLs = urls
        families = values
    }

    func destroy() { try? FileManager.default.removeItem(at: root) }
}

private func openCodeFamily(source: URL) -> AgentStorageThreadFamily {
    AgentStorageThreadFamily(
        id: "opencode-family",
        provider: .openCode,
        sourceID: "openCode:\(source.path)",
        nativeThreadID: "ses_root",
        title: "OpenCode Session",
        project: "Project",
        updatedAt: Date(timeIntervalSince1970: 1),
        isArchived: false,
        mainAllocatedBytes: 128,
        subagentAllocatedBytes: 0,
        familyOtherAllocatedBytes: 0,
        artifactCount: 0,
        path: source.appending(path: "opencode.db").path,
        subagents: [],
        composition: [.conversation: 128],
        cleanupArtifacts: [],
        sourceKind: .openCode,
        sourcePath: source.path,
        projectPath: "/tmp/opencode-project"
    )
}

private func cleanupArtifactForOfficialTest(
    at url: URL,
    category: AgentStorageArtifactCategory
) throws -> AgentStorageCleanupArtifact {
    var value = stat()
    guard lstat(url.path, &value) == 0 else { throw CocoaError(.fileReadUnknown) }
    return AgentStorageCleanupArtifact(
        path: url.path,
        allocatedBytes: UInt64(max(0, value.st_blocks)) * 512,
        device: UInt64(value.st_dev),
        inode: UInt64(value.st_ino),
        logicalBytes: Int64(value.st_size),
        blocks: Int64(value.st_blocks),
        modifiedSeconds: Int64(value.st_mtimespec.tv_sec),
        modifiedNanoseconds: Int64(value.st_mtimespec.tv_nsec),
        category: category
    )
}

private func makeExecutable(at url: URL, script: String) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data(script.utf8).write(to: url)
    guard chmod(url.path, 0o755) == 0 else { throw CocoaError(.fileWriteUnknown) }
}

private func successfulCodexScript() -> String {
    """
    #!/usr/bin/ruby
    require 'json'
    reads = 0
    STDIN.each_line do |line|
      request = JSON.parse(line)
      next unless request['id']
      case request['method']
      when 'initialize'
        puts({id: request['id'], result: {userAgent: 'Codex fixture', codexHome: ENV.fetch('CODEX_HOME')}}.to_json)
      when 'thread/read'
        reads += 1
        if reads == 1
          puts({id: request['id'], result: {thread: {id: request['params']['threadId']}}}.to_json)
        else
          puts({id: request['id'], error: {code: -32600, message: 'thread not found: ' + request['params']['threadId']}}.to_json)
        end
      when 'thread/delete'
        puts({id: request['id'], result: {}}.to_json)
      end
      STDOUT.flush
    end
    """
}

private extension UInt64 {
    func addingClamped(_ other: UInt64) -> UInt64 {
        let sum = addingReportingOverflow(other)
        return sum.overflow ? .max : sum.partialValue
    }
}


@Test func piThreadDeletionKeepsForkAndSharedDataAndRejectsChangedFiles() async throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let directory = home.appending(path: ".pi/agent/sessions/--demo--")
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    let trash = home.appending(path: "mock-trash")
    try fm.createDirectory(at: trash, withIntermediateDirectories: true)
    let first = UUID().uuidString, second = UUID().uuidString
    func write(_ id: String) throws -> URL {
        let file = directory.appending(path: "2026-01-01_\(id).jsonl")
        let content = """
        {"type":"session","version":3,"id":"\(id)","timestamp":"2026-01-01T10:00:00Z","cwd":"/tmp/demo","parentSession":"\(first)"}
        {"type":"message","message":{"role":"user","content":[{"type":"text","text":"Hello"}]}}
        {"type":"session_info","name":"My chat"}
        """
        try Data(content.utf8).write(to: file)
        return file
    }
    let path = try write(first), fork = try write(second)
    let shared = directory.appending(path: "unrelated.jsonl")
    try Data("{}".utf8).write(to: shared)
    try fm.createSymbolicLink(at: directory.appending(path: "alias.jsonl"), withDestinationURL: path)
    let scanner = AgentStorageScanner(configuration: .init(homeDirectory: home, providers: [.pi]))
    let result = try await scanner.scan()
    #expect(result.families.count == 2)
    #expect(result.coverage.reconciliationDelta == 0)
    let family = try #require(result.families.first { $0.nativeThreadID == first })
    #expect(family.title == "My chat" && family.project == "demo")
    #expect(family.attributedBytes > 0 && family.artifactCount == 1)
    #expect(LocalTranscriptScope.matches(family, home: home))
    #expect(try await AgentStorageLsofActivityInspector().isActive(family: family, artifacts: family.cleanupArtifacts))
    let adapter = LocalTranscriptTrashAdapter(home: home) { url in
        let destination = trash.appending(path: url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: destination)
        return destination
    }
    #expect(await adapter.delete(family) == .succeeded)
    #expect(!fm.fileExists(atPath: path.path))
    #expect(fm.fileExists(atPath: fork.path) && fm.fileExists(atPath: shared.path))
    let after = try await scanner.scan()
    #expect(after.families.map(\.nativeThreadID) == [second])
    let surviving = try #require(after.families.first)
    _ = try write(second)
    try FileHandle(forWritingTo: fork).truncate(atOffset: 4)
    #expect(await adapter.delete(surviving) == .skipped("文件身份已变化"))
    #expect(fm.fileExists(atPath: fork.path))
}

@Test func geminiThreadDeletionChecksChildrenAndRollsBackInterruptedMove() async throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let id = UUID().uuidString
    let chats = home.appending(path: ".gemini/tmp/demo/chats")
    let childDir = chats.appending(path: id)
    try fm.createDirectory(at: childDir, withIntermediateDirectories: true)
    let main = chats.appending(path: "session-first-\(id.prefix(8)).json")
    let resumed = chats.appending(path: "session-resume-\(id.prefix(8)).jsonl")
    let child = childDir.appending(path: "child.jsonl")
    let transcript = """
    {"sessionId":"\(id)","projectHash":"abc","messages":[{"type":"user","content":"Hi"}]}
    """
    try Data(transcript.utf8).write(to: main)
    try Data(transcript.utf8).write(to: resumed)
    try Data(#"{"sessionId":"child","projectHash":"abc","kind":"subagent","messages":[{"type":"user","content":"Help"}]}"#.utf8).write(to: child)
    let result = try await AgentStorageScanner(configuration: .init(homeDirectory: home, providers: [.gemini])).scan()
    let family = try #require(result.families.first)
    #expect(family.cleanupArtifacts.count == 3 && family.subagents.count == 1)
    #expect(LocalTranscriptScope.matches(family, home: home))
    let adapter = LocalTranscriptTrashAdapter(home: home) { url in
        if url.path == family.path { throw CocoaError(.fileWriteUnknown) }
        let target = home.appending(path: url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: target)
        return target
    }
    guard case .failed = await adapter.delete(family) else { Issue.record("Expected interrupted move"); return }
    #expect([main, resumed, child].allSatisfy { fm.fileExists(atPath: $0.path) })
    try Data().write(to: childDir.appending(path: "new.jsonl"))
    #expect(!LocalTranscriptScope.matches(family, home: home))
    #expect(await adapter.delete(family) == .skipped("文件身份已变化"))
}

private struct LocalCleanupFixture {
    let home: URL
    init() throws {
        let root = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        home = root.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    func remove() { try? FileManager.default.removeItem(at: home) }
    var coordinator: AgentStorageCleanupCoordinator {
        AgentStorageCleanupCoordinator(activityInspector: FakeActivityInspector(hasWriter: false), transcript: .init(home: home) { url in
            let target = home.appending(path: "trash-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        })
    }
    func scan(_ provider: AgentStorageProvider) async throws -> [AgentStorageThreadFamily] {
        try await AgentStorageScanner(configuration: .init(homeDirectory: home, includesDesktopData: true, providers: [provider])).scan().families
    }

    func conversation(cli: Bool = false, id: String = UUID().uuidString) throws -> URL {
        let root = home.appending(path: cli ? ".gemini/antigravity-cli" : ".gemini/antigravity")
        let file = root.appending(path: "conversations/" + id + (cli ? ".db" : ".pb"))
        let task = root.appending(path: "brain/" + id + "/task.md")
        for url in [file, task] { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
        try Data("keep".utf8).write(to: task)
        try Data(((cli ? "SQLite format 3\0" : "") + String(repeating: "a", count: 8192)).utf8).write(to: file)
        return file
    }
}

@Test func antigravityBatchMovesOnlySelectedFilesAndKeepsArtifacts() async throws {
    let f = try LocalCleanupFixture()
    defer { f.remove() }
    let id = UUID().uuidString
    let desktop = try f.conversation(id: id), cli = try f.conversation(cli: true, id: id), keep = try f.conversation()
    let rows = try await f.scan(.antigravity)
    #expect(rows.count == 3 && rows.allSatisfy(\.canRequestCleanup))
    let selected = rows.filter { $0.nativeThreadID == id }
    let review = AgentStorageCleanupReview(families: selected)
    #expect(review.artifacts.count == 2 && review.retainedBytes > 0)
    let coordinator = f.coordinator
    let prepared = await coordinator.prepare(review)
    #expect(prepared.map(\.availability) == [.ready, .ready])
    let cancelled = await coordinator.execute(prepared, shouldCancel: { true }, didUpdate: { _ in })
    #expect(cancelled.targets.allSatisfy { $0.outcome == .cancelled })
    let result = await coordinator.execute(prepared, shouldCancel: { false }, didUpdate: { _ in })
    #expect(result.succeededCount == 2 && result.measuredReleasedBytes == 0)
    for file in [desktop, cli] {
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let task = file.deletingLastPathComponent().deletingLastPathComponent().appending(path: "brain/" + id + "/task.md")
        #expect(try String(contentsOf: task, encoding: .utf8) == "keep")
    }
    #expect(FileManager.default.fileExists(atPath: keep.path))
    let after = try await f.scan(.antigravity)
    #expect(after.count == 1 && after.first?.nativeThreadID != id)
    let snapshot = try await AgentStorageScanner(configuration: .init(homeDirectory: f.home, providers: [.antigravity])).scan()
    #expect(snapshot.sources.contains { $0.id == "antigravity-cli.sessions" && $0.allocatedBytes > 0 })
}

@Test func antigravityBatchRevalidatesSidecarsChangesAndAliases() async throws {
    let f = try LocalCleanupFixture()
    defer { f.remove() }
    let first = try f.conversation(), second = try f.conversation(), db = try f.conversation(cli: true)
    let link = try f.conversation()
    let review = AgentStorageCleanupReview(families: try await f.scan(.antigravity))
    let coordinator = f.coordinator
    let targets = await coordinator.prepare(review)
    #expect(targets.count == 4 && targets.allSatisfy { $0.availability == .ready })
    try Data("changed".utf8).write(to: first)
    try FileManager.default.linkItem(at: second, to: f.home.appending(path: "hard-link"))
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)
    try Data().write(to: URL(fileURLWithPath: db.path + "-wal"))
    let result = await coordinator.execute(targets, shouldCancel: { false }, didUpdate: { _ in })
    #expect(result.skippedCount == 4 && result.succeededCount == 0)
    #expect([first, second, link, db].allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
}

private extension LocalCleanupFixture {
    func ollamaSQL(_ sql: String) throws {
        let file = home.appending(path: "Library/Application Support/Ollama/db.sqlite")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var pointer: OpaquePointer?
        #expect(sqlite3_open(file.path, &pointer) == SQLITE_OK)
        let db = try #require(pointer)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        var persist: Int32 = 0
        #expect(sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &persist) == SQLITE_OK)
    }

    func installOllama() throws {
        try ollamaSQL("""
        PRAGMA journal_mode=WAL;
        CREATE TABLE settings(id INTEGER PRIMARY KEY, schema_version INTEGER);
        INSERT INTO settings VALUES(1,2);
        CREATE TABLE chats(id TEXT PRIMARY KEY, title TEXT, created_at TIMESTAMP);
        CREATE TABLE messages(id INTEGER PRIMARY KEY, chat_id TEXT REFERENCES chats(id) ON DELETE CASCADE,
            content TEXT, role TEXT, updated_at TIMESTAMP);
        CREATE TABLE attachments(id INTEGER PRIMARY KEY, message_id INTEGER REFERENCES messages(id) ON DELETE CASCADE);
        CREATE TABLE tool_calls(id INTEGER PRIMARY KEY, message_id INTEGER REFERENCES messages(id) ON DELETE CASCADE);
        INSERT INTO chats VALUES('a', 'First', '2024-01-01'), ('A', 'Keep', '2024-01-02'), ('b', 'Third', '2024-01-03');
        INSERT INTO messages VALUES(1,'a','abc','user','2024-01-01'), (2,'A','def','user','2024-01-02'), (3,'b','ghi','user','2024-01-03');
        INSERT INTO attachments VALUES(1,1), (2,2), (3,3);
        INSERT INTO tool_calls VALUES(1,1), (2,2), (3,3);
        """)
    }
}

@Test func ollamaBatchUsesExactIDsAndTransactionalCascades() async throws {
    let f = try LocalCleanupFixture()
    defer { f.remove() }
    try f.installOllama()
    let rows = try await f.scan(.ollama)
    #expect(rows.count == 3 && rows.allSatisfy(\.canRequestCleanup))
    let coordinator = f.coordinator
    let review = AgentStorageCleanupReview(families: rows.filter { $0.nativeThreadID != "A" })
    let targets = await coordinator.prepare(review)
    #expect(targets.map(\.availability) == [.ready, .ready])
    let result = await coordinator.execute(targets, shouldCancel: { false }, didUpdate: { _ in })
    #expect(result.succeededCount == 2 && result.measuredReleasedBytes == 0)
    let after = try await f.scan(.ollama)
    #expect(after.map(\.nativeThreadID) == ["A"])
    try f.ollamaSQL("""
        CREATE TEMP TABLE assertions(flag INTEGER CHECK(flag=1));
        INSERT INTO assertions SELECT count(*)=1 AND min(message_id)=2 FROM attachments;
        INSERT INTO assertions SELECT count(*)=1 AND min(message_id)=2 FROM tool_calls;
        INSERT INTO assertions SELECT count(*)=1 AND min(id)=2 FROM messages;
        """)
}

@Test func ollamaBatchRejectsChangedStoresTriggersAndUnknownCascades() async throws {
    for sql in ["CREATE TRIGGER unexpected AFTER DELETE ON chats BEGIN DELETE FROM messages; END;",
                "CREATE TABLE extra(id TEXT REFERENCES chats(id) ON DELETE CASCADE);",
                "UPDATE messages SET content='new' WHERE id=1;"] {
        let f = try LocalCleanupFixture()
        defer { f.remove() }
        try f.installOllama()
        let coordinator = f.coordinator
        let original = try await f.scan(.ollama)
        let targets = await coordinator.prepare(.init(families: original))
        try f.ollamaSQL(sql)
        let result = await coordinator.execute(targets, shouldCancel: { false }, didUpdate: { _ in })
        #expect(result.succeededCount == 0)
        let after = try await f.scan(.ollama)
        #expect(after.count == 3)
        if sql.hasPrefix("CREATE") {
            let invalid = await coordinator.prepare(.init(families: after))
            #expect(invalid.allSatisfy { $0.availability != .ready })
        }
    }
}

@Test func ollamaBatchRollsBackWhenIntegrityCheckFailsAfterDelete() async throws {
    let f = try LocalCleanupFixture()
    defer { f.remove() }
    try f.installOllama()
    try f.ollamaSQL("PRAGMA foreign_keys=OFF; INSERT INTO attachments VALUES(9,999);")
    let coordinator = f.coordinator
    let rows = try await f.scan(.ollama)
    let targets = await coordinator.prepare(.init(families: Array(rows.prefix(2))))
    #expect(targets.map(\.availability) == [.ready, .ready])
    let result = await coordinator.execute(targets, shouldCancel: { false }, didUpdate: { _ in })
    #expect(result.failedCount == 2)
    let after = try await f.scan(.ollama)
    #expect(after.map(\.nativeThreadID) == rows.map(\.nativeThreadID))
    try f.ollamaSQL("""
        CREATE TEMP TABLE assertions(flag INTEGER CHECK(flag=1));
        INSERT INTO assertions SELECT count(*)=4 FROM attachments;
        INSERT INTO assertions SELECT count(*)=3 FROM tool_calls;
        INSERT INTO assertions SELECT count(*)=3 FROM messages;
        """)
}

@Test func ollamaBatchRejectsLossyIdentifiersBeforeSelection() async throws {
    for literal in ["CAST(X'610062' AS TEXT)", "CAST(X'61FF' AS TEXT)", "X'6162'", "'é'"] {
        let f = try LocalCleanupFixture()
        defer { f.remove() }
        try f.installOllama()
        try f.ollamaSQL("""
            INSERT INTO chats VALUES(\(literal), 'Other', '2025-01-01'), ('e' || char(769), 'Duplicate', '2025-01-01');
            INSERT INTO messages VALUES(4,\(literal),'other','user','2025-01-01'), (5,'e' || char(769),'new','user','2025-01-01');
            """)
        let rows = try await f.scan(.ollama)
        #expect(!rows.contains { $0.canRequestCleanup })
    }
}
