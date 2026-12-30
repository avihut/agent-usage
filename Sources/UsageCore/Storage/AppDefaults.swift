import Foundation

/// The app's own defaults domain, from whichever process asks. Inside
/// AgentUsage.app `.standard` IS that domain, and a suite named after your own
/// bundle id is Foundation-nonsense (nil). Everywhere else — a packaged
/// `usaged` or `agent-usage`, a dev build — `.standard` is a domain named after
/// the PROCESS, so anything written there (the sticky `daemonAutoInstall`
/// opt-out was, through 0.103.0) is read by nobody.
public enum AppDefaults {
    public static func open() -> UserDefaults {
        if Bundle.main.bundleIdentifier == AppIdentity.bundleID { return .standard }
        return UserDefaults(suiteName: AppIdentity.bundleID) ?? .standard
    }

    /// False when this program's folder was gone before anything asked for its
    /// main bundle: the app being replaced by a new build, a package removed.
    /// macOS then answers "none" for the rest of the process, even once the
    /// folder is back, `open()` crashes inside Foundation, and `.standard`
    /// would be a domain named after the process. All a tool can do is end.
    ///
    /// Asked in time, macOS remembers the bundle and the folder may go. So the
    /// tools ask in their first moment, before they read anything. Foundation
    /// and CoreFoundation remember apart: both are asked.
    public static var isReachable: Bool {
        _ = Bundle.main.bundleIdentifier
        return CFBundleGetMainBundle() != nil
    }

    /// What a tool says before it ends for that reason.
    public static let unreachable = "this command is being replaced by another version, or was removed; "
        + "nothing was read or changed. Try again in a moment."
}
