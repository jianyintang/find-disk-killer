import AppKit
import SwiftUI

private struct CachedPageActiveKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var isCachedPageActive: Bool {
        get { self[CachedPageActiveKey.self] }
        set { self[CachedPageActiveKey.self] = newValue }
    }
}

@MainActor @Observable
private final class CachedPageActivity {
    var isActive = true
}

private struct CachedPageContent: View {
    let content: AnyView
    let inheritedEnvironment: EnvironmentValues?
    let activity: CachedPageActivity

    var body: some View {
        if var environment = inheritedEnvironment {
            let _ = environment.isCachedPageActive = activity.isActive
            content.environment(\.self, environment)
                .allowsHitTesting(activity.isActive).accessibilityHidden(!activity.isActive)
        } else {
            content.environment(\.isCachedPageActive, activity.isActive)
                .allowsHitTesting(activity.isActive).accessibilityHidden(!activity.isActive)
        }
    }
}

/// Retains the current page and two recent pages, including their SwiftUI state
/// and scroll views. Only one hosting view belongs to the window at a time.
struct CachedPageHost<Key: Hashable, Content: View, Placeholder: View>: NSViewRepresentable {
    let key: Key
    var hasPlaceholder = true
    @ViewBuilder let content: () -> Content
    @ViewBuilder let placeholder: () -> Placeholder
    @Environment(\.self) private var environment

    func makeCoordinator() -> PageHostCache<Key> { PageHostCache(capacity: 3) }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ container: NSView, context: Context) {
        let environment = environment
        context.coordinator.present(
            key,
            in: container,
            placeholder: hasPlaceholder ? AnyView(placeholder().environment(\.self, environment)) : nil,
            environment: environment,
            content: { AnyView(content()) }
        )
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: PageHostCache<Key>) {
        coordinator.removeAll()
    }
}

@MainActor
final class PageHostCache<Key: Hashable> {
    let capacity: Int
    private(set) var hosts: [Key: NSHostingView<AnyView>] = [:]
    private var recency: [Key] = []
    private var generation = 0
    private var placeholderHost: NSHostingView<AnyView>?
    private var activities: [Key: CachedPageActivity] = [:]
    private var activeKey: Key?

    init(capacity: Int) { self.capacity = max(1, capacity) }

    func present(
        _ key: Key,
        in container: NSView,
        placeholder: @autoclosure () -> AnyView?,
        environment: EnvironmentValues? = nil,
        content: @escaping @MainActor () -> AnyView
    ) {
        generation &+= 1
        let request = generation
        let samePage = activeKey == key
        if !samePage, let departing = activeKey {
            let interval = UIResponsivenessTrace.signposter.beginInterval("NavigationDetach")
            defer { UIResponsivenessTrace.signposter.endInterval("NavigationDetach", interval) }
            activities[departing]?.isActive = false
            hosts[departing]?.layoutSubtreeIfNeeded()
        }
        activeKey = key
        if let host = hosts[key] {
            let name: StaticString = samePage ? "NavigationUpdate" : "NavigationWarmCommit"
            let interval = UIResponsivenessTrace.signposter.beginInterval(name)
            defer { UIResponsivenessTrace.signposter.endInterval(name, interval) }
            // Updating the root value preserves its identity, while forwarding
            // changed environment values (theme, language, accessibility, etc.).
            let activity = activities[key]!
            activity.isActive = true
            host.rootView = AnyView(CachedPageContent(
                content: content(), inheritedEnvironment: environment, activity: activity
            ))
            attach(host, to: container)
            touch(key)
            placeholderHost = nil
            return
        }

        // A page that owns its loading state has no separate placeholder.
        // Leave the inactive host in place for this turn rather than mounting
        // an empty hosting view between two fully rendered frames.
        if let fallback = placeholder() {
            let placeholderView = placeholderHost ?? makeHost(fallback)
            placeholderHost?.rootView = fallback
            placeholderHost = placeholderView
            attach(placeholderView, to: container)
        }

        // Coalesce navigation within this event-loop turn. There is no artificial
        // 50/120 ms wait and no claim that a yield guarantees a displayed frame.
        DispatchQueue.main.async { [weak self, weak container] in
            guard let self, let container, self.generation == request else { return }
            let interval = UIResponsivenessTrace.signposter.beginInterval("NavigationColdBuild")
            defer { UIResponsivenessTrace.signposter.endInterval("NavigationColdBuild", interval) }
            let activity = CachedPageActivity()
            self.activities[key] = activity
            let host = self.makeHost(AnyView(CachedPageContent(
                content: content(), inheritedEnvironment: environment, activity: activity
            )))
            self.hosts[key] = host
            self.touch(key)
            self.attach(host, to: container)
            self.placeholderHost = nil
            while self.recency.count > self.capacity {
                let evicted = self.recency.removeFirst()
                self.hosts.removeValue(forKey: evicted)
                self.activities.removeValue(forKey: evicted)
            }
        }
    }

    func removeAll() {
        generation &+= 1
        for host in hosts.values { host.removeFromSuperview() }
        placeholderHost?.removeFromSuperview()
        placeholderHost = nil
        hosts.removeAll()
        activities.removeAll()
        activeKey = nil
        recency.removeAll()
    }

    private func touch(_ key: Key) {
        recency.removeAll { $0 == key }
        recency.append(key)
    }

    private func makeHost(_ content: AnyView) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        return host
    }

    private func attach(_ host: NSView, to container: NSView) {
        guard host.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
    }
}
