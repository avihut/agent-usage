import Foundation
import Testing

/// Settings for a test, kept in memory. A `UserDefaults(suiteName:)` writes a
/// file into the person's own `~/Library/Preferences` that nothing removes, and
/// macOS's settings service holds a folder open for it, 512 for all programs
/// together: on 2026-12-31 our tests used them up, and no app on that Mac could
/// save a setting (docs/WORKFLOW.md, Settings in tests).
///
/// It answers the calls this code makes. Every other one fails the test, so
/// that none can reach real settings unnoticed. Apple advises against a
/// subclass: `MemorySettingsTests` holds its answers against the real ones.
///
/// `@unchecked`: `values` is only touched under `lock`, and `UserDefaults`
/// itself is documented thread-safe.
final class MemorySettings: UserDefaults, @unchecked Sendable {
    /// What the superclass is opened with, because nil would mean `.standard`.
    /// Nothing is ever read or written there, except by `MemorySettingsTests`.
    static let realName = "agent-usage-tests"

    private let lock = NSLock()
    private var values: [String: Any] = [:]

    /// The argument only keeps this apart from `UserDefaults()`, which is `.standard`.
    init(_: Void = ()) {
        super.init(suiteName: MemorySettings.realName)!
    }

    /// The settings are lost.
    func loseEverything() { lock.withLock { values = [:] } }

    // MARK: - What it answers

    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }

    override func string(forKey key: String) -> String? {
        let value = object(forKey: key)
        return value as? String ?? (value as? NSNumber)?.stringValue
    }

    override func integer(forKey key: String) -> Int {
        let value = object(forKey: key)
        // Not `NSString.integerValue`, which reads 7 from "7 days" and 1 from "1.5".
        let text = (value as? String)?.drop { $0.isWhitespace }
        return (value as? NSNumber)?.intValue ?? text.flatMap { Int($0) } ?? 0
    }

    override func double(forKey key: String) -> Double {
        let value = object(forKey: key)
        return (value as? NSNumber)?.doubleValue ?? (value as? NSString)?.doubleValue ?? 0
    }

    override func bool(forKey key: String) -> Bool {
        let value = object(forKey: key)
        // Not `NSString.boolValue`, which takes "12" and "Y" for true too.
        return (value as? NSNumber)?.boolValue ?? ["yes", "true", "1"].contains((value as? String)?.lowercased())
    }

    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }

    override func set(_ value: Any?, forKey key: String) {
        if let value, !PropertyListSerialization.propertyList([value], isValidFor: .binary) {
            return refuse("a \(type(of: value)), which no settings file can hold")
        }
        lock.withLock { values[key] = value }
    }

    override func set(_ value: Int, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Bool, forKey key: String) { set(value as Any?, forKey: key) }
    override func removeObject(forKey key: String) { set(nil as Any?, forKey: key) }
    override func synchronize() -> Bool { true }

    // MARK: - What it doesn't

    private func refuse(_ call: String = #function) {
        Issue.record("MemorySettings has no answer to \(call). Give it one, and add it to MemorySettingsTests.")
    }

    override func array(forKey key: String) -> [Any]? { refuse(); return nil }
    override func float(forKey key: String) -> Float { refuse(); return 0 }
    override func url(forKey key: String) -> URL? { refuse(); return nil }
    override func value(forKey key: String) -> Any? { refuse(); return nil }
    override func set(_ value: Float, forKey key: String) { refuse() }
    override func set(_ url: URL?, forKey key: String) { refuse() }
    override func setValue(_ value: Any?, forKey key: String) { refuse() }

    override func register(defaults: [String: Any]) { refuse() }
    override func addSuite(named name: String) { refuse() }
    override func removeSuite(named name: String) { refuse() }
    override func dictionaryRepresentation() -> [String: Any] { refuse(); return [:] }
    override var volatileDomainNames: [String] { refuse(); return [] }
    override func volatileDomain(forName name: String) -> [String: Any] { refuse(); return [:] }
    override func setVolatileDomain(_ domain: [String: Any], forName name: String) { refuse() }
    override func removeVolatileDomain(forName name: String) { refuse() }
    override func persistentDomain(forName name: String) -> [String: Any]? { refuse(); return nil }
    override func setPersistentDomain(_ domain: [String: Any], forName name: String) { refuse() }
    override func removePersistentDomain(forName name: String) { refuse() }
    override func objectIsForced(forKey key: String) -> Bool { refuse(); return false }
    override func objectIsForced(forKey key: String, inDomain domain: String) -> Bool { refuse(); return false }

    override func addObserver(
        _ observer: NSObject, forKeyPath keyPath: String, options: NSKeyValueObservingOptions = [],
        context: UnsafeMutableRawPointer?
    ) { refuse() }
    override func removeObserver(_ observer: NSObject, forKeyPath keyPath: String) { refuse() }
    override func removeObserver(
        _ observer: NSObject, forKeyPath keyPath: String, context: UnsafeMutableRawPointer?
    ) { refuse() }
}
