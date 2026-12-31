import Foundation
import Testing

/// The one place where tests meet macOS's own settings, under one fixed name:
/// one small file stays for good, and none is added by a run.
@Suite("Settings in memory")
struct MemorySettingsTests {
    /// Every kind of value this code keeps, and how each call reads it.
    private func answers(of settings: UserDefaults) -> [String: [NSObject?]] {
        settings.set(7, forKey: "number")
        settings.set(0.5, forKey: "fraction")
        settings.set(true, forKey: "yes")
        settings.set(false, forKey: "no")
        settings.set("12", forKey: "digits")
        let words = [
            "YES", "yes", "Y", "true", "TRUE", "t", "1", "0", "01", "no", "-3", "+3", "1.5", " 7", "7 ", "7 days", "",
        ]
        for word in words { settings.set(word, forKey: "word \(word)") }
        settings.set("Work", forKey: "text")
        settings.set(Data([1, 2]), forKey: "data")
        settings.set(["a", "b"], forKey: "list")
        settings.set([1, "b"] as [Any], forKey: "mixed")
        settings.set(["claude": 3], forKey: "table")
        settings.set(Date(timeIntervalSince1970: 1_800_000_000), forKey: "date")
        settings.set("x", forKey: "removed")
        settings.removeObject(forKey: "removed")
        settings.set("x", forKey: "set to nothing")
        settings.set(nil as Any?, forKey: "set to nothing")
        settings.set("before", forKey: "replaced")
        settings.set(1, forKey: "replaced")

        let keys = [
            "number", "fraction", "yes", "no", "digits", "text", "data", "list", "mixed", "table",
            "date", "removed", "set to nothing", "replaced", "never set",
        ] + words.map { "word \($0)" }
        return Dictionary(uniqueKeysWithValues: keys.map { key in
            (key, [
                settings.object(forKey: key) as? NSObject,
                settings.string(forKey: key) as NSString?,
                settings.integer(forKey: key) as NSNumber,
                settings.double(forKey: key) as NSNumber,
                settings.bool(forKey: key) as NSNumber,
                settings.data(forKey: key) as NSData?,
                settings.stringArray(forKey: key) as NSArray?,
                settings.dictionary(forKey: key) as NSDictionary?,
            ])
        })
    }

    @Test("they answer like macOS's own, and nothing of theirs arrives there")
    func likeTheRealOnes() throws {
        let name = MemorySettings.realName
        let real = try #require(UserDefaults(suiteName: name))
        real.removePersistentDomain(forName: name)
        defer { real.removePersistentDomain(forName: name) }

        let memory = MemorySettings()
        let inMemory = answers(of: memory)
        #expect(memory.synchronize())
        #expect((real.persistentDomain(forName: name) ?? [:]).isEmpty)

        let expected = answers(of: real)
        for key in expected.keys.sorted() {
            #expect(inMemory[key] == expected[key], "\(key)")
        }
        memory.loseEverything()
        #expect(memory.object(forKey: "number") == nil)
    }

    @Test("two of them share nothing")
    func apart() {
        let one = MemorySettings(), other = MemorySettings()
        one.set(true, forKey: "alertsOn")
        #expect(one.bool(forKey: "alertsOn") && other.object(forKey: "alertsOn") == nil)
    }

    @Test("a call they have no answer to fails the test")
    func refusals() {
        let settings = MemorySettings(), watcher = NSObject()
        let calls: [(String, () -> Void)] = [
            ("array", { _ = settings.array(forKey: "k") }),
            ("float", { _ = settings.float(forKey: "k") }),
            ("url", { _ = settings.url(forKey: "k") }),
            ("value", { _ = settings.value(forKey: "k") }),
            ("set a Float", { settings.set(Float(1), forKey: "k") }),
            ("set a URL", { settings.set(URL(filePath: "/tmp"), forKey: "k") }),
            ("set what no file can hold", { settings.set(watcher as Any?, forKey: "k") }),
            ("setValue", { settings.setValue(1, forKey: "k") }),
            ("register", { settings.register(defaults: ["k": 1]) }),
            ("addSuite", { settings.addSuite(named: "s") }),
            ("removeSuite", { settings.removeSuite(named: "s") }),
            ("dictionaryRepresentation", { _ = settings.dictionaryRepresentation() }),
            ("volatileDomainNames", { _ = settings.volatileDomainNames }),
            ("volatileDomain", { _ = settings.volatileDomain(forName: "s") }),
            ("setVolatileDomain", { settings.setVolatileDomain([:], forName: "s") }),
            ("removeVolatileDomain", { settings.removeVolatileDomain(forName: "s") }),
            ("persistentDomain", { _ = settings.persistentDomain(forName: "s") }),
            ("setPersistentDomain", { settings.setPersistentDomain([:], forName: "s") }),
            ("removePersistentDomain", { settings.removePersistentDomain(forName: "s") }),
            ("objectIsForced", { _ = settings.objectIsForced(forKey: "k") }),
            ("objectIsForced in a domain", { _ = settings.objectIsForced(forKey: "k", inDomain: "s") }),
            ("addObserver", { settings.addObserver(watcher, forKeyPath: "k", options: [], context: nil) }),
            ("removeObserver", { settings.removeObserver(watcher, forKeyPath: "k") }),
            ("removeObserver with a context", {
                settings.removeObserver(watcher, forKeyPath: "k", context: nil)
            }),
        ]
        for (name, call) in calls {
            withKnownIssue(Comment(rawValue: name)) { call() }
        }
        #expect(settings.object(forKey: "k") == nil)
    }
}
