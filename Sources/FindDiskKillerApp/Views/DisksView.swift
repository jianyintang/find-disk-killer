import AppKit
import FindDiskKillerCore
import SwiftUI

struct DiskTopology {
    let sorted: [DiskActivity]
    private let devices: [String: DiskActivity]
    private let names: [String: [String]]

    init(disks: [DiskActivity], volumes: [VolumeInfo]) {
        var first: [String: Int] = [:]
        var names: [String: [String]] = [:]
        for (index, volume) in volumes.enumerated() {
            for id in Set(volume.physicalDiskBSDNames) {
                if first[id] == nil { first[id] = index }
                names[id, default: []].append(volume.name)
            }
        }
        self.names = names
        devices = Dictionary(disks.filter(\.isPhysical).map { ($0.bsdName, $0) }, uniquingKeysWith: { first, _ in first })
        sorted = disks.sorted { lhs, rhs in
            let a = first[lhs.bsdName] ?? Int.max, b = first[rhs.bsdName] ?? Int.max
            if a != b { return a < b }
            if lhs.isPhysical != rhs.isPhysical { return lhs.isPhysical }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.bsdName < rhs.bsdName : order == .orderedAscending
        }
    }
    func physicalDisks(for volume: VolumeInfo) -> [DiskActivity] { volume.physicalDiskBSDNames.compactMap { devices[$0] } }
    func sharesPhysicalDevice(_ volume: VolumeInfo) -> Bool { volume.physicalDiskBSDNames.contains { (names[$0]?.count ?? 0) > 1 } }
    func volumeNames(for disk: DiskActivity) -> [String] { names[disk.bsdName] ?? [] }
}

