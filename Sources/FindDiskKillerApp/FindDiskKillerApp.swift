import AppKit
import Darwin
import FindDiskKillerCore
import FindDiskKillerTraceProtocol
import SwiftUI

enum MainWindowMetrics {
    static let minimumWidth: CGFloat = 820
    static let minimumHeight: CGFloat = 600
    static let sidebarMinimumWidth: CGFloat = 176
    static let sidebarIdealWidth: CGFloat = 206
    static let sidebarMaximumWidth: CGFloat = 260
    static let providerOverviewContentWidth: CGFloat = 1_080
    static let defaultWidth: CGFloat = sidebarIdealWidth + providerOverviewContentWidth + 54
    static let defaultHeight: CGFloat = 760
}

private struct AgentStorageRefreshActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

private struct AgentStorageBackActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

private struct FindProcessActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

private struct HistoryRefreshActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

private struct MainSidebarVisibilityKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

extension FocusedValues {
    var mainSidebarVisibility: Binding<Bool>? {
        get { self[MainSidebarVisibilityKey.self] }
        set { self[MainSidebarVisibilityKey.self] = newValue }
    }

    var findProcessAction: (() -> Void)? {
        get { self[FindProcessActionKey.self] }
        set { self[FindProcessActionKey.self] = newValue }
    }
    var historyRefreshAction: (() -> Void)? {
        get { self[HistoryRefreshActionKey.self] }
        set { self[HistoryRefreshActionKey.self] = newValue }
    }
    var agentStorageRefreshAction: (() -> Void)? {
        get { self[AgentStorageRefreshActionKey.self] }
        set { self[AgentStorageRefreshActionKey.self] = newValue }
    }

    var agentStorageBackAction: (() -> Void)? {
        get { self[AgentStorageBackActionKey.self] }
        set { self[AgentStorageBackActionKey.self] = newValue }
    }
}

private struct MonitoringCommands: Commands {
    let store: MonitorStore
    @FocusedBinding(\.mainSidebarVisibility) private var sidebarVisible
    @FocusedValue(\.findProcessAction) private var findProcess
    @FocusedValue(\.historyRefreshAction) private var refreshHistory
    @FocusedValue(\.agentStorageRefreshAction) private var refreshAgentStorage
    @FocusedValue(\.agentStorageBackAction) private var leaveAgentStorageProvider

    var body: some Commands {
        CommandMenu(L10n.text("监控")) {
            Button(L10n.text(store.isCollecting ? "停止采集" : "开始采集")) {
                store.isCollecting ? store.stop() : store.start()
            }
            .keyboardShortcut(".", modifiers: [.command])
            Divider()
            Button(L10n.text(refreshHistory == nil ? "刷新空间地图" : "刷新历史分析")) {
                (refreshHistory ?? refreshAgentStorage)?()
            }
            .keyboardShortcut("r", modifiers: [.command])
            .disabled(refreshAgentStorage == nil && refreshHistory == nil)
        }
        CommandGroup(after: .textEditing) {
            if let findProcess {
                Button(L10n.text("搜索应用或进程"), action: findProcess)
                    .keyboardShortcut("f", modifiers: .command)
            }
        }
        CommandGroup(replacing: .sidebar) {
            Button(MainSidebar.toggleTitle(visible: sidebarVisible == true)) {
                sidebarVisible?.toggle()
            }
            .keyboardShortcut("s", modifiers: [.control, .command])
            .disabled(sidebarVisible == nil)
            Divider()
            Button(L10n.text("返回 AI 工具")) {
                leaveAgentStorageProvider?()
            }
            .keyboardShortcut("[", modifiers: [.command])
            .disabled(leaveAgentStorageProvider == nil)
        }
    }
}

@main
struct FindDiskKillerApp: App {
    @NSApplicationDelegateAdaptor(FindDiskKillerApplicationDelegate.self) private var appDelegate
    @State private var runtime = AppRuntime.shared
    @Environment(\.openWindow) private var openWindow
    @AppStorage("showRateInMenuBar") private var showRateInMenuBar = true
    @AppStorage("appLanguage") private var appLanguage = AppLanguage.system.rawValue
    @AppStorage("visualEffectLevel") private var visualEffectLevelRaw = VisualEffectLevel.balanced.rawValue

