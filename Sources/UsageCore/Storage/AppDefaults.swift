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

    /// False when macOS couldn't look up this program's folder at the first
    /// question for its main bundle: the app is being replaced by a new build, a
    /// package was removed, or the path leads through a folder this user may not
    /// search. macOS then answers "none" for the rest of the process, even once
    /// the folder is back, `open()` crashes inside Foundation, and `.standard`
    /// would be a domain named after the process. All a tool can do is end.
    ///
    /// Asked in time, macOS remembers the bundle and the folder may go. So the
    /// tools ask in their first moment, before they read anything. Foundation
    /// and CoreFoundation remember apart: both are asked.
    public static var isReachable: Bool {
        _ = Bundle.main.bundleIdentifier
        return CFBundleGetMainBundle() != nil
    }

    /// What a tool says before it ends for that reason. The dashboard shows it
    /// too, when `usaged ensure` says it.
    public static let unreachable = "this program's own folder can't be reached, perhaps because a new "
        + "version is being installed. Nothing was read or changed; try again in a moment."
}
