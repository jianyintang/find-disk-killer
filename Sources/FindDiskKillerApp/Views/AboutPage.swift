import AppKit
import SwiftUI

struct AboutPage: View {
    let updates: UpdateCoordinator
    private let links: BrandLinks
    private let openURL: @MainActor (URL) -> Bool
    @State private var failedURL: URL?

    init(
        updates: UpdateCoordinator,
        links: BrandLinks = .current(),
        openURL: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) {
        self.updates = updates
        self.links = links
        self.openURL = openURL
    }

    var body: some View {
        VStack(spacing: 0) {
            InstrumentPageHeader("关于") { EmptyView() }
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    brandHeader
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .instrumentSurface(elevated: true, tint: InstrumentInk.accent)
                    AboutUpdateSection(updates: updates)
                    VStack(spacing: 0) {
                        ExternalBrandLinkRow(
                            title: L10n.text("官网"),
                            address: links.website.host() ?? "finddiskkiller.com",
                            description: L10n.text(
                                "了解产品能力、隐私设计与常见问题，并下载签名和公证的正式版本。"
                            ),
                            url: links.website,
                            failedURL: $failedURL,
                            openURL: openURL
                        )
                        Divider()
                        ExternalBrandLinkRow(
                            title: "GitHub",
                            address: "github.com/jianyintang/find-disk-killer",
                            description: L10n.text("查看源代码和版本记录，并反馈问题。"),
                            url: links.github,
                            failedURL: $failedURL,
                            openURL: openURL
                        )
                    }
                    .instrumentSurface()

                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.text("更多信息"))
                            .font(.headline)
                        HStack(spacing: 18) {
                            compactLink(
                                L10n.text("隐私政策"),
                                symbol: "hand.raised",
                                url: links.privacyPolicy
                            )
                            compactLink(
                                L10n.text("获取支持"),
                                symbol: "questionmark.circle",
                                url: links.support
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassSurface(padding: 16)
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, InstrumentDesign.Spacing.page)
                .padding(.bottom, InstrumentDesign.Spacing.page)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .background(InstrumentCanvas())
    }

    private var brandHeader: some View {
        HStack(spacing: 20) {
            Image(nsImage: findDiskKillerIcon)
                .resizable()
                .interpolation(.high)
                .frame(width: 84, height: 84)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text("FindDiskKiller")
                    .font(.title.bold())
                Text(AppVersionDescription.localized)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(L10n.text("在本机发现持续写盘、异常负载和磁盘健康信号。"))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var findDiskKillerIcon: NSImage {
        var urls: [URL] = []
        if let url = Bundle.main.url(forResource: "FindDiskKiller", withExtension: "icns") {
            urls.append(url)
        }
        if let bundleURL = Bundle.main.url(
            forResource: "FindDiskKiller_FindDiskKillerApp",
            withExtension: "bundle"
        ), let bundle = Bundle(url: bundleURL),
           let url = bundle.url(forResource: "FindDiskKiller", withExtension: "icns") {
            urls.append(url)
        }
        for url in urls {
            if let image = NSImage(contentsOf: url) { return image }
        }
        return NSApp.applicationIconImage
    }

    private func compactLink(_ title: String, symbol: String, url: URL) -> some View {
        Button {
            if !openURL(url) { failedURL = url }
        } label: {
            Label(title, systemImage: symbol)
        }
        .buttonStyle(.link)
        .accessibilityAddTraits(.isLink)
        .accessibilityHint(L10n.text("在默认浏览器中打开"))
        .contextMenu { copyButton(url) }
        .modifier(LinkFailurePopover(url: url, failedURL: $failedURL))
    }

    private func copyButton(_ url: URL) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        } label: {
            Label(L10n.text("复制链接"), systemImage: "doc.on.doc")
        }
    }

}

private struct ExternalBrandLinkRow: View {
    let title: String
    let address: String
    let description: String
    let url: URL
    @Binding var failedURL: URL?
    let openURL: @MainActor (URL) -> Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: open) {
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(title)
                            .font(.headline)
                        Text(address)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Text(description)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 20)
                    Image(systemName: "arrow.up.right")
                        .font(.body.weight(.medium))
                        .foregroundStyle(InstrumentInk.accent)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
                .padding(18)
            }
            .buttonStyle(SidebarItemStyle(indicator: false))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isLink)
            .accessibilityHint(L10n.text("在默认浏览器中打开"))
            .contextMenu {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                } label: {
                    Label(L10n.text("复制链接"), systemImage: "doc.on.doc")
                }
            }
            .modifier(LinkFailurePopover(url: url, failedURL: $failedURL))
        }
    }

    private func open() {
        failedURL = openURL(url) ? nil : url
    }

}

private struct LinkFailurePopover: ViewModifier {
    let url: URL
    @Binding var failedURL: URL?

    func body(content: Content) -> some View {
        content.popover(isPresented: Binding(
            get: { failedURL == url },
            set: { if !$0 && failedURL == url { failedURL = nil } }
        )) {
            VStack(alignment: .leading, spacing: 12) {
                Label(L10n.text("无法打开默认浏览器，你可以复制链接后重试。"),
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(InstrumentInk.caution).fixedSize(horizontal: false, vertical: true)
                Button(L10n.text("复制链接")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                    failedURL = nil
                }
            }
            .frame(width: 260, alignment: .leading).padding(16)
        }
    }
}