struct DisksView: View {
    let store: MonitorStore
    @State private var showHardwareDetails = true
    @State private var selectedMode: DiskPageMode = .activity
    @State private var selectedHealthDisk: String?
    @Environment(DiskTraceCoordinator.self) private var diskTrace
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            InstrumentPageHeader("磁盘") {
                HStack(spacing: InstrumentDesign.Spacing.related) {
                    GlassSegmentedControl(
                        "磁盘视图",
                        selection: $selectedMode
                    ) {
                        ForEach(DiskPageMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .frame(width: 260)

                    if selectedMode == .health {
                        Button(action: refreshHealth) {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(AppIconButtonStyle(size: 30))
                        .help(L10n.text("重新读取健康数据"))
                        .accessibilityLabel(L10n.text("重新读取健康数据"))
                        .disabled(healthRefreshInProgress)
                    }
                }
            }

            switch selectedMode {
            case .activity:
                activityContent
            case .health:
                healthContent
            }
        }
        .task(id: healthDevices) {
            if selectedHealthDisk == nil {
                selectedHealthDisk = healthDeviceNames.first
            }
            await store.diskHealth.refresh(devices: healthDevices)
        }
        .background(InstrumentCanvas())
    }

    private var activityContent: some View {
        let topology = topology
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 16) {
                    MetricValue(
                        title: "读取 · 最近 5 秒",
                        value: store.isDiskAvailable
                            ? ByteRateFormatter.rate(store.currentReadRate)
                            : "采样缺口",
                        symbol: "eye",
                        color: InstrumentDesign.ColorRole.diskRead
                    )
                    Divider().frame(height: 38)
                    MetricValue(
                        title: "写入 · 最近 5 秒",
                        value: store.isDiskAvailable
                            ? ByteRateFormatter.rate(store.currentWriteRate)
                            : "采样缺口",
                        symbol: "pencil.line",
                        color: InstrumentDesign.ColorRole.diskWrite
                    )
                    Divider().frame(height: 38)
                    MetricValue(
                        title: "已挂载卷",
                        value: L10n.number(store.volumes.count),
                        symbol: "externaldrive.connected.to.line.below",
                        color: .blue
                    )
                }
                .glassSurface(padding: 16)

                VStack(alignment: .leading, spacing: 10) {
                    SectionHeading("物理设备总吞吐", subtitle: "虚拟磁盘不计入总量")
                    LiveDiskWindow(points: store.points, key: .init(sample: store.sampleRevision, range: store.selectedRange)) { window in
                        if let window {
                            MonitorChart(window: window, height: 220, warningThreshold: MonitorStore.elevatedDeviceWriteRate).equatable()
                        } else {
                            RoundedRectangle(cornerRadius: 8).fill(.secondary.opacity(0.08)).frame(height: 220)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .glassSurface(padding: 16)

                VStack(alignment: .leading, spacing: 8) {
                    SectionHeading("已挂载卷", subtitle: "卷名直接对应底层设备的实时吞吐")
                    ForEach(store.volumes) { volume in
                        VolumeRow(
                            volume: volume,
                            disks: topology.physicalDisks(for: volume),
                            sharesDevice: topology.sharesPhysicalDevice(volume),
                            traceIsRunning: diskTrace.active != nil,
                            traceCurrentTarget: diskTrace.active?.launch?.volume?.id == volume.id,
                            activeTraceName: diskTrace.active?.name,
                            onTraceAccessSource: {
                                openReport(DiskTraceLaunch(volume: volume, diskID: nil,
                                    diskBSDName: nil, name: volume.name, volumes: store.volumes))
                            }
                        )
                        Divider()
                    }
                }
                .glassSurface(padding: 16)

                reportSessions

                VStack(alignment: .leading, spacing: 10) {
                    SectionHeading("追踪物理磁盘", subtitle: "分析此设备上的所有已映射卷")
                    ForEach(topology.sorted.filter(\.isPhysical)) { disk in
                        HStack {
                            Label(disk.name, systemImage: "internaldrive")
                            Text(disk.bsdName).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button(L10n.text("追踪磁盘")) {
                                openReport(DiskTraceLaunch(volume: nil, diskID: disk.id,
                                    diskBSDName: disk.bsdName, name: disk.name, volumes: store.volumes))
                            }
                            .disabled(diskTrace.active != nil && diskTrace.active?.launch?.diskID != disk.id)
                            .help(diskTrace.active.map { L10n.format("正在追踪 %@，请先结束当前追踪。", $0.name) } ?? L10n.text("追踪此物理磁盘的已挂载卷"))
                        }.padding(.vertical, 6)
                    }
                }.glassSurface(padding: 16)

                DisclosureGroup(isExpanded: $showHardwareDetails) {
                    VStack(spacing: 0) {
                        ForEach(topology.sorted) { disk in
                            DiskRow(disk: disk, volumeNames: topology.volumeNames(for: disk))
                            Divider()
                        }
                    }
                    .padding(.top, 8)
                } label: {
                    Text(L10n.text("硬件诊断"))
                        .font(.headline)
                }
                .help(L10n.text("显示底层 IOKit 设备节点"))
                .glassSurface(padding: 16)
            }
            .padding(InstrumentDesign.Spacing.page)
        }
    }

    private func openReport(_ launch: DiskTraceLaunch) {
        let session = diskTrace.create(launch)
        openWindow(id: "disk-trace-report", value: session.id)
    }

    private var reportSessions: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.text("本次追踪报告")).font(.headline)
                Spacer()
                Button(L10n.text("打开已保存报告")) {
                    Task {
                        if let session = await diskTrace.importReport() {
                            openWindow(id: "disk-trace-report", value: session.id)
                        }
                    }
                }
            }
            ForEach(diskTrace.sessions) { session in
                HStack(spacing: 12) {
                    Image(systemName: session.isActive ? "record.circle" : "doc.text")
                        .foregroundStyle(session.isActive ? .blue : .secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(session.name).font(.callout.weight(.medium))
                        Text(session.localizedState).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L10n.text("查看报告")) { openWindow(id: "disk-trace-report", value: session.id) }
                    if !session.isActive {
                        Button(role: .destructive) { Task { await diskTrace.remove(session) } } label: {
                            Image(systemName: "trash")
                        }.help(L10n.text("删除本次临时报告"))
                    }
                }
            }
            if let error = diskTrace.error { Text(error).font(.caption).foregroundStyle(.orange) }
            Text(L10n.text("报告仅保留在本次应用会话中，保存后可在以后重新打开。"))
                .font(.caption).foregroundStyle(.secondary)
        }.glassSurface(padding: 16)
    }

    @ViewBuilder
    private var healthContent: some View {
        if physicalHealthDisks.isEmpty {
            if let selectedHealthDisk,
               let snapshot = store.diskHealth.state(for: selectedHealthDisk).snapshot {
                DiskHealthDetail(
                    diskName: snapshot.model,
                    bsdName: selectedHealthDisk,
                    volumeNames: [],
                    state: store.diskHealth.state(for: selectedHealthDisk)
                )
            } else {
                ContentUnavailableView(
                    L10n.text("没有可读取的物理磁盘"),
                    systemImage: "internaldrive",
                    description: Text(L10n.text("实时吞吐与已挂载卷仍然可以正常使用。"))
                )
            }
        } else {
            HSplitView {
                VStack(spacing: 0) {
                    HStack {
                        Text(L10n.text("物理设备"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(L10n.number(physicalHealthDisks.count))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 38)
                    Divider()

                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(physicalHealthDisks) { disk in
                                Button {
                                    selectedHealthDisk = disk.bsdName
                                } label: {
                                    DiskHealthDeviceRow(
                                        disk: disk,
                                        volumeNames: topology.volumeNames(for: disk),
                                        state: store.diskHealth.state(for: disk.bsdName),
                                        isSelected: selectedHealthDisk == disk.bsdName
                                    )
                                }
                                .buttonStyle(.plain)
                                Divider().padding(.leading, 52)
                            }
                        }
                    }
                }
                .frame(minWidth: 200, idealWidth: 240, maxWidth: 300)
                .glassSurface(padding: 0)

                if let selectedHealthDisk,
                   let disk = physicalHealthDisks.first(where: {
                       $0.bsdName == selectedHealthDisk
                   }) {
                    DiskHealthDetail(
                        diskName: disk.name,
                        bsdName: disk.bsdName,
                        volumeNames: topology.volumeNames(for: disk),
                        state: store.diskHealth.state(for: selectedHealthDisk)
                    )
                    .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                    .glassSurface(padding: 0)
                } else if let selectedHealthDisk,
                          let snapshot = store.diskHealth.state(for: selectedHealthDisk).snapshot {
                    DiskHealthDetail(
                        diskName: snapshot.model,
                        bsdName: selectedHealthDisk,
                        volumeNames: [],
                        state: store.diskHealth.state(for: selectedHealthDisk)
                    )
                    .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                    .glassSurface(padding: 0)
                } else {
                    ContentUnavailableView(
                        L10n.text("选择物理磁盘"),
                        systemImage: "internaldrive"
                    )
                }
            }
        }
    }

    private var physicalHealthDisks: [DiskActivity] {
        topology.sorted.filter(\.isPhysical)
    }

    private var healthDeviceNames: [String] {
        physicalHealthDisks.map(\.bsdName).filter { !$0.isEmpty }
    }

    private var healthDevices: [DiskHealthDeviceReference] {
        physicalHealthDisks.compactMap { disk in
            guard !disk.bsdName.isEmpty else { return nil }
            return DiskHealthDeviceReference(
                bsdName: disk.bsdName,
                registryID: disk.id
            )
        }
    }

    private var healthRefreshInProgress: Bool {
        healthDeviceNames.contains { name in
            if case .loading = store.diskHealth.state(for: name) { return true }
            return false
        }
    }

    private func refreshHealth() {
        Task {
            await store.diskHealth.refresh(devices: healthDevices, force: true)
        }
    }

    private var topology: DiskTopology { DiskTopology(disks: store.disks, volumes: store.volumes) }

    private var allProcessSessions: [ProcessSession] {
        store.processes.flatMap(\.sessions)
    }

    private var processSessionTopology: String {
        allProcessSessions
            .map { "\($0.pid):\($0.startAbstime)" }
            .sorted()
            .joined(separator: "|")
    }
}

