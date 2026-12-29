#if os(macOS)
import AppKit
import CoreServices

/// Shows the app's current icon in the Dock straight after an update.
///
/// The Dock keeps its own picture of an app, and after an in-place update that
/// brings a new icon it can go on showing the old one until it next starts.
@MainActor
enum DockIcon {
    private static let buildKey = "nuvio.dock.build"
    private static let changedKey = "nuvio.dock.changedAt"

    static func refreshAfterUpdate(defaults: UserDefaults = .standard) {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        if defaults.string(forKey: buildKey) != build {
            defaults.set(build, forKey: buildKey)
            defaults.set(Date(), forKey: changedKey)
            // Has the system read the app, icon included, afresh.
            LSRegisterURL(Bundle.main.bundleURL as CFURL, true)
        }

        // Once the Mac has restarted, the Dock has the new icon itself, and
        // drawing over it would only lose its dark and tinted looks.
        guard let changed = defaults.object(forKey: changedKey) as? Date,
              let started = systemStart, started < changed else { return }
        NSApp.applicationIconImage = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
    }

    private static var systemStart: Date? {
        var time = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0, time.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec))
    }
}
#endif
