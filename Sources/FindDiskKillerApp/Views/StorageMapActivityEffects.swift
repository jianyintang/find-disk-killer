import SwiftUI
import FindDiskKillerCore

/// A local light pass. It never changes layout or implies a completion percentage.
struct StorageMapLightSweep: View {
    var strength: Double = 1

    var body: some View {
        GeometryReader { proxy in
            let width = max(36, min(140, proxy.size.width * 0.55))
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: Color.primary.opacity(0.18 * strength), location: 0.25),
                    .init(color: Color.primary.opacity(strength), location: 0.52),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: width, height: proxy.size.height + width)
            .rotationEffect(.degrees(12))
            .offset(y: -width / 2)
            .phaseAnimator([false, true]) { light, moving in
                light.offset(x: moving ? proxy.size.width + width : -width)
            } animation: { moving in
                moving ? .linear(duration: 2.6) : .linear(duration: 0)
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct StorageMapTextShimmer: ViewModifier {
    let isActive: Bool

    @Environment(\.visualEffectLevel) private var level
    @Environment(\.instrumentReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.overlay {
            if isActive, !reduceMotion, level == .full {
                StorageMapLightSweep(strength: colorScheme == .dark ? 1 : 0.8)
                    .mask(content)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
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
            .animation(reduceMotion ? nil : .smooth(duration: 0.4), value: value)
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
            if paused || reduced {
                Image(systemName: paused ? "pause.circle.fill" : "waveform").accessibilityHidden(true)
            } else {
                Image(systemName: "waveform")
                    .font(.system(size: detailed ? 20 : 13, weight: .semibold))
                    .symbolEffect(.variableColor.iterative, options: .repeating.speed(1.3))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(prefix + title + (detailed && !paused ? "  ·  " + phase : ""))
                    .font(detailed ? .callout.weight(.semibold) : .caption.weight(.medium))
                if detailed && !detail.isEmpty {
                    Text(detail).font(.caption.monospacedDigit()).foregroundStyle(InstrumentInk.secondary)
                }
            }
        }.lineLimit(1).truncationMode(.tail).foregroundStyle(paused ? InstrumentInk.secondary : InstrumentInk.accent)
            .padding(.horizontal, detailed ? 13 : 7).frame(height: detailed ? 46 : 21)
            .background(InstrumentInk.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: detailed ? 10 : 6))
            .overlay(alignment: .bottom) {
                if detailed && !paused && !reduced {
                    StorageMapLightSweep(strength: 0.85).frame(height: 3).foregroundStyle(InstrumentInk.accent)
                        .padding(.horizontal, 8)
                }
            }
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
