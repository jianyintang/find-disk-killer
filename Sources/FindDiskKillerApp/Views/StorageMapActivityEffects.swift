import SwiftUI
import FindDiskKillerCore

/// The sheet moves behind the folder lip while a directory is being traversed.
/// The foreground and background remain fixed, including in reduced-motion mode.
struct ReadingFolder: View {
    @Environment(\.instrumentReduceMotion) private var reduced
    var body: some View {
        ZStack {
            InstrumentArtwork("inbox-back", width: 32, height: 32)
            let paper = InstrumentArtwork("inbox-page", width: 32, height: 32)
            if reduced {
                paper.offset(y: -2)
            } else {
                paper.phaseAnimator([false, true]) { image, lifted in
                    image.rotationEffect(.degrees(lifted ? -6 : 1)).offset(y: lifted ? -4 : 2)
                } animation: { _ in .easeInOut(duration: 1.08) }
            }
            InstrumentArtwork("inbox-front", width: 32, height: 32)
        }.accessibilityHidden(true)
    }
}

/// Both layers share the same artboard. Only the lens moves while measuring.
struct ScanArtwork: View {
    let active: Bool
    @Environment(\.instrumentReduceMotion) private var reduced

    var body: some View {
        InstrumentArtwork("search-drive", width: 56, height: 52)
            .overlay {
                let lens = InstrumentArtwork("lens", width: 56, height: 52)
                if active && !reduced {
                    lens.phaseAnimator([false, true]) { image, left in
                        image.offset(x: left ? -11 : 0, y: left ? -4 : 0)
                    } animation: { _ in .easeInOut(duration: 1.15) }
                } else {
                    lens
                }
            }.accessibilityHidden(true)
    }
}

/// Roll changed digits in place; the formatted value and units remain readable as one label.
struct StorageMapNumberText: View {
    let value: String
    let size: CGFloat
    let weight: Font.Weight
    let rounded: Bool

    @Environment(\.instrumentReduceMotion) private var reduceMotion

    init(_ value: String, size: CGFloat, weight: Font.Weight = .regular, rounded: Bool = false) {
        self.value = value
        self.size = size
        self.weight = weight
        self.rounded = rounded
    }

    var body: some View {
        Text(value)
            .font(.system(size: size, weight: weight, design: rounded ? .rounded : .default))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.64)
            .contentTransition(reduceMotion ? .identity : .numericText(countsDown: false))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: value)
    }
}


extension EnvironmentValues {
    @Entry var storageAgentTasks: AgentStorageModel?
}

/// Motion is confined to the active task, independently of the size and ordering of the results.
struct AgentScanBadge: View {
    let model: AgentStorageModel
    let provider: AgentStorageProvider
    var detailed = false
    var prefix = ""
    @Environment(\.instrumentReduceMotion) private var reduced
    private var paused: Bool { model.pausedProviders.contains(provider) }
    private var title: String { paused ? L10n.text("已暂停") : L10n.text("正在分析聊天") }

    var body: some View {
        let progress = model.progressByProvider[provider]
        let phase = progress.map(StorageSourceActivityPresentation.agentPhaseTitle) ?? L10n.text("正在定位数据位置")
        let detail = progress.map(StorageSourceActivityPresentation.agentWorkDetail) ?? ""
        HStack(spacing: detailed ? 10 : 5) {
            if paused {
                InstrumentGlyph.pause.icon(detailed ? 18 : 13).accessibilityHidden(true)
            } else {
                let size: CGFloat = detailed ? 28 : 17
                let chat = InstrumentGlyph.conversations.illustration(size)
                if reduced || !detailed {
                    chat
                } else {
                    chat.phaseAnimator([false, true]) { image, lifted in
                        image.offset(y: lifted ? -1.5 : 1)
                    } animation: { _ in .easeInOut(duration: 1.05) }
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(prefix + title + (detailed && !paused ? "  ·  " + phase : ""))
                    .font(detailed ? .callout.weight(.semibold) : .caption.weight(.medium))
                if detailed && !detail.isEmpty {
                    Text(detail).font(.caption.monospacedDigit()).foregroundStyle(InstrumentInk.secondary)
                }
            }
        }.lineLimit(1).truncationMode(.tail).foregroundStyle(paused ? InstrumentInk.secondary : InstrumentInk.strong)
            .padding(.horizontal, detailed ? 12 : 0).frame(height: detailed ? 46 : 21)
            .background(detailed ? InstrumentInk.alloy : Color.clear, in: RoundedRectangle(cornerRadius: 10))
            .animation(reduced ? nil : .easeInOut(duration: 0.15), value: paused)
            .help([provider.displayName, title, phase, detail].joined(separator: " · "))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("chat-progress-" + provider.rawValue)
    }
}

struct AgentTaskStatus<Fallback: View>: View {
    let source: StorageSourceID?
    @ViewBuilder let fallback: () -> Fallback
    @Environment(\.storageAgentTasks) private var tasks