private enum DiskPageMode: String, CaseIterable, Identifiable {
    case activity
    case health

    var id: String { rawValue }
    var title: String {
        switch self {
        case .activity: L10n.text("实时活动")
        case .health: L10n.text("磁盘健康")
        }
    }
}

private struct DiskHealthDeviceRow: View {
    let disk: DiskActivity
    let volumeNames: [String]
    let state: DiskHealthState
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "internaldrive")
                .font(.title3)
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(disk.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(volumeNames.isEmpty ? disk.bsdName : volumeNames.joined(separator: L10n.text("、")))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            statusAccessory
        }
        .padding(.horizontal, 12)
        .frame(height: 64)
        .background(isSelected ? Color.accentColor.opacity(0.1) : .clear)
        .overlay(alignment: .leading) {
            if isSelected {
                Rectangle().fill(Color.accentColor).frame(width: 3)
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var statusAccessory: some View {
        switch state {
        case .idle, .loading:
            ProgressView().controlSize(.small)
        case .available(let snapshot):
            Image(systemName: statusSymbol(snapshot.assessment))
                .foregroundStyle(statusColor(snapshot.assessment))
        case .unsupported:
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.orange)
        case .disconnected:
            Image(systemName: "externaldrive.badge.xmark")
                .foregroundStyle(.secondary)
        }
    }

    private func statusSymbol(_ assessment: DiskHealthAssessment) -> String {
        switch assessment {
        case .criticalSMART, .criticalDeviceWarning, .temperatureWarning:
            "xmark.octagon.fill"
        case .spareBelowThreshold, .mediaErrors:
            "exclamationmark.triangle.fill"
        case .verified:
            "checkmark.circle.fill"
        case .partial:
            "info.circle"
        }
    }

    private func statusColor(_ assessment: DiskHealthAssessment) -> Color {
        switch assessment {
        case .criticalSMART, .criticalDeviceWarning, .temperatureWarning: .red
        case .spareBelowThreshold, .mediaErrors: .orange
        case .verified: .secondary
        case .partial: .secondary
        }
    }
}

