import os

/// Visible in Instruments' Points of Interest. These intervals describe CPU
/// preparation/commit, not click-to-photon or GPU frame completion.
enum UIResponsivenessTrace {
    static let signposter = OSSignposter(subsystem: "com.finddiskkiller.ui", category: "Responsiveness")
}