    var body: some View {
        if let tasks, let provider = source?.agentStorageProvider, tasks.isRunningDetail(provider) {
            AgentScanBadge(model: tasks, provider: provider)
        } else if let tasks, let provider = source?.agentStorageProvider,
                  let error = tasks.refreshErrorsByProvider[provider] {
            Label(L10n.text("无法完成 AI 空间分析"), systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(InstrumentInk.caution).help(error).lineLimit(1)
        } else if let tasks, let provider = source?.agentStorageProvider, tasks.stoppedProviders.contains(provider) {
            Text(L10n.text("扫描已停止")).font(.caption).foregroundStyle(.secondary)
        } else { fallback() }
    }
}


struct AgentTaskPauseButton: View {
    let model: AgentStorageModel
    let provider: AgentStorageProvider
    private var paused: Bool { model.pausedProviders.contains(provider) }
    private var label: String { L10n.text(paused ? "继续分析" : "暂停分析") }
    var body: some View {
        Button { model.setPaused(!paused, for: provider) } label: {
            (paused ? InstrumentGlyph.play : .pause).icon(15)
        }.buttonStyle(AppIconButtonStyle(size: 26, isFramed: false, tint: InstrumentInk.accent))
            .accessibilityLabel(label + " · " + provider.displayName).help(label)
            .accessibilityIdentifier("map-chat-pause-" + provider.rawValue)
    }
}

struct MapAgentControls: View {
    let tasks: AgentStorageModel
    @State private var showing = false
    var body: some View {
        let providers = tasks.runningProviders
        if let first = providers.first {
            if providers.count == 1 {
                HStack(spacing: 3) {
                    AgentScanBadge(model: tasks, provider: first, prefix: first.displayName + " · ")
                    AgentTaskPauseButton(model: tasks, provider: first)
                }
            } else {
                let active = providers.count { !tasks.pausedProviders.contains($0) }
                let prefix = active == 1 ? first.displayName : L10n.format("%d 个应用", active > 0 ? active : providers.count)
                Button { showing.toggle() } label: {
                    HStack(spacing: 3) {
                        AgentScanBadge(model: tasks, provider: first, prefix: prefix + " · ")
                        Image(systemName: "chevron.down").imageScale(.small)
                    }
                }.buttonStyle(.plain).accessibilityIdentifier("map-chat-tasks")
                    .popover(isPresented: $showing) {
                        VStack(spacing: 10) {
                            ForEach(AgentStorageProvider.conversationProviders.filter { tasks.isRunningDetail($0) }) { provider in
                                HStack {
                                    AgentScanBadge(model: tasks, provider: provider, prefix: provider.displayName + " · ")
                                    Spacer()
                                    if !tasks.isScanning { AgentTaskPauseButton(model: tasks, provider: provider) }
                                }
                            }
                            if tasks.isScanning {
                                Button(L10n.text(tasks.pausedProviders.isEmpty ? "暂停分析" : "继续分析")) {
                                    tasks.setPaused(tasks.pausedProviders.isEmpty, for: first)
                                }
                            }
                        }.padding(14).frame(width: 290)
                    }
            }
        }
    }
}