    var body: some Scene {
        Window("FindDiskKiller", id: "main") {
            RootView(
                store: runtime.store,
                processDetailWindows: runtime.processDetailWindows,
                history: runtime.history,
                agentStorage: runtime.agentStorage,
                storageMap: runtime.storageMap,
                claudeNodeRuntime: runtime.claudeNodeRuntime,
                directoryWorkspace: runtime.directoryWorkspace,
                navigation: runtime.navigation,
                updates: runtime.updates
            )
                .environment(runtime.diskTrace)
                .onOpenURL { url in
                    Task {
                        if let session = await runtime.diskTrace.importReport(from:url) {
                            openWindow(id:"disk-trace-report",value:session.id)
                        }
                    }
                }
                .frame(
                    minWidth: MainWindowMetrics.minimumWidth,
                    minHeight: MainWindowMetrics.minimumHeight
                )
                .environment(\.locale, Locale(identifier: selectedLanguage.localeIdentifier))
                .windowMotionScope()
                .environment(\.visualEffectLevel, visualEffectLevel)
                .id(appLanguage)
        }
        .defaultSize(width: MainWindowMetrics.defaultWidth, height: MainWindowMetrics.defaultHeight)
        .commands {
            FindDiskKillerCommands(runtime: runtime)
            MonitoringCommands(store: runtime.store)
            WindowCloseCommands()
        }

        WindowGroup(
            L10n.text("进程详情"),
            id: "process-detail",
            for: ProcessActivity.ID.self
        ) { $processID in
            if let processID,
               let presentation = runtime.processDetailWindows.presentation(for: processID) {
                ProcessDetailWindowRoot(
                    store: runtime.store,
                    coordinator: runtime.processDetailWindows,
                    presentation: presentation,
                    traceActivityRegistry: runtime.traceActivityRegistry
                )
                .environment(\.locale, Locale(identifier: selectedLanguage.localeIdentifier))
                .windowMotionScope()
                .environment(\.visualEffectLevel, visualEffectLevel)
                .id(appLanguage)
            } else {
                ContentUnavailableView(
                    L10n.text("进程详情不可用"),
                    systemImage: "waveform.path.ecg"
                )
            }
        }
        .defaultSize(width: 980, height: 720)
        .windowResizability(.contentMinSize)

        WindowGroup(L10n.text("磁盘追踪报告"), id: "disk-trace-report", for: UUID.self) { $sessionID in
            if let sessionID, let session = runtime.diskTrace.session(sessionID) {
                DiskTraceReportView(session: session, coordinator: runtime.diskTrace)
                    .environment(\.locale, Locale(identifier: selectedLanguage.localeIdentifier))
                    .windowMotionScope()
                    .environment(\.visualEffectLevel, visualEffectLevel)
            } else {
                ContentUnavailableView(L10n.text("报告不可用"), systemImage: "doc.text.magnifyingglass")
            }
        }
        .defaultSize(width: 1280, height: 840)
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            MenuBarPanel(store: runtime.store, navigation: runtime.navigation)
                .frame(width: 340)
                .environment(\.locale, Locale(identifier: selectedLanguage.localeIdentifier))
                .windowMotionScope()
                .environment(\.visualEffectLevel, visualEffectLevel)
                .id(appLanguage)
        } label: {
            if showRateInMenuBar {
                Label(
                    runtime.store.isDiskAvailable
                        ? ByteRateFormatter.rate(runtime.store.currentWriteRate)
                        : "--",
                    systemImage: menuBarSymbol
                )
            } else {
                Image(systemName: menuBarSymbol)
                    .accessibilityLabel("FindDiskKiller")
            }
        }
        .menuBarExtraStyle(.window)
    }

    private var selectedLanguage: AppLanguage {
        AppLanguage(rawValue: appLanguage) ?? .system
    }

    private var visualEffectLevel: VisualEffectLevel {
        VisualEffectLevel(rawValue: visualEffectLevelRaw) ?? .balanced
    }

    private var menuBarSymbol: String {
        switch runtime.store.health {
        case .elevated: "exclamationmark.triangle.fill"
        case .unavailable: "xmark.octagon.fill"
        case .stopped: "pause.circle"
        default: "internaldrive"
        }
    }
}

private struct WindowCloseCommands: Commands {
    var body: some Commands {
        CommandGroup(after: .windowArrangement) {
            Button(L10n.text("关闭")) {
                NSApp.keyWindow?.performClose(nil)
            }
            .keyboardShortcut("w", modifiers: [.command])
        }
    }
}

