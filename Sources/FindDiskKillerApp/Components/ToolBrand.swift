import AppKit
import FindDiskKillerCore
import ImageIO
import SwiftUI

/// Identity comes from an existing provider, verified project tool or known application container.
/// No display name matching and no changes to attribution or cleanup eligibility.
enum ToolBrand: String, CaseIterable, Sendable {
    case codex = "codex-openai"
    case claude = "claude-code"
    case openCode = "opencode"
    case antigravity = "google-antigravity"
    case gemini = "gemini-cli"
    case pi, ollama
    case lmStudio = "lm-studio"
    case huggingFace = "hugging-face"
    case chrome, safari, go, npm, pnpm, bun, python, gradle, flutter, cocoapods, homebrew, rust, xcode, cursor
    case androidStudio = "android-studio"
    case vscode = "visual-studio-code"
    case docker, podman, swift, yarn, jetbrains, orbstack, colima
    case maven = "apache-maven"
    case edge = "microsoft-edge"
    case firefox = "firefox-browser"
    case brave = "brave-browser"
    case git, javascript, nuxt, cmake, turborepo, playwright, uv, qq, wechat
    case node = "nodedotjs"
    case next = "nextdotjs"

    static func provider(_ provider: AgentStorageProvider) -> Self {
        switch provider {
        case .codex: .codex
        case .claude: .claude
        case .openCode: .openCode
        case .antigravity: .antigravity
        case .gemini: .gemini
        case .pi: .pi
        case .ollama: .ollama
        case .lmStudio: .lmStudio
        case .huggingFace: .huggingFace
        }
    }

    static func source(_ source: StorageSourceID) -> Self? {
        if let agent = AgentStorageProvider(rawValue: source.rawValue) { return provider(agent) }
        switch source {
        case .chrome: return .chrome
        case .go: return .go
        case .npm: return .npm
        case .pnpm: return .pnpm
        case .bun: return .bun
        case .pip, .pythonEnvs: return .python
        case .gradle: return .gradle
        case .androidSDK: return .androidStudio
        case .flutter: return .flutter
        case .cocoaPods: return .cocoapods
        case .homebrew: return .homebrew
        case .rust: return .rust
        case .xcode: return .xcode
        case .vscode: return .vscode
        case .cursor: return .cursor
        case .docker: return .docker
        case .podman: return .podman
        case .swiftPM: return .swift
        case .yarn: return .yarn
        case .maven: return .maven
        case .jetBrains: return .jetbrains
        case .orbStack: return .orbstack
        case .colima: return .colima
        case .safari: return .safari
        case .edge: return .edge
        case .firefox: return .firefox
        case .brave: return .brave
        case .workspace: return .git
        default: return nil
        }
    }

    static func cache(_ purpose: StorageCoveragePurpose?) -> Self? {
        switch purpose {
        case .goBuild, .goModules: .go
        case .cargoRegistry, .cargoOutput: .rust
        case .npmStore: .npm
        case .packageStore: .pnpm
        case .uvStore: .uv
        case .playwrightBrowsers: .playwright
        default: nil
        }
    }

    static func applicationDataIdentifier(_ item: StorageDirectoryItem, home: String) -> String? {
        guard !item.isFile, item.tool == nil else { return nil }
        let path = item.path as NSString
        guard path.deletingLastPathComponent == item.root,
              item.coveragePurpose == .appSupport || ["/Library/Application Support", "/Library/Containers",
                "/Library/Caches", "/Library/Logs"].contains(where: { item.root == home + $0 }) else { return nil }
        let identifier = path.lastPathComponent
        guard identifier.contains("."), identifier.utf8.count < 256,
              identifier.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                                            || $0 == 45 || $0 == 46 }) else { return nil }
        return identifier
    }

    static func application(_ identifier: String) -> Self? {
        switch identifier {
        case "com.tencent.xinWeChat": .wechat
        case "com.tencent.qq": .qq
        case "com.google.Chrome": .chrome
        case "com.microsoft.edgemac": .edge
        case "com.brave.Browser": .brave
        case "org.mozilla.firefox": .firefox
        case "com.microsoft.VSCode": .vscode
        case "com.todesktop.230313mzl4w4u92": .cursor
        case "com.google.android.studio": .androidStudio
        case "com.docker.docker": .docker
        case "com.redhat.PodmanDesktop": .podman
        case "ai.opencode.desktop": .openCode
        case "com.openai.codex": .codex
        case "com.anthropic.claudefordesktop": .claude
        case "com.orbstack.OrbStack": .orbstack
        case "com.electron.ollama": .ollama
        default: nil
        }
    }

    func resource(dark: Bool) -> String {
        switch self {
        case .turborepo, .pnpm: dark ? rawValue : rawValue + "-light"
        default: rawValue
        }
    }

    var monochrome: Bool {
        switch self {
        case .codex, .pi, .openCode, .next, .ollama, .lmStudio, .go, .rust, .gradle, .cursor: true
        default: false
        }
    }
}

