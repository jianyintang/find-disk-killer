import AppKit
import FindDiskKillerCore
import SwiftUI

/// Opaque sRGB colors keep small glyphs and values legible in inactive windows.
enum InstrumentInk {
    private static func pair(_ day: UInt32, _ night: UInt32) -> Color {
        func color(_ rgb: UInt32) -> NSColor {
            NSColor(
                srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
        return InstrumentDesign.Palette.adaptiveColor(light: color(day), dark: color(night))
    }

    static func rank(_ index: Int) -> Color {
        ranks.indices.contains(index) ? ranks[index] : mutedMeter
    }

    static let canvas = pair(0xF7F7F6, 0x191919)
    static let surface = pair(0xFFFFFF, 0x242424)
    static let strong = pair(0x242323, 0xF5F4F2)
    static let secondary = pair(0x646363, 0xBDBDBB)
    static let accent = pair(0x365F88, 0xACCEEF)
    static let primaryButton = pair(0x302F2E, 0xECEBE9)
    static let onPrimary = pair(0xFFFFFF, 0x202020)
    static let selection = pair(0xE9E9E7, 0x393938)
    static let track = pair(0xECECEB, 0x3D3D3B)
    static let separator = pair(0xE4E3E1, 0x40403F)
    static let positive = pair(0x126C5E, 0x8ED6C4)
    static let caution = pair(0x935217, 0xF7BE87)
    static let meter = pair(0x487CAB, 0x8FBEE5)
    static let mutedMeter = pair(0x86939D, 0x9CABBA)
    static let jade = pair(0x208674, 0x68C4AF)
    static let copper = pair(0xB96C36, 0xEBA370)
    static let iris = pair(0x75679D, 0xBDAEDF)
    static let alloy = pair(0xF2F2F1, 0x2F2F2E)
    // The same ramp is used for the composition strip and the corresponding rows.
    static let ranks = [
        pair(0x325E79, 0x9ECDDF), pair(0x45768B, 0x8CBACD),
        pair(0x608C9D, 0x7EAABE), pair(0x7797A1, 0x7C9FAF), pair(0x8B9FA8, 0x76909E),
    ]
}

/// The map, projects and navigation share a 24-unit drawing grid. Each stroke
/// is inset by at least half its width so it stays crisp in a small sidebar.
enum InstrumentGlyph: CaseIterable, Sendable {
    case overview, applications, folder, map, drive, portable, history, scope, projects
    case target, dependencies, layers, branch, terminal, archive, document, media
    case conversations, meter, tray, cleanup, shield, package, chip, backup, model, orbit

    case preferences, information, search, refine, refresh, share, trash, copy, panel, addFolder

    case read, write, transfer, memory, activity, clock, play, pause, stop, monitorFolder, install, cloud, audio

    var artwork: String? {
        switch self {
        case .overview: "monitor"
        case .applications: "apps"
        case .folder: "folder"
        case .archive, .backup: "archive"
        case .package, .target: "package"
        case .read: "read"
        case .write: "write"
        case .chip: "chip"
        case .memory: "memory"
        case .transfer: "transfer"
        case .terminal: "terminal"
        case .document: "document"
        case .projects: "projects"
        case .scope: "scope"
        case .shield: "shield"
        case .addFolder: "guard"
        case .monitorFolder: "watch"
        case .clock: "clock"
        case .media: "media"
        case .conversations: "chat"
        case .dependencies, .branch: "branch"
        case .model: "model"
        case .meter: "disc"
        case .tray: "tray"
        case .layers: "layers"
        case .map: "scan"
        case .drive: "storage"
        case .portable: "external"
        case .history: "timeline"
        case .cleanup: "cleanup"
        case .preferences: "adjust"
        case .information: "info"
        default: nil
        }
    }

    @MainActor @ViewBuilder func illustration(_ size: CGFloat) -> some View {
        if let artwork {
            InstrumentArtwork(artwork, width: size, height: size)
        } else {
            icon(size * 0.74, weight: 1.9).foregroundStyle(InstrumentInk.secondary)
                .frame(width: size, height: size)
        }
    }

    var outline: Path {
        var p = Path()
        func line(_ points: [(CGFloat, CGFloat)], close: Bool = false) {
            for (i, pair) in points.enumerated() {
                let a = CGPoint(x: pair.0, y: pair.1)
                if i == 0 { p.move(to: a) } else { p.addLine(to: a) }
            }
            if close { p.closeSubpath() }
        }
        func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat = 2) {
            p.addRoundedRect(in: CGRect(x: x, y: y, width: w, height: h), cornerSize: CGSize(width: r, height: r))
        }
        func circle(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) {
            p.addEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        }
        switch self {
        case .cloud:
            p.move(to: .init(x: 6, y: 19))
            p.addCurve(to: .init(x: 5.4, y: 10.2), control1: .init(x: 1, y: 19), control2: .init(x: 0.5, y: 11.1))
            p.addCurve(to: .init(x: 18.1, y: 9.5), control1: .init(x: 6.4, y: 2), control2: .init(x: 16, y: 2))
            p.addCurve(to: .init(x: 17, y: 19), control1: .init(x: 24, y: 10), control2: .init(x: 23, y: 19))
            p.closeSubpath()
        case .audio:
            line([(2, 9), (6.5, 9), (12, 4), (12, 20), (6.5, 15), (2, 15)], close: true)
            for radius: CGFloat in [5, 9] {
                p.move(to: .init(x: 12 + radius * 0.766, y: 12 - radius * 0.643))
                p.addArc(center: .init(x: 12, y: 12), radius: radius,
                         startAngle: .degrees(-40), endAngle: .degrees(40), clockwise: false)
            }
        case .install:
            box(3, 14, 18, 7, 2)
            line([(7, 7), (12, 11.5), (17, 7)])
            line([(12, 2), (12, 10.5)])
            line([(16, 17.5), (17.5, 17.5)])
        case .monitorFolder:
            line([(7, 20), (4, 20), (2, 18), (2, 6), (4, 4), (9, 4), (11.5, 6.5), (20, 6.5), (22, 8.5), (22, 12)])
            line([(2, 10), (10, 10)])
            line([(6.5, 16), (10.5, 16), (13, 11.5), (16, 21), (18.5, 16), (22, 16)])
        case .preferences:
            for (y, x): (CGFloat, CGFloat) in [(5, 9), (12, 16), (19, 9)] {
                line([(2.5, y), (x - 2.5, y)])
                circle(x, y, 2.4)
                line([(x + 2.5, y), (21.5, y)])
            }
        case .information:
            circle(12, 12, 9.5)
            line([(12, 7.2), (12, 7.55)])
            line([(10.6, 11), (12, 11), (12, 16.9)])
            line([(10.2, 17), (13.8, 17)])
        case .search:
            circle(10, 10, 7.3)
            line([(15.4, 15.4), (21.2, 21.2)])
        case .refine:
            line([(2.5, 5), (21.5, 5)])
            line([(6, 12), (18, 12)])
            line([(10, 19), (14, 19)])
        case .refresh:
            p.addArc(
                center: .init(x: 12, y: 12), radius: 8.6, startAngle: .degrees(12), endAngle: .degrees(329),
                clockwise: false)
            line([(19.6, 2.4), (19.6, 7.6), (14.4, 7.6)])
        case .share:
            line([(7.7, 7), (12, 2.6), (16.3, 7)])
            line([(12, 3), (12, 14.4)])
            line([(7, 10), (4, 10), (4, 19), (6, 21), (18, 21), (20, 19), (20, 10), (17, 10)])
        case .trash:
            line([(3, 6.6), (21, 6.6)])
            line([(9, 6.4), (9, 3), (15, 3), (15, 6.4)])
            line([(5.5, 7), (6.5, 20), (7.7, 21), (16.3, 21), (17.5, 20), (18.5, 7)])
            for x: CGFloat in [10, 14] { line([(x, 10.5), (x, 17.1)]) }
        case .copy:
            box(8.5, 8, 12.5, 13.5, 2.5)
            line([(5, 16), (3, 16), (3, 4), (4.5, 2.5), (15, 2.5), (15, 4.5)])
        case .panel:
            box(2, 3.8, 20, 16.4, 3)
            line([(14.5, 4), (14.5, 20)])
        case .addFolder:
            line([(11, 20), (4, 20), (2, 18), (2, 6), (4, 4), (9, 4), (11.5, 7), (20, 7), (22, 9), (22, 11)])
            line([(2, 10.5), (13.5, 10.5)])
            line([(18, 13.5), (18, 21.5)])
            line([(14, 17.5), (22, 17.5)])
        case .read, .write:
            let y: CGFloat = self == .read ? 4 : 15
            let d: CGFloat = self == .read ? 1 : -1
            line([(6.5, y + d * 5.5), (12, y), (17.5, y + d * 5.5)])
            line([(12, y), (12, y + d * 11)])
            line([(3.5, 18), (3.5, 20.5), (20.5, 20.5), (20.5, 18)])
        case .transfer:
            line([(3, 8.5), (7.5, 4), (12, 8.5)])
            line([(7.5, 4), (7.5, 19)])
            line([(12, 15.5), (16.5, 20), (21, 15.5)])
            line([(16.5, 5), (16.5, 20)])
        case .memory:
            box(2, 5.5, 20, 11.5, 2)
            for x: CGFloat in [7, 12, 17] { line([(x, 9.3), (x, 12.8)]) }
            for x: CGFloat in [5, 9.7, 14.3, 19] { line([(x, 17.5), (x, 19.5)]) }
        case .activity:
            line([(2, 12), (6, 12), (9.5, 3.5), (14, 20.5), (17.5, 12), (22, 12)])
        case .clock:
            circle(12, 12, 9.5)
            line([(12, 6.2), (12, 12), (16, 14.5)])
        case .play:
            line([(6, 3.5), (20, 12), (6, 20.5)], close: true)
        case .pause:
            box(5.5, 4, 3.6, 16, 1.3)
            box(14.9, 4, 3.6, 16, 1.3)
        case .stop:
            box(5, 5, 14, 14, 2.6)
        case .overview:
            p.addArc(
                center: .init(x: 12, y: 13), radius: 9.5, startAngle: .degrees(142), endAngle: .degrees(398),
                clockwise: false)
            line([(6, 19), (18, 19)])
            circle(12, 13, 1.65)
            line([(13.3, 11.7), (17.2, 7.8)])
            line([(5.9, 10.1), (6.7, 10.5)])
            line([(10.1, 6.7), (10.4, 7.7)])
        case .applications:
            for x: CGFloat in [3, 13.75] { for y: CGFloat in [3, 13.75] { box(x, y, 7.25, 7.25, 1.85) } }
        case .folder:
            p.move(to: CGPoint(x: 2, y: 7))
            p.addQuadCurve(to: CGPoint(x: 4.5, y: 4.5), control: CGPoint(x: 2, y: 4.5))
            for (x, y) in [(9.0, 4.5), (11.5, 7), (19.5, 7)] { p.addLine(to: .init(x: x, y: y)) }
            p.addQuadCurve(to: .init(x: 22, y: 9.5), control: .init(x: 22, y: 7))
            p.addLine(to: .init(x: 22, y: 17.5))
            p.addQuadCurve(to: .init(x: 19.5, y: 20), control: .init(x: 22, y: 20))
            p.addLine(to: .init(x: 4.5, y: 20))
            p.addQuadCurve(to: .init(x: 2, y: 17.5), control: .init(x: 2, y: 20))
            p.closeSubpath()
            line([(2, 10.5), (21.5, 10.5)])
        case .map:
            box(2.5, 3, 19, 18, 3.5)
            line([(11, 3.5), (11, 20.5)])
            line([(11.5, 11), (21, 11)])
        case .drive:
            box(2, 12, 20, 7.5, 2.8)
            line([(2.3, 13.8), (5.5, 5.9), (7.2, 4.8), (16.8, 4.8), (18.5, 5.9), (21.7, 13.8)])
            line([(5.5, 15.8), (8.2, 15.8)])
            line([(18, 15.8), (18.3, 15.8)])
        case .portable:
            box(5, 2, 14, 20, 4)
            line([(8.5, 17.8), (11.7, 17.8)])
            line([(15.5, 17.8), (15.8, 17.8)])
        case .history:
            line([(3, 3.5), (3, 20), (21, 20)])
            line([(6, 14.4), (10.7, 9.3), (14.3, 12.1), (20.5, 5.5)])
            line([(16, 5.5), (20.5, 5.5), (20.5, 10)])
        case .scope:
            circle(12, 12, 7.6)
            circle(12, 12, 2)
            line([(12, 2), (12, 6)])
            line([(12, 18), (12, 22)])
            line([(2, 12), (6, 12)])
            line([(18, 12), (22, 12)])
        case .projects:
            box(2.5, 3, 8, 7, 1.7)
            box(13.5, 14, 8, 7, 1.7)
            line([(6.5, 10), (6.5, 17.5), (13.5, 17.5)])
            line([(14.5, 6.5), (18, 6.5), (18, 10)])
        case .target:
            // Hexagonal build artifact with cut faces.
            line([(12, 2), (20.8, 7), (20.8, 17), (12, 22), (3.2, 17), (3.2, 7)], close: true)
            line([(3.7, 7.3), (12, 12), (20.4, 7.3)])
            line([(12, 12), (12, 21.5)])
            line([(8, 5), (16, 9.5)])
        case .dependencies:
            box(8.5, 2, 7, 5.7, 1.3)
            box(2, 16, 7, 5.7, 1.3)
            box(15, 16, 7, 5.7, 1.3)
            line([(12, 8), (12, 11.8)])
            line([(5.5, 15.8), (5.5, 11.8), (18.5, 11.8), (18.5, 15.8)])
        case .layers:
            line([(12, 2), (22, 7), (12, 12), (2, 7)], close: true)
            line([(2, 12), (12, 17), (22, 12)])
            line([(2, 17), (12, 22), (22, 17)])
        case .branch:
            circle(6, 5.5, 2.4)
            circle(6, 18.5, 2.4)
            circle(18, 6.5, 2.4)
            line([(6, 8), (6, 16)])
            p.move(to: .init(x: 18, y: 9))
            p.addCurve(to: .init(x: 6, y: 16), control1: .init(x: 18, y: 15), control2: .init(x: 10, y: 11))
        case .terminal:
            box(2, 4, 20, 16, 3)
            line([(6.5, 9), (9.5, 12), (6.5, 15)])
            line([(12.5, 15), (17, 15)])
        case .archive:
            box(2, 3.5, 20, 5, 1.4)
            box(4, 8.5, 16, 12, 2)
            line([(10, 12.5), (14, 12.5)])
        case .document:
            line([(5, 2.5), (14, 2.5), (19, 7.5), (19, 21.5), (5, 21.5)], close: true)
            line([(13.5, 3), (13.5, 8), (18.5, 8)])
            line([(9, 13), (15, 13)])
            line([(9, 16.5), (13, 16.5)])
        case .media:
            box(2, 4, 20, 16, 3)
            line([(10, 8.5), (15.5, 12), (10, 15.5)], close: true)
        case .conversations:
            box(2, 3.5, 14, 10.5, 3)
            line([(6, 8.8), (11, 8.8)])
            line([(19.5, 9), (21.8, 11), (21.8, 18), (18, 18), (18, 21.5), (13.5, 18), (8.4, 18), (7, 17)])
        case .meter:
            circle(12, 12, 9.5)
            circle(12, 12, 2.3)
            p.move(to: .init(x: 6.5, y: 12))
            p.addArc(
                center: .init(x: 12, y: 12), radius: 5.5, startAngle: .degrees(180), endAngle: .degrees(270),
                clockwise: false)
        case .tray:
            line([(2.5, 13), (6, 4.5), (18, 4.5), (21.5, 13), (21.5, 19.5), (2.5, 19.5)], close: true)
            line([(2.5, 13), (8, 13), (10, 16), (14, 16), (16, 13), (21.5, 13)])
        case .cleanup:
            line(
                [(14.2, 2), (16.3, 7.7), (22, 10), (16.3, 12.2), (14.2, 18), (12, 12.2), (6.4, 10), (12, 7.7)],
                close: true)
            line([(5.5, 14.8), (5.5, 21.2)])
            line([(2.3, 18), (8.7, 18)])
        case .shield:
            line(
                [(12, 2), (20, 5), (20, 11), (18.7, 16), (16, 19.5), (12, 22), (8, 19.5), (5.3, 16), (4, 11), (4, 5)],
                close: true)
            line([(8.5, 11.5), (11, 14), (15.8, 9)])
        case .package:
            box(3, 6, 18, 14.5, 2.5)
            line([(8, 6), (8, 3), (16, 3), (16, 6)])
            line([(3.5, 12), (20.5, 12)])
            line([(12, 11), (12, 14)])
        case .chip:
            box(5, 5, 14, 14, 2)
            box(9, 9, 6, 6, 1)
            for x: CGFloat in [9, 15] {
                line([(x, 2), (x, 5)])
                line([(x, 19), (x, 22)])
                line([(2, x), (5, x)])
                line([(19, x), (22, x)])
            }
        case .backup:
            box(5, 2, 14, 20, 3)
            line([(10, 18.5), (14, 18.5)])
            line([(9, 8.5), (12, 5.5), (15, 8.5)])
            line([(12, 6), (12, 14)])
        case .model:
            circle(12, 8, 6)
            circle(8, 15.5, 6)
            circle(16, 15.5, 6)
        case .orbit:
            circle(12, 12, 8)
            circle(12, 12, 2)
            p.addEllipse(
                in: CGRect(x: 1, y: 8, width: 22, height: 8),
                transform: .init(translationX: 12, y: 12).rotated(by: -.pi / 5).translatedBy(x: -12, y: -12))
        }
        return p
    }

    private static let paths = Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.outline) })

    // AppKit extracts an image from native menu labels, ignoring SwiftUI shape views.
    @MainActor private static var templates = [InstrumentGlyph: NSImage]()

    @MainActor var menuIcon: Image {
        if let existing = Self.templates[self] { return Image(nsImage: existing) }
        let path = outline
        let template = NSImage(size: NSSize(width: 16, height: 16), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.scaleBy(x: 16.0 / 24, y: 16.0 / 24)
            context.setLineWidth(1.9)
            context.setLineJoin(.round)
            context.setLineCap(.round)
            context.setStrokeColor(NSColor.black.cgColor)
            context.addPath(path.cgPath)
            context.strokePath()
            return true
        }
        template.isTemplate = true
        Self.templates[self] = template
        return Image(nsImage: template)
    }

    func label(_ title: String, size: CGFloat = 15) -> some View {
        Label {
            Text(title)
        } icon: {
            icon(size, weight: 1.85)
        }
        .accessibilityLabel(title)
    }

    func icon(_ size: CGFloat, weight: CGFloat = 1.7) -> some View {
        let scale = size / 24
        return (Self.paths[self] ?? Path()).applying(CGAffineTransform(scaleX: scale, y: scale))
            .stroke(style: StrokeStyle(lineWidth: max(1.05, weight * scale), lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size).accessibilityHidden(true)
    }
}

extension AppSection {
    var navigationIcon: InstrumentGlyph {
        switch self {
        case .overview: .overview
        case .disks: .drive
        case .processes: .applications
        case .directory: .folder
        case .agentStorage: .map
        case .reports: .history
        }
    }
}

extension StorageDirectoryKind {
    var glyph: InstrumentGlyph {
        switch self {
        case .folder: .folder
        case .target: .target
        case .dependencies: .dependencies
        case .swiftBuild: .terminal
        case .derived: .layers
        case .build: .package
        case .git: .branch
        case .environment: .chip
        case .package: .archive
        case .large: .document
        case .media: .media
        case .diskImage: .meter
        }
    }
}

extension StorageInspectorTab {
    var glyph: InstrumentGlyph {
        switch self {
        case .scope: .scope
        case .directories: .folder
        case .changes: .history
        case .projects: .projects
        }
    }
}