private struct FindDiskKillerCommands: Commands {
    let runtime: AppRuntime
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button(L10n.text("关于 FindDiskKiller")) {
                runtime.navigation.showAbout()
                presentMainWindow()
            }
        }

        CommandGroup(after: .appInfo) {
            Button(L10n.text("检查更新…")) {
                runtime.updates.checkForUpdates()
            }
            .disabled(!runtime.updates.canCheckForUpdates)
            Divider()
        }

        CommandGroup(replacing: .appSettings) {
            Button(L10n.text("设置…")) {
                runtime.navigation.showSettings(preserveCurrentPane: true)
                presentMainWindow()
            }
            .keyboardShortcut(",", modifiers: [.command])
        }
    }

    private func presentMainWindow() {
        AppActivationPolicy.applyPreferred()
        openWindow(id: "main")
        DispatchQueue.main.async {
            let window = NSApp.windows.first {
                $0.identifier?.rawValue == "main" || $0.title == "FindDiskKiller"
            }
            window?.deminiaturize(nil)
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

@MainActor
final class FindDiskKillerApplicationDelegate: NSObject, NSApplicationDelegate {
    private let runtime: AppRuntime
    private let reopenMainWindow: @MainActor (NSApplication) -> Bool
    private var observesWorkspaceLifecycle = false
    private var isWaitingForTerminationFlush = false
    private var instanceLockFileDescriptor: Int32 = -1
#if DEBUG
    private var debugMainWindow: NSWindow?
#endif

    override convenience init() {
        self.init(runtime: .shared)
    }

    init(
        runtime: AppRuntime,
        reopenMainWindow: (@MainActor (NSApplication) -> Bool)? = nil
    ) {
        self.runtime = runtime
        self.reopenMainWindow = reopenMainWindow ?? Self.restoreMainWindow
        super.init()
    }

    deinit {
        guard instanceLockFileDescriptor >= 0 else { return }
        lockf(instanceLockFileDescriptor, F_ULOCK, 0)
        Darwin.close(instanceLockFileDescriptor)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--unregister-trace-helper") {
            NSApp.setActivationPolicy(.prohibited)
            Task { @MainActor in
                let controller = TraceHelperController()
                let succeeded = controller.unregister()
                print("trace-helper-unregister=\(controller.state)")
                Self.exitCommandLineOperation(with: succeeded ? EXIT_SUCCESS : EXIT_FAILURE)
            }
            return
        }
        if CommandLine.arguments.contains("--repair-trace-helper") {
            NSApp.setActivationPolicy(.prohibited)
            Task { @MainActor in
                let controller = TraceHelperController()
                do {
                    try await controller.repairService()
                    print("trace-helper-repair=\(controller.state)")
                    Self.exitCommandLineOperation(with: EXIT_SUCCESS)
                } catch {
                    print("trace-helper-repair-failure=\(error)")
                    Self.exitCommandLineOperation(with: EXIT_FAILURE)
                }
            }
            return
        }
        if CommandLine.arguments.contains("--authorize-and-test-trace-helper") {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            Task { @MainActor in
                if await authorizeAndTestTraceHelperOnce() {
                    Self.exitCommandLineOperation(with: EXIT_SUCCESS)
                } else {
                    Self.exitCommandLineOperation(with: EXIT_FAILURE)
                }
            }
            return
        }
        guard acquireInstanceLock() else {
            // Validation builds may use an explicit lock namespace so two visual
            // variants can be compared without changing normal single-instance behavior.
            if instanceLockNamespace == nil {
                Self.activateExistingInstance()
            }
            Self.exitCommandLineOperation(with: EXIT_SUCCESS)
        }
        #if SWIFT_PACKAGE
        if instanceLockNamespace != nil,
           let iconURL = Bundle.module.url(forResource: "FindDiskKiller", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = icon
        }
        #endif
        if instanceLockNamespace != nil, let scheme = ProcessInfo.processInfo.environment["FDK_REVIEW_APPEARANCE"] {
            // Scope appearance checks to the isolated validation process.
            if scheme == "dark" { NSApp.appearance = NSAppearance(named: .darkAqua) }
            if scheme == "light" { NSApp.appearance = NSAppearance(named: .aqua) }
        }
        runtime.launch()
        observeWorkspaceLifecycle()
        let forcesMainWindow = CommandLine.arguments.contains("--show-main-window")
        let isDefaultLaunch = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey]
            as? Bool ?? true
        _ = AppActivationPolicy.configureLaunch(
            isDefaultLaunch: isDefaultLaunch,
            forcesMainWindow: forcesMainWindow
        )
        if forcesMainWindow {
            NSApp.activate(ignoringOtherApps: true)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard let self else { return }
#if DEBUG
                if self.reopenMainWindow(NSApp) {
                    NSApp.activate(ignoringOtherApps: true)
                    return
                }
                try? await Task.sleep(for: .milliseconds(750))
                self.presentDebugMainWindow()
#else
                // A command-line review launch can have no restored Window scene.
                // Ask SwiftUI to create its own scene so commands and focus stay intact.
                if !self.reopenMainWindow(NSApp), self.instanceLockNamespace != nil,
                   let menu = NSApp.windowsMenu,
                   let index = menu.items.firstIndex(where: { $0.title == "FindDiskKiller" }) {
                    menu.performActionForItem(at: index)
                }
#endif
            }
        }
    }

    private static func exitCommandLineOperation(with status: Int32) -> Never {
        fflush(stdout)
        exit(status)
    }

    private func acquireInstanceLock() -> Bool {
        guard instanceLockFileDescriptor < 0 else { return true }
        guard let cacheDirectory = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first else {
            return true
        }

        let lockDirectory = cacheDirectory.appendingPathComponent(
            instanceLockNamespace.map {
                "com.jianyintang.FindDiskKiller.\($0)"
            } ?? "com.jianyintang.FindDiskKiller",
            isDirectory: true
        )
        do {
            try FileManager.default.createDirectory(
                at: lockDirectory,
                withIntermediateDirectories: true
            )
        } catch {
            return true
        }

        let lockURL = lockDirectory.appendingPathComponent("instance.lock")
        let descriptor = lockURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(
                path,
                O_CREAT | O_RDWR | O_CLOEXEC,
                S_IRUSR | S_IWUSR
            )
        }
        guard descriptor >= 0 else { return true }
        guard lockf(descriptor, F_TLOCK, 0) == 0 else {
            Darwin.close(descriptor)
            return false
        }
        instanceLockFileDescriptor = descriptor
        return true
    }

    private var instanceLockNamespace: String? {
        guard let value = ProcessInfo.processInfo.environment[
            "FINDDISKKILLER_VALIDATION_INSTANCE"
        ] else { return nil }
        let sanitized = value.filter { $0.isNumber || $0.isLetter || $0 == "-" || $0 == "_" }
        return sanitized.isEmpty ? nil : sanitized
    }

    private static func activateExistingInstance() {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else { return }
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .first { $0.processIdentifier != getpid() }?
            .activate(options: [.activateAllWindows])
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        AppActivationPolicy.applyPreferred(application: sender)
        sender.activate(ignoringOtherApps: true)
        return reopenMainWindow(sender)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isWaitingForTerminationFlush else { return .terminateLater }
        isWaitingForTerminationFlush = true
        Task { @MainActor [runtime] in
            if !(await runtime.diskTrace.confirmTermination()) {
                self.isWaitingForTerminationFlush = false
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            _ = await runtime.prepareForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func observeWorkspaceLifecycle() {
        guard !observesWorkspaceLifecycle else { return }
        observesWorkspaceLifecycle = true
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            self,
            selector: #selector(workspaceWillSleep(_:)),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(workspaceDidWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    @objc private func workspaceWillSleep(_ notification: Notification) {
        Task { @MainActor [runtime] in
            await runtime.prepareForSleep()
        }
    }

    @objc private func workspaceDidWake(_ notification: Notification) {
        runtime.resumeAfterWake()
        runtime.reconcileTraceActivitySoon()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        runtime.reconcileTraceActivitySoon()
    }

    private static func restoreMainWindow(in application: NSApplication) -> Bool {
        guard let mainWindow = application.windows.first(where: {
            $0.identifier?.rawValue == "main" || $0.title == "FindDiskKiller"
        }) else {
            return false
        }
        mainWindow.makeKeyAndOrderFront(nil)
        return true
    }

#if DEBUG
    private func presentDebugMainWindow() {
        if let debugMainWindow {
            debugMainWindow.orderFrontRegardless()
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            return
        }
        if reopenMainWindow(NSApp) {
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            return
        }
        let content = RootView(
            store: runtime.store,
            processDetailWindows: runtime.processDetailWindows,
            history: runtime.history,
            agentStorage: runtime.agentStorage,
            storageMap: runtime.storageMap,
            claudeNodeRuntime: runtime.claudeNodeRuntime,
            directoryWorkspace: runtime.directoryWorkspace,
            navigation: runtime.navigation,
            updates: runtime.updates
        )
        .environment(runtime.diskTrace)
        .frame(minWidth: MainWindowMetrics.minimumWidth, minHeight: MainWindowMetrics.minimumHeight)
        let controller = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: controller)
        window.identifier = NSUserInterfaceItemIdentifier("main")
        window.title = "FindDiskKiller"
        window.setContentSize(NSSize(
            width: MainWindowMetrics.defaultWidth,
            height: MainWindowMetrics.defaultHeight
        ))
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // Debug windows must stay on the primary display even when another
        // display currently owns keyboard focus.
        let primaryFrame = (NSScreen.screens.first ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let windowSize = NSSize(
            width: MainWindowMetrics.defaultWidth,
            height: MainWindowMetrics.defaultHeight
        )
        window.setFrame(
            NSRect(
                x: primaryFrame.midX - windowSize.width / 2,
                y: primaryFrame.midY - windowSize.height / 2,
                width: windowSize.width,
                height: windowSize.height
            ),
            display: false
        )
        debugMainWindow = window
        window.orderFrontRegardless()
        window.makeKey()
        NSRunningApplication.current.activate(options: [.activateAllWindows])
    }
#endif

    @MainActor
    private func authorizeAndTestTraceHelperOnce() async -> Bool {
        let controller = TraceHelperController()
        do {
            do {
                try await controller.prepareForTracing(recoveryMode: .automatic) { phase in
                    if phase == .repairing {
                        print("trace-helper-recovery=repairing")
                    }
                }
            } catch TraceHelperClientError.approvalRequired {
                print("trace-helper-authorization=waiting")
                controller.openLoginItemsSettings()
                try await controller.waitUntilAuthorizedAndReady()
            }
            let result = try await runTraceHelperSmokeTest(controller: controller)
            print(
                "trace-helper-smoke=success records=\(result.records) "
                    + "attributed=\(result.attributed) parsed-io=\(result.parsedIO)"
            )
            return true
        } catch {
            print("trace-helper-smoke=failure error=\(error)")
            return false
        }
    }

    @MainActor
    private func runTraceHelperSmokeTest(
        controller: TraceHelperController
    ) async throws -> (records: Int, attributed: Int, parsedIO: Int) {
        let pid = Int32(ProcessInfo.processInfo.processIdentifier)
        let sessionID = try await controller.startTrace(
            maximumDurationSeconds: 15,
            processIdentifiers: [pid]
        )
        let testURL = FileManager.default.temporaryDirectory
            .appending(path: "find-disk-killer-trace-smoke-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: testURL) }

        do {
            // fs_usage needs a short startup window before it emits rows for a
            // newly attached process. Keep the smoke write after that window
            // so an otherwise healthy helper is not reported as empty.
            try await Task.sleep(for: .seconds(2))
            _ = FileManager.default.createFile(atPath: testURL.path, contents: nil)
            let handle = try FileHandle(forUpdating: testURL)
            for _ in 0..<8 {
                try handle.write(contentsOf: Data(repeating: 0x46, count: 16 * 1_024))
                try handle.synchronize()
                try handle.seek(toOffset: 0)
                _ = try handle.read(upToCount: 16 * 1_024)
                _ = try handle.seekToEnd()
            }
            try handle.close()

            var recordCount = 0
            var attributedCount = 0
            var parsedIOCount = 0
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while ContinuousClock.now < deadline, parsedIOCount == 0 {
                let drain = try await controller.drainTrace(
                    sessionID: sessionID,
                    maximumRecordCount: TraceHelperProtocolConfiguration.maximumDrainRecordCount
                )
                recordCount += drain.records.count
                for record in drain.records {
                    if record.process?.pid == pid {
                        attributedCount += 1
                    }
                    if case .event = FileAccessTraceParser.parse(line: record.line, on: Date()) {
                        parsedIOCount += 1
                    }
                }
                if parsedIOCount == 0 {
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            try await controller.stopTrace(sessionID: sessionID)
            guard recordCount > 0, attributedCount > 0, parsedIOCount > 0 else {
                throw TraceHelperClientError.invalidPayload
            }
            return (recordCount, attributedCount, parsedIOCount)
        } catch {
            try? await controller.stopTrace(sessionID: sessionID)
            throw error
        }
    }
}