/// The same raster is shared across lists, the thread inspector and deletion sheets.
/// Key by asset, not row. A monochrome mark follows the appearance without decoding again.
@MainActor @Observable
final class ToolArtwork {
    private static var entries: [String: ToolArtwork] = [:]
    private(set) var image: CGImage?
    private var loading: Task<CGImage?, Never>?
    private let name: String
    private init(_ name: String) { self.name = name }

    static func entry(_ name: String) -> ToolArtwork {
        if let entry = entries[name] { return entry }
        let entry = ToolArtwork(name)
        entries[name] = entry
        return entry
    }

    func load() async {
        guard image == nil else { return }
        if let loading { image = await loading.value; return }
        let task = Task { [name] in await ToolArtworkLoader.shared.image(name) }
        loading = task
        image = await task.value
        loading = nil
    }
}

private actor ToolArtworkLoader {
    static let shared = ToolArtworkLoader()
    func image(_ name: String) -> CGImage? {
        if name.hasPrefix("fdk-") {
            guard let url = AppResourceBundle.value.url(forResource: name, withExtension: "svg"),
                  let svg = NSImage(contentsOf: url) else { return nil }
            var bounds = CGRect(origin: .zero, size: svg.size)
            bounds.size.width *= 3
            bounds.size.height *= 3
            return svg.cgImage(forProposedRect: &bounds, context: nil, hints: nil)
        }
        if name == "simulator" { return installedIcon("com.apple.iphonesimulator") }
        guard let url = AppResourceBundle.value.url(forResource: name, withExtension: "png"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    private let installedIcons = NSCache<NSString, CGImage>()
    func installedIcon(_ identifier: String) -> CGImage? {
        if let result = installedIcons.object(forKey: identifier as NSString) { return result }
        guard !Task.isCancelled, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier),
              Bundle(url: url)?.bundleIdentifier == identifier else { return nil }
        var rect = CGRect(x: 0, y: 0, width: 96, height: 96)
        let image = NSWorkspace.shared.icon(forFile: url.path).cgImage(forProposedRect: &rect, context: nil, hints: nil)
        if let image {
            installedIcons.countLimit = 96
            installedIcons.setObject(image, forKey: identifier as NSString)
        }
        return image
    }
}

/// Resolve app data by exact bundle identifier, only when its row is visible.
struct ApplicationDataIcon: View {
    let identifier: String
    let size: CGFloat
    @State private var icon: CGImage?

    var body: some View {
        Group {
            if let icon {
                Image(decorative: icon, scale: 1).resizable().scaledToFit()
            } else {
                InstrumentGlyph.folder.illustration(size * 0.9)
            }
        }
        .frame(width: size, height: size).accessibilityHidden(true)
        .task(id: identifier) {
            let result = await ToolArtworkLoader.shared.installedIcon(identifier)
            if !Task.isCancelled { icon = result }
        }
    }
}

/// Vector artwork is decoded once on the same serial worker as app icons.
struct InstrumentArtwork: View {
    let name: String
    let size: CGSize

    init(_ name: String, width: CGFloat, height: CGFloat) {
        self.name = "fdk-" + name
        self.size = CGSize(width: width, height: height)
    }

    var body: some View {
        let asset = ToolArtwork.entry(name)
        ZStack {
            if let image = asset.image {
                Image(decorative: image, scale: 1).resizable().interpolation(.high).scaledToFit()
            }
        }
        .frame(width: size.width, height: size.height)
        .accessibilityHidden(true)
        .task(id: name) { if asset.image == nil { await asset.load() } }
    }
}

struct ToolBrandIcon: View {
    let brand: ToolBrand
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let name = brand.resource(dark: scheme == .dark)
        let artwork = ToolArtwork.entry(name)
        let backing = brand == .colima || (scheme == .dark && [.jetbrains, .podman, .bun, .cmake, .maven].contains(brand))
        ZStack {
            if let image = artwork.image {
                Image(decorative: image, scale: 1)
                    .renderingMode(brand.monochrome ? .template : .original)
                    .resizable().interpolation(.high).scaledToFit()
                    .foregroundStyle(InstrumentInk.strong)
                    .padding(size * (backing ? 0.095 : 0.055))
                    .background(backing ? Color.white : .clear,
                                in: RoundedRectangle(cornerRadius: size * 0.21, style: .continuous))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: name) { await artwork.load() }
    }
}

struct StorageSourceBrandIcon: View {
    let sourceID: StorageSourceID
    let fallbackSymbol: String
    var size: CGFloat = 40

    var body: some View {
        Group {
            if let brand = ToolBrand.source(sourceID) {
                ToolBrandIcon(brand: brand, size: size)
            } else if sourceID == .simulators {
                let icon = ToolArtwork.entry("simulator")
                Group {
                    if let image = icon.image {
                        Image(decorative: image, scale: 1).resizable().scaledToFit()
                    } else { fallback }
                }.task { await icon.load() }
            } else { fallback }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var fallback: some View {
        Image(systemName: fallbackSymbol).font(.system(size: size * 0.56)).foregroundStyle(InstrumentInk.secondary)
    }
}