private struct DiskHealthDetail: View {
    let diskName: String
    let bsdName: String
    let volumeNames: [String]
    let state: DiskHealthState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                Divider()
                stateContent
            }
            .padding(24)
            .frame(maxWidth: 880, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "internaldrive.fill")
                .font(.system(size: 26))
                .foregroundStyle(.secondary)
                .frame(width: 42, height: 42)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 3) {
                Text(state.snapshot?.model ?? diskName)
                    .font(.title2.weight(.semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.82)
                Text(volumeNames.isEmpty
                    ? bsdName
                    : L10n.format("物理设备 %@ · %@", bsdName, volumeNames.joined(separator: L10n.text("、"))))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var stateContent: some View {
        switch state {
        case .idle:
            healthLoading(previous: nil)
        case .loading(let previous):
            healthLoading(previous: previous)
        case .available(let snapshot):
            healthValues(snapshot, stale: false)
        case .unsupported(let snapshot):
            VStack(alignment: .leading, spacing: 10) {
                Label(L10n.text("当前连接未提供详细健康数据"), systemImage: "info.circle")
                    .font(.headline)
                Text(L10n.text("实时吞吐和容量监控仍然可用，不需要反复授权。"))
                    .foregroundStyle(.secondary)
                healthSource(snapshot)
            }
        case .failed(let previous):
            if let previous {
                VStack(alignment: .leading, spacing: 14) {
                    Label(L10n.text("本次读取失败，正在显示上次结果"), systemImage: "clock.badge.exclamationmark")
                        .foregroundStyle(.orange)
                    healthValues(previous, stale: true)
                }
            } else {
                healthFailure(L10n.text("无法读取这块磁盘的健康数据"))
            }
        case .disconnected(let previous):
            if let previous {
                VStack(alignment: .leading, spacing: 14) {
                    Label(L10n.text("设备已断开，以下是上次结果"), systemImage: "externaldrive.badge.xmark")
                        .foregroundStyle(.secondary)
                    healthValues(previous, stale: true)
                }
            } else {
                healthFailure(L10n.text("设备已断开"))
            }
        }
    }

    private func healthLoading(previous: DiskHealthSnapshot?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(L10n.text("正在读取设备健康数据…"))
            }
            if let previous {
                healthValues(previous, stale: true)
            } else {
                VStack(spacing: 10) {
                    ForEach(0..<4, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(0.08))
                            .frame(height: 24)
                    }
                }
                .frame(maxWidth: 560)
            }
        }
    }

    private func healthValues(_ snapshot: DiskHealthSnapshot, stale: Bool) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HealthConclusionBand(
                title: healthConclusion(snapshot),
                symbol: healthConclusionSymbol(snapshot),
                color: healthConclusionColor(snapshot),
                staleText: stale
                    ? L10n.format(
                        "上次读取于 %@",
                        L10n.date(snapshot.sampledAt, date: .abbreviated, time: .standard)
                    )
                    : nil
            )

            let metrics = headlineMetrics(snapshot, stale: stale)
            if !metrics.isEmpty {
                LazyVGrid(
                    columns: [
                        GridItem(
                            .adaptive(minimum: 140, maximum: 220),
                            spacing: 16,
                            alignment: .leading
                        )
                    ],
                    alignment: .leading,
                    spacing: 14
                ) {
                    ForEach(metrics) { metric in
                        HealthHeadlineMetric(item: metric)
                            .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
                    }
                }
            }

            Divider()

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 28) {
                    deviceInformation(snapshot)
                    Divider()
                    reliabilityInformation(snapshot)
                }
                VStack(alignment: .leading, spacing: 24) {
                    deviceInformation(snapshot)
                    Divider()
                    reliabilityInformation(snapshot)
                }
            }

            healthSource(snapshot)
        }
    }

    private func deviceInformation(_ snapshot: DiskHealthSnapshot) -> some View {
        HealthDetailSection(
            title: "设备信息",
            symbol: "internaldrive",
            items: deviceDetails(snapshot)
        )
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func reliabilityInformation(_ snapshot: DiskHealthSnapshot) -> some View {
        HealthDetailSection(
            title: "运行与可靠性",
            symbol: "waveform.path.ecg",
            items: reliabilityDetails(snapshot)
        )
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func headlineMetrics(
        _ snapshot: DiskHealthSnapshot,
        stale: Bool
    ) -> [HealthDisplayItem] {
        var items: [HealthDisplayItem] = []
        if let bytes = snapshot.hostBytesWritten {
            items.append(.init(
                title: L10n.text("累计主机写入"),
                value: ByteRateFormatter.approximateBytes(bytes),
                symbol: "pencil.line",
                color: InstrumentDesign.ColorRole.diskWrite
            ))
        }
        if let used = snapshot.percentageUsed {
            items.append(.init(
                title: L10n.text("设备报告寿命消耗"),
                value: used == 0 ? L10n.text("低于 1%") : L10n.format("约 %d%%", Int(used)),
                symbol: "gauge.with.dots.needle.50percent",
                color: .teal
            ))
        }
        if let temperature = snapshot.temperatureCelsius {
            items.append(.init(
                title: L10n.text(stale ? "上次温度" : "当前温度"),
                value: "\(L10n.decimal(temperature, fractionDigits: 0))°C",
                symbol: "thermometer.medium",
                color: .blue
            ))
        }
        if let errors = snapshot.mediaErrors {
            let hasErrors = errors.high > 0 || errors.low > 0
            items.append(.init(
                title: L10n.text("介质错误"),
                value: counterText(errors),
                symbol: hasErrors ? "exclamationmark.triangle.fill" : "checkmark",
                color: hasErrors ? .red : .secondary
            ))
        }
        return Array(items.prefix(4))
    }

    private func deviceDetails(_ snapshot: DiskHealthSnapshot) -> [HealthDisplayItem] {
        var items: [HealthDisplayItem] = []
        if let connection = connectionText(snapshot) {
            items.append(.plain(title: L10n.text("连接方式"), value: connection))
        }
        if let capacity = snapshot.capacity {
            items.append(.plain(title: L10n.text("容量"), value: ByteRateFormatter.bytes(capacity)))
        }
        if let bytes = snapshot.hostBytesRead {
            items.append(.plain(
                title: L10n.text("累计主机读取"),
                value: ByteRateFormatter.approximateBytes(bytes)
            ))
        }
        if let hours = snapshot.powerOnHours {
            items.append(.plain(
                title: L10n.text("通电时间"),
                value: L10n.format("%@ 小时", counterText(hours))
            ))
        }
        if let cycles = snapshot.powerCycles {
            items.append(.plain(title: L10n.text("通电次数"), value: counterText(cycles)))
        }
        return items
    }

    private func reliabilityDetails(_ snapshot: DiskHealthSnapshot) -> [HealthDisplayItem] {
        var items: [HealthDisplayItem] = []
        if let spare = snapshot.availableSpare {
            let value = if let threshold = snapshot.availableSpareThreshold {
                L10n.format("%d%% · 阈值 %d%%", Int(spare), Int(threshold))
            } else {
                "\(spare)%"
            }
            items.append(.plain(
                title: L10n.text("可用备用空间"),
                value: value
            ))
        }
        if let errors = snapshot.mediaErrors {
            items.append(.plain(title: L10n.text("介质错误"), value: counterText(errors)))
        }
        if let entries = snapshot.errorLogEntries {
            items.append(.plain(title: L10n.text("错误日志记录"), value: counterText(entries)))
        }
        if let shutdowns = snapshot.unsafeShutdowns {
            items.append(.plain(title: L10n.text("异常断电"), value: counterText(shutdowns)))
        }
        return items
    }

    private func connectionText(_ snapshot: DiskHealthSnapshot) -> String? {
        switch snapshot.connectionKind {
        case .externalNVMe:
            L10n.text("外接 NVMe（雷电/USB4）")
        case .nvme:
            "NVMe"
        case .reported:
            snapshot.connection
        case .unavailable:
            nil
        }
    }

    private func healthSource(_ snapshot: DiskHealthSnapshot) -> some View {
        Text(L10n.format(
            "来源：%@ · %@",
            snapshot.source,
            L10n.date(snapshot.sampledAt, date: .abbreviated, time: .standard)
        ))
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func healthFailure(_ text: String) -> some View {
        ContentUnavailableView(
            text,
            systemImage: "exclamationmark.triangle",
            description: Text(L10n.text("实时吞吐与容量监控不受影响。"))
        )
    }

    private func healthConclusion(_ snapshot: DiskHealthSnapshot) -> String {
        switch snapshot.assessment {
        case .criticalSMART: return L10n.text("设备报告 SMART 异常")
        case .criticalDeviceWarning: return L10n.text("设备报告关键健康警告")
        case .temperatureWarning: return L10n.text("设备报告温度警告")
        case .spareBelowThreshold: return L10n.text("备用空间低于设备阈值")
        case .mediaErrors: return L10n.text("设备报告了介质错误")
        case .verified: return L10n.text("设备未报告 SMART 故障")
        case .partial: return L10n.text("设备提供了部分健康数据")
        }
    }

    private func healthConclusionSymbol(_ snapshot: DiskHealthSnapshot) -> String {
        switch healthSeverity(snapshot) {
        case .critical: "xmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .normal: "checkmark.circle"
        case .partial: "info.circle"
        }
    }

    private func healthConclusionColor(_ snapshot: DiskHealthSnapshot) -> Color {
        switch healthSeverity(snapshot) {
        case .critical: .red
        case .warning: .orange
        case .normal: .primary
        case .partial: .secondary
        }
    }

    private func healthSeverity(_ snapshot: DiskHealthSnapshot) -> HealthSeverity {
        switch snapshot.assessment {
        case .criticalSMART, .criticalDeviceWarning, .temperatureWarning: .critical
        case .spareBelowThreshold, .mediaErrors: .warning
        case .verified: .normal
        case .partial: .partial
        }
    }

    private func counterText(_ value: UInt128Value) -> String {
        if value.high == 0 { return L10n.number(value.low) }
        return L10n.decimal(value.approximateDouble, fractionDigits: 0)
    }
}

private struct HealthDisplayItem: Identifiable {
    let title: String
    let value: String
    let symbol: String
    let color: Color

    var id: String { title }

    static func plain(title: String, value: String) -> Self {
        Self(title: title, value: value, symbol: "circle.fill", color: .secondary)
    }
}

private struct HealthConclusionBand: View {
    let title: String
    let symbol: String
    let color: Color
    let staleText: String?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(color)
                .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                if let staleText {
                    Text(staleText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(color.opacity(0.055))
        .overlay(alignment: .leading) {
            Rectangle().fill(color).frame(width: 3)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct HealthHeadlineMetric: View {
    let item: HealthDisplayItem

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(item.color)
                .frame(width: 30, height: 30)
                .background(item.color.opacity(0.11), in: RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.value)
                    .font(.system(.body, design: .rounded, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                Text(item.title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct HealthDetailSection: View {
    let title: String
    let symbol: String
    let items: [HealthDisplayItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(L10n.text(title), systemImage: symbol)
                .font(.headline)
            if items.isEmpty {
                Text(L10n.text("不可用"))
                    .foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 12) {
                    ForEach(items) { item in
                        GridRow {
                            Text(item.title)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 100, alignment: .leading)
                            Text(item.value)
                                .font(.body.weight(.medium))
                                .monospacedDigit()
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }
}

private enum HealthSeverity {
    case critical
    case warning
    case normal
    case partial
}

private struct DiskRow: View {
    let disk: DiskActivity
    let volumeNames: [String]

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "internaldrive")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(disk.name)
                    .font(.body.weight(.medium))
                Text(deviceSubtitle)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            rateBlock(
                L10n.text("读取"),
                disk.readBytesPerSecond,
                color: InstrumentDesign.ColorRole.diskRead
            )
            rateBlock(
                L10n.text("写入"),
                disk.writeBytesPerSecond,
                color: InstrumentDesign.ColorRole.diskWrite
            )
            VStack(alignment: .trailing, spacing: 2) {
                Text(L10n.format(
                    "%d 次/秒",
                    Int(disk.readOperationsPerSecond + disk.writeOperationsPerSecond)
                ))
                    .monospacedDigit()
                Text(L10n.text("设备操作"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 90, alignment: .trailing)
        }
        .padding(.vertical, 7)
    }

    private var deviceSubtitle: String {
        let kind = L10n.text(disk.isPhysical ? "物理设备" : "虚拟设备")
        guard !volumeNames.isEmpty else {
            return L10n.format("%@ · %@ · 未挂载", kind, disk.bsdName)
        }
        return L10n.format(
            "%@ · %@ · %@",
            kind,
            disk.bsdName,
            volumeNames.joined(separator: L10n.text("、"))
        )
    }

    private func rateBlock(_ title: String, _ value: Double, color: Color) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(ByteRateFormatter.rate(value))
                .font(.system(.body, design: .monospaced, weight: .medium))
                .foregroundStyle(color)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(width: 110, alignment: .trailing)
    }
}

private struct VolumeRow: View {
    let volume: VolumeInfo
    let disks: [DiskActivity]
    let sharesDevice: Bool
    let traceIsRunning: Bool
    let traceCurrentTarget: Bool
    let activeTraceName: String?
    let onTraceAccessSource: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: volume.isRemovable ? "externaldrive" : "internaldrive")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(volume.name)
                    .font(.body.weight(.medium))
                Text(volumeSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer()
            Button(action: onTraceAccessSource) {
                Image(systemName: "scope")
            }
            .buttonStyle(AppIconButtonStyle(size: 30, isFramed: false))
            .contentShape(Rectangle())
            .help(activeTraceName.map { L10n.format("正在追踪 %@，请先结束当前追踪。",$0) } ?? L10n.text("追踪访问来源"))
            .accessibilityLabel(L10n.text("追踪访问来源"))
            .disabled(!volume.isLocal || (traceIsRunning && !traceCurrentTarget))
            if !volume.isLocal {
                EvidenceLabel(text: "网络卷", symbol: "network")
            } else if disks.isEmpty {
                Text(L10n.text("吞吐暂不可用"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                rateBlock(
                    L10n.text("读取"),
                    readRate,
                    color: InstrumentDesign.ColorRole.diskRead
                )
                rateBlock(
                    L10n.text("写入"),
                    writeRate,
                    color: InstrumentDesign.ColorRole.diskWrite
                )
            }
            VStack(alignment: .trailing, spacing: 4) {
                Text("\(ByteRateFormatter.bytes(UInt64(max(0, volume.totalCapacity - volume.availableCapacity)))) / \(ByteRateFormatter.bytes(UInt64(max(0, volume.totalCapacity))))")
                    .font(.caption.monospaced())
                ProgressView(value: volume.usedFraction)
                    .frame(width: 150)
                    .tint(
                        volume.usedFraction > 0.9
                            ? InstrumentDesign.ColorRole.warning
                            : InstrumentDesign.ColorRole.cpu.opacity(0.78)
                    )
            }
        }
        .padding(.vertical, 7)
    }

    private var readRate: Double {
        disks.reduce(0) { $0 + $1.readBytesPerSecond }
    }

    private var writeRate: Double {
        disks.reduce(0) { $0 + $1.writeBytesPerSecond }
    }

    private var volumeSubtitle: String {
        guard !disks.isEmpty else { return volume.mountPath }
        let deviceNames = disks.map(\.name).joined(separator: " + ")
        let qualifier = sharesDevice ? L10n.text(" · 与其他卷共享设备吞吐") : ""
        return L10n.format("%@ · %@%@", volume.mountPath, deviceNames, qualifier)
    }

    private func rateBlock(_ title: String, _ value: Double, color: Color) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(ByteRateFormatter.rate(value))
                .font(.system(.body, design: .monospaced, weight: .medium))
                .foregroundStyle(color)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(width: 102, alignment: .trailing)
    }

}
